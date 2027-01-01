import Foundation
import IOKit
import IOKit.storage

// The three "is work happening here while nobody is at the keyboard" observers:
// SSH logins, network traffic, disk traffic. None needs a permission. Their
// protocols are in Shared/ConditionObserving.swift with the others.

// MARK: - SSH logins

/// The one kind of login record that matters here, already filtered to live
/// user logins by the reader.
struct LoginRecord: Equatable {
    /// Where the login came from; empty for a window on this Mac.
    let host: String
    let pid: pid_t
}

enum LoginRecordReading: Equatable {
    case logins([LoginRecord])
    case unavailable
}

protocol LoginRecordReader {
    func read() -> LoginRecordReading
}

/// The system login records, through `getutxent(3)`.
///
/// `getutxent` has no way to report a failure: a database it cannot open and an
/// empty one both end the loop at once. But macOS writes a boot record at every
/// start, so a database with no entries at all was not read. Same argument as
/// `MountedVolumeURLsReader`'s empty list.
///
/// The calls share one cursor for the whole process, so this must stay on one
/// thread. The evidence loop is `@MainActor`, which is that guarantee.
struct UtmpxLoginRecordReader: LoginRecordReader {
    func read() -> LoginRecordReading {
        setutxent()
        defer { endutxent() }
        var sawAnyEntry = false
        var logins: [LoginRecord] = []
        while let entry = getutxent() {
            sawAnyEntry = true
            guard entry.pointee.ut_type == Int16(USER_PROCESS) else { continue }
            var rawHost = entry.pointee.ut_host
            // Bounded, because a full-length host name has no terminator.
            let host = withUnsafeBytes(of: &rawHost) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            logins.append(LoginRecord(host: host, pid: entry.pointee.ut_pid))
        }
        return sawAnyEntry ? .logins(logins) : .unavailable
    }
}

/// Memoized for one tick, like the other per-tick observers.
final class SystemSSHSessionObserver: SSHSessionObserving {
    private let reader: LoginRecordReader
    private let isAlive: (pid_t) -> Bool
    private var thisTick: LoginRecordReading?

    init(reader: LoginRecordReader = UtmpxLoginRecordReader(),
         isAlive: @escaping (pid_t) -> Bool = SystemSSHSessionObserver.processExists) {
        self.reader = reader
        self.isAlive = isAlive
    }

    func hasIncomingSession() -> ConditionReading {
        let result = thisTick ?? reader.read()
        thisTick = result
        switch result {
        case .logins(let logins):
            return ConditionReading(logins.contains { Self.isRemote($0.host) && isAlive($0.pid) })
        case .unavailable:
            return .undetermined
        }
    }

    /// A leading colon is an X display or a `screen` window (`:0`), which is
    /// this Mac talking to itself.
    static func isRemote(_ host: String) -> Bool { !host.isEmpty && !host.hasPrefix(":") }

    /// A login whose `sshd` was killed never has its record closed, and would
    /// otherwise hold this Mac awake until the next restart. `EPERM` means the
    /// process is there and belongs to somebody else.
    static func processExists(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

// MARK: - Throughput

/// Cumulative byte counters, one per source (a network interface, a disk), and
/// when they were read. Like `CPUTickSample`, it means nothing on its own.
struct ByteCounterSample: Equatable {
    let counters: [String: UInt64]
    /// Seconds on a clock that only moves forward. A wall clock can be set
    /// backwards between two samples.
    let uptime: TimeInterval
}

protocol ByteCounterSampling {
    /// `nil` when the counters could not be read at all.
    func sample() -> ByteCounterSample?
}

func monotonicUptime() -> TimeInterval {
    TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
}

/// Bytes per second since the previous sample. `SystemCPUBusyObserver`'s twin:
/// one long-lived instance, asked once per tick, and a class for the reason
/// given there.
///
/// `.undetermined` in every case where the difference would not mean anything:
///
/// * the first sample, which has nothing to be compared with;
/// * a read that failed (the previous sample is kept, so the next one measures
///   across the gap);
/// * no time between two samples;
/// * a counter that went **down**. Interface counters are 32 bits wide and wrap
///   every 4 GB, which a fast download does in well under a minute. Each source
///   is compared with itself rather than comparing totals, because in a total
///   one source's wrap can be hidden by another's traffic.
///
/// A source with no predecessor (a disk just plugged in) is left out until the
/// next sample: its counter covers its whole life, not this interval.
final class SystemThroughputObserver: ThroughputObserving {
    private let sampler: ByteCounterSampling
    private var previous: ByteCounterSample?

    init(sampler: ByteCounterSampling) { self.sampler = sampler }

    func currentRate() -> ThroughputReading {
        guard let sample = sampler.sample() else { return .undetermined }
        let last = previous
        previous = sample
        guard let last else { return .undetermined }
        let elapsed = sample.uptime - last.uptime
        guard elapsed > 0 else { return .undetermined }

        var bytes: UInt64 = 0
        var comparable = 0
        for (source, count) in sample.counters {
            guard let before = last.counters[source] else { continue }
            guard count >= before else { return .undetermined }
            bytes += count - before
            comparable += 1
        }
        // No sources at all is a real answer: a Mac with every interface gone
        // is moving nothing. Sources that are all new is not.
        guard comparable > 0 || sample.counters.isEmpty else { return .undetermined }
        return .rate(bytesPerSecond: Double(bytes) / elapsed)
    }
}

/// Bytes in and out of every network interface, through `getifaddrs(3)`.
///
/// Two kinds of interface are left out. Loopback is this Mac talking to itself.
/// Point-to-point ones are tunnels: everything a VPN carries is also counted on
/// the Wi-Fi or Ethernet interface underneath, so including both would report
/// twice the real rate.
struct InterfaceByteSampler: ByteCounterSampling {
    func sample() -> ByteCounterSample? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }

        var counters: [String: UInt64] = [:]
        var cursor = head
        while let entry = cursor {
            let interface = entry.pointee
            cursor = interface.ifa_next
            // Only the link-layer entry carries counters; the address entries
            // for the same interface do not.
            guard Int32(interface.ifa_flags) & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK),
                  let data = interface.ifa_data
            else { continue }
            let stats = data.assumingMemoryBound(to: if_data.self).pointee
            // In and out are separate sources because each wraps on its own.
            let name = String(cString: interface.ifa_name)
            counters[name + "/in"] = UInt64(stats.ifi_ibytes)
            counters[name + "/out"] = UInt64(stats.ifi_obytes)
        }
        return ByteCounterSample(counters: counters, uptime: monotonicUptime())
    }
}

/// Bytes read and written by every disk, from the `Statistics` each
/// `IOBlockStorageDriver` publishes.
///
/// **Finding no disks is a failed read**, not a quiet one: this Mac started
/// from one.
struct BlockStorageByteSampler: ByteCounterSampling {
    func sample() -> ByteCounterSample? {
        guard let matching = IOServiceMatching(kIOBlockStorageDriverClass) else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }

        var counters: [String: UInt64] = [:]
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  let statistics = IORegistryEntryCreateCFProperty(
                    service, kIOBlockStorageDriverStatisticsKey as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                  let read = statistics[kIOBlockStorageDriverStatisticsBytesReadKey] as? NSNumber,
                  let written = statistics[kIOBlockStorageDriverStatisticsBytesWrittenKey] as? NSNumber
            else { continue }
            counters["\(id)/read"] = read.uint64Value
            counters["\(id)/written"] = written.uint64Value
        }
        guard !counters.isEmpty else { return nil }
        return ByteCounterSample(counters: counters, uptime: monotonicUptime())
    }
}
