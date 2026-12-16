import SwiftUI
import WidgetKit

@main
struct SnapzControls: WidgetBundle {
    var body: some Widget { SnapControl() }
}

/// A button for the Lock Screen, Control Center and the Action button.
struct SnapControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "snapz.snap") {
            ControlWidgetButton(action: SnapCaptureIntent()) { Label("Snap", systemImage: "camera.viewfinder") }
        }
        .displayName("Snap")
        .description("Opens the Snapz camera.")
    }
}
