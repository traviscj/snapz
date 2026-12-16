import SwiftUI

/// Navigation value for a photo grid. A wrapper because NavigationLink(value:) takes an optional:
/// a bare `String?` would be unwrapped to `String`, and nil ("all") would disable the link.
struct GridRoute: Hashable {
    let collection: String?
}

struct CollectionsView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var index: RecordIndex

    private func inboxRow(_ inbox: PhotoCollection) -> some View {
        HStack(spacing: 6) {
            Text(inbox.icon ?? "📥").frame(width: 22)
            Text(inbox.photoCount > 0 ? "inbox · file \(inbox.photoCount)" : "inbox").fontWeight(inbox.photoCount > 0 ? .bold : .regular)
            if inbox.slug == app.captureCollection { Image(systemName: "camera.fill").font(.caption2).foregroundStyle(Color.accentColor) }
            Spacer()
            Text(inbox.photoCount > 0 ? Fmt.age(inbox.lastPhotoAt) : "empty").foregroundStyle(.secondary)
        }
        .font(.callout.monospaced())
        .accessibilityIdentifier("inbox-row")
    }

    @State private var showNew = false
    @State private var newName = ""
    @State private var newIcon = ""

    var body: some View {
        List {
            // The inbox leads, on its own: with photos waiting it opens triage, otherwise its (empty) grid.
            if let inbox = app.collections.first(where: { $0.slug == app.inboxSlug }) {
                Section {
                    Group {
                        if inbox.photoCount > 0 {
                            NavigationLink(value: TriageRoute()) { inboxRow(inbox) }
                        } else {
                            NavigationLink(value: GridRoute(collection: inbox.slug)) { inboxRow(inbox) }
                        }
                    }
                    .listRowBackground(inbox.photoCount > 0 ? Color.accentColor.opacity(0.15) : nil)
                    .swipeActions(edge: .leading) {
                        Button { app.captureCollection = inbox.slug } label: { Label("Shoot here", systemImage: "camera") }.tint(.accentColor)
                    }
                }
            }
            Section {
            NavigationLink(value: GridRoute(collection: nil)) {
                row(icon: "∗", name: "all", count: app.collections.reduce(0) { $0 + $1.photoCount },
                    bytes: app.collections.reduce(0) { $0 + $1.bytes }, last: app.collections.compactMap(\.lastPhotoAt).max(), target: false)
            }
            ForEach(app.collections.filter { $0.slug != app.inboxSlug }) { c in
                NavigationLink(value: GridRoute(collection: c.slug)) {
                    row(icon: c.icon ?? "·", name: c.slug, count: c.photoCount, bytes: c.bytes, last: c.lastPhotoAt, target: c.slug == app.captureCollection)
                }
                .swipeActions(edge: .leading) {
                    Button { app.captureCollection = c.slug } label: { Label("Shoot here", systemImage: "camera") }.tint(.accentColor)
                }
            }
            } header: {
                Text("collections").font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            // Namespaces whose owner declared verbs and a title are lists to work through (groceries).
            if !index.lists.isEmpty {
                Section {
                    ForEach(index.lists, id: \.set.ns) { l in
                        NavigationLink(value: RecordsRoute(ns: l.set.ns)) {
                            HStack(spacing: 6) {
                                Text(l.set.icon ?? "☰").frame(width: 22)
                                Text(l.set.title ?? l.set.ns).fontWeight(l.count > 0 ? .bold : .regular)
                                Spacer(minLength: 4)
                                Text("\(l.count)").frame(minWidth: 36, alignment: .trailing)
                                Text(l.set.actions.map(\.title).joined(separator: " "))
                                    .foregroundStyle(.secondary).lineLimit(1).frame(width: 72, alignment: .trailing).minimumScaleFactor(0.6)
                                Text(Fmt.age(l.updatedAt)).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                            }
                            .font(.callout.monospaced())
                        }
                        .accessibilityIdentifier("list-\(l.set.ns)")
                    }
                } header: {
                    Text("lists").font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
            Section {
                NavigationLink(value: RecordsRoute(ns: nil)) {
                    HStack(spacing: 6) {
                        Text("⧉").frame(width: 22)
                        Text("records")
                        Spacer()
                        Text("derived data").foregroundStyle(.secondary)
                    }
                    .font(.callout.monospaced())
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 30)
        .navigationDestination(for: GridRoute.self) { PhotoGridView(collection: $0.collection) }
        .navigationDestination(for: RecordsRoute.self) { RecordsView(ns: $0.ns) }
        .navigationDestination(for: TriageRoute.self) { _ in TriageView() }
        .refreshable { await app.refreshCollections(); await app.refreshRecords(force: true) }
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Button { newName = ""; newIcon = ""; showNew = true } label: { Label("New collection", systemImage: "plus") }
            }
        }
        .alert("New collection", isPresented: $showNew) {
            TextField("name", text: $newName).rawTextEntry()
            TextField("icon (emoji, optional)", text: $newIcon)
            Button("Create") {
                Task {
                    guard let api = app.api, !newName.isEmpty else { return }
                    do {
                        let c = try await api.createCollection(name: newName, icon: newIcon)
                        await app.refreshCollections()
                        app.captureCollection = c.slug
                    } catch { app.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .overlay {
            if app.collections.isEmpty {
                ContentUnavailableView("No collections", systemImage: "square.stack", description: Text("Create one with + to start shooting into it."))
            }
        }
    }

    /// One dense line: icon, slug, [camera target], count, size, age of newest photo.
    private func row(icon: String, name: String, count: Int, bytes: Int64, last: Date?, target: Bool) -> some View {
        HStack(spacing: 6) {
            Text(icon).frame(width: 22)
            Text(name).fontWeight(target ? .bold : .regular).lineLimit(1)
            if target { Image(systemName: "camera.fill").font(.caption2).foregroundStyle(Color.accentColor) }
            Spacer(minLength: 4)
            Text("\(count)").frame(minWidth: 36, alignment: .trailing)
            Text(Fmt.bytes(bytes)).foregroundStyle(.secondary).frame(width: 72, alignment: .trailing)
            Text(Fmt.age(last)).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
        }
        .font(.callout.monospaced())
    }
}

struct PhotoGridView: View {
    let collection: String?

    @EnvironmentObject private var app: AppState
    @State private var photos: [Photo] = []
    @State private var next: String?
    @State private var loading = false
    @State private var loaded = false
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var open: Photo?
    @State private var showCamera = false
    @EnvironmentObject private var queue: UploadQueue
    @EnvironmentObject private var index: RecordIndex
    /// How the grid is cut into sections; one choice for every collection.
    @AppStorage("gridGrouping") private var grouping = GridGrouping.day

    private var groups: [PhotoGroup] { PhotoGroup.make(photos, by: grouping) { index.name(for: $0) } }

    private let columns = [GridItem(.adaptive(minimum: 88), spacing: 1)]

    private var here: PhotoCollection? { app.collections.first { $0.slug == collection } }

    /// The web UI's address for this grid (`#/@<vault>/photos/<collection|~all>`). Whoever opens it
    /// still has to sign in and be a member of the vault: it is a pointer, not a public gallery.
    private var shareURL: URL? {
        guard let base = app.baseURL, var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let enc = { (x: String) in x.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? x }
        c.path = "/"
        c.query = nil
        c.percentEncodedFragment = "/" + (app.vault.map { "@" + enc($0) + "/" } ?? "") + "photos/" + enc(collection ?? "~all")
        return c.url
    }

    /// The label, big, with the collection's numbers on the same line.
    private var header: some View {
        let cs = collection == nil ? app.collections : app.collections.filter { $0.slug == collection }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let icon = here?.icon { Text(icon).font(.title2) }
            Text(collection ?? "all").font(.title.monospaced().weight(.bold)).lineLimit(1).minimumScaleFactor(0.5)
                .accessibilityIdentifier("grid-title")
            Spacer(minLength: 6)
            Text("\(cs.reduce(0) { $0 + $1.photoCount }) · \(Fmt.bytes(cs.reduce(0) { $0 + $1.bytes })) · \(Fmt.age(cs.compactMap(\.lastPhotoAt).max()))")
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 4)
    }

    var body: some View {
        ScrollView {
            header
            LazyVGrid(columns: columns, spacing: 1, pinnedViews: [.sectionHeaders]) {
                ForEach(groups) { g in
                    Section {
                        ForEach(g.photos) { p in
                            tile(p)
                                .onTapGesture {
                                    if selecting { if !selected.insert(p.token).inserted { selected.remove(p.token) } } else { open = p }
                                }
                                .onAppear { if p.id == photos.last?.id { Task { await load(reset: false) } } }
                        }
                    } header: {
                        if grouping != .none { groupHeader(g) }
                    }
                }
            }
        }
        .navigationTitle(collection ?? "all").inlineTitle()
        .toolbar {
            // The header carries the name; the bar keeps it only as the Back label of what is pushed next.
            ToolbarItem(placement: .principal) { Text("") }
            if !selecting, let shareURL {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: shareURL, subject: Text(collection ?? "all")) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityIdentifier("share-collection")
                }
            }
            if !selecting {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("Group", selection: $grouping) {
                            ForEach(GridGrouping.allCases) { Text($0.title).tag($0) }
                        }
                    } label: { Image(systemName: grouping == .none ? "rectangle.grid.1x2" : "rectangle.grid.1x2.fill") }
                    .accessibilityIdentifier("group-menu")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button(selecting ? "Done" : "Select") { selecting.toggle(); selected.removeAll() }
            }
            if selecting {
                ToolbarItem(placement: .status) { Text("\(selected.count) selected").font(.caption.monospaced()) }
                ToolbarItem(placement: .secondaryAction) {
                    Menu("Move to…") { destinations { dest, action in batch { _ = try await $0.updatePhoto($1, collection: dest, action: action?.name, qty: action?.takesQty == true ? 1 : nil) } } }.disabled(selected.isEmpty)
                    if let here = app.collections.first(where: { $0.slug == collection }), !here.actionSet.isEmpty {
                        // Bulk labeling: set the verb on the whole selection without moving it.
                        Menu("Label…") {
                            ForEach(here.actionSet) { a in
                                Button(a.title) { batch { _ = try await $0.updatePhoto($1, action: a.name, qty: a.takesQty ? 1 : nil) } }
                            }
                            Button("no verb") { batch { _ = try await $0.updatePhoto($1, action: "") } }
                        }
                        .disabled(selected.isEmpty)
                    }
                }
                ToolbarItem(placement: .secondaryAction) {
                    Menu("Copy to…") { destinations(plain: true) { dest, _ in batch { _ = try await $0.copyPhoto($1, to: dest) } } }.disabled(selected.isEmpty)
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Delete", role: .destructive) { batch { _ = try await $0.deletePhoto($1) } }.disabled(selected.isEmpty)
                }
            }
        }
        .refreshable { await load(reset: true) }
        .task { if !loaded { await load(reset: true) }; await app.refreshRecords() }
        .sheet(item: $open) { p in
            PhotoDetailView(photo: p, siblings: groups.flatMap(\.photos)) { Task { await load(reset: true) } }
        }
        .safeAreaInset(edge: .bottom) {
            // Shoot straight into this collection (it becomes the camera's target, as "Shoot here" does).
            if let collection, !selecting {
                Button { app.captureCollection = collection; showCamera = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "camera.fill")
                        Text("snap → \(collection)").font(.callout.monospaced().weight(.semibold))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("snap-here")
                .padding(.horizontal, 12).padding(.bottom, 4)
            }
        }
        .cover(isPresented: $showCamera) { CaptureView() }
        // New shots land as their uploads finish: reload when the camera closes and as the queue drains.
        .onChange(of: showCamera) { _, showing in if !showing { Task { await load(reset: true) } } }
        .onChange(of: queue.items.count) { old, new in
            if new < old { Task { await load(reset: true); await app.refreshCollections() } }
        }
        .overlay {
            if loaded && photos.isEmpty { ContentUnavailableView("No photos", systemImage: "photo.on.rectangle") }
        }
    }

    @ViewBuilder private func tile(_ p: Photo) -> some View {
        if let api = app.api {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { RemoteImage(path: p.thumbUrl, api: api, maxPixel: 300) }
                .clipped()
                .overlay(alignment: .topLeading) {
                    // What it is when a record names the code, the digits otherwise; +n for more codes.
                    if let code = p.barcodes.first {
                        Text((index.name(for: code) ?? Barcode.key(code)) + (p.barcodes.count > 1 ? " +\(p.barcodes.count - 1)" : ""))
                            .font(.system(size: 8, weight: .semibold, design: .monospaced)).foregroundStyle(.green).lineLimit(1)
                            .padding(.horizontal, 2).background(.black.opacity(0.65))
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let a = p.meta?.action {
                        Text((here?.actionSet.first { $0.name == a }?.title ?? a) + (p.meta?.qty.map { " \($0)" } ?? ""))
                            .font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundStyle(.black).lineLimit(1)
                            .padding(.horizontal, 2).background(Color.yellow.opacity(0.9))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    // Only what needs attention: a thumbnail is no place for reassurance.
                    BadgeRow(badges: Array(Set(p.barcodes.flatMap { index.badges(for: $0) }.filter(\.loud))).sorted { $0.text < $1.text }, size: 8).padding(1)
                }
                .overlay(alignment: .bottomTrailing) {
                    if p.note != nil { Image(systemName: "text.bubble.fill").font(.system(size: 9)).foregroundStyle(.yellow).padding(2) }
                }
                .overlay {
                    if selected.contains(p.token) {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 3)
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(3)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement()
                .accessibilityLabel("photo \(p.token)")
                .accessibilityIdentifier("tile")
                .accessibilityAddTraits(.isButton)
        }
    }

    /// One line per section: what it is, how much is in it. While selecting, tapping it takes
    /// (or drops) the whole section, so a sitting can be labelled or moved in two taps.
    private func groupHeader(_ g: PhotoGroup) -> some View {
        let tokens = Set(g.photos.map(\.token))
        let all = selecting && tokens.isSubset(of: selected)
        return HStack(spacing: 6) {
            if selecting { Image(systemName: all ? "checkmark.circle.fill" : "circle").foregroundStyle(all ? Color.accentColor : Color.secondary) }
            Text(g.title).fontWeight(.semibold).lineLimit(1)
            Spacer(minLength: 4)
            if g.codes > 0 { Text("\(g.codes) code\(g.codes == 1 ? "" : "s")").foregroundStyle(.green) }
            Text("\(g.photos.count)")
            Text(Fmt.bytes(g.photos.reduce(0) { $0 + $1.bytes })).foregroundStyle(.secondary)
        }
        .font(.caption.monospaced())
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.bar)
        .contentShape(Rectangle())
        .onTapGesture {
            guard selecting else { return }
            if all { selected.subtract(tokens) } else { selected.formUnion(tokens) }
        }
        .accessibilityIdentifier("group-header")
    }

    /// [plain]: no verb step (copies keep whatever the destination clears or allows).
    @ViewBuilder private func destinations(plain: Bool = false, _ pick: @escaping (String, CollectionAction?) -> Void) -> some View {
        ForEach(app.collections.filter { $0.slug != collection }) { c in
            DestinationItem(collection: c, plain: plain, pick: pick)
        }
    }

    private func batch(_ op: @escaping (API, String) async throws -> Void) {
        guard let api = app.api else { return }
        let tokens = Array(selected)
        Task {
            var failed = 0
            for t in tokens { do { try await op(api, t) } catch { failed += 1 } }
            if failed > 0 { app.error = "\(failed) of \(tokens.count) failed" }
            selecting = false
            selected.removeAll()
            await load(reset: true)
            await app.refreshCollections()
        }
    }

    private func load(reset: Bool) async {
        guard let api = app.api, !loading, reset || next != nil else { return }
        loading = true
        defer { loading = false; loaded = true }
        do {
            let page = try await api.photos(collection: collection, before: reset ? nil : next)
            photos = reset ? page.photos : photos + page.photos
            next = page.nextBefore
        } catch {
            app.error = error.localizedDescription
        }
    }
}

/// Outlines what was detected in a photo, drawn in the image's own coordinate space. Dashed =
/// decoded live in the viewfinder (the box is approximate); solid = found in the saved still.
struct DetectionBoxes: View {
    let barcodes: [Barcode]

    var body: some View {
        GeometryReader { geo in
            ForEach(barcodes.filter { $0.box?.count == 4 }, id: \.self) { b in
                let box = b.box!
                let rect = CGRect(x: box[0] * geo.size.width, y: box[1] * geo.size.height, width: box[2] * geo.size.width, height: box[3] * geo.size.height)
                Rectangle()
                    .strokeBorder(Color.green, style: StrokeStyle(lineWidth: 2, dash: b.source == "live" ? [5, 3] : []))
                    .frame(width: max(rect.width, 6), height: max(rect.height, 6))
                    .overlay(alignment: .topLeading) {
                        Text("\(b.symbology) \(b.value)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.black)
                            .padding(.horizontal, 2).background(Color.green).fixedSize()
                            .alignmentGuide(.top) { $0[.bottom] }
                    }
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .allowsHitTesting(false)
    }
}

/// What a drag on the detail picture is doing, drawn over it while the finger is down: a red grid
/// over the area a swipe can start in, the finger's path, the start-to-now vector, and in large
/// type what letting go will do.
struct SwipeTrace: View {
    let points: [CGPoint]
    /// +1 next, -1 previous, 0 nothing yet.
    let by: Int
    /// Whether there is a photo in that direction.
    let possible: Bool

    /// Far enough (60 pt) and sideways enough (twice as wide as tall) to count.
    static func verdict(_ t: CGSize) -> Int {
        guard abs(t.width) > 60, abs(t.width) > 2 * abs(t.height) else { return 0 }
        return t.width < 0 ? 1 : -1
    }

    var body: some View {
        let first = points.first ?? .zero, last = points.last ?? .zero
        let dx = last.x - first.x, dy = last.y - first.y
        let armed = by != 0 && possible
        let ink: Color = by == 0 ? .yellow : (possible ? .green : .gray)
        ZStack {
            Canvas { ctx, size in
                var grid = Path()
                stride(from: CGFloat(0), through: size.width, by: 40).forEach { x in grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height)) }
                stride(from: CGFloat(0), through: size.height, by: 40).forEach { y in grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y)) }
                ctx.stroke(grid, with: .color(.red.opacity(0.45)), lineWidth: 0.5)
                ctx.stroke(Path(CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)), with: .color(.red), lineWidth: 2)
                var path = Path(); path.addLines(points)
                ctx.stroke(path, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                // start to now, with an arrowhead
                var vector = Path(); vector.move(to: first); vector.addLine(to: last)
                let angle = atan2(dy, dx)
                for turn in [CGFloat.pi * 5 / 6, -CGFloat.pi * 5 / 6] {
                    vector.move(to: last)
                    vector.addLine(to: CGPoint(x: last.x + 16 * cos(angle + turn), y: last.y + 16 * sin(angle + turn)))
                }
                ctx.stroke(vector, with: .color(ink), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: first.x - 6, y: first.y - 6, width: 12, height: 12)), with: .color(.red))
            }
            VStack(spacing: 2) {
                Text(by == 0 ? "…" : !possible ? "END" : by > 0 ? "NEXT ›" : "‹ PREV")
                    .font(.system(size: 64, weight: .black, design: .monospaced))
                    .foregroundStyle(ink)
                Text(String(format: "dx %+.0f  dy %+.0f  need |dx|>60, >2|dy|", dx, dy))
                    .font(.caption.monospaced().weight(.semibold)).foregroundStyle(.white)
            }
            .padding(8).background(.black.opacity(armed ? 0.65 : 0.45), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .combine).accessibilityIdentifier("swipe-trace")
        }
        .allowsHitTesting(false)
    }
}

struct PhotoDetailView: View {
    @State private var photo: Photo
    /// The photos around this one, in the order the grid shows them: what previous/next step through.
    @State private var siblings: [Photo]
    var onChange: () -> Void

    init(photo: Photo, siblings: [Photo] = [], onChange: @escaping () -> Void) {
        _photo = State(initialValue: photo)
        // A grid grouped by code shows a photo once per code; step through each photo once.
        var seen = Set<String>()
        _siblings = State(initialValue: siblings.filter { seen.insert($0.token).inserted })
        self.onChange = onChange
    }

    private var position: Int? { siblings.firstIndex { $0.token == photo.token } }

    /// Step to the neighbour [by] places along. Edits already saved travel with the list; an
    /// unsaved note is saved on the way out.
    private func step(_ by: Int) {
        guard let i = position, siblings.indices.contains(i + by) else { return }
        if note != (photo.note ?? ""), let api = app.api {
            let token = photo.token, text = note
            Task {
                do {
                    let saved = try await api.updatePhoto(token, note: text)
                    if let j = siblings.firstIndex(where: { $0.token == token }) { siblings[j] = saved }
                    onChange()
                } catch { app.error = error.localizedDescription }
            }
        }
        shown = nil; derived = []; currentVersion = nil; zoom = 1
        photo = siblings[i + by]
        note = photo.note ?? ""; qty = photo.meta?.qty ?? 1
    }

    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var index: RecordIndex
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var zoom: CGFloat = 1
    @State private var confirmDelete = false
    @State private var qty = 1
    @State private var busy = false
    @State private var derived: [DerivedImage] = []
    @State private var currentVersion: String?
    /// Where the finger has been during a drag on the picture; empty when no drag is under way.
    @GestureState private var trail: [CGPoint] = []
    /// A derived image standing in for the photo; nil = the photo itself.
    @State private var shown: DerivedImage?

    private var actionSet: [CollectionAction] { app.collections.first { $0.slug == photo.collection }?.actionSet ?? [] }
    private var verb: CollectionAction? { actionSet.first { $0.name == photo.meta?.action } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let api = app.api {
                        RemoteImage(path: shown?.previewUrl ?? photo.url, api: api, maxPixel: 2400, fill: false)
                            .aspectRatio(shown.map(\.aspect) ?? photo.aspect, contentMode: .fit)
                            .overlay {
                                if shown == nil {
                                    DetectionBoxes(barcodes: photo.meta?.barcodes ?? [])
                                    DerivedRegions(derived: derived.filter { $0.version == currentVersion })
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: photo.aspect == nil ? 240 : 0)
                            .frame(maxHeight: shown == nil ? nil : 420)
                            .background(shown == nil ? Color.clear : Color.black)
                            .onTapGesture { if shown != nil { shown = nil } }
                            .scaleEffect(zoom)
                            .gesture(MagnifyGesture().onChanged { zoom = max(1, min(6, $0.magnification)) }.onEnded { _ in withAnimation { zoom = 1 } })
                            // A sideways flick on the picture: next / previous. Mostly-vertical drags stay the
                            // page's scroll. While the finger is down the picture shows what the drag will do.
                            .overlay {
                                if let first = trail.first, let last = trail.last, zoom == 1 {
                                    let by = SwipeTrace.verdict(CGSize(width: last.x - first.x, height: last.y - first.y))
                                    SwipeTrace(points: trail, by: by, possible: position.map { siblings.indices.contains($0 + by) } ?? false)
                                }
                            }
                            .simultaneousGesture(DragGesture(minimumDistance: 8)
                                .updating($trail) { g, t, _ in
                                    if t.isEmpty { t.append(g.startLocation) }
                                    t.append(g.location)
                                }
                                .onEnded { g in
                                    guard zoom == 1 else { return }
                                    let by = SwipeTrace.verdict(g.translation)
                                    if by != 0 { step(by) }
                                })
                            .zIndex(1)
                    }
                    if !actionSet.isEmpty { verbBar.padding(.horizontal, 10) }
                    if let api = app.api, !derived.isEmpty {
                        DerivedStrip(derived: derived, currentVersion: currentVersion, shown: $shown, api: api).padding(.horizontal, 10)
                    }
                    if !photo.barcodes.isEmpty {
                        CodePanel(barcodes: photo.meta?.barcodes ?? [], plain: photo.barcodes).padding(.horizontal, 10)
                    }
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 1) {
                        line("taken", "\(Fmt.stamp.string(from: photo.takenAt))  (\(Fmt.age(photo.takenAt)))")
                        line("collection", photo.collection)
                        if let a = photo.meta?.action, verb == nil { line("action", a + (photo.meta?.qty.map { " × \($0)" } ?? "")) }
                        line("size", "\(photo.width.map(String.init) ?? "?")×\(photo.height.map(String.init) ?? "?")  \(Fmt.bytes(photo.bytes))")
                        line("token", photo.token)
                    }
                    .font(.caption.monospaced())
                    .padding(.horizontal, 10)
                    // What transforms read off it, one table per key.
                    ForEach(photo.meta?.sections ?? [], id: \.key) { s in
                        DataSection(title: s.key, value: s.value).padding(.horizontal, 10)
                    }
                    TextField("note", text: $note, axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder).font(.callout).padding(.horizontal, 10)
                    if note != (photo.note ?? "") {
                        Button("Save note") { act { _ = try await $0.updatePhoto(photo.token, note: note) } }.padding(.horizontal, 10)
                    }
                }
            }
            .navigationTitle(photo.collection).inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if let i = position, siblings.count > 1 {
                    ToolbarItemGroup(placement: .principal) {
                        HStack(spacing: 6) {
                            Button { step(-1) } label: { Image(systemName: "chevron.left") }
                                .disabled(i == 0).accessibilityIdentifier("detail-prev")
                            Text("\(i + 1)/\(siblings.count)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                .accessibilityIdentifier("detail-position")
                            Button { step(1) } label: { Image(systemName: "chevron.right") }
                                .disabled(i == siblings.count - 1).accessibilityIdentifier("detail-next")
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Menu("Move to…") {
                            ForEach(app.collections.filter { $0.slug != photo.collection }) { c in
                                DestinationItem(collection: c) { dest, action in
                                    act { _ = try await $0.updatePhoto(photo.token, collection: dest, action: action?.name, qty: action?.takesQty == true ? 1 : nil) }
                                }
                            }
                        }
                        Menu("Copy to…") {
                            ForEach(app.collections) { c in
                                Button("\(c.icon ?? "") \(c.slug)") { act { _ = try await $0.copyPhoto(photo.token, to: c.slug) } }
                            }
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .confirmationDialog("Move this photo to the trash?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { act { _ = try await $0.deletePhoto(photo.token) } }
            } message: {
                Text("It can be restored from the web UI's trash.")
            }
        }
        .onAppear { note = photo.note ?? ""; qty = photo.meta?.qty ?? 1 }
        .task { await app.refreshRecords() }
        .task(id: photo.token) {
            guard let h = try? await app.api?.history(photo.token) else { return }
            currentVersion = h.currentVersion
            // What was made from the photo as it is now comes first.
            derived = (h.derived ?? []).sorted { ($0.version == h.currentVersion ? 0 : 1) < ($1.version == h.currentVersion ? 0 : 1) }
        }
    }

    /// The collection's verbs, the photo's own one lit. A tap files the photo under that verb (again
    /// to clear it); the stepper is the quantity, applied at once when the verb takes one. The
    /// sheet stays open: what the records say about the code follows a few seconds later.
    private var verbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(actionSet) { a in
                    let on = a.name == verb?.name
                    Button { label(on ? nil : a, qty: qty) } label: {
                        Text(a.title + (on && a.takesQty ? " \(qty)" : ""))
                            .font(.caption.monospaced().weight(.bold)).foregroundStyle(on ? Color.black : Color.primary)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(on ? Color.yellow : Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("label-\(a.name)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                if verb?.takesQty == true {
                    Stepper("", value: Binding(get: { qty }, set: { qty = $0; label(verb, qty: $0) }), in: 1...99).labelsHidden().scaleEffect(0.85, anchor: .leading)
                        .accessibilityIdentifier("label-qty")
                }
            }
        }
        .disabled(busy)
    }

    private func label(_ a: CollectionAction?, qty n: Int) {
        guard let api = app.api else { return }
        busy = true
        Task {
            do {
                let token = photo.token
                let saved = try await api.updatePhoto(token, action: a?.name ?? "", qty: a?.takesQty == true ? n : nil)
                if let j = siblings.firstIndex(where: { $0.token == token }) { siblings[j] = saved }
                if photo.token == token { photo = saved }
                busy = false
                onChange()
                // Whoever owns the verbs re-derives its records from this; show that when it lands.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await app.refreshRecords(force: true)
            } catch { busy = false; app.error = error.localizedDescription }
        }
    }

    private func line(_ k: String, _ v: String, lines: Int = 1) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled).lineLimit(lines)
        }
    }

    private func act(_ op: @escaping (API) async throws -> Void) {
        guard let api = app.api else { return }
        Task {
            do {
                try await op(api)
                onChange()
                await app.refreshCollections()
                dismiss()
            } catch { app.error = error.localizedDescription }
        }
    }
}

/// A move destination in a menu: a plain button, or — when the collection has an action set — a
/// submenu of its verbs, because filing there is (collection, action). Menus can't take input, so
/// a verb with a quantity files as 1; triage has a stepper.
struct DestinationItem: View {
    let collection: PhotoCollection
    var plain = false
    let pick: (String, CollectionAction?) -> Void

    var body: some View {
        let title = "\(collection.icon ?? "") \(collection.slug)"
        if plain || collection.actionSet.isEmpty {
            Button(title) { pick(collection.slug, nil) }
        } else {
            Menu(title) {
                ForEach(collection.actionSet) { a in
                    Button(a.title) { pick(collection.slug, a) }
                }
                Button("no verb") { pick(collection.slug, nil) }
            }
        }
    }
}
