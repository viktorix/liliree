import Foundation
import Network

/// Calls `onReconnect` when the network comes back: the path becomes satisfied after it
/// wasn't. The first path seen is only the starting point, and repeated satisfied updates
/// (a switch from Wi-Fi to cellular, say) don't count.
@MainActor
public final class NetworkWatcher {
    private let monitor = NWPathMonitor()
    private var changes = PathChanges()
    private(set) var isStarted = false
    private let onReconnect: @MainActor () -> Void

    public init(onReconnect: @escaping @MainActor () -> Void) {
        self.onReconnect = onReconnect
    }

    /// Starts watching. Later calls do nothing: a second window or a view that appears again
    /// calls it too, and a monitor can only be started once.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            MainActor.assumeIsolated { self?.update(satisfied: satisfied) }
        }
        monitor.start(queue: .main)
    }

    private func update(satisfied: Bool) {
        if changes.update(satisfied: satisfied) { onReconnect() }
    }
}

/// Whether a path update is a reconnection.
struct PathChanges {
    private var last: Bool?

    /// True only for satisfied after a path that wasn't.
    mutating func update(satisfied: Bool) -> Bool {
        defer { last = satisfied }
        return satisfied && last == false
    }
}
