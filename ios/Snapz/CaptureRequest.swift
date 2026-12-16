import AppIntents
import SwiftUI
import UIKit
#if canImport(LockedCameraCapture)
import LockedCameraCapture
#endif

// App only: everything here reacts to the camera being asked for from outside the app.

/// A request to show the camera, from an intent. It waits here until the main screen can act on it
/// (cold launch: the intent runs before there is a view).
@MainActor
final class CaptureRequest: ObservableObject {
    static let shared = CaptureRequest()

    struct Ask: Equatable {
        let at = Date()
        var target: CaptureContext?
    }

    @Published private(set) var pending: Ask?
    /// A camera is on screen already (opened here or from a collection).
    var cameraUp = false

    func ask(_ target: CaptureContext? = nil) { pending = Ask(target: target) }

    /// The waiting request, once. One left over from before a long sign-in is dropped.
    func take() -> Ask? {
        defer { pending = nil }
        guard let p = pending, Date().timeIntervalSince(p.at) < 60 else { return nil }
        return p
    }

    /// Close any sheet in the way; a cover cannot be presented over one.
    static func clearSheets() async {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let root = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController, root.presentedViewController != nil else { return }
        await withCheckedContinuation { done in root.dismiss(animated: false) { done.resume() } }
    }
}

/// Photos taken by the locked-camera extension: the system keeps each session's directory until the
/// app has taken what it wants and says so.
@MainActor
enum LockedShots {
    private static var watching = false

    /// Move every finished session into the upload queue, now and whenever another one shows up.
    static func watch(_ queue: UploadQueue) {
        guard #available(iOS 18.0, *), !watching else { return }
        watching = true
        Task {
            for await update in LockedCameraCaptureManager.shared.sessionContentUpdates {
                switch update {
                case .initial(let urls): for u in urls { await take(u, queue) }
                case .added(let url): await take(url, queue)
                default: break
                }
            }
        }
    }

    /// A session is released only when everything in it is safely in the queue.
    @available(iOS 18.0, *)
    private static func take(_ url: URL, _ queue: UploadQueue) async {
        guard queue.adopt(from: url) else { return }
        try? await LockedCameraCaptureManager.shared.invalidateSessionContent(at: url)
    }
}

// MARK: Shortcuts

/// A collection as Shortcuts sees it, in the vault and server the app was using when it listed it.
struct CollectionEntity: AppEntity, Codable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Collection"
    static let defaultQuery = CollectionQuery()

    let server: String
    let vault: String?
    let slug: String
    let icon: String?

    var id: String { "\(server)|\(vault ?? "")|\(slug)" }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(icon ?? "") \(slug)", subtitle: "\(vault ?? "")") }
    var context: CaptureContext { CaptureContext(server: server, vault: vault, collection: slug) }

    /// The id says everything the intent needs, so a shortcut made in one vault keeps working
    /// while the app is showing another.
    init?(id: String) {
        let p = id.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 3, !p[2].isEmpty else { return nil }
        (server, vault, slug, icon) = (p[0], p[1].isEmpty ? nil : p[1], p[2], nil)
    }

    init(server: String, vault: String?, slug: String, icon: String?) {
        (self.server, self.vault, self.slug, self.icon) = (server, vault, slug, icon)
    }

    private static let key = "intentCollections"
    static var saved: [CollectionEntity] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([CollectionEntity].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}

struct CollectionQuery: EntityQuery {
    func entities(for ids: [String]) async throws -> [CollectionEntity] {
        let saved = CollectionEntity.saved
        return ids.compactMap { id in saved.first { $0.id == id } ?? CollectionEntity(id: id) }
    }

    func suggestedEntities() async throws -> [CollectionEntity] { CollectionEntity.saved }
}

/// The Shortcuts action: the camera, optionally aimed at one collection.
struct SnapIntoIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Camera"
    static let description = IntentDescription("Opens the Snapz camera, aimed at a collection if one is given.")
    static let openAppWhenRun = true

    @Parameter(title: "Collection") var collection: CollectionEntity?

    static var parameterSummary: some ParameterSummary { Summary("Open the camera for \(\.$collection)") }

    @MainActor
    func perform() async throws -> some IntentResult {
        CaptureRequest.shared.ask(collection?.context)
        return .result()
    }
}

struct SnapzShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SnapIntoIntent(), phrases: ["Open the \(.applicationName) camera", "Take a photo with \(.applicationName)"],
                    shortTitle: "Snap", systemImageName: "camera.viewfinder")
    }
}
