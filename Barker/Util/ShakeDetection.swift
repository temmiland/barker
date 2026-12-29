import SwiftUI

extension Notification.Name {
    /// A shake worth acting on - see `ShakeDetector` for the ones deliberately dropped.
    static let deviceDidShake = Notification.Name("land.temmi.barker.deviceDidShake")
}

/// Shake detection, and the one case it has to stay out of the way of.
///
/// Motion events travel up the responder chain to the window, so catching them there
/// works wherever the focus happens to be - no view has to make itself first responder,
/// which matters in an app whose screens are full of text fields.
///
/// `super` is still called, so iOS keeps its own shake-to-undo while text is being
/// edited. That is exactly the conflict: mid-compose a shake would raise the system's
/// "Undo Typing" alert *and* ours. So this counts text fields in and out of editing and
/// stays quiet while one of them has the keyboard (#70).
@MainActor
enum ShakeDetector {
    private static var editingDepth = 0

    static var isEditingText: Bool { editingDepth > 0 }

    /// Called once at launch. The observers live as long as the app does, so there is
    /// nothing to tear down.
    static func start() {
        let center = NotificationCenter.default
        let began = [UITextField.textDidBeginEditingNotification, UITextView.textDidBeginEditingNotification]
        let ended = [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification]
        for name in began {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { editingDepth += 1 }
            }
        }
        for name in ended {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                // Never below zero: a field that was already editing when the app
                // launched would otherwise leave the count negative for good.
                MainActor.assumeIsolated { editingDepth = max(0, editingDepth - 1) }
            }
        }
    }

    /// Whether this shake should reach the app. Split out from `motionEnded` so the
    /// decision is testable and the override stays a one-liner.
    static func shouldHandle(_ motion: UIEvent.EventSubtype) -> Bool {
        motion == .motionShake && !isEditingText
    }
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        MainActor.assumeIsolated {
            guard ShakeDetector.shouldHandle(motion) else { return }
            NotificationCenter.default.post(name: .deviceDidShake, object: nil)
        }
    }
}
