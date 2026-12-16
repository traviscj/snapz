import AppIntents
import Foundation

/// Where the camera is aimed. The app hands this to the system as the capture intent's context:
/// it is the only thing the locked-camera extension can know about the app (no App Group, no
/// Keychain, no network while the phone is locked).
struct CaptureContext: Codable, Sendable, Equatable {
    /// `Shared.serverKey` of the active server.
    var server: String?
    var vault: String?
    var collection: String
}

/// "Open the Snapz camera": what the control (Lock Screen, Control Center, Action button) runs.
/// Unlocked, the system opens the app and `perform` runs there; locked, it shows the SnapzLocked
/// extension instead. Compiled into the app and both extensions, which is how the system pairs them.
@available(iOS 18.0, *)
struct SnapCaptureIntent: CameraCaptureIntent {
    typealias AppContext = CaptureContext
    static let title: LocalizedStringResource = "Snap"
    static let description = IntentDescription("Opens the Snapz camera, also from the Lock Screen.")

    @MainActor
    func perform() async throws -> some IntentResult {
        #if SNAPZ_APP
        CaptureRequest.shared.ask()
        #endif
        return .result()
    }
}
