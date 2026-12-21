import AppKit
import CoreGraphics
import Foundation

@MainActor
enum AutoPaster {
    private struct SavedPasteboardItem {
        let types: [NSPasteboard.PasteboardType]
        let dataByType: [NSPasteboard.PasteboardType: Data]
    }

    private static var pendingRestore: (changeCount: Int, items: [SavedPasteboardItem])?

    static func paste(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let board = NSPasteboard.general
        let saved: [SavedPasteboardItem]
        if let pendingRestore, pendingRestore.changeCount == board.changeCount {
            saved = pendingRestore.items
        } else {
            saved = snapshot(board)
        }

        pendingRestore = nil
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            restore(saved, to: board)
            return false
        }
        let count = board.changeCount
        guard postKey(9, flags: .maskCommand) else {
            if board.changeCount == count { restore(saved, to: board) }
            return false
        }
        pendingRestore = (count, saved)
        Task {
            try? await Task.sleep(for: .milliseconds(380))
            guard let pending = pendingRestore, pending.changeCount == count else { return }
            pendingRestore = nil
            guard board.changeCount == count else { return }
            restore(pending.items, to: board)
        }
        return true
    }

    private static func snapshot(_ pasteboard: NSPasteboard) -> [SavedPasteboardItem] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    map[type] = data
                }
            }
            return SavedPasteboardItem(types: item.types, dataByType: map)
        }
    }

    private static func restore(_ items: [SavedPasteboardItem], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let pbItems: [NSPasteboardItem] = items.map { saved in
            let item = NSPasteboardItem()
            for type in saved.types {
                if let data = saved.dataByType[type] {
                    item.setData(data, forType: type)
                }
            }
            return item
        }
        pasteboard.writeObjects(pbItems)
    }

    /// Sends a plain Return/Enter keystroke to the frontmost app.
    static func postEnter() {
        _ = postKey(36, flags: [])
    }

    private static func postKey(_ key: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        else { return false }

        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
