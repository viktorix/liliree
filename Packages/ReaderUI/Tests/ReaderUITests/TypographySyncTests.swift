import Core
import CoreMocks
import Foundation
import Testing
@testable import ReaderUI

@MainActor
@Suite struct TypographySyncTests {
    let synced = SyncedReaderSettings(font: .georgia, fontSize: 1.2, lineSpacing: .relaxed, margins: .compact,
                                      theme: .dark, defaultReadingMode: .scroll, updatedAt: Date(timeIntervalSince1970: 1_000))

    final class Toggle {
        var on: Bool
        var remoteSettings: RemoteFileState
        init(on: Bool, remoteSettings: RemoteFileState = .absent) {
            self.on = on
            self.remoteSettings = remoteSettings
        }
    }

    func makeSettings() -> ReaderSettings {
        ReaderSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    func make(_ settings: ReaderSettings, _ sync: MockProgressSyncService, _ toggle: Toggle) -> TypographySync {
        let typography = TypographySync(
            settings: settings, sync: sync,
            isEnabled: { toggle.on },
            setEnabled: { toggle.on = $0 },
            remoteSettings: { toggle.remoteSettings }
        )
        settings.onUserChange = { typography.userChanged($0) }
        return typography
    }

    @Test func mappingKeepsEveryValue() {
        let preferences = ReaderPreferences(synced)
        #expect(preferences.font == .georgia)
        #expect(preferences.fontSize == 1.2)
        #expect(preferences.lineSpacing == .relaxed)
        #expect(preferences.margins == .compact)
        #expect(preferences.theme == .dark)
        #expect(preferences.defaultReadingMode == .scroll)
        var back = preferences.synced
        back.updatedAt = synced.updatedAt
        #expect(back == synced)
        for font in ReaderPreferences.Font.allCases { #expect(SyncedReaderSettings.Font(rawValue: font.rawValue) != nil) }
        for theme in ReaderPreferences.Theme.allCases { #expect(SyncedReaderSettings.Theme(rawValue: theme.rawValue) != nil) }
        for spacing in ReaderPreferences.Spacing.allCases { #expect(SyncedReaderSettings.Spacing(rawValue: spacing.rawValue) != nil) }
    }

    @Test func offNeitherReadsNorWrites() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let typography = make(settings, sync, Toggle(on: false))
        await typography.applyAfterLaunch()
        #expect(settings.preferences == ReaderPreferences())
        settings.preferences.fontSize = 1.5
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await sync.settings() == synced)
    }

    @Test func onAppliesAfterLaunchAndSavesChanges() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let typography = make(settings, sync, Toggle(on: true))
        await typography.applyAfterLaunch()
        #expect(settings.preferences == ReaderPreferences(synced))

        settings.preferences.theme = .light
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await sync.settings()?.theme == .light)
    }

    @Test func appliedSettingsAreNotSavedBack() async throws {
        let settings = makeSettings()
        var userChanges = 0
        settings.onUserChange = { _ in userChanges += 1 }
        settings.applySynced(ReaderPreferences(synced))
        #expect(userChanges == 0)
        settings.preferences.fontSize = 1.0
        #expect(userChanges == 1)
    }

    // MARK: Turning it on

    @Test func turningOnWithNothingOnTheServerSyncsThisDevice() async throws {
        let settings = makeSettings()
        settings.preferences.font = .iowan
        let sync = MockProgressSyncService()
        let toggle = Toggle(on: false, remoteSettings: .absent)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        #expect(toggle.on)
        #expect(typography.choice == nil)
        #expect(try await sync.settings()?.font == .iowan)
    }

    @Test func turningOnWithDifferentServerSettingsAsks() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .present)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        // Nothing changes until the user answers.
        #expect(typography.choice == synced)
        #expect(!toggle.on)
        #expect(settings.preferences == ReaderPreferences())
        #expect(try await sync.settings() == synced)
    }

    @Test func usingSyncedSettingsAppliesThem() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .present)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        await typography.choose(useSynced: true)
        #expect(toggle.on)
        #expect(settings.preferences == ReaderPreferences(synced))
        #expect(try await sync.settings() == synced)
    }

    @Test func keepingThisDevicesSettingsSavesThem() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .present)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        await typography.choose(useSynced: false)
        #expect(toggle.on)
        #expect(settings.preferences == ReaderPreferences())
        #expect(try await sync.settings()?.font == .system)
    }

    @Test func cancellingLeavesBothSides() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .present)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        typography.cancelChoice()
        #expect(!toggle.on)
        #expect(settings.preferences == ReaderPreferences())
        #expect(try await sync.settings() == synced)
    }

    @Test func sameSettingsTurnOnWithoutAsking() async {
        let settings = makeSettings()
        settings.applySynced(ReaderPreferences(synced))
        let toggle = Toggle(on: false, remoteSettings: .present)
        let typography = make(settings, MockProgressSyncService(settings: synced), toggle)
        await typography.setOn(true)
        #expect(toggle.on)
        #expect(typography.choice == nil)
    }

    @Test func unknownServerStateStaysOff() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .unknown)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        #expect(!toggle.on)
        #expect(typography.message != nil)
        #expect(try await sync.settings() == synced)
    }

    /// Turning it on while the server state is unknown: one retry of the launch pull, then
    /// `remoteSettings` again. `after` is the state the retry leaves.
    func makeRetrying(_ settings: ReaderSettings, _ sync: MockProgressSyncService, _ toggle: Toggle,
                      after: RemoteFileState, retries: @escaping @MainActor () -> Void) -> TypographySync {
        TypographySync(
            settings: settings, sync: sync,
            isEnabled: { toggle.on },
            setEnabled: { toggle.on = $0 },
            remoteSettings: { toggle.remoteSettings },
            retryPull: {
                retries()
                try? await sync.retryLaunchPull()
                toggle.remoteSettings = after
            }
        )
    }

    @Test func aRetryThatFindsServerSettingsReadsThem() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .unknown)
        var retries = 0
        let typography = makeRetrying(settings, sync, toggle, after: .present) { retries += 1 }
        await typography.setOn(true)
        #expect(retries == 1)
        #expect(typography.message == nil)
        // They differ from this device's: the usual question, with the server's settings.
        #expect(typography.choice == synced)
        await typography.choose(useSynced: true)
        #expect(toggle.on)
        #expect(settings.preferences == ReaderPreferences(synced))
    }

    @Test func aRetryThatFindsNoServerSettingsPublishesThisDevices() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService()
        let toggle = Toggle(on: false, remoteSettings: .unknown)
        var retries = 0
        let typography = makeRetrying(settings, sync, toggle, after: .absent) { retries += 1 }
        await typography.setOn(true)
        #expect(retries == 1)
        #expect(toggle.on)
        #expect(typography.message == nil)
        #expect(try await sync.settings().map { ReaderPreferences($0) } == settings.preferences)
    }

    @Test func aRetryThatStaysOfflineLeavesItOff() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: false, remoteSettings: .unknown)
        var retries = 0
        let typography = makeRetrying(settings, sync, toggle, after: .unknown) { retries += 1 }
        await typography.setOn(true)
        #expect(retries == 1)
        #expect(!toggle.on)
        #expect(typography.choice == nil)
        #expect(typography.message == "Couldn't check your server yet. Try again when you're online.")
        #expect(try await sync.settings() == synced)
    }

    @Test func aKnownServerStateDoesntRetry() async throws {
        let toggle = Toggle(on: false, remoteSettings: .absent)
        var retries = 0
        let typography = makeRetrying(makeSettings(), MockProgressSyncService(), toggle, after: .absent) { retries += 1 }
        await typography.setOn(true)
        #expect(toggle.on)
        #expect(retries == 0)
    }

    @Test func serverFileNotReadYetIsReadBeforeDeciding() async throws {
        // The server has settings.json, but this device hasn't read it: a launch pull fills it in.
        let settings = makeSettings()
        let sync = MockProgressSyncService()
        let toggle = Toggle(on: false, remoteSettings: .present)
        let typography = make(settings, sync, toggle)
        await typography.setOn(true)
        #expect(!toggle.on)
        #expect(typography.message != nil)
        #expect(try await sync.settings() == nil)
    }

    @Test func turningOffStopsSaving() async throws {
        let settings = makeSettings()
        let sync = MockProgressSyncService(settings: synced)
        let toggle = Toggle(on: true)
        let typography = make(settings, sync, toggle)
        await typography.setOn(false)
        #expect(!toggle.on)
        settings.preferences.fontSize = 2.0
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await sync.settings() == synced)
    }
}
