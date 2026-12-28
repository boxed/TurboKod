import Foundation

// What the parts of a chat are called and say, and markdown as blocks: the
// words of src/turbokod/claude_view.mojo, for every native view.

public enum ChatText {
    public static func label(mode: String) -> String {
        switch mode {
        case "acceptEdits": return "accept edits"
        case "bypassPermissions": return "allow everything"
        case "default", "": return "ask first"
        default: return mode
        }
    }

    public static func label(model: String) -> String {
        model.isEmpty ? "model" : model.hasPrefix("claude-") ? String(model.dropFirst(7)) : model
    }

    /// What a permission suggestion allows from now on, as a choice.
    static func label(suggestion: JSONObject) -> String {
        let scope: String
        switch suggestion["destination"] as? String {
        case "localSettings", "projectSettings": scope = " in this project"
        case "userSettings": scope = " everywhere"
        default: scope = " in this session"
        }
        if suggestion["type"] as? String == "setMode" {
            let mode = suggestion["mode"] as? String ?? ""
            return mode == "acceptEdits" ? "Allow all edits" + scope : "Allow, and switch to " + label(mode: mode)
        }
        let rules = (suggestion["rules"] as? [JSONObject] ?? []).map { rule -> String in
            let content = rule["ruleContent"] as? String ?? ""
            return (rule["toolName"] as? String ?? "") + (content.isEmpty ? "" : "(\(content))")
        }
        let what = (rules + (suggestion["directories"] as? [String] ?? [])).joined(separator: ", ")
        return what.isEmpty ? "Allow, and remember" + scope : "Always allow " + what + scope
    }

    static func firstLine(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")[0]
    }

    /// The file a tool call is about, "" for none.
    public static func path(_ item: ChatItem) -> String {
        item.input["file_path"] as? String ?? item.input["notebook_path"] as? String ?? ""
    }

    /// Whether `path` is a picture a chat shows a thumbnail of: the Mac's
    /// `shows_as_image` (`open_url.mojo`).
    public static func isImage(_ path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "avif", "bmp", "tif", "tiff", "ico", "icns"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    /// The picture a tool call shows: what a `Read` of an image read.
    public static func image(_ item: ChatItem) -> String? {
        let file = path(item)
        return item.tool == "Read" && isImage(file) ? file : nil
    }

    /// What a tool call is about, in a line.
    public static func summary(_ item: ChatItem, root: String) -> String {
        let input = item.input
        if item.tool == "TodoWrite" {
            let todos = input["todos"] as? [JSONObject] ?? []
            return "\(todos.filter { $0["status"] as? String == "completed" }.count) of \(todos.count) done"
        }
        if let question = (input["questions"] as? [JSONObject])?.first?["question"] as? String { return question }
        let file = path(item)
        if !file.isEmpty { return file.hasPrefix(root + "/") ? String(file.dropFirst(root.count + 1)) : file }
        for key in ["command", "pattern", "query", "url", "description", "skill", "prompt"] {
            if let value = input[key] as? String, !value.isEmpty { return firstLine(value) }
        }
        return input.sorted { $0.key < $1.key }.lazy.compactMap { $0.value as? String }.first.map(firstLine) ?? ""
    }

    /// A model as Claude's own apps name it: "Opus 5.6".
    public static func title(model: String) -> String {
        let parts = label(model: model).split(separator: "-").filter { !($0.count == 8 && Int($0) != nil) }
        guard let name = parts.first else { return "Model" }
        let version = parts.dropFirst().joined(separator: ".")
        return name.prefix(1).uppercased() + name.dropFirst() + (version.isEmpty ? "" : " " + version)
    }

    /// A tool call's line: the tool, the code it's about, and other words.
    /// A command goes by its description, when it has one.
    static func headline(_ item: ChatItem, root: String) -> (name: String, code: String, detail: String) {
        let about = summary(item, root: root)
        let description = firstLine(item.input["description"] as? String ?? "")
        if !path(item).isEmpty { return (item.tool, about, "") }
        switch item.tool {
        case "Bash": return description.isEmpty ? ("Run", about, "") : ("", "", description)
        case "TodoWrite": return ("Updated todos", "", about)
        case "AskUserQuestion": return ("Asked", "", about)
        case "ExitPlanMode": return ("Plan", "", "")
        case "Task", "Agent": return ("Agent", "", description.isEmpty ? about : description)
        default: return (item.tool, about, "")
        }
    }

    /// A line of an opened tool call.
    public struct Line: Equatable {
        public enum Tone { case plain, muted, added, removed }
        public var text: String
        public var tone = Tone.plain

        public init(text: String, tone: Tone = .plain) {
            self.text = text
            self.tone = tone
        }
    }

    /// The text before and after of a call that changes a file.
    static func change(_ item: ChatItem) -> (before: [String], after: [String])? {
        func lines(_ key: String) -> [String] {
            let text = item.input[key] as? String ?? ""
            return text.isEmpty ? [] : text.components(separatedBy: "\n")
        }
        switch item.tool {
        case "Edit": return (lines("old_string"), lines("new_string"))
        case "Write": return ([], lines("content"))
        default: return nil
        }
    }

    /// Lines added and removed, the common start and end left out.
    public static func changeCounts(_ item: ChatItem) -> (added: Int, removed: Int)? {
        guard var (before, after) = change(item) else { return nil }
        // The end of the last line isn't a line.
        if before.last == "" { before.removeLast() }
        if after.last == "" { after.removeLast() }
        let shorter = min(before.count, after.count)
        var start = 0, end = 0
        while start < shorter && before[start] == after[start] { start += 1 }
        while end < shorter - start && before[before.count - 1 - end] == after[after.count - 1 - end] { end += 1 }
        return (after.count - start - end, before.count - start - end)
    }

    /// What an opened tool call was given, but for a plan, which is markdown.
    public static func inputLines(_ item: ChatItem) -> [Line] {
        if item.tool == "TodoWrite" {
            return (item.input["todos"] as? [JSONObject] ?? []).map { todo in
                let status = todo["status"] as? String
                let mark = status == "completed" ? "✓ " : status == "in_progress" ? "▸ " : "○ "
                return Line(text: mark + (todo["content"] as? String ?? ""), tone: status == "completed" ? .muted : .plain)
            }
        }
        if let questions = item.input["questions"] as? [JSONObject] {
            return questions.flatMap { question in
                [Line(text: question["question"] as? String ?? "")]
                    + (question["options"] as? [JSONObject] ?? []).map { Line(text: "  ○ " + ($0["label"] as? String ?? ""), tone: .muted) }
            }
        }
        if let (before, after) = change(item) {
            return before.map { Line(text: "- " + $0, tone: .removed) } + after.map { Line(text: "+ " + $0, tone: .added) }
        }
        if item.tool == "Bash" {
            return (item.input["command"] as? String ?? "").components(separatedBy: "\n").map { Line(text: $0) }
        }
        return item.input.sorted { $0.key < $1.key }.flatMap { key, value -> [Line] in
            let text = value as? String ?? (try? JSONSerialization.data(
                withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            return (key + ": " + text).components(separatedBy: "\n").map { Line(text: $0) }
        }
    }

    static let resultLines = 200

    public static func outputLines(_ item: ChatItem) -> [Line] {
        guard item.tool != "TodoWrite" else { return [] }
        var text = Substring(item.result)
        while text.last?.isWhitespace == true { text.removeLast() }
        guard !text.isEmpty else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.prefix(resultLines).map { Line(text: String($0), tone: .muted) }
            + (lines.count > resultLines ? [Line(text: "… \(lines.count - resultLines) more lines", tone: .muted)] : [])
    }

    public static func elapsed(_ since: Date, _ now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
    }
}

public enum ChatBlock {
    case paragraph(AttributedString)
    case heading(Int, AttributedString)
    /// `marker` is empty for a further paragraph of the same item.
    case item(depth: Int, marker: String, AttributedString)
    case quote(AttributedString)
    case code(String)
    case table(rows: [[AttributedString]], alignments: [ChatAlignment])
    case rule
}

public enum ChatAlignment { case left, center, right }

public enum ChatMarkdown {
    private final class Box { let blocks: [ChatBlock]; init(_ blocks: [ChatBlock]) { self.blocks = blocks } }
    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 500
        return cache
    }()

    /// The images a message links to or shows (`![…](…)`), each once, in
    /// order: as written, relative to the project or absolute.
    public static func images(_ text: String) -> [String] {
        guard text.contains("](") else { return [] }
        var out: [String] = []
        func add(_ url: URL?) {
            guard let url else { return }
            if let scheme = url.scheme, scheme != "file" { return }
            let path = url.isFileURL ? url.path : (url.relativeString.removingPercentEncoding ?? url.relativeString)
            if ChatText.isImage(path), !out.contains(path) { out.append(path) }
        }
        for block in blocks(text) {
            let pieces: [AttributedString]
            switch block {
            case .paragraph(let piece), .heading(_, let piece), .item(_, _, let piece), .quote(let piece): pieces = [piece]
            case .table(let rows, _): pieces = rows.flatMap { $0 }
            case .code, .rule: pieces = []
            }
            for piece in pieces {
                for run in piece.runs {
                    add(run.link)
                    add(run.imageURL)
                }
            }
        }
        return out
    }

    public static func blocks(_ text: String) -> [ChatBlock] {
        if let box = cache.object(forKey: text as NSString) { return box.blocks }
        let blocks = parse(text)
        cache.setObject(Box(blocks), forKey: text as NSString)
        return blocks
    }

    /// Foundation parses the markdown; its runs say which block each is in.
    static func parse(_ text: String) -> [ChatBlock] {
        guard let parsed = try? AttributedString(markdown: text, options: .init(
            interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible))
        else { return [.paragraph(AttributedString(text))] }
        var out: [ChatBlock] = []
        var table: (id: Int, rows: [Int: [Int: AttributedString]], alignments: [ChatAlignment])?
        var marked: Set<Int> = []

        func endTable() {
            guard let done = table else { return }
            table = nil
            let blank = AttributedString()
            out.append(.table(rows: done.rows.keys.sorted().map { row in
                done.alignments.indices.map { done.rows[row]?[$0] ?? blank }
            }, alignments: done.alignments))
        }

        for (intent, range) in parsed.runs[\.presentationIntent] {
            var piece = AttributedString(parsed[range])
            piece.presentationIntent = nil
            let parts = intent?.components ?? []
            var column: Int?, row: Int?, level: Int?, item: (id: Int, ordinal: Int)?
            var depth = 0, ordered = false, quoted = false, code = false, rule = false
            var tableStart: (id: Int, alignments: [ChatAlignment])?
            // Innermost first.
            for part in parts {
                switch part.kind {
                case .tableCell(let at): column = at
                case .tableHeaderRow: row = -1
                case .tableRow(let at): row = at
                case .table(let columns):
                    tableStart = (part.identity, columns.map {
                        $0.alignment == .right ? .right : $0.alignment == .center ? .center : .left
                    })
                case .header(let at): level = at
                case .listItem(let ordinal): if item == nil { item = (part.identity, ordinal) }
                case .orderedList:
                    if depth == 0 { ordered = true }
                    depth += 1
                case .unorderedList: depth += 1
                case .blockQuote: quoted = true
                case .codeBlock: code = true
                case .thematicBreak: rule = true
                default: break
                }
            }
            if let tableStart, let row, let column {
                if table?.id != tableStart.id {
                    endTable()
                    table = (tableStart.id, [:], tableStart.alignments)
                }
                table?.rows[row, default: [:]][column] = piece
                continue
            }
            endTable()
            if rule {
                out.append(.rule)
            } else if code {
                var source = String(piece.characters)
                if source.hasSuffix("\n") { source.removeLast() }
                out.append(.code(source))
            } else if let level {
                out.append(.heading(level, piece))
            } else if let item {
                let marker = !marked.insert(item.id).inserted ? "" : ordered ? "\(item.ordinal)." : "•"
                out.append(.item(depth: max(depth, 1), marker: marker, piece))
            } else {
                out.append(quoted ? .quote(piece) : .paragraph(piece))
            }
        }
        endTable()
        return out
    }
}
