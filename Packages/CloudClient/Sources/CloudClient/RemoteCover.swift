import Core
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CoverHTTPResponse: Sendable {
    let status: Int
    var data = Data()
    var contentRange: String?
    var etag: String?
}

struct CoverTransport: Sendable {
    let preview: @Sendable (_ fileID: String, _ pixelSize: Int, _ etag: String) async throws -> CoverHTTPResponse
    let range: @Sendable (_ request: URLRequest, _ byteLimit: Int) async throws -> CoverHTTPResponse

    private static let session = URLSession(configuration: .ephemeral, delegate: RangeRedirectPolicy(), delegateQueue: nil)

    static func readRange(_ request: URLRequest, byteLimit: Int) async throws -> CoverHTTPResponse {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw CoverUnavailable.archive }
        let status = response.statusCode
        guard status == 206 else {
            // A server that ignores Range may start sending the entire book as a 200.
            return CoverHTTPResponse(status: status)
        }
        guard response.expectedContentLength <= byteLimit,
              response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) != false else {
            throw CoverUnavailable.archive
        }
        var data = Data()
        data.reserveCapacity(byteLimit)
        for try await byte in bytes {
            guard data.count < byteLimit else { throw CoverUnavailable.archive }
            data.append(byte)
        }
        return CoverHTTPResponse(
            status: status, data: data,
            contentRange: response.value(forHTTPHeaderField: "Content-Range"),
            etag: response.value(forHTTPHeaderField: "ETag")
        )
    }
}

private final class RangeRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum CoverUnavailable: Error {
    case archive
}

struct RemoteCover {
    let transport: CoverTransport
    let webDAVURL: URL
    let authorization: String

    func fetch(item: CloudItem, format: BookFormat, pixelSize: Int) async throws -> Data? {
        if let fileID = item.fileID, !fileID.isEmpty, fileID.utf8.allSatisfy({ (48...57).contains($0) }) {
            let etag = item.etag?.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            let preview = try await transport.preview(fileID, pixelSize, etag)
            try Task.checkCancellation()
            if preview.status != 404 {
                guard (200..<300).contains(preview.status) else { throw CloudError.server(statusCode: preview.status) }
                if let image = Self.imageData(preview.data, maxPixelSize: pixelSize) { return image }
            }
        }

        guard format == .epub else { return nil }
        do {
            let resource = HTTPRangeResource(url: webDAVURL, authorization: authorization, transport: transport)
            let archive = try await RemoteZIP.open(resource)
            guard let container = try await archive.read("META-INF/container.xml", limit: Self.xmlLimit),
                  let packagePath = EPUBCoverXML.packagePath(in: container),
                  let package = try await archive.read(packagePath, limit: Self.xmlLimit),
                  let coverPath = EPUBCoverXML.coverPath(in: package, packagePath: packagePath),
                  let cover = try await archive.read(coverPath, limit: Self.imageLimit) else { return nil }
            try Task.checkCancellation()
            return Self.imageData(cover, maxPixelSize: pixelSize)
        } catch CoverUnavailable.archive {
            try Task.checkCancellation()
            return nil
        }
    }

    private static let xmlLimit = 256 * 1024
    private static let imageLimit = 8 * 1024 * 1024

    private static func imageData(_ data: Data, maxPixelSize: Int) -> Data? {
        guard !data.isEmpty, data.count <= imageLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        let isJPEG = type == UTType.jpeg.identifier
        let isPNG = type == UTType.png.identifier
        guard CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        if max(width, height) <= maxPixelSize, isJPEG || isPNG { return data }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        let outputType = isPNG ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(output, outputType.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        return CGImageDestinationFinalize(destination) && output.length <= imageLimit ? output as Data : nil
    }
}

enum RequestedByteRange: Sendable {
    case tail(Int)
    case bytes(Range<Int>)

    var header: String {
        switch self {
        case .tail(let count): "bytes=-\(count)"
        case .bytes(let range): "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
        }
    }

    var count: Int {
        switch self {
        case .tail(let count): count
        case .bytes(let range): range.count
        }
    }

    func resolve(total: Int) -> Range<Int> {
        switch self {
        case .tail(let count): max(0, total - count)..<total
        case .bytes(let range): range
        }
    }
}

struct HTTPRangeResource {
    let url: URL
    let authorization: String
    let transport: CoverTransport

    struct Chunk {
        let offset: Int
        let total: Int
        let data: Data
        let etag: String?
    }

    func read(_ requested: RequestedByteRange, etag: String? = nil) async throws -> Chunk {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(NextcloudSupport.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(requested.header, forHTTPHeaderField: "Range")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-Match") }
        let reply = try await transport.range(request, requested.count)
        try Task.checkCancellation()
        switch reply.status {
        case 206: break
        case 401: throw CloudError.unauthorized
        case 400..<500 where ![404, 412, 416].contains(reply.status), 500..<600:
            throw CloudError.server(statusCode: reply.status)
        default: throw CoverUnavailable.archive
        }

        guard let header = reply.contentRange, header.hasPrefix("bytes "),
              let slash = header.firstIndex(of: "/"), let total = Int(header[header.index(after: slash)...]), total > 0 else {
            throw CoverUnavailable.archive
        }
        let actual = requested.resolve(total: total)
        guard !actual.isEmpty, actual.upperBound <= total,
              header == "bytes \(actual.lowerBound)-\(actual.upperBound - 1)/\(total)",
              reply.data.count == actual.count,
              etag == nil || reply.etag == nil || etag == reply.etag else { throw CoverUnavailable.archive }

        let strongETag = reply.etag.flatMap { $0.hasPrefix("\"") && $0.hasSuffix("\"") ? $0 : nil }
        return Chunk(offset: actual.lowerBound, total: total, data: reply.data, etag: strongETag)
    }
}
