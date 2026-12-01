import Foundation

/// The App generates a UUID string once, persists it locally, and supplies the device's current display name.
public struct DeviceIdentity: Hashable, Codable, Sendable, Identifiable {
    /// Stable ID, also used as the file name stem for this device's reading sessions.
    public let id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A device that has synced with this library.
public struct SyncedDevice: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var lastSeen: Date

    public init(identity: DeviceIdentity, lastSeen: Date) {
        id = identity.id
        name = identity.name
        self.lastSeen = lastSeen
    }
}
