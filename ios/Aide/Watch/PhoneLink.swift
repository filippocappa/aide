import Foundation
import WatchConnectivity

/// The Watch's side of WatchConnectivity (#58): the server's URL and token from the phone (the application context,
/// saved in the Watch's keychain through `AppSettings`), and whether the phone is near enough to carry a request.
@MainActor
final class PhoneLink: NSObject, ObservableObject {
    static let shared = PhoneLink()

    private weak var settings: AppSettings?

    func start(settings: AppSettings) {
        self.settings = settings
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// The phone can take a message now (the app wakes for it, in the background too).
    var phoneNear: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated && WCSession.default.isReachable
    }

    /// No address yet: ask the phone for it.
    func askForConfig() {
        guard phoneNear else { return }
        WCSession.default.sendMessage([WatchRelay.wantConfig: true], replyHandler: { reply in
            Task { @MainActor in self.take(reply) }
        }, errorHandler: nil)
    }

    private func take(_ context: [String: Any]) {
        guard let settings, let url = context[WatchRelay.serverURL] as? String,
              let token = context[WatchRelay.token] as? String, !url.isEmpty, !token.isEmpty else { return }
        if settings.serverURL != url { settings.serverURL = url }
        if settings.token != token { settings.token = token }
    }
}

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let context = session.receivedApplicationContext
        Task { @MainActor in
            self.take(context)
            if self.settings?.isConfigured == false { self.askForConfig() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in self.take(context) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in
            if self.settings?.isConfigured == false { self.askForConfig() }
        }
    }
}

/// Requests the Watch can't make itself, made by the phone: a `URLSession` with this protocol sends each request to
/// the phone (`WatchLink` there) and hands back what the server answered. A phone out of reach, or one that couldn't
/// reach the server either, is a connection error, so `APIClient` says "Can't reach the server".
final class PhoneRelay: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var stopped = false

    /// A session whose every request goes through the phone.
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PhoneRelay.self]
        return URLSession(configuration: config)
    }

    override func startLoading() {
        guard let url = request.url else { return fail(.badURL) }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return fail(.cannotConnectToHost) }
        let asked = WatchRelay.Request(url: url, method: request.httpMethod ?? "GET",
                                       headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request),
                                       timeout: request.timeoutInterval)
        guard let data = try? WatchRelay.encode(asked) else { return fail(.cannotParseResponse) }
        session.sendMessageData(data, replyHandler: { [weak self] reply in
            self?.answer(reply)
        }, errorHandler: { [weak self] error in
            let timedOut = (error as? WCError)?.code == .messageReplyTimedOut
            self?.fail(timedOut ? .timedOut : .cannotConnectToHost)
        })
    }

    override func stopLoading() { stopped = true }

    private func answer(_ reply: Data) {
        guard !stopped else { return }
        guard let answer = try? WatchRelay.decode(WatchRelay.Response.self, from: reply) else {
            return fail(.cannotParseResponse)
        }
        guard answer.error == nil, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                             headerFields: answer.headers) else {
            return fail(.cannotConnectToHost)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail(_ code: URLError.Code) {
        guard !stopped else { return }
        client?.urlProtocol(self, didFailWithError: URLError(code))
    }

    /// A request's body reaches a URLProtocol as a stream, not `httpBody`.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
