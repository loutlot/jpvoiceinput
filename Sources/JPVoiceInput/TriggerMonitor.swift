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
    private var threeFingerTouchStart: ContinuousClock.Instant?
    private var activeSource: ActiveSource?
    private var mode: TriggerMode = .threeFingerAndRightOption

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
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
    var onThreeFingerTap: (@Sendable () -> Void)?

    func setMode(_ newMode: TriggerMode) {
        lock.lock()
        mode = newMode
        lock.unlock()
    }

    @discardableResult
    func start() -> Bool {
        TriggerMonitor.sharedForCallbacks = self
        startMultitouchIfAvailable()
        return startEventTap()
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil

        if let fnStop = fnMTDeviceStop {
            for dev in mtDevices {
                fnStop(dev)
            }
        }
        mtDevices.removeAll()
        if let handle = mtHandle {
            dlclose(handle)
            mtHandle = nil
        }
        fnMTDeviceStop = nil
        lock.lock()
        activeSource = nil
        currentFingerCount = 0
        threeFingerTouchStart = nil
        lock.unlock()
    }

    private func startMultitouchIfAvailable() {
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
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let currentMode = mode
        let fingers = currentFingerCount
        let currentActive = activeSource
        lock.unlock()

        switch type {
        case .leftMouseDown:
            let allow3Finger = (currentMode == .threeFingerAndRightOption || currentMode == .threeFingerOnly)
            if allow3Finger && fingers == 3 && currentActive == nil {
                lock.lock()
                activeSource = .threeFingerClick
                threeFingerTouchStart = nil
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

            // Always honor release of activeSource regardless of current mode
            if currentActive == .rightOption && keyCode == 61 && !flags.contains(.maskAlternate) {
                lock.lock()
                activeSource = nil
                lock.unlock()
                onTriggerUp?()
                return Unmanaged.passUnretained(event)
            }
            if currentActive == .fnKey && keyCode == 63 && !flags.contains(.maskSecondaryFn) {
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
