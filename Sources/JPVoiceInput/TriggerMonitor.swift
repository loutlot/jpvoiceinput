import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

enum TriggerMode: String, CaseIterable, Sendable {
    case threeFingerAndRightOption = "3本指クリック + 右Option"
    case threeFingerOnly = "3本指クリックのみ"
    case rightOptionOnly = "右Optionのみ"
    case fnKeyOnly = "Fnキーのみ"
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

    fileprivate nonisolated(unsafe) static var sharedForCallbacks: TriggerMonitor?

    private let lock = NSLock()
    private var currentFingerCount: Int32 = 0
    private var fingerCountUpdatedAt: ContinuousClock.Instant?
    private var threeFingerTouchStart: ContinuousClock.Instant?
    private var activeSource: ActiveSource?
    private var swallowedLeftMouseDown = false
    private var mode: TriggerMode = .threeFingerAndRightOption

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var mtInitialized = false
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
        mode = newMode
        lock.unlock()
    }

    @discardableResult
    func start() -> Bool {
        TriggerMonitor.sharedForCallbacks = self
        if !mtInitialized {
            startMultitouchIfAvailable()
        }
        return startEventTap()
    }

    /// Re-creates only the CGEventTap (without tearing down MultitouchSupport).
    @discardableResult
    func restartEventTap() -> Bool {
        stopEventTapOnly()
        resetActiveState()
        return startEventTap()
    }

    func resetActiveState() {
        lock.lock()
        activeSource = nil
        swallowedLeftMouseDown = false
        currentFingerCount = 0
        fingerCountUpdatedAt = nil
        threeFingerTouchStart = nil
        lock.unlock()
    }

    /// Verifies physical modifier state so a dropped flagsChanged (e.g. during Secure Input)
    /// cannot leave activeSource stuck forever.
    func reconcilePhysicalModifiers() {
        lock.lock()
        let active = activeSource
        lock.unlock()

        guard active == .rightOption || active == .fnKey else { return }
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let stillHeld: Bool
        switch active {
        case .rightOption:
            stillHeld = flags.contains(.maskAlternate)
        case .fnKey:
            stillHeld = flags.contains(.maskSecondaryFn)
        default:
            stillHeld = true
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
        resetActiveState()
    }

    private func startMultitouchIfAvailable() {
        mtInitialized = true
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW) else { return }
        mtHandle = handle

        guard let sCreateList = dlsym(handle, "MTDeviceCreateList"),
              let sRegister = dlsym(handle, "MTRegisterContactFrameCallback"),
              let sStart = dlsym(handle, "MTDeviceStart"),
              let sStop = dlsym(handle, "MTDeviceStop")
        else { return }

        let fnCreateList = unsafeBitCast(sCreateList, to: FnMTDeviceCreateList.self)
        let fnRegister = unsafeBitCast(sRegister, to: FnMTRegisterContactFrameCallback.self)
        let fnStart = unsafeBitCast(sStart, to: FnMTDeviceStart.self)
        fnMTDeviceStop = unsafeBitCast(sStop, to: FnMTDeviceStop.self)

        guard let cfArray = fnCreateList()?.takeRetainedValue() else { return }
        let count = CFArrayGetCount(cfArray)
        for i in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: rawPtr)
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
            lock.lock()
            let wasActive = (activeSource != nil)
            activeSource = nil
            swallowedLeftMouseDown = false
            lock.unlock()
            if wasActive {
                onTriggerCancel?()
            }
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let currentMode = mode
        let fingersFresh = fingerCountUpdatedAt.map { ContinuousClock.now - $0 < .seconds(2) } ?? false
        let fingers = fingersFresh ? currentFingerCount : 0
        let currentActive = activeSource
        lock.unlock()

        switch type {
        case .leftMouseDown:
            // If a previous 3-finger leftMouseUp was missed, clear stale state before handling a new click
            // so we never swallow a normal 1-finger leftMouseUp.
            if currentActive == .threeFingerClick {
                lock.lock()
                activeSource = nil
                swallowedLeftMouseDown = false
                lock.unlock()
                onTriggerCancel?()
            }

            let allow3Finger = (currentMode == .threeFingerAndRightOption || currentMode == .threeFingerOnly)
            if allow3Finger && fingers == 3 && (currentActive == nil || currentActive == .threeFingerClick) {
                lock.lock()
                activeSource = .threeFingerClick
                swallowedLeftMouseDown = true
                threeFingerTouchStart = nil
                lock.unlock()
                onTriggerDown?()
                return nil // Swallow 3-finger click so it doesn't click under cursor
            }

        case .leftMouseUp:
            if currentActive == .threeFingerClick {
                lock.lock()
                let shouldSwallow = swallowedLeftMouseDown
                activeSource = nil
                swallowedLeftMouseDown = false
                lock.unlock()
                onTriggerUp?()
                return shouldSwallow ? nil : Unmanaged.passUnretained(event)
            }

        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags

            // Always honor release of activeSource regardless of keyCode or current mode
            if currentActive == .rightOption && !flags.contains(.maskAlternate) {
                lock.lock()
                activeSource = nil
                lock.unlock()
                onTriggerUp?()
                return Unmanaged.passUnretained(event)
            }
            if currentActive == .fnKey && !flags.contains(.maskSecondaryFn) {
                lock.lock()
                activeSource = nil
                lock.unlock()
                onTriggerUp?()
                return Unmanaged.passUnretained(event)
            }

            // Right Option (keyCode 61)
            let allowRightOption = (currentMode == .threeFingerAndRightOption || currentMode == .rightOptionOnly)
            if allowRightOption && keyCode == 61 && flags.contains(.maskAlternate) && currentActive == nil {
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

    fileprivate func updateFingerCount(_ count: Int32) {
        var shouldFireTap = false
        lock.lock()
        let prev = currentFingerCount
        currentFingerCount = count
        fingerCountUpdatedAt = .now
        let allow3Finger = (mode == .threeFingerAndRightOption || mode == .threeFingerOnly)
        if allow3Finger && activeSource == nil {
            if count == 3 && prev < 3 {
                threeFingerTouchStart = .now
            } else if count > 3 {
                threeFingerTouchStart = nil
            } else if count == 0, let start = threeFingerTouchStart {
                threeFingerTouchStart = nil
                if ContinuousClock.now - start < .milliseconds(350) {
                    shouldFireTap = true
                }
            }
        } else {
            threeFingerTouchStart = nil
        }
        lock.unlock()

        if shouldFireTap {
            onThreeFingerTap?()
        }
    }
}

private let mtContactCallback: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32 = { _, _, nFingers, _, _ in
    TriggerMonitor.sharedForCallbacks?.updateFingerCount(nFingers)
    return 0
}
