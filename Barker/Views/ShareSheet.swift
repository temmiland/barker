import SwiftUI
import UIKit

/// The system share sheet, for handing files to "In Dateien sichern", AirDrop, or any
/// other target (#84).
///
/// `onFinish` matters: once an activity completes, `UIActivityViewController` takes
/// itself off screen, but the SwiftUI binding that presented it stays set. Without
/// clearing it, the same export could not be opened a second time - and the
/// `onDismiss` that reports partial failures would never run.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in onFinish() }
        // On iPad an activity controller is a popover and needs somewhere to point at.
        // It is presented as the sheet's own root here, so the sheet's view is both the
        // anchor and the whole of the available space.
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(
                x: controller.view.bounds.midX,
                y: controller.view.bounds.midY,
                width: 0,
                height: 0
            )
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
