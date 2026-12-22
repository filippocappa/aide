import Foundation

/// What the Watch and the phone say to each other over WatchConnectivity (#58): the server's address and token,
/// handed to the Watch, and a request the Watch can't make itself, which the phone makes for it (the phone has
/// Tailscale; the Watch doesn't). Binary property lists, to keep each message small.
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

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PropertyListDecoder().decode(type, from: data)
    }
}
