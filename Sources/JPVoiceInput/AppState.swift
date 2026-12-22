import AppKit
import AVFoundation
import ApplicationServices
import Foundation
import Observation

enum VoiceInputPhase: Equatable {
    case idle
    case preparing
    case recording
    case transcribing
    /// Post-paste grace window: tap to submit, hold to record again.
    case readyForEnter
    case error
}

enum QuickEnterGrace: Int, CaseIterable, Sendable {
    case off = 0
    case oneSecond = 1000
    case onePointFiveSeconds = 1500
    case twoSeconds = 2000
    case threeSeconds = 3000
    case fiveSeconds = 5000

    var displayName: String {
        switch self {
        case .off: return "オフ"
        case .oneSecond: return "1.0 秒"
        case .onePointFiveSeconds: return "1.5 秒"
        case .twoSeconds: return "2.0 秒"
        case .threeSeconds: return "3.0 秒"
        case .fiveSeconds: return "5.0 秒"
        }
    }

    var duration: Duration {
        .milliseconds(rawValue)
    }
}

@MainActor
@Observable
final class AppState {
    private(set) var phase: VoiceInputPhase = .idle
    var levelHistory: [Float] = Array(repeating: 0, count: 16)
    var elapsedSeconds: Int = 0
    var modelUnloadDeadline: Date?
    var triggerMode: TriggerMode = .threeFingerAndRightOption
    var fillerLevel: FillerRemovalLevel = .strong
    var lastError: String?
    /// Grace window after paste where tapping the trigger or clicking the pill sends Return/Enter.
    var quickEnterGrace: QuickEnterGrace = .fiveSeconds

    @ObservationIgnored let modelManager = ModelManager()
    @ObservationIgnored let engine = TranscribeEngine()
    @ObservationIgnored let recorder = AudioRecorder()
    @ObservationIgnored let triggerMonitor = TriggerMonitor()

    @ObservationIgnored private var recordingStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var collapseStart: ContinuousClock.Instant?
    private static let collapseDuration: Duration = .milliseconds(200)
    private static let quickEnterHoldThreshold: Duration = .milliseconds(230)
    // The grace timer and hold timer are mutually exclusive.
    @ObservationIgnored private var quickEnterTask: Task<Void, Never>?
    private var quickEnterDownAt: ContinuousClock.Instant?

    var canClickReturn: Bool {
        phase == .readyForEnter && quickEnterDownAt == nil
    }

    @ObservationIgnored private var hudSessionToken: Int = 0
    @ObservationIgnored private var preTranscribeTask: Task<Void, Never>?
    @ObservationIgnored private var isPreTranscribingChunk = false
    @ObservationIgnored private var preTranscribedParts: [String] = []
    @ObservationIgnored private var committedSampleOffset: Int = 0
    @ObservationIgnored private var preTranscribeFailed = false
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var hudController: FloatingHUDController?
    @ObservationIgnored private var onboardingController: OnboardingWindowController?

    var needsSetup: Bool {
        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let axOK = AXIsProcessTrusted()
        return !(micOK && axOK && modelManager.hasAsrModel)
    }

    init() {
        recorder.onLevelUpdate = { [weak self] level in
            Task { @MainActor in
                guard let self, self.phase == .recording || self.phase == .preparing else { return }
                var next = self.levelHistory
                next.removeFirst()
                next.append(level)
                self.levelHistory = next
            }
        }

        triggerMonitor.onTriggerDown = { [weak self] in
            Task { @MainActor in
                self?.handleTriggerDown()
            }
        }

        triggerMonitor.onTriggerUp = { [weak self] in
            Task { @MainActor in
                self?.handleTriggerUp()
            }
        }

        triggerMonitor.onTriggerCancel = { [weak self] in
            Task { @MainActor in
                self?.handleTriggerCancel()
            }
        }

        triggerMonitor.onThreeFingerTap = { [weak self] in
            Task { @MainActor in
                self?.handleQuickEnterTap()
            }
        }
    }

    func handleQuickEnterTap() {
        guard canClickReturn else { return }
        dismissReadyForEnter(sendEnter: true)
    }

    func attachHUD(_ controller: FloatingHUDController) {
        self.hudController = controller
    }

    func attachOnboarding(_ controller: OnboardingWindowController) {
        self.onboardingController = controller
    }

    func openOnboarding() {
        onboardingController?.show()
    }

    func syncModelPaths() {
        let asr = modelManager.asrModelPath
        let vad = modelManager.vadModelPath
        Task {
            await engine.updateModelPaths(asrPath: asr, vadPath: vad)
        }
    }

    func restartTriggerMonitor() {
        handleTriggerCancel()
        _ = triggerMonitor.restartEventTap()
    }

    func startServices() {
        syncModelPaths()
        _ = triggerMonitor.start()
        startWatchdog()
        observeSystemWake()
        if needsSetup {
            openOnboarding()
        }
    }

    private func observeSystemWake() {
        if let existing = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(existing)
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.handleTriggerCancel()
                self.triggerMonitor.scheduleMultitouchReconnect()
                if AXIsProcessTrusted() {
                    _ = self.triggerMonitor.restartEventTap()
                }
            }
        }
    }

    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else { break }
                self.triggerMonitor.checkMultitouchDevices()
                if AXIsProcessTrusted() && !self.triggerMonitor.isEventTapActive {
                    self.restartTriggerMonitor()
                } else {
                    self.triggerMonitor.reconcilePhysicalTriggers()
                }
            }
        }
    }

    /// Cleanly aborts any in-flight trigger/recording/quick-enter state without pasting or sending Enter.
    func handleTriggerCancel() {
        switch phase {
        case .preparing, .recording:
            hudSessionToken += 1
            preTranscribeTask?.cancel()
            preTranscribeTask = nil
            stopElapsedTimer()
            _ = recorder.stop()
            returnToIdle()
            Task { await endEngineUse() }
        case .readyForEnter:
            dismissReadyForEnter()
        case .idle, .transcribing, .error:
            break
        }
    }

    private func endEngineUse() async {
        await engine.endUse()
        modelUnloadDeadline = await engine.unloadDeadline
    }

    private func returnToIdle() {
        phase = .idle
        hudController?.hide()
    }

    func requestAccessibility() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            restartTriggerMonitor()
        }
    }

    func setTriggerMode(_ mode: TriggerMode) {
        triggerMode = mode
        triggerMonitor.setMode(mode)
    }

    func setFillerLevel(_ level: FillerRemovalLevel) {
        fillerLevel = level
    }

    func setQuickEnterGrace(_ grace: QuickEnterGrace) {
        quickEnterGrace = grace
        if grace == .off { dismissReadyForEnter() }
    }

    func handleTriggerDown() {
        if phase == .readyForEnter {
            guard canClickReturn else { return }
            let downAt = ContinuousClock.now
            quickEnterDownAt = downAt
            hudController?.setClickable(false)
            quickEnterTask?.cancel()
            quickEnterTask = Task { [weak self] in
                try? await Task.sleep(until: downAt + Self.quickEnterHoldThreshold, clock: .continuous)
                guard !Task.isCancelled, let self, self.phase == .readyForEnter,
                      self.quickEnterDownAt == downAt else { return }
                self.quickEnterTask = nil
                self.quickEnterDownAt = nil
                self.beginRecording(keepVisibleHUD: true)
            }
            return
        }
        guard phase == .idle || phase == .error else { return }
        beginRecording(keepVisibleHUD: false)
    }

    private func beginRecording(keepVisibleHUD: Bool) {
        hudSessionToken += 1
        let token = hudSessionToken
        dismissTask?.cancel()
        lastError = nil

        phase = .preparing
        if keepVisibleHUD {
            hudController?.resumeFollowingCursor()
        } else {
            hudController?.showNearCursor(followCursor: true)
        }

        // Suspend idle unload while recording and preload model in background
        Task {
            await self.engine.beginUse()
            do {
                try await self.engine.ensureLoaded()
            } catch {
                guard self.hudSessionToken == token, self.phase == .recording else { return }
                self.lastError = error.localizedDescription
            }
        }

        do {
            try recorder.start()
        } catch {
            Task {
                await self.endEngineUse()
            }
            showError(error.localizedDescription)
            return
        }

        recordingStartedAt = .now
        elapsedSeconds = 0
        levelHistory = Array(repeating: 0, count: 16)
        preTranscribedParts = []
        committedSampleOffset = 0
        preTranscribeFailed = false
        startElapsedTimer()
        phase = .recording
        startPreTranscribeLoop(token: token, fillerLevel: fillerLevel)
    }

    private static let preTranscribeMinSamples = 16_000 * 15   // 15s
    private static let preTranscribeMaxSamples = 16_000 * 24   // 24s (under 25s ASR cap)
    private static let silenceWindowSamples = 1_600            // 100ms at 16kHz
    private static let requiredSilenceWindows = 7              // 700ms continuous pause
    private static let silenceRmsThreshold: Float = 0.012

    /// For long recordings (>= 15s), finalizes chunks at natural pauses (>= 700ms silence)
    /// and transcribes them sequentially in the background so release-to-paste stays fast.
    private func startPreTranscribeLoop(token: Int, fillerLevel: FillerRemovalLevel) {
        preTranscribeTask?.cancel()
        preTranscribeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self,
                      self.hudSessionToken == token,
                      self.phase == .recording
                else { break }

                let total = self.recorder.sampleCount
                let uncommitted = total - self.committedSampleOffset
                guard uncommitted >= Self.preTranscribeMinSamples else { continue }

                // Scan from 12s after committedSampleOffset up to current end for a >=700ms pause
                let scanStart = self.committedSampleOffset + 16_000 * 12
                let tailSlice = self.recorder.copySamples(from: scanStart, to: total)
                let cutOffset: Int?
                if let relCut = Self.findNaturalPauseOffset(in: tailSlice) {
                    cutOffset = scanStart + relCut
                } else if uncommitted >= Self.preTranscribeMaxSamples {
                    // Approaching 25s limit with no long pause: cut at the quietest point in the last 4s
                    let fallbackStart = max(scanStart, total - 16_000 * 4)
                    let fallbackSlice = self.recorder.copySamples(from: fallbackStart, to: total)
                    cutOffset = fallbackStart + Self.findQuietestOffset(in: fallbackSlice)
                } else {
                    cutOffset = nil
                }

                guard let cut = cutOffset, cut > self.committedSampleOffset else { continue }
                let chunk = self.recorder.copySamples(from: self.committedSampleOffset, to: cut)
                let prevOffset = self.committedSampleOffset
                self.committedSampleOffset = cut

                self.isPreTranscribingChunk = true
                defer { self.isPreTranscribingChunk = false }
                do {
                    let raw = try await self.engine.transcribeRaw(
                        samples: chunk,
                        language: "ja",
                        fillerLevel: fillerLevel
                    )
                    guard self.hudSessionToken == token else { break }
                    if !raw.isEmpty {
                        self.preTranscribedParts.append(raw)
                    }
                } catch {
                    // Roll back and let final release path fall back to full transcription
                    if self.hudSessionToken == token {
                        self.committedSampleOffset = prevOffset
                        self.preTranscribeFailed = true
                    }
                    break
                }
                self.isPreTranscribingChunk = false
            }
        }
    }

    /// Returns the midpoint sample offset of the latest >=700ms low-RMS silence in `samples`, if any.
    private static func findNaturalPauseOffset(in samples: [Float]) -> Int? {
        let win = silenceWindowSamples
        let windowCount = samples.count / win
        guard windowCount >= requiredSilenceWindows else { return nil }

        var runStart: Int?
        var bestMid: Int?
        for w in 0..<windowCount {
            let base = w * win
            var energy: Float = 0
            for i in base..<(base + win) {
                let s = samples[i]
                energy += s * s
            }
            let rms = sqrt(energy / Float(win))
            if rms < silenceRmsThreshold {
                if runStart == nil { runStart = w }
                if let start = runStart, (w - start + 1) >= requiredSilenceWindows {
                    let midWindow = (start + w) / 2
                    bestMid = midWindow * win + win / 2
                }
            } else {
                runStart = nil
            }
        }
        return bestMid
    }

    private static func findQuietestOffset(in samples: [Float]) -> Int {
        let win = silenceWindowSamples
        let windowCount = samples.count / win
        guard windowCount > 0 else { return samples.count }

        var minEnergy: Float = .greatestFiniteMagnitude
        var bestOffset = samples.count
        for w in 0..<windowCount {
            let base = w * win
            var energy: Float = 0
            for i in base..<(base + win) {
                let s = samples[i]
                energy += s * s
            }
            if energy < minEnergy {
                minEnergy = energy
                bestOffset = base + win / 2
            }
        }
        return bestOffset
    }

    func handleTriggerUp() {
        if let downAt = quickEnterDownAt {
            // A delayed timer must never turn a long press into a submission.
            dismissReadyForEnter(sendEnter: ContinuousClock.now - downAt < Self.quickEnterHoldThreshold)
            return
        }
        guard phase == .preparing || phase == .recording else { return }
        stopElapsedTimer()
        let token = hudSessionToken
        let activePreTask = preTranscribeTask
        preTranscribeTask = nil
        if !isPreTranscribingChunk {
            activePreTask?.cancel()
        }
        let samples = recorder.stop()

        // Anchor HUD at release position and start clean 200ms collapse
        hudController?.stopFollowingCursor()
        collapseStart = .now
        phase = .transcribing

        // Ignore ultra-short accidental taps (< 0.15s at 16kHz), but still fold cleanly & resume idle timer
        guard samples.count >= 2_400 else {
            Task {
                await self.endEngineUse()
                await self.finishHUD()
            }
            return
        }

        let selectedFillerLevel = fillerLevel
        Task {
            defer {
                Task {
                    await self.endEngineUse()
                }
            }
            // Wait for any in-flight background chunk to finish so committedSampleOffset & parts are consistent
            await activePreTask?.value
            guard self.hudSessionToken == token else { return }

            do {
                let text: String
                if !self.preTranscribeFailed && self.committedSampleOffset > 0 && self.committedSampleOffset <= samples.count {
                    var allParts = self.preTranscribedParts
                    let tail = Array(samples[self.committedSampleOffset..<samples.count])
                    if tail.count >= 2_400 {
                        let tailRaw = try await self.engine.transcribeRaw(
                            samples: tail,
                            language: "ja",
                            fillerLevel: selectedFillerLevel
                        )
                        if !tailRaw.isEmpty {
                            allParts.append(tailRaw)
                        }
                    }
                    text = TranscribeEngine.finalizeTranscript(parts: allParts, fillerLevel: selectedFillerLevel)
                } else {
                    text = try await self.engine.transcribe(
                        samples: samples,
                        language: "ja",
                        fillerLevel: selectedFillerLevel
                    )
                }
                guard self.hudSessionToken == token else { return }
                let pasted = AutoPaster.paste(text)
                await finishHUD(offerQuickEnter: pasted)
            } catch {
                guard self.hudSessionToken == token else { return }
                showError(error.localizedDescription)
            }
        }
    }

    private func finishHUD(offerQuickEnter: Bool = false) async {
        if let start = collapseStart {
            let remaining = Self.collapseDuration - (ContinuousClock.now - start)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
        }
        guard phase == .transcribing else { return }

        guard offerQuickEnter, quickEnterGrace != .off else {
            returnToIdle()
            return
        }

        phase = .readyForEnter
        hudController?.setClickable(true)
        let deadline = ContinuousClock.now + quickEnterGrace.duration
        quickEnterTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.dismissReadyForEnter()
        }
    }

    private func dismissReadyForEnter(sendEnter: Bool = false) {
        guard phase == .readyForEnter else { return }
        quickEnterTask?.cancel()
        quickEnterTask = nil
        quickEnterDownAt = nil
        returnToIdle()
        if sendEnter { AutoPaster.postEnter() }
    }

    private func showError(_ message: String) {
        lastError = message
        phase = .error
        hudController?.stopFollowingCursor()
        hudController?.showNearCursor(followCursor: false)
        dismissTask?.cancel()
        dismissTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            if self.phase == .error { self.returnToIdle() }
        }
    }

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task {
            while !Task.isCancelled {
                if let start = self.recordingStartedAt {
                    let secs = Int((ContinuousClock.now - start).components.seconds)
                    if secs != self.elapsedSeconds {
                        self.elapsedSeconds = max(0, secs)
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func stopElapsedTimer() {
        timerTask?.cancel()
        timerTask = nil
    }
}
