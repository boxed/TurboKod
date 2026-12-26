import SwiftUI

// A Claude chat in SwiftUI: the phone's screen, and the Mac's pane in the
// macOS look. The Mac OS 9 look draws its own (PlatinumChat).

/// Everything but the frame: the conversation, what Claude asks, and the
/// box to write in.
public struct ChatView: View {
    @ObservedObject var session: ChatSession
    /// Shows a file the conversation names.
    let openFile: (String) -> Void
    @State private var earlier = 0
    @State private var follow = Follow()
    private static let bottom = "bottom"
    private static let page = 80

    /// Whether the newest message is kept in sight: until the user scrolls
    /// away from it, and again once they are back.
    private final class Follow {
        var pinned = true
        var content = CGRect.zero
        var viewport: CGFloat = 0
    }

    public init(session: ChatSession, openFile: @escaping (String) -> Void) {
        self.session = session
        self.openFile = openFile
    }

    public var body: some View {
        GeometryReader { space in
            VStack(spacing: 0) {
                Group { if session.loaded || session.gone { transcript } else { waiting } }
                    .frame(maxHeight: .infinity)
                if !session.gone {
                    Divider()
                    if session.prompt != nil {
                        ChatPromptCard(session: session, height: min(300, space.size.height * 0.4))
                    }
                    ChatComposer(session: session)
                }
            }
        }
    }

    private var waiting: some View {
        VStack(spacing: 8) {
            if session.problem.isEmpty { ProgressView() } else { Text(session.problem).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var transcript: some View {
        let first = max(0, session.items.count - Self.page * (earlier + 1))
        return ScrollViewReader { scroll in
            ScrollView {
                // Not lazy: that guesses the heights of what it hasn't
                // drawn, and then the end isn't where it says.
                VStack(alignment: .leading, spacing: 12) {
                    if first > 0 {
                        Button("Earlier messages") {
                            let top = session.items[first].id
                            earlier += 1
                            DispatchQueue.main.async { scroll.scrollTo(top, anchor: .top) }
                        }
                            .buttonStyle(.borderless)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(session.items[first...]) { item in
                        ChatItemRow(item: item, open: item.kind == .tool && session.isOpen(item), root: session.root,
                                    toggle: { session.toggle(item.id) }, openFile: openFile)
                            .equatable()
                    }
                    if !session.streaming.isEmpty { ChatMarkdownText(text: session.streaming) }
                    ForEach(Array(session.sending.enumerated()), id: \.offset) { _, text in
                        ChatBubble(text: text).opacity(0.5)
                    }
                    if session.items.isEmpty && session.sending.isEmpty {
                        Text(session.gone ? "" : "Ask Claude something.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    }
                    if session.gone {
                        ChatNotice(text: "This conversation was ended.")
                    } else if let since = session.busySince, session.prompt == nil {
                        ChatWorking(since: since, activity: session.activity)
                    }
                    Color.clear.frame(height: 1).id(Self.bottom)
                }
                .padding(12)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("chat")) } action: { content in
                    let resized = content.height != follow.content.height
                    follow.content = content
                    if resized { keepUp(scroll) } else { follow.pinned = content.maxY - follow.viewport < 40 }
                }
            }
            .coordinateSpace(.named("chat"))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                follow.viewport = height
                keepUp(scroll)
            }
            .defaultScrollAnchor(.bottom)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .onChange(of: session.sending.count) {
                follow.pinned = true
                keepUp(scroll)
            }
        }
    }

    private func keepUp(_ scroll: ScrollViewProxy) {
        guard follow.pinned else { return }
        DispatchQueue.main.async { scroll.scrollTo(Self.bottom, anchor: .bottom) }
    }
}

/// One entry of the conversation. Equatable: a long one is redrawn often,
/// and only its end changes.
struct ChatItemRow: View, Equatable {
    let item: ChatItem
    let open: Bool
    let root: String
    let toggle: () -> Void
    let openFile: (String) -> Void

    static func == (a: ChatItemRow, b: ChatItemRow) -> Bool { a.item == b.item && a.open == b.open }

    var body: some View {
        switch item.kind {
        case .said: ChatBubble(text: item.text)
        case .text: ChatMarkdownText(text: item.text).contextMenu { ChatCopyButton(text: item.text) }
        case .notice: ChatNotice(text: item.text)
        case .tool: ChatToolRow(item: item, open: open, root: root, toggle: toggle, openFile: openFile)
        }
    }
}

private struct ChatCopyButton: View {
    let text: String

    var body: some View {
        Button {
            #if os(iOS)
            UIPasteboard.general.string = text
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #endif
        } label: { Label("Copy", systemImage: "doc.on.doc") }
    }
}

struct ChatBubble: View {
    let text: String

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            Text(text)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 14))
                .contextMenu { ChatCopyButton(text: text) }
        }
    }
}

struct ChatNotice: View {
    let text: String

    var body: some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).frame(maxWidth: .infinity)
    }
}

struct ChatWorking: View {
    let since: Date
    let activity: String

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("\(activity.isEmpty ? "Working" : activity)… \(ChatText.elapsed(since, context.date))")
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}

/// A tool call: a line, and opened, what it was given and what came of it.
struct ChatToolRow: View {
    let item: ChatItem
    let open: Bool
    let root: String
    let toggle: () -> Void
    let openFile: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    status.font(.caption).frame(width: 16)
                    Text(item.tool).font(.callout.weight(.semibold))
                    Text(ChatText.summary(item, root: root))
                        .font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let counts = ChatText.changeCounts(item) {
                        if counts.added > 0 { Text("+\(counts.added)").foregroundStyle(.green).font(.caption) }
                        if counts.removed > 0 { Text("−\(counts.removed)").foregroundStyle(.red).font(.caption) }
                    }
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.tool), \(ChatText.summary(item, root: root))")
            if open {
                if item.tool == "ExitPlanMode" {
                    ChatMarkdownText(text: item.input["plan"] as? String ?? "")
                } else {
                    ChatLines(lines: ChatText.inputLines(item))
                }
                ChatLines(lines: ChatText.outputLines(item))
                let path = ChatText.path(item)
                if !path.isEmpty {
                    Button { openFile(path) } label: { Label("Open file", systemImage: "doc.text") }
                        .buttonStyle(.borderless).font(.footnote)
                }
            } else if item.state == .failed, !item.result.isEmpty {
                Text(ChatText.firstLine(item.result)).font(.footnote).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(8)
        .background(Color.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var status: some View {
        switch item.state {
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark").foregroundStyle(.red)
        case .stopped: Image(systemName: "stop.fill").foregroundStyle(.secondary)
        }
    }
}

/// Lines of code or output, unwrapped: they scroll sideways.
struct ChatLines: View {
    let lines: [ChatText.Line]

    var body: some View {
        if !lines.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .fixedSize().padding(8)
            }
            .background(Color.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private var text: AttributedString {
        var out = AttributedString()
        for (index, line) in lines.enumerated() {
            var piece = AttributedString(line.text + (index < lines.count - 1 ? "\n" : ""))
            switch line.tone {
            case .plain: break
            case .muted: piece.foregroundColor = .secondary
            case .added: piece.foregroundColor = .green
            case .removed: piece.foregroundColor = .red
            }
            out += piece
        }
        return out
    }
}

struct ChatMarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ChatMarkdown.blocks(text).enumerated()), id: \.offset) { _, block in view(block) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder private func view(_ block: ChatBlock) -> some View {
        switch block {
        case .paragraph(let text): Text(text)
        case .heading(let level, let text):
            Text(text).font(level <= 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline).padding(.top, 4)
        case .item(let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                Text(text)
            }
            .padding(.leading, CGFloat(depth - 1) * 18)
        case .quote(let text):
            Text(text).foregroundStyle(.secondary).padding(.leading, 12)
                .overlay(alignment: .leading) { Color.gray.opacity(0.5).frame(width: 3) }
        case .code(let source): ChatLines(lines: source.components(separatedBy: "\n").map { .init(text: $0) })
        case .rule: Divider()
        case .table(let rows, let alignments): ChatTable(rows: rows, alignments: alignments)
        }
    }
}

/// A real table: columns as wide as they need, wide cells wrapped, and the
/// whole thing scrolling sideways when it doesn't fit.
struct ChatTable: View {
    let rows: [[AttributedString]]
    let alignments: [ChatAlignment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                            ChatCapped(width: 260) { Text(cell).fontWeight(rowIndex == 0 ? .semibold : nil) }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: alignment(column))
                                .background(rowIndex == 0 ? Color.gray.opacity(0.18) : .clear)
                        }
                    }
                    if rowIndex < rows.count - 1 { Divider().gridCellUnsizedAxes(.horizontal) }
                }
            }
            .font(.callout)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.4)))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .padding(1)
        }
    }

    private func alignment(_ column: Int) -> Alignment {
        switch alignments[column] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }
}

/// As wide as its content wants, up to `width`; then it wraps.
struct ChatCapped: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews[0].sizeThatFits(.unspecified)
        return ideal.width <= width ? ideal : subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Side by side at their own widths, onto more lines when they need it.
struct ChatFlow: Layout {
    let spacing: CGFloat

    private func arrange(_ subviews: Subviews, _ width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += line + spacing
                line = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + line))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, origin) in zip(subviews, arrange(subviews, bounds.width).origins) {
            let size = subview.sizeThatFits(.unspecified)
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                          proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
        }
    }
}

/// As tall as its content wants, up to `height`; then it's told to fit.
struct ChatShortened: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// What Claude is asking, over the box to write in.
struct ChatPromptCard: View {
    @ObservedObject var session: ChatSession
    /// For the choices, which scroll when they need more.
    let height: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(session.promptTitle).font(.headline)
                Spacer()
                if session.prompts.count > 1 {
                    Text("\(session.prompts.count - 1) more").font(.caption).foregroundStyle(.secondary)
                }
            }
            ChatShortened(height: height) {
                ViewThatFits(in: .vertical) {
                    choices
                    ScrollView { choices }
                }
            }
        }
        .padding(12)
        .background(Color.orange.opacity(0.12))
    }

    /// On the Mac, choices that need no explaining sit side by side.
    private var choices: some View {
        let all = session.choices
        #if os(macOS)
        let layout = session.takesSeveral || all.contains { !$0.detail.isEmpty }
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(ChatFlow(spacing: 8))
        #else
        let layout = AnyLayout(VStackLayout(spacing: 6))
        #endif
        return layout {
            ForEach(all) { choice in
                Button(role: choice.isDeny ? .destructive : nil) { session.choose(choice) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        if session.takesSeveral && choice.isOption {
                            Image(systemName: session.checked.contains(choice.id) ? "checkmark.square.fill" : "square")
                        }
                        #if os(macOS)
                        Text("\(choice.id + 1)").foregroundStyle(.secondary).monospacedDigit()
                        #endif
                        VStack(alignment: .leading, spacing: 2) {
                            Text(choice.label)
                            if !choice.detail.isEmpty {
                                Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        #if os(iOS)
                        Spacer(minLength: 0)
                        #endif
                    }
                    #if os(iOS)
                    .padding(.vertical, 4)
                    #endif
                }
                #if os(macOS)
                .overlay {
                    if choice.id == session.chosen {
                        RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2)
                    }
                }
                #endif
            }
        }
        .buttonStyle(.bordered)
    }
}

/// Where the user writes, with the model and the permission mode under it.
struct ChatComposer: View {
    @ObservedObject var session: ChatSession

    private var hint: String {
        guard let prompt = session.prompt else { return "Message Claude" }
        return prompt.questions.isEmpty ? "Or say what to do instead" : "Or answer in your own words"
    }

    private var canSend: Bool { session.live && !session.draft.allSatisfy(\.isWhitespace) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !session.completions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(session.completions, id: \.self) { command in
                            Button("/" + command) { session.draft = "/" + command + " " }.buttonStyle(.bordered)
                        }
                    }
                    .font(.footnote)
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                field
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 16))
                if session.busySince != nil && !canSend {
                    button("stop.circle.fill", "Stop") { session.interrupt() }
                } else {
                    button("arrow.up.circle.fill", "Send") { session.sendDraft() }.disabled(!canSend)
                }
            }
            HStack(spacing: 14) {
                Menu(ChatText.label(model: session.model)) {
                    ForEach(ChatSession.models, id: \.self) { name in
                        Button(name.capitalized) { session.setModel(name) }
                    }
                }
                .fixedSize()
                Menu(ChatText.label(mode: session.mode)) {
                    ForEach(session.modes, id: \.self) { mode in
                        Button { session.setMode(mode) } label: {
                            let name = ChatText.label(mode: mode)
                            let title = name.prefix(1).uppercased() + name.dropFirst()
                            if mode == session.mode { Label(title, systemImage: "checkmark") } else { Text(title) }
                        }
                    }
                }
                .fixedSize()
                Spacer()
                if session.loaded && !session.live {
                    Text(session.problem.isEmpty ? "Reconnecting…" : session.problem).lineLimit(1)
                }
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func button(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 26)) }
            .buttonStyle(.borderless).accessibilityLabel(label)
    }

    #if os(iOS)
    private var field: some View {
        TextField(hint, text: $session.draft, axis: .vertical).lineLimit(1...8)
    }
    #else
    private var field: some View {
        ChatTextField(session: session)
            .overlay(alignment: .topLeading) {
                if session.draft.isEmpty { Text(hint).foregroundStyle(.tertiary).allowsHitTesting(false) }
            }
    }
    #endif
}
