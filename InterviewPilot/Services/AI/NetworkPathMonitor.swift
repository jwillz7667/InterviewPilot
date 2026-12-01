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
    /// Called on the main actor when the route changes while still reachable,
    /// for example a handover from Wi-Fi to cellular that can strand a socket.
    var onRouteChange: (() -> Void)? { get set }
    func start()
    func stop()
}

#if canImport(Network)
@MainActor
final class SystemNetworkPathMonitor: NetworkPathMonitoring {
    private(set) var isSatisfied = true
    var onChange: ((Bool) -> Void)?
    var onRouteChange: (() -> Void)?
    private var monitor: NWPathMonitor?
    private var routeSignature = ""

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let signature = path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
            Task { @MainActor [weak self] in self?.update(satisfied, signature: signature) }
        }
        monitor.start(queue: DispatchQueue(label: "InterviewPilot.network-path", qos: .utility))
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        isSatisfied = true
        routeSignature = ""
    }

    private func update(_ satisfied: Bool, signature: String) {
        guard monitor != nil else { return }
        let routeChanged = !routeSignature.isEmpty && signature != routeSignature
        routeSignature = signature
        if satisfied != isSatisfied {
            isSatisfied = satisfied
            onChange?(satisfied)
        } else if satisfied, routeChanged {
            onRouteChange?()
        }
    }

    isolated deinit { monitor?.cancel() }
}
#else
/// Platforms without the Network framework assume a route exists.
@MainActor
final class SystemNetworkPathMonitor: NetworkPathMonitoring {
    let isSatisfied = true
    var onChange: ((Bool) -> Void)?
    var onRouteChange: (() -> Void)?
    func start() {}
    func stop() {}
}
#endif
