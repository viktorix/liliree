import Core
import Foundation

public enum DeviceSetupLink {
    private static let version = 1
    private static let base64URLCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    )

    private enum Invalid: Error { case link }

    public static func isSetupURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "liliree" && url.host()?.lowercased() == "setup"
    }

    public static func encode(_ payload: DeviceSetupPayload) throws -> URL {
        let encoded = try JSONEncoder().encode(payload).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "liliree://setup?v=\(version)&d=\(encoded)")!
    }

    public static func decode(_ url: URL) throws -> DeviceSetupPayload {
        guard isSetupURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.path.isEmpty, components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil,
              let items = components.queryItems else { throw Invalid.link }

        let versions = items.filter { $0.name == "v" }
        guard versions.count == 1, let versionText = versions[0].value,
              let version = Int(versionText) else { throw Invalid.link }
        if version > Self.version {
            throw SyncSchemaError.newerSetupSchema(found: version, supported: Self.version)
        }
        let payloads = items.filter { $0.name == "d" }
        guard version == Self.version, payloads.count == 1,
              let encoded = payloads[0].value, !encoded.isEmpty,
              encoded.unicodeScalars.allSatisfy(base64URLCharacters.contains) else { throw Invalid.link }
        let base64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding) else { throw Invalid.link }
        return try JSONDecoder().decode(DeviceSetupPayload.self, from: data)
    }
}
