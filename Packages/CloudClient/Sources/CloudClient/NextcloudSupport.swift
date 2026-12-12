import Core
import Foundation
import NextcloudKit
import os
#if canImport(UIKit)
import UIKit
#endif

enum NextcloudSupport {
    static let userAgent = "Liliree"
    private static let disableSDKLogging: Void = NKLogFileManager.configure(logLevel: .disabled)

    @MainActor static var loginUserAgent: String {
        #if canImport(UIKit)
        "\(userAgent) (\(UIDevice.current.model))"
        #else
        userAgent
        #endif
    }

    static func makeKit() -> NextcloudKit {
        _ = disableSDKLogging
        return .shared
    }

    static func normalizeServer(_ url: URL) throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            throw CloudError.invalidServerURL
        }
        components.scheme = "https"
        components.host = host.lowercased()
        if components.port == 443 { components.port = nil }
        while components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        guard let server = components.url else { throw CloudError.invalidServerURL }
        return server
    }

    // NextcloudKit's string APIs apply their own percent-encoding.
    static func sdkBaseURL(_ server: URL) -> String {
        let path = server.path(percentEncoded: false)
        return String(server.absoluteString.dropLast(server.path(percentEncoded: true).count)) + path
    }

    static func check(_ error: NKError, path: String = "/") throws {
        try Task.checkCancellation()
        guard error.errorCode != 0 else { return }
        switch error.kind {
        case .cancelled: throw CancellationError()
        case .offline: throw CloudError.offline
        case .unauthorized: throw CloudError.unauthorized
        case .notFound: throw CloudError.notFound(path: path)
        default: throw CloudError.server(statusCode: error.errorCode)
        }
    }

    static func isUnreachable(_ error: NKError, httpStatus: Int?) -> Bool {
        // The SDK also classifies HTTP 502 as unreachable. Keep HTTP failures as server errors.
        httpStatus == nil && (error.kind == .serverUnreachable || error.errorCode == NSURLErrorTimedOut)
    }

    static func installSession(in kit: NextcloudKit, id: String, account: CloudAccount, credential: NextcloudCredential) {
        kit.appendSession(
            account: id,
            urlBase: sdkBaseURL(account.serverURL),
            user: account.loginName,
            userId: credential.userID,
            password: credential.appPassword,
            userAgent: userAgent,
            groupIdentifier: ""
        )
    }
}

/// NextcloudKit's continuation-based APIs need an explicit bridge to Swift task cancellation.
func nextcloudRequest<Result: Sendable>(
    _ request: @Sendable (@Sendable @escaping (URLSessionTask) -> Void) async throws -> Result
) async throws -> Result {
    let state = OSAllocatedUnfairLock(initialState: (task: Optional<URLSessionTask>.none, cancelled: false))
    return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try await request { task in
            let cancelled = state.withLock {
                $0.task = task
                return $0.cancelled
            }
            if cancelled { task.cancel() }
        }
    } onCancel: {
        let task = state.withLock {
            $0.cancelled = true
            return $0.task
        }
        task?.cancel()
    }
}
