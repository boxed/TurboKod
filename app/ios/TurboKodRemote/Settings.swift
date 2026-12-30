import SwiftUI
import UIKit

/// The home-screen icons to choose from: the default `AppIcon` and the
/// alternates, all drawn by app/ios/icons/make_icons.py (keep the two lists
/// in step).
struct AppIcon: Identifiable, Hashable {
    /// The asset's suffix after `AppIcon-`; nil for the default.
    let suffix: String?
    let label: String

    var id: String { suffix ?? "" }
    /// What `setAlternateIconName` takes.
    var alternateName: String? { suffix.map { "AppIcon-\($0)" } }
    var preview: String { "IconPreview-\(suffix ?? "Classic")" }

    static let all: [AppIcon] = [
        AppIcon(suffix: nil, label: "Classic"),
        AppIcon(suffix: "Code", label: "Code"),
        AppIcon(suffix: "Desktop", label: "Desktop"),
        AppIcon(suffix: "Monogram", label: "Monogram"),
        AppIcon(suffix: "Prompt", label: "Prompt"),
        AppIcon(suffix: "Remote", label: "Mac + phone"),
        AppIcon(suffix: "ANSI", label: "ANSI art"),
        AppIcon(suffix: "Platinum", label: "Platinum"),
        AppIcon(suffix: "CRT", label: "CRT"),
        AppIcon(suffix: "Face", label: "Face"),
    ]
}

/// How the phone shows code and terminals: choices of its own, kept on the
/// phone (`UserDefaults`), over what the Mac's settings say. Each can be
/// left to the Mac.
@MainActor final class PhoneSettings: ObservableObject {
    static let shared = PhoneSettings()

    /// The Mac's wrap modes (`WRAP_*` in config.mojo), or the Mac's own.
    enum Wrap: Int, CaseIterable, Identifiable {
        case mac = -1, none = 0, soft = 1, smart = 2

        var id: Int { rawValue }

        static func name(_ mode: Int) -> String {
            switch mode {
            case 1: "Soft"
            case 2: "Smart"
            default: "None"
            }
        }

        /// `mac`: the Mac's mode, when known, named.
        func label(mac: Int? = nil) -> String {
            guard self == .mac else { return Self.name(rawValue) }
            return mac.map { "As on the Mac (\(Self.name($0)))" } ?? "As on the Mac"
        }
    }

    enum LineNumbers: Int, CaseIterable, Identifiable {
        case mac, on, off

        var id: Int { rawValue }

        func label(mac: Bool? = nil) -> String {
            switch self {
            case .on: "On"
            case .off: "Off"
            case .mac: mac.map { "As on the Mac (\($0 ? "On" : "Off"))" } ?? "As on the Mac"
            }
        }
    }

    private let defaults = UserDefaults.standard

    @Published var wrap: Wrap { didSet { defaults.set(wrap.rawValue, forKey: "codeWrap") } }
    @Published var lineNumbers: LineNumbers { didSet { defaults.set(lineNumbers.rawValue, forKey: "codeLineNumbers") } }
    /// A theme the Mac ships (`EditorCore.themeNames`); empty: the Mac's.
    @Published var theme: String {
        didSet {
            defaults.set(theme, forKey: "theme")
            // For what's drawn with no Mac connected (the preview); each
            // connection applies it too (`Connection.applyTheme`).
            if let palette = EditorCore.shared.themePalette(named: theme) { EditorCore.shared.setPalette(palette) }
        }
    }
    @Published var codeFont: CellFamily { didSet { defaults.set(codeFont.rawValue, forKey: "codeFont") } }
    @Published var terminalFont: CellFamily { didSet { defaults.set(terminalFont.rawValue, forKey: "terminalFont") } }

    private init() {
        wrap = (defaults.object(forKey: "codeWrap") as? Int).flatMap(Wrap.init) ?? .mac
        lineNumbers = LineNumbers(rawValue: defaults.integer(forKey: "codeLineNumbers")) ?? .mac
        theme = defaults.string(forKey: "theme") ?? ""
        codeFont = defaults.string(forKey: "codeFont").flatMap(CellFamily.init) ?? .vga
        terminalFont = defaults.string(forKey: "terminalFont").flatMap(CellFamily.init) ?? .sfMono
    }

    /// The Mac's view settings for a file with the phone's choices over them.
    func view(_ mac: ViewSettings) -> ViewSettings {
        var v = mac
        if wrap != .mac { v.wrapMode = wrap.rawValue }
        if lineNumbers != .mac { v.lineNumbers = lineNumbers == .on }
        return v
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var current = UIApplication.shared.alternateIconName
    @State private var error: String?
    @ObservedObject private var settings = PhoneSettings.shared

    var body: some View {
        Form {
            Section {
                CodeGrid(doc: Self.sample, view: settings.view(Self.sampleView), line: 0, jumpTo: nil,
                         family: settings.codeFont, palette: EditorCore.shared.paletteVersion,
                         bg: EditorCore.shared.editorBg)
                    .frame(height: 175)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: UIColor(rgb: EditorCore.shared.editorBg)))
                    .listRowInsets(EdgeInsets())
                Picker("Wrap", selection: $settings.wrap) {
                    ForEach(PhoneSettings.Wrap.allCases) { Text($0.label()).tag($0) }
                }
                Picker("Line numbers", selection: $settings.lineNumbers) {
                    ForEach(PhoneSettings.LineNumbers.allCases) { Text($0.label()).tag($0) }
                }
                Picker("Font", selection: $settings.codeFont) {
                    ForEach(CellFamily.allCases) { Text($0.label).tag($0) }
                }
                ThemePicker(theme: $settings.theme)
            } header: {
                Text("Code")
            } footer: {
                Text("Soft wraps long lines between words; smart also breaks a call that doesn't fit "
                     + "one argument a line. Pinch the code or a terminal to change its size. "
                     + "The theme colors terminals too.")
            }
            Section("Terminal") {
                Picker("Font", selection: $settings.terminalFont) {
                    ForEach(CellFamily.allCases) { Text($0.label).tag($0) }
                }
            }
            Section("App icon") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 16)], spacing: 16) {
                    ForEach(AppIcon.all) { icon in
                        Button { choose(icon) } label: { tile(icon) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(icon.label)
                            .accessibilityAddTraits(icon.alternateName == current ? .isSelected : [])
                    }
                }
                .padding(.vertical, 8)
            }
            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Settings")
        .toolbar { Button("Done") { dismiss() } }
    }

    /// What the preview shows: a comment too long for the screen, which
    /// soft and smart wrap alike fold between words, and a call too long
    /// for it, which smart wrap breaks one argument a line.
    private static let sampleText = """
        def greet(name, greeting="Hello"):
            # Say hello the way the Mac would, in a comment long enough to wrap.
            message = format_greeting(greeting, name, punctuation="!", shout=False)
            return message
        """

    private static let sampleView = ViewSettings(wrapMode: 1, lineNumbers: true, smartWrapCommaThreshold: -1,
                                                 compressKwargs: false, indentSize: 4)

    private static let sample = sampleDoc()

    private static func sampleDoc() -> EditorDoc {
        let doc = EditorDoc(text: sampleText + "\n", path: "/preview/greet.py")
        doc.noSpelling()
        return doc
    }

    private func tile(_ icon: AppIcon) -> some View {
        let selected = icon.alternateName == current
        return VStack(spacing: 6) {
            Image(icon.preview)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .padding(3)
                .overlay(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .stroke(selected ? Color.accentColor : .clear, lineWidth: 3)
                )
            Text(icon.label)
                .font(.caption2)
                .lineLimit(1)
                .foregroundStyle(selected ? Color.accentColor : .primary)
        }
    }

    private func choose(_ icon: AppIcon) {
        guard icon.alternateName != current, UIApplication.shared.supportsAlternateIcons else { return }
        UIApplication.shared.setAlternateIconName(icon.alternateName) { err in
            Task { @MainActor in
                if let err {
                    error = err.localizedDescription
                } else {
                    error = nil
                    current = icon.alternateName
                }
            }
        }
    }
}

/// The theme to draw code and terminals in: the Mac's, or one of the themes
/// it ships.
struct ThemePicker: View {
    @Binding var theme: String
    var macName: String?

    var body: some View {
        Picker("Theme", selection: $theme) {
            Text(macName.map { "As on the Mac (\($0))" } ?? "As on the Mac").tag("")
            ForEach(EditorCore.shared.themeNames, id: \.self) { Text($0).tag($0) }
        }
    }
}
