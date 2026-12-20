import AVKit
import SwiftUI

/// Reports presses of the hardware capture buttons: volume up and down, plus Camera Control where present.
/// While enabled, iOS does not change the volume. Needs iOS 17.2 and a running camera session.
struct CaptureButtonsView: UIViewRepresentable {
    let isEnabled: Bool
    let onPress: () -> Void
    let onRelease: (_ cancelled: Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = true
        context.coordinator.parent = self
        if #available(iOS 17.2, *) {
            let coordinator = context.coordinator
            let interaction = AVCaptureEventInteraction { [weak coordinator] event in
                switch event.phase {
                case .began: coordinator?.parent?.onPress()
                case .ended: coordinator?.parent?.onRelease(false)
                case .cancelled: coordinator?.parent?.onRelease(true)
                @unknown default: break
                }
            }
            interaction.isEnabled = isEnabled
            view.addInteraction(interaction)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        if #available(iOS 17.2, *) {
            for case let interaction as AVCaptureEventInteraction in view.interactions where interaction.isEnabled != isEnabled {
                interaction.isEnabled = isEnabled
            }
        }
    }

    final class Coordinator {
        var parent: CaptureButtonsView?
    }
}
