import Network
import Observation

/// Whether the device currently has a usable network path. One monitor for
/// the app, owned by AppEnvironment; views read `isOffline` from the
/// environment.
@MainActor
@Observable
final class NetworkMonitor {
    /// False until the first path update says otherwise, so nothing is
    /// disabled before the monitor has reported.
    private(set) var isOffline = false

    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status != .satisfied
            Task { @MainActor [weak self] in
                guard let self, self.isOffline != offline else { return }
                self.isOffline = offline
            }
        }
        monitor.start(queue: DispatchQueue(label: "NetworkMonitor", qos: .utility))
    }

    deinit {
        monitor.cancel()
    }
}
