import SwiftUI

/// Free-form JSON (photo meta a transform wrote, a derived image's data, a record's value) laid
/// out as tables instead of text: an object is a key/value grid, a list of objects is a table
/// with a column per field, and whatever nests inside either is flattened to dotted keys or
/// broken out as a table of its own. Nothing here knows what any key means.
enum DataLayout {
    struct Table: Identifiable {
        let id: String
        let title: String
        let columns: [String]
        let rows: [[String]]
        /// Columns whose every cell reads as a number: right-aligned.
        let numeric: Set<Int>
    }

    /// Fields that read best first, in this order; the rest follow alphabetically.
    private static let lead = ["n", "key", "name", "kind", "label", "desc", "text", "value", "qty", "amount", "status", "verdict"]

    static func order(_ keys: some Sequence<String>) -> [String] {
        keys.sorted { a, b in
            let ia = lead.firstIndex(of: a) ?? Int.max, ib = lead.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : a < b
        }
    }

    static func isScalar(_ v: JSONValue) -> Bool {
        switch v {
        case .object, .array: return false
        default: return true
        }
    }

    /// A list worth a table of its own: non-empty and made of objects.
    static func isRows(_ v: JSONValue) -> Bool {
        guard case .array(let a) = v, !a.isEmpty else { return false }
        return a.allSatisfy { if case .object = $0 { return true }; return false }
    }

    /// An object as (dotted key, text) pairs. Lists of plain values are joined; lists of objects
    /// are left out (see `tables`); nulls are dropped.
    static func pairs(_ v: JSONValue, prefix: String = "") -> [(key: String, value: String)] {
        guard case .object(let o) = v else { return isScalar(v) && v != .null ? [(prefix.isEmpty ? "value" : prefix, v.compact)] : [] }
        var out: [(String, String)] = []
        for k in order(o.keys) {
            let child = o[k]!, name = prefix.isEmpty ? k : "\(prefix).\(k)"
            switch child {
            case .null: continue
            case .object: out += pairs(child, prefix: name)
            case .array(let a):
                if a.isEmpty || isRows(child) { continue }
                out.append((name, a.map(\.compact).joined(separator: ", ")))
            default: out.append((name, child.compact))
            }
        }
        return out
    }

    /// Every list of objects inside [v] (itself included), each as a table titled by its path.
    static func tables(_ v: JSONValue, title: String) -> [Table] {
        switch v {
        case .array(let a) where isRows(v):
            let flat = a.prefix(200).map { Dictionary(pairs($0).map { ($0.key, $0.value) }, uniquingKeysWith: { x, _ in x }) }
            let columns = order(Set(flat.flatMap(\.keys)))
            let rows = flat.map { r in columns.map { r[$0] ?? "" } }
            let numeric = Set(columns.indices.filter { i in rows.contains { !$0[i].isEmpty } && rows.allSatisfy { $0[i].isEmpty || Double($0[i]) != nil } })
            // Tables nested inside the rows (rare) follow, titled by row.
            let nested = a.prefix(200).enumerated().flatMap { i, row -> [Table] in
                guard case .object(let o) = row else { return [] }
                return order(o.keys).flatMap { k in isRows(o[k]!) ? tables(o[k]!, title: "\(title)[\(i + 1)].\(k)") : [] }
            }
            return [Table(id: title, title: title, columns: columns, rows: rows, numeric: numeric)] + nested
        case .object(let o):
            return order(o.keys).flatMap { k -> [Table] in
                switch o[k]! {
                case .object, .array: return tables(o[k]!, title: title.isEmpty ? k : "\(title).\(k)")
                default: return []
                }
            }
        default:
            return []
        }
    }
}

/// Key/value pairs as a grid, several pairs across when they are short.
struct KVGrid: View {
    let pairs: [(key: String, value: String)]
    /// Pairs per row. Long values always get a row of their own.
    var across = 2

    private var lines: [[(key: String, value: String)]] {
        var out: [[(key: String, value: String)]] = [], run: [(key: String, value: String)] = []
        for p in pairs {
            if p.key.count + p.value.count > 22 || across < 2 {
                if !run.isEmpty { out.append(run); run = [] }
                out.append([p])
            } else {
                run.append(p)
                if run.count == across { out.append(run); run = [] }
            }
        }
        if !run.isEmpty { out.append(run) }
        return out
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                GridRow {
                    ForEach(Array(line.enumerated()), id: \.offset) { i, p in
                        Text(p.key).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        Text(p.value).textSelection(.enabled).lineLimit(line.count == 1 ? 6 : 1)
                            .gridCellColumns(line.count == 1 ? max(1, across * 2 - 1) : 1)
                            .padding(.trailing, i < line.count - 1 ? 6 : 0)
                    }
                }
            }
        }
        .font(.caption.monospaced())
    }
}

/// A list of objects as rows and columns; scrolls sideways when it is wider than the screen.
/// When there are many more fields than records it is turned on its side: a line per field, a
/// column per record, so a couple of wide records read down the screen instead of off its edge.
struct RowsTable: View {
    let table: DataLayout.Table

    /// Too wide to fit as columns, and at least twice as many fields as records.
    static func transposes(columns: Int, rows: Int) -> Bool { columns > 4 && columns >= 2 * rows }

    private var transposed: Bool { Self.transposes(columns: table.columns.count, rows: table.rows.count) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(table.title) · \(table.rows.count)\(transposed ? " · by field" : "")").font(.caption2.monospaced().weight(.semibold)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Group { if transposed { sideways } else { upright } }
                    .font(.caption.monospaced())
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(transposed ? "data-table-transposed" : "data-table")
    }

    private func cell(_ text: String, width: CGFloat = 260) -> some View {
        Text(text.isEmpty ? "·" : text).foregroundStyle(text.isEmpty ? .tertiary : .primary).lineLimit(1).textSelection(.enabled)
            .frame(maxWidth: width, alignment: .leading).fixedSize(horizontal: true, vertical: false)
    }

    private var upright: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 1) {
            GridRow {
                ForEach(Array(table.columns.enumerated()), id: \.offset) { i, c in
                    Text(c).foregroundStyle(.secondary).gridColumnAlignment(table.numeric.contains(i) ? .trailing : .leading)
                }
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { n, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, c in cell(c) }
                }
                .background(n % 2 == 1 ? Color.secondary.opacity(0.07) : Color.clear)
            }
        }
    }

    private var sideways: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 1) {
            if table.rows.count > 1 {
                GridRow {
                    Text("")
                    ForEach(table.rows.indices, id: \.self) { Text("\($0 + 1)").foregroundStyle(.secondary) }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
            }
            ForEach(Array(table.columns.enumerated()), id: \.offset) { i, name in
                GridRow {
                    Text(name).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    ForEach(table.rows.indices, id: \.self) { r in
                        cell(table.rows[r][i], width: 200).gridColumnAlignment(.leading)
                    }
                }
                .background(i % 2 == 1 ? Color.secondary.opacity(0.07) : Color.clear)
            }
        }
    }
}

/// One named piece of JSON: its plain fields as a grid, then each list of objects in it as a table.
struct DataSection: View {
    let title: String
    let value: JSONValue
    var across = 2

    var body: some View {
        let pairs = DataLayout.pairs(value, prefix: DataLayout.isScalar(value) || { if case .array = value { return true }; return false }() ? title : "")
        let scalarList: String? = { if case .array(let a) = value, !a.isEmpty, !DataLayout.isRows(value) { return a.map(\.compact).joined(separator: ", ") }; return nil }()
        let tables = DataLayout.tables(value, title: title)
        VStack(alignment: .leading, spacing: 3) {
            if case .object = value, !pairs.isEmpty {
                Text(title).font(.caption2.monospaced().weight(.semibold)).foregroundStyle(.secondary)
                KVGrid(pairs: pairs, across: across)
            } else if let scalarList {
                KVGrid(pairs: [(title, scalarList)], across: 1)
            } else if DataLayout.isScalar(value), value != .null {
                KVGrid(pairs: [(title, value.compact)], across: 1)
            }
            ForEach(tables) { RowsTable(table: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The images a transform made from a photo (crops, renderings), grouped by transform. Tapping
/// one puts it in the photo's place and shows the data that came with it.
struct DerivedStrip: View {
    let derived: [DerivedImage]
    let currentVersion: String?
    @Binding var shown: DerivedImage?
    let api: API

    private var groups: [String] { var seen = Set<String>(); return derived.map(\.transform).filter { seen.insert($0).inserted } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(groups, id: \.self) { g in
                let items = derived.filter { $0.transform == g }
                Text("derived · \(g) · \(items.count)").font(.caption2.monospaced().weight(.semibold)).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 3) {
                        ForEach(items) { d in
                            let on = shown?.token == d.token
                            VStack(spacing: 1) {
                                RemoteImage(path: d.thumbUrl, api: api, maxPixel: 300, fill: false)
                                    .frame(width: 84, height: 84).background(Color.black)
                                    .overlay(Rectangle().strokeBorder(on ? Color.cyan : Color.clear, lineWidth: 2))
                                    .opacity(d.version == currentVersion || currentVersion == nil ? 1 : 0.45)
                                Text(d.key).font(.system(size: 9, weight: on ? .bold : .regular, design: .monospaced)).lineLimit(1).frame(width: 84)
                                Text(d.headline ?? "\(d.width ?? 0)×\(d.height ?? 0)").font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).frame(width: 84)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { shown = on ? nil : d }
                            .accessibilityElement()
                            .accessibilityLabel("derived \(d.key)")
                            .accessibilityIdentifier("derived-thumb")
                            .accessibilityAddTraits(.isButton)
                        }
                    }
                }
            }
            if let d = shown, let data = d.data {
                DataSection(title: "\(d.transform) · \(d.key)", value: data)
                    .padding(6).background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.cyan.opacity(0.35), lineWidth: 1))
            }
        }
    }
}

/// Where each derived image came from, outlined on the photo it was cut from.
struct DerivedRegions: View {
    let derived: [DerivedImage]

    var body: some View {
        GeometryReader { geo in
            ForEach(derived.filter { $0.region?.count == 4 }) { d in
                let r = d.region!
                let rect = CGRect(x: r[0] * geo.size.width, y: r[1] * geo.size.height, width: r[2] * geo.size.width, height: r[3] * geo.size.height)
                Rectangle().strokeBorder(Color.cyan, lineWidth: 1.5)
                    .frame(width: max(rect.width, 6), height: max(rect.height, 6))
                    .overlay(alignment: .topLeading) {
                        Text(d.key).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.black)
                            .padding(.horizontal, 2).background(Color.cyan).fixedSize().alignmentGuide(.top) { $0[.bottom] }
                    }
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .allowsHitTesting(false)
    }
}

extension DerivedImage {
    /// The one thing worth showing under a thumbnail, if the data has an obvious one.
    var headline: String? {
        for k in ["label", "name", "value", "text", "bitting", "verdict", "status"] {
            if let v = data?[k], DataLayout.isScalar(v), v != .null { return v.compact }
        }
        return nil
    }
}
