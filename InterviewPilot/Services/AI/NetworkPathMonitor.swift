import Foundation
#if canImport(Network)
import Network
#endif

/// Tells the agent service whether any network route exists, so reconnect
/// attempts are not wasted while offline and resume the moment it returns.
@MainActor
protocol NetworkPathMonitoring: AnyObject {
    var isSatisfied: Bool { get }
    /// Called on the main actor when reachability changes.
    var onChange: ((Bool) -> Void)? { get set }
    func start()
    func stop()
}

#if canImport(Network)
@MainActor
final class SystemNetworkPathMonitor: NetworkPathMonitoring {
    private(set) var isSatisfied = true
    var onChange: ((Bool) -> Void)?
    private var monitor: NWPathMonitor?

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in self?.update(satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "InterviewPilot.network-path", qos: .utility))
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        isSatisfied = true
    }

    private func update(_ satisfied: Bool) {
        guard monitor != nil, satisfied != isSatisfied else { return }
        isSatisfied = satisfied
        onChange?(satisfied)
    }

    isolated deinit { monitor?.cancel() }
}
#else
/// Platforms without the Network framework assume a route exists.
@MainActor
final class SystemNetworkPathMonitor: NetworkPathMonitoring {
    let isSatisfied = true
    var onChange: ((Bool) -> Void)?
    func start() {}
    func stop() {}
}
#endif
