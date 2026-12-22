import ApplicationServices
import CoreGraphics
import Darwin
import IOKit
import IOKit.hidsystem
import Foundation

enum TriggerMode: String, CaseIterable, Sendable {
    case threeFingerAndRightOption = "3本指クリック + 右Option"
    case threeFingerOnly = "3本指クリックのみ"
    case rightOptionOnly = "右Optionのみ"
    case fnKeyOnly = "Fnキーのみ"

    var allowsThreeFinger: Bool {
        self == .threeFingerAndRightOption || self == .threeFingerOnly
    }
}

/// Monitors 3-finger trackpad click-hold (via MultitouchSupport.framework + CGEventTap)
/// and optional keyboard hold triggers (Right Option / Fn).
final class TriggerMonitor: @unchecked Sendable {
    private typealias MTDeviceRef = UnsafeMutableRawPointer
    private typealias MTContactCallback = @convention(c) (
        MTDeviceRef?,
        UnsafeMutableRawPointer?,
        Int32,
        Double,
        Int32
    ) -> Int32
    private typealias FnMTDeviceCreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias FnMTRegisterContactFrameCallback = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias FnMTDeviceStart = @convention(c) (MTDeviceRef, Int32) -> Void
    private typealias FnMTDeviceStop = @convention(c) (MTDeviceRef) -> Void

    // The C callback has no context parameter. Never hold this lock across MT calls.
    private static let callbackLock = NSLock()
    private nonisolated(unsafe) static weak var sharedForCallbacks: TriggerMonitor?

    private struct Contacts {
        var count: Int32 = 0
        var updatedAt = ContinuousClock.now
        var tapStart: ContinuousClock.Instant?
    }

    private let lock = NSLock()
    private var contacts: [UInt: Contacts] = [:]
    private var activeSource: ActiveSource?
    private var mode: TriggerMode = .threeFingerAndRightOption

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    // Lifecycle operations run on the main thread. Keep the framework loaded for process lifetime.
    private var reconnectTask: Task<Void, Never>?
    private var enumerationRetries = 0
    private var registryIDs: Set<UInt64>?
    private var mtDeviceList: CFArray?
    private var fnUnregister: FnMTRegisterContactFrameCallback?
    private var mtHandle: UnsafeMutableRawPointer?
    private var mtDevices: [MTDeviceRef] = []
    private var fnMTDeviceStop: FnMTDeviceStop?

    private enum ActiveSource {
        case threeFingerClick
        case rightOption
        case fnKey
    }

    var onTriggerDown: (@Sendable () -> Void)?
    var onTriggerUp: (@Sendable () -> Void)?
    var onTriggerCancel: (@Sendable () -> Void)?
    var onThreeFingerTap: (@Sendable () -> Void)?

    var isEventTapActive: Bool {
        guard let tap = eventTap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func setMode(_ newMode: TriggerMode) {
        lock.lock()
        if mode != newMode { contacts.removeAll() }
        mode = newMode
        lock.unlock()
    }

    @discardableResult
    func start() -> Bool {
        if eventTap != nil { return restartEventTap() }
        registryIDs = Self.multitouchRegistryIDs()
        startMultitouchIfAvailable()
        return startEventTap()
    }

    /// Re-creates only the CGEventTap (without tearing down MultitouchSupport).
    @discardableResult
    func restartEventTap() -> Bool {
        stopEventTapOnly()
        resetActiveState()
        return startEventTap()
    }

    private func resetActiveState(notifyCancellation: Bool = false) {
        lock.lock()
        let wasActive = activeSource != nil
        activeSource = nil
        contacts.removeAll()
        lock.unlock()
        if notifyCancellation && wasActive { onTriggerCancel?() }
    }

    // maskAlternate alone stays set while the left Option key is held.
    private static func rightOptionHeld(_ flags: CGEventFlags) -> Bool {
        let right = UInt64(NX_DEVICERALTKEYMASK)
        let left = UInt64(NX_DEVICELALTKEYMASK)
        return flags.contains(.maskAlternate) &&
            (flags.rawValue & (left | right) == 0 || flags.rawValue & right != 0)
    }

    /// Recover from a missing flagsChanged or leftMouseUp without submitting a recording.
    func reconcilePhysicalTriggers() {
        lock.lock()
        let active = activeSource
        lock.unlock()

        guard let active else { return }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let stillHeld: Bool
        switch active {
        case .rightOption:
            stillHeld = Self.rightOptionHeld(flags)
        case .fnKey:
            stillHeld = flags.contains(.maskSecondaryFn)
        case .threeFingerClick:
            stillHeld = CGEventSource.buttonState(.hidSystemState, button: .left)
        }
        if !stillHeld {
            lock.lock()
            let wasActive = (activeSource == active)
            if wasActive {
                activeSource = nil
            }
            lock.unlock()
            if wasActive {
                onTriggerCancel?()
            }
        }
    }

    private func stopEventTapOnly() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
    }

    func stop() {
        stopEventTapOnly()
        reconnectTask?.cancel()
        reconnectTask = nil
        stopMultitouch()
        resetActiveState()
    }

    // Compare IORegistry identities, since a replacement can leave the device count unchanged.
    private static func multitouchRegistryIDs() -> Set<UInt64>? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                IOServiceMatching("AppleMultitouchDevice"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var ids = Set<UInt64>()
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { return nil }
            ids.insert(id)
        }
        return IOIteratorIsValid(iterator) != 0 ? ids : nil
    }

    func checkMultitouchDevices() {
        guard reconnectTask == nil, let ids = Self.multitouchRegistryIDs() else { return }
        if ids != registryIDs {
            scheduleMultitouchReconnect()
        } else if ids.count > mtDevices.count && enumerationRetries < 3 {
            // Bluetooth can publish its service before MTDeviceCreateList sees it.
            // Some services may never be eligible, so avoid cycling working devices forever.
            scheduleMultitouchReconnect(retry: enumerationRetries + 1)
        }
    }

    func scheduleMultitouchReconnect(retry: Int = 0) {
        enumerationRetries = retry
        reconnectTask?.cancel()
        stopMultitouch()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.registryIDs = Self.multitouchRegistryIDs()
            self.startMultitouchIfAvailable()
        }
    }

    private func stopMultitouch() {
        Self.callbackLock.withLock { Self.sharedForCallbacks = nil }
        lock.withLock { contacts.removeAll() }
        // The raw references are borrowed from the Create-owned list.
        for device in mtDevices {
            fnMTDeviceStop?(device)
            fnUnregister?(device, mtContactCallback)
        }
        mtDevices.removeAll()
        mtDeviceList = nil
    }

    private func startMultitouchIfAvailable() {
        guard mtDeviceList == nil else { return }
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = mtHandle ?? dlopen(path, RTLD_NOW) else { return }
        mtHandle = handle

        guard let sCreateList = dlsym(handle, "MTDeviceCreateList"),
              let sRegister = dlsym(handle, "MTRegisterContactFrameCallback"),
              let sUnregister = dlsym(handle, "MTUnregisterContactFrameCallback"),
              let sStart = dlsym(handle, "MTDeviceStart"),
              let sStop = dlsym(handle, "MTDeviceStop")
        else { return }

        let fnCreateList = unsafeBitCast(sCreateList, to: FnMTDeviceCreateList.self)
        let fnRegister = unsafeBitCast(sRegister, to: FnMTRegisterContactFrameCallback.self)
        let fnStart = unsafeBitCast(sStart, to: FnMTDeviceStart.self)
        fnUnregister = unsafeBitCast(sUnregister, to: FnMTRegisterContactFrameCallback.self)
        fnMTDeviceStop = unsafeBitCast(sStop, to: FnMTDeviceStop.self)

        guard let cfArray = fnCreateList()?.takeRetainedValue() else { return }
        mtDeviceList = cfArray
        Self.callbackLock.withLock { Self.sharedForCallbacks = self }
        let count = CFArrayGetCount(cfArray)
        for i in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: rawPtr)
            guard !mtDevices.contains(dev) else { continue }
            mtDevices.append(dev)
            fnRegister(dev, mtContactCallback)
            fnStart(dev, 0)
        }
    }

    private func startEventTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<TriggerMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            return monitor.handleEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            resetActiveState(notifyCancellation: true)
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let currentMode = mode
        // Stationary fingers may produce no frames. Bound stale state if a lift frame is lost.
        let hasThreeFingers = contacts.values.contains {
            $0.count == 3 && ContinuousClock.now - $0.updatedAt < .seconds(30)
        }
        let currentActive = activeSource
        lock.unlock()

        switch type {
        case .leftMouseDown:
            // If a previous 3-finger leftMouseUp was missed, clear stale state before handling a new click
            // so we never swallow a normal 1-finger leftMouseUp.
            if currentActive == .threeFingerClick {
                lock.lock()
                activeSource = nil
                lock.unlock()
                onTriggerCancel?()
            }

            if currentMode.allowsThreeFinger && hasThreeFingers && (currentActive == nil || currentActive == .threeFingerClick) {
                lock.lock()
                activeSource = .threeFingerClick
                contacts.removeAll()
                lock.unlock()
                onTriggerDown?()
                return nil // Swallow 3-finger click so it doesn't click under cursor
            }

        case .leftMouseUp:
            if currentActive == .threeFingerClick {
                lock.lock()
                activeSource = nil
                lock.unlock()
                onTriggerUp?()
                return nil
            }

        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags

            // Always honor release of activeSource regardless of keyCode or current mode
            if (currentActive == .rightOption && !Self.rightOptionHeld(flags)) ||
                (currentActive == .fnKey && !flags.contains(.maskSecondaryFn)) {
                lock.lock()
                activeSource = nil
                lock.unlock()
                onTriggerUp?()
                return Unmanaged.passUnretained(event)
            }

            // Right Option (keyCode 61)
            let allowRightOption = (currentMode == .threeFingerAndRightOption || currentMode == .rightOptionOnly)
            if allowRightOption && keyCode == 61 && Self.rightOptionHeld(flags) && currentActive == nil {
                lock.lock()
                activeSource = .rightOption
                lock.unlock()
                onTriggerDown?()
            }

            // Fn key (keyCode 63)
            if currentMode == .fnKeyOnly && keyCode == 63 && flags.contains(.maskSecondaryFn) && currentActive == nil {
                lock.lock()
                activeSource = .fnKey
                lock.unlock()
                onTriggerDown?()
            }

        default:
            break
        }

        return Unmanaged.passUnretained(event)
    }

    fileprivate static func receiveContacts(device: UInt, count: Int32) {
        callbackLock.withLock {
            sharedForCallbacks?.updateFingerCount(device: device, count: count)
        }
    }

    private func updateFingerCount(device: UInt, count: Int32) {
        // A frame from an idle second trackpad must not clear the first one's touch.
        let shouldFireTap = lock.withLock {
            var state = contacts[device] ?? Contacts()
            let now = ContinuousClock.now
            if count == 0 {
                contacts.removeValue(forKey: device)
                guard mode.allowsThreeFinger, activeSource == nil, let start = state.tapStart else { return false }
                return now - start < .milliseconds(350)
            }
            if !mode.allowsThreeFinger || activeSource != nil || count > 3 {
                state.tapStart = nil
            } else if count == 3 && state.count < 3 {
                state.tapStart = now
            }
            state.count = count
            state.updatedAt = now
            contacts[device] = state
            return false
        }
        if shouldFireTap { onThreeFingerTap?() }
    }
}

private let mtContactCallback: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32 = { device, _, nFingers, _, _ in
    TriggerMonitor.receiveContacts(device: UInt(bitPattern: device), count: nFingers)
    return 0
}
