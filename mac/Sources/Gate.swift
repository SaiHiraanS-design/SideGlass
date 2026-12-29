// Keeps delay low. Only a few frames may be "on the way" at once; if the Wi-Fi slows down,
// older frames are skipped before they are encoded, so a queue can never build up.
import Foundation

struct Gate {
    let limit: Int
    private(set) var waiting: [UInt32: Double] = [:]
    private var nextID: UInt32 = 1
    private(set) var smoothed: Double = 0      // seconds, capture → shown on the laptop → confirmed

    init(limit: Int) { self.limit = limit }

    var hasRoom: Bool { waiting.count < limit }

    mutating func begin(now: Double) -> UInt32 {
        let id = nextID
        nextID &+= 1
        waiting[id] = now
        return id
    }
    mutating func dropped(_ id: UInt32) { waiting[id] = nil }
    mutating func shown(_ id: UInt32, now: Double) {
        guard let t = waiting.removeValue(forKey: id) else { return }
        smoothed = smoothed == 0 ? now - t : smoothed * 0.9 + (now - t) * 0.1
    }
    /// True when a frame has been unanswered for so long that the picture must be restarted.
    func isStuck(now: Double) -> Bool { waiting.values.contains { now - $0 > 1.5 } }
    mutating func clear() { waiting.removeAll() }
}

/// Lowers quality when the network is struggling and raises it again when it recovers.
struct BitratePilot {
    let floor: Int, ceiling: Int
    private(set) var current: Int
    init(width: Int, height: Int, fps: Int) {
        let ideal = Double(width * height * fps) * (fps > 60 ? 0.16 : 0.22)
        ceiling = min(Int(ideal), 60_000_000)
        floor = min(4_000_000, ceiling)
        current = min(20_000_000, ceiling)
    }
    /// Call about once a second. Returns a new bitrate only when it should change.
    mutating func adjust(delay: Double) -> Int? {
        let old = current
        if delay > 0.070 { current = max(floor, current * 7 / 10) }
        else if delay > 0, delay < 0.045 { current = min(ceiling, current * 11 / 10) }
        return current == old ? nil : current
    }
}
