import Foundation

@main struct NetworkRowHistoryTests {
    static func main() {
        typealias Row = NetworkRowHistory.Row
        let download = Row(pid: 1, name: "Download", bytesInPerSec: 1_000, bytesOutPerSec: 0)
        let upload = Row(pid: 2, name: "Upload", bytesInPerSec: 0, bytesOutPerSec: 500)
        var history = NetworkRowHistory()
        precondition(history.update([download], at: 10, limit: 5) == [download])
        let idle = history.update([], at: 11, limit: 5)
        precondition(idle.count == 1 && idle[0].name == "Download")
        precondition(idle[0].bytesInPerSec == 0 && idle[0].bytesOutPerSec == 0,
                     "An idle row must not claim the previous throughput")
        precondition(history.update([], at: 12.99, limit: 5).count == 1)
        precondition(history.update([], at: 13, limit: 5).isEmpty)

        _ = history.update([download], at: 20, limit: 5)
        let resumed = history.update([download], at: 22, limit: 5)
        precondition(resumed == [download], "New activity must restore the live rate")
        let mixed = history.update([upload], at: 23, limit: 5)
        precondition(mixed.map(\.pid) == [2, 1], "Live traffic ranks above idle rows")
        precondition(mixed[1].bytesInPerSec == 0)
        precondition(history.update([upload], at: 24, limit: 1) == [upload])
        precondition(history.update([], at: 24.99, limit: 5).contains { $0.pid == 1 },
                     "New activity must extend the retention window")
        precondition(!history.update([], at: 25, limit: 5).contains { $0.pid == 1 })
        history.reset()
        precondition(history.update([], at: 25.1, limit: 5).isEmpty,
                     "A new menu session must not show old processes")
        typealias Host = RemoteHostHistory.Row
        let first = Host(address: "2001:db8::1", name: "2001:db8::1", bytesInPerSec: 1000, bytesOutPerSec: 0)
        let second = Host(address: "192.0.2.2", name: "server.example", bytesInPerSec: 500, bytesOutPerSec: 0)
        var hosts = RemoteHostHistory()
        precondition(hosts.update([first, second], at: 10, limit: 5) == [first, second])
        precondition(hosts.update([second, first], at: 11, limit: 5).map(\.address) == [first.address, second.address],
                     "Throughput ranking must not shuffle surviving host slots")
        for click in 0..<10 {
            let retained = hosts.update([], at: 1000 + Double(click), limit: 5)
            precondition(retained.map(\.address) == [first.address, second.address], "Clicks must retain recent hosts")
            precondition(retained.allSatisfy { $0.bytesInPerSec == 0 && $0.bytesOutPerSec == 0 }, "Idle hosts must show zero")
        }
        precondition(hosts.resolve(address: first.address, name: "resolved.example"))
        precondition(hosts.visible[0].name == "resolved.example" && hosts.visible[0].bytesInPerSec == 0,
                     "Late DNS must update an idle host without resurrecting traffic")
        precondition(!hosts.resolve(address: first.address, name: "resolved.example"))
        precondition(hosts.update([first], at: 2000, limit: 5)[0].name == "resolved.example")
        let newcomers = (0..<5).map { Host(address: "192.0.2.\($0 + 10)", name: "new\($0)", bytesInPerSec: 100, bytesOutPerSec: 0) }
        precondition(hosts.update(newcomers, at: 3000, limit: 5).map(\.address) == newcomers.map(\.address),
                     "Live peers must displace idle history when all slots are needed")
        let traffic = RemoteTrafficHistory()
        traffic.record(address: "peer", name: "peer", down: 123, up: 45, at: 60)
        traffic.record(address: "peer", name: "peer", down: 77, up: 5, at: 61)
        traffic.record(address: "peer", name: "peer", down: 10, up: 20, at: 120)
        traffic.resolve(address: "peer", name: "resolved.example")
        let before = traffic.snapshot(at: 86459)
        precondition(before.total == .init(down: 210, up: 70))
        precondition(before.hosts["peer"]?.name == "resolved.example")
        for _ in 0..<20 { precondition(traffic.snapshot(at: 86459).total == before.total, "Reading totals must not count twice") }
        let expiredMinute = traffic.snapshot(at: 86460)
        precondition(expiredMinute.total == .init(down: 10, up: 20), "Expire just the oldest minute")
        precondition(traffic.snapshot(at: 86520).hosts.isEmpty, "Idle history must expire after 24 hours")
        let bounded = RemoteTrafficHistory()
        for index in 0..<(RemoteTrafficHistory.capacity + 10) {
            bounded.record(address: "peer\(index)", name: "peer\(index)", down: 10, up: 2, at: 1000)
        }
        let capped = bounded.snapshot(at: 1000)
        precondition(capped.hosts.count == RemoteTrafficHistory.capacity && capped.limited)
        precondition(capped.total == .init(down: UInt64(RemoteTrafficHistory.capacity + 10) * 10,
                                          up: UInt64(RemoteTrafficHistory.capacity + 10) * 2), "Eviction must preserve all-host totals")
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("menustat-history-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: archive) }
        bounded.checkpoint(to: archive, at: 1000, force: true)
        let restored = RemoteTrafficHistory()
        restored.restore(from: archive, at: 1001)
        let recovered = restored.snapshot(at: 1001)
        precondition(recovered.total == capped.total && recovered.hosts.count == capped.hosts.count && recovered.limited)
        precondition(restored.snapshot(at: 1001 + 86400).total == .init(), "Restored counters must age out too")
        if CommandLine.arguments.contains("--profile-history") {
            let stress = RemoteTrafficHistory()
            let started = Date()
            let peers = (0..<RemoteTrafficHistory.capacity).map { "192.0.2.\($0)" }
            for minute in 0..<4320 {
                for peer in peers {
                    stress.record(address: peer, name: peer, down: 1000, up: 100, at: Double(minute * 60))
                }
            }
            let all = stress.snapshot(at: 4319 * 60)
            precondition(all.hosts.count == RemoteTrafficHistory.capacity)
            precondition(all.total.down == UInt64(RemoteTrafficHistory.capacity * 1440 * 1000))
            print("PROFILE: three days × 512 active hosts, bounded 24-hour result, \(Date().timeIntervalSince(started)) seconds")
            let saving = Date()
            stress.checkpoint(to: archive, at: 4319 * 60, force: true)
            let size = (try! FileManager.default.attributesOfItem(atPath: archive.path))[.size]!
            print("PROFILE: full-history checkpoint \(size) bytes in \(Date().timeIntervalSince(saving)) seconds")
        }
        print("PASS: host retention, stable slots, late DNS, exact byte totals, 24-hour expiry, bounded history, persistence")
    }
}
