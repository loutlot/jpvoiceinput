import CTranscribe
import Darwin
import Foundation

enum TranscribeEngineError: LocalizedError {
    case libraryNotFound(String)
    case symbolNotFound(String)
    case modelNotFound(String)
    case backendInitFailed(Int32)
    case modelOpenFailed(Int32)
    case transcriptionFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .libraryNotFound(let path):
            return "libtranscribe.dylib not found at \(path)"
        case .symbolNotFound(let name):
            return "Missing symbol in libtranscribe.dylib: \(name)"
        case .modelNotFound(let path):
            return "Model file not found at \(path)"
        case .backendInitFailed(let code):
            return "Backend init failed (status \(code))"
        case .modelOpenFailed(let code):
            return "Model open failed (status \(code))"
        case .transcriptionFailed(let code):
            return "Transcription failed (status \(code))"
        }
    }
}

actor TranscribeEngine {
    static func resolveDefaultLibraryDir() -> String {
        if let frameworks = Bundle.main.privateFrameworksPath {
            let bundled = (frameworks as NSString).appendingPathComponent("libtranscribe.dylib")
            if FileManager.default.fileExists(atPath: bundled) {
                return frameworks
            }
        }
        if let envDir = ProcessInfo.processInfo.environment["TRANSCRIBE_LIB_DIR"], !envDir.isEmpty {
            return envDir
        }
        return "/usr/local/lib"
    }

    static let defaultLibraryDir = resolveDefaultLibraryDir()
    static let defaultModelPath = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        .appendingPathComponent("JPVoiceInput/models/Fun-ASR-MLT-Nano-2512-Q8_0.gguf").path
    static let defaultVadModelPath = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        .appendingPathComponent("JPVoiceInput/models/silero-vad-v6.2-F32.gguf").path

    private typealias FnBackendInitParamsInit = @convention(c) (UnsafeMutablePointer<transcribe_backend_init_params>) -> Void
    private typealias FnInitBackendsEx = @convention(c) (UnsafePointer<transcribe_backend_init_params>) -> transcribe_status
    private typealias FnModelLoadParamsInit = @convention(c) (UnsafeMutablePointer<transcribe_model_load_params>) -> Void
    private typealias FnSessionParamsInit = @convention(c) (UnsafeMutablePointer<transcribe_session_params>) -> Void
    private typealias FnOpen = @convention(c) (
        UnsafePointer<CChar>,
        UnsafePointer<transcribe_model_load_params>,
        UnsafePointer<transcribe_session_params>,
        UnsafeMutablePointer<OpaquePointer?>
    ) -> transcribe_status
    private typealias FnClose = @convention(c) (OpaquePointer?) -> Void
    private typealias FnRunParamsInit = @convention(c) (UnsafeMutablePointer<transcribe_run_params>) -> Void
    private typealias FnRun = @convention(c) (
        OpaquePointer?,
        UnsafePointer<Float>,
        Int32,
        UnsafePointer<transcribe_run_params>
    ) -> transcribe_status
    private typealias FnFullText = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    private typealias FnModelLoadFile = @convention(c) (
        UnsafePointer<CChar>,
        UnsafePointer<transcribe_model_load_params>,
        UnsafeMutablePointer<OpaquePointer?>
    ) -> transcribe_status
    private typealias FnModelFree = @convention(c) (OpaquePointer?) -> Void
    private typealias FnVadSessionParamsInit = @convention(c) (UnsafeMutablePointer<transcribe_vad_session_params>) -> Void
    private typealias FnVadSessionInit = @convention(c) (
        OpaquePointer?,
        UnsafePointer<transcribe_vad_session_params>,
        UnsafeMutablePointer<OpaquePointer?>
    ) -> transcribe_status
    private typealias FnVadSessionFree = @convention(c) (OpaquePointer?) -> Void
    private typealias FnVadParamsInit = @convention(c) (UnsafeMutablePointer<transcribe_vad_params>) -> Void
    private typealias FnVadRun = @convention(c) (
        OpaquePointer?,
        UnsafePointer<Float>,
        Int32,
        UnsafePointer<transcribe_vad_params>
    ) -> transcribe_status
    private typealias FnVadResultInit = @convention(c) (UnsafeMutablePointer<transcribe_vad_result>) -> Void
    private typealias FnVadGetResult = @convention(c) (OpaquePointer?, UnsafeMutablePointer<transcribe_vad_result>) -> transcribe_status
    private typealias FnVadSegmentInit = @convention(c) (UnsafeMutablePointer<transcribe_vad_segment>) -> Void
    private typealias FnVadGetSegment = @convention(c) (OpaquePointer?, Int32, UnsafeMutablePointer<transcribe_vad_segment>) -> transcribe_status

    private let libraryDir: String
    private var modelPath: String
    private var vadModelPath: String
    private let idleUnloadSeconds: TimeInterval

    private var libHandle: UnsafeMutableRawPointer?
    private var backendsInitialized = false
    private var session: OpaquePointer?
    private var vadModel: OpaquePointer?
    private var vadSession: OpaquePointer?
    private var loadingTask: Task<Void, Error>?
    private var idleUnloadTask: Task<Void, Never>?
    private var idleUnloadDeadline: Date?
    private var activeUseCount = 0

    private var fnBackendInitParamsInit: FnBackendInitParamsInit?
    private var fnInitBackendsEx: FnInitBackendsEx?
    private var fnModelLoadParamsInit: FnModelLoadParamsInit?
    private var fnSessionParamsInit: FnSessionParamsInit?
    private var fnOpen: FnOpen?
    private var fnClose: FnClose?
    private var fnRunParamsInit: FnRunParamsInit?
    private var fnRun: FnRun?
    private var fnFullText: FnFullText?
    private var fnModelLoadFile: FnModelLoadFile?
    private var fnModelFree: FnModelFree?
    private var fnVadSessionParamsInit: FnVadSessionParamsInit?
    private var fnVadSessionInit: FnVadSessionInit?
    private var fnVadSessionFree: FnVadSessionFree?
    private var fnVadParamsInit: FnVadParamsInit?
    private var fnVadRun: FnVadRun?
    private var fnVadResultInit: FnVadResultInit?
    private var fnVadGetResult: FnVadGetResult?
    private var fnVadSegmentInit: FnVadSegmentInit?
    private var fnVadGetSegment: FnVadGetSegment?

    init(
        libraryDir: String = TranscribeEngine.defaultLibraryDir,
        modelPath: String = TranscribeEngine.defaultModelPath,
        vadModelPath: String = TranscribeEngine.defaultVadModelPath,
        idleUnloadSeconds: TimeInterval = 300
    ) {
        self.libraryDir = libraryDir
        self.modelPath = modelPath
        self.vadModelPath = vadModelPath
        self.idleUnloadSeconds = idleUnloadSeconds
    }

    var unloadDeadline: Date? {
        session != nil ? idleUnloadDeadline : nil
    }

    func updateModelPaths(asrPath: String?, vadPath: String?) {
        if let asrPath, asrPath != modelPath {
            unloadModel()
            modelPath = asrPath
        }
        if let vadPath, vadPath != vadModelPath {
            vadModelPath = vadPath
        }
    }

    /// Suspends idle unloading while a recording or transcription is active.
    func beginUse() {
        activeUseCount += 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        idleUnloadDeadline = nil
    }

    /// Resumes idle unloading once all active uses finish.
    func endUse() {
        activeUseCount = max(0, activeUseCount - 1)
        if activeUseCount == 0 && session != nil {
            scheduleIdleUnload()
        }
    }

    /// Ensures the model is loaded in memory (safe to call concurrently; deduplicates in-flight loads).
    func ensureLoaded() async throws {
        if session != nil {
            return
        }

        if let existing = loadingTask {
            try await existing.value
            return
        }

        let task = Task {
            try self.loadModelSync()
        }
        loadingTask = task
        do {
            try await task.value
            loadingTask = nil
            if activeUseCount == 0 {
                scheduleIdleUnload()
            }
        } catch {
            loadingTask = nil
            throw error
        }
    }

    /// Transcribes 16kHz mono Float32 PCM samples. Automatically loads the model if needed.
    func transcribe(
        samples: [Float],
        language: String? = "ja",
        fillerLevel: FillerRemovalLevel = .strong
    ) async throws -> String {
        let raw = try await transcribeRaw(samples: samples, language: language, fillerLevel: fillerLevel)
        return Self.finalizeTranscript(parts: [raw], fillerLevel: fillerLevel)
    }

    /// Transcribes 16kHz mono Float32 PCM samples and returns the raw (un-cleaned) text.
    /// Used both for full-recording transcription and for background pre-transcription of finalized chunks.
    func transcribeRaw(
        samples: [Float],
        language: String? = "ja",
        fillerLevel: FillerRemovalLevel = .strong
    ) async throws -> String {
        guard !samples.isEmpty else { return "" }
        beginUse()
        defer { endUse() }
        try await ensureLoaded()

        guard let session,
              let fnRunParamsInit,
              let fnRun,
              let fnFullText
        else {
            throw TranscribeEngineError.modelOpenFailed(-1)
        }

        // Filter silence & split into VAD-aligned <=25s chunks so long recordings (e.g. 10 min) never overflow ASR
        let chunks = extractSpeechChunksWithVad(samples)
        guard !chunks.isEmpty else {
            return ""
        }

        var parts: [String] = []
        parts.reserveCapacity(chunks.count)
        var lastError: Error?
        var succeededCount = 0

        for chunk in chunks {
            try Task.checkCancellation()
            do {
                let part = try transcribeChunkWithRetry(
                    chunk[...],
                    depth: 0,
                    session: session,
                    fnRunParamsInit: fnRunParamsInit,
                    fnRun: fnRun,
                    fnFullText: fnFullText,
                    language: language,
                    fillerLevel: fillerLevel
                )
                succeededCount += 1
                if !part.isEmpty {
                    parts.append(part)
                }
            } catch {
                lastError = error
            }
        }

        if succeededCount == 0, let lastError {
            throw lastError
        }

        return Self.joinTranscriptParts(parts).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Joins raw chunk transcripts in order and runs Japanese post-processing once across the full text.
    static func finalizeTranscript(parts: [String], fillerLevel: FillerRemovalLevel) -> String {
        let raw = joinTranscriptParts(parts).trimmingCharacters(in: .whitespacesAndNewlines)
        return JapaneseFillerFilter.clean(raw, level: fillerLevel)
    }

    private static let maxRetryDepth = 4
    private static let minSplitSamples = 16_000 // 1 second at 16kHz

    private static func joinTranscriptParts(_ parts: [String]) -> String {
        var result = ""
        for part in parts where !part.isEmpty {
            if let last = result.last, let first = part.first,
               last.isASCII && (last.isLetter || last.isNumber),
               first.isASCII && (first.isLetter || first.isNumber)
            {
                result.append(" ")
            }
            result.append(part)
        }
        return result
    }

    private func transcribeChunkWithRetry(
        _ chunk: ArraySlice<Float>,
        depth: Int,
        session: OpaquePointer,
        fnRunParamsInit: FnRunParamsInit,
        fnRun: FnRun,
        fnFullText: FnFullText,
        language: String?,
        fillerLevel: FillerRemovalLevel
    ) throws -> String {
        guard !chunk.isEmpty else { return "" }

        var runParams = transcribe_run_params()
        fnRunParamsInit(&runParams)
        runParams.task = Int32(TRANSCRIBE_TASK_TRANSCRIBE)
        runParams.timestamps = Int32(TRANSCRIBE_TIMESTAMPS_NONE)
        runParams.pnc = Int32(TRANSCRIBE_PNC_MODE_DEFAULT)
        runParams.itn = Int32(fillerLevel == .none ? TRANSCRIBE_ITN_MODE_DEFAULT : 2) // 2 = TRANSCRIBE_ITN_MODE_ON
        runParams.diarize = Int32(TRANSCRIBE_DIARIZE_MODE_OFF)

        let status: transcribe_status = chunk.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return -1 }
            if let lang = language, !lang.isEmpty {
                return lang.withCString { cLang in
                    runParams.language = cLang
                    return fnRun(session, base, Int32(buf.count), &runParams)
                }
            } else {
                runParams.language = nil
                return fnRun(session, base, Int32(buf.count), &runParams)
            }
        }

        if status == TRANSCRIBE_OK {
            guard let cText = fnFullText(session) else { return "" }
            return String(cString: cText).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // INPUT_TOO_SHORT (21): treat as silence
        if status == 21 {
            return ""
        }

        // INPUT_TOO_LONG (17), OUTPUT_TRUNCATED (18), OUTPUT_REPETITION (19): split in half and retry
        let isSplittableError = (status == 17 || status == 18 || status == 19)
        if isSplittableError {
            try Task.checkCancellation()
            guard chunk.count > Self.minSplitSamples, depth < Self.maxRetryDepth else {
                // Skip unrecoverable tiny/noisy piece instead of discarding the entire transcript
                return ""
            }
            let mid = chunk.startIndex + chunk.count / 2
            let left = try transcribeChunkWithRetry(
                chunk[chunk.startIndex..<mid],
                depth: depth + 1,
                session: session,
                fnRunParamsInit: fnRunParamsInit,
                fnRun: fnRun,
                fnFullText: fnFullText,
                language: language,
                fillerLevel: fillerLevel
            )
            let right = try transcribeChunkWithRetry(
                chunk[mid..<chunk.endIndex],
                depth: depth + 1,
                session: session,
                fnRunParamsInit: fnRunParamsInit,
                fnRun: fnRun,
                fnFullText: fnFullText,
                language: language,
                fillerLevel: fillerLevel
            )
            return Self.joinTranscriptParts([left, right])
        }

        throw TranscribeEngineError.transcriptionFailed(status)
    }

    func unloadModel() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        idleUnloadDeadline = nil
        if let session, let fnClose {
            fnClose(session)
        }
        session = nil
        if let vadSession, let fnVadSessionFree {
            fnVadSessionFree(vadSession)
        }
        vadSession = nil
        if let vadModel, let fnModelFree {
            fnModelFree(vadModel)
        }
        vadModel = nil
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let timeout = idleUnloadSeconds
        guard timeout > 0 else {
            idleUnloadDeadline = nil
            return
        }
        idleUnloadDeadline = Date().addingTimeInterval(timeout)

        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.unloadModel()
        }
    }

    private func loadLibraryIfNeeded() throws {
        if libHandle != nil { return }

        let dylibPath = (libraryDir as NSString).appendingPathComponent("libtranscribe.dylib")
        guard FileManager.default.fileExists(atPath: dylibPath) else {
            throw TranscribeEngineError.libraryNotFound(dylibPath)
        }

        // Preload ggml sibling dylibs so @rpath resolves cleanly
        for dep in ["libggml-base.dylib", "libggml-cpu.dylib", "libggml-metal.dylib", "libggml.dylib"] {
            let depPath = (libraryDir as NSString).appendingPathComponent(dep)
            if FileManager.default.fileExists(atPath: depPath) {
                _ = dlopen(depPath, RTLD_NOW | RTLD_GLOBAL)
            }
        }

        guard let handle = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            throw TranscribeEngineError.libraryNotFound("\(dylibPath): \(err)")
        }

        func loadSym<T>(_ name: String, as type: T.Type) throws -> T {
            guard let sym = dlsym(handle, name) else {
                throw TranscribeEngineError.symbolNotFound(name)
            }
            return unsafeBitCast(sym, to: type)
        }

        fnBackendInitParamsInit = try loadSym("transcribe_backend_init_params_init", as: FnBackendInitParamsInit.self)
        fnInitBackendsEx = try loadSym("transcribe_init_backends_ex", as: FnInitBackendsEx.self)
        fnModelLoadParamsInit = try loadSym("transcribe_model_load_params_init", as: FnModelLoadParamsInit.self)
        fnSessionParamsInit = try loadSym("transcribe_session_params_init", as: FnSessionParamsInit.self)
        fnOpen = try loadSym("transcribe_open", as: FnOpen.self)
        fnClose = try loadSym("transcribe_close", as: FnClose.self)
        fnRunParamsInit = try loadSym("transcribe_run_params_init", as: FnRunParamsInit.self)
        fnRun = try loadSym("transcribe_run", as: FnRun.self)
        fnFullText = try loadSym("transcribe_full_text", as: FnFullText.self)

        // Optional Silero VAD symbols
        fnModelLoadFile = dlsym(handle, "transcribe_model_load_file").map { unsafeBitCast($0, to: FnModelLoadFile.self) }
        fnModelFree = dlsym(handle, "transcribe_model_free").map { unsafeBitCast($0, to: FnModelFree.self) }
        fnVadSessionParamsInit = dlsym(handle, "transcribe_vad_session_params_init").map { unsafeBitCast($0, to: FnVadSessionParamsInit.self) }
        fnVadSessionInit = dlsym(handle, "transcribe_vad_session_init").map { unsafeBitCast($0, to: FnVadSessionInit.self) }
        fnVadSessionFree = dlsym(handle, "transcribe_vad_session_free").map { unsafeBitCast($0, to: FnVadSessionFree.self) }
        fnVadParamsInit = dlsym(handle, "transcribe_vad_params_init").map { unsafeBitCast($0, to: FnVadParamsInit.self) }
        fnVadRun = dlsym(handle, "transcribe_vad_run").map { unsafeBitCast($0, to: FnVadRun.self) }
        fnVadResultInit = dlsym(handle, "transcribe_vad_result_init").map { unsafeBitCast($0, to: FnVadResultInit.self) }
        fnVadGetResult = dlsym(handle, "transcribe_vad_get_result").map { unsafeBitCast($0, to: FnVadGetResult.self) }
        fnVadSegmentInit = dlsym(handle, "transcribe_vad_segment_init").map { unsafeBitCast($0, to: FnVadSegmentInit.self) }
        fnVadGetSegment = dlsym(handle, "transcribe_vad_get_segment").map { unsafeBitCast($0, to: FnVadGetSegment.self) }

        libHandle = handle
    }

    private func loadModelSync() throws {
        try loadLibraryIfNeeded()

        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw TranscribeEngineError.modelNotFound(modelPath)
        }

        if !backendsInitialized,
           let fnBackendInitParamsInit,
           let fnInitBackendsEx
        {
            var backendParams = transcribe_backend_init_params()
            fnBackendInitParamsInit(&backendParams)
            let status = libraryDir.withCString { cDir in
                backendParams.artifact_dir = cDir
                return fnInitBackendsEx(&backendParams)
            }
            guard status == TRANSCRIBE_OK else {
                throw TranscribeEngineError.backendInitFailed(status)
            }
            backendsInitialized = true
        }

        guard let fnModelLoadParamsInit,
              let fnSessionParamsInit,
              let fnOpen
        else {
            throw TranscribeEngineError.symbolNotFound("transcribe_open")
        }

        var modelParams = transcribe_model_load_params()
        fnModelLoadParamsInit(&modelParams)
        modelParams.backend = Int32(TRANSCRIBE_BACKEND_AUTO)
        modelParams.no_mmap = false

        var sessionParams = transcribe_session_params()
        fnSessionParamsInit(&sessionParams)
        sessionParams.n_threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 2)))

        var newSession: OpaquePointer?
        let status = modelPath.withCString { cPath in
            fnOpen(cPath, &modelParams, &sessionParams, &newSession)
        }
        guard status == TRANSCRIBE_OK, let opened = newSession else {
            throw TranscribeEngineError.modelOpenFailed(status)
        }

        session = opened
        loadVadIfAvailable()
    }

    private func loadVadIfAvailable() {
        guard vadSession == nil,
              FileManager.default.fileExists(atPath: vadModelPath),
              let fnModelLoadParamsInit,
              let fnModelLoadFile,
              let fnVadSessionParamsInit,
              let fnVadSessionInit
        else { return }

        var vadLoadParams = transcribe_model_load_params()
        fnModelLoadParamsInit(&vadLoadParams)
        vadLoadParams.backend = Int32(TRANSCRIBE_BACKEND_CPU)
        vadLoadParams.no_mmap = false

        var loadedVadModel: OpaquePointer?
        let modelStatus = vadModelPath.withCString { cPath in
            fnModelLoadFile(cPath, &vadLoadParams, &loadedVadModel)
        }
        guard modelStatus == TRANSCRIBE_OK, let m = loadedVadModel else { return }

        var vadSessParams = transcribe_vad_session_params()
        fnVadSessionParamsInit(&vadSessParams)
        vadSessParams.n_threads = 1

        var loadedVadSess: OpaquePointer?
        let sessStatus = fnVadSessionInit(m, &vadSessParams, &loadedVadSess)
        guard sessStatus == TRANSCRIBE_OK, let s = loadedVadSess else {
            fnModelFree?(m)
            return
        }

        vadModel = m
        vadSession = s
    }

    private static let maxChunkSamples = 16_000 * 25 // 25 seconds at 16kHz

    private func sliceIntoBoundedChunks(_ samples: [Float]) -> [[Float]] {
        guard samples.count > Self.maxChunkSamples else {
            return samples.isEmpty ? [] : [samples]
        }
        var chunks: [[Float]] = []
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + Self.maxChunkSamples)
            chunks.append(Array(samples[offset..<end]))
            offset = end
        }
        return chunks
    }

    private func extractSpeechChunksWithVad(_ samples: [Float]) -> [[Float]] {
        guard let vadSession,
              let fnVadParamsInit,
              let fnVadRun,
              let fnVadResultInit,
              let fnVadGetResult,
              let fnVadSegmentInit,
              let fnVadGetSegment
        else {
            return sliceIntoBoundedChunks(samples)
        }

        var params = transcribe_vad_params()
        fnVadParamsInit(&params)
        params.threshold = 0.42
        params.neg_threshold = 0.25
        params.min_speech_ms = 120
        params.min_silence_ms = 200
        params.speech_pad_ms = 250
        params.max_speech_ms = 24_000

        let runStatus: transcribe_status = samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return -1 }
            return fnVadRun(vadSession, base, Int32(buf.count), &params)
        }
        guard runStatus == TRANSCRIBE_OK else {
            return sliceIntoBoundedChunks(samples)
        }

        var result = transcribe_vad_result()
        fnVadResultInit(&result)
        guard fnVadGetResult(vadSession, &result) == TRANSCRIBE_OK else {
            return sliceIntoBoundedChunks(samples)
        }

        let nSegments = Int(result.n_segments)
        guard nSegments > 0 else {
            return [] // Pure silence / breath only -> skip ASR
        }

        // Pack VAD speech segments into <=25s chunks aligned to natural silence boundaries
        var chunks: [[Float]] = []
        var current: [Float] = []
        var lastEnd = 0

        for i in 0..<nSegments {
            var seg = transcribe_vad_segment()
            fnVadSegmentInit(&seg)
            guard fnVadGetSegment(vadSession, Int32(i), &seg) == TRANSCRIBE_OK else { continue }
            let clampedStart = max(0, min(samples.count, Int(seg.start_sample)))
            let start = max(clampedStart, lastEnd) // Prevent padded VAD overlap from duplicating words
            let end = max(start, min(samples.count, Int(seg.end_sample)))
            let segLen = end - start
            guard segLen > 0 else { continue }
            lastEnd = end

            if segLen > Self.maxChunkSamples {
                if !current.isEmpty {
                    chunks.append(current)
                    current = []
                }
                var offset = start
                while offset < end {
                    let sliceEnd = min(end, offset + Self.maxChunkSamples)
                    chunks.append(Array(samples[offset..<sliceEnd]))
                    offset = sliceEnd
                }
            } else {
                if !current.isEmpty && current.count + segLen > Self.maxChunkSamples {
                    chunks.append(current)
                    current = []
                }
                current.append(contentsOf: samples[start..<end])
            }
        }

        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }
}
