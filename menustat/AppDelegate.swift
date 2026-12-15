import Cocoa

@main
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    static func main() {
        if CommandLine.arguments.contains("--peripheral-batteries") { PeripheralBatteryMonitor.probe(); exit(0) }
        if CommandLine.arguments.contains("--network-sampler") { exit(NetProcStatsRunSampler()) }
        if CommandLine.arguments.contains("--fan-helper") { FanService.run() }
        if CommandLine.arguments.contains("--network-names") { NetworkNameClient.probe() }
        if CommandLine.arguments.contains("--fan-test") { exit(FanControlProbe.run()) }
        if CommandLine.arguments.contains("--fan-register") { exit(FanController.serviceCommand(register: true)) }
        if CommandLine.arguments.contains("--fan-service-status") { exit(FanController.serviceCommand(register: false)) }
        if CommandLine.arguments.contains("--fan-status") {
            do {
                let status = try FanHardware(smc: SMCConnection()).status()
                print(String(decoding: try JSONEncoder().encode(status), as: UTF8.self))
                exit(0)
            } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        // NSApplication's delegate is weak. Keep it alive for the event loop.
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    var menuItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let cpuInfo = CPUInfo()
    let netInfo = NetInfo()
    var eCoreCount = 0
    let updateIntervalSeconds: TimeInterval = 1
    let fontSize: CGFloat = 8
    let cpuRowCount = 10
    let netRowCount = 5

    // CPUInfo and NetInfo keep mutable state between samples, so all sampling
    // runs on this single serial queue.
    private let sampleQueue = DispatchQueue(label: "menustat.sample", qos: .utility, autoreleaseFrequency: .workItem)
    private var updateTimer: DispatchSourceTimer?
    private var occlusionObserver: NSObjectProtocol?

    // Confined to sampleQueue. The status item redraw is the main idle cost,
    // so ticks are skipped entirely while the item is occluded (locked
    // screen, fullscreen app) and redraws are skipped when nothing changed.
    private var statusItemVisible = true
    private var lastRenderedStatus = ""

    // Network accounting runs continuously; CPU/GPU discovery only runs while
    // the dropdown is open. All sampler/history state stays on this queue.
    private let procQueue = DispatchQueue(label: "menustat.proc", qos: .utility, autoreleaseFrequency: .workItem)
    private let procMonitor = ProcMonitor()
    private let systemUsageMonitor = SystemUsageMonitor()
    private var menuIsOpen = false
    private var menuSession: UInt64 = 0
    private var menuRefreshTimer: DispatchSourceTimer?
    private var menuStartWork: DispatchWorkItem?

    // Main-queue ownership only. Methods on this subscription run on
    // procQueue, using a captured instance for each menu session.
    private lazy var netProcStats = NetProcStats(queue: procQueue)
    private lazy var networkNames = NetworkNameClient(queue: procQueue)
    private let trafficHistory = RemoteTrafficHistory()
    private let trafficHistoryURL: URL? = {
        // Command-line smoke checks must not overwrite the installed app's data.
        guard Bundle.main.bundleIdentifier == "com.tauon.menustat" else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("menustat/remote-traffic-24h.bin")
    }()
    private var networkMenuSession: UInt64? // procQueue only
    private var networkRunning = false
    private var networkRetry: DispatchWorkItem?
    private var networkRetryDelay: TimeInterval = 1

    // Latest totals from the status item, written and read on the main queue.
    private var latestECoreUsage = 0
    private var latestPCoreUsage = 0
    private var latestNetDown: UInt64 = 0
    private var latestNetUp: UInt64 = 0

    private var clusterRow: MenuRowView!
    private var netTotalsRow: MenuRowView!
    private var gpuRow: MenuRowView!
    private var memoryRow: MenuRowView!
    private var cpuRows: [MenuRowView] = []
    private var netRows: [MenuRowView] = []
    private var remoteRows: [MenuRowView] = []
    private var remoteTotalsRow: MenuRowView!
    private var remoteUsage = RemoteTrafficHistory.Snapshot()
    private var otherNetRow: MenuRowView!
    private var unattributedNetRow: MenuRowView!
    private var menuNetRates: (down: UInt64, up: UInt64)?
    private var networkRowHistory = NetworkRowHistory()
    private var remoteHostHistory = RemoteHostHistory()
    private let fanController = FanController()
    private let mouseButtonNavigation = MouseButtonNavigation()
    private let peripheralBatteries = PeripheralBatteryMonitor()
    private var keyboardBatteryRow: MenuRowView!
    private var mouseBatteryRow: MenuRowView!
    private let mouseBatteryPermissionItem = NSMenuItem(title: "Allow Input Monitoring for Mouse Battery…", action: nil, keyEquivalent: "")

    // monospacedSystemFont is SF Mono on modern macOS
    private lazy var menuFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private lazy var paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        style.alignment = .left
        style.lineSpacing = -4
        style.maximumLineHeight = fontSize
        style.minimumLineHeight = fontSize
        return style
    }()

    // The centered two-line block draws its glyphs a hair high in the menu
    // bar; a negative baseline offset shifts the drawn text down without
    // changing the layout box the button centers.
    private let statusBaselineOffset: CGFloat = -2

    private lazy var baseAttributes: [NSAttributedString.Key: Any] = [
        .paragraphStyle: paragraphStyle,
        .baselineOffset: statusBaselineOffset,
        .foregroundColor: NSColor.controlTextColor
    ]

    private lazy var yellowAttributes: [NSAttributedString.Key: Any] = [
        .paragraphStyle: paragraphStyle,
        .baselineOffset: statusBaselineOffset,
        .foregroundColor: NSColor.yellow
    ]

    private lazy var redAttributes: [NSAttributedString.Key: Any] = [
        .paragraphStyle: paragraphStyle,
        .baselineOffset: statusBaselineOffset,
        .foregroundColor: NSColor.red
    ]

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        eCoreCount = getEfficiencyCoreCount()

        if let button = menuItem.button {
            button.image = nil
            button.title = ""
            button.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        menuItem.menu = buildStatusMenu()
        peripheralBatteries.didUpdate = { [weak self] snapshot in self?.renderPeripheralBatteries(snapshot) }
        peripheralBatteries.start()
        peripheralBatteries.refresh(maxAge: 0)
        fanController.start()
        mouseButtonNavigation.start()
        startNetworkAccounting()

        // A dispatch timer on the sample queue coalesces missed fires, so
        // ticks can never pile up and run concurrently.
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(
            deadline: .now() + updateIntervalSeconds,
            repeating: updateIntervalSeconds,
            leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.update()
        }
        timer.resume()
        updateTimer = timer

        // Track whether the status item is actually on screen so update()
        // can skip the work while it isn't.
        if let window = menuItem.button?.window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window, queue: .main
            ) { [weak self] notification in
                guard let self = self else { return }
                let visible = (notification.object as? NSWindow)?
                    .occlusionState.contains(.visible) ?? true
                self.setStatusItemVisible(visible)
            }
            setStatusItemVisible(window.occlusionState.contains(.visible))
        }
    }

    private func setStatusItemVisible(_ visible: Bool) {
        // Scheduling at distantFuture disarms the timer; returning early
        // inside its handler would still wake the process every second.
        let timer = updateTimer
        sampleQueue.async {
            self.statusItemVisible = visible
            self.lastRenderedStatus = ""
            timer?.schedule(deadline: visible ? .now() : .distantFuture,
                            repeating: self.updateIntervalSeconds,
                            leeway: .milliseconds(100))
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        peripheralBatteries.stop()
        mouseButtonNavigation.stop()
        updateTimer?.cancel()
        menuDidClose(menuItem.menu ?? NSMenu())
        procQueue.sync {
            networkRunning = false
            networkRetry?.cancel()
            networkRetry = nil
            netProcStats.stop()
            networkNames.stop()
            trafficHistory.checkpoint(to: trafficHistoryURL, at: Date().timeIntervalSince1970, force: true)
        }
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        fanController.restore {
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    // perflevel1 is the efficiency cluster (perflevel0 is performance), and
    // host_processor_info lists E-cores first on Apple Silicon. On Intel the
    // sysctl fails, leaving 0, and every core is treated as a P-core.
    func getEfficiencyCoreCount() -> Int {
        var count: Int = 0
        var size = MemoryLayout<Int>.size
        sysctlbyname("hw.perflevel1.logicalcpu", &count, &size, nil, 0)
        return count
    }

    // MARK: - Dropdown menu

    // Rows are view-based menu items: the value label is frame-anchored to
    // the right edge (text-layout tricks like tab stops don't survive
    // NSMenu's content sizing), and the view's height sets the exact row
    // height, much tighter than standard menu items.
    private func addRow(to menu: NSMenu, secondary: Bool = false, detail: Bool = false, wideValue: Bool = false) -> MenuRowView {
        let view = MenuRowView(font: menuFont, secondary: secondary, detail: detail, wideValue: wideValue)
        let item = NSMenuItem()
        item.view = view
        menu.addItem(item)
        return view
    }

    private func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        clusterRow = addRow(to: menu)
        netTotalsRow = addRow(to: menu)
        gpuRow = addRow(to: menu)
        memoryRow = addRow(to: menu)
        menu.addItem(.separator())

        addRow(to: menu, secondary: true).nameField.stringValue = "Top CPU"
        cpuRows = (0 ..< cpuRowCount).map { _ in addRow(to: menu) }
        menu.addItem(.separator())

        addRow(to: menu, secondary: true).nameField.stringValue = "Top Network  (↓ down  ↑ up)"
        netRows = (0 ..< netRowCount).map { _ in addRow(to: menu) }
        otherNetRow = addRow(to: menu)
        unattributedNetRow = addRow(to: menu)
        menu.addItem(.separator())
        let remoteHeading = addRow(to: menu, secondary: true)
        remoteHeading.nameField.stringValue = "Remote Hosts  (↓ down  ↑ up)"
        remoteRows = (0 ..< 5).map { _ in addRow(to: menu, detail: true) }
        remoteTotalsRow = addRow(to: menu, wideValue: true)
        menu.addItem(.separator())

        let buildItem = NSMenuItem(title: "Build \(buildStamp)", action: nil, keyEquivalent: "")
        buildItem.isEnabled = false
        menu.addItem(buildItem)

        keyboardBatteryRow = addRow(to: menu)
        mouseBatteryRow = addRow(to: menu)
        mouseBatteryPermissionItem.target = self
        mouseBatteryPermissionItem.action = #selector(allowMouseBatteryAccess)
        menu.addItem(mouseBatteryPermissionItem)
        renderPeripheralBatteries(peripheralBatteries.snapshot)
        menu.addItem(fanController.menuItem)
        menu.addItem(mouseButtonNavigation.menuItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(doQuit(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private var buildStamp: String {
        if let stamp = Bundle.main.object(forInfoDictionaryKey: "MenustatBuildDate") as? String {
            return stamp
        }
        // Xcode builds do not use build.sh; use the linked executable's date.
        if let executable = Bundle.main.executableURL,
           let values = try? executable.resourceValues(forKeys: [.contentModificationDateKey]),
           let date = values.contentModificationDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmm"
            return formatter.string(from: date)
        }
        return "unknown"
    }

    private func setRow(_ row: MenuRowView, _ name: String, _ value: String,
                        valueColor: NSColor = .labelColor) {
        if row.nameField.stringValue != name { row.nameField.stringValue = name }
        if row.valueField.stringValue != value { row.valueField.stringValue = value }
        if row.valueField.textColor != valueColor { row.valueField.textColor = valueColor }
    }

    // Runs on main. Both lines use symbol + 6-char field + 2 spaces +
    // symbol + 6-char field, so E/P sit in the same columns as ↓/↑.
    private func updateSummaryItems() {
        setRow(clusterRow, "Cores",
               String(format: "E%5d%%  P%5d%%", latestECoreUsage, latestPCoreUsage))
        setRow(netTotalsRow, "Net",
               String(format: "↓%@  ↑%@",
                      formatNetworkSpeed(menuNetRates?.down ?? latestNetDown), formatNetworkSpeed(menuNetRates?.up ?? latestNetUp)))
    }

    func menuWillOpen(_ menu: NSMenu) {
        peripheralBatteries.refresh(maxAge: 0)
        mouseButtonNavigation.refresh()
        fanController.refresh()
        menuIsOpen = true
        networkRowHistory.reset()
        menuNetRates = nil
        setRow(otherNetRow, "Other processes", "measuring…")
        setRow(unattributedNetRow, "Unattributed / link", "measuring…")
        menuSession &+= 1
        let session = menuSession

        updateSummaryItems()
        setRow(gpuRow, "GPU", "measuring…")
        setRow(memoryRow, "Memory", "measuring…")
        for rows in [cpuRows, netRows] {
            for (i, row) in rows.enumerated() {
                setRow(row, i == 0 ? "measuring…" : "", "")
            }
        }

        remoteHostHistory.update([], at: ProcessInfo.processInfo.systemUptime, limit: remoteRows.count)
        renderRemoteHosts()
        let retainedAddresses = remoteHostHistory.visible.map(\.address)
        let stats = netProcStats
        procQueue.async {
            self.networkMenuSession = session
            self.networkNames.start() // Retry after the helper was enabled/updated.
            stats.includesDetails = true
            let usage = self.trafficHistory.snapshot(at: Date().timeIntervalSince1970)
            let recent = usage.hosts.values.sorted { $0.lastMinute > $1.lastMinute }.prefix(self.remoteRows.count)
            stats.resolveNames(forAddresses: retainedAddresses.isEmpty ? recent.map(\.address) : retainedAddresses)
            DispatchQueue.main.async {
                guard self.menuIsOpen, self.menuSession == session else { return }
                self.remoteUsage = usage
                if self.remoteHostHistory.visible.isEmpty {
                    self.remoteHostHistory.restore(recent.map {
                        RemoteHostHistory.Row(address: $0.address, name: $0.name, bytesInPerSec: 0, bytesOutPerSec: 0)
                    })
                }
                self.renderRemoteHosts()
            }
        }
        let startWork = DispatchWorkItem { [self] in
            self.procMonitor.reset()
            self.systemUsageMonitor.start()
        }

        // Cached hosts show immediately; fleeting clicks skip CPU/GPU discovery.
        menuStartWork = startWork
        procQueue.asyncAfter(deadline: .now() + 0.15, execute: startWork)

        // Establish fresh baselines on open. The network stream needs two
        // seconds for its first complete rate sample.
        let timer = DispatchSource.makeTimerSource(queue: procQueue)
        timer.schedule(deadline: .now() + 0.2, repeating: 1.0, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.refreshOpenMenu(stats: stats, session: session)
        }
        timer.resume()
        menuRefreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        menuSession &+= 1
        menuStartWork?.cancel()
        menuStartWork = nil
        menuRefreshTimer?.cancel()
        menuRefreshTimer = nil

        let stats = netProcStats
        procQueue.async {
            self.networkMenuSession = nil
            stats.includesDetails = false
            self.systemUsageMonitor.stop()
        }
    }

    private func startNetworkAccounting() {
        let stats = netProcStats
        procQueue.async { [self, stats] in
            self.networkRunning = true
            self.trafficHistory.restore(from: self.trafficHistoryURL, at: Date().timeIntervalSince1970)
            stats.includesDetails = false
            stats.sampleHandler = { [weak self] hosts, time in
                guard let self else { return }
                self.networkRetryDelay = 1
                for host in hosts {
                    self.trafficHistory.record(address: host.address, name: host.name,
                                               down: host.sampleBytesIn, up: host.sampleBytesOut, at: time)
                }
                self.trafficHistory.checkpoint(to: self.trafficHistoryURL, at: time)
            }
            stats.nameResolvedHandler = { [weak self] address, name in
                guard let self else { return }
                self.trafficHistory.resolve(address: address, name: name)
                guard let session = self.networkMenuSession else { return }
                DispatchQueue.main.async {
                    guard self.menuIsOpen, self.menuSession == session else { return }
                    if self.remoteHostHistory.resolve(address: address, name: name) { self.renderRemoteHosts() }
                }
            }
            stats.unexpectedExitHandler = { [weak self] in self?.scheduleNetworkRetry() }
            self.networkNames.update = { [weak stats] names in stats?.recordObservedNames(names) }
            self.networkNames.start()
            if !stats.start() { self.scheduleNetworkRetry() }
        }
    }

    // Retry only after a failure, with backoff; no watchdog polling timer.
    private func scheduleNetworkRetry() {
        guard networkRunning, networkRetry == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.networkRunning else { return }
            self.networkRetry = nil
            if !self.netProcStats.start() { self.scheduleNetworkRetry() }
        }
        networkRetry = work
        procQueue.asyncAfter(deadline: .now() + networkRetryDelay, execute: work)
        networkRetryDelay = min(networkRetryDelay * 2, 60)
    }

    // Runs on procQueue once a second while the menu is open.
    private func refreshOpenMenu(stats: NetProcStats, session: UInt64) {
        let cpu = procMonitor.topCPUProcesses(cpuRowCount)
        let system = systemUsageMonitor.sample()
        // CPU results must not wait for an asynchronous network query.
        applyMenuUpdate(cpu: cpu, net: nil, system: system, session: session)
        stats.queryRates { [weak self] rows in
            // Skip pending/unavailable queries without resetting the link interval.
            guard let rows = rows else { return }
            self?.applyMenuUpdate(cpu: nil, net: rows, remote: stats.remoteRates,
                                 linkRates: (stats.linkBytesInPerSec, stats.linkBytesOutPerSec),
                                 usage: self?.trafficHistory.snapshot(at: Date().timeIntervalSince1970), session: session)
        }
    }

    private func applyMenuUpdate(cpu: [ProcCPUUsage]?, net: [NetProcRow]?,
                                 remote: [NetRemoteRow]? = nil,
                                 linkRates: (down: UInt64, up: UInt64)? = nil,
                                 usage: RemoteTrafficHistory.Snapshot? = nil,
                                 system: SystemUsageMonitor.Snapshot? = nil, session: UInt64) {
        DispatchQueue.main.async {
            guard self.menuIsOpen, self.menuSession == session else { return }
            self.peripheralBatteries.refresh()

            if net != nil {
                self.menuNetRates = linkRates
                self.updateSummaryItems()
            }
            if let system = system {
                self.setRow(self.gpuRow, "GPU", system.gpuPercent.map { "\($0)%" } ?? "Unavailable")
                let gib = Double(1 << 30)
                self.setRow(self.memoryRow, "Memory", system.memoryUsed.map {
                    String(format: "%.1f / %.1f GiB", Double($0) / gib, Double(system.memoryTotal) / gib)
                } ?? "Unavailable")
            }

            // empty means no baseline yet (first sample); keep "measuring…"
            if let cpu = cpu, !cpu.isEmpty {
                for (i, row) in self.cpuRows.enumerated() {
                    if i < cpu.count {
                        let percent = cpu[i].cpuPercent
                        // ≥99% is a pegged core (per-process values are
                        // per-core, so they can exceed 100)
                        let color: NSColor = percent >= 99 ? .red
                            : percent >= 75 ? .yellow
                            : .labelColor
                        self.setRow(row, cpu[i].name, String(format: "%.1f%%", percent),
                                    valueColor: color)
                    } else {
                        self.setRow(row, "", "")
                    }
                }
            }

            if let remote = remote {
                if let usage { self.remoteUsage = usage }
                self.remoteHostHistory.update(remote.map {
                    RemoteHostHistory.Row(address: $0.address, name: $0.name,
                                          bytesInPerSec: $0.bytesInPerSec, bytesOutPerSec: $0.bytesOutPerSec)
                }, at: ProcessInfo.processInfo.systemUptime, limit: self.remoteRows.count)
                self.renderRemoteHosts()
            }

            // nil means the subscription hasn't produced a delta sample yet
            if let net = net {
                let visible = self.networkRowHistory.update(net.map {
                    NetworkRowHistory.Row(pid: $0.pid, name: $0.name,
                                          bytesInPerSec: $0.bytesInPerSec,
                                          bytesOutPerSec: $0.bytesOutPerSec)
                }, at: ProcessInfo.processInfo.systemUptime, limit: self.netRowCount)
                let visiblePIDs = Set(visible.map(\.pid))
                var allRates: (down: UInt64, up: UInt64) = (0, 0)
                var otherRates: (down: UInt64, up: UInt64) = (0, 0)
                for row in net {
                    allRates.down += row.bytesInPerSec
                    allRates.up += row.bytesOutPerSec
                    if !visiblePIDs.contains(row.pid) {
                        otherRates.down += row.bytesInPerSec
                        otherRates.up += row.bytesOutPerSec
                    }
                }
                self.setRow(self.otherNetRow, "Other processes", self.networkRateText(otherRates.down, otherRates.up))
                if let link = linkRates {
                    self.setRow(self.unattributedNetRow, "Unattributed / link",
                                self.networkRateText(link.down > allRates.down ? link.down - allRates.down : 0,
                                                     link.up > allRates.up ? link.up - allRates.up : 0))
                } else {
                    self.setRow(self.unattributedNetRow, "Unattributed / link", "Unavailable")
                }
                for (i, row) in self.netRows.enumerated() {
                    if i < visible.count {
                        self.setRow(row, visible[i].name,
                                    String(format: "↓%@  ↑%@",
                                           self.formatNetworkSpeed(visible[i].bytesInPerSec),
                                           self.formatNetworkSpeed(visible[i].bytesOutPerSec)))
                    } else {
                        self.setRow(row, "", "")
                    }
                }
            }
        }
    }

    private func renderPeripheralBatteries(_ snapshot: PeripheralBatteryMonitor.Snapshot) {
        mouseBatteryPermissionItem.isHidden = !snapshot.mouse.requiresInputMonitoring
        for (row, name, reading) in [
            (keyboardBatteryRow!, "Keychron K3 Max", snapshot.keyboard),
            (mouseBatteryRow!, "DeathAdder V3 HyperSpeed", snapshot.mouse)
        ] {
            let color: NSColor = reading.percent.map { $0 <= 10 ? .systemRed : .labelColor } ?? .secondaryLabelColor
            setRow(row, name + (reading.transport.map { " · \($0)" } ?? ""), reading.text, valueColor: color)
            if row.toolTip != reading.detail { row.toolTip = reading.detail }
        }
    }

    @objc private func allowMouseBatteryAccess() {
        PeripheralBatteryMonitor.requestMouseAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        peripheralBatteries.refresh(maxAge: 0)
    }

    private func renderRemoteHosts() {
        let hosts = remoteHostHistory.visible
        for (i, row) in remoteRows.enumerated() {
            if i < hosts.count {
                let host = hosts[i]
                let idle = host.bytesInPerSec == 0 && host.bytesOutPerSec == 0
                setRow(row, host.name, networkRateText(host.bytesInPerSec, host.bytesOutPerSec),
                       valueColor: idle ? .secondaryLabelColor : .labelColor)
                let totals = remoteUsage.hosts[host.address]?.totals ?? .init()
                let detail = "24h \(remoteUsage.limited ? "≥ " : "")↓\(formatNetworkTotal(totals.down))  ↑\(formatNetworkTotal(totals.up))"
                if row.detailField?.stringValue != detail { row.detailField?.stringValue = detail }
            } else {
                setRow(row, i == 0 ? "Waiting for remote hosts…" : "", "")
                if row.detailField?.stringValue != "" { row.detailField?.stringValue = "" }
            }
        }
        setRow(remoteTotalsRow, "All hosts · 24h", "↓\(formatNetworkTotal(remoteUsage.total.down))  ↑\(formatNetworkTotal(remoteUsage.total.up))")
    }

    private func formatNetworkTotal(_ bytes: UInt64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
        var amount = Double(bytes)
        var unit = 0
        while amount >= 1024, unit < units.count - 1 { amount /= 1024; unit += 1 }
        return unit == 0 ? "\(bytes) B" : String(format: amount >= 100 ? "%.0f %@" : amount >= 10 ? "%.1f %@" : "%.2f %@", amount, units[unit])
    }

    private func networkRateText(_ down: UInt64, _ up: UInt64) -> String {
        String(format: "↓%@  ↑%@", formatNetworkSpeed(down), formatNetworkSpeed(up))
    }

    // MARK: - Status item

    func formatNetworkSpeed(_ bytesPerSecond: UInt64) -> String {
        let kilobytesPerSecond = Double(bytesPerSecond) / 1024.0
        let formattedString: String
        if kilobytesPerSecond >= 1024.0 {
            // Convert to megabytes per second
            let megabytesPerSecond = kilobytesPerSecond / 1024.0
            if megabytesPerSecond >= 100.0 {
                // No decimal places; 100 M
                formattedString = String(format: "%4.0f M", megabytesPerSecond)
            } else if megabytesPerSecond >= 10.0 {
                // One decimal place; 10.0 M
                formattedString = String(format: "%4.1f M", megabytesPerSecond)
            } else {
                // Two decimal places; 1.00 M
                formattedString = String(format: "%4.2f M", megabytesPerSecond)
            }
        } else {
            // Kilobytes per second, no decimals; 100 k
            formattedString = String(format: "%4.0f k", kilobytesPerSecond)
        }
        return formattedString
    }

    private func attributes(forUsage usage: Int) -> [NSAttributedString.Key: Any] {
        if usage < 50 {
            return baseAttributes
        } else if usage < 75 {
            return yellowAttributes
        } else {
            return redAttributes
        }
    }

    // Runs on sampleQueue.
    private func update() {
        // Nobody can see the readout; skip the tick. CPU and net deltas
        // normalize over the longer gap when the next visible tick runs.
        if !statusItemVisible {
            return
        }
        guard let cpuLoadInfoPtr = cpuInfo.getCPULoad() else {
            print("Failed to get CPU load info")
            return
        }
        let cpuLoadInfo = cpuLoadInfoPtr.pointee
        let numProcs = Int(cpuLoadInfo.numProcs)
        let eCount = min(eCoreCount, numProcs)

        // Sum ticks per cluster and take one ratio, instead of averaging
        // per-core percentages that were each already rounded.
        var eBusy: UInt64 = 0
        var eTotal: UInt64 = 0
        var pBusy: UInt64 = 0
        var pTotal: UInt64 = 0
        for i in 0 ..< numProcs {
            let load = cpuLoadInfo.loads[i]
            let busy = UInt64(load.busy)
            let total = busy + UInt64(load.idle)
            if i < eCount {
                eBusy += busy
                eTotal += total
            } else {
                pBusy += busy
                pTotal += total
            }
        }
        let eCoreAverageUsage = eTotal > 0 ? Int((Double(eBusy) / Double(eTotal) * 100).rounded()) : 0
        let pCoreAverageUsage = pTotal > 0 ? Int((Double(pBusy) / Double(pTotal) * 100).rounded()) : 0

        // Fetch network stats
        guard let netStatsPtr = netInfo.getInterfaceStats() else {
            print("Failed to get network stats")
            return
        }
        let netStats = netStatsPtr.pointee

        // Format network speeds
        let uploadSpeed = formatNetworkSpeed(netStats.delta_bytes_out)
        let downloadSpeed = formatNetworkSpeed(netStats.delta_bytes_in)

        // Format CPU usage strings
        let eCoreUsageString = String(format: " %3d%%", eCoreAverageUsage)
        let pCoreUsageString = String(format: " %3d%%", pCoreAverageUsage)

        // The redraw is the expensive part of a tick; skip it (and the main
        // queue hop) when the rendered text would be identical. The colors
        // derive from the percents, so equal text means equal rendering.
        let rendered = uploadSpeed + eCoreUsageString + "\n" + downloadSpeed + pCoreUsageString
        if rendered == lastRenderedStatus {
            return
        }
        lastRenderedStatus = rendered

        // Build AppKit text attributes and update the UI on the main thread.
        DispatchQueue.main.async {
            let statusAttrString = NSMutableAttributedString()
            statusAttrString.append(NSAttributedString(string: uploadSpeed, attributes: self.baseAttributes))
            statusAttrString.append(NSAttributedString(string: eCoreUsageString, attributes: self.attributes(forUsage: eCoreAverageUsage)))
            statusAttrString.append(NSAttributedString(string: "\n", attributes: self.baseAttributes))
            statusAttrString.append(NSAttributedString(string: downloadSpeed, attributes: self.baseAttributes))
            statusAttrString.append(NSAttributedString(string: pCoreUsageString, attributes: self.attributes(forUsage: pCoreAverageUsage)))

            self.latestECoreUsage = eCoreAverageUsage
            self.latestPCoreUsage = pCoreAverageUsage
            self.latestNetDown = netStats.delta_bytes_in
            self.latestNetUp = netStats.delta_bytes_out
            if self.menuIsOpen { self.updateSummaryItems() }
            self.menuItem.button?.attributedTitle = statusAttrString

            // The readout is fixed-width (monospace, constant char count).
            // Freezing the item length after the first render lets later
            // title sets skip the per-tick status bar layout renegotiation
            // (NSStatusItemScene/FrontBoard IPC), the main idle CPU cost.
            if self.menuItem.length == NSStatusItem.variableLength,
               let button = self.menuItem.button {
                button.sizeToFit()
                self.menuItem.length = button.frame.width
            }
        }
    }

    @IBAction func doQuit(_ sender: Any?) {
        NSApp.terminate(self)
    }
}

// One process-list row: name on the left (truncating), value hard-anchored
// to the right edge. The fixed frame keeps the menu width stable from the
// first open and sets a row height tighter than standard menu items.
final class MenuRowView: NSView {

    static let rowWidth: CGFloat = 440
    static let rowHeight: CGFloat = 15
    static let sideInset: CGFloat = 14
    static let nameWidth: CGFloat = 280

    let nameField: NSTextField
    let valueField: NSTextField
    let detailField: NSTextField?

    init(font: NSFont, secondary: Bool = false, detail: Bool = false, wideValue: Bool = false) {
        let textHeight = ceil(font.ascender - font.descender + font.leading)
        let textY = (Self.rowHeight - textHeight) / 2 + (detail ? Self.rowHeight : 0)
        let nameWidth: CGFloat = wideValue ? 180 : Self.nameWidth

        nameField = NSTextField(labelWithString: "")
        nameField.frame = NSRect(x: Self.sideInset, y: textY,
                                 width: secondary ? Self.rowWidth - 2 * Self.sideInset : nameWidth,
                                 height: textHeight)
        nameField.lineBreakMode = .byTruncatingTail

        let valueX = Self.sideInset + nameWidth
        valueField = NSTextField(labelWithString: "")
        valueField.frame = NSRect(x: valueX, y: textY,
                                  width: Self.rowWidth - valueX - Self.sideInset,
                                  height: textHeight)
        valueField.alignment = .right
        valueField.lineBreakMode = .byClipping
        valueField.isHidden = secondary

        detailField = detail ? NSTextField(labelWithString: "") : nil
        super.init(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: Self.rowHeight * (detail ? 2 : 1)))

        if let detailField {
            detailField.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
            detailField.textColor = .secondaryLabelColor
            detailField.alignment = .right
            detailField.frame = NSRect(x: Self.sideInset, y: 0, width: Self.rowWidth - 2 * Self.sideInset, height: Self.rowHeight)
            addSubview(detailField)
        }

        for field in [nameField, valueField] {
            field.font = font
            field.textColor = secondary ? .secondaryLabelColor : .labelColor
            addSubview(field)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
