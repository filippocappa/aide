#if os(iOS)
import Combine
import Foundation
import UIKit
import WatchConnectivity

/// The phone's side of the Watch app (#58): hands the Watch the server's URL and token (the application context,
/// kept on the Watch in its keychain), and makes the requests the Watch can't make itself, since only the phone has
/// Tailscale. Only to this phone's own server: a request for any other address is refused.
@MainActor
final class WatchLink: NSObject {
    static let shared = WatchLink()

    private weak var settings: AppSettings?
    private var watching: AnyCancellable?
    /// Answers too big for one message, until the Watch has asked for all their parts (or two minutes).
    private var answers: [UUID: (parts: [Data], at: Date)] = [:]
    /// Requests coming up in pieces (a recording), until the last one is here (or two minutes).
    private var asking: [UUID: (pieces: [Int: Data], at: Date)] = [:]

    /// At launch (also a background one: a request from the Watch wakes the app).
    func start(settings: AppSettings) {
        guard WCSession.isSupported(), !settings.isPreview else { return }
        self.settings = settings
        WCSession.default.delegate = self
        WCSession.default.activate()
        // A new server or token in Settings goes to the Watch too.
        watching = settings.$serverURL.combineLatest(settings.$token)
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.sendConfig() }
    }

    private func sendConfig() {
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let config = settings?.apiConfig else { return }
        let context = [WatchRelay.serverURL: config.baseURL.absoluteString, WatchRelay.token: config.token]
        guard (session.applicationContext as? [String: String]) != context else { return }
        try? session.updateApplicationContext(context)
    }

    /// Answers the Watch, awake in the background as long as iOS allows (about 30 s). A longer reply is cut there and
    /// the Watch told at once, so it follows the chat instead of waiting for an answer that can't come.
    private func answer(_ data: Data, _ reply: @escaping (Data) -> Void) {
        let work = Task { await self.relay(data) }
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch relay") { work.cancel() }
        Task {
            reply(await work.value)
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    /// What the Watch asks: a request to make, answered with its first part, or another part of the last answer.
    private func relay(_ data: Data) async -> Data {
        guard let ask = try? WatchRelay.decode(WatchRelay.Ask.self, from: data) else { return Data() }
        if let next = ask.next { return part(next.index, of: next.id) }
        var asked = ask.request
        if let piece = ask.piece {
            guard let whole = gather(piece) else { // more to come
                let taken = WatchRelay.Part(id: piece.id, index: piece.index, count: 0, data: Data())
                return (try? WatchRelay.encode(taken)) ?? Data()
            }
            asked = try? WatchRelay.decode(WatchRelay.Request.self, from: whole)
        }
        guard let request = asked, let packed = try? WatchRelay.pack(await answer(request)) else { return Data() }
        answers = answers.filter { $0.value.at > Date().addingTimeInterval(-120) }
        let id = UUID()
        answers[id] = (WatchRelay.split(packed), Date())
        return part(0, of: id)
    }

    /// The whole request once every piece is here.
    private func gather(_ piece: WatchRelay.Part) -> Data? {
        asking = asking.filter { $0.value.at > Date().addingTimeInterval(-120) }
        var pieces = asking[piece.id]?.pieces ?? [:]
        pieces[piece.index] = piece.data
        guard pieces.count == piece.count else {
            asking[piece.id] = (pieces, Date())
            return nil
        }
        asking[piece.id] = nil
        return (0..<piece.count).reduce(into: Data()) { $0.append(pieces[$1] ?? Data()) }
    }

    /// Kept after it's sent, since the message carrying it may not arrive and be asked for again.
    private func part(_ index: Int, of id: UUID) -> Data {
        var part = WatchRelay.Part(id: id, index: index, count: 0, data: Data())
        if let parts = answers[id]?.parts, parts.indices.contains(index) {
            part.count = parts.count
            part.data = parts[index]
            if parts.count == 1 { answers[id] = nil }
        }
        return (try? WatchRelay.encode(part)) ?? Data()
    }

    /// The Watch's request, made here. Answers with what the server said, or with `error` when it didn't answer.
    private func answer(_ asked: WatchRelay.Request) async -> WatchRelay.Response {
        var answer = WatchRelay.Response(status: 0, headers: [:], body: Data(), error: nil)
        do {
            guard let base = settings?.apiConfig?.baseURL, asked.url.host == base.host, asked.url.scheme == base.scheme,
                  asked.url.port == base.port else {
                answer.error = "Not this phone's server."
                return answer
            }
            var request = URLRequest(url: asked.url, timeoutInterval: asked.timeout)
            request.httpMethod = asked.method
            request.httpBody = asked.body
            for (field, value) in asked.headers { request.setValue(value, forHTTPHeaderField: field) }
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if let http = response as? HTTPURLResponse {
                answer.status = http.statusCode
                // The body is already unzipped here: its old encoding and length would be wrong on the Watch.
                for case let (field as String, value as String) in http.allHeaderFields
                where !["content-encoding", "content-length"].contains(field.lowercased()) {
                    answer.headers[field] = value
                }
            }
            let streamed = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?
                .hasPrefix("text/event-stream") == true
            answer.body = try await Self.read(bytes, live: streamed ? asked.live : nil, as: answer)
        } catch {
            answer.error = error.localizedDescription
        }
        return answer
    }

    /// The whole body, off the main actor (it comes a byte at a time). A streamed reply is passed to the Watch as it
    /// comes, starting with an empty chunk: the server has the message.
    nonisolated private static func read(_ bytes: URLSession.AsyncBytes, live: UUID?,
                                         as answer: WatchRelay.Response) async throws -> Data {
        func pass(_ data: Data, _ offset: Int) {
            guard let live, data.count <= WatchRelay.partSize, WCSession.default.isReachable,
                  let message = try? WatchRelay.encode(WatchRelay.Live(id: live, status: answer.status,
                                                                       headers: answer.headers, offset: offset,
                                                                       data: data)) else { return }
            WCSession.default.sendMessageData(message, replyHandler: nil, errorHandler: nil)
        }
        if live != nil {
            pass(Data(), 0)
            return try await WatchRelay.follow(bytes, onChunk: pass)
        }
        var body = Data()
        for try await byte in bytes { body.append(byte) }
        // Streamed to a Watch that didn't ask for it live (an older build).
        let streamed = answer.headers.contains { $0.key.lowercased() == "content-type" && $0.value.hasPrefix("text/event-stream") }
        return streamed ? WatchRelay.withoutPages(body) : body
    }
}

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.sendConfig() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Switched to another Watch: start again with that one.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    /// The Watch app installed, or a Watch paired: it gets the server's address.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.sendConfig() }
    }

    /// The Watch has nothing yet and asks.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        guard message[WatchRelay.wantConfig] != nil else { return replyHandler([:]) }
        Task { @MainActor in
            guard let config = self.settings?.apiConfig else { return replyHandler([:]) }
            replyHandler([WatchRelay.serverURL: config.baseURL.absoluteString, WatchRelay.token: config.token])
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data,
                             replyHandler: @escaping (Data) -> Void) {
        Task { @MainActor in self.answer(messageData, replyHandler) }
    }
}
#endif
