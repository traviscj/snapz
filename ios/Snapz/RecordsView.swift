import SwiftUI

/// nil = the list of namespaces; otherwise the records in one.
struct RecordsRoute: Hashable {
    let ns: String?
}

/// What transforms have derived (order_items, products, …). A namespace whose owner declared
/// verbs for it (`action_sets/<ns>`) is a list to work through: each row carries its first verb as
/// a button, the rest are a swipe or a tap away. The grocery list is exactly that.
struct RecordsView: View {
    let ns: String?

    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var index: RecordIndex
    @State private var open: Record?
    @State private var filter = ""

    private var set: RecordActionSet? { ns.flatMap { index.actionSets[$0] } }
    private var records: [Record] { ns.flatMap { index.byNamespace[$0] } ?? [] }

    private var shown: [Record] {
        // A list reads by name; anything else by key, as the server sorts it.
        let all = set == nil ? records : records.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        guard !filter.isEmpty else { return all }
        return all.filter { $0.k.localizedCaseInsensitiveContains(filter) || ($0.v?.compact.localizedCaseInsensitiveContains(filter) ?? false) }
    }

    var body: some View {
        List {
            if ns == nil {
                ForEach(index.namespaces) { n in
                    NavigationLink(value: RecordsRoute(ns: n.ns)) {
                        HStack {
                            Text(n.ns)
                            if let s = index.actionSets[n.ns] { Text(s.actions.map(\.title).joined(separator: " ")).font(.caption2.monospaced()).foregroundStyle(.green).lineLimit(1) }
                            Spacer()
                            Text("\(n.count)")
                            Text(Fmt.age(n.updatedAt)).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                        }
                        .font(.callout.monospaced())
                    }
                }
            } else {
                if let set { totals(set) }
                ForEach(shown) { r in
                    row(r)
                        .swipeActions(edge: .trailing) {
                            if index.pending[r.id] == nil {
                                ForEach(set?.actions ?? []) { a in
                                    Button(a.title) { act(a, r) }.tint(a == set?.actions.first ? .green : .gray)
                                }
                            }
                        }
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 30)
        .navigationTitle(set?.title ?? ns ?? "records").inlineTitle()
        .searchable(text: $filter, prompt: "filter")
        .refreshable { await app.refreshRecords(force: true) }
        .task { await app.refreshRecords(force: true) }
        .sheet(item: $open) { RecordDetail(record: $0) }
        .overlay {
            if index.loadedAt != nil && (ns == nil ? index.namespaces.isEmpty : records.isEmpty) {
                ContentUnavailableView(set == nil ? "No records" : "Nothing on the list", systemImage: set == nil ? "tray" : "checkmark.circle",
                                       description: Text(set == nil ? "Transforms write their output here." : "Scans that ask for more show up here."))
            }
        }
    }

    /// The list in one line: how many rows, how many units, how many taps are still in flight.
    private func totals(_ set: RecordActionSet) -> some View {
        let waiting = records.filter { index.pending[$0.id] != nil }.count
        return HStack(spacing: 8) {
            Text("\(set.icon ?? "") \(records.count) item\(records.count == 1 ? "" : "s")").fontWeight(.bold)
            Text("×\(records.reduce(0) { $0 + ($1.qty ?? 1) })").foregroundStyle(.secondary)
            if waiting > 0 { Text("\(waiting) sent").foregroundStyle(.green) }
            Spacer()
            Text(index.loadedAt.map { "as of " + Fmt.stamp.string(from: $0).suffix(8) } ?? "").foregroundStyle(.secondary)
        }
        .font(.caption.monospaced())
        .listRowBackground(Color.secondary.opacity(0.1))
        .accessibilityIdentifier("list-totals")
    }

    /// Name and quantity on the first line; the fields that fit on the second; the first verb as
    /// a button. A row whose tap is on its way is struck through until its owner has dealt with it.
    private func row(_ r: Record) -> some View {
        let sent = index.pending[r.id] != nil
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(r.title).fontWeight(.semibold).lineLimit(1).strikethrough(sent)
                    BadgeRow(badges: (r.badges + index.badges(for: r.k).filter { !r.badges.contains($0) }).filter { $0.loud || !r.badges.isEmpty })
                    Spacer()
                    if let q = r.qty { Text("×\(q)").fontWeight(.bold) }
                    Text(Fmt.age(r.updatedAt)).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                }
                .font(.callout.monospaced())
                Text(r.summary).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            .opacity(sent ? 0.5 : 1)
            .contentShape(Rectangle())
            .onTapGesture { open = r }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("record-\(r.k)")
            if set != nil { RecordActionBar(record: r, compact: true) }
        }
    }

    private func act(_ a: CollectionAction, _ r: Record) {
        guard let api = app.api else { return }
        Task { do { try await index.act(a, on: r, qty: nil, api: api) } catch { app.error = error.localizedDescription } }
    }
}

/// One record: its verbs (with a quantity), the photos it points at, and the value as written.
struct RecordDetail: View {
    let record: Record

    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var index: RecordIndex
    @Environment(\.dismiss) private var dismiss

    /// The record as the index has it now: it changes under the sheet when a verb lands.
    private var current: Record? { index.byNamespace[record.ns]?.first { $0.k == record.k } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let r = current {
                        HStack(alignment: .firstTextBaseline) {
                            Text(r.title).font(.title3.weight(.bold))
                            if let q = r.qty { Text("×\(q)").font(.title3.monospaced().weight(.bold)).foregroundStyle(.secondary) }
                        }
                        BadgeRow(badges: index.badges(for: r.k), size: 12)
                        RecordActionBar(record: r)
                        // Other namespaces' view of the same key (the list item's stock, the product's name).
                        let others = index.records(for: r.k).filter { $0.ns != r.ns }
                        ForEach(others) { o in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(index.actionSets[o.ns]?.title ?? o.ns).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
                                Text((o.qty.map { "×\($0)  " } ?? "") + o.summary).lineLimit(2)
                            }
                            .font(.caption.monospaced())
                        }
                        if let api = app.api, !r.photoTokens.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 2) {
                                    ForEach(r.photoTokens.prefix(12), id: \.self) { t in
                                        RemoteImage(path: "/blobs/\(t)?size=thumb", api: api, maxPixel: 300).frame(width: 96, height: 96).clipped()
                                    }
                                }
                            }
                        }
                        DataSection(title: r.ns, value: r.tableValue)
                        DisclosureGroup("raw") {
                            Text(r.v?.pretty ?? "null").font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    } else {
                        Label("\(record.title) is no longer in \(index.actionSets[record.ns]?.title ?? record.ns)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .navigationTitle(record.k).inlineTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
