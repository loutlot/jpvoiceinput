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
        return Self.isNonEmptyFile(at: URL(fileURLWithPath: path))
    }

    static var appSupportModelsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("JPVoiceInput/models", isDirectory: true)
    }

    init() {
        refreshPaths()
    }

    func refreshPaths() {
        let legacy = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata/speech/models", isDirectory: true)
        func resolve(_ name: String, custom: String? = nil) -> String? {
            let candidates: [String?] = [custom, Self.appSupportModelsDir.appendingPathComponent(name).path,
                              legacy.appendingPathComponent(name).path]
            return candidates.compactMap { $0 }.first { Self.isNonEmptyFile(at: URL(fileURLWithPath: $0)) }
        }
        asrModelPath = resolve(Self.asrFileName, custom: UserDefaults.standard.string(forKey: Self.customAsrPathKey))
        vadModelPath = resolve(Self.vadFileName)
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
            defer {
                if downloadGeneration == gen {
                    downloadTask = nil
                    isDownloading = false
                }
            }
            do {
                try Task.checkCancellation()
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
                refreshPaths()
            } catch {
                guard downloadGeneration == gen else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    downloadProgress = 0
                } else {
                    downloadError = error.localizedDescription
                }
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
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              attrs[.type] as? FileAttributeType == .typeRegular,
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

        let delegate = FileDownloadDelegate { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.isDownloading, self.downloadGeneration == generation else { return }
                self.downloadProgress = max(self.downloadProgress, weightStart + weightSpan * fraction)
            }
        }
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(from: url, delegate: delegate)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: file) }
        try Task.checkCancellation()
        guard downloadGeneration == generation else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw NSError(domain: "ModelManager", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "ダウンロードに失敗しました (HTTP \(http.statusCode))"
            ])
        }
        guard Self.isNonEmptyFile(at: file) else { throw URLError(.zeroByteResource) }

        // Commit on the main actor after checking generation, without a shared .part file.
        if fm.fileExists(atPath: destination.path) {
            guard (try fm.attributesOfItem(atPath: destination.path))[.type] as? FileAttributeType == .typeRegular
            else { throw CocoaError(.fileWriteFileExists) }
            _ = try fm.replaceItemAt(destination, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: destination)
        }
    }
}

private final class FileDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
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

    // The async download API returns the temporary URL directly to the caller.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
