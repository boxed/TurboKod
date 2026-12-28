import Foundation

// One Claude chat as a viewer of its relay sees it (docs/claude-relay.md):
// the Swift counterpart of src/turbokod/claude_session.mojo, for the phone
// and the Mac's native panes. It owns no connection: whoever does calls
// `connected`, `received` and `disconnected`.

public typealias JSONObject = [String: Any]

public struct ChatItem: Identifiable, Equatable {
    public enum Kind { case said, text, tool, notice }
    public enum ToolState { case running, done, failed, stopped }

    public let id: Int
    public let kind: Kind
    public var text = ""
    public var tool = ""
    var toolID = ""
    public var input: JSONObject = [:]
    public var result = ""
    public var state = ToolState.done

    /// Only a tool call changes once it's there, by its result.
    public static func == (a: ChatItem, b: ChatItem) -> Bool {
        a.id == b.id && a.state == b.state && a.result.utf8.count == b.result.utf8.count
    }
}

/// A model Claude offers (its `initialize` answer, through the relay's
/// `models`).
public struct ChatModel: Equatable {
    /// What `setModel` takes: an alias or a full name.
    public let value: String
    public let name: String
    public let description: String
    /// The full name it stands for now, as `model` says the one in use.
    public let resolved: String
    /// An older one, not offered first.
    public let more: Bool
}

/// A tool call waiting for the user: a permission, a question or a plan.
public struct ChatPrompt {
    public let id: String
    public let tool: String
    let toolID: String
    public let input: JSONObject
    let suggestions: [JSONObject]

    var questions: [JSONObject] { tool == "AskUserQuestion" ? input["questions"] as? [JSONObject] ?? [] : [] }
}

public struct ChatChoice: Identifiable {
    enum Kind {
        case allow
        /// Allow, and this from now on as well.
        case allowAlso(JSONObject)
        case deny
        case option
        /// The checked options of a question that takes several.
        case submit
    }

    public let id: Int
    let kind: Kind
    public let label: String
    public var detail = ""

    public var isDeny: Bool { if case .deny = kind { return true } else { return false } }
    public var isOption: Bool { if case .option = kind { return true } else { return false } }
}

@MainActor
public final class ChatSession: ObservableObject {
    public private(set) var items: [ChatItem] = []
    /// The message being written.
    public private(set) var streaming = ""
    public private(set) var prompts: [ChatPrompt] = []
    public private(set) var busySince: Date?
    /// What Claude is doing besides working.
    public private(set) var activity = ""
    public private(set) var failed = false
    public private(set) var model = ""
    public private(set) var mode = ""
    public private(set) var commands: [String] = []
    /// Past the replay: what's shown is how things are now.
    public private(set) var live = false
    /// Something was live once: a gap since isn't the first load.
    public private(set) var loaded = false
    /// Ended, here or on another screen.
    public private(set) var gone = false
    /// Why there's no conversation, "" when nothing is wrong.
    public private(set) var problem = ""
    /// The log's first event not seen, for `join --from`.
    public private(set) var next = 0
    /// Sent, not in the log yet.
    public private(set) var sending: [String] = []
    /// Claude's guess at the user's next message, after a turn (its
    /// `--prompt-suggestions`); "" once another turn starts.
    public private(set) var suggestion = ""
    /// What the user called the chat (`rename`); "" for none.
    public private(set) var name = ""
    /// What Claude offers, as the relay last said; empty until it has.
    public private(set) var models: [ChatModel] = []

    public var draft = "" { willSet { objectWillChange.send() } }
    /// Tool calls opened or closed by hand, against their default.
    public private(set) var toggled: Set<Int> = []
    public private(set) var checked: Set<Int> = []
    /// The choice the keyboard is on.
    public private(set) var chosen = 0

    /// The project's folder: paths under it are shown without it.
    public let root: String
    private var send: ((Data) -> Void)?
    private var buffer: [UInt8] = []
    private var nextID = 0
    private var sessionID = ""
    private var refusedModes: Set<String> = []
    private var askedMode = ""
    private var question = 0
    private var answers: [String: String] = [:]
    private var promptSince = Date.distantPast
    private var answered: Set<String> = []
    private var recalled = 0
    private var changeWaiting = false
    private var lastChange = Date.distantPast

    public init(root: String) { self.root = root }

    // MARK: connection

    /// A new stream of the relay's begins, from `next`; `send` writes to it.
    public func connected(send: @escaping (Data) -> Void) {
        self.send = send
        buffer = []
        streaming = ""
        live = false
    }

    public func disconnected() {
        send = nil
        live = false
        changed(now: true)
    }

    /// There's no conversation to show, for this reason.
    public func failed(_ reason: String) {
        problem = reason
        changed(now: true)
    }

    public func received(_ bytes: [UInt8]) {
        buffer += bytes
        var start = 0
        let wasLive = live
        while let newline = buffer[start...].firstIndex(of: 0x0A) {
            heardLine(buffer[start..<newline])
            start = newline + 1
        }
        guard start > 0 else { return }
        buffer.removeSubrange(..<start)
        // A replay is shown once it's all here.
        if live || gone || !problem.isEmpty { changed(now: !wasLive) }
    }

    /// Tell the views, at most twenty times a second: text streams in
    /// much faster than that.
    private func changed(now: Bool) {
        let wait = 0.05 - Date().timeIntervalSince(lastChange)
        if now || wait <= 0 {
            lastChange = Date()
            objectWillChange.send()
        } else if !changeWaiting {
            changeWaiting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.changeWaiting = false
                self?.changed(now: true)
            }
        }
    }

    private func heardLine(_ line: ArraySlice<UInt8>) {
        guard let tab = line.firstIndex(of: 0x09),
              let event = try? JSONSerialization.jsonObject(with: Data(line[(tab + 1)...])) as? JSONObject
        else { return }
        if let number = Int(String(decoding: line[..<tab], as: UTF8.self)) { next = number + 1 }
        heard(event)
    }

    // MARK: what the user does

    private func tell(_ message: JSONObject) {
        guard live, let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        send?(data + [0x0A])
    }

    /// Say `text`, or false when nobody is listening.
    @discardableResult
    public func say(_ text: String) -> Bool {
        guard live, !gone, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        tell(["op": "say", "text": text])
        sending.append(text)
        recalled = 0
        changed(now: true)
        return true
    }

    /// Send the draft: a message, the answer to a question, or what to do
    /// instead of what Claude asks to.
    public func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, !gone, !text.isEmpty else { return }
        guard let prompt, settled else {
            if say(text) { draft = "" }
            return
        }
        draft = ""
        if prompt.questions.isEmpty { deny(prompt, text) } else { answerQuestion(prompt, text) }
    }

    public func interrupt() { tell(["op": "interrupt"]) }
    public func setModel(_ name: String) { tell(["op": "model", "model": name]) }
    public func setMode(_ name: String) {
        askedMode = name
        tell(["op": "mode", "mode": name])
    }
    /// Call the chat `name` on every screen ("" for its first message):
    /// the relay keeps it, and says `renamed`.
    public func rename(_ name: String) { tell(["op": "rename", "title": name]) }
    /// End the conversation, on every screen. Claude keeps its transcript.
    public func end() { tell(["op": "stop"]) }

    public func toggle(_ id: Int) {
        toggled.formSymmetricDifference([id])
        changed(now: true)
    }

    /// The user's messages by age, for bringing one back: the draft as it
    /// was `back` messages ago, false when there's none.
    public func recall(_ back: Int) -> Bool {
        let said = items.filter { $0.kind == .said }
        let to = recalled + back
        guard to >= 0, to <= said.count, recalled > 0 || draft.isEmpty else { return false }
        recalled = to
        draft = to == 0 ? "" : said[said.count - to].text
        return true
    }

    /// The suggestion, while there's nothing else for the box to be: no
    /// question, nothing written.
    public var shownSuggestion: String { prompt == nil && draft.isEmpty ? suggestion : "" }

    /// Put the suggestion in the box, false when none is shown.
    @discardableResult
    public func takeSuggestion() -> Bool {
        let text = shownSuggestion
        guard !text.isEmpty else { return false }
        draft = text
        return true
    }

    // MARK: prompts

    /// The one to answer now: the first that hasn't been.
    public var prompt: ChatPrompt? { prompts.first { !answered.contains($0.id) } }

    /// Long enough on screen for a tap to be meant for it.
    private var settled: Bool { Date().timeIntervalSince(promptSince) > 0.5 }

    private var currentQuestion: JSONObject {
        guard let questions = prompt?.questions, question < questions.count else { return [:] }
        return questions[question]
    }

    public var takesSeveral: Bool { currentQuestion["multiSelect"] as? Bool ?? false }

    public var promptTitle: String {
        guard let prompt else { return "" }
        if !prompt.questions.isEmpty { return currentQuestion["question"] as? String ?? "" }
        if prompt.tool == "ExitPlanMode" { return "Go ahead with this plan?" }
        return "Claude wants to use \(prompt.tool)"
    }

    /// The command Claude wants to run: what's allowed has to be in sight,
    /// wherever the transcript is scrolled.
    var promptCommand: String { prompt?.tool == "Bash" ? prompt?.input["command"] as? String ?? "" : "" }

    public var choices: [ChatChoice] {
        guard let prompt else { return [] }
        var out: [ChatChoice] = []
        func add(_ kind: ChatChoice.Kind, _ label: String, _ detail: String = "") {
            out.append(ChatChoice(id: out.count, kind: kind, label: label, detail: detail))
        }
        if !prompt.questions.isEmpty {
            for option in currentQuestion["options"] as? [JSONObject] ?? [] {
                add(.option, option["label"] as? String ?? "", option["description"] as? String ?? "")
            }
            if takesSeveral { add(.submit, "Send the checked ones") }
        } else if prompt.tool == "ExitPlanMode" {
            add(.allowAlso(["type": "setMode", "mode": "acceptEdits", "destination": "session"]),
                "Start, and allow all edits")
            add(.allowAlso(["type": "setMode", "mode": "default", "destination": "session"]),
                "Start, and ask before each edit")
            add(.deny, "Keep planning")
        } else {
            add(.allow, "Allow")
            for suggestion in prompt.suggestions { add(.allowAlso(suggestion), ChatText.label(suggestion: suggestion)) }
            add(.deny, "Deny")
        }
        return out
    }

    public func choose(_ choice: ChatChoice) {
        guard let prompt, settled else { return }
        switch choice.kind {
        case .allow: allow(prompt, prompt.input, nil)
        case .allowAlso(let permission): allow(prompt, prompt.input, permission)
        case .deny: deny(prompt, nil)
        case .option where takesSeveral:
            checked.formSymmetricDifference([choice.id])
            chosen = choice.id
            changed(now: true)
        case .option: answerQuestion(prompt, choice.label)
        case .submit:
            let labels = choices.filter { checked.contains($0.id) }.map(\.label)
            if !labels.isEmpty { answerQuestion(prompt, labels.joined(separator: ", ")) }
        }
    }

    public func moveChoice(_ by: Int) {
        let count = choices.count
        guard count > 0 else { return }
        chosen = (chosen + by + count) % count
        changed(now: true)
    }

    private func answerQuestion(_ prompt: ChatPrompt, _ answer: String) {
        answers[currentQuestion["question"] as? String ?? ""] = answer
        question += 1
        promptSince = Date()
        chosen = 0
        checked = []
        if question >= prompt.questions.count {
            var input = prompt.input
            input["answers"] = answers
            allow(prompt, input, nil)
        }
        changed(now: true)
    }

    private func allow(_ prompt: ChatPrompt, _ input: JSONObject, _ permission: JSONObject?) {
        var response: JSONObject = ["behavior": "allow", "updatedInput": input]
        if let permission { response["updatedPermissions"] = [permission] }
        answer(prompt, response)
    }

    /// With a reason Claude goes on from that; without, it stops.
    private func deny(_ prompt: ChatPrompt, _ reason: String?) {
        var response: JSONObject = ["behavior": "deny", "message": reason ?? "The user said no."]
        if reason == nil { response["interrupt"] = true }
        answer(prompt, response)
    }

    private func answer(_ prompt: ChatPrompt, _ response: JSONObject) {
        tell(["op": "answer", "request_id": prompt.id, "response": response])
        answered.insert(prompt.id)
        promptChanged()
        changed(now: true)
    }

    private func promptChanged() {
        question = 0
        answers = [:]
        checked = []
        chosen = 0
        promptSince = Date()
    }

    // MARK: what's shown

    public func isOpen(_ item: ChatItem) -> Bool {
        let byDefault = item.tool == "ExitPlanMode"
            || (!item.toolID.isEmpty && item.toolID == prompt?.toolID && item.tool != "AskUserQuestion")
        return byDefault != toggled.contains(item.id)
    }

    /// What it's called: its name, else the first thing said, "" when
    /// nothing has been.
    public var title: String {
        name.isEmpty ? items.first { $0.kind == .said }.map { ChatText.firstLine($0.text) } ?? "" : name
    }

    /// `idle`, `working`, `blocked` or `failed`, as the Mac's panes say.
    public var state: String {
        prompt != nil ? "blocked" : busySince != nil ? "working" : failed ? "failed" : "idle"
    }

    /// The models a picker offers: the newer ones; the default until
    /// Claude has said what it has.
    public var offeredModels: [ChatModel] {
        let newer = models.filter { !$0.more }
        return newer.isEmpty ? [ChatModel(value: "default", name: "Default", description: "", resolved: "", more: false)] : newer
    }

    /// Which of `offeredModels` is in use: the first that stands for `model`.
    public var currentModel: Int? {
        offeredModels.firstIndex { !model.isEmpty && ($0.resolved == model || $0.value == model) }
    }
    public var modes: [String] { ["default", "acceptEdits", "plan", "auto"].filter { !refusedModes.contains($0) } }

    public func nextMode() {
        let at = modes.firstIndex(of: mode) ?? -1
        setMode(modes[(at + 1) % modes.count])
    }

    /// The slash commands that start as the draft does.
    public var completions: [String] {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return [] }
        let typed = draft.dropFirst()
        return Array(commands.lazy.filter { $0.hasPrefix(typed) && $0 != typed }.prefix(6))
    }

    // MARK: events

    private func add(_ kind: ChatItem.Kind, _ text: String, _ fill: (inout ChatItem) -> Void = { _ in }) {
        var item = ChatItem(id: nextID, kind: kind, text: text)
        nextID += 1
        fill(&item)
        items.append(item)
    }

    private func setBusy(_ busy: Bool) {
        if !busy { busySince = nil } else if busySince == nil {
            busySince = Date()
            failed = false
            suggestion = ""
        }
        activity = ""
    }

    private func turnOver() {
        setBusy(false)
        streaming = ""
        prompts = []
        for index in items.indices where items[index].state == .running { items[index].state = .stopped }
    }

    private func dropPrompt(_ id: String) {
        let current = prompt?.id
        prompts.removeAll { $0.id == id }
        if prompt?.id != current { promptChanged() }
    }

    func heard(_ event: JSONObject) {
        let type = event["type"] as? String
        switch type {
        case "relay": heardRelay(event)
        case "stream_event": heardStream(event["event"] as? JSONObject ?? [:])
        case "assistant", "user": heardMessage(fromClaude: type == "assistant", event)
        case "control_request":
            let request = event["request"] as? JSONObject ?? [:]
            let first = prompt == nil
            prompts.append(ChatPrompt(
                id: event["request_id"] as? String ?? "", tool: request["tool_name"] as? String ?? "",
                toolID: request["tool_use_id"] as? String ?? "", input: request["input"] as? JSONObject ?? [:],
                suggestions: request["permission_suggestions"] as? [JSONObject] ?? []))
            if first { promptChanged() }
        case "control_cancel_request": dropPrompt(event["request_id"] as? String ?? "")
        case "result":
            turnOver()
            let subtype = event["subtype"] as? String ?? ""
            failed = event["is_error"] as? Bool ?? false && subtype != "error_during_execution"
            let reason = event["result"] as? String ?? ""
            // Claude's last message usually says the same.
            if failed && items.last?.text != reason { add(.notice, reason.isEmpty ? subtype : reason) }
        case "system": heardSystem(event)
        case "prompt_suggestion" where busySince == nil: suggestion = event["suggestion"] as? String ?? ""
        default: break
        }
    }

    private func heardRelay(_ event: JSONObject) {
        let message = event["message"] as? String ?? ""
        switch event["event"] as? String {
        case "said":
            let text = event["text"] as? String ?? ""
            if let at = sending.firstIndex(of: text) { sending.remove(at: at) }
            add(.said, text)
            setBusy(true)
        case "took":
            // Handled by the relay (`/resume`), so never said.
            if let at = sending.firstIndex(of: event["text"] as? String ?? "") { sending.remove(at: at) }
        case "resumed":
            // `/resume`: another conversation from here on.
            turnOver()
            items = []
            toggled = []
            failed = false
            sessionID = ""
            suggestion = ""
        case "live":
            live = true
            loaded = true
            problem = ""
            next = event["next"] as? Int ?? next
            answered = []
            if busySince == nil { turnOver() }
            // The log has all that arrived. What isn't in it never did.
            if !sending.isEmpty {
                draft = (sending + (draft.isEmpty ? [] : [draft])).joined(separator: "\n")
                sending = []
            }
        case "answered": dropPrompt(event["request_id"] as? String ?? "")
        case "renamed": name = event["title"] as? String ?? ""
        case "models":
            let heard = (event["models"] as? [JSONObject] ?? []).compactMap { model -> ChatModel? in
                guard let value = model["value"] as? String else { return nil }
                return ChatModel(value: value, name: model["name"] as? String ?? value,
                                 description: model["description"] as? String ?? "",
                                 resolved: model["resolved"] as? String ?? value, more: model["more"] as? Bool ?? false)
            }
            if !heard.isEmpty { models = heard }
        case "mode": mode = event["mode"] as? String ?? ""
        case "model": model = event["model"] as? String ?? ""
        case "refused":
            if !askedMode.isEmpty && askedMode != mode { refusedModes.insert(askedMode) }
            askedMode = ""
            add(.notice, message)
        case "ended":
            let wasBusy = busySince != nil
            turnOver()
            if event["restarted"] as? Bool ?? false {
                if wasBusy { add(.notice, "Claude was stopped in the middle of this") }
            } else if event["status"] as? Int ?? 0 != 0 || wasBusy {
                failed = true
                add(.notice, "Claude stopped" + (message.isEmpty ? "" : ": " + message))
            }
        case "failed":
            if message.contains("no such session") {
                gone = true
            } else {
                problem = message == "not running" ? "Waiting for TurboKod on the Mac to start Claude." : message
            }
            turnOver()
        default: break
        }
    }

    private func heardStream(_ event: JSONObject) {
        switch event["type"] as? String {
        case "message_start":
            setBusy(true)
            streaming = ""
        case "content_block_delta":
            streaming += (event["delta"] as? JSONObject)?["text"] as? String ?? ""
        default: break
        }
    }

    private func heardMessage(fromClaude: Bool, _ event: JSONObject) {
        if fromClaude { streaming = "" }
        let shown = !(event["isSynthetic"] as? Bool ?? false)
        let content = (event["message"] as? JSONObject)?["content"]
        let blocks = (content as? String).map { [["type": "text", "text": $0]] } ?? content as? [JSONObject] ?? []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                let text = block["text"] as? String ?? ""
                if !fromClaude { if shown { heardUserText(text) } } else if !text.allSatisfy(\.isWhitespace) { add(.text, text) }
            case "tool_use":
                add(.tool, "") {
                    $0.tool = block["name"] as? String ?? ""
                    $0.toolID = block["id"] as? String ?? ""
                    $0.input = block["input"] as? JSONObject ?? [:]
                    $0.state = .running
                }
            case "tool_result":
                let id = block["tool_use_id"] as? String
                guard let at = items.lastIndex(where: { $0.kind == .tool && $0.toolID == id }) else { break }
                items[at].result = block["content"] as? String
                    ?? (block["content"] as? [JSONObject] ?? []).map {
                        $0["type"] as? String == "image" ? "[image]" : $0["text"] as? String ?? ""
                    }.joined(separator: "\n")
                items[at].state = block["is_error"] as? Bool ?? false ? .failed : .done
            case "image": if !fromClaude { add(.notice, "[image]") }
            default: break
            }
        }
    }

    /// A user message Claude reports: from before the relay (a resumed
    /// transcript), or Claude Code's own words in the user's name.
    private func heardUserText(_ text: String) {
        if text.hasPrefix("[Request interrupted") { return add(.notice, "Interrupted") }
        func inside(_ tag: String) -> String? {
            guard let start = text.range(of: "<\(tag)>"),
                  let end = text.range(of: "</\(tag)>", range: start.upperBound..<text.endIndex) else { return nil }
            return String(text[start.upperBound..<end.lowerBound])
        }
        if let printed = inside("local-command-stdout") ?? inside("local-command-stderr") {
            if !printed.allSatisfy(\.isWhitespace) { add(.text, printed) }
        } else if let command = inside("command-name") {
            let arguments = inside("command-args") ?? ""
            add(.said, arguments.isEmpty ? command : command + " " + arguments)
        } else if live || !text.hasPrefix("<") {
            add(.said, text)
        }
    }

    private func heardSystem(_ event: JSONObject) {
        switch event["subtype"] as? String {
        case "init":
            let id = event["session_id"] as? String ?? ""
            if !sessionID.isEmpty && id != sessionID {
                // `/clear`: Claude has forgotten all that.
                items = []
                toggled = []
                suggestion = ""
                add(.notice, "New conversation")
            }
            sessionID = id
            model = event["model"] as? String ?? ""
            mode = event["permissionMode"] as? String ?? ""
            commands = event["slash_commands"] as? [String] ?? []
        case "status":
            if let now = event["permissionMode"] as? String, !now.isEmpty { mode = now }
            activity = event["status"] as? String == "compacting" ? "Compacting the conversation" : ""
        case "api_retry": activity = "Can't reach Claude, trying again"
        case "compact_boundary": add(.notice, "Conversation compacted")
        case "local_command_output": add(.text, event["content"] as? String ?? "")
        default: break
        }
    }
}
