/// What this Mac has been doing since the last time it was asked.
///
/// One long-lived instance, because all three readings are differences between
/// two samples. It samples nothing until asked, and it is asked only while
/// somebody has the forgotten-session notice switched on.
final class IdleActivitySampler {
    private let cpu: CPUBusyObserving = SystemCPUBusyObserver()
    private let network: ThroughputObserving = SystemThroughputObserver(sampler: InterfaceByteSampler())
    private let disk: ThroughputObserving = SystemThroughputObserver(sampler: BlockStorageByteSampler())

    func sample() -> IdleSessionNudge.Activity {
        IdleSessionNudge.activity(cpu: cpu.currentBusy(), network: network.currentRate(), disk: disk.currentRate())
    }
}
