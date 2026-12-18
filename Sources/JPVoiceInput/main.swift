import AppKit
import AVFoundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private var menuBarController: MenuBarController?
    private var hudController: FloatingHUDController?
    private var onboardingController: OnboardingWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate instances (two overlapping CGEventTaps can conflict on mouse/keyboard events)
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)

        let hud = FloatingHUDController(state: state)
        self.hudController = hud
        state.attachHUD(hud)

        let onboarding = OnboardingWindowController(state: state)
        self.onboardingController = onboarding
        state.attachOnboarding(onboarding)

        self.menuBarController = MenuBarController(state: state)

        state.startServices()
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.triggerMonitor.stop()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
