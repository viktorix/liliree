import Core
import Foundation

struct QueuedValue<Value: Codable & Sendable>: Codable, Sendable {
    var value: Value?
    var pending: UUID?
    var remoteSchemaVersion: Int?
}

struct MarkerState: Codable, Sendable {
    var marker: StopMarker?
    var removedAt: Date?
    var updatedAt: Date { removedAt ?? marker?.createdAt ?? .distantPast }
}

struct CollectionList: Codable, Sendable {
    var collections: [BookCollection]
    // Nonempty lists use their newest member's updatedAt. An empty replacement
    // needs its own timestamp so deleting the last collection can sync.
    var updatedAt: Date
}

struct SharedState: Codable, Sendable {
    var library = QueuedValue<SyncedLibrary>()
    var libraryFoldersPending = false
    var lastSeen: Date?
    var settings = QueuedValue<SyncedReaderSettings>()
    var collections = QueuedValue<SyncEnvelope<CollectionList>>()
    var markers: [String: QueuedValue<SyncEnvelope<MarkerState>>] = [:]
    var metadata: [String: QueuedValue<SyncEnvelope<MetadataOverride>>] = [:]
    // Keys are bookKey/deviceID. Only this device's records can become pending.
    var stats: [String: QueuedValue<SyncEnvelope<[ReadingSession]>>] = [:]
    var fingerprints: [String: FileFingerprint] = [:]
}
