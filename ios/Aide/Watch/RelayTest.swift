import Foundation

extension WatchStore {
    /// `-relayTest YES` at launch: tries the way through the phone on the real pair, which no simulator has, and
    /// prints how each step went (`devicectl device process launch --console`). It changes nothing: a count of 0
    /// more, a recording the server refuses for its type, and one short message in a chat of its own, deleted after.
    func testRelay() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let clock = ContinuousClock(), begun = clock.now
        func say(_ words: String) {
            let at = (clock.now - begun).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2)))
            print("RELAY \(at): \(words)")
            WatchLog.note("test \(at): \(words)")
        }
        func step(_ name: String, _ body: () async throws -> String) async {
            do { say("\(name): \(try await body())") } catch { say("\(name) FAILED: \(error) · \(error.localizedDescription)") }
        }
        say("phone near: \(await PhoneLink.shared.waitForPhone())")
        var limit: Habit?
        for (way, api) in [("phone", relayed), ("direct", direct)] {
            await step("\(way), read habits") {
                let list = try await api.habits()
                limit = limit ?? list.first(where: \.isLimit)
                return "\(list.count)"
            }
        }
        await step("phone, count +0") {
            guard let limit else { return "no limit habit" }
            return "\(try await relayed.countHabit(limit.id, add: 0).count ?? -1)"
        }
        for size in [12_000, 120_000] {
            await step("phone, \(size / 1000) KB recording") {
                do {
                    return try await relayed.transcribe(Data(repeating: 7, count: size), type: "text/plain", language: "en")
                } catch APIError.server(415, _) { return "arrived" }
            }
        }
        await step("phone, a message") {
            let chat = try await relayed.createConversation(agent: "aide")
            var events = 0
            let reply = try await relayed.chatLive("This is a test of the Watch. Answer with just: ok", conversationID: chat.id,
                                                   onOpen: { say("  the server has it") },
                                                   onText: { words, _ in events += 1; say("  words: \(words)") },
                                                   onTeam: { _ in }, onStep: { _, step, _ in say("  step: \(step)") })
            try await relayed.deleteConversation(chat.id)
            return "\(reply.reply) (\(events) live)"
        }
        say("done")
    }
}
