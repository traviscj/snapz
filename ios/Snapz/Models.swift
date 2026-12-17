import Foundation

/// A namespace over collections, photos and records (like a password manager's vaults).
struct VaultInfo: Codable, Identifiable, Hashable {
    var id: String { slug }
    let slug: String
    let name: String
    let icon: String?
    let isDefault: Bool
    let collectionCount: Int
    let photoCount: Int
    /// The vault's permanent, globally unique name; `slug` is only what this account calls it.
    let token: String?
    /// owner | editor | viewer, or operator for the people who run the server.
    let role: String?

    /// Owners (and operators) decide who else can see a vault.
    var canShare: Bool { role == nil || role == "owner" || role == "operator" }
}

/// Someone who can reach a vault.
struct Member: Codable, Identifiable, Hashable {
    var id: String { principal }
    let principal: String
    let role: String
}

struct MemberList: Codable { let members: [Member] }

/// An invitation not yet (or already) used: `url` is what gets sent to the person.
struct Invite: Codable, Identifiable, Hashable {
    var id: String { code }
    let code: String
    let url: String
    let email: String
    let role: String
    let expiresAt: Date
    let acceptedAt: Date?
    /// created | existing | manual: what happened to their sign-in account.
    let account: String?
}

struct InviteList: Codable { let invites: [Invite] }

struct VaultList: Codable {
    let `default`: String
    let vaults: [VaultInfo]
}

/// One verb a photo filed in a collection can carry (photo meta `action`, + `qty` when it takes
/// one). Each collection has its own set; what the names mean is up to whoever reads the feed.
struct CollectionAction: Codable, Hashable, Identifiable {
    var id: String { name }
    let name: String
    let label: String?
    let qty: Bool?
    var title: String { label ?? name }
    var takesQty: Bool { qty ?? false }
}

struct ActionSuggestion: Codable, Hashable {
    let action: String
    let p: Double
}

struct PhotoCollection: Codable, Identifiable, Hashable {
    var id: String { slug }
    let slug: String
    let name: String
    let description: String?
    let icon: String?
    let actions: [CollectionAction]?
    let photoCount: Int
    let bytes: Int64
    let lastPhotoAt: Date?

    var actionSet: [CollectionAction] { actions ?? [] }
}

struct Photo: Codable, Identifiable, Hashable {
    var id: String { token }
    let token: String
    let collection: String
    let sha256: String
    let contentType: String
    let bytes: Int64
    let width: Int?
    let height: Int?
    let takenAt: Date
    let note: String?
    let barcodes: [String]
    let url: String
    let thumbUrl: String
    let deletedAt: Date?
    let meta: PhotoMeta?

    /// width / height of the upright image, when the server could measure it.
    var aspect: CGFloat? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }
}

/// The slice of free-form photo meta this app understands. Decoding is deliberately forgiving:
/// meta is written by scripts too, and a surprising shape must not make a photo undecodable.
struct PhotoMeta: Codable, Hashable {
    let barcodes: [Barcode]
    /// The verb the photo was filed with (one of its collection's actions), and its quantity.
    let action: String?
    let qty: Int?
    /// Everything else transforms wrote (expiry, fullness, caption, text, …), as it came.
    let other: [String: JSONValue]

    /// Keys this app shows in a place of their own, or that say nothing worth a line.
    private static let handled: Set<String> = ["barcodes", "action", "qty", "source", "filename"]

    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        action = try? c?.decode(String.self, forKey: .action)
        qty = try? c?.decode(Int.self, forKey: .qty)
        barcodes = ((try? c?.decode([Lenient<Barcode>].self, forKey: .barcodes)) ?? []).compactMap(\.value)
        let all = (try? decoder.singleValueContainer().decode([String: JSONValue].self)) ?? [:]
        other = all.filter { !Self.handled.contains($0.key) && $0.value != .null }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(barcodes, forKey: .barcodes)
        try c.encodeIfPresent(action, forKey: .action)
        try c.encodeIfPresent(qty, forKey: .qty)
    }

    private enum CodingKeys: String, CodingKey { case barcodes, action, qty }

    /// What transforms wrote, as named sections for tables (`overlays` is drawing instructions, not data).
    var sections: [(key: String, value: JSONValue)] {
        other.keys.sorted().filter { $0 != "overlays" }.map { ($0, other[$0]!) }
    }

    /// One line per fact, keys sorted: what the detail view lists under the codes.
    var facts: [(key: String, value: String)] {
        other.keys.sorted().map { k in
            let v = other[k]!
            if k == "fullness", let f = v.number { return (k, "\(Int((f * 100).rounded()))%" + (other["fullness_of"]?.string.map { " of \($0)" } ?? "")) }
            return (k, v.compact)
        }
        .filter { $0.key != "fullness_of" || other["fullness"] == nil }
    }
}

/// An image a transform made from a photo that is not a version of it: a crop of something it
/// found, a rendering of what it measured.
struct DerivedImage: Codable, Identifiable, Hashable {
    var id: String { token }
    let token: String
    /// The version it was made from.
    let version: String?
    let transform: String
    let key: String
    /// [x, y, w, h] as fractions of that version, when it is a part of it.
    let region: [Double]?
    let data: JSONValue?
    let bytes: Int64
    let width: Int?
    let height: Int?
    let url: String
    let thumbUrl: String
    let previewUrl: String

    var aspect: CGFloat? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }
}

/// What has been made of a photo. Only the derived images are read here.
struct PhotoHistory: Codable {
    let currentVersion: String?
    let derived: [DerivedImage]?
}

struct Lenient<T: Codable & Hashable>: Codable, Hashable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

struct Suggestion: Codable, Hashable {
    let collection: String
    let p: Double
    /// The destination's verbs ranked for this photo; nil when it has none.
    let actions: [ActionSuggestion]?
}

/// A photo waiting in the inbox, with destinations ranked by P(collection | photo).
struct InboxItem: Codable, Identifiable, Hashable {
    var id: String { photo.token }
    let photo: Photo
    let suggestions: [Suggestion]
}

struct InboxResponse: Codable {
    let inbox: String
    let photos: [InboxItem]
}

struct CollectionList: Codable { let collections: [PhotoCollection] }
struct PhotoPage: Codable { let photos: [Photo]; let nextBefore: String? }
struct Me: Codable { let principal: String; let vault: String?; let admin: Bool?; let `operator`: Bool? }
struct AuthInfo: Codable { let oidc: Bool; let principal: String? }
struct DeviceToken: Codable { let token: String; let principal: String }
struct BatchResult: Codable { let photos: [Photo] }

struct Barcode: Codable, Hashable {
    let symbology: String
    let value: String
    /// [x, y, w, h] as fractions of the upright image, origin top-left.
    var box: [Double]?
    /// "live" (decoded from the viewfinder stream) or "still" (decoded from the saved JPEG).
    var source: String?

    init(symbology: String, value: String, box: [Double]? = nil, source: String? = nil) {
        self.symbology = symbology
        self.value = value
        self.box = box
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decode(String.self, forKey: .value)
        symbology = (try? c.decode(String.self, forKey: .symbology)) ?? "?"
        box = try? c.decode([Double].self, forKey: .box)
        source = try? c.decode(String.self, forKey: .source)
    }

    /// What records about this code are keyed by: the UPC-A form of an EAN-13 that is one (phones
    /// report 13 digits with a leading 0, other decoders the 12 after it), the value itself otherwise.
    var key: String { Barcode.key(value) }

    static func key(_ value: String) -> String {
        value.count == 13 && value.first == "0" && value.allSatisfy(\.isASCII) && value.allSatisfy(\.isNumber) ? String(value.dropFirst()) : value
    }

    /// EAN-13 / UPC-A / QR …: the symbology as people write it.
    var kind: String {
        switch symbology.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") {
        case "ean13": return key != value ? "UPC-A" : "EAN-13"
        case "ean8": return "EAN-8"
        case "upca": return "UPC-A"
        case "upce": return "UPC-E"
        case "qr", "qrcode": return "QR"
        case "code128": return "Code 128"
        case "code39": return "Code 39"
        case "datamatrix": return "DataMatrix"
        case "pdf417": return "PDF417"
        case "itf14": return "ITF-14"
        default: return symbology.uppercased()
        }
    }

    /// GS1 mod-10 check for all-digit retail codes (8, 12, 13 or 14 digits); nil when it does not apply.
    var checkDigitOK: Bool? {
        let digits = value.compactMap(\.wholeNumberValue)
        guard digits.count == value.count, [8, 12, 13, 14].contains(digits.count) else { return nil }
        let sum = digits.dropLast().reversed().enumerated().reduce(0) { $0 + $1.element * ($1.offset % 2 == 0 ? 3 : 1) }
        return (10 - sum % 10) % 10 == digits.last
    }

    /// The item as grocery chains' own catalogs key it (Kroger and its banners): the UPC without
    /// its check digit, zero-padded to 13. Their search finds nothing for the code as printed.
    var storeID: String? {
        let k = key
        guard [12, 13].contains(k.count), k.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        let body = String(k.dropLast())
        return String(repeating: "0", count: 13 - body.count) + body
    }

    /// The code's content as a link, when it is one (QR codes mostly).
    var link: URL? {
        guard let u = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)), let scheme = u.scheme?.lowercased(),
              ["http", "https"].contains(scheme), u.host != nil else { return nil }
        return u
    }
}

/// Arbitrary JSON (record values are whatever a transform wrote).
enum JSONValue: Codable, Hashable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    /// One-line rendering for list rows: strings bare, integers without ".0", containers as JSON.
    var compact: String {
        switch self {
        case .null: return "null"
        case .bool(let v): return v ? "true" : "false"
        case .number(let v): return v == v.rounded() && abs(v) < 1e15 ? String(Int64(v)) : String(v)
        case .string(let v): return v
        case .array(let v): return "[" + v.map(\.compact).joined(separator: ", ") + "]"
        case .object(let v): return "{" + v.keys.sorted().map { "\($0): \(v[$0]!.compact)" }.joined(separator: ", ") + "}"
        }
    }

    var string: String? { if case .string(let v) = self { return v.isEmpty ? nil : v }; return nil }
    var number: Double? { if case .number(let v) = self { return v }; return nil }
    var array: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
    subscript(key: String) -> JSONValue? { if case .object(let o) = self { return o[key] }; return nil }

    /// As JSONSerialization wants it (request bodies).
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .number(let v): return v == v.rounded() && abs(v) < 1e15 ? Int64(v) as Any : v as Any
        case .string(let v): return v
        case .array(let v): return v.map(\.any)
        case .object(let v): return v.mapValues(\.any)
        }
    }

    var pretty: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? compact
    }
}

struct RecordNamespace: Codable, Identifiable, Hashable {
    var id: String { ns }
    let ns: String
    let count: Int
    let updatedAt: Date?
}

struct Record: Codable, Identifiable, Hashable {
    var id: String { "\(ns)/\(k)" }
    let ns: String
    let k: String
    let v: JSONValue?
    let updatedAt: Date
    let feedSyncId: Int64?
}

extension Record {
    /// What a list row leads with: the value's `name` when it has one, the key otherwise.
    var title: String { v?["name"]?.string ?? k }

    /// The quantity a row shows (and the default for a verb that takes one).
    var qty: Int? { v?["qty"]?.number.map { Int($0) } }

    /// The value's short scalar fields as `key=value`: what fits on a line. Nested values, long
    /// text and timestamps are left to the detail sheet (and `prose`).
    var fields: [String] {
        guard case .object(let o)? = v else { return v.map { [$0.compact] } ?? [] }
        return o.keys.sorted().filter { !["name", "qty", "upc", "hint"].contains($0) && !$0.hasSuffix("_at") }.compactMap { key -> String? in
            switch o[key]! {
            case .null, .object, .array: return nil
            case .string(let s) where s.count > 48: return nil
            default: return "\(key)=\(o[key]!.compact)"
            }
        }
    }

    /// The remaining fields on one line.
    var summary: String { ([title == k ? nil : k] + fields).compactMap { $0 }.joined(separator: "  ") }

    /// The value for a table: without what a row or a header already shows.
    var tableValue: JSONValue {
        guard case .object(let o)? = v else { return v ?? .null }
        return .object(o.filter { !["name", "badges", "upc", "hint"].contains($0.key) })
    }

    /// Long text fields (an ingredient list), as (key, text).
    var prose: [(key: String, text: String)] {
        guard case .object(let o)? = v else { return [] }
        return o.keys.sorted().compactMap { key in o[key]?.string.flatMap { $0.count > 48 ? (key, $0) : nil } }
    }

    /// Flags the record's writer wants shown wherever the record's key turns up:
    /// `badges: [{"text": "MILK", "level": "bad" | "warn" | "ok"}]`. This app gives them no meaning.
    var badges: [RecordBadge] {
        (v?["badges"]?.array ?? []).compactMap { b in b["text"]?.string.map { RecordBadge(text: $0, level: b["level"]?.string ?? "") } }
    }

    /// Photo tokens the value points at (`photos` or `want_photos`).
    var photoTokens: [String] { (v?["photos"]?.array ?? v?["want_photos"]?.array ?? []).compactMap(\.string) }
}

struct RecordBadge: Hashable {
    let text: String
    let level: String
    /// Worth a mark on a thumbnail (as opposed to reassurance, which only the detail shows).
    var loud: Bool { level == "bad" || level == "warn" }
}

/// The verbs records in one namespace can be given, declared by whatever writes that namespace as
/// `action_sets/<ns>`. Applying one appends to `action_log`; the declarer consumes that and the
/// record changes (or disappears) as a result. This app only shows buttons: it knows no verb.
struct RecordActionSet: Hashable {
    let ns: String
    let title: String?
    let icon: String?
    let actions: [CollectionAction]

    init?(_ r: Record) {
        guard let list = r.v?["actions"]?.array else { return nil }
        ns = r.k
        title = r.v?["title"]?.string
        icon = r.v?["icon"]?.string
        actions = list.compactMap { a in
            guard let name = a["name"]?.string else { return nil }
            var takes: Bool? = nil
            if case .bool(let b)? = a["qty"] { takes = b }
            return CollectionAction(name: name, label: a["label"]?.string, qty: takes)
        }
        if actions.isEmpty { return nil }
    }
}

struct NamespaceList: Codable { let namespaces: [RecordNamespace] }
struct RecordList: Codable { let records: [Record] }

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    /// Compact age: 12s, 4m, 3h, 9d.
    static func age(_ d: Date?) -> String {
        guard let d else { return "" }
        let s = max(0, Date().timeIntervalSince(d))
        if s < 90 { return "\(Int(s))s" }
        if s < 5400 { return "\(Int(s / 60))m" }
        if s < 129_600 { return "\(Int(s / 3600))h" }
        return "\(Int(s / 86400))d"
    }

    static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}
