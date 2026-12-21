import AppKit
import SwiftUI

private final class HUDHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class FloatingHUDController {
    private let panel: NSPanel
    private var mouseMonitor: Any?
    private var hideToken = 0
    // Generous padding around the pill so native Liquid Glass shadow is never clipped
    private let panelSize = NSSize(width: 200, height: 74)
    private let expandedPillWidth: CGFloat = 148

    init(state: AppState) {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // No window shadow: a borderless transparent panel would derive one from the
        // whole 200×74 alpha mask. Liquid Glass draws its own shape-matched shadow.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false

        let hosting = HUDHostingView(
            rootView: FloatingHUDView(state: state, expandedWidth: expandedPillWidth) { [weak state] in
                state?.handleQuickEnterTap()
            }
            .frame(width: panelSize.width, height: panelSize.height)
        )
        // Never let SwiftUI's changing ideal size (36pt ↔ 148pt pill) resize the panel.
        // A resizing window stays anchored at its bottom-left origin, which made the
        // pill drift sideways and look left-aligned during expand/collapse.
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: panelSize)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        self.panel = panel
    }

    func showNearCursor(followCursor: Bool) {
        hideToken += 1
        setClickable(false)
        positionNearCursor()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.10
            panel.animator().alphaValue = 1
        }

        if followCursor {
            startFollowingCursor()
        } else {
            stopFollowingCursor()
        }
    }

    func resumeFollowingCursor() {
        hideToken += 1
        setClickable(false)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        startFollowingCursor()
    }

    func setClickable(_ clickable: Bool) {
        panel.ignoresMouseEvents = !clickable
        panel.acceptsMouseMovedEvents = clickable
    }

    func stopFollowingCursor() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
    }

    func hide() {
        setClickable(false)
        stopFollowingCursor()
        hideToken += 1
        let token = hideToken
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, token == self.hideToken else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    private func startFollowingCursor() {
        stopFollowingCursor()
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.mouseMonitor != nil else { return }
                self.positionNearCursor()
            }
        }
    }

    private func positionNearCursor() {
        let mouse = NSEvent.mouseLocation
        // Place HUD below-right so the cursor sits directly above the red dot (16pt from left edge of expanded pill)
        let maxHalfW = expandedPillWidth / 2
        let centerX = mouse.x + (maxHalfW - 16)
        let centerY = mouse.y - 34

        var originX = centerX - panelSize.width / 2
        var originY = centerY - panelSize.height / 2

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            if originX + panelSize.width > visible.maxX - 8 {
                originX = visible.maxX - panelSize.width - 8
            }
            if originY < visible.minY + 8 {
                originY = mouse.y + 34 - panelSize.height / 2
            }
            originX = max(visible.minX + 8, originX)
            originY = min(visible.maxY - panelSize.height - 8, originY)
        }

        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
    }
}

private struct FloatingHUDView: View {
    let state: AppState
    let expandedWidth: CGFloat
    let onEnterClick: () -> Void

    @State private var isHoveringReturn = false

    private let compactWidth: CGFloat = 36
    private let pillHeight: CGFloat = 34

    private var isExpanded: Bool {
        state.phase == .recording
    }

    var body: some View {
        ZStack(alignment: .center) {
            if #available(macOS 26.0, *) {
                // Native Liquid Glass only. `.glassEffect` renders its own lensing,
                // specular edge highlight and shadow, so no custom stroke, overlay or
                // shadow is added on top (HIG: don't decorate glass with custom borders).
                pillContent
                    .glassEffect(.regular, in: .capsule)
            } else {
                pillContent
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
            }

            // Keep spinner, return & error icons pinned to the fixed panel center (outside the
            // animating-width capsule) so they never slide horizontally during collapse.
            if state.phase == .preparing || state.phase == .transcribing {
                HUDSpinner()
                    .transition(.opacity.animation(.easeOut(duration: 0.08)))
            } else if state.phase == .readyForEnter {
                Button(action: onEnterClick) {
                    ZStack {
                        Capsule()
                            .fill(Color.white.opacity(isHoveringReturn ? 0.18 : 0))
                        Image(systemName: "return.left")
                            .font(.system(size: 11, weight: isHoveringReturn ? .semibold : .medium))
                            .foregroundStyle(.primary.opacity(isHoveringReturn ? 1.0 : 0.78))
                            .scaleEffect(isHoveringReturn ? 1.06 : 1.0)
                    }
                    .frame(width: compactWidth, height: pillHeight, alignment: .center)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(state.canClickReturn)
                .disabled(!state.canClickReturn)
                .onChange(of: state.canClickReturn) { _, enabled in
                    if !enabled { isHoveringReturn = false }
                }
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.12)) {
                        isHoveringReturn = hovering && state.canClickReturn
                    }
                }
                .onDisappear {
                    isHoveringReturn = false
                }
                .accessibilityLabel("Return")
                .transition(.opacity.animation(.easeOut(duration: 0.12)))
            } else if state.phase == .error {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.system(size: 14))
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.20), value: isExpanded)
        // Pill is always pinned to the exact center of the fixed-size panel, so width
        // changes grow/shrink symmetrically around that center.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var pillContent: some View {
        ZStack {
            if state.phase == .recording {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color(nsColor: .systemRed))
                        .frame(width: 8, height: 8)
                    Text(formatTime(state.elapsedSeconds))
                        .font(.system(size: 12, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    ScrollingWaveformView(levels: state.levelHistory)
                        .frame(width: 62, height: 16)
                }
                .padding(.horizontal, 12)
                .frame(width: expandedWidth, alignment: .leading)
                .transition(
                    .asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.10).delay(0.06)),
                        removal: .opacity.animation(.easeIn(duration: 0.05))
                    )
                )
            }
        }
        .frame(width: isExpanded ? expandedWidth : compactWidth, height: pillHeight, alignment: .center)
        .clipShape(Capsule())
    }

    private func formatTime(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%d:%02d", m, s)
    }
}

/// Clean centered spinner. Driven by TimelineView (not a repeatForever animation),
/// so it can never pick up or leak position/size animations from the pill.
private struct HUDSpinner: View {
    private let size: CGFloat = 14
    private let period: Double = 0.9

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let angle = (t.truncatingRemainder(dividingBy: period) / period) * 360
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(angle), anchor: .center)
        }
        .frame(width: size, height: size)
        .transaction { $0.animation = nil }
    }
}

/// Scrolling 16-bar audio level history waveform (right-to-left).
private struct ScrollingWaveformView: View {
    let levels: [Float]
    private let minScale: CGFloat = 0.12

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(levels.indices, id: \.self) { idx in
                let level = levels[idx]
                let clamped = CGFloat(min(1, max(0, level)))
                let scaleY = minScale + (1 - minScale) * clamped
                let opacity = 0.3 + Double(clamped) * 0.55
                Capsule()
                    .fill(Color.primary.opacity(opacity))
                    .frame(width: 2, height: 16)
                    .scaleEffect(x: 1, y: scaleY, anchor: .center)
                    .animation(.easeOut(duration: 0.07), value: level)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .clipped()
    }
}
