import Core
import Foundation
import ReadiumShared

/// `BookLocator` (Core) and Readium's `Locator` share the same JSON shape.
extension BookLocator {
    public init(_ locator: Locator) throws {
        try self.init(jsonString: locator.jsonString())
    }
}

extension Locator {
    public init?(_ bookLocator: BookLocator) throws {
        let json = try JSONValue(jsonString: bookLocator.jsonString(), warnings: nil)
        try self.init(json: json, warnings: nil)
    }
}
