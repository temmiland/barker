import Foundation
import Network

/// Connectivity status of the device. Needed in two places: the views show
/// "Offline" instead of a network error, and when the connection comes back,
/// AppState flushes the outbox to the server.
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    /// Initial value `true`: until the first path callback arrives, an attempt is made -
    /// a start wrongly assumed to be offline would block sync and sending.
    @Published private(set) var isOnline = true

    /// Called on every offline → online transition.
    var onReconnect: (() -> Void)?

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "land.temmi.barker.network")
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.isOnline != online else { return }
                self.isOnline = online
                if online { self.onReconnect?() }
            }
        }
        monitor.start(queue: queue)
    }
}
