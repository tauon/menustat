import Foundation

// Owned by the sampling queue. Store byte deltas, never rounded rates. Sparse
// minute buckets keep quiet hosts cheap; each host has at most 1,440 live buckets
// plus 63 awaiting amortized compaction. No timer or per-packet objects.
final class RemoteTrafficHistory {
    struct Totals: Equatable {
        var down: UInt64 = 0
        var up: UInt64 = 0
    }
    struct Host {
        let address: String
        let name: String
        let totals: Totals
        let lastMinute: Int64
    }
    struct Snapshot {
        var hosts: [String: Host] = [:]
        var total = Totals()
        var limited = false
    }
    private struct Bucket {
        let minute: Int64
        var totals: Totals
    }
    private final class Series {
        var name: String
        var buckets: [Bucket] = []
        var head = 0
        var totals = Totals()
        var lastMinute: Int64 { buckets.last?.minute ?? 0 }

        init(name: String) { self.name = name }
        func add(_ amount: Totals, minute: Int64) {
            totals.down += amount.down
            totals.up += amount.up
            if buckets.last?.minute == minute {
                buckets[buckets.count - 1].totals.down += amount.down
                buckets[buckets.count - 1].totals.up += amount.up
            } else { buckets.append(Bucket(minute: minute, totals: amount)) }
        }
        @discardableResult func expire(before minute: Int64) -> Bool {
            let originalHead = head
            while head < buckets.count, buckets[head].minute < minute {
                totals.down -= buckets[head].totals.down
                totals.up -= buckets[head].totals.up
                head += 1
            }
            let changed = head != originalHead
            if head == buckets.count { buckets.removeAll(); head = 0 }
            else if head >= 64 { buckets.removeFirst(head); head = 0 }
            return changed
        }
    }
    private static let signature = Data([0x4d, 0x53, 0x54, 0x48, 0x32, 0x34, 0, 1])
    private struct ArchiveReader {
        let data: Data
        var offset = 8
        mutating func integer() -> UInt64? {
            guard data.count - offset >= 8 else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian }
            offset += 8
            return value
        }
        mutating func string(limit: Int) -> String? {
            guard let length = integer(), length <= UInt64(limit), length <= data.count - offset else { return nil }
            defer { offset += Int(length) }
            return String(data: data[offset..<(offset + Int(length))], encoding: .utf8)
        }
    }
    static let capacity = 512
    private var hosts: [String: Series] = [:]
    private var total = Series(name: "All hosts")
    private var currentMinute: Int64 = 0
    private var limitedUntil: Int64 = 0
    private var dirty = false
    private var lastCheckpoint: TimeInterval = 0

    private func advance(to time: TimeInterval) {
        let minute = Int64(time / 60)
        guard minute > currentMinute else { return }
        currentMinute = minute
        let cutoff = minute - 1439
        if total.expire(before: cutoff) { dirty = true }
        for (address, series) in hosts {
            if series.expire(before: cutoff) { dirty = true }
            if series.buckets.isEmpty { hosts.removeValue(forKey: address) }
        }
    }

    func record(address: String, name: String, down: UInt64, up: UInt64, at time: TimeInterval) {
        advance(to: time)
        guard down > 0 || up > 0 else { return }
        let amount = Totals(down: down, up: up)
        total.add(amount, minute: currentMinute)
        let series: Series
        if let existing = hosts[address] { series = existing }
        else {
            if hosts.count >= Self.capacity,
               let oldest = hosts.min(by: { $0.value.lastMinute < $1.value.lastMinute })?.key {
                hosts.removeValue(forKey: oldest)
                limitedUntil = currentMinute + 1440
            }
            series = Series(name: name)
            hosts[address] = series
        }
        if name != address { series.name = name }
        series.add(amount, minute: currentMinute)
        dirty = true
    }

    func resolve(address: String, name: String) {
        guard let series = hosts[address], series.name != name else { return }
        series.name = name
        dirty = true
    }

    func snapshot(at time: TimeInterval) -> Snapshot {
        advance(to: time)
        var result = Snapshot(total: total.totals, limited: currentMinute < limitedUntil)
        for (address, series) in hosts {
            result.hosts[address] = Host(address: address, name: series.name,
                                         totals: series.totals, lastMinute: series.lastMinute)
        }
        return result
    }

    // Checkpoint at most once per five minutes, on the existing background
    // sampling queue. Atomic replacement keeps only one bounded history file.
    func checkpoint(to url: URL?, at time: TimeInterval, force: Bool = false) {
        advance(to: time)
        guard let url, dirty, force || time - lastCheckpoint >= 300 else { return }
        lastCheckpoint = time
        // Encode straight into one buffer. Building a JSON object tree for a
        // fully occupied day produced a large, avoidable memory spike.
        var data = Self.signature
        let bucketCount = total.buckets.count - total.head + hosts.values.reduce(0) { $0 + $1.buckets.count - $1.head }
        data.reserveCapacity(32 + bucketCount * 24 + hosts.count * 128)
        func integer(_ number: UInt64) {
            var value = number.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        func string(_ value: String) {
            integer(UInt64(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }
        func series(_ value: Series) {
            integer(UInt64(value.buckets.count - value.head))
            for bucket in value.buckets.dropFirst(value.head) {
                integer(UInt64(bucket.minute))
                integer(bucket.totals.down)
                integer(bucket.totals.up)
            }
        }
        integer(UInt64(limitedUntil))
        integer(UInt64(hosts.count))
        series(total)
        for (address, value) in hosts {
            string(address)
            string(value.name)
            series(value)
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            dirty = false
        } catch { /* Keep dirty; retry at the next bounded checkpoint. */ }
    }

    func restore(from url: URL?, at time: TimeInterval) {
        lastCheckpoint = time
        guard let url, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, size.intValue <= 20 * 1024 * 1024,
              let data = try? Data(contentsOf: url), data.count <= 20 * 1024 * 1024,
              data.prefix(8) == Self.signature else { return }
        var reader = ArchiveReader(data: data)
        guard let savedLimit = reader.integer(), let hostCount = reader.integer(), hostCount <= Self.capacity else { return }
        let now = Int64(time / 60)
        func decode(name: String) -> Series? {
            guard let count = reader.integer(), count <= 1440 else { return nil }
            let series = Series(name: name)
            var previous: Int64 = -1
            for _ in 0..<count {
                guard let timestamp = reader.integer(), timestamp <= now,
                      let down = reader.integer(), let up = reader.integer(),
                      Int64(timestamp) > previous,
                      !series.totals.down.addingReportingOverflow(down).overflow,
                      !series.totals.up.addingReportingOverflow(up).overflow else { return nil }
                previous = Int64(timestamp)
                if previous >= now - 1439 { series.add(Totals(down: down, up: up), minute: previous) }
            }
            return series
        }
        guard let restoredTotal = decode(name: "All hosts") else { return }
        var restored: [String: Series] = [:]
        for _ in 0..<hostCount {
            guard let address = reader.string(limit: 256), let name = reader.string(limit: 1024),
                  restored[address] == nil, let series = decode(name: name) else { return }
            if !series.buckets.isEmpty { restored[address] = series }
        }
        guard reader.offset == data.count else { return }
        hosts = restored
        total = restoredTotal
        currentMinute = now
        limitedUntil = Int64(min(savedLimit, UInt64(now + 1440)))
    }
}

// UI history only. Keep quiet processes around briefly without presenting old
// throughput as current activity. Confined to the main queue by AppDelegate.
struct NetworkRowHistory {
    struct Row: Equatable {
        let pid: Int32
        let name: String
        let bytesInPerSec: UInt64
        let bytesOutPerSec: UInt64
    }

    private struct Entry {
        let row: Row
        let lastActive: TimeInterval
    }

    let retention: TimeInterval
    private var entries: [Int32: Entry] = [:]

    init(retention: TimeInterval = 3) {
        self.retention = retention
    }

    mutating func reset() {
        entries.removeAll(keepingCapacity: true)
    }

    // Incoming rows are already sorted by live throughput. Active processes
    // take priority; recently idle entries fill the remaining visible slots.
    mutating func update(_ rows: [Row], at now: TimeInterval, limit: Int) -> [Row] {
        let active = rows.filter { $0.bytesInPerSec > 0 || $0.bytesOutPerSec > 0 }
        let activePIDs = Set(active.map(\.pid))
        for row in active {
            entries[row.pid] = Entry(row: row, lastActive: now)
        }
        entries = entries.filter { now - $0.value.lastActive < retention }

        let idle = entries.values.filter { !activePIDs.contains($0.row.pid) }.sorted {
            if $0.lastActive != $1.lastActive { return $0.lastActive > $1.lastActive }
            let left = $0.row.bytesInPerSec + $0.row.bytesOutPerSec
            let right = $1.row.bytesInPerSec + $1.row.bytesOutPerSec
            return left != right ? left > right : $0.row.pid < $1.row.pid
        }.map { Row(pid: $0.row.pid, name: $0.row.name, bytesInPerSec: 0, bytesOutPerSec: 0) }

        return Array((active + idle).prefix(max(0, limit)))
    }
}

// Recent peers survive menu sessions. Keep their slots steady while rates
// change, and show zero when idle; names may arrive after the traffic stops.
struct RemoteHostHistory {
    struct Row: Equatable {
        let address: String
        let name: String
        let bytesInPerSec: UInt64
        let bytesOutPerSec: UInt64

        var idle: Row { Row(address: address, name: name, bytesInPerSec: 0, bytesOutPerSec: 0) }
    }

    private struct Entry {
        var row: Row
        let lastActive: TimeInterval
    }
    private var entries: [String: Entry] = [:]
    private(set) var visible: [Row] = []
    private let capacity = 64

    mutating func restore(_ rows: [Row]) {
        guard visible.isEmpty else { return }
        visible = Array(rows.prefix(capacity)).map(\.idle)
        for row in visible { entries[row.address] = Entry(row: row, lastActive: 0) }
    }

    // Active rows arrive sorted by throughput. Fill unused slots from recent
    // history, then preserve the order of surviving slots to avoid flicker.
    @discardableResult
    mutating func update(_ rows: [Row], at now: TimeInterval, limit: Int) -> [Row] {
        let active = Array(rows.lazy.filter { $0.bytesInPerSec > 0 || $0.bytesOutPerSec > 0 }.prefix(capacity))
        if active.isEmpty, visible.count == min(max(0, limit), entries.count) {
            visible = visible.map(\.idle)
            return visible
        }
        let activeAddresses = Set(active.map(\.address))
        for var row in active {
            if row.name == row.address, let old = entries[row.address], old.row.name != row.address {
                row = Row(address: row.address, name: old.row.name,
                          bytesInPerSec: row.bytesInPerSec, bytesOutPerSec: row.bytesOutPerSec)
            }
            entries[row.address] = Entry(row: row, lastActive: now)
        }
        let recent = entries.values.sorted {
            if $0.lastActive != $1.lastActive { return $0.lastActive > $1.lastActive }
            let left = $0.row.bytesInPerSec + $0.row.bytesOutPerSec
            let right = $1.row.bytesInPerSec + $1.row.bytesOutPerSec
            return left != right ? left > right : $0.row.address < $1.row.address
        }
        if entries.count > capacity {
            for entry in recent.dropFirst(capacity) { entries.removeValue(forKey: entry.row.address) }
        }
        let selected = Array((active.map(\.address) + recent.prefix(capacity).filter {
            !activeAddresses.contains($0.row.address)
        }.map { $0.row.address }).prefix(max(0, limit)))
        let selectedSet = Set(selected)
        var order = visible.map(\.address).filter { selectedSet.contains($0) }
        let surviving = Set(order)
        order += selected.filter { !surviving.contains($0) }
        visible = order.compactMap { address in
            guard let row = entries[address]?.row else { return nil }
            return activeAddresses.contains(address) ? row : row.idle
        }
        return visible
    }

    @discardableResult
    mutating func resolve(address: String, name: String) -> Bool {
        guard var entry = entries[address], entry.row.name != name else { return false }
        let row = entry.row
        entry.row = Row(address: address, name: name, bytesInPerSec: row.bytesInPerSec, bytesOutPerSec: row.bytesOutPerSec)
        entries[address] = entry
        if let index = visible.firstIndex(where: { $0.address == address }) {
            let current = visible[index]
            visible[index] = Row(address: address, name: name,
                                 bytesInPerSec: current.bytesInPerSec, bytesOutPerSec: current.bytesOutPerSec)
            return true
        }
        return false
    }
}
