import Foundation

@main struct Client {
    static func main() async {
        do {
            let previous = [Message(role: "assistant", text: "Earlier")]
            let prompt = Message(role: "user", text: "Follow-up")
            let reply = Message(role: "assistant", text: "Done")
            let turn = PendingTurn(prompt: prompt.text, answer: reply.text, before: previous)
            for tail in [[], [reply], [prompt], [prompt, reply]] {
                guard turn.overlay(on: previous + tail).messages == previous + [prompt, reply] else { exit(10) }
            }
            // Steps can be saved before the prompt shows up in history: the prompt still goes first.
            let steps = Message(role: "steps", text: "", steps: [Step(kind: "tool", action: "Ran", detail: "x", status: "running")])
            guard PendingTurn(prompt: prompt.text, answer: nil, before: previous).overlay(on: previous + [steps]).messages
                    == previous + [prompt, steps] else { exit(9) }
            let running = PendingTurn(prompt: prompt.text, answer: nil, before: previous)
            guard running.overlay(on: previous).messages == previous + [prompt],
                  running.overlay(on: previous + [prompt]).inserted.isEmpty,
                  turn.overlay(on: [prompt, reply]).inserted.isEmpty else { exit(11) }
            let capped = PendingTurn(prompt: prompt.text, answer: reply.text, before: previous + [reply])
            guard capped.overlay(on: [prompt, reply]).inserted.isEmpty,
                  capped.overlay(on: [reply, prompt]).messages == [reply, prompt, reply] else { exit(12) }
            let padded = Message(role: "user", text: "  Follow-up\n")
            guard capped.overlay(on: [padded, reply]).inserted.isEmpty else { exit(13) }
            let prefix = String(repeating: "x", count: 16000)
            let long = PendingTurn(prompt: prefix + "more", answer: nil, before: [])
            guard long.overlay(on: [Message(role: "user", text: prefix + "…")]).inserted.isEmpty else { exit(14) }
            let link = "https://example.org/post?x=1\n\nCan we reply?"
            let urlTurn = PendingTurn(prompt: link, answer: nil, before: previous)
            let saved = Message(role: "user", text: "Open " + link)
            guard urlTurn.overlay(on: previous + [saved]).messages == previous + [saved] else { exit(17) }
            let earlier = Message(role: "user", text: saved.text, eventID: "0:10")
            let anchor = Message(role: "assistant", text: "Done", eventID: "0:11")
            let repeatLink = PendingTurn(prompt: link, answer: nil, before: previous + [earlier, anchor])
            guard repeatLink.overlay(on: [earlier, anchor]).inserted == [2],
                  repeatLink.overlay(on: [earlier, anchor, Message(role: "user", text: saved.text, eventID: "0:12")]).inserted.isEmpty,
                  running.overlay(on: previous + [Message(role: "user", text: "Open Follow-up")]).inserted == [2]
            else { exit(18) }
            // Aside can save the reply with other text than the CLI returned: the saved reply is then the only copy.
            guard turn.overlay(on: previous + [prompt, Message(role: "assistant", text: "Done, with a citation [1].")]).inserted.isEmpty
            else { exit(19) }
            let line = readLine()!
            let invite = try JSONDecoder().decode(API.self, from: Data(line.utf8))
            let bad = API(hosts: invite.hosts, port: invite.port, pin: String(repeating: "0", count: 64), code: invite.code)
            guard (try? await API.pair(String(decoding: JSONEncoder().encode(bad), as: UTF8.self))) == nil else { exit(2) }
            let api = try await API.pair(line)
            guard (try? await API.pair(line)) == nil else { exit(3) }
            let chats = try await api.sessions()
            let models = try await api.models()
            guard chats.count == 1, models.first?.provider == "demo" else { exit(4) }
            let history = try await api.history(chats[0].id, limit: 1000), messages = history.messages
            let tagged = try await api.history(chats[0].id, limit: 1000, last: history)
            guard history.tag == nil, tagged.messages == messages, try await api.history(chats[0].id, limit: 1000, last: tagged).messages
                == [messages[1], Message(role: "user", text: "More")] else { exit(20) }
            guard messages.last?.text == "Hello", messages.first?.startedAt == "2026-09-01T12:03:04.123Z",
                  messages.last?.endedAt == "2026-09-01T12:03:11.456Z" else { exit(5) }
            // If only the previous finish time arrived, a repeated follow-up is still new.
            let again = PendingTurn(prompt: "Hi", answer: nil, before: [messages[0], Message(role: "assistant", text: "Hello")])
            guard again.overlay(on: messages).inserted == [2] else { exit(15) }
            let result = try await api.act("new", id: nil, prompt: "Test", model: models.first, effort: "high", speed: "fast")
            guard result.answer == "Received" else { exit(6) }
            _ = try await api.act("resume", id: result.id, prompt: "Test", model: nil, photos: [Data(repeating: 255, count: 200000)])
            guard try await api.image(result.id, path: "test") == Data([1, 2, 3]) else { exit(16) }
            for action in ["resume", "steer", "queue", "stop"] {
                let r = try await api.act(action, id: result.id, prompt: action == "stop" ? nil : "Test", model: nil)
                guard r.id == result.id else { exit(7) }
            }
            let tabs = try await api.tabs()
            guard tabs.first?.active == true else { exit(8) }
            let page = try API.destination("Example.org")
            guard page.absoluteString == "https://example.org/",
                  (try? API.destination("file:///etc/hosts")) == nil,
                  (try? API.destination("https://name@example.org/")) == nil,
                  try API.destination("don't panic").query == "q=don%27t%20panic",
                  try API.destination("c++").query == "q=c%2B%2B",
                  try API.destination("rain or shine").host == "duckduckgo.com",
                  try ["Node.js", "@openai", "iOS18.2", "12:30", "alice@example.org", "example.org/foo bar"].allSatisfy({ try API.destination($0).host == "duckduckgo.com" }),
                  try API.destination("example.org/a?b=1").absoluteString == "https://example.org/a?b=1",
                  try API.destination("10.0.0.2:8080").host == "10.0.0.2" else { exit(9) }
            try await api.openOnMac(page)
            try await api.remove(result.id, permanently: false)
            try await api.remove(result.id, permanently: true)
        } catch { print("Fixture request failed:", error.localizedDescription); exit(1) }
    }
}
