import Cocoa

// Optional integration check: requires a logged-in macOS GUI session. Briefly
// creates a status item and exercises the real kernel/framework data sources.
@main struct LiveSmoke {
    static func main() throws {
        if CommandLine.arguments.contains("--network-sampler") { exit(NetProcStatsRunSampler()) }
        setbuf(stdout, nil)
        if CommandLine.arguments.contains("--sampler-owner-probe") {
            let stats = NetProcStats(queue: .main)
            precondition(stats.start())
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
            print((stats.value(forKey: "pid") as! NSNumber).int32Value)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 10))
            stats.stop()
            return
        }
        // Force-kill an owner, bypassing every normal cleanup hook. Its
        // controlling terminal must kill nettop instead of leaving an EOF spin.
        let owner = Process()
        owner.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        owner.arguments = ["--sampler-owner-probe"]
        let childOutput = Pipe()
        owner.standardOutput = childOutput
        try owner.run()
        let childText = String(data: childOutput.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        let orphanPID = Int32(childText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        kill(owner.processIdentifier, SIGKILL)
        owner.waitUntilExit()
        var orphanExited = false
        if orphanPID > 0 {
            for _ in 0..<40 {
                if kill(orphanPID, 0) != 0 && errno == ESRCH { orphanExited = true; break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            if !orphanExited { kill(orphanPID, SIGTERM) }
        }
        precondition(orphanExited, "Network sampler survived its owner's force quit")
        print("PASS: force-quitting the owner also terminates nettop")
        let load = Process()
        load.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        load.standardOutput = FileHandle.nullDevice
        try load.run()
        let monitor = ProcMonitor()
        let measuredPercent: Double?
        do {
            defer { load.terminate(); load.waitUntilExit() }
            Thread.sleep(forTimeInterval: 0.1)
            _ = monitor.topCPUProcesses(10)
            Thread.sleep(forTimeInterval: 0.6)
            measuredPercent = monitor.topCPUProcesses(10).first {
                $0.pid == load.processIdentifier
            }?.cpuPercent
        }
        // Stop the load before assertions: a precondition trap does not run defer.
        guard let percent = measuredPercent else { fatalError("Busy child missing from top ten") }
        precondition(percent > 50 && percent < 120, "Incorrect live CPU units, or host too busy")

        // Exercise the production launcher: an EOF stdin used to make nettop
        // spin continuously even though rate samples and lifecycle checks passed.
        let network = NetProcStats(queue: .main)
        precondition(network.start(), "Network sampler failed to launch")
        let samplerPID = (network.value(forKey: "pid") as! NSNumber).int32Value
        func sampleCPU(_ pid: pid_t) -> UInt64? {
            var info = rusage_info_v0()
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
                }
            }
            return result == 0 ? info.ri_user_time + info.ri_system_time : nil
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.5))
        let cpuBefore = sampleCPU(samplerPID)
        let timeBefore = mach_absolute_time()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 4))
        let cpuAfter = sampleCPU(samplerPID)
        let timeAfter = mach_absolute_time()
        var networkSampleArrived = false
        network.queryRates { networkSampleArrived = $0 != nil }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
        network.stop()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        // Stop the child before assertions, including when the budget is exceeded.
        precondition(kill(samplerPID, 0) != 0 && errno == ESRCH, "Network sampler survived stop")
        guard let cpuBefore, let cpuAfter else { fatalError("Network sampler exited during CPU check") }
        let samplerPercent = Double(cpuAfter - cpuBefore) / Double(timeAfter - timeBefore) * 100
        precondition(samplerPercent < 15, "Network sampler is busy-looping: \(samplerPercent)% CPU")
        precondition(networkSampleArrived, "Network sampler produced no rates")
        print("PASS: network sampler at \(samplerPercent)% CPU, live rates, child stopped")

        NSApplication.shared.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let menu = delegate.menuItem.menu!
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
        func samplers() -> [pid_t] {
            var children = [pid_t](repeating: 0, count: 32)
            let bytes = children.withUnsafeMutableBytes {
                proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(getpid()), $0.baseAddress, Int32($0.count))
            }
            return children.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.stride).filter { pid in
                var name = [CChar](repeating: 0, count: 256)
                return proc_name(pid, &name, UInt32(name.count)) > 0 && String(cString: name) == "nettop"
            }
        }
        let ownPID = getpid()
        // Measure ongoing sampling after the first snapshot and one-time XPC
        // code-signature validation, rather than charging startup to four seconds.
        wait(2.5)
        let closedCPUStart = sampleCPU(ownPID)!
        let closedTimeStart = mach_absolute_time()
        wait(4)
        let backgroundSamplers = samplers()
        precondition(backgroundSamplers.count == 1, "Continuous accounting needs exactly one sampler while closed")
        let closedPercent = Double(sampleCPU(ownPID)! - closedCPUStart) / Double(mach_absolute_time() - closedTimeStart) * 100
        delegate.menuWillOpen(menu)
        wait(2.5)
        let openCPUStart = sampleCPU(ownPID)!
        let openTimeStart = mach_absolute_time()
        wait(5)
        let openPercent = Double(sampleCPU(ownPID)! - openCPUStart) / Double(mach_absolute_time() - openTimeStart) * 100
        print("PROFILE: app CPU menu closed \(closedPercent)%, menu open \(openPercent)%")
        precondition(closedPercent < 5 && openPercent < 10, "App sampling is using excessive CPU")
        let rows = menu.items.compactMap { $0.view as? MenuRowView }
        precondition(rows.prefix(4).map { $0.nameField.stringValue } == ["Cores", "Net", "GPU", "Memory"])
        let gpu = rows[2]
        precondition(gpu.valueField.stringValue.hasSuffix("%") || gpu.valueField.stringValue == "Unavailable")
        let memory = rows[3]
        precondition(memory.valueField.stringValue.contains(" / ") && memory.valueField.stringValue.hasSuffix("GiB"),
                     "Memory sample did not arrive")
        let heading = rows.first { $0.nameField.stringValue.hasPrefix("Top Network") }!
        let headingWidth = (heading.nameField.stringValue as NSString).size(withAttributes: [.font: heading.nameField.font!]).width
        precondition(headingWidth + 4 <= heading.nameField.frame.width, "Network heading is truncated")
        let memoryWidth = (memory.valueField.stringValue as NSString).size(withAttributes: [.font: memory.valueField.font!]).width
        precondition(memoryWidth + 4 <= memory.valueField.frame.width, "Memory usage is clipped")
        let totalRow = rows.first { $0.nameField.stringValue == "All hosts · 24h" }!
        let totalWidth = ("↓999 GiB  ↑999 GiB" as NSString).size(withAttributes: [.font: totalRow.valueField.font!]).width
        precondition(totalWidth + 4 <= totalRow.valueField.frame.width, "24-hour totals are clipped")
        precondition(!delegate.menuItem.button!.attributedTitle.string.isEmpty, "Status totals did not arrive")
        precondition(rows.contains {
            $0.valueField.stringValue.hasSuffix("%") && $0.nameField.stringValue != "Cores"
        }, "CPU rows did not arrive")
        precondition(!rows.contains {
            ["measuring…", "Unavailable"].contains($0.nameField.stringValue)
        }, "Network backend unavailable or callback did not arrive")

        for _ in 0..<20 {
            delegate.menuDidClose(menu)
            delegate.menuWillOpen(menu)
            wait(0.01)
        }
        wait(2.2)
        delegate.menuDidClose(menu)
        wait(0.2)
        let closedGPU = gpu.valueField.stringValue
        let closedMemory = memory.valueField.stringValue
        wait(1.2)
        precondition(gpu.valueField.stringValue == closedGPU && memory.valueField.stringValue == closedMemory,
                     "Closed menu received a stale sample")
        precondition(samplers() == backgroundSamplers, "Menu cycles must reuse the continuous sampler")
        kill(backgroundSamplers[0], SIGTERM)
        wait(1.8)
        let recoveredSamplers = samplers()
        precondition(recoveredSamplers.count == 1 && recoveredSamplers != backgroundSamplers,
                     "An unexpected sampler exit must recover without duplicate children")
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        wait(0.3)
        precondition(samplers().isEmpty, "App shutdown must stop the continuous sampler")
        print("PASS: busy process at \(percent)% CPU, live status/menu sampling, 20 close/reopen cycles")
    }
}
