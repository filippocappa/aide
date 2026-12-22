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

    /// The Watch's request, made here. Answers with what the server said, or with `error` when it didn't answer.
    private func relay(_ data: Data) async -> Data {
        var answer = WatchRelay.Response(status: 0, headers: [:], body: Data(), error: nil)
        do {
            let asked = try WatchRelay.decode(WatchRelay.Request.self, from: data)
            guard let base = settings?.apiConfig?.baseURL, asked.url.host == base.host, asked.url.scheme == base.scheme,
                  asked.url.port == base.port else {
                answer.error = "Not this phone's server."
                return (try? WatchRelay.encode(answer)) ?? Data()
            }
            var request = URLRequest(url: asked.url, timeoutInterval: asked.timeout)
            request.httpMethod = asked.method
            request.httpBody = asked.body
            for (field, value) in asked.headers { request.setValue(value, forHTTPHeaderField: field) }
            // Woken in the background for this: ask for the time a chat reply takes.
            let task = UIApplication.shared.beginBackgroundTask(withName: "watch relay")
            defer { UIApplication.shared.endBackgroundTask(task) }
            let (body, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse {
                answer.status = http.statusCode
                // The body is already unzipped here: its old encoding and length would be wrong on the Watch.
                for case let (field as String, value as String) in http.allHeaderFields
                where !["content-encoding", "content-length"].contains(field.lowercased()) {
                    answer.headers[field] = value
                }
            }
            answer.body = body
        } catch {
            answer.error = error.localizedDescription
        }
        return (try? WatchRelay.encode(answer)) ?? Data()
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
        Task { @MainActor in replyHandler(await self.relay(messageData)) }
    }
}
#endif
