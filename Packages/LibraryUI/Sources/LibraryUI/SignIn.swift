import AuthenticationServices
import Core
import CoreMocks
import Observation
import SwiftUI
import UIKit

/// Signing in with Nextcloud Login Flow v2: the user enters their server address, approves
/// access on their server's own page in a browser sheet, and the app gets an app password.
/// The app never sees the user's real password.
@MainActor
@Observable
public final class SignInModel {
    public enum Phase: Equatable, Sendable {
        case idle
        /// Asking the server to start a login.
        case connecting
        /// The browser sheet is open; waiting for the user to approve access.
        case waitingForApproval
    }

    /// Shows the login page and returns when the user closes it. Cancelling the task closes it.
    public typealias Browser = @MainActor @Sendable (URL) async throws -> Void

    public var serverAddress = ""
    public private(set) var phase: Phase = .idle
    /// A plain-language problem from the last attempt.
    public private(set) var errorMessage: String?
    private(set) var startsAutomatically = false

    @ObservationIgnored private let login: any CloudLoginService
    @ObservationIgnored private let browser: Browser
    @ObservationIgnored private let closeGrace: Duration

    /// `closeGrace`: after the user closes the browser, how long to keep waiting for an
    /// approval that may still be on its way (the app polls the server every few seconds).
    public init(login: any CloudLoginService, browser: @escaping Browser = WebLoginSession.present, closeGrace: Duration = .seconds(5)) {
        self.login = login
        self.browser = browser
        self.closeGrace = closeGrace
    }

    func prefillForAutomaticSignIn(_ url: URL) {
        serverAddress = url.absoluteString
        startsAutomatically = true
    }

    public var canSignIn: Bool {
        phase == .idle && !serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Runs the whole login. Returns the account, or `nil` if the user cancelled or it failed
    /// (then `errorMessage` says why).
    public func signIn() async -> CloudAccount? {
        await signIn(automatically: false)
    }

    func signIn(automatically: Bool) async -> CloudAccount? {
        guard phase == .idle, !automatically || startsAutomatically else { return nil }
        startsAutomatically = false
        errorMessage = nil
        guard let url = Self.serverURL(from: serverAddress) else {
            errorMessage = CloudError.invalidServerURL.errorDescription
            return nil
        }
        phase = .connecting
        defer { phase = .idle }
        do {
            let flow = try await login.beginLogin(serverURL: url)
            try Task.checkCancellation()
            phase = .waitingForApproval
            return try await approve(flow)
        } catch is CancellationError {
            return nil
        } catch {
            errorMessage = Self.message(for: error)
            return nil
        }
    }

    private enum Event: Sendable {
        case approved(CloudAccount)
        case browserClosed
        case gaveUp
    }

    /// Shows the login page while polling for approval. Closes the page once approved.
    private func approve(_ flow: LoginFlow) async throws -> CloudAccount? {
        let login = login
        let browser = browser
        let closeGrace = closeGrace
        return try await withThrowingTaskGroup(of: Event.self) { group in
            group.addTask { .approved(try await login.completeLogin(flow)) }
            group.addTask {
                try? await browser(flow.loginURL)
                return .browserClosed
            }
            defer { group.cancelAll() }
            while let event = try await group.next() {
                switch event {
                case let .approved(account):
                    return account
                case .browserClosed:
                    if Task.isCancelled { return nil }
                    group.addTask {
                        try await Task.sleep(for: closeGrace)
                        return .gaveUp
                    }
                case .gaveUp:
                    return nil // The user closed the page without approving.
                }
            }
            return nil
        }
    }

    /// "cloud.example.com" → "https://cloud.example.com". `nil` if it isn't a web address.
    static func serverURL(from text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(), !host.isEmpty else { return nil }
        return url
    }

    static func message(for error: any Error) -> String {
        switch error as? CloudError {
        case .offline:
            String(localized: "You're offline. Connect to the internet to sign in.", bundle: .module)
        case .notFound, .server(statusCode: 404):
            String(localized: "There's no Nextcloud server at that address. Check it and try again.", bundle: .module)
        case .server(statusCode: 408):
            String(localized: "Sign-in took too long. Try again.", bundle: .module)
        case .unauthorized:
            String(localized: "The server didn't accept the sign-in. Try again.", bundle: .module)
        case let error?:
            error.errorDescription ?? String(localized: "The server had a problem. Try again later.", bundle: .module)
        case nil:
            String(localized: "Couldn't connect to that server. Check the address and try again.", bundle: .module)
        }
    }
}

/// The sign-in sheet: server address, then the server's login page.
public struct SignInView: View {
    @State private var model: SignInModel
    @State private var attempt: Task<Void, Never>?
    @FocusState private var addressFocused: Bool
    @Environment(\.dismiss) private var dismiss
    private let onSignIn: (CloudAccount) -> Void

    private let onScanSetupCode: (() -> Void)?
    private let dismissOnSignIn: Bool

    public init(login: any CloudLoginService, onSignIn: @escaping (CloudAccount) -> Void) {
        self.init(model: SignInModel(login: login), onSignIn: onSignIn)
    }

    public init(
        model: SignInModel,
        onScanSetupCode: (() -> Void)? = nil,
        dismissOnSignIn: Bool = true,
        onSignIn: @escaping (CloudAccount) -> Void
    ) {
        _model = State(initialValue: model)
        self.onScanSetupCode = onScanSetupCode
        self.dismissOnSignIn = dismissOnSignIn
        self.onSignIn = onSignIn
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        String(localized: "Server Address", bundle: .module),
                        text: $model.serverAddress,
                        prompt: Text(verbatim: "cloud.example.com")
                    )
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit { start() }
                    .disabled(model.phase != .idle)
                    .accessibilityIdentifier("signIn.serverAddress")
                } header: {
                    Text("Nextcloud Server", bundle: .module)
                } footer: {
                    if let error = model.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    } else {
                        Text("You'll sign in on your server's own page. Liliree never sees your password.", bundle: .module)
                    }
                }

                if let onScanSetupCode, model.phase == .idle {
                    Section {
                        Button(String(localized: "Scan Setup Code", bundle: .module), action: onScanSetupCode)
                    }
                }

                if model.phase == .waitingForApproval {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Waiting for you to sign in…", bundle: .module)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "Sign In", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: .module)) {
                        attempt?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.phase == .idle {
                        Button(String(localized: "Next", bundle: .module)) { start() }
                            .disabled(!model.canSignIn)
                    } else {
                        ProgressView()
                    }
                }
            }
            .interactiveDismissDisabled(model.phase != .idle)
            .onAppear {
                if model.startsAutomatically {
                    start(automatically: true)
                } else {
                    addressFocused = true
                }
            }
            .onDisappear { attempt?.cancel() }
        }
    }

    private func start(automatically: Bool = false) {
        guard model.canSignIn, attempt == nil else { return }
        attempt = Task {
            defer { attempt = nil }
            guard let account = await model.signIn(automatically: automatically), !Task.isCancelled else { return }
            onSignIn(account)
            if dismissOnSignIn { dismiss() }
        }
    }
}

/// Opens a login page in `ASWebAuthenticationSession`. Login Flow v2 doesn't redirect back
/// to the app, so the sheet stays until the user closes it or the task is cancelled
/// (after the app has its app password).
@MainActor
public final class WebLoginSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<Void, any Error>?

    /// Returns when the user closes the page. Throws `CancellationError` when cancelled.
    public static func present(_ url: URL) async throws {
        try await WebLoginSession().run(url)
    }

    private func run(_ url: URL) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                // The callback scheme is never called: the server shows "Account connected"
                // instead of redirecting.
                let session = ASWebAuthenticationSession(url: url, callback: .customScheme("liliree-login")) { [weak self] _, error in
                    Task { @MainActor in self?.finish(error) }
                }
                session.presentationContextProvider = self
                self.session = session
                if !session.start() { finish(CloudError.invalidServerURL) }
            }
        } onCancel: {
            Task { @MainActor in
                self.session?.cancel()
                self.finish(CancellationError())
            }
        }
    }

    private func finish(_ error: (any Error)?) {
        guard let continuation else { return }
        self.continuation = nil
        session = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    public nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}

#Preview {
    SignInView(model: SignInModel(login: MockCloudLoginService(approvalDelay: .seconds(3))) { _ in
        try await Task.sleep(for: .seconds(60))
    }) { _ in }
}
