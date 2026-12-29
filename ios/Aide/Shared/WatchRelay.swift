import Foundation

/// What the Watch and the phone say to each other over WatchConnectivity (#58): the server's address and token,
/// handed to the Watch, and a request the Watch can't make itself, which the phone makes for it (the phone has
/// Tailscale; the Watch doesn't). Binary property lists, to keep each message small. A message holds about 64 KB, so
/// the server's answer goes back compressed and in parts: the first as the reply to the request, the rest as the
/// Watch asks for them, from what the phone kept. A request too big for one message (a recording) goes up in pieces the
/// same way. The request itself is only ever made once. A streamed chat reply is also passed on as it comes (`Live`).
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
        /// Set for a streamed reply: the phone sends what has come so far as `Live` messages with this id.
        var live: UUID?
    }

    /// What the Watch sends: a request to make, a piece of one, or the next part of an answer it has the start of.
    struct Ask: Codable {
        var request: Request?
        var next: Next?
        /// Of an encoded `Request`; the last piece is answered as the request itself is.
        var piece: Part?
    }

    /// Part of a streamed reply while it's still coming, from the phone. The answer to the request still has the whole
    /// body, so one of these lost on the way only shows later: `offset` says where in the body its data goes.
    struct Live: Codable {
        var id: UUID
        var status: Int
        var headers: [String: String]
        var offset: Int
        var data: Data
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

    /// Follows a streamed reply an event at a time, without its `page` events. `onChunk` gets what came since the last
    /// one and where it starts: the steps at once, the reply's words a few at a time (`every` seconds), the final event
    /// not at all (it's in the body this returns).
    static func follow<S: AsyncSequence>(_ bytes: S, every: TimeInterval = 0.2,
                                         onChunk: (Data, Int) async -> Void) async throws -> Data where S.Element == UInt8 {
        var body = Data(), event = Data()
        var passed = 0
        var last = Date.distantPast
        for try await byte in bytes {
            event.append(byte)
            guard byte == 10, event.suffix(2) == Data([10, 10]) else { continue }
            defer { event.removeAll(keepingCapacity: true) }
            if event.starts(with: Data("event: page\n".utf8)) { continue }
            body.append(event)
            if event.starts(with: Data("event: reply\n".utf8)) { continue }
            let words = event.starts(with: Data("event: text\n".utf8))
            guard !words || Date().timeIntervalSince(last) >= every else { continue }
            await onChunk(body.subdata(in: passed..<body.count), passed)
            passed = body.count
            last = Date()
        }
        body.append(event)
        return body
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PropertyListDecoder().decode(type, from: data)
    }
}
