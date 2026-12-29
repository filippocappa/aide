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

    /// When the phone last stayed out of reach through a whole wait.
    private var farAt: Date?

    /// Whether the phone is near, given up to two seconds: just after launch (or the wrist raised) the session isn't
    /// up yet and the phone looks far, so the first read went straight to an address only the phone can reach and hung
    /// there. Not waited for again within half a minute of finding it far.
    func waitForPhone() async -> Bool {
        if phoneNear { return true }
        if let farAt, Date().timeIntervalSince(farAt) < 30 { return false }
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if phoneNear { return true }
        }
        farAt = Date()
        return false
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

    /// A reply still being written, a piece at a time.
    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        PhoneRelay.take(live: messageData)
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
/// reach the server either, is a connection error, so `APIClient` says "Can't reach the server". A big request goes up
/// in pieces and a big answer comes in parts, each asked for in turn (again, if it doesn't arrive): the phone makes the
/// request once. A streamed reply also comes as it's written (`WatchRelay.Live`), so its steps and words show at once.
final class PhoneRelay: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// The streamed replies being waited for, by the id the phone sends their chunks with.
    private static var streaming: [UUID: PhoneRelay] = [:]
    private static let streamingLock = NSLock()

    /// Everything below: chunks and answers come on WatchConnectivity's queue, `stopLoading` on the session's.
    private let lock = NSRecursiveLock()
    private var stopped = false
    private var live: UUID?
    /// The answer so far, and how many parts of it have come.
    private var received = Data()
    private var parts = 0
    /// How much of a streamed body was already handed on, once its first chunk came.
    private var passed: Int?

    /// A session whose every request goes through the phone.
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PhoneRelay.self]
        return URLSession(configuration: config)
    }

    /// A chunk of a reply that's still being written, from the phone.
    static func take(live data: Data) {
        guard let chunk = try? WatchRelay.decode(WatchRelay.Live.self, from: data) else { return }
        streamingLock.withLock { streaming[chunk.id] }?.take(chunk)
    }

    override func startLoading() {
        guard let url = request.url else { return fail(.badURL) }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            WatchLog.note("the phone is out of reach")
            return fail(.cannotConnectToHost)
        }
        if request.value(forHTTPHeaderField: "Accept")?.contains("text/event-stream") == true {
            let id = UUID()
            live = id
            Self.streamingLock.withLock { Self.streaming[id] = self }
        }
        let asked = WatchRelay.Request(url: url, method: request.httpMethod ?? "GET",
                                       headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request),
                                       timeout: request.timeoutInterval, live: live)
        guard let whole = try? WatchRelay.encode(asked) else { return fail(.cannotParseResponse) }
        if whole.count <= WatchRelay.partSize {
            send(WatchRelay.Ask(request: asked), tries: 1) { [weak self] in self?.take($0) }
        } else {
            send(piece: 0, of: WatchRelay.split(whole), id: UUID())
        }
    }

    override func stopLoading() {
        lock.withLock { stopped = true }
        if let live { _ = Self.streamingLock.withLock { Self.streaming.removeValue(forKey: live) } }
    }

    /// A big request, a piece at a time: each may be sent again but the last, on which the phone makes the request.
    private func send(piece index: Int, of pieces: [Data], id: UUID) {
        let piece = WatchRelay.Part(id: id, index: index, count: pieces.count, data: pieces[index])
        let last = index == pieces.count - 1
        send(WatchRelay.Ask(piece: piece), tries: last ? 1 : 3) { [weak self] reply in
            guard let self else { return }
            if last { return self.take(reply) }
            guard let taken = try? WatchRelay.decode(WatchRelay.Part.self, from: reply), taken.id == id else {
                return self.fail(.cannotConnectToHost) // a phone app from before pieces
            }
            self.send(piece: index + 1, of: pieces, id: id)
        }
    }

    /// `tries` more than 1 only for a part of an answer or a piece of a request: a request may have run even when its
    /// reply got lost.
    private func send(_ ask: WatchRelay.Ask, tries: Int, then: @escaping (Data) -> Void) {
        guard !lock.withLock({ stopped }) else { return }
        guard let data = try? WatchRelay.encode(ask) else { return fail(.cannotParseResponse) }
        WCSession.default.sendMessageData(data, replyHandler: then, errorHandler: { [weak self] error in
            guard let self else { return }
            if tries > 1 { return self.send(ask, tries: tries - 1, then: then) }
            WatchLog.note("the phone didn't take it: \(error.localizedDescription)")
            let timedOut = (error as? WCError)?.code == .messageReplyTimedOut
            self.fail(timedOut ? .timedOut : .cannotConnectToHost)
        })
    }

    private func take(_ reply: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        guard let part = try? WatchRelay.decode(WatchRelay.Part.self, from: reply), part.count > 0,
              part.index == parts else { return fail(.cannotParseResponse) }
        received.append(part.data)
        parts += 1
        if parts < part.count {
            let next = WatchRelay.Next(id: part.id, index: parts)
            return send(WatchRelay.Ask(next: next), tries: 3) { [weak self] in self?.take($0) }
        }
        answer()
    }

    /// The next piece of a streamed body. One that doesn't follow on (another was lost) waits for the whole answer.
    private func take(_ chunk: WatchRelay.Live) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, chunk.offset == passed ?? 0 else { return }
        if passed == nil {
            guard open(status: chunk.status, headers: chunk.headers) else { return }
            passed = 0
        }
        guard !chunk.data.isEmpty else { return }
        client?.urlProtocol(self, didLoad: chunk.data)
        passed = chunk.offset + chunk.data.count
    }

    private func answer() {
        guard let answer = try? WatchRelay.unpack(received) else { return fail(.cannotParseResponse) }
        if let error = answer.error {
            WatchLog.note("the phone couldn't reach the server: \(error)")
            return fail(.cannotConnectToHost)
        }
        if passed == nil {
            guard open(status: answer.status, headers: answer.headers) else { return fail(.cannotConnectToHost) }
        }
        let rest = answer.body.dropFirst(passed ?? 0) // what didn't come live
        stopped = true // a chunk still on its way is in it
        client?.urlProtocol(self, didLoad: Data(rest))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func open(status: Int, headers: [String: String]) -> Bool {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                                    headerFields: headers) else { return false }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        return true
    }

    private func fail(_ code: URLError.Code) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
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
