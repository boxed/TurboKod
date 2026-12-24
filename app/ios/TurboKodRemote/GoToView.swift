import SwiftUI

/// Quick Open's matching (`quick_open.mojo`): the query splits on spaces,
/// each piece around every `/` (kept as a part of its own), and every part
/// must appear in the path, case ignored, in order.
enum PathMatch {
    static func parts(_ query: String) -> [String] {
        var out: [String] = []
        for token in query.lowercased().split(separator: " ") {
            var current = ""
            for ch in token {
                if ch == "/" {
                    if !current.isEmpty { out.append(current); current = "" }
                    out.append("/")
                } else {
                    current.append(ch)
                }
            }
            if !current.isEmpty { out.append(current) }
        }
        return out
    }

    /// Where each part matched in `path`, or nil if it doesn't match.
    static func match(_ path: String, _ parts: [String]) -> [Range<String.Index>]? {
        let lower = path.lowercased()
        // Lowercasing can change a string's length; matching on a copy
        // with different indices would misplace the highlight.
        guard lower.count == path.count else {
            return parts.allSatisfy { lower.contains($0) } ? [] : nil
        }
        var ranges: [Range<String.Index>] = []
        var from = lower.startIndex
        for p in parts {
            guard let r = lower.range(of: p, range: from..<lower.endIndex) else { return nil }
            let lo = path.index(path.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: r.lowerBound))
            let hi = path.index(lo, offsetBy: p.count)
            ranges.append(lo..<hi)
            from = r.upperBound
        }
        return ranges
    }

    /// `text` with `ranges` in bold yellow.
    static func highlighted(_ text: String, _ ranges: [Range<String.Index>]) -> AttributedString {
        var a = AttributedString(text)
        for r in ranges {
            guard let lo = AttributedString.Index(r.lowerBound, within: a),
                  let hi = AttributedString.Index(r.upperBound, within: a) else { continue }
            a[lo..<hi].foregroundColor = .yellow
            a[lo..<hi].inlinePresentationIntent = .stronglyEmphasized
        }
        return a
    }
}

/// One search field over a project: files by Quick Open's matching (the
/// list from `git ls-files` on the Mac), symbols from the Mac's Find Symbol
/// index, and text through `rg` on the Mac. Files and text run over SSH
/// directly, off the Mac app's main thread.
struct GoToView: View {
    enum Kind: String, CaseIterable { case files = "Files", symbols = "Symbols", text = "Text" }

    struct TextHit: Hashable {
        var path: String
        var line: Int
        var text: String
    }

    @ObservedObject var connection: Connection
    let project: String
    @State private var query: String
    @State private var kind: Kind
    @State private var files: [String]?
    @State private var symbols: [SymbolHit] = []
    @State private var symbolsReady = true
    @State private var texts: [TextHit] = []
    @State private var searching = false
    /// The search the Mac last answered: only its lack of hits means none.
    @State private var answered: SearchKey?
    @State private var error: String?
    @State private var freshIndex = true
    @FocusState private var focused: Bool

    init(connection: Connection, project: String, query: String = "", kind: Kind = .files) {
        self.connection = connection
        self.project = project
        _query = State(initialValue: query)
        _kind = State(initialValue: kind)
    }

    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.red) }
            switch kind {
            case .files: fileRows
            case .symbols: symbolRows
            case .text: textRows
            }
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(kind == .files ? "File name" : kind == .symbols ? "Symbol" : "Text", text: $query)
                        .focused($focused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .submitLabel(.search)
                    if searching { ProgressView() }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                Picker("Search", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.bar)
        }
        .linkBanner(connection)
        .navigationTitle("Go to")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = true }
        .task { await loadFiles() }
        .task(id: SearchKey(kind: kind, query: query)) { await search() }
    }

    private struct SearchKey: Equatable {
        var kind: Kind
        var query: String
    }

    private func relative(_ path: String) -> String {
        path.hasPrefix(project + "/") ? String(path.dropFirst(project.count + 1)) : path
    }

    // MARK: files

    @ViewBuilder private var fileRows: some View {
        if let files {
            let parts = PathMatch.parts(query)
            let hits = matches(files, parts)
            if hits.isEmpty && !query.isEmpty {
                Text("No file matches.").foregroundStyle(.secondary)
            }
            ForEach(hits.prefix(150), id: \.path) { hit in
                NavigationLink {
                    CodeScreen(connection: connection, project: project, path: hit.path)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text((hit.path as NSString).lastPathComponent)
                        Text(PathMatch.highlighted(hit.path, hit.ranges))
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }
        } else if error == nil {
            HStack { ProgressView(); Text("Listing files…").foregroundStyle(.secondary) }
        }
    }

    private func matches(_ files: [String], _ parts: [String]) -> [(path: String, ranges: [Range<String.Index>])] {
        guard !parts.isEmpty else { return files.prefix(150).map { ($0, []) } }
        let last = parts.last { $0 != "/" } ?? ""
        var out: [(path: String, ranges: [Range<String.Index>], name: Bool)] = []
        for f in files {
            guard let r = PathMatch.match(f, parts) else { continue }
            let name = (f as NSString).lastPathComponent.lowercased().contains(last)
            out.append((f, r, name))
            if out.count > 2000 { break }
        }
        // A hit in the file's own name first, then shorter paths.
        out.sort { a, b in a.name != b.name ? a.name : a.path.count < b.path.count }
        return out.map { ($0.path, $0.ranges) }
    }

    private func loadFiles() async {
        guard files == nil, let ssh = connection.ssh else { return }
        let cmd = "cd \(shq(project)) && { git ls-files -co --exclude-standard 2>/dev/null"
            + " || find . -type f ! -path './.git/*' | sed 's|^\\./||'; } | head -n 50000"
        do {
            let (out, _) = try await ssh.output(cmd, limit: 8 << 20)
            files = String(decoding: out, as: UTF8.self).split(separator: "\n").map(String.init)
        } catch {
            if connection.link == .up { self.error = error.localizedDescription }
        }
    }

    // MARK: symbols

    @ViewBuilder private var symbolRows: some View {
        if !symbolsReady {
            HStack { ProgressView(); Text("Indexing the project on the Mac…").foregroundStyle(.secondary) }
        } else if symbols.isEmpty && !query.isEmpty && answered == SearchKey(kind: kind, query: query) {
            Text("No symbol matches.").foregroundStyle(.secondary)
        }
        ForEach(symbols, id: \.self) { s in
            NavigationLink {
                CodeScreen(connection: connection, project: project, path: s.path, row: s.line - 1)
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Text("ƒ").font(.body.monospaced()).foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(PathMatch.highlighted(s.name, PathMatch.match(s.name, [query.lowercased()]) ?? []))
                            .font(.body.monospaced())
                        Text("\(relative(s.path)):\(s.line)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: text

    @ViewBuilder private var textRows: some View {
        if texts.isEmpty && !query.isEmpty && answered == SearchKey(kind: kind, query: query) {
            Text("No text matches.").foregroundStyle(.secondary)
        }
        let byFile = Dictionary(grouping: texts, by: \.path)
        let order = texts.map(\.path).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        ForEach(order, id: \.self) { path in
            Section(path) {
                ForEach(byFile[path] ?? [], id: \.self) { hit in
                    NavigationLink {
                        CodeScreen(connection: connection, project: project, path: path, row: hit.line - 1)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(hit.line)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                .frame(minWidth: 32, alignment: .trailing)
                            Text(highlightText(hit.text)).font(.caption.monospaced()).lineLimit(2)
                        }
                    }
                }
            }
        }
    }

    /// Every occurrence of the query, case ignored as rg's smart case
    /// does for a lowercase query.
    private func highlightText(_ text: String) -> AttributedString {
        let t = text.trimmingCharacters(in: .whitespaces)
        var ranges: [Range<String.Index>] = []
        let options: String.CompareOptions = query == query.lowercased() ? [.caseInsensitive] : []
        var from = t.startIndex
        while let r = t.range(of: query, options: options, range: from..<t.endIndex), !r.isEmpty {
            ranges.append(r)
            from = r.upperBound
        }
        return PathMatch.highlighted(t, ranges)
    }

    // MARK: searching

    private func search() async {
        let q = query
        switch kind {
        case .files:
            return
        case .symbols:
            symbols = []
            guard !q.isEmpty else { symbolsReady = true; return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let remote = connection.remote else { return }
            searching = true
            defer { searching = false }
            do {
                // The index builds a slice per request: ask until it's ready.
                for _ in 0..<600 {
                    let r = try await remote.symbols(project: project, query: q, fresh: freshIndex)
                    freshIndex = false
                    guard !Task.isCancelled else { return }
                    symbolsReady = r.ready
                    if r.ready {
                        symbols = r.hits
                        answered = SearchKey(kind: .symbols, query: q)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if !Task.isCancelled, connection.link == .up { self.error = error.localizedDescription }
            }
        case .text:
            texts = []
            guard q.count >= 2 else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let ssh = connection.ssh else { return }
            searching = true
            defer { searching = false }
            let rg = connection.hello?.rg.flatMap { $0.isEmpty ? nil : $0 } ?? "rg"
            let cmd = "cd \(shq(project)) && \(shq(rg)) --line-number --no-heading --color never"
                + " --smart-case --fixed-strings --max-columns 300 --max-count 20 -- \(shq(q)) . | head -n 400"
            do {
                let (out, _) = try await ssh.output(cmd, limit: 1 << 20)
                guard !Task.isCancelled else { return }
                texts = String(decoding: out, as: UTF8.self).split(separator: "\n").compactMap { line in
                    let f = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                    guard f.count == 3, let n = Int(f[1]) else { return nil }
                    var path = String(f[0])
                    if path.hasPrefix("./") { path.removeFirst(2) }
                    return TextHit(path: path, line: n, text: String(f[2]))
                }
                answered = SearchKey(kind: .text, query: q)
            } catch {
                if !Task.isCancelled, connection.link == .up { self.error = error.localizedDescription }
            }
        }
    }
}
