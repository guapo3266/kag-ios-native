import KAGCore
import QuartzCore
import SwiftUI

/// Identifies the installed build in the KAG menu, the performance overlay and the Diesel log.
enum BuildInfo {
    static let label = "multi-motor-21"
}

/// Main-thread timing for the diagnostics overlay: per-category buckets (image decoding, text
/// rendering, audio, stage events) and a frame monitor that measures how long the main thread
/// was blocked. Used from the main thread only.
final class PerformanceMonitor {
    static let shared = PerformanceMonitor()

    struct Bucket {
        var count = 0
        var seconds = 0.0
    }

    private(set) var buckets: [String: Bucket] = [:]
    private(set) var startup: [(name: String, seconds: Double)] = []
    private(set) var resetTime = CACurrentMediaTime()
    private(set) var longestFrameGap = 0.0
    private(set) var blockedSeconds = 0.0
    private var lastFrame = 0.0

    func add(_ name: String, count: Int = 1, seconds: Double) {
        var bucket = buckets[name] ?? Bucket()
        bucket.count += count
        bucket.seconds += seconds
        buckets[name] = bucket
    }

    /// Records one-off startup steps (opening the PAK, starting the game); kept across resets.
    func addStartup(_ name: String, seconds: Double) {
        startup.append((name: name, seconds: seconds))
    }

    /// Called once per rendered frame; gaps longer than 50 ms count as a blocked main thread.
    func frame(at time: Double) {
        if lastFrame > 0 {
            let gap = time - lastFrame
            if gap > longestFrameGap {
                longestFrameGap = gap
            }
            if gap > 0.05 {
                blockedSeconds += gap
            }
        }
        lastFrame = time
    }

    /// Drops the previous frame timestamp so time spent in overlays or background is not counted as a stall.
    func pauseFrameClock() {
        lastFrame = 0
    }

    func reset() {
        buckets.removeAll()
        resetTime = CACurrentMediaTime()
        longestFrameGap = 0
        blockedSeconds = 0
        lastFrame = resetTime
    }

    func report(vm: PerformanceCounters) -> String {
        func s(_ seconds: Double) -> String {
            String(format: "%.2f s", seconds)
        }
        var lines: [String] = []
        lines.append("KAG Native · compilación \(BuildInfo.label)")
        lines.append("Desde el último toque: " + s(CACurrentMediaTime() - resetTime))
        lines.append("Hilo principal bloqueado: \(s(blockedSeconds)) · frame más largo \(s(longestFrameGap))")
        lines.append("Motor: \(s(vm.runSeconds)) (máx \(s(vm.longestRunSeconds))) · \(vm.tags) tags")
        lines.append("Actualizaciones de escena evitadas: \(vm.coalescedUpdates)")
        lines.append("JavaScript: \(s(vm.scriptSeconds)) · \(vm.scriptCalls) llamadas")
        lines.append("Escenarios nuevos: \(vm.scenarioLoads) · \(s(vm.scenarioSeconds))")
        let fixed = ["imágenes", "texto", "audio"]
        lines.append(fixed.map { name -> String in
            let bucket = buckets[name] ?? Bucket()
            return "\(name.capitalized): \(bucket.count) · \(s(bucket.seconds))"
        }.joined(separator: "   "))
        let events = buckets.filter { $0.key.hasPrefix("escena:") }.sorted { $0.value.seconds > $1.value.seconds }.prefix(5)
        if !events.isEmpty {
            lines.append("Escena: " + events.map { "\($0.key.dropFirst("escena:".count)) \($0.value.count) · \(s($0.value.seconds))" }.joined(separator: " | "))
        }
        if !startup.isEmpty {
            lines.append("Arranque: " + startup.map { "\($0.name) \(s($0.seconds))" }.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }
}

/// Semi-transparent overlay with the latest measurements (toggled from the game menu or with a
/// three-finger tap). It ignores touches so the game stays playable underneath.
struct PerformanceOverlayView: View {
    let session: GameSession

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            Text(session.performanceReport())
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundColor(.white)
                .multilineTextAlignment(.leading)
                .padding(8)
                .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}
