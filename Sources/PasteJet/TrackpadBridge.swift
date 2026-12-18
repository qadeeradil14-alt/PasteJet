import AppKit
import Foundation

// MARK: - Multitouch Private Framework Structs (Magic Trackpad + Built-In Trackpad)

private struct MTPointPJ {
    var x: Float
    var y: Float
}

private struct MTVectorPJ {
    var position: MTPointPJ
    var velocity: MTPointPJ
}

private struct MTTouchPJ {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var fingerID: Int32
    var handID: Int32
    var normalizedVector: MTVectorPJ
    var size: Float
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absoluteVector: MTVectorPJ
    var zero2: Int32
    var zero3: Int32
    var density: Float
}

private typealias MTContactCallbackPJ = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32

private typealias MTCreateListFnPJ = @convention(c) () -> Unmanaged<CFArray>?
private typealias MTRegisterCallbackFnPJ = @convention(c) (UnsafeMutableRawPointer, MTContactCallbackPJ) -> Void
private typealias MTStartFnPJ = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
private typealias MTStopFnPJ = @convention(c) (UnsafeMutableRawPointer) -> Int32

// MARK: - Shared Gesture Lock

final class GestureLock: @unchecked Sendable {
    static let shared = GestureLock()
    private let lock = NSLock()
    private var activeOwner: String?
    private var lockedUntil: TimeInterval = 0

    private init() {}

    func tryAcquire(owner: String, cooldown: TimeInterval = 0.25) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if now < lockedUntil && activeOwner != owner {
            return false
        }
        activeOwner = owner
        lockedUntil = now + cooldown
        return true
    }
}

// MARK: - 120Hz Trackpad Multitouch Bridge (Built-In + Bluetooth Magic Trackpad)

final class TrackpadSwipeBridge: @unchecked Sendable {
    static let shared = TrackpadSwipeBridge()

    private var retainedDeviceList: CFArray?
    private var devices: [UnsafeMutableRawPointer] = []
    private var activeDevice: UnsafeMutableRawPointer?
    private var started = false
    private var hotplugTimer: DispatchSourceTimer?
    private let mtHandle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
    private var listeners: [UUID: (Double, Double, Int) -> Void] = [:]
    private let lock = NSLock()

    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self?.start(force: true)
            }
        }
    }

    @discardableResult
    func addListener(_ handler: @escaping (Double, Double, Int) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        listeners[id] = handler
        lock.unlock()
        return id
    }

    private func handleDeviceFrame(device: UnsafeMutableRawPointer?, x: Double, y: Double, count: Int) {
        lock.lock()
        if count > 0 {
            if activeDevice == nil || activeDevice == device {
                activeDevice = device
            } else {
                lock.unlock()
                return
            }
        } else {
            if let active = activeDevice, active != device {
                lock.unlock()
                return
            }
            activeDevice = nil
        }
        let current = Array(listeners.values)
        lock.unlock()
        for handler in current {
            handler(x, y, count)
        }
    }

    private func currentDevicePointers() -> (CFArray, [UnsafeMutableRawPointer])? {
        guard let mtHandle,
              let createSym = dlsym(mtHandle, "MTDeviceCreateList") else {
            return nil
        }
        let createList = unsafeBitCast(createSym, to: MTCreateListFnPJ.self)
        guard let cfList = createList()?.takeRetainedValue() else { return nil }
        let count = CFArrayGetCount(cfList)
        var ptrs: [UnsafeMutableRawPointer] = []
        ptrs.reserveCapacity(count)
        for i in 0..<count {
            if let ptr = CFArrayGetValueAtIndex(cfList, i) {
                ptrs.append(UnsafeMutableRawPointer(mutating: ptr))
            }
        }
        return (cfList, ptrs)
    }

    func start(force: Bool = false) {
        lock.lock()
        let alreadyStarted = started && !devices.isEmpty
        started = true
        lock.unlock()
        if !alreadyStarted || force {
            attachCurrentDevices()
        }
        startHotplugMonitorIfNeeded()
    }

    private func startHotplugMonitorIfNeeded() {
        guard hotplugTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 3.0, repeating: 3.0)
        timer.setEventHandler { [weak self] in
            self?.reattachIfDevicesChanged()
        }
        timer.resume()
        hotplugTimer = timer
    }

    private func reattachIfDevicesChanged() {
        guard let (_, latest) = currentDevicePointers() else { return }
        lock.lock()
        let changed = (latest != devices)
        lock.unlock()
        if changed {
            attachCurrentDevices()
        }
    }

    private func attachCurrentDevices() {
        stopDevicesOnly()
        guard let mtHandle,
              let registerSym = dlsym(mtHandle, "MTRegisterContactFrameCallback"),
              let startSym = dlsym(mtHandle, "MTDeviceStart"),
              let (cfList, ptrs) = currentDevicePointers() else {
            return
        }
        let registerCallback = unsafeBitCast(registerSym, to: MTRegisterCallbackFnPJ.self)
        let startDevice = unsafeBitCast(startSym, to: MTStartFnPJ.self)

        lock.lock()
        retainedDeviceList = cfList
        devices = ptrs
        activeDevice = nil
        lock.unlock()

        for dev in ptrs {
            registerCallback(dev) { deviceRef, touchesRaw, numTouches, _, _ in
                guard let touchesRaw, numTouches > 0 else {
                    TrackpadSwipeBridge.shared.handleDeviceFrame(device: deviceRef, x: 0, y: 0, count: 0)
                    return 0
                }
                let ptr = touchesRaw.assumingMemoryBound(to: MTTouchPJ.self)
                var activeCount = 0
                var sumX = 0.0
                var sumY = 0.0
                for idx in 0..<Int(numTouches) {
                    let t = ptr[idx]
                    // state 4 = makeTouch, state 5 = touching (exclude hover & release)
                    if t.state == 4 || t.state == 5 {
                        activeCount += 1
                        sumX += Double(t.normalizedVector.position.x)
                        sumY += Double(t.normalizedVector.position.y)
                    }
                }
                if activeCount > 0 {
                    TrackpadSwipeBridge.shared.handleDeviceFrame(
                        device: deviceRef,
                        x: sumX / Double(activeCount),
                        y: sumY / Double(activeCount),
                        count: activeCount
                    )
                } else {
                    TrackpadSwipeBridge.shared.handleDeviceFrame(device: deviceRef, x: 0, y: 0, count: 0)
                }
                return 0
            }
            _ = startDevice(dev, 0)
        }
    }

    private func stopDevicesOnly() {
        lock.lock()
        let existing = devices
        devices = []
        retainedDeviceList = nil
        activeDevice = nil
        lock.unlock()
        guard let mtHandle, let stopSym = dlsym(mtHandle, "MTDeviceStop") else { return }
        let stopDevice = unsafeBitCast(stopSym, to: MTStopFnPJ.self)
        for dev in existing {
            _ = stopDevice(dev)
        }
    }
}
