import Foundation

/// Cheap timing counters for the host's diagnostics overlay. The host resets them when the
/// player interacts, so the overlay shows what a single tap cost.
public struct PerformanceCounters: Equatable {
    /// Tags executed by the run loop (macro bodies included).
    public var tags = 0
    /// Redundant layer refreshes skipped within synchronous bursts.
    public var coalescedUpdates = 0
    /// Calls into JavaScriptCore (`[eval]`, `[iscript]`, `cond`, `&expr`, `[emb]`...) and the
    /// time spent inside them.
    public var scriptCalls = 0
    public var scriptSeconds = 0.0
    /// Time inside `run()`: tags, scripts and the renderer callbacks they trigger.
    public var runSeconds = 0.0
    public var longestRunSeconds = 0.0
    /// Scenario files parsed (and translated) for the first time, and the time it took.
    public var scenarioLoads = 0
    public var scenarioSeconds = 0.0

    public init() {}

    /// Monotonic clock in seconds.
    public static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }
}
