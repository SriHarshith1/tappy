import Foundation

/// Minimal HTTP/1.1 framing for Hands' loopback server. One request per connection.
public struct HTTPMessage: Sendable, Equatable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data

    public static let maxSize = 256 * 1024

    public enum Parse: Equatable {
        case incomplete
        case invalid
        case complete(HTTPMessage)
    }

    /// Parses buffered bytes; `.incomplete` means read more.
    public static func parse(_ data: Data) -> Parse {
        guard data.count <= maxSize else { return .invalid }
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid }
        let bodyStart = end.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return .incomplete }
        let path = String(start[1].split(separator: "?", maxSplits: 1).first ?? "")
        return .complete(HTTPMessage(method: String(start[0]), path: path, headers: headers,
                                     body: Data(data[bodyStart..<(bodyStart + length)])))
    }

    public static func response(status: Int, body: Data) -> Data {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found",
                      409: "Conflict", 503: "Service Unavailable"][status] ?? "Status"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
