#if os(macOS)
import AppKit
import SwiftUI

/// The box to write in on the Mac, with the keys the chat has in a grid:
/// Return sends or answers, Shift-Return a new line, Escape stops Claude,
/// Shift-Tab the next permission mode, Tab completes a slash command or
/// takes Claude's suggestion, a number picks a choice, and the arrows move
/// among those or bring back earlier messages.
public final class ChatTextView: NSTextView {
    public weak var session: ChatSession?
    /// The text changed, so its height may have.
    public var onResize: () -> Void = {}
    /// Shown dimmed while the box is empty: Claude's suggestion, or a hint.
    public var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    public var placeholderColor = NSColor.tertiaryLabelColor

    public static func make(session: ChatSession, font: NSFont) -> ChatTextView {
        let view = ChatTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        view.session = session
        // Its first use gives the view a new text container: before anything
        // is measured, not in the middle of it.
        _ = view.layoutManager
        view.font = font
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        return view
    }

    /// Up to eight lines; then it scrolls.
    public func height(width: CGFloat) -> CGFloat {
        guard let container = textContainer, let layoutManager, let font else { return 20 }
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let line = layoutManager.defaultLineHeight(for: font)
        return ceil(min(max(layoutManager.usedRect(for: container).height, line), line * 8))
    }

    /// Take the session's draft when something else changed it.
    public func sync() {
        guard let session, string != session.draft else { return }
        string = session.draft
        setSelectedRange(NSRange(location: (string as NSString).length, length: 0))
        onResize()
    }

    public override func didChangeText() {
        super.didChangeText()
        session?.draft = string
        needsDisplay = true
        onResize()
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let origin = textContainerOrigin
        (placeholder as NSString).draw(
            in: NSRect(x: origin.x, y: origin.y, width: bounds.width - origin.x, height: bounds.height - origin.y),
            withAttributes: [.font: font, .foregroundColor: placeholderColor, .paragraphStyle: style])
    }

    public override func keyDown(with event: NSEvent) {
        guard let session, !hasMarkedText(),
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            return super.keyDown(with: event)
        }
        let shift = event.modifierFlags.contains(.shift)
        let asking = session.prompt != nil && string.isEmpty
        switch event.keyCode {
        case 36, 76:
            if shift { return insertNewlineIgnoringFieldEditor(nil) }
            if asking {
                let choices = session.choices
                if session.chosen < choices.count { session.choose(choices[session.chosen]) }
            } else {
                session.sendDraft()
            }
            sync()
        case 53: session.interrupt()
        case 48:
            if shift { session.nextMode() } else if let command = session.completions.first {
                session.draft = "/" + command + " "
                sync()
            } else if session.takeSuggestion() {
                sync()
            }
        case 126 where asking, 125 where asking: session.moveChoice(event.keyCode == 126 ? -1 : 1)
        case 126, 125:
            if session.recall(event.keyCode == 126 ? 1 : -1) { sync() } else { super.keyDown(with: event) }
        default:
            if asking, let number = Int(event.characters ?? ""), let choice = session.choices.first(where: { $0.id == number - 1 }) {
                session.choose(choice)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}

/// `ChatTextView` in SwiftUI, as tall as its text.
struct ChatTextField: NSViewRepresentable {
    @ObservedObject var session: ChatSession

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = ChatTextView.make(session: session, font: .systemFont(ofSize: 13))
        view.autoresizingMask = .width
        view.onResize = { [weak scroll] in scroll?.invalidateIntrinsicContentSize() }
        scroll.documentView = view
        return scroll
    }

    let placeholder: String

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ChatTextView else { return }
        view.sync()
        view.placeholder = placeholder
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let view = nsView.documentView as? ChatTextView, let width = proposal.width, width > 0, width.isFinite
        else { return nil }
        return CGSize(width: width, height: view.height(width: width))
    }
}
#endif
