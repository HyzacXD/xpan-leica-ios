import AVKit
import ExtensionKit
import LockedCameraCapture
import SwiftUI

/// Runs when Auri is launched from Camera Control while the iPhone is locked. It asks iOS to open the app straight
/// away, which shows Face ID or the passcode if needed. When the iPhone is unlocked, iOS opens the app directly.
@main
@available(iOS 18.0, *)
struct LockCapture: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            OpenAppView(session: session)
        }
    }
}

@available(iOS 18.0, *)
private struct OpenAppView: View {
    let session: LockedCameraCaptureSession
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if failed {
                Button("Unlock to open Auri") { Task { await openApp() } }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
            }
        }
        // iOS ends capture extensions that do not handle the capture buttons
        .onCameraCaptureEvent { event in
            if event.phase == .ended { Task { await openApp() } }
        }
        .task { await openApp() }
    }

    private func openApp() async {
        failed = false
        do {
            try await session.openApplication(for: NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture))
        } catch {
            failed = true // e.g. Face ID was cancelled
        }
    }
}
