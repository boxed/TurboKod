import SwiftUI
import XCTest
@testable import TurboKod

/// A Claude chat: the model from scripted events, and the phone's screens
/// on a real relay of the scratch Mac's, with a scripted Claude behind it
/// (tests/fixtures/fake_claude.py).
@MainActor
final class ChatTests: XCTestCase {
    private func relay(_ session: ChatSession, _ lines: String...) {
        for line in lines { session.received(Array((line + "\n").utf8)) }
    }

    private static let live = "-\t" + #"{"type":"relay","event":"live","next":9}"#

    private func connected() -> (ChatSession, sent: () -> [JSONObject]) {
        let session = ChatSession(root: "/p")
        var sent: [JSONObject] = []
        session.connected { data in
            sent.append(try! JSONSerialization.jsonObject(with: data) as! JSONObject)
        }
        return (session, { sent })
    }

    func testToolsResultsAndAnInterruption() {
        let (session, _) = connected()
        relay(session,
              "0\t" + #"{"type":"relay","event":"said","text":"What is here?"}"#,
              "1\t" + #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"/p/a.py","old_string":"a\nb\nc","new_string":"a\nB\nBB\nc"}}]}}"#)
        // A line in two pieces.
        session.received(Array("2\t{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",".utf8))
        relay(session, #""tool_use_id":"t1","content":"done"}]}}"#,
              "3\t" + #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Bash","input":{"command":"ls"}}]}}"#,
              "4\t" + #"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
              "5\t" + #"{"type":"result","subtype":"error_during_execution","is_error":true}"#, Self.live)
        XCTAssertEqual(session.items.map(\.kind), [.said, .tool, .tool, .notice])
        XCTAssertEqual(session.items[1].state, .done)
        XCTAssertEqual(session.items[2].state, .stopped)
        XCTAssertEqual(ChatText.summary(session.items[1], root: "/p"), "a.py")
        let counts = ChatText.changeCounts(session.items[1])
        XCTAssertEqual(counts?.added, 2)
        XCTAssertEqual(counts?.removed, 1)
        XCTAssertEqual(session.state, "idle", "stopping it isn't a failure")
        XCTAssertEqual(session.next, 9)
    }

    func testAMessageLostWithTheConnectionComesBackAsTheDraft() {
        let (session, sent) = connected()
        XCTAssertFalse(session.say("too early"))
        relay(session, Self.live)
        XCTAssertTrue(session.say("one"))
        XCTAssertTrue(session.say("two"))
        XCTAssertEqual(sent().map { $0["text"] as? String }, ["one", "two"])
        session.disconnected()
        XCTAssertFalse(session.say("nobody listens"))
        session.connected { _ in }
        // The relay got the first of them.
        relay(session, "9\t" + #"{"type":"relay","event":"said","text":"one"}"#, Self.live)
        XCTAssertEqual(session.items.map(\.text), ["one"])
        XCTAssertEqual(session.draft, "two")
        XCTAssertEqual(session.sending, [])
    }

    func testAQuestionThatTakesSeveral() async throws {
        let (session, sent) = connected()
        relay(session, Self.live, "9\t" + #"{"type":"control_request","request_id":"q","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which?","multiSelect":true,"options":[{"label":"A"},{"label":"B"},{"label":"C"}]},{"question":"Sure?","options":[{"label":"Yes, all"}]}]}}}"#)
        XCTAssertEqual(session.choices.map(\.label), ["A", "B", "C", "Send the checked ones"])
        session.choose(session.choices[0])
        XCTAssertEqual(session.checked, [], "a tap meant for what was there before")
        try await Task.sleep(for: .milliseconds(600))
        session.choose(session.choices[2])
        session.choose(session.choices[0])
        session.choose(session.choices[3])
        XCTAssertEqual(session.promptTitle, "Sure?")
        try await Task.sleep(for: .milliseconds(600))
        session.draft = "quite"
        session.sendDraft()
        XCTAssertNil(session.prompt)
        let response = try XCTUnwrap(sent().last?["response"] as? JSONObject)
        let input = try XCTUnwrap(response["updatedInput"] as? JSONObject)
        XCTAssertEqual(input["answers"] as? [String: String], ["Which?": "A, C", "Sure?": "quite"])
    }

    func testResume() {
        let (session, _) = connected()
        relay(session, "0\t" + #"{"type":"relay","event":"said","text":"old"}"#, Self.live)
        session.say("/resume")
        XCTAssertEqual(session.sending, ["/resume"])
        relay(session, "-\t" + #"{"type":"relay","event":"took","text":"/resume"}"#)
        XCTAssertEqual(session.sending, [])
        relay(session, "9\t" + #"{"type":"relay","event":"resumed","session":"b"}"#,
              "10\t" + #"{"type":"user","message":{"role":"user","content":"earlier"}}"#,
              "11\t" + #"{"type":"system","subtype":"init","session_id":"b"}"#)
        XCTAssertEqual(session.items.map(\.text), ["earlier"])
        XCTAssertEqual(session.state, "idle")
    }

    func testHeadlines() {
        func headline(_ tool: String, _ input: JSONObject) -> [String] {
            var item = ChatItem(id: 0, kind: .tool)
            item.tool = tool
            item.input = input
            let line = ChatText.headline(item, root: "/p")
            return [line.name, line.code, line.detail]
        }
        XCTAssertEqual(headline("Edit", ["file_path": "/p/a.py"]), ["Edit", "a.py", ""])
        XCTAssertEqual(headline("Bash", ["command": "ls", "description": "List files"]), ["", "", "List files"])
        XCTAssertEqual(headline("Bash", ["command": "ls"]), ["Run", "ls", ""])
        XCTAssertEqual(ChatText.title(model: "claude-opus-5-6"), "Opus 5.6")
        XCTAssertEqual(ChatText.title(model: "claude-opus-4-20250514"), "Opus 4")
        XCTAssertEqual(ChatText.title(model: ""), "Model")
    }

    func testMarkdownBlocks() {
        let blocks = ChatMarkdown.blocks("- one\n  1. deep\n\n  still one\n- two\n\n| a | b |\n|---|--:|\n| | 1 |\n\n```\nx\n\ny\n```")
        let shown = blocks.map { block -> String in
            switch block {
            case .item(let depth, let marker, let text): return "\(depth)\(marker)\(String(text.characters))"
            case .table(let rows, let alignments):
                return rows.map { $0.map { String($0.characters) }.joined(separator: ",") }.joined(separator: "/") + "\(alignments[1])"
            case .code(let source): return source
            default: return "?"
            }
        }
        XCTAssertEqual(shown, ["1•one", "21.deep", "1still one", "1•two", "a,b/,1right", "x\n\ny"])
    }

    /// A long conversation replays quickly: the phone gets all of it.
    func testALongReplay() {
        let (session, _) = connected()
        let line = "0\t" + #"{"type":"assistant","message":{"content":[{"type":"text","text":""# + String(repeating: "word ", count: 400) + "\"}]}}\n"
        let all = Array((String(repeating: line, count: 3000) + Self.live + "\n").utf8)
        let start = Date()
        for at in stride(from: 0, to: all.count, by: 32768) { session.received(Array(all[at..<min(at + 32768, all.count)])) }
        XCTAssertEqual(session.items.count, 3000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    // MARK: against the scratch Mac

    private func wait(_ what: String, _ done: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("never saw \(what)")
    }

    func testAChatOnTheMac() async throws {
        let tests = RemoteE2ETests()
        let (connection, project) = try await tests.connected()
        let remote = connection.remote!
        let chat = try await remote.newChat(project: project)
        let link = ChatLink(connection: connection, chat: chat)
        let session = link.session
        link.show()
        try await wait("the relay") { session.live }
        XCTAssertTrue(session.say("table"))
        try await wait("the table") { session.items.contains { $0.text.contains("| Name | Size |") } && session.state == "idle" }
        try await tests.screen(NavigationStack { ChatScreen(connection: connection, chat: chat) }, "chat", seconds: 3)

        // A permission, answered here; the Mac's list knows of it.
        session.say("permission")
        try await wait("the prompt") { session.prompt != nil }
        try await wait("the Mac to know") { await remote.chats(project: project).first?.claude == "blocked" }
        let shown = await remote.chats(project: project)
        XCTAssertEqual(shown.map(\.title), ["table"])
        XCTAssertEqual(shown.map(\.detail), ["Bash: rm -rf build"])
        try await tests.screen(NavigationStack { ChatScreen(connection: connection, chat: chat) }, "chat-permission", seconds: 3)
        let open = try await remote.projects()
        let info = try XCTUnwrap(open.first { $0.root == project })
        try await tests.screen(NavigationStack { ProjectView(connection: connection, project: info) },
                               "chat-project", seconds: 3)
        try await tests.screen(NavigationStack { ProjectsView(connection: connection) }, "chat-inbox", seconds: 4) { window in
            // The Mac's stats, then "Needs you" over "Open" and what opens a project.
            let list = try XCTUnwrap(tests.list(tests.navigation(window.rootViewController)?.topViewController?.view))
            XCTAssertEqual(list.numberOfSections, 4)
            XCTAssertEqual(list.numberOfItems(inSection: 1), 1, "the chat")
        }
        session.choose(session.choices[0])
        try await wait("the answer to count") { session.items.last?.text == "Behavior: allow" }

        // What pinged while nobody looked, seen by opening it.
        try await wait("a bell") { await remote.chats(project: project).first?.unseen ?? 0 > 0 }
        let pinged = try await remote.pinged(group: project, root: nil)
        XCTAssertEqual(pinged.compactMap(\.chat?.dir), [chat.dir])
        try await remote.chatSeen(dir: chat.dir)
        let left = await remote.chats(project: project)
        XCTAssertEqual(left.first?.unseen, 0)

        // The question's card, and stopping.
        session.say("question")
        try await wait("the question") { session.prompt != nil }
        try await tests.screen(NavigationStack { ChatScreen(connection: connection, chat: chat) }, "chat-question", seconds: 2)
        session.choose(session.choices[1])
        try await wait("the pick") { session.items.last?.text.contains("Blue") == true }
        session.say("slow")
        try await wait("Claude to be working") { session.streaming == "Still " }
        try await tests.screen(NavigationStack { ChatScreen(connection: connection, chat: chat) }, "chat-working", seconds: 2)
        session.interrupt()
        try await wait("the stop") { session.items.last?.text == "Interrupted" && session.state == "idle" }

        // Left and come back to: the rest of the log, nothing twice.
        let count = session.items.count
        link.hide()
        link.show()
        try await wait("the relay again") { session.live }
        XCTAssertEqual(session.items.count, count)

        // Ended here: gone everywhere.
        session.end()
        try await wait("the end") { session.gone }
        try await wait("the Mac to drop it") { await remote.chats(project: project).isEmpty }
        link.hide()
    }
}
