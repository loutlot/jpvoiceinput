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
                if !FileManager.default.fileExists(atPath: asrDest.path) {
                    try await downloadFile(from: Self.defaultAsrDownloadURL, to: asrDest, weightStart: 0.0, weightSpan: 0.95)
                }

                let vadDest = Self.appSupportModelsDir.appendingPathComponent(Self.vadFileName)
                if !FileManager.default.fileExists(atPath: vadDest.path) {
                    try? await downloadFile(from: Self.defaultVadDownloadURL, to: vadDest, weightStart: 0.95, weightSpan: 0.05)
                }

                downloadProgress = 1.0
                isDownloading = false
                refreshPaths()
            } catch {
                isDownloading = false
                downloadError = error.localizedDescription
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
    }

    private func downloadFile(from url: URL, to destination: URL, weightStart: Double, weightSpan: Double) async throws {
        let delegate = DownloadProgressDelegate { [weak self] fraction in
            Task { @MainActor in
                self?.downloadProgress = weightStart + weightSpan * fraction
            }
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (tempURL, response) = try await session.download(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "ModelManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "ダウンロードに失敗しました (\(url.lastPathComponent))"])
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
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
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
