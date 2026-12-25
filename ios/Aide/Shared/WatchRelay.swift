import Foundation

/// What the Watch and the phone say to each other over WatchConnectivity (#58): the server's address and token,
/// handed to the Watch, and a request the Watch can't make itself, which the phone makes for it (the phone has
/// Tailscale; the Watch doesn't). Binary property lists, to keep each message small. A message holds about 64 KB, so
/// the server's answer goes back compressed and in parts: the first as the reply to the request, the rest as the
/// Watch asks for them, from what the phone kept. The request itself is only ever made once.
enum WatchRelay {
    /// The application context's keys: the phone's server URL and API token.
    static let serverURL = "serverURL"
    static let token = "token"
    /// A message from the Watch asking for them again (it has none yet).
    static let wantConfig = "wantConfig"

    struct Request: Codable {
        var url: URL
        var method: String
        var headers: [String: String]
        var body: Data?
        var timeout: TimeInterval
    }

    /// What the Watch sends: a request to make, or the next part of an answer it has the start of.
    struct Ask: Codable {
        var request: Request?
        var next: Next?
    }

    struct Next: Codable {
        var id: UUID
        var index: Int
    }

    /// What the phone sends back: one part of a packed `Response`.
    struct Part: Codable {
        var id: UUID
        var index: Int
        /// How many there are; 0 when the phone no longer has this answer.
        var count: Int
        var data: Data
    }

    /// The most a part carries, well under WatchConnectivity's 65,536 bytes a message.
    static let partSize = 48 * 1024

    struct Response: Codable {
        var status: Int
        var headers: [String: String]
        var body: Data
        /// Set when the phone couldn't reach the server either (the request never got an answer).
        var error: String?
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    static func pack(_ response: Response) throws -> Data {
        try (encode(response) as NSData).compressed(using: .zlib) as Data
    }

    static func unpack(_ data: Data) throws -> Response {
        try decode(Response.self, from: (data as NSData).decompressed(using: .zlib) as Data)
    }

    static func split(_ data: Data) -> [Data] {
        stride(from: 0, to: data.count, by: partSize).map { start in
            data.subdata(in: start..<min(start + partSize, data.count))
        }
    }

    /// A streamed reply without its `page` events: pictures of Aide's browser, most of its size, which the Watch
    /// doesn't show.
    static func withoutPages(_ stream: Data) -> Data {
        let events = String(decoding: stream, as: UTF8.self).components(separatedBy: "\n\n")
        return Data(events.filter { !$0.hasPrefix("event: page\n") }.joined(separator: "\n\n").utf8)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PropertyListDecoder().decode(type, from: data)
    }
}
