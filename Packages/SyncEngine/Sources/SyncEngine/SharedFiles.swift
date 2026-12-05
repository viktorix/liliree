import Core
import Foundation

struct QueuedValue<Value: Codable & Sendable>: Codable, Sendable {
    var value: Value?
    var pending: UUID?
    var remoteSchemaVersion: Int?
    var remoteIdentity: BookIdentity?
}

struct MarkerState: Codable, Sendable {
    var marker: StopMarker?
    var removedAt: Date?
    var updatedAt: Date { removedAt ?? marker?.createdAt ?? .distantPast }
}

struct CollectionList: Codable, Sendable {
    var collections: [BookCollection]
    // Time this list was saved, independent of member timestamps.
    var updatedAt: Date
}

struct SharedState: Codable, Sendable {
    enum CodingKeys: String, CodingKey {
        case pendingHeartbeat, unprotectedWrites, library, libraryRestoreOnly, libraryFoldersPending, lastSeen, settings, collections, fingerprints, deviceFiles, legacyDevices
    }

    var identities: [String: BookIdentity]?
    var links: [String: QueuedValue<SyncEnvelope<BookLinks>>]?
    var pendingHeartbeat: SyncedDevice?
    var unprotectedWrites: [String]?
    var legacyDevices: [String: SyncedDevice]?
    var deviceFiles: [String: SyncedDevice]?

    var library = QueuedValue<SyncedLibrary>()
    // Optional for caches written before restore-only uploads were distinguished.
    var libraryRestoreOnly: Bool?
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

struct BookLinks: Codable, Sendable {
    var previousKeys: [BookKey]
}
