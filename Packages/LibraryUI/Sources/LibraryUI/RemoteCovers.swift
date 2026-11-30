import Core
import CryptoKit
import Foundation

/// Covers for server books that aren't downloaded, fetched with `CloudFileService.fetchCover`
/// and cached on disk.
///
/// - Cached by file ID (or path) plus etag, so a changed file gets a new cover and a renamed
///   or moved one keeps its cover.
/// - "No cover" is cached too, so the grid doesn't ask again on every scroll.
/// - At most `maxConcurrentFetches` fetches run at once. A request whose task is cancelled
///   (its cell scrolled off-screen) leaves the queue, or cancels its fetch if it was running.
/// - Being offline isn't an error: the placeholder stays, and fetches pause briefly instead of
///   failing one by one.
actor RemoteCovers {
    /// Longest side of a fetched cover, in pixels. Matches what the grid decodes.
    static let maxPixelSize = 600

    private let cloud: any CloudFileService
    private let folder: URL
    private let maxConcurrentFetches: Int
    private let offlinePause: Duration

    private var running = 0
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var pausedUntil: ContinuousClock.Instant?

    init(cloud: any CloudFileService, folder: URL, maxConcurrentFetches: Int = 4, offlinePause: Duration = .seconds(30)) {
        self.cloud = cloud
        self.folder = folder
        self.maxConcurrentFetches = maxConcurrentFetches
        self.offlinePause = offlinePause
    }

    /// The cached cover file for a server file, fetching it first if needed.
    /// `nil` if the file has no cover, the fetch failed, or the task was cancelled.
    func cover(for item: CloudItem) async -> URL? {
        let file = folder.appending(path: Self.fileName(for: item))
        switch Self.cached(file) {
        case .cover: return file
        case .noCover: return nil
        case .missing: break
        }
        if let pausedUntil, ContinuousClock.now < pausedUntil { return nil }

        do {
            try await acquireSlot()
        } catch {
            return nil
        }
        defer { releaseSlot() }
        // Another request may have fetched it while this one waited.
        switch Self.cached(file) {
        case .cover: return file
        case .noCover: return nil
        case .missing: break
        }
        if Task.isCancelled { return nil }

        let data: Data?
        do {
            data = try await cloud.fetchCover(for: item, maxPixelSize: Self.maxPixelSize)
        } catch CloudError.offline, CloudError.unauthorized {
            pausedUntil = ContinuousClock.now.advanced(by: offlinePause)
            return nil
        } catch {
            return nil // Cancelled or failed: try again next time the cell appears.
        }
        guard !Task.isCancelled || data != nil else { return nil }
        save(data ?? Data(), to: file)
        return (data?.isEmpty ?? true) ? nil : file
    }

    /// Deletes cached covers for files that left the library or changed.
    func prune(keeping items: [CloudItem]) {
        let keep = Set(items.map(Self.fileName(for:)))
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where !keep.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Concurrency limit

    private func acquireSlot() async throws {
        try Task.checkCancellation()
        if running < maxConcurrentFetches {
            running += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiting(id) }
        }
    }

    /// Hands the slot to the next waiting request, or frees it.
    private func releaseSlot() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    // MARK: Disk

    private enum Cached { case missing, noCover, cover }

    /// An empty file means "this book has no cover".
    private static func cached(_ file: URL) -> Cached {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int else { return .missing }
        return size == 0 ? .noCover : .cover
    }

    private func save(_ data: Data, to file: URL) {
        do {
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true // A cache: covers can be fetched again.
                var folder = folder
                try? folder.setResourceValues(values)
            }
            try data.write(to: file, options: .atomic)
        } catch {
            // Not cached: the cover is fetched again next time.
        }
    }

    static func fileName(for item: CloudItem) -> String {
        let identity = "\(item.fileID.map { "id:\($0)" } ?? "path:\(item.path)")\n\(item.etag ?? "")"
        let digest = SHA256.hash(data: Data(identity.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".img"
    }
}
