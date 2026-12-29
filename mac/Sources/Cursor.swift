// Sends the cursor separately from the video. A position is a few bytes and needs no capture,
// encoding or decoding, so the laptop can draw the cursor well before the matching video frame.
import AppKit
import CoreGraphics
import Foundation

/// Where the cursor is, 120 times a second.
final class CursorPosition {
    private let session: Session
    private let displayID: CGDirectDisplayID
    private let q = DispatchQueue(label: "sideglass.cursor", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    // Only touched on `q`.
    private var bounds = CGRect.zero
    private var ticks = 0
    private var last = Data()

    init(session: Session, displayID: CGDirectDisplayID) {
        self.session = session
        self.displayID = displayID
    }

    func start() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / 120, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.send() }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }

    private func send() {
        if ticks % 12 == 0 { bounds = CGDisplayBounds(displayID) }      // the arrangement can change
        ticks += 1
        guard bounds.width > 0, let at = CGEvent(source: nil)?.location else { return }
        let message = CursorPosition.encode(x: Double((at.x - bounds.minX) / bounds.width),
                                            y: Double((at.y - bounds.minY) / bounds.height))
        guard message != last else { return }
        last = message
        session.send(.cursor, message)
    }

    /// [on this screen?][x][y], where 0...65535 spans the screen.
    static func encode(x: Double, y: Double) -> Data {
        guard x >= 0, x < 1, y >= 0, y < 1 else { return Data([0, 0, 0, 0, 0]) }
        let a = UInt16(x * 65535), b = UInt16(y * 65535)
        return Data([1, UInt8(a >> 8), UInt8(a & 255), UInt8(b >> 8), UInt8(b & 255)])
    }
}

/// What the cursor looks like: arrow, text bar, hand and so on. Create and use it on the main thread, like the window.
final class CursorShape: NSObject {
    private let session: Session
    private let displayID: CGDirectDisplayID
    private var timer: Timer?
    private var lastPNG = Data()
    private var lastWidth = 0.0

    init(session: Session, displayID: CGDirectDisplayID) {
        self.session = session
        self.displayID = displayID
        super.init()
    }

    func start() {
        let t = Timer(timeInterval: 0.1, target: self, selector: #selector(check), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
        check()
    }
    func stop() { timer?.invalidate(); timer = nil }

    @objc private func check() {
        let screen = CGDisplayBounds(displayID)
        guard screen.width > 0, let at = CGEvent(source: nil)?.location, screen.contains(at) || lastPNG.isEmpty else { return }
        guard let image = current(screenWidth: Double(screen.width)), image.png != lastPNG || Double(screen.width) != lastWidth else { return }
        lastPNG = image.png
        lastWidth = Double(screen.width)
        session.send(.cursorImage, json: image)
    }

    /// Looked up by name because Apple has marked it as old. Without it the laptop shows an arrow.
    private func current(screenWidth: Double) -> CursorImage? {
        let name = NSSelectorFromString("currentSystemCursor")
        guard NSCursor.responds(to: name),
              let cursor = NSCursor.perform(name)?.takeUnretainedValue() as? NSCursor else { return nil }
        let size = cursor.image.size, hot = cursor.hotSpot
        guard size.width > 0, size.height > 0, size.width <= 512, size.height <= 512 else { return nil }
        var box = NSRect(x: 0, y: 0, width: size.width * 2, height: size.height * 2)       // the sharp version
        guard let picture = cursor.image.cgImage(forProposedRect: &box, context: nil, hints: nil),
              let png = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else { return nil }
        return CursorImage(png: png, width: Double(size.width) / screenWidth, height: Double(size.height) / screenWidth,
                           hotX: Double(hot.x) / screenWidth, hotY: Double(hot.y) / screenWidth)
    }
}
