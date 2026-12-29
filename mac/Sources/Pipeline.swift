// Extra screen → capture → encoder → laptop, for one connected laptop.
import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit

final class Pipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    var onStats: (Stats) -> Void = { _ in }
    var onFailure: (String) -> Void = { _ in }

    let session: Session
    private let displayID: CGDirectDisplayID
    private let fps: Int
    private let q = DispatchQueue(label: "sideglass.video", qos: .userInteractive)
    private var stream: SCStream?
    private var ticker: DispatchSourceTimer?

    // Everything below is only touched on `q`.
    private var encoder: Encoder?
    private var gate: Gate
    private var pilot: BitratePilot
    private var latest: CVPixelBuffer?
    private var fresh = false           // `latest` has not been sent yet
    private var wantKey = true
    private var polish = 0              // extra passes sent since the screen stopped moving
    private var lastEncode = 0.0
    private var lastSecond = 0.0
    private var lastAdjust = 0.0
    private var sent = 0, skipped = 0   // since lastAdjust
    private var cursor: CursorPosition?
    private var stopped = false

    private static let polishPasses = 8

    init(session: Session, displayID: CGDirectDisplayID, fps: Int) {
        self.session = session
        self.displayID = displayID
        self.fps = fps
        gate = Gate(limit: fps > 60 ? 5 : 3)
        pilot = BitratePilot(width: session.hello.width, height: session.hello.height, fps: fps)
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func start() async throws {
        let w = session.hello.width, h = session.hello.height
        let made = try Encoder(width: w, height: h, fps: fps, bitrate: pilot.current)

        // A new screen takes a moment to show up in the capture list.
        var found: SCDisplay?
        for _ in 0..<40 where found == nil {
            let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            found = all.displays.first { $0.displayID == displayID }
            if found == nil { try await Task.sleep(nanoseconds: 150_000_000) }
        }
        guard let display = found else { throw Problem("macOS added the screen but would not let SideGlass see it.") }

        let c = SCStreamConfiguration()
        c.width = w
        c.height = h
        c.scalesToFit = true
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps * 2))  // never hold a frame back
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorSpaceName = CGColorSpace.sRGB
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.queueDepth = 5
        let laptopDrawsCursor = session.hello.drawsCursor ?? false
        c.showsCursor = !laptopDrawsCursor
        let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)

        let cancelled: Bool = q.sync {
            if stopped { return true }
            encoder = made
            stream = s
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now() + 0.05, repeating: 0.05)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            ticker = t
            if laptopDrawsCursor {
                cursor = CursorPosition(session: session, displayID: displayID)
                cursor?.start()
            }
            return false
        }
        if cancelled { return }
        session.send(.welcome, json: Welcome(name: Host.current().localizedName ?? "Mac", width: w, height: h, fps: fps))
        try await s.startCapture()
        // The laptop can vanish while capture is still starting.
        if q.sync(execute: { stopped }) { try? await s.stopCapture() }
    }

    func stop() {
        q.async { [self] in
            stopped = true
            ticker?.cancel(); ticker = nil
            cursor?.stop(); cursor = nil
            encoder = nil
            latest = nil
            let s = stream
            stream = nil
            s?.stopCapture { _ in }
        }
    }

    func acknowledged(_ id: UInt32) { q.async { [self] in gate.shown(id, now: now); pump() } }
    func restartPicture() { q.async { [self] in gate.clear(); wantKey = true; fresh = latest != nil; pump() } }

    // MARK: on q

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped, let picture = CMSampleBufferGetImageBuffer(sample) else { return }
        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        guard let raw = info?.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        if fresh { skipped += 1 }       // the previous picture never got its turn
        latest = picture
        fresh = true
        polish = 0
        pump()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onFailure("Screen capture stopped: \(error.localizedDescription)")
        session.hangUp()
    }

    private func pump() {
        guard fresh, gate.hasRoom else { return }
        fresh = false
        sent += 1
        encodeLatest()
    }

    private func encodeLatest() {
        guard let picture = latest, let encoder = encoder else { return }
        let id = gate.begin(now: now)
        let key = wantKey
        wantKey = false
        lastEncode = now
        encoder.encode(picture, forceKey: key) { [weak self] result in
            guard let self = self else { return }
            if let r = result {
                self.session.sendVideo(id: id, key: r.key, annexB: r.data)
            } else {
                self.q.async {
                    self.gate.dropped(id)
                    if key { self.wantKey = true; self.fresh = self.latest != nil }
                }
            }
        }
    }

    private func tick() {
        let t = now
        if gate.isStuck(now: t) { gate.clear(); wantKey = true; fresh = latest != nil }
        pump()
        // When the screen goes still, send the same picture a few more times so text becomes crisp.
        if !fresh, gate.waiting.isEmpty, polish < Pipeline.polishPasses, t - lastEncode > 0.045 {
            polish += 1
            encodeLatest()
        }
        if t - lastAdjust >= BitratePilot.interval {
            lastAdjust = t
            if let b = pilot.adjust(delay: gate.takeRecent(), sent: sent, skipped: skipped) { encoder?.setBitrate(b) }
            sent = 0
            skipped = 0
        }
        if t - lastSecond >= 1 {
            let mbps = Double(session.takeByteCount() * 8) / 1e6 / (t - lastSecond)
            lastSecond = t
            let s = Stats(ms: Int(gate.smoothed * 1000), mbps: (mbps * 10).rounded() / 10)
            session.send(.stats, json: s)
            onStats(s)
        }
    }
}
