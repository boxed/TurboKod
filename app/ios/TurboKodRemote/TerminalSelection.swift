import Foundation

/// The text selected in a terminal: a run of the screen's cells, reading
/// order, both ends included.
struct TerminalSelection: Equatable {
    struct Position: Equatable, Comparable {
        var row: Int
        var col: Int
        static func < (a: Position, b: Position) -> Bool { (a.row, a.col) < (b.row, b.col) }
    }
    typealias Grid = (cols: Int, rows: Int, cells: [Vt.Cell])

    var start: Position
    var end: Position

    /// From one cell to another, in either order.
    init(_ one: Position, _ other: Position) {
        start = min(one, other)
        end = max(one, other)
    }

    /// This and everything up to `position`.
    func extended(to position: Position) -> TerminalSelection {
        TerminalSelection(min(start, position), max(end, position))
    }

    func contains(row: Int, col: Int) -> Bool {
        let position = Position(row: row, col: col)
        return start <= position && position <= end
    }

    /// The word at `position`, by the Mac's double-click rule
    /// (`_is_word_glyph`): a path or an identifier is one word, any other
    /// character is one of its own. Nil on a blank.
    static func word(at position: Position, in grid: Grid) -> TerminalSelection? {
        guard position.row < grid.rows, position.col < grid.cols else { return nil }
        let row = position.row * grid.cols
        func isWord(_ col: Int) -> Bool {
            let cell = grid.cells[row + col]
            if cell.spacer { return col > 0 && grid.cells[row + col - 1].wide }
            guard let scalar = cell.text.unicodeScalars.first else { return false }
            return scalar.value >= 0x80 && !isBoxDrawing(scalar) || "_.-/".unicodeScalars.contains(scalar)
                || scalar.isASCII && scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
        }
        guard isWord(position.col) else {
            return isBlank(grid.cells[row + position.col]) ? nil : TerminalSelection(position, position)
        }
        var first = position.col, last = position.col
        while first > 0, isWord(first - 1) { first -= 1 }
        while last + 1 < grid.cols, isWord(last + 1) { last += 1 }
        return TerminalSelection(Position(row: position.row, col: first), Position(row: position.row, col: last))
    }

    /// Everything on the screen that isn't blank rows at its end.
    static func all(of grid: Grid) -> TerminalSelection? {
        guard let last = grid.cells.lastIndex(where: { !isBlank($0) }) else { return nil }
        return TerminalSelection(Position(row: 0, col: 0),
                                 Position(row: last / grid.cols, col: last % grid.cols))
    }

    /// The selected text, without the blanks that end its lines. A line that
    /// only wrapped at the screen's edge comes out whole: the emulator can't
    /// say which did (tmux draws the rows one by one), so it's one that fills
    /// its row and goes on in the next row's first cell.
    func text(in grid: Grid) -> String {
        var out = ""
        for row in start.row...min(end.row, grid.rows - 1) {
            let from = row == start.row ? start.col : 0
            let to = row == end.row ? min(end.col, grid.cols - 1) : grid.cols - 1
            guard from <= to else { continue }
            let cells = grid.cells[(row * grid.cols + from)...(row * grid.cols + to)]
            let line = cells.map { $0.spacer ? "" : $0.text.isEmpty ? " " : $0.text }.joined()
            out += line.replacingOccurrences(of: " +$", with: "", options: .regularExpression)
            if row < end.row, !Self.wraps(row, in: grid) { out += "\n" }
        }
        return out
    }

    private static func wraps(_ row: Int, in grid: Grid) -> Bool {
        guard row + 1 < grid.rows else { return false }
        let ends = [grid.cells[(row + 1) * grid.cols - 1], grid.cells[(row + 1) * grid.cols]]
        return ends.allSatisfy { cell in
            !isBlank(cell) && !(cell.text.unicodeScalars.first.map(isBoxDrawing) ?? false)
        }
    }

    private static func isBlank(_ cell: Vt.Cell) -> Bool {
        !cell.spacer && (cell.text.isEmpty || cell.text == " ")
    }

    /// Lines and blocks: a frame's, not text.
    private static func isBoxDrawing(_ scalar: Unicode.Scalar) -> Bool { (0x2500...0x259F).contains(scalar.value) }
}
