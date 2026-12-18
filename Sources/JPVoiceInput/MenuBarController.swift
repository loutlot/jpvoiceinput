import AppKit
import Foundation

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let state: AppState
    private weak var modelStatusMenuItem: NSMenuItem?
    private var countdownTimer: Timer?

    init(state: AppState) {
        self.state = state
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "JPVoiceInput")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // Show onboarding entry at top only when setup is incomplete
        if state.needsSetup {
            let setupItem = NSMenuItem(title: "初期設定を完了…", action: #selector(openOnboarding), keyEquivalent: "")
            setupItem.target = self
            menu.addItem(setupItem)
            menu.addItem(.separator())
        }

        let statusItem = NSMenuItem(title: formattedModelStatus(), action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        self.modelStatusMenuItem = statusItem
        menu.addItem(statusItem)
        menu.addItem(.separator())

        if let err = state.lastError {
            let errItem = NSMenuItem(title: "エラー: \(err)", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
            menu.addItem(.separator())
        }

        // Trigger mode submenu
        let triggerMenu = NSMenu()
        for mode in TriggerMode.allCases {
            let item = NSMenuItem(title: mode.rawValue, action: #selector(selectTriggerMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (state.triggerMode == mode) ? .on : .off
            triggerMenu.addItem(item)
        }
        let triggerRoot = NSMenuItem(title: "トリガー（長押し）", action: nil, keyEquivalent: "")
        triggerRoot.submenu = triggerMenu
        menu.addItem(triggerRoot)

        // Filler removal level submenu
        let fillerMenu = NSMenu()
        for level in FillerRemovalLevel.allCases {
            let item = NSMenuItem(title: level.displayName, action: #selector(selectFillerLevel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = level.rawValue
            item.state = (state.fillerLevel == level) ? .on : .off
            fillerMenu.addItem(item)
        }
        let fillerRoot = NSMenuItem(title: "フィラー除去", action: nil, keyEquivalent: "")
        fillerRoot.submenu = fillerMenu
        menu.addItem(fillerRoot)

        // Quick-Enter grace window submenu (Off / 1.0s / 1.5s / 2.0s)
        let quickEnterMenu = NSMenu()
        for grace in QuickEnterGrace.allCases {
            let item = NSMenuItem(title: grace.displayName, action: #selector(selectQuickEnterGrace(_:)), keyEquivalent: "")
            item.target = self
            item.tag = grace.rawValue
            item.state = (state.quickEnterGrace == grace) ? .on : .off
            quickEnterMenu.addItem(item)
        }
        let quickEnterRoot = NSMenuItem(title: "入力後のタップで Enter", action: nil, keyEquivalent: "")
        quickEnterRoot.submenu = quickEnterMenu
        menu.addItem(quickEnterRoot)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "終了", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func openOnboarding() {
        state.openOnboarding()
    }

    func menuWillOpen(_ menu: NSMenu) {
        countdownTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.modelStatusMenuItem?.title = self.formattedModelStatus()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private func formattedModelStatus() -> String {
        if let deadline = state.modelUnloadDeadline {
            let remaining = Int(ceil(deadline.timeIntervalSinceNow))
            if remaining > 0 {
                let m = remaining / 60
                let s = remaining % 60
                return String(format: "モデル常駐中（あと %d:%02d で解放）", m, s)
            }
        }
        return "モデル未ロード"
    }

    @objc private func selectTriggerMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TriggerMode(rawValue: raw)
        else { return }
        state.setTriggerMode(mode)
    }

    @objc private func selectFillerLevel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let level = FillerRemovalLevel(rawValue: raw)
        else { return }
        state.setFillerLevel(level)
    }

    @objc private func selectQuickEnterGrace(_ sender: NSMenuItem) {
        guard let grace = QuickEnterGrace(rawValue: sender.tag) else { return }
        state.setQuickEnterGrace(grace)
    }

    @objc private func requestAccessibility() {
        state.requestAccessibility()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
