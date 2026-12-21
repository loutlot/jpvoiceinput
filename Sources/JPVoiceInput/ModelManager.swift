import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class ModelManager {
    static let asrFileName = "Fun-ASR-MLT-Nano-2512-Q8_0.gguf"
    static let vadFileName = "silero-vad-v6.2-F32.gguf"

    static let defaultAsrDownloadURL = URL(string: "https://huggingface.co/handy-computer/Fun-ASR-MLT-Nano-2512-gguf/resolve/0b8f9c7bc545a219658aeb1dd4eeaa55d1cf89f3/Fun-ASR-MLT-Nano-2512-Q8_0.gguf")!
    static let defaultVadDownloadURL = URL(string: "https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/97bbd75179f535e4708bccdf61e9278b8b60dfc7/silero-vad-v6.2-F32.gguf")!

    private static let customAsrPathKey = "JPVoiceInput.customAsrModelPath"

    var asrModelPath: String?
    var vadModelPath: String?
    var isDownloading = false
    var downloadProgress: Double = 0
    var downloadError: String?

    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var downloadGeneration: Int = 0

    var hasAsrModel: Bool {
        guard let path = asrModelPath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    static var appSupportModelsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("JPVoiceInput/models", isDirectory: true)
    }

    init() {
        refreshPaths()
    }

    func refreshPaths() {
        let fm = FileManager.default
        let appSupportAsr = Self.appSupportModelsDir.appendingPathComponent(Self.asrFileName).path
        let appSupportVad = Self.appSupportModelsDir.appendingPathComponent(Self.vadFileName).path
        let legacyAsr = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata/speech/models/\(Self.asrFileName)").path
        let legacyVad = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata/speech/models/\(Self.vadFileName)").path

        if let custom = UserDefaults.standard.string(forKey: Self.customAsrPathKey),
           fm.fileExists(atPath: custom)
        {
            asrModelPath = custom
        } else if fm.fileExists(atPath: appSupportAsr) {
            asrModelPath = appSupportAsr
        } else if fm.fileExists(atPath: legacyAsr) {
            asrModelPath = legacyAsr
        } else {
            asrModelPath = nil
        }

        if fm.fileExists(atPath: appSupportVad) {
            vadModelPath = appSupportVad
        } else if fm.fileExists(atPath: legacyVad) {
            vadModelPath = legacyVad
        } else {
            vadModelPath = nil
        }
    }

    func chooseLocalModel() {
        let panel = NSOpenPanel()
        panel.title = "音声モデル (.gguf) を選択"
        panel.allowedContentTypes = [.data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.path, forKey: Self.customAsrPathKey)
            downloadError = nil
            refreshPaths()
        }
    }

    func startDownload() {
        guard !isDownloading else { return }
        downloadGeneration += 1
        let gen = downloadGeneration
        isDownloading = true
        downloadProgress = 0
        downloadError = nil

        downloadTask = Task {
            do {
                try FileManager.default.createDirectory(
                    at: Self.appSupportModelsDir,
                    withIntermediateDirectories: true
                )

                let asrDest = Self.appSupportModelsDir.appendingPathComponent(Self.asrFileName)
                if !Self.isNonEmptyFile(at: asrDest) {
                    try await downloadFile(
                        from: Self.defaultAsrDownloadURL,
                        to: asrDest,
                        generation: gen,
                        weightStart: 0.0,
                        weightSpan: 0.95
                    )
                } else if downloadGeneration == gen {
                    downloadProgress = 0.95
                }

                try Task.checkCancellation()

                let vadDest = Self.appSupportModelsDir.appendingPathComponent(Self.vadFileName)
                if !Self.isNonEmptyFile(at: vadDest) {
                    do {
                        try await downloadFile(
                            from: Self.defaultVadDownloadURL,
                            to: vadDest,
                            generation: gen,
                            weightStart: 0.95,
                            weightSpan: 0.05
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let urlError as URLError where urlError.code == .cancelled {
                        throw urlError
                    } catch {
                        // VAD is optional; ignore non-cancellation errors
                    }
                }

                try Task.checkCancellation()
                guard downloadGeneration == gen else { return }
                downloadProgress = 1.0
                isDownloading = false
                refreshPaths()
            } catch is CancellationError {
                guard downloadGeneration == gen else { return }
                isDownloading = false
                downloadProgress = 0
            } catch let urlError as URLError where urlError.code == .cancelled {
                guard downloadGeneration == gen else { return }
                isDownloading = false
                downloadProgress = 0
            } catch {
                guard downloadGeneration == gen else { return }
                isDownloading = false
                downloadError = error.localizedDescription
            }
        }
    }

    func cancelDownload() {
        downloadGeneration += 1
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        downloadProgress = 0
    }

    private static func isNonEmptyFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else { return false }
        return size.int64Value > 0
    }

    private func downloadFile(
        from url: URL,
        to destination: URL,
        generation: Int,
        weightStart: Double,
        weightSpan: Double
    ) async throws {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60

        let delegate = FileDownloadDelegate(
            destination: destination,
            onProgress: { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.downloadGeneration == generation else { return }
                    self.downloadProgress = weightStart + weightSpan * fraction
                }
            }
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.setContinuation(continuation)
                if Task.isCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?
    private var finished = false

    init(destination: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let pending = pendingResult {
            pendingResult = nil
            finished = true
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    private func resume(with result: Result<Void, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        if let cont = continuation {
            continuation = nil
            lock.unlock()
            cont.resume(with: result)
        } else {
            pendingResult = result
            lock.unlock()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let err = NSError(
                domain: "ModelManager",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "ダウンロードに失敗しました (HTTP \(http.statusCode))"]
            )
            resume(with: .failure(err))
            return
        }

        do {
            let fm = FileManager.default
            let tmpDest = destination.appendingPathExtension("part")
            if fm.fileExists(atPath: tmpDest.path) {
                try fm.removeItem(at: tmpDest)
            }
            try fm.moveItem(at: location, to: tmpDest)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tmpDest, to: destination)
            onProgress(1.0)
            resume(with: .success(()))
        } catch {
            resume(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            resume(with: .failure(error))
        } else {
            resume(with: .success(()))
        }
    }
}
