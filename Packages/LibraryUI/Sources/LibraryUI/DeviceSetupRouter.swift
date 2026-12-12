import Foundation
import Observation

/// Routes setup links and the sheets that can lead into setup.
@MainActor
@Observable
public final class DeviceSetupRouter {
    public indirect enum Sheet {
        case settings
        case signIn(SignInModel)
        case scanner(returnTo: Sheet?)
        case setup(URL, DeviceSetupModel)
    }

    public private(set) var sheet: Sheet?
    @ObservationIgnored private var queuedURL: URL?

    public init() {}

    public func showSettings() { sheet = .settings }
    public func showSignIn(_ model: SignInModel) { sheet = .signIn(model) }
    public func showScanner() { sheet = .scanner(returnTo: sheet) }
    public func dismiss() { sheet = nil }

    public func closeScanner(fallback: @autoclosure () -> SignInModel? = nil) {
        guard case let .scanner(previous) = sheet else { return }
        sheet = previous ?? fallback().map(Sheet.signIn)
    }

    public func receive(
        _ url: URL,
        dismissRelink: (() -> Void)? = nil,
        makeModel: () -> DeviceSetupModel
    ) {
        switch sheet {
        case let .setup(_, model) where model.isRunning: return
        case let .signIn(model) where model.phase != .idle: return
        default: break
        }

        if let dismissRelink {
            queuedURL = url
            dismissRelink()
        } else if queuedURL != nil {
            // The relink sheet is still dismissing. Present the latest link when it closes.
            queuedURL = url
        } else {
            if case let .setup(_, model) = sheet { model.supersede() }
            sheet = .setup(url, makeModel())
        }
    }

    public func relinkDidDismiss(makeModel: () -> DeviceSetupModel) {
        guard let url = queuedURL else { return }
        queuedURL = nil
        receive(url, makeModel: makeModel)
    }
}
