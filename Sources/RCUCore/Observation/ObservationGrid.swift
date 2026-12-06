import Foundation

extension ObservationRenderer {
    // MARK: Structure

    /// The snapshot's elements as a tree. Refs are numbered level by level, so the flat list is not in reading order.
    struct Tree {
        let elements: [UIElement]
        let position: [String: Int]
        private(set) var children: [[Int]]
        private(set) var parent: [Int?]
        /// Per window: the elements without a parent in it.
        private(set) var roots: [String: [Int]] = [:]

        init(_ snapshot: Snapshot) { self.init(snapshot.elements) }

        init(_ elements: [UIElement]) {
            self.elements = elements
            position = Dictionary(elements.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { a, _ in a })
            children = Array(repeating: [], count: elements.count)
            parent = Array(repeating: nil, count: elements.count)
            for (i, el) in elements.enumerated() {
                // A walk lists parents before their children; anything else could form a cycle and counts as a root.
                if let p = el.parentRef.flatMap({ position[$0] }), p < i, elements[p].windowRef == el.windowRef {
                    children[p].append(i)
                    parent[i] = p
                } else if let w = el.windowRef {
                    roots[w, default: []].append(i)
                }
            }
        }

        /// Everything below `i` in reading order; with `stop`, elements it accepts are listed but not entered.
        func descendants(of i: Int, stoppingAt stop: ((UIElement) -> Bool)? = nil) -> [Int] {
            var out: [Int] = []
            var stack = Array(children[i].reversed())
            while let n = stack.popLast() {
                out.append(n)
                if stop?(elements[n]) != true { stack.append(contentsOf: children[n].reversed()) }
            }
            return out
        }

        func ancestors(of i: Int) -> [Int] {
            var out: [Int] = []
            var node = parent[i]
            while let n = node {
                out.append(n)
                node = parent[n]
            }
            return out
        }
    }

    /// Where every table row and cell among the elements sits, zero-based and by ref: by the app's own indexes where it
    /// gives them, else by the order of the rows read and by the cells' places on screen (cells at one height are a
    /// row, cells with one left edge a column). A row has no column.
    public static func gridPlaces(_ elements: [UIElement]) -> [String: (row: Int, column: Int?)] {
        let tree = Tree(elements)
        var places: [String: (row: Int, column: Int?)] = [:]
        for i in elements.indices where gridRoles.contains(elements[i].role) {
            guard let grid = Grid(table: i, tree: tree) else { continue }
            for row in grid.rows {
                if let r = row.element { places[elements[r].ref] = (row.index, nil) }
                for cell in row.cells where elements[cell.position].role == "AXCell" { places[elements[cell.position].ref] = (row.index, cell.column) }
            }
        }
        return places
    }

    /// A table or outline read as rows of cells.
    struct Grid {
        struct Cell {
            var position: Int
            /// The element whose ref stands for the cell in its row's line: the cell, or the text field that is its
            /// only text (what takes typing is the field, not the cell around it).
            var shown: Int
            var field: Bool
            var column: Int
            var label: String?
            var text: String
            var selected: Bool
            var focused: Bool
            /// Nothing shown and no name that could carry content (a short address such as "B2" is only a name).
            var isEmpty: Bool { text.isEmpty && (label?.count ?? 0) <= 6 }
        }

        struct Row {
            /// Zero-based index in the table.
            var index: Int
            var element: Int?
            var cells: [Cell]
        }

        var rows: [Row] = []
        var columns = 0
        /// Elements the row lines stand for: they get no line of their own.
        var consumed: Set<Int> = []
        /// Row elements and cells: reached through their row's line, not through the table's other children.
        var owned: Set<Int> = []

        /// Nil when the element shows neither cells nor rows.
        init?(table: Int, tree: Tree) {
            let inside = tree.descendants(of: table) { gridRoles.contains($0.role) }
            let cells = inside.filter { tree.elements[$0].role == "AXCell" }
            let rowElements = inside.filter { tree.elements[$0].role == "AXRow" }
            guard !cells.isEmpty || !rowElements.isEmpty else { return nil }
            let ordinal = Dictionary(rowElements.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let rowOf: [Int: Int] = Dictionary(cells.compactMap { c in
                tree.ancestors(of: c).prefix { $0 != table }.first { tree.elements[$0].role == "AXRow" }.map { (c, $0) }
            }, uniquingKeysWith: { a, _ in a })
            let inRows = cells.allSatisfy { rowOf[$0] != nil }
            func stated(_ number: Int?) -> Int? { number.flatMap { (0..<UIElement.indexLimit).contains($0) ? $0 : nil } }

            // An app's own row numbers count rows scrolled out of view; the order of the rows read does not. They are
            // kept only where they can be: one number per row element (its own, else the one its cells agree on),
            // ascending. Rows that all call themselves row 0 are numbered as they were read.
            var cellRows: [Int: Set<Int?>] = [:]
            if inRows { for c in cells { cellRows[rowOf[c]!, default: []].insert(stated(tree.elements[c].row)) } }
            let numbers = rowElements.map { r in stated(tree.elements[r].row) ?? cellRows[r].flatMap { $0.count == 1 ? $0.first! : nil } }
            let numbered = !numbers.isEmpty && !numbers.contains(nil) && zip(numbers, numbers.dropFirst()).allSatisfy { $0! < $1! }
            func index(ofRow r: Int) -> Int { numbered ? numbers[ordinal[r]!]! : ordinal[r]! }

            var placed = cells
            var rowAt: [Int: Int] = [:], columnAt: [Int: Int] = [:]
            // Which row element stands for which row of cells.
            var elementAt: [Int: Int] = [:]
            if inRows {
                // A cell belongs to the row element it is in, whatever number the cell gives itself.
                for c in cells { rowAt[c] = index(ofRow: rowOf[c]!) }
                for r in rowElements { elementAt[index(ofRow: r)] = r }
            } else if cells.allSatisfy({ stated(tree.elements[$0].row) != nil }) {
                for c in cells { rowAt[c] = tree.elements[c].row }
                // Row elements beside the cells stand for the rows of their number.
                if numbered { for r in rowElements { elementAt[index(ofRow: r)] = r } }
            } else {
                // Cells that share a height on screen are a row.
                placed = cells.filter { tree.elements[$0].frame != nil }
                let frames = placed.map { tree.elements[$0].frame! }
                let bands = Self.bands(frames.map(\.center.y), tolerance: max(2, (frames.map(\.height).min() ?? 0) / 2))
                for (k, c) in placed.enumerated() { rowAt[c] = bands[k] }
            }
            if placed.allSatisfy({ stated(tree.elements[$0].column) != nil }) {
                for c in placed { columnAt[c] = tree.elements[c].column }
            } else if placed.allSatisfy({ rowOf[$0] != nil }) {
                var next: [Int: Int] = [:]
                for c in placed {
                    columnAt[c] = next[rowAt[c]!, default: 0]
                    next[rowAt[c]!, default: 0] += 1
                }
            } else {
                // Cells that share a left edge are a column.
                placed = placed.filter { tree.elements[$0].frame != nil }
                let frames = placed.map { tree.elements[$0].frame! }
                let bands = Self.bands(frames.map(\.minX), tolerance: max(2, (frames.map(\.width).min() ?? 0) / 2))
                for (k, c) in placed.enumerated() { columnAt[c] = bands[k] }
            }

            var byRow: [Int: Row] = [:]
            for c in placed {
                let el = tree.elements[c]
                let below = tree.descendants(of: c)
                let statics = below.filter { tree.elements[$0].role == "AXStaticText" }
                let fields = below.filter { Self.fieldRoles.contains(tree.elements[$0].role) }
                // A cell shows its own value, else the texts in it. A field that is its only text shows what is being
                // typed, and stands for the cell under its own ref.
                let field = statics.isEmpty && fields.count == 1 ? fields[0] : nil
                let parts = field.map { [$0] } ?? statics
                var text = field.map { Self.shown(tree.elements[$0]) } ?? ""
                if text.isEmpty { text = Self.shown(el) }
                if text.isEmpty { text = parts.map { Self.shown(tree.elements[$0]) }.filter { !$0.isEmpty }.joined(separator: " ") }
                if text.isEmpty { text = el.visibleText ?? "" }
                let name = ([el.title, el.description] + (field.map { [tree.elements[$0].title, tree.elements[$0].description, tree.elements[$0].placeholder] } ?? []))
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                let cell = Cell(position: c, shown: field ?? c, field: field != nil, column: columnAt[c]!, label: name == text ? nil : name,
                                text: text, selected: el.selected || parts.contains { tree.elements[$0].selected },
                                focused: el.focused || parts.contains { tree.elements[$0].focused })
                byRow[rowAt[c]!, default: Row(index: rowAt[c]!, element: elementAt[rowAt[c]!], cells: [])].cells.append(cell)
                consumed.insert(c)
                consumed.formUnion(parts)
                owned.insert(c)
            }
            // A row without cells (a plain outline, a group row): the texts in it are its cells.
            for (number, r) in elementAt where byRow[number] == nil {
                let texts = tree.descendants(of: r).filter { Self.textRoles.contains(tree.elements[$0].role) && !Self.shown(tree.elements[$0]).isEmpty }
                byRow[number] = Row(index: number, element: r, cells: texts.enumerated().map { k, t in
                    Cell(position: t, shown: t, field: Self.fieldRoles.contains(tree.elements[t].role), column: k, label: nil,
                         text: Self.shown(tree.elements[t]), selected: tree.elements[t].selected, focused: tree.elements[t].focused)
                })
                consumed.formUnion(texts)
            }
            let represented = Set(byRow.values.compactMap(\.element))
            guard !byRow.isEmpty else { return nil }
            consumed.formUnion(represented)
            owned.formUnion(represented)
            rows = byRow.values.sorted { $0.index < $1.index }
            for i in rows.indices { rows[i].cells.sort { ($0.column, $0.position) < ($1.column, $1.position) } }
            columns = (rows.flatMap(\.cells).map(\.column).max() ?? -1) + 1
        }

        private static let fieldRoles: Set<String> = ["AXTextField", "AXTextArea"]
        private static let textRoles: Set<String> = fieldRoles.union(["AXStaticText"])

        /// What an element shows as text: its value, else its title. A field's title names it; it is not what it holds.
        static func shown(_ el: UIElement) -> String {
            for candidate in fieldRoles.contains(el.role) ? [el.value] : [el.value, el.title] {
                if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
            }
            return ""
        }

        /// Groups values lying within `tolerance` of the lowest one of their group: the group number of each, ascending.
        static func bands(_ values: [Double], tolerance: Double) -> [Int] {
            var out = [Int](repeating: 0, count: values.count)
            var band = -1, start = -Double.infinity
            for i in values.indices.sorted(by: { values[$0] < values[$1] }) {
                if values[i] - start > tolerance {
                    band += 1
                    start = values[i]
                }
                out[i] = band
            }
            return out
        }
    }

}
