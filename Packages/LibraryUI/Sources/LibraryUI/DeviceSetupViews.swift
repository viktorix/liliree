import Core
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

public struct DeviceSetupCodeView: View {
    private let account: CloudAccount
    private let code: CGImage?
    @Environment(\.displayScale) private var displayScale

    public init(account: CloudAccount, configuration: SyncConfiguration) {
        self.account = account
        code = Self.makeCode(account: account, configuration: configuration)
    }

    public var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(spacing: 24) {
                    if let code {
                        qrImage(code)
                            .frame(maxWidth: 320)
                        VStack(spacing: 4) {
                            Text(verbatim: account.setupServerAddress)
                            Text(verbatim: account.loginName)
                        }
                        .font(.headline)
                        Text("Scan this code with the Camera app on your other iPhone or iPad. It doesn't contain your password.", bundle: .module)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 360)
                    } else {
                        Text("This server address can't be shared with a setup code.", bundle: .module)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: space.size.height)
            }
        }
        .navigationTitle(Text("Set Up Another Device", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func qrImage(_ code: CGImage) -> some View {
        Canvas { context, size in
            // Four white modules on each side, with an integer number of pixels per module.
            let available = min(size.width, size.height)
            let modulePixels = floor(available * displayScale / CGFloat(code.width + 8))
            let width = modulePixels * CGFloat(code.width) / displayScale
            let origin = floor((available - width) * displayScale / 2) / displayScale
            let image = Image(decorative: code, scale: displayScale).interpolation(.none)
            context.draw(image, in: CGRect(x: origin, y: origin, width: width, height: width))
        }
        .aspectRatio(1, contentMode: .fit)
        .background(.white)
        .accessibilityLabel(Text("Device setup QR code", bundle: .module))
    }

    private static func makeCode(account: CloudAccount, configuration: SyncConfiguration) -> CGImage? {
        guard let payload = try? DeviceSetupPayload(account: account, configuration: configuration),
              let link = try? DeviceSetupLink.encode(payload) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

public struct DeviceSetupView: View {
    let url: URL
    let library: LibraryStore
    let onScanSetupCode: () -> Void
    let model: DeviceSetupModel
    @Environment(\.dismiss) private var dismiss

    public init(
        url: URL,
        library: LibraryStore,
        model: DeviceSetupModel,
        onScanSetupCode: @escaping () -> Void
    ) {
        self.url = url
        self.library = library
        self.onScanSetupCode = onScanSetupCode
        self.model = model
    }

    public var body: some View {
        Group {
            if case let .signIn(signIn) = model.state {
                SignInView(
                    model: signIn, onScanSetupCode: onScanSetupCode,
                    dismissOnSignIn: false, onSignIn: model.completedLogin
                )
            } else {
                DeviceSetupStatusView(state: model.state) {
                    Task { await model.confirm(library: library) }
                } close: {
                    dismiss()
                }
            }
        }
        .task { await model.receive(url) }
        .onChange(of: finished) { _, finished in
            if finished { dismiss() }
        }
    }

    private var finished: Bool {
        if case .finished = model.state { true } else { false }
    }
}

private struct DeviceSetupStatusView: View {
    let state: DeviceSetupModel.State
    var confirm: () -> Void = {}
    var close: () -> Void = {}

    var body: some View {
        NavigationStack {
            GeometryReader { space in
                ScrollView {
                    VStack(spacing: 20) {
                        switch state {
                        case let .connecting(server):
                            ProgressView {
                                Text("Connecting to \(server)…", bundle: .module)
                            }
                        case let .confirmFolder(folder):
                            Text("Use the sync folder \(folder) from your other device?", bundle: .module)
                            Button(action: confirm) { Text("Use Sync Folder", bundle: .module) }
                                .buttonStyle(.borderedProminent)
                        case let .confirmAccount(current, next):
                            Text("Sign out of \(current.setupAccountLabel) and set up \(next.setupAccountLabel) instead?", bundle: .module)
                            Button(role: .destructive, action: confirm) {
                                Text("Sign Out and Set Up", bundle: .module)
                            }
                            .buttonStyle(.borderedProminent)
                        case let .message(message):
                            Text(message.text)
                        case .idle, .finished, .signIn:
                            EmptyView()
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: space.size.height)
                }
            }
            .navigationTitle(Text("Device Setup", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                switch state {
                case .confirmFolder, .confirmAccount:
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: close) { Text("Cancel", bundle: .module) }
                    }
                case .message:
                    ToolbarItem(placement: .confirmationAction) {
                        Button(action: close) { Text("Done", bundle: .module) }
                    }
                default:
                    ToolbarItem(placement: .confirmationAction) { EmptyView() }
                }
            }
        }
        .interactiveDismissDisabled(connecting)
    }

    private var connecting: Bool {
        if case .connecting = state { true } else { false }
    }
}

extension CloudAccount {
    var setupServerAddress: String {
        let address = serverURL.absoluteString
        guard let separator = address.range(of: "://") else { return address }
        return String(address[separator.upperBound...])
    }

    var setupAccountLabel: String {
        String(localized: "\(loginName) on \(setupServerAddress)", bundle: .module)
    }
}

#Preview("Setup Code") {
    NavigationStack {
        DeviceSetupCodeView(
            account: CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example")!, loginName: "reader"),
            configuration: .init()
        )
    }
}

#Preview("Unshareable Address") {
    NavigationStack {
        DeviceSetupCodeView(
            account: CloudAccount(provider: .nextcloud, serverURL: URL(string: "http://cloud.example")!, loginName: "reader"),
            configuration: .init()
        )
    }
}

#Preview("Connecting") { DeviceSetupStatusView(state: .connecting(server: "https://cloud.example")) }
#Preview("Update") { DeviceSetupStatusView(state: .message(.update)) }
#Preview("Unreadable Code") { DeviceSetupStatusView(state: .message(.unreadable)) }
#Preview("Offline") { DeviceSetupStatusView(state: .message(.offline)) }
#Preview("Already Set Up") { DeviceSetupStatusView(state: .message(.alreadySetUp)) }
#Preview("Different Folder") { DeviceSetupStatusView(state: .confirmFolder("/Reading/.liliree")) }
#Preview("Different Account") {
    let server = URL(string: "https://cloud.example")!
    DeviceSetupStatusView(state: .confirmAccount(
        current: CloudAccount(provider: .nextcloud, serverURL: server, loginName: "reader"),
        next: CloudAccount(provider: .nextcloud, serverURL: server, loginName: "writer")
    ))
}
#Preview("Different Login Name") {
    DeviceSetupStatusView(state: .message(.differentLogin(actual: "reader", expected: "bookworm")))
}
#Preview("Connection Error") {
    DeviceSetupStatusView(state: .message(.error(SignInModel.message(for: CloudError.server(statusCode: 500)))))
}
