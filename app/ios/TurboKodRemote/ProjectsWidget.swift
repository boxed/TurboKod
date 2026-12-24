import SwiftUI
import WidgetKit

// The home-screen widget of open projects, their bells and where Claude is
// working or needs the user: what it shows, kept in the app group by the app (`WidgetStore`),
// and its views. The widget extension (TurboKodWidget) compiles this file too.

/// An open project, as the widget keeps it.
struct WidgetProject: Codable, Hashable {
    var root: String
    /// The repository's main checkout; `root` unless it's a task.
    var group: String
    /// It has a ping the user hasn't seen.
    var bell: Bool
    /// Claude is in the middle of a turn.
    var working = false
    /// Claude can't go on until the user answers.
    var blocked = false
}

extension WidgetProject {
    /// `working` and `blocked` are missing from what an older version of the
    /// app kept.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(root: try values.decode(String.self, forKey: .root),
                  group: try values.decode(String.self, forKey: .group),
                  bell: try values.decode(Bool.self, forKey: .bell),
                  working: try values.decodeIfPresent(Bool.self, forKey: .working) ?? false,
                  blocked: try values.decodeIfPresent(Bool.self, forKey: .blocked) ?? false)
    }
}

/// A saved Mac's open projects, as last heard.
struct WidgetMac: Codable, Hashable {
    /// `MacHost.id`.
    var host: UUID
    /// The Mac's `gethostname`, which its pushes name it by.
    var hostname: String
    var name: String
    var projects: [WidgetProject]
    var updated: Date
}

/// Where a tap on the widget goes: a project, or a repository (its list of
/// tasks) when `root` is nil; with `terminal`, on to that one. Only the
/// widget opens these, so the scheme isn't registered.
struct ProjectLink: Hashable {
    /// The one that most wants the user first.
    enum Terminal: String, CaseIterable {
        /// The one where Claude needs the user.
        case blocked
        /// The one with an unseen ping.
        case bell
        /// The one where Claude is working.
        case working
    }

    var host: UUID
    var group: String
    var root: String?
    var terminal: Terminal?

    init(host: UUID, group: String, root: String?, terminal: Terminal? = nil) {
        self.host = host
        self.group = group
        self.root = root
        self.terminal = terminal
    }

    init?(_ url: URL) {
        guard url.scheme == "turbokod-remote", url.host == "project",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let host = value("mac").flatMap(UUID.init(uuidString:)), let group = value("group") else { return nil }
        self.init(host: host, group: group, root: value("root"),
                  terminal: value("terminal").flatMap(Terminal.init(rawValue:)))
    }

    var url: URL {
        var parts = URLComponents()
        parts.scheme = "turbokod-remote"
        parts.host = "project"
        parts.queryItems = [URLQueryItem(name: "mac", value: host.uuidString), URLQueryItem(name: "group", value: group)]
        if let root { parts.queryItems?.append(URLQueryItem(name: "root", value: root)) }
        if let terminal { parts.queryItems?.append(URLQueryItem(name: "terminal", value: terminal.rawValue)) }
        return parts.url!
    }
}

/// A row of the widget: a repository, as on the app's projects screen.
struct WidgetRow: Hashable {
    var name: String
    /// The task a tap opens, when that's not the main checkout.
    var task: String?
    var mac: String
    var bell: Bool
    var working: Bool
    var blocked: Bool
    var link: ProjectLink

    /// One row per repository: the ones where Claude needs the user first,
    /// then the ones with a bell, then the ones where Claude is working. A
    /// tap opens the terminal that's about; else the only checkout open, or
    /// the repository.
    static func rows(_ macs: [WidgetMac]) -> [WidgetRow] {
        var rows: [WidgetRow] = []
        for mac in macs {
            var groups: [String] = []
            for project in mac.projects where !groups.contains(project.group) { groups.append(project.group) }
            for group in groups {
                let open = mac.projects.filter { $0.group == group }
                let pinged = open.filter(\.bell)
                let working = open.filter(\.working)
                let blocked = open.filter(\.blocked)
                let (terminal, wanted): (ProjectLink.Terminal?, [WidgetProject]) =
                    !blocked.isEmpty ? (.blocked, blocked)
                    : !pinged.isEmpty ? (.bell, pinged)
                    : !working.isEmpty ? (.working, working) : (nil, [])
                let target = wanted.count == 1 ? wanted[0] : open.count == 1 ? open[0] : nil
                rows.append(WidgetRow(
                    name: (group as NSString).lastPathComponent,
                    task: target.flatMap { $0.root == group ? nil : ($0.root as NSString).lastPathComponent },
                    mac: mac.name, bell: !pinged.isEmpty, working: !working.isEmpty,
                    blocked: !blocked.isEmpty,
                    link: ProjectLink(host: mac.host, group: group, root: target?.root,
                                      terminal: terminal)))
            }
        }
        let order: [ProjectLink.Terminal?] = ProjectLink.Terminal.allCases + [nil]
        return order.flatMap { terminal in rows.filter { $0.link.terminal == terminal } }
    }
}

/// What the widget shows, in the app group both processes read.
enum WidgetStore {
    static let kind = "Projects"
    private static let key = "macs"
    static var defaults = UserDefaults(suiteName: "group.net.kodare.turbokod")

    static func load() -> [WidgetMac] {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode([WidgetMac].self, from: $0) } ?? []
    }

    private static func save(_ macs: [WidgetMac]) {
        guard let data = try? JSONEncoder().encode(macs) else { return }
        defaults?.set(data, forKey: key)
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }

    /// The app heard from a Mac. The same again is kept only every five
    /// minutes, for the time the widget says.
    static func update(_ mac: WidgetMac) {
        var macs = load()
        if let index = macs.firstIndex(where: { $0.host == mac.host }) {
            var same = macs[index]
            let age = mac.updated.timeIntervalSince(same.updated)
            same.updated = mac.updated
            if same == mac && age < 5 * 60 { return }
            macs[index] = mac
        } else {
            macs.append(mac)
        }
        save(macs)
    }

    /// A push from a Mac (`ClaudePush` in app/swift) with its projects;
    /// false when it has none, or is from a Mac the app no longer has.
    @discardableResult
    static func received(_ push: [AnyHashable: Any], now: Date = Date()) -> Bool {
        guard let hostname = push["host"] as? String, let list = push["projects"] as? [[String: Any]] else { return false }
        var macs = load()
        guard let index = macs.firstIndex(where: { $0.hostname == hostname }) else { return false }
        macs[index].projects = list.compactMap { project in
            guard let root = project["root"] as? String else { return nil }
            return WidgetProject(root: root, group: project["group"] as? String ?? root,
                                 bell: project["bell"] as? Bool ?? false,
                                 working: project["working"] as? Bool ?? false,
                                 blocked: project["blocked"] as? Bool ?? false)
        }
        macs[index].updated = now
        save(macs)
        return true
    }

    /// The saved Macs changed: forget the others, and follow a new name.
    static func keep(_ names: [UUID: String]) {
        let old = load()
        let macs = old.compactMap { mac in
            names[mac.host].map { name in
                var mac = mac
                mac.name = name
                return mac
            }
        }
        if macs != old { save(macs) }
    }
}

struct ProjectsWidgetView: View {
    let macs: [WidgetMac]
    let family: WidgetFamily
    /// Now, for whether what's shown is from another day.
    let date: Date

    private var rows: [WidgetRow] { WidgetRow.rows(macs) }

    /// The rows that fit, by column: a second one only when they don't fit
    /// in one, and never on the small widget. Each is read downwards, so
    /// the first has the ones that most want the user.
    static func columns(_ rows: [WidgetRow], family: WidgetFamily) -> [[WidgetRow]] {
        let height = family == .systemLarge ? 11 : 4
        let first = Array(rows.prefix(height))
        let second = family == .systemSmall ? [] : Array(rows.dropFirst(height).prefix(height))
        return second.isEmpty ? [first] : [first, second]
    }

    var body: some View {
        let rows = rows
        let columns = Self.columns(rows, family: family)
        let hidden = rows.count - columns.joined().count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(">_").font(.system(.caption, design: .monospaced).bold()).foregroundStyle(.yellow)
                if hidden > 0 { Text("+\(hidden) more") }
                Spacer(minLength: 0)
                // The oldest: how far to trust what's shown.
                if let updated = macs.map(\.updated).min() {
                    Text(updated, style: date.timeIntervalSince(updated) < 24 * 60 * 60 ? .time : .date)
                }
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.7))
            .lineLimit(1)
            .padding(.bottom, 4)
            if rows.isEmpty {
                Spacer(minLength: 0)
                Text(macs.isEmpty ? "Connect to a Mac in TurboKod to see its projects." : "No project is open.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
            }
            HStack(alignment: .top, spacing: 16) {
                ForEach(columns, id: \.self) { column in
                    VStack(spacing: 0) {
                        ForEach(column, id: \.self) { row in
                            let line = line(row, narrow: family == .systemSmall || columns.count > 1)
                            // The small one is a single tap target (`tapURL`).
                            if family == .systemSmall { line } else { Link(destination: row.link.url) { line } }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// `narrow` leaves no room for the words, only the symbols.
    private func line(_ row: WidgetRow, narrow: Bool) -> some View {
        HStack(spacing: 6) {
            Text(row.name).fontWeight(row.bell || row.blocked ? .bold : .regular).foregroundStyle(.white).layoutPriority(1)
            if family != .systemSmall {
                let details = [row.task, macs.count > 1 ? row.mac : nil].compactMap { $0 }
                // Whole or not at all: a letter or two of it is noise.
                ViewThatFits(in: .horizontal) {
                    Text(details.joined(separator: " · "))
                    Text(details.first ?? "")
                    Color.clear.frame(width: 0, height: 0)
                }
                .font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer(minLength: 0)
            if row.working {
                HStack(spacing: 3) {
                    Image(systemName: "ellipsis")
                    if !narrow { Text("working") }
                }
                .font(.caption).foregroundStyle(.cyan)
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Claude is working")
            }
            if row.blocked {
                Group {
                    if narrow {
                        Image(systemName: "exclamationmark.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                    } else {
                        Text("needs you").fontWeight(.semibold).foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(.red, in: Capsule())
                    }
                }
                .font(.caption)
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Claude needs you")
            }
            if row.bell {
                Image(systemName: "bell.fill").font(.caption).foregroundStyle(.yellow)
                    .accessibilityLabel("Unseen ping")
            }
        }
        .font(.subheadline)
        .lineLimit(1)
        .frame(height: 25)
        .contentShape(Rectangle())
    }

    /// Where a tap outside the rows goes, and any on the small widget: the
    /// first project, when there's a terminal to go to; else just the
    /// app.
    static func tapURL(_ macs: [WidgetMac]) -> URL? {
        WidgetRow.rows(macs).first.flatMap { $0.link.terminal != nil ? $0.link.url : nil }
    }
}
