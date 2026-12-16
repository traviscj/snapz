import ExtensionKit
import LockedCameraCapture
import SwiftUI

/// The camera as shown over a locked phone. It has no network and cannot reach the app's data:
/// shots are written to the session's own directory in the upload queue's format, and the app
/// moves them into the queue the next time it runs.
@main
struct SnapzLocked: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in LockedCaptureView(session: session) }
    }
}

struct LockedCaptureView: View {
    let session: LockedCameraCaptureSession
    @StateObject private var camera = CameraController()
    @State private var target: CaptureContext?
    @State private var shooting = false
    @State private var shots = 0
    @State private var last: CGImage?
    @State private var flash = false
    @State private var problem: String?

    private var codes: [LiveCode] { camera.liveCodes.filter(\.locked) }

    var body: some View {
        ZStack {
            ZStack {
                Color.black
                switch camera.status {
                case .running, .idle:
                    CameraPreview(layer: camera.previewLayer).onTapGesture { camera.focus(atLayerPoint: $0) }
                case .denied: message("Camera access is off for Snapz.\nSettings → Snapz → Camera.")
                case .unavailable(let why): message(why)
                }
                if flash { Color.white.opacity(0.5) }
            }
            .ignoresSafeArea()

            VStack(spacing: 8) {
                Text("→ \(target.map { "\($0.vault.map { "@\($0)/" } ?? "")\($0.collection)" } ?? "…")")
                    .font(.headline.monospaced()).padding(.horizontal, 10).padding(.vertical, 6).background(.black.opacity(0.6), in: Capsule())
                Spacer()
                if let problem { Text(problem).font(.caption.monospaced()).padding(6).background(Color.red, in: RoundedRectangle(cornerRadius: 3)) }
                ForEach(codes) { c in
                    Text("\(c.symbology) \(c.value)").font(.caption.monospaced().weight(.bold)).foregroundStyle(.black)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(Color.green)
                }
                if shots > 0 { Text("\(shots) saved · uploads when Snapz opens").font(.caption.monospaced()).padding(.horizontal, 6).background(.black.opacity(0.6)) }
                HStack {
                    Button { openApp() } label: {
                        Group {
                            if let last { Image(decorative: last, scale: 1).resizable().scaledToFill() } else { Image(systemName: "square.grid.2x2").font(.title2) }
                        }
                        .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .accessibilityLabel("Open Snapz")
                    Spacer()
                    Button { shoot() } label: {
                        ZStack {
                            Circle().strokeBorder(codes.isEmpty ? Color.white : Color.green, lineWidth: 4).frame(width: 74, height: 74)
                            Circle().fill(shooting ? Color.gray : Color.white).frame(width: 60, height: 60)
                        }
                    }
                    .disabled(shooting || camera.status != .running)
                    .accessibilityLabel("Shutter")
                    Spacer()
                    Button { camera.setTorch(!camera.torchOn) } label: {
                        Image(systemName: camera.torchOn ? "flashlight.on.fill" : "flashlight.off.fill").font(.title)
                            .foregroundStyle(camera.torchOn ? Color.yellow : Color.white).frame(width: 64, height: 64)
                    }
                    .opacity(camera.hasTorch ? 1 : 0)
                    .accessibilityLabel(camera.torchOn ? "Flashlight on" : "Flashlight off")
                }
                .padding(.horizontal, 18)
            }
            .padding(.vertical, 8)
            .foregroundStyle(.white)
        }
        .hardwareShutter(enabled: camera.status == .running) { shoot() }
        .sensoryFeedback(.impact(weight: .light), trigger: shots)
        .task { await camera.start() }
        .task { target = await Self.aim() }
        .onDisappear { camera.stop() }
    }

    private func message(_ text: String) -> some View { Text(text).multilineTextAlignment(.center).foregroundStyle(.white).padding(24) }

    /// Where the app was last aimed; the inbox if it never said.
    private static func aim() async -> CaptureContext {
        (try? await SnapCaptureIntent.appContext) ?? CaptureContext(server: nil, vault: nil, collection: "inbox")
    }

    private func shoot() {
        guard !shooting, camera.status == .running else { return }
        shooting = true
        Task {
            defer { shooting = false }
            do {
                let shot = try await camera.capture()
                flash = true
                Task { try? await Task.sleep(nanoseconds: 60_000_000); flash = false }
                let to: CaptureContext
                if let target { to = target } else { to = await Self.aim() }
                try save(shot, to: to)
                shots += 1
                problem = nil
                let data = shot.jpeg
                last = await Task.detached { ImageDecoder.decode(data, maxPixel: 200) }.value
            } catch {
                problem = "not saved: \(error.localizedDescription)"
            }
        }
    }

    /// On disk before anything slow: the phone can go back to sleep at any moment. The sidecar is
    /// rewritten once the still has been scanned for codes the viewfinder missed.
    private func save(_ shot: CapturedShot, to: CaptureContext) throws {
        let dir = session.sessionContentURL
        let kept = CapturedShot(jpeg: shot.jpeg, rotationAngle: shot.rotationAngle, liveCodes: shot.liveCodes.filter(\.locked))
        var item = PendingUpload(id: UUID().uuidString.lowercased(), collection: to.collection, vault: to.vault, takenAt: Date(), note: nil,
                                 barcodes: BarcodeScanner.merge(still: [], shot: kept), server: to.server)
        try shot.jpeg.write(to: PendingUpload.imageURL(item.id, in: dir), options: .atomic)
        try JSONEncoder().encode(item).write(to: PendingUpload.metaURL(item.id, in: dir), options: .atomic)
        Task {
            item.barcodes = BarcodeScanner.merge(still: await BarcodeScanner.scan(jpeg: shot.jpeg), shot: kept)
            try? JSONEncoder().encode(item).write(to: PendingUpload.metaURL(item.id, in: dir), options: .atomic)
        }
    }

    /// Asks for Face ID, then hands over to the app.
    private func openApp() {
        Task {
            do { try await session.openApplication(for: NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)) }
            catch { problem = error.localizedDescription }
        }
    }
}
