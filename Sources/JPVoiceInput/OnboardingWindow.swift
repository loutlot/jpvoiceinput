import AppKit
import ApplicationServices
import AVFoundation
import SwiftUI

@MainActor
final class OnboardingWindowController {
    private var window: NSWindow?
    private let state: AppState

    static let contentWidth: CGFloat = 440

    init(state: AppState) {
        self.state = state
    }

    func show() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = OnboardingView(state: state) { [weak self] in
            self?.close()
        }
        let hosting = NSHostingView(rootView: view)
        // Let the window track SwiftUI's fitting height (cards collapse as steps complete,
        // error text may appear) while the width stays fixed.
        hosting.sizingOptions = [.minSize, .maxSize, .intrinsicContentSize]

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 400),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // The in-content header already shows the app name, so hide the duplicate
        // window title and let the content run under the transparent titlebar.
        win.title = "JPVoiceInput 初期設定"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        // Kept above System Settings so the icon can be dragged into the Accessibility list.
        win.level = .floating
        win.collectionBehavior = [.moveToActiveSpace]
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }

    func close() {
        window?.close()
    }
}

private struct OnboardingView: View {
    let state: AppState
    let onClose: () -> Void

    @State private var micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var axGranted = AXIsProcessTrusted()
    @State private var pollTask: Task<Void, Never>?

    private var allReady: Bool {
        micGranted && axGranted && state.modelManager.hasAsrModel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
                .padding(.bottom, 4)

            // Step 1: Microphone
            StepCard(number: 1, title: "マイク権限", done: micGranted) {
                Button("マイクを許可…") {
                    AVCaptureDevice.requestAccess(for: .audio) { granted in
                        Task { @MainActor in
                            micGranted = granted
                        }
                    }
                }
            }

            // Step 2: Accessibility (drag the app icon into System Settings)
            StepCard(number: 2, title: "アクセシビリティ権限", done: axGranted) {
                HStack(alignment: .center, spacing: 12) {
                    DraggableAppIconView()
                        .frame(width: AppIconDragNSView.iconSide, height: AppIconDragNSView.iconSide)
                        .help("このアイコンをシステム設定の「アクセシビリティ」リストへドラッグ")

                    VStack(alignment: .leading, spacing: 6) {
                        Text("「システム設定」を開き、左のアイコンを「アクセシビリティ」のリストへドラッグして、スイッチをオンにしてください。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("システム設定を開く…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }

            // Step 3: Model (download or choose local)
            StepCard(number: 3, title: "音声モデル", done: state.modelManager.hasAsrModel) {
                VStack(alignment: .leading, spacing: 8) {
                    if state.modelManager.isDownloading {
                        HStack(spacing: 8) {
                            ProgressView(value: state.modelManager.downloadProgress)
                                .progressViewStyle(.linear)
                            Text(state.modelManager.downloadProgress, format: .percent.precision(.fractionLength(0)))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 40, alignment: .trailing)
                            Button("中止") {
                                state.modelManager.cancelDownload()
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Button("モデルをダウンロード") {
                                state.modelManager.startDownload()
                            }
                            Button("ローカルから選択…") {
                                state.modelManager.chooseLocalModel()
                                state.syncModelPaths()
                            }
                        }
                    }

                    if let err = state.modelManager.downloadError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack {
                Spacer()
                if allReady {
                    Button("完了") { finish() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("あとで") { finish() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(state.modelManager.isDownloading)
                }
            }
            .controlSize(.large)
            .padding(.top, 8)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .padding(.top, 36) // clears the transparent titlebar / traffic lights
        .frame(width: OnboardingWindowController.contentWidth, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            startPolling()
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            // App icons already carry their own shape and shadow; never clip them.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("JPVoiceInput へようこそ")
                    .font(.title2.weight(.semibold))
                Text("次の3つの準備が整うとすぐに使えます。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func finish() {
        state.syncModelPaths()
        onClose()
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                let currentMic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                let currentAx = AXIsProcessTrusted()
                if currentMic != micGranted { micGranted = currentMic }
                if currentAx != axGranted {
                    axGranted = currentAx
                    if currentAx {
                        state.restartTriggerMonitor()
                    }
                }
                state.modelManager.refreshPaths()
                state.syncModelPaths()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

private struct StepCard<Content: View>: View {
    let number: Int
    let title: String
    let done: Bool
    @ViewBuilder let content: () -> Content

    private static var cornerRadius: CGFloat { 12 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Group {
                    if done {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.green)
                    } else {
                        Image(systemName: "\(number).circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white, Color.accentColor)
                    }
                }
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

                Text(title)
                    .font(.headline)
                Spacer()
                if done {
                    Text("完了")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("ステップ\(number)、\(title)、\(done ? "完了" : "未完了")")

            if !done {
                content()
                    .padding(.leading, 28)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .quaternarySystemFill),
            in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        )
    }
}

/// Native AppKit dragging source so the .app bundle URL can be dragged into
/// System Settings > Privacy & Security > Accessibility.
private struct DraggableAppIconView: NSViewRepresentable {
    func makeNSView(context: Context) -> AppIconDragNSView {
        AppIconDragNSView()
    }

    func updateNSView(_ nsView: AppIconDragNSView, context: Context) {}

    /// Always report the fixed icon size, regardless of what SwiftUI proposes.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AppIconDragNSView, context: Context) -> CGSize? {
        CGSize(width: AppIconDragNSView.iconSide, height: AppIconDragNSView.iconSide)
    }
}

/// Draws the app icon itself instead of hosting an `NSImageView`.
///
/// `NSApp.applicationIconImage` reports a 512×512 (or larger) size, and an `NSImageView`
/// pinned to the edges exports that as its intrinsic content size, so Auto Layout /
/// SwiftUI blew the view (and the window) up to the full icon size. This view has a
/// fixed 40pt intrinsic size, required hugging/compression, and renders the icon into
/// its bounds, so both the on-screen icon and the drag image are exactly 40pt.
final class AppIconDragNSView: NSView, NSDraggingSource {
    static let iconSide: CGFloat = 40
    private static let dragThreshold: CGFloat = 3

    private var mouseDownEvent: NSEvent?
    private var isDragging = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(origin: frameRect.origin, size: NSSize(width: Self.iconSide, height: Self.iconSide)))
        for orientation in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            setContentHuggingPriority(.required, for: orientation)
            setContentCompressionResistancePriority(.required, for: orientation)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("JPVoiceInput アプリアイコン（ドラッグ可能）")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.iconSide, height: Self.iconSide)
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Self.drawIcon(in: iconRect, alpha: isDragging ? 0.35 : 1)
    }

    /// Square, centered rect at most `iconSide` — never larger than the icon box.
    private var iconRect: NSRect {
        let side = min(Self.iconSide, bounds.width, bounds.height)
        return NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
    }

    private static func drawIcon(in rect: NSRect, alpha: CGFloat) {
        NSGraphicsContext.current?.imageInterpolation = .high
        NSApp.applicationIconImage.draw(
            in: rect,
            from: .zero,
            operation: .sourceOver,
            fraction: alpha,
            respectFlipped: true,
            hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
        )
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        // Start the drag only once the pointer actually moves, so a plain click is inert.
        mouseDownEvent = event
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownEvent = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownEvent else { return }
        let a = start.locationInWindow
        let b = event.locationInWindow
        guard hypot(b.x - a.x, b.y - a.y) >= Self.dragThreshold else { return }
        mouseDownEvent = nil

        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        let rect = iconRect
        let preview = NSImage(size: rect.size, flipped: false) { drawRect in
            Self.drawIcon(in: drawRect, alpha: 1)
            return true
        }
        // Drag frame matches the on-screen icon exactly, so the preview lifts in place.
        item.setDraggingFrame(rect, contents: preview)
        let session = beginDraggingSession(with: [item], event: start, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        isDragging = true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDragging = false
    }
}
