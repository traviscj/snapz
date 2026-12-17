import SwiftUI

/// Everything transforms have derived, held in memory and looked up by key: a record whose key is
/// a decoded code is information about that code, whatever namespace it is in (`products/<upc>`
/// names it, `order_items/<upc>` says it is on the list, `stock/<upc>` how many there are). Also
/// holds the declared record actions and the taps still waiting for their owner to act on them.
@MainActor
final class RecordIndex: ObservableObject {
    /// Namespaces that are plumbing rather than derived data.
    static let plumbing: Set<String> = ["action_sets", "action_log"]

    @Published private(set) var namespaces: [RecordNamespace] = []
    @Published private(set) var byNamespace: [String: [Record]] = [:]
    @Published private(set) var actionSets: [String: RecordActionSet] = [:]
    /// Record id -> the tap sent for it and not yet reflected in the record.
    @Published private(set) var pending: [String: PendingAct] = [:]
    @Published private(set) var loadedAt: Date?

    struct PendingAct: Hashable {
        let logKey: String
        let label: String
        let sentAt: Date
        /// The record as it was when tapped: any change (or its disappearance) means it was handled.
        let seen: Date
    }

    private var byKey: [String: [Record]] = [:]
    private var scope = ""
    private var loading = false
    private var followUp: Task<Void, Never>?

    /// Namespaces that declared verbs and a title: lists in their own right (the grocery list).
    var lists: [(set: RecordActionSet, count: Int, updatedAt: Date?)] {
        actionSets.values.filter { $0.title != nil }.sorted { $0.ns < $1.ns }.map { s in
            let n = namespaces.first { $0.ns == s.ns }
            return (s, n?.count ?? 0, n?.updatedAt)
        }
    }

    /// Records about a code, in namespace order.
    func records(for code: String) -> [Record] {
        let key = Barcode.key(code)
        return (byKey[key] ?? []) + (key == code ? [] : (byKey[code] ?? []))
    }

    /// What the thing with this code is called, if any record names it.
    func name(for code: String) -> String? {
        records(for: code).lazy.compactMap { $0.v?["name"]?.string }.first
    }

    /// Flags any record raises about a code, loudest first.
    func badges(for code: String) -> [RecordBadge] {
        var seen = Set<RecordBadge>()
        let all = records(for: code).flatMap(\.badges).filter { seen.insert($0).inserted }
        return all.filter { $0.level == "bad" } + all.filter { $0.level == "warn" } + all.filter { !$0.loud }
    }

    /// One line for a HUD or a tile: name, then what the records say about it ("list ×2 · have 3").
    func brief(for code: String) -> String? {
        let recs = records(for: code)
        guard !recs.isEmpty else { return nil }
        var parts = [name(for: code)].compactMap { $0 }
        for r in recs where actionSets[r.ns] != nil {
            parts.append("\(actionSets[r.ns]?.title ?? r.ns)\(r.qty.map { " ×\($0)" } ?? "")")
        }
        parts += badges(for: code).filter(\.loud).map { "⚠ \($0.text)" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Reload everything when stale (or forced). Cheap enough for a personal vault; one request per namespace.
    func refresh(_ api: API?, scope: String, force: Bool = false) async {
        guard let api, !loading else { return }
        if scope != self.scope { reset(); self.scope = scope }
        if !force, let loadedAt, Date().timeIntervalSince(loadedAt) < 20 { return }
        loading = true
        defer { loading = false }
        do {
            let spaces = try await api.recordNamespaces()
            var all: [String: [Record]] = [:]
            for n in spaces where n.ns != "action_log" { all[n.ns] = try await api.records(ns: n.ns) }
            guard scope == self.scope else { return }
            namespaces = spaces
            byNamespace = all
            actionSets = Dictionary(uniqueKeysWithValues: (all["action_sets"] ?? []).compactMap { r in RecordActionSet(r).map { (r.k, $0) } })
            byKey = [:]
            for ns in all.keys.sorted() where !Self.plumbing.contains(ns) { for r in all[ns]! { byKey[r.k, default: []].append(r) } }
            // A tap is done once its record changed or went away.
            pending = pending.filter { id, p in
                guard let now = all.values.joined().first(where: { $0.id == id }) else { return false }
                return now.updatedAt == p.seen
            }
            loadedAt = Date()
        } catch {
            // Records are a nicety on top of photos: a failed refresh leaves what was there.
        }
    }

    private func reset() {
        followUp?.cancel()
        namespaces = []; byNamespace = [:]; actionSets = [:]; byKey = [:]; pending = [:]; loadedAt = nil
    }

    /// Send a verb for a record. The record itself changes only when its owner has consumed the
    /// tap, a few seconds later: look again shortly after (twice, then stop — no polling loop).
    func act(_ action: CollectionAction, on record: Record, qty: Int?, api: API) async throws {
        let key = try await api.act(on: record, action: action.name, qty: action.takesQty ? (qty ?? record.qty ?? 1) : nil)
        pending[record.id] = PendingAct(logKey: key, label: action.title, sentAt: Date(), seen: record.updatedAt)
        lookAgain(api)
    }

    /// Take a tap back: its log entry is deleted, and the owner undoes what it did.
    func undo(_ record: Record, api: API) async throws {
        guard let p = pending.removeValue(forKey: record.id) else { return }
        try await api.deleteRecord(ns: "action_log", k: p.logKey)
        lookAgain(api)
    }

    private func lookAgain(_ api: API) {
        let scope = self.scope
        followUp?.cancel()
        followUp = Task { [weak self] in
            for delay in [3.0, 6.0, 12.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                guard !Task.isCancelled, let self else { return }
                await self.refresh(api, scope: scope, force: true)
                if self.pending.isEmpty { return }
            }
        }
    }
}

/// A record's flags as small coloured labels: red = bad, orange = warn, green = ok.
struct BadgeRow: View {
    let badges: [RecordBadge]
    var size: CGFloat = 10

    var body: some View {
        HStack(spacing: 3) {
            ForEach(badges, id: \.self) { b in
                let color: Color = b.level == "bad" ? .red : b.level == "warn" ? .orange : b.level == "ok" ? .green : .gray
                Text(b.text).font(.system(size: size, weight: .bold, design: .monospaced)).lineLimit(1).fixedSize()
                    .foregroundStyle(b.loud ? Color.white : color)
                    .padding(.horizontal, 3).padding(.vertical, 1)
                    .background(b.loud ? color : color.opacity(0.15), in: RoundedRectangle(cornerRadius: 2))
                    .accessibilityIdentifier("badge-\(b.level)")
            }
        }
    }
}

/// A record's verbs as a row of buttons, with a stepper when one of them takes a quantity. While
/// a tap is on its way the row says so and offers to take it back.
struct RecordActionBar: View {
    let record: Record
    var compact = false

    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var index: RecordIndex
    @State private var qty = 0
    @State private var busy = false

    private var amount: Int { qty > 0 ? qty : max(1, record.qty ?? 1) }

    var body: some View {
        if let p = index.pending[record.id] {
            HStack(spacing: 6) {
                Text("\(p.label) sent").foregroundStyle(Date().timeIntervalSince(p.sentAt) > 15 ? Color.orange : Color.green)
                Text(Fmt.age(p.sentAt)).foregroundStyle(.secondary)
                Button("undo") { run { try await index.undo(record, api: $0) } }.buttonStyle(.bordered).controlSize(.mini)
                    .accessibilityIdentifier("undo-\(record.k)")
            }
            .font(.caption.monospaced().weight(.semibold))
        } else if let set = index.actionSets[record.ns] {
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(compact ? Array(set.actions.prefix(1)) : set.actions) { a in
                    Button { run { try await index.act(a, on: record, qty: amount, api: $0) } } label: {
                        Text(a.title + (a.takesQty ? " \(amount)" : "")).lineLimit(1).fixedSize()
                    }
                    .buttonStyle(.bordered).controlSize(compact ? .mini : .small)
                    .tint(a == set.actions.first ? .green : nil)
                    .accessibilityIdentifier("act-\(a.name)-\(record.k)")
                }
                if !compact, set.actions.contains(where: \.takesQty) {
                    Stepper("", value: Binding(get: { amount }, set: { qty = $0 }), in: 1...99).labelsHidden().scaleEffect(0.8, anchor: .leading)
                }
            }
            }
            .fixedSize(horizontal: compact, vertical: false)   // in a list row the name gets the width
            .font(.caption.monospaced().weight(.semibold))
            .disabled(busy)
        }
    }

    private func run(_ op: @escaping (API) async throws -> Void) {
        guard let api = app.api else { return }
        busy = true
        Task {
            do { try await op(api) } catch { app.error = error.localizedDescription }
            busy = false
        }
    }
}

/// What is known about the codes in a photo: how each was read, and every record keyed by it,
/// with that record's verbs right there (take it off the list from the photo of the empty box).
struct CodePanel: View {
    let barcodes: [Barcode]
    /// Codes the server indexed for the photo; shown when meta carries no detail for them.
    var plain: [String] = []

    @EnvironmentObject private var index: RecordIndex

    private var codes: [Barcode] {
        barcodes + plain.filter { v in !barcodes.contains { $0.value == v } }.map { Barcode(symbology: "?", value: $0) }
    }

    /// Where a product code is looked up in a store: {id} = the store form (see Barcode.storeID),
    /// {upc} = the code as keyed here. Empty = no store link.
    @AppStorage("storeSearch") private var storeSearch = "https://www.marianos.com/search?query={id}"

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(codes, id: \.self) { b in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(b.kind).fontWeight(.bold).foregroundStyle(.black).padding(.horizontal, 3).background(Color.green)
                        Text(b.key).fontWeight(.bold).textSelection(.enabled).lineLimit(1).accessibilityIdentifier("code-value")
                        if let ok = b.checkDigitOK { Text(ok ? "chk ✓" : "chk ✗").foregroundStyle(ok ? Color.green : Color.red) }
                        if let s = b.source { Text(s).foregroundStyle(.secondary) }
                        Spacer(minLength: 0)
                        Button { Pasteboard.string = b.key } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    if b.key != b.value { Text("as read: \(b.value)").foregroundStyle(.secondary) }
                    if let link = b.link { Link(destination: link) { Text(link.absoluteString).lineLimit(1).underline() } }
                    if let id = b.storeID, let url = URL(string: storeSearch.replacingOccurrences(of: "{id}", with: id).replacingOccurrences(of: "{upc}", with: b.key)), let host = url.host {
                        HStack(spacing: 6) {
                            Link(destination: url) { Text("\(host.replacingOccurrences(of: "www.", with: "")) ↗").underline() }.accessibilityIdentifier("code-store")
                            Text(id).foregroundStyle(.secondary).textSelection(.enabled)
                            Button { Pasteboard.string = id } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.plain).foregroundStyle(.secondary)
                        }
                    }
                    if let name = index.name(for: b.value) { Text(name).font(.callout.weight(.semibold)).accessibilityIdentifier("code-name") }
                    BadgeRow(badges: index.badges(for: b.value), size: 12)
                    let recs = index.records(for: b.value)
                    ForEach(recs) { r in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(index.actionSets[r.ns]?.title ?? r.ns).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                if let q = r.qty { Text("×\(q)").fontWeight(.bold) }
                                KVGrid(pairs: DataLayout.pairs(r.tableValue).filter { $0.key != "qty" && !$0.key.hasSuffix("_at") && !$0.key.hasSuffix("photos") && $0.value.count <= 48 && !$0.key.contains(".") })
                                ForEach(r.prose, id: \.key) { p in
                                    Text("\(p.key): \(p.text)").foregroundStyle(.secondary).lineLimit(8).textSelection(.enabled)
                                }
                                RecordActionBar(record: r)
                            }
                        }
                    }
                    if recs.isEmpty && index.loadedAt != nil { Text("nothing recorded about this code yet").foregroundStyle(.secondary) }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
            }
        }
        .font(.caption.monospaced())
    }
}

// MARK: grid grouping

/// How a photo grid is cut into sections.
enum GridGrouping: String, CaseIterable, Identifiable {
    case none, day, session, code, verb
    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "no groups"
        case .day: return "by day"
        case .session: return "by session"
        case .code: return "by code"
        case .verb: return "by verb"
        }
    }
}

struct PhotoGroup: Identifiable {
    let id: String
    let title: String
    let photos: [Photo]

    /// Distinct codes in the group.
    var codes: Int { Set(photos.flatMap(\.barcodes).map(Barcode.key)).count }

    private static let day: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd EEE"; return f }()
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

    /// Photos closer together than this are one sitting at the shelf.
    static let sessionGap: TimeInterval = 10 * 60

    /// [photos] arrive newest first and stay in that order inside each group. Day and session
    /// groups follow the timeline; code and verb groups are ordered by their newest photo.
    static func make(_ photos: [Photo], by grouping: GridGrouping, name: (String) -> String?) -> [PhotoGroup] {
        switch grouping {
        case .none:
            return photos.isEmpty ? [] : [PhotoGroup(id: "all", title: "", photos: photos)]
        case .day:
            return runs(photos) { Calendar.current.isDate($0.takenAt, inSameDayAs: $1.takenAt) }
                .map { PhotoGroup(id: "d\($0[0].token)", title: day.string(from: $0[0].takenAt), photos: $0) }
        case .session:
            return runs(photos) { abs($0.takenAt.timeIntervalSince($1.takenAt)) < sessionGap }.map { run in
                let from = run.last!.takenAt, to = run[0].takenAt
                let span = clock.string(from: from) + (to.timeIntervalSince(from) >= 60 ? "–" + clock.string(from: to) : "")
                return PhotoGroup(id: "s\(run[0].token)", title: "\(day.string(from: from)) \(span)", photos: run)
            }
        case .code:
            return keyed(photos) { $0.barcodes.first.map(Barcode.key) }
                .map { PhotoGroup(id: "c\($0.key ?? "")", title: $0.key.map { k in name(k).map { "\($0)  \(k)" } ?? k } ?? "no code", photos: $0.photos) }
        case .verb:
            return keyed(photos) { $0.meta?.action }
                .map { PhotoGroup(id: "v\($0.key ?? "")", title: $0.key ?? "no verb", photos: $0.photos) }
        }
    }

    /// Consecutive photos that belong together.
    private static func runs(_ photos: [Photo], together: (Photo, Photo) -> Bool) -> [[Photo]] {
        var out: [[Photo]] = []
        for p in photos {
            if let last = out.last?.last, together(last, p) { out[out.count - 1].append(p) } else { out.append([p]) }
        }
        return out
    }

    /// Buckets in order of first appearance (= newest photo first); the keyless bucket goes last.
    private static func keyed(_ photos: [Photo], key: (Photo) -> String?) -> [(key: String?, photos: [Photo])] {
        var order: [String] = [], buckets: [String: [Photo]] = [:], none: [Photo] = []
        for p in photos {
            guard let k = key(p), !k.isEmpty else { none.append(p); continue }
            if buckets[k] == nil { order.append(k) }
            buckets[k, default: []].append(p)
        }
        return order.map { (key: Optional($0), photos: buckets[$0]!) } + (none.isEmpty ? [] : [(key: nil, photos: none)])
    }
}
