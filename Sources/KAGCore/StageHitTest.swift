import Foundation

public enum StageHitTarget: Equatable {
    case button(String)
    case clickable(String)
    case link(String)
    case edit(String)
}

/// A single touch in the aspect-fitted KAG canvas. Screen dimensions are in points,
/// independent of Retina scale. Visit controls front to back in their usual tap order.
struct StageHitTest {
    private let x: Double
    private let y: Double
    private let canvas: KAGRect
    private let minimum: Double
    private var bestDistance = Double.infinity
    private(set) var target: StageHitTarget?

    init(x: Double, y: Double, canvasWidth: Double, canvasHeight: Double,
         viewWidth: Double, viewHeight: Double) {
        self.x = x
        self.y = y
        canvas = KAGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight)
        let scale = min(viewWidth / max(1, canvasWidth), viewHeight / max(1, canvasHeight))
        minimum = scale > 0 ? 44 / scale : 0
    }

    /// A direct hit wins immediately. For overlapping touch padding, prefer the
    /// closest visible edge, breaking ties by the original order of the controls.
    @discardableResult
    mutating func consider(_ candidate: StageHitTarget, frame: KAGRect) -> Bool {
        guard bestDistance >= 0, canvas.contains(x: x, y: y),
              frame.width > 0, frame.height > 0, frame.maxX > 0, frame.maxY > 0,
              frame.x < canvas.width, frame.y < canvas.height else { return false }
        if frame.contains(x: x, y: y) {
            target = candidate
            bestDistance = -1
            return true
        }
        // Shift the padded region inward near a screen edge. Keep the image in place.
        let x0 = max(0, frame.x), x1 = min(canvas.width, frame.maxX)
        let y0 = max(0, frame.y), y1 = min(canvas.height, frame.maxY)
        let w = min(canvas.width, max(minimum, x1 - x0))
        let h = min(canvas.height, max(minimum, y1 - y0))
        let left = min(canvas.width - w, max(0, (x0 + x1 - w) / 2))
        let top = min(canvas.height - h, max(0, (y0 + y1 - h) / 2))
        guard x >= left, x < left + w, y >= top, y < top + h else { return false }
        let dx = max(0, frame.x - x, x - frame.maxX)
        let dy = max(0, frame.y - y, y - frame.maxY)
        let distance = dx * dx + dy * dy
        if distance < bestDistance {
            bestDistance = distance
            target = candidate
        }
        return false
    }
}

extension StageState {
    /// The renderer supplies measured link rects and the current frame of moving buttons.
    public func hitTarget(x: Double, y: Double, viewWidth: Double, viewHeight: Double,
                          linkHitAreas: [(id: String, rect: KAGRect)] = [],
                          displayedFrame: (ButtonState) -> KAGRect = { $0.frame }) -> StageHitTarget? {
        guard viewWidth > 0, viewHeight > 0 else { return nil }
        var hit = StageHitTest(x: x, y: y, canvasWidth: width, canvasHeight: height,
                               viewWidth: viewWidth, viewHeight: viewHeight)
        // Buttons are appended in declaration order. Visit the most recent first.
        if !messagesHidden {
            for b in fix.buttons.reversed() where b.visible {
                if hit.consider(.button(b.id), frame: displayedFrame(b)) { return hit.target }
            }
        }
        if free.visible {
            for b in free.buttons.reversed() where b.visible {
                if hit.consider(.button(b.id), frame: displayedFrame(b)) { return hit.target }
            }
            for e in free.edits {
                if hit.consider(.edit(e.id), frame: e.rect) { return hit.target }
            }
            for c in free.clickables.reversed() {
                if hit.consider(.clickable(c.id), frame: c.rect) { return hit.target }
            }
            if !messagesHidden {
                for area in linkHitAreas {
                    guard let link = free.links.first(where: { $0.id == area.id }),
                          fore.messages.indices.contains(link.messageIndex),
                          fore.messages[link.messageIndex].visible else { continue }
                    if hit.consider(.link(area.id), frame: area.rect) { return hit.target }
                }
            }
        }
        return hit.target
    }
}
