import KAGCore
import SpriteKit
import UIKit

/// Native gestures on the game view:
/// * 1-finger tap: buttons / clickables / links / edit boxes, otherwise advance `[l]` / `[p]`
///   or complete the typewriter line.
/// * 1-finger swipe up: backlog.
/// * 2-finger tap: hide / restore message layers and fix buttons (any tap restores).
/// * Long press on a button: `enterimg` + `button_ex` tip preview; the action fires only when
///   the finger is released inside the button (dragging outside cancels).
@MainActor
final class NativeTouchController: NSObject, UIGestureRecognizerDelegate {
    weak var view: SKView?
    weak var scene: KAGStageScene?
    var onTapCanvas: (() -> Void)?
    var onButton: ((String) -> Void)?
    var onClickable: ((String) -> Void)?
    var onLink: ((String) -> Void)?
    var onEdit: ((String) -> Void)?
    var onMenu: (() -> Void)?
    var onSwipeUp: (() -> Void)?
    var onTwoFingerTap: (() -> Void)?
    var onThreeFingerTap: (() -> Void)?
    var onButtonPreview: ((String?, Bool) -> Void)?
    var isUserHidingMessages: () -> Bool = { false }
    var onRestoreMessages: (() -> Void)?
    var isInputBlocked: () -> Bool = { false }

    private var pressedButton: String?

    func attach(to view: SKView) {
        self.view = view
        view.isMultipleTouchEnabled = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.numberOfTouchesRequired = 1
        tap.delegate = self

        let twoFinger = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFinger.numberOfTouchesRequired = 2
        twoFinger.delegate = self

        let threeFinger = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap(_:)))
        threeFinger.numberOfTouchesRequired = 3
        threeFinger.delegate = self

        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeUp(_:)))
        swipe.direction = .up
        swipe.numberOfTouchesRequired = 1
        swipe.delegate = self

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 2000
        longPress.delegate = self

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(twoFinger)
        view.addGestureRecognizer(threeFinger)
        view.addGestureRecognizer(swipe)
        view.addGestureRecognizer(longPress)
    }

    private func kagPoint(_ recognizer: UIGestureRecognizer) -> CGPoint? {
        guard let view = view, let scene = scene else { return nil }
        let location = recognizer.location(in: view)
        let scenePoint = scene.convertPoint(fromView: location)
        return scene.kagPoint(fromScene: scenePoint)
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, !isInputBlocked() else { return }
        if isUserHidingMessages() {
            HapticsManager.shared.gestureToggle()
            onRestoreMessages?()
            return
        }
        guard let point = kagPoint(recognizer), let scene = scene else { return }
        switch scene.hitTarget(atKAG: point) {
        case .button(let id):
            HapticsManager.shared.buttonPress()
            scene.setButtonHighlighted(id)
            scene.setButtonClickImage(id)
            // Give SpriteKit a frame to present the pressed state before the click runs the
            // button's scripts, which can keep the main thread busy for a while.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 34_000_000)
                self?.onButton?(id)
            }
            Task { @MainActor [weak scene] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                scene?.setButtonHighlighted(nil)
            }
        case .clickable(let id):
            HapticsManager.shared.buttonPress()
            onClickable?(id)
        case .link(let id):
            HapticsManager.shared.buttonPress()
            onLink?(id)
        case .edit(let id):
            onEdit?(id)
        case .menuButton:
            HapticsManager.shared.buttonPress()
            onMenu?()
        case nil:
            onTapCanvas?()
        }
    }

    @objc private func handleTwoFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, !isInputBlocked() else { return }
        HapticsManager.shared.gestureToggle()
        onTwoFingerTap?()
    }

    @objc private func handleThreeFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        HapticsManager.shared.gestureToggle()
        onThreeFingerTap?()
    }

    @objc private func handleSwipeUp(_ recognizer: UISwipeGestureRecognizer) {
        guard recognizer.state == .ended, !isInputBlocked() else { return }
        HapticsManager.shared.gestureToggle()
        onSwipeUp?()
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard let scene = scene, !isInputBlocked() else { return }
        let point = kagPoint(recognizer)
        switch recognizer.state {
        case .began:
            guard let point = point, case .button(let id) = scene.hitTarget(atKAG: point) else { return }
            pressedButton = id
            HapticsManager.shared.gestureToggle()
            scene.setButtonHighlighted(id)
            onButtonPreview?(id, true)
        case .changed:
            guard let id = pressedButton, let point = point, let frame = scene.buttonFrame(id) else { return }
            let inside = frame.contains(x: Double(point.x), y: Double(point.y))
            scene.setButtonHighlighted(inside ? id : nil)
        case .ended:
            guard let id = pressedButton else { return }
            pressedButton = nil
            let inside: Bool
            if let point = point, let frame = scene.buttonFrame(id) {
                inside = frame.contains(x: Double(point.x), y: Double(point.y))
            } else {
                inside = false
            }
            onButtonPreview?(id, false)
            scene.setButtonHighlighted(nil)
            if inside {
                HapticsManager.shared.buttonPress()
                onButton?(id)
            }
        case .cancelled, .failed:
            if let id = pressedButton {
                onButtonPreview?(id, false)
            }
            pressedButton = nil
            scene.setButtonHighlighted(nil)
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }
}
