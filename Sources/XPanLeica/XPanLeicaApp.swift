import SwiftUI

@main
struct XPanLeicaApp: App {
    @ObservedObject private var settings = AppSettings.shared
    @State private var showingIntro: Bool = !AppSettings.shared.hasCompletedIntro

    var body: some Scene {
        WindowGroup {
            ZStack {
                if showingIntro {
                    VerticalLaunchIntroView { chosenBody in
                        settings.body = chosenBody
                        settings.hasCompletedIntro = true
                        withAnimation(.easeInOut(duration: 0.35)) {
                            showingIntro = false
                        }
                    }
                    .transition(.opacity)
                } else {
                    GCamCameraView(
                        onReplayIntro: {
                            withAnimation(.easeInOut(duration: 0.30)) {
                                showingIntro = true
                            }
                        }
                    )
                    .transition(.opacity)
                }
            }
            .preferredColorScheme(.dark)
            .statusBarHidden(true)
        }
    }
}
