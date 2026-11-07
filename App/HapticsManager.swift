import UIKit

/// Light, subtle haptics (button press, gesture toggles, save / load). The system haptics
/// setting is respected automatically by `UIFeedbackGenerator`.
@MainActor
final class HapticsManager {
    static let shared = HapticsManager()

    private let impact = UIImpactFeedbackGenerator(style: .light)
    private let notification = UINotificationFeedbackGenerator()
    var isEnabled = true

    private init() {
        impact.prepare()
    }

    func buttonPress() {
        guard isEnabled else { return }
        impact.impactOccurred(intensity: 0.7)
        impact.prepare()
    }

    func gestureToggle() {
        guard isEnabled else { return }
        impact.impactOccurred(intensity: 0.5)
        impact.prepare()
    }

    func saveCompleted() {
        guard isEnabled else { return }
        impact.impactOccurred(intensity: 0.8)
        impact.prepare()
    }

    func refused() {
        guard isEnabled else { return }
        notification.notificationOccurred(.warning)
    }
}
