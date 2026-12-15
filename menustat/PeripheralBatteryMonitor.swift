import Foundation
import IOKit.hid
import IOKit.hidsystem
import os

final class PeripheralBatteryMonitor {
    struct Reading: Equatable, Encodable {
        var percent: Int?
        var charging: Bool?
        var status: String
        var detail: String
        var transport: String?
        var requiresInputMonitoring = false

        var text: String {
            percent.map { "\($0)%\(charging == true ? " ⚡" : "")" } ?? status
        }
    }

    struct Snapshot: Equatable, Encodable {
        var keyboard = Reading(status: "Not connected", detail: "Keychron keyboard and receiver not connected.")
        var mouse = Reading(status: "Checking…", detail: "Reading the DeathAdder V3 HyperSpeed battery.")
    }

    // Snapshot and HID callbacks belong to main. Synchronous USB writes and
    // feature exchanges run on this queue, away from menu tracking.
    private let queue = DispatchQueue(label: "menustat.batteries", qos: .utility, autoreleaseFrequency: .workItem)
    private static let logger = Logger(subsystem: "com.tauon.menustat", category: "batteries")
    private var keyboardManager: IOHIDManager?
    private var mouseWatcher: IOHIDManager?
    private var wiredKeyboard: IOHIDDevice?
    private var keyboardReceiver: IOHIDDevice?
    private var keyboardGeneration: UInt64 = 0
    private var keyboardPolling = false
    private var lastKeyboardQuery: TimeInterval?
    private var lastKeyboardReport: TimeInterval?
    private var lastMouseSample: TimeInterval?
    private var sampling = false
    private var mouseRefreshRequested = false
    private(set) var snapshot = Snapshot()
    var didUpdate: ((Snapshot) -> Void)?

    func start() {
        guard keyboardManager == nil else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        keyboardManager = manager
        // Listen only to the keyboard's vendor raw-HID interfaces, which carry
        // firmware telemetry. Keyboard keystrokes and mouse motion are excluded.
        IOHIDManagerSetDeviceMatchingMultiple(manager, [0xd030, 0x0a30].map { product in
            [kIOHIDVendorIDKey: 0x3434, kIOHIDProductIDKey: product,
             kIOHIDPrimaryUsagePageKey: 0xff60, kIOHIDPrimaryUsageKey: 0x61]
        } as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard let context, result == kIOReturnSuccess else { return }
            let monitor = Unmanaged<PeripheralBatteryMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.keyboardConnectionChanged(device, connected: true)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let monitor = Unmanaged<PeripheralBatteryMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.keyboardConnectionChanged(device, connected: false)
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, _, type, reportID, report, length in
            guard let context, result == kIOReturnSuccess,
                  type == kIOHIDReportTypeInput, reportID == 0 else { return }
            Unmanaged<PeripheralBatteryMonitor>.fromOpaque(context).takeUnretainedValue()
                .receiveKeyboardReport(UnsafeBufferPointer(start: report, count: length))
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, 0)
        if result != kIOReturnSuccess {
            snapshot.keyboard = Reading(status: "Unavailable", detail: Self.ioError(result))
            didUpdate?(snapshot)
            stop()
        }
        startMouseWatcher()
    }

    func stop() {
        for manager in [keyboardManager, mouseWatcher].compactMap({ $0 }) {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, 0)
        }
        keyboardManager = nil
        mouseWatcher = nil
        wiredKeyboard = nil
        keyboardReceiver = nil
        keyboardGeneration &+= 1
        lastKeyboardReport = nil
    }

    private static var mouseMatching: [[String: Int]] {
        [0x00c4, 0x00c5].map { product in
            [kIOHIDVendorIDKey: 0x1532, kIOHIDProductIDKey: product,
             kIOHIDPrimaryUsagePageKey: 1, kIOHIDPrimaryUsageKey: 2]
        }
    }

    private func startMouseWatcher() {
        guard mouseWatcher == nil else { return }
        // This manager watches connection changes only. Independent devices
        // prevent scheduling or opening the mouse's input-report interface.
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(IOHIDManagerOptions.independentDevices.rawValue))
        mouseWatcher = manager
        IOHIDManagerSetDeviceMatchingMultiple(manager, Self.mouseMatching as CFArray)
        let changed: IOHIDDeviceCallback = { context, _, _, _ in
            guard let context else { return }
            let monitor = Unmanaged<PeripheralBatteryMonitor>.fromOpaque(context).takeUnretainedValue()
            monitor.lastMouseSample = nil
            if monitor.sampling { monitor.mouseRefreshRequested = true }
            else { monitor.refresh(maxAge: 0) }
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, changed, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, changed, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    private static func productID(_ device: IOHIDDevice) -> Int {
        (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
    }

    private func keyboardConnectionChanged(_ device: IOHIDDevice, connected: Bool) {
        let wasWired = wiredKeyboard != nil
        if Self.productID(device) == 0x0a30 { wiredKeyboard = connected ? device : nil }
        else { keyboardReceiver = connected ? device : nil }
        keyboardGeneration &+= 1
        lastKeyboardQuery = nil
        if wiredKeyboard != nil {
            queryWiredKeyboard(maxAge: 0)
        } else if keyboardReceiver == nil {
            lastKeyboardReport = nil
            setKeyboard(Snapshot().keyboard)
        } else if wasWired || snapshot.keyboard.percent == nil {
            lastKeyboardReport = nil
            setKeyboard(Reading(status: "Not reported", detail:
                "Waiting for a battery report over 2.4 GHz. Stock keyboard firmware does not supply this reading.", transport: "2.4G"))
        }
    }

    private func queryWiredKeyboard(maxAge: TimeInterval = 3) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let device = wiredKeyboard, !keyboardPolling,
              lastKeyboardQuery.map({ now - $0 >= maxAge }) ?? true else { return }
        keyboardPolling = true
        lastKeyboardQuery = now
        let generation = keyboardGeneration
        queue.async { [self, device] in
            // IOHID takes report ID 0 separately; unlike HIDAPI, its 32-byte
            // payload begins directly with A4, without a leading zero byte.
            var request = [UInt8](repeating: 0, count: 32)
            request[0] = 0xa4
            let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, &request, request.count)
            DispatchQueue.main.async {
                self.keyboardPolling = false
                guard generation == self.keyboardGeneration else {
                    self.queryWiredKeyboard(maxAge: 0)
                    return
                }
                if result != kIOReturnSuccess {
                    self.setKeyboard(Reading(status: "Unavailable", detail: Self.ioError(result), transport: "USB"))
                }
                // The A4 reply arrives through the raw-HID callback on main.
            }
        }
    }

    private func setKeyboard(_ reading: Reading) {
        guard snapshot.keyboard != reading else { return }
        if snapshot.keyboard.status != reading.status || snapshot.keyboard.transport != reading.transport {
            Self.logger.notice("Keyboard battery: \(reading.text, privacy: .public). \(reading.detail, privacy: .public)")
        }
        snapshot.keyboard = reading
        didUpdate?(snapshot)
    }

    // Reuses the dropdown's existing refresh timer. No battery polling runs
    // while it is closed. USB connection changes trigger a single fresh read;
    // custom Keychron firmware sends its wireless updates as HID events.
    func refresh(maxAge: TimeInterval = 30) {
        let now = ProcessInfo.processInfo.systemUptime
        queryWiredKeyboard()
        if let lastKeyboardReport, now - lastKeyboardReport > 90, snapshot.keyboard.percent != nil {
            snapshot.keyboard = Reading(status: "Unavailable", detail:
                "No battery report received for 90 seconds. The keyboard may be asleep or disconnected.")
            didUpdate?(snapshot)
        }
        // Wireless reconnection can lag USB removal. Retry failures promptly
        // using the open-menu timer, rather than waiting a full 30 seconds.
        let sampleAge = snapshot.mouse.status == "Unavailable" ? min(maxAge, 2) : maxAge
        guard !sampling, lastMouseSample.map({ now - $0 >= sampleAge }) ?? true else { return }
        sampling = true
        queue.async { [self] in
            let reading = Self.readMouse()
            DispatchQueue.main.async {
                self.sampling = false
                if self.mouseRefreshRequested {
                    self.mouseRefreshRequested = false
                    self.refresh(maxAge: 0)
                    return
                }
                self.lastMouseSample = ProcessInfo.processInfo.systemUptime
                if self.snapshot.mouse != reading {
                    if self.snapshot.mouse.status != reading.status || self.snapshot.mouse.transport != reading.transport {
                        Self.logger.notice("Mouse battery: \(reading.text, privacy: .public). \(reading.detail, privacy: .public)")
                    }
                    self.snapshot.mouse = reading
                    self.didUpdate?(self.snapshot)
                }
            }
        }
    }

    private func receiveKeyboardReport(_ bytes: UnsafeBufferPointer<UInt8>) {
        // Keyboard Companion's battery extension, ported to K3 Max firmware:
        // A4, percent, mV lo/hi, charge (0/1/2), transport (01/02/04).
        // The stock receiver forwards these upstream without a host query.
        guard bytes.count == 32, bytes[0] == 0xa4, bytes[1] <= 100,
              bytes[4] <= 2, [0x01, 0x02, 0x04].contains(bytes[5]) else { return }
        let millivolts = Int(bytes[2]) | Int(bytes[3]) << 8
        guard (2500...5000).contains(millivolts) else { return }
        lastKeyboardReport = ProcessInfo.processInfo.systemUptime
        let transport = bytes[5] == 1 ? "USB" : bytes[5] == 2 ? "Bluetooth" : "2.4G"
        let reading = Reading(percent: Int(bytes[1]), charging: bytes[4] == 1, status: "Ready",
                              detail: "\(transport) · \(millivolts) mV · \(bytes[4] == 2 ? "Fully charged" : bytes[4] == 1 ? "Charging" : "On battery") · Firmware estimate",
                              transport: transport)
        setKeyboard(reading)
    }

    private static func readMouse() -> Reading {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatchingMultiple(manager, mouseMatching as CFArray)
        defer { IOHIDManagerClose(manager, 0) }
        let devices = ((IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []).sorted {
            productID($0) < productID($1) // Prefer direct USB (C4) to the idle receiver (C5).
        }
        guard !devices.isEmpty else {
            return Reading(status: "Not connected", detail: "DeathAdder V3 HyperSpeed and receiver not connected.")
        }
        // macOS treats this receiver's feature-report interface as a mouse.
        // Check the app's own TCC access; a terminal-launched probe can inherit
        // the terminal's approval even when the installed GUI app is denied.
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
            return mousePermissionReading
        }
        var failure = Reading(status: "Unavailable", detail: "No battery reply.")
        for device in devices {
            let transport = productID(device) == 0x00c4 ? "USB" : "2.4G"
            let opened = IOHIDDeviceOpen(device, 0) // Shared access; never seize input.
            if opened == kIOReturnNotPermitted { return mousePermissionReading }
            guard opened == kIOReturnSuccess else {
                failure = Reading(status: "Unavailable", detail: ioError(opened), transport: transport)
                continue
            }
            defer { IOHIDDeviceClose(device, 0) }
            do {
                let battery = try razerFeature(device, command: 0x80)
                // Razer reports charge in the range 0...255, rather than percent.
                let percent = Int((Double(battery[9]) * 100 / 255).rounded())
                let charge = try? razerFeature(device, command: 0x84)
                let charging = charge.map { $0[9] != 0 }
                return Reading(percent: percent, charging: charging, status: "Ready",
                               detail: "\(transport)\(charging.map { $0 ? " · Charging" : " · On battery" } ?? "")", transport: transport)
            } catch {
                failure = Reading(status: "Unavailable", detail: error.localizedDescription, transport: transport)
            }
        }
        return failure
    }

    private static var mousePermissionReading: Reading {
        Reading(status: "Needs permission", detail:
            "Enable menustat in System Settings → Privacy & Security → Input Monitoring, then quit and reopen menustat. " +
            "macOS requires this permission for the Razer battery interface; battery queries do not read mouse movement or keystrokes.",
            requiresInputMonitoring: true)
    }

    // Invoked only by the user choosing the permission action in the menu.
    static func requestMouseAccess() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    // Read commands only, using the 90-byte Razer protocol documented by
    // OpenRazer. No driver mode, DPI, lighting, or button settings are changed.
    private static func razerFeature(_ device: IOHIDDevice, command: UInt8) throws -> [UInt8] {
        var request = [UInt8](repeating: 0, count: 90)
        request[1] = 0x1f // DeathAdder V3 HyperSpeed transaction ID.
        request[5] = 2
        request[6] = 0x07
        request[7] = command
        request[88] = request[2..<88].reduce(0, ^)
        let sent = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, &request, request.count)
        guard sent == kIOReturnSuccess else { throw ReadError(message: ioError(sent)) }
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval: 0.02)
            var response = [UInt8](repeating: 0, count: 90)
            var length = response.count
            let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, &response, &length)
            guard result == kIOReturnSuccess else { throw ReadError(message: ioError(result)) }
            guard length == 90, response[1] == request[1], response[5] == 2,
                  response[6] == 0x07, response[7] == command,
                  response[88] == response[2..<88].reduce(0, ^) else { continue }
            if response[0] == 0x02 { return response }
            if response[0] != 0x01 { break } // Busy can be retried; timeout is not 0%.
        }
        throw ReadError(message: "No valid battery reply. The mouse may be asleep or disconnected; wake it and reopen the menu.")
    }

    private struct ReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func ioError(_ result: IOReturn) -> String {
        String(format: "Battery access failed (macOS I/O error 0x%08x).", result)
    }

    static func probe() {
        let monitor = PeripheralBatteryMonitor()
        monitor.start()
        monitor.refresh(maxAge: 0)
        // A patched keyboard pushes every two seconds. Allow one complete
        // interval; this also services the asynchronous mouse completion.
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        monitor.stop()
        if let data = try? JSONEncoder().encode(monitor.snapshot) {
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
