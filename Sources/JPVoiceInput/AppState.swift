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
    var quickEnterGrace: QuickEnterGrace = .oneSecond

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
                if AXIsProcessTrusted() && !self.triggerMonitor.isEventTapActive {
                    self.restartTriggerMonitor()
                } else {
                    self.triggerMonitor.reconcilePhysicalModifiers()
                }
            }
        }
    }

    /// Cleanly aborts any in-flight trigger/recording/quick-enter state without pasting or sending Enter.
    func handleTriggerCancel() {
        switch phase {
        case .preparing, .recording:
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
        startElapsedTimer()
        phase = .recording
    }

    func handleTriggerUp() {
        if let downAt = quickEnterDownAt {
            // A delayed timer must never turn a long press into a submission.
            dismissReadyForEnter(sendEnter: ContinuousClock.now - downAt < Self.quickEnterHoldThreshold)
            return
        }
        guard phase == .preparing || phase == .recording else { return }
        stopElapsedTimer()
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
            do {
                let text = try await engine.transcribe(
                    samples: samples,
                    language: "ja",
                    fillerLevel: selectedFillerLevel
                )
                let pasted = AutoPaster.paste(text)
                await finishHUD(offerQuickEnter: pasted)
            } catch {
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
