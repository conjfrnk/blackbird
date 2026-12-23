import Foundation

/// Tells a blocked main thread from a stalled process. Confined to the watchdog thread.
///
/// The watchdog's own wake is the control: App Nap, heavy load or a sleeping display delay every
/// thread, so a wake that came late counts as one ping of silence, not as the whole gap.
struct HangDetector {
    private let threshold: Double
    private let pingInterval: Double
    private var lastWake: Double
    /// Silence before this is not held against main.
    private var countFrom: Double

    init(threshold: Double, pingInterval: Double, now: Double) {
        self.threshold = threshold
        self.pingInterval = pingInterval
        self.lastWake = now
        self.countFrom = now
    }

    /// Call once per wake. Non-nil when main alone has been silent for `threshold` or longer.
    mutating func stallAge(now: Double, lastHeartbeat: Double) -> Double? {
        let previousWake = lastWake
        lastWake = now
        var silence = now - max(lastHeartbeat, countFrom)
        if now - previousWake > pingInterval + max(pingInterval, 0.1) {
            let before = max(0, previousWake - max(lastHeartbeat, countFrom))
            silence = min(silence, before + pingInterval)
            countFrom = now - silence
        }
        return silence >= threshold ? silence : nil
    }
}
