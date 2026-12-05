import Foundation
import UIKit

/// Extra time to finish work after the app leaves the foreground.
@MainActor
public protocol BackgroundExecution {
    /// Starts a background task. `expiration` runs if the system ends the time early.
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int
    func end(_ id: Int)
}

/// `UIApplication.beginBackgroundTask`.
public struct UIKitBackgroundExecution: BackgroundExecution {
    public init() {}

    public func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int {
        UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { expiration() }
        }.rawValue
    }

    public func end(_ id: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
    }
}
