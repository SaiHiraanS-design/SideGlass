// Keeps delay low. Only a few frames may be "on the way" at once; if the Wi-Fi slows down,
// older frames are skipped before they are encoded, so a queue can never build up.
import Foundation

struct Gate {
    let limit: Int
    private(set) var waiting: [UInt32: Double] = [:]
    private var nextID: UInt32 = 1
    private(set) var smoothed: Double = 0      // seconds, capture → shown on the laptop → confirmed
    private var recent: [Double] = []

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
        recent.append(now - t)
        smoothed = smoothed == 0 ? now - t : smoothed * 0.9 + (now - t) * 0.1
    }
    /// The average delay since the last call, or 0 if nothing was shown.
    mutating func takeRecent() -> Double {
        defer { recent.removeAll(keepingCapacity: true) }
        return recent.isEmpty ? 0 : recent.reduce(0, +) / Double(recent.count)
    }
    /// True when a frame has been unanswered for so long that the picture must be restarted.
    func isStuck(now: Double) -> Bool { waiting.values.contains { now - $0 > 1.5 } }
    mutating func clear() { waiting.removeAll() }
}

/// Chooses how much video to send. It aims to stay a little below what the Wi-Fi can carry:
/// a full pipe is what causes lag, so a waiting line of frames is treated as "send less".
struct BitratePilot {
    static let interval = 0.25          // seconds between calls to adjust
    let floor: Int, start: Int, ceiling: Int
    private(set) var current: Int
    private var best = 0.0              // the shortest delay seen lately = the delay of an empty pipe
    private var strikes = 0             // busy checks in a row
    private var calm = 0                // checks to wait before trying a higher bitrate
    private var limit: Int              // the last bitrate that was too much

    init(width: Int, height: Int, fps: Int) {
        let pixels = Double(width * height * fps) * (fps > 60 ? 0.7 : 1)
        ceiling = min(Int(pixels * 0.25), 70_000_000)
        start = min(Int(pixels * 0.12), ceiling)
        floor = Int(pixels * 0.05)      // below this a big screen can't stay sharp, so frames are skipped instead
        current = start
        limit = ceiling
    }

    /// `delay` is the average for the frames shown since the last call. Returns a bitrate only when it changes.
    mutating func adjust(delay: Double, sent: Int, skipped: Int) -> Int? {
        let old = current
        guard sent >= 4, delay > 0 else {
            // The screen is nearly still, so there is nothing to learn. Forget old trouble bit by bit.
            strikes = 0
            if current < start { current = min(start, current * 21 / 20) }
            return current == old ? nil : current
        }
        best = best == 0 ? delay : min(delay, best + 0.002)
        // One slow moment is normal: big pictures take longer and Wi-Fi hiccups. Two in a row is a full pipe.
        strikes = skipped * 5 > sent || delay > best + 0.025 ? strikes + 1 : 0
        if strikes >= 2 {
            strikes = 0
            limit = current
            current = max(floor, current * 3 / 4)
            calm = 6
        } else if calm > 0 {
            calm -= 1
        } else if strikes == 0 {
            // Climb quickly when far below the last trouble spot and gently near it.
            current = min(ceiling, current + (current < limit * 8 / 10 ? current / 10 : current / 40))
        }
        return current == old ? nil : current
    }
}

/// The text sizes to offer for a laptop screen, biggest text first. macOS draws at twice these numbers and the
/// picture is shrunk to the laptop's pixels. The first size on a high-resolution laptop needs no shrinking at
/// all, so it is the sharpest. The next ones are shrunk only a little, which keeps thin lines nearly even.
func screenSizes(width: Int, height: Int) -> [(width: Int, height: Int)] {
    let shrink = width >= 2400 ? [1.0, 1.125, 1.25] : [1.25, 1.5, 2.0]
    return shrink.map { r -> (width: Int, height: Int) in
        let w = Int((Double(width) * r / 4).rounded()) * 2
        return (w, Int((Double(w) * Double(height) / Double(width) / 2).rounded()) * 2)
    }
}
