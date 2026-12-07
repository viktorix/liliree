import Core
import Foundation
import Observation

extension ReaderPreferences {
    /// The same preferences as `settings.json` stores them. Raw values match.
    public init(_ synced: SyncedReaderSettings) {
        self.init()
        font = Font(rawValue: synced.font.rawValue) ?? .system
        fontSize = synced.fontSize
        lineSpacing = Spacing(rawValue: synced.lineSpacing.rawValue) ?? .normal
        margins = Spacing(rawValue: synced.margins.rawValue) ?? .normal
        theme = Theme(rawValue: synced.theme.rawValue) ?? .system
        defaultReadingMode = synced.defaultReadingMode
    }

    /// For `settings.json`. The engine stamps the save time.
    public var synced: SyncedReaderSettings {
        SyncedReaderSettings(
            font: .init(rawValue: font.rawValue) ?? .system,
            fontSize: fontSize,
            lineSpacing: .init(rawValue: lineSpacing.rawValue) ?? .normal,
            margins: .init(rawValue: margins.rawValue) ?? .normal,
            theme: .init(rawValue: theme.rawValue) ?? .system,
            defaultReadingMode: defaultReadingMode
        )
    }
}

/// "Sync Typography": font, size, spacing, margins, theme and default reading mode in
/// `settings.json`. The toggle is per device and off by default.
///
/// - **Off:** `settings.json` is neither read nor written.
/// - **On:** after each launch pull, the synced settings are used; each change the user makes
///   is saved.
/// - **Turning it on:** if the server already has settings that differ from this device's,
///   the user chooses which to keep. Neither side is overwritten without asking. If the engine
///   can't say whether the server has `settings.json` (no completed launch pull), the launch
///   pull is retried once; if it still can't say, the toggle stays off.
@MainActor
@Observable
public final class TypographySync {
    /// Synced settings that differ from this device's, waiting for the user's choice.
    public private(set) var choice: SyncedReaderSettings?
    /// Why the toggle couldn't be turned on, in plain words.
    public private(set) var message: String?
    public private(set) var isWorking = false

    @ObservationIgnored private let settings: ReaderSettings
    @ObservationIgnored private let sync: any ProgressSyncService
    @ObservationIgnored private let isEnabled: @MainActor () -> Bool
    @ObservationIgnored private let setEnabled: @MainActor (Bool) throws -> Void
    @ObservationIgnored private let remoteSettings: @MainActor () async -> RemoteFileState
    @ObservationIgnored private let retryPull: @MainActor () async -> Void

    /// - Parameters:
    ///   - isEnabled: Whether typography sync is on for this device and account (false when signed out).
    ///   - setEnabled: Stores the toggle on this device.
    ///   - remoteSettings: Whether the sync folder has `settings.json`, from the engine's last
    ///     completed launch pull. `.unknown` keeps the toggle off.
    ///   - retryPull: Retries a launch pull that didn't complete and waits a short time for it.
    ///     Called once when turning it on finds `remoteSettings` `.unknown`.
    public init(
        settings: ReaderSettings,
        sync: any ProgressSyncService,
        isEnabled: @escaping @MainActor () -> Bool,
        setEnabled: @escaping @MainActor (Bool) throws -> Void,
        remoteSettings: @escaping @MainActor () async -> RemoteFileState,
        retryPull: @escaping @MainActor () async -> Void = {}
    ) {
        self.settings = settings
        self.sync = sync
        self.isEnabled = isEnabled
        self.setEnabled = setEnabled
        self.remoteSettings = remoteSettings
        self.retryPull = retryPull
    }

    /// After a launch pull: uses the synced settings, if typography sync is on.
    public func applyAfterLaunch() async {
        guard isEnabled(), let synced = (try? await sync.settings()) ?? nil else { return }
        settings.applySynced(ReaderPreferences(synced))
    }

    /// A change the user made on this device: saved, if typography sync is on.
    public func userChanged(_ preferences: ReaderPreferences) {
        guard isEnabled() else { return }
        let sync = sync
        Task { try? await sync.save(preferences.synced) }
    }

    /// The toggle. Turning it on may set `choice` and wait for `choose(useSynced:)`.
    public func setOn(_ on: Bool) async {
        message = nil
        guard on else {
            choice = nil
            store(false)
            return
        }
        guard !isEnabled() else { return }
        isWorking = true
        defer { isWorking = false }
        var state = await remoteSettings()
        if state == .unknown {
            // Offline at launch, say, and back online now: one more try before giving up.
            await retryPull()
            state = await remoteSettings()
        }
        switch state {
        case .unknown:
            message = String(localized: "Couldn't check your server yet. Try again when you're online.", bundle: .module)
        case .absent:
            // Nothing to overwrite: this device's settings become the synced ones.
            guard store(true) else { return }
            try? await sync.save(settings.preferences.synced)
        case .present:
            var synced = (try? await sync.settings()) ?? nil
            if synced == nil {
                // On the server but not read yet: read it before deciding anything.
                try? await sync.pullOnLaunch()
                synced = (try? await sync.settings()) ?? nil
            }
            guard let synced else {
                message = String(localized: "Couldn't read your synced reading settings. Try again later.", bundle: .module)
                return
            }
            if ReaderPreferences(synced) == settings.preferences {
                store(true)
            } else {
                choice = synced
            }
        }
    }

    /// The answer to "Use your synced reading settings, or keep this device's?"
    public func choose(useSynced: Bool) async {
        guard let synced = choice else { return }
        choice = nil
        guard store(true) else { return }
        if useSynced {
            settings.applySynced(ReaderPreferences(synced))
        } else {
            // The user chose this device's settings: they become the synced ones.
            try? await sync.save(settings.preferences.synced)
        }
    }

    /// Cancels turning it on. Both sides stay as they are.
    public func cancelChoice() {
        choice = nil
    }

    @discardableResult
    private func store(_ enabled: Bool) -> Bool {
        do {
            try setEnabled(enabled)
            return true
        } catch {
            message = String(localized: "Couldn't save this setting. Try again.", bundle: .module)
            return false
        }
    }
}
