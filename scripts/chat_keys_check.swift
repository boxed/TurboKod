// Drives `ChatTextView` with key events (scripts/chat_keys_check.sh).

import AppKit

MainActor.assumeIsolated {
    var failures = 0
    func check(_ what: String, _ ok: Bool) {
        if !ok {
            failures += 1
            print("FAILED: \(what)")
        }
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let session = ChatSession(root: "/p")
    var sent: [JSONObject] = []
    session.connected { sent.append(try! JSONSerialization.jsonObject(with: $0) as! JSONObject) }
    let field = ChatTextView.make(session: session, font: .systemFont(ofSize: 13))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [], backing: .buffered, defer: true)
    window.contentView!.addSubview(field)
    window.makeFirstResponder(field)

    @MainActor func press(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) {
        window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, characters: characters,
                                          charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }
    @MainActor func type(_ text: String) { for character in text { press(String(character), 0) } }
    let enter: UInt16 = 36, tab: UInt16 = 48, escape: UInt16 = 53, down: UInt16 = 125, up: UInt16 = 126
    let arrowUp = "\u{F700}", arrowDown = "\u{F701}"
    @MainActor func relay(_ line: String) { session.received(Array((line + "\n").utf8)) }
    @MainActor func ask(_ id: String) {
        relay("9\t" + #"{"type":"control_request","request_id":""# + id
            + #"","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}]}}"#)
        // A key pressed as it appears isn't meant for it.
        press("\r", enter)
        check("a prompt that just came is left alone", session.prompt?.id == id)
        Thread.sleep(forTimeInterval: 0.6)
    }

    relay("0\t" + #"{"type":"system","subtype":"init","session_id":"s","permissionMode":"default","slash_commands":["clear","compact"]}"#)
    relay("-\t" + #"{"type":"relay","event":"live","next":1}"#)

    type("one")
    press("\r", enter, .shift)
    type("two")
    check("Shift-Return is a new line", session.draft == "one\ntwo")
    check("taller with two lines", field.height(width: 300) > 25)
    press("\r", enter)
    check("Return sends", sent.last?["text"] as? String == "one\ntwo")
    check("and empties the box", field.string.isEmpty && session.draft.isEmpty)
    relay("1\t" + #"{"type":"relay","event":"said","text":"one\ntwo"}"#)

    press(arrowUp, up)
    check("Up brings back the last message", field.string == "one\ntwo")
    press(arrowDown, down)
    check("Down leaves it again", field.string.isEmpty)

    type("/cl")
    press("\t", tab)
    check("Tab completes a command", field.string == "/clear ")
    session.draft = ""
    field.sync()

    relay("2\t" + #"{"type":"result"}"#)
    relay("3\t" + #"{"type":"prompt_suggestion","suggestion":"Run the tests"}"#)
    check("a suggestion shows in the empty box", session.shownSuggestion == "Run the tests")
    type("x")
    check("not over what's written", session.shownSuggestion.isEmpty)
    session.draft = ""
    field.sync()
    press("\t", tab)
    check("Tab takes the suggestion", field.string == "Run the tests")
    session.draft = ""
    field.sync()
    relay("4\t" + #"{"type":"relay","event":"said","text":"something else"}"#)
    check("the next turn makes it old", session.suggestion.isEmpty)
    check("the default until Claude says what it offers", session.offeredModels.map(\.value) == ["default"])
    relay("-\t" + #"{"type":"relay","event":"models","models":[{"value":"default","name":"Default (recommended)","description":"","resolved":"claude-opus-9","more":false},{"value":"fable","name":"Fable 9","description":"","resolved":"claude-fable-9","more":false},{"value":"claude-fable-8","name":"Fable 8","description":"","resolved":"claude-fable-8","more":true}]}"#)
    check("Claude's models, the older ones left out", session.offeredModels.map(\.name) == ["Default (recommended)", "Fable 9"])
    relay("6\t" + #"{"type":"system","subtype":"init","session_id":"s","model":"claude-fable-9","permissionMode":"default","slash_commands":[]}"#)
    check("the one in use is known by its full name", session.currentModel == 1)
    session.rename("Parser work")
    check("a rename goes to the relay", sent.last?["op"] as? String == "rename" && sent.last?["title"] as? String == "Parser work")
    check("and isn't the name until the relay says so", session.title == "one\ntwo".components(separatedBy: "\n")[0])
    relay("5\t" + #"{"type":"relay","event":"renamed","title":"Parser work"}"#)
    check("the name is the title", session.title == "Parser work")

    press("\t", tab, .shift)
    check("Shift-Tab is the next mode", sent.last?["mode"] as? String == "acceptEdits")
    press("\u{1B}", escape)
    check("Escape stops Claude", sent.last?["op"] as? String == "interrupt")

    @MainActor func answer() -> JSONObject { sent.last?["response"] as? JSONObject ?? [:] }
    ask("a")
    press("1", 0)
    check("a number picks a choice", answer()["behavior"] as? String == "allow" && answer()["updatedPermissions"] == nil)
    check("and isn't typed", field.string.isEmpty)
    ask("b")
    press(arrowDown, down)
    press("\r", enter)
    check("the arrows move, Return picks", (answer()["updatedPermissions"] as? [JSONObject])?.count == 1)
    ask("c")
    type("use rg")
    press("\r", enter)
    check("typed text says what to do instead", answer()["behavior"] as? String == "deny" && answer()["message"] as? String == "use rg")
    check("without stopping Claude", answer()["interrupt"] == nil)
    ask("d")
    press(arrowUp, up)
    press("\r", enter)
    check("Deny stops it", answer()["interrupt"] as? Bool == true)

    if failures > 0 { exit(1) }
    print("chat keys ok")
}
