// The small window on the Mac: shows the code, the connection and one setting.
import AppKit
import CoreGraphics
import Foundation

@main struct Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = Controller()
        app.delegate = controller
        app.setActivationPolicy(.regular)
        withExtendedLifetime(controller) { app.run() }
    }
}

final class Controller: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private let status = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let codeLabel = NSTextField(labelWithString: "")
    private let address = NSTextField(labelWithString: "")
    private let speed = NSPopUpButton()
    private let size = NSPopUpButton()
    private let action = NSButton()

    private var server: Server!
    private var pipeline: Pipeline?
    private var shape: CursorShape?
    private var display: SGDisplay?
    private var displayKey = ""
    private var displayWidth = 0
    private var sharpen: Timer?
    private var sharpenTries = 0
    private var retire: Timer?
    private var activity: NSObjectProtocol?
    private var problem: String?
    private let store = UserDefaults.standard

    private var code: String {
        if let c = store.string(forKey: "code") { return c }
        let c = Wire.newCode()
        store.set(c, forKey: "code")
        return c
    }
    private var deviceID: String {
        if let c = store.string(forKey: "id") { return c }
        let c = UUID().uuidString
        store.set(c, forKey: "id")
        return c
    }
    /// How wide the extra screen is in points. Fewer points means bigger text and buttons.
    private static let widths = [1280, 1440, 1680, 1920]
    private var points: Int {
        let w = store.integer(forKey: "points")
        return Controller.widths.contains(w) ? w : 1440
    }
    private var fps: Int { store.integer(forKey: "fps") == 120 ? 120 : 60 }

    // MARK: launch

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        buildWindow()
        let cache = Locked(code)
        codeBox = cache
        server = Server(name: Host.current().localizedName ?? "Mac", deviceID: deviceID)
        server.code = { cache.value }
        server.onConnect = { [weak self] s in DispatchQueue.main.async { self?.connected(s) } }
        server.onDisconnect = { [weak self] s in DispatchQueue.main.async { self?.disconnected(s) } }
        server.onWrongCode = { [weak self] in DispatchQueue.main.async { self?.show(problem: "Someone tried to connect with a wrong code.") } }
        let live = self.live
        server.onAck = { s, id in if let p = live.value, p.session === s { p.acknowledged(id) } }
        server.onNeedKeyframe = { s in if let p = live.value, p.session === s { p.restartPicture() } }
        do { try server.start() } catch { problem = error.localizedDescription }
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        refresh()
        // Permission and network can change while the window is open.
        Timer.scheduledTimer(timeInterval: 2, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
    }
    private var codeBox: Locked<String>!

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: connection

    // Acks arrive on a network thread, so that thread finds the active pipeline in a locked box.
    private let live = Locked<Pipeline?>(nil)
    private func setPipeline(_ p: Pipeline?) {
        pipeline = p
        shape?.stop()
        shape = nil
        live.value = p
    }

    private func connected(_ s: Session) {
        guard !s.isClosed else { return }
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            s.hangUp()
            return refresh()
        }
        pipeline?.stop()
        setPipeline(nil)
        problem = nil
        retire?.invalidate()

        let h = s.hello
        let wide = min(points, h.width) / 2 * 2, high = wide * h.height / h.width / 2 * 2
        let key = "\(wide)x\(high)@\(fps)"
        if display == nil || displayKey != key {
            display = nil
            display = SGDisplay(name: "SideGlass (\(h.name))", width: Int32(wide), height: Int32(high), fps: Int32(fps))
            displayKey = key
            displayWidth = wide
            sharpenTries = 0
            sharpen?.invalidate()
            sharpen = Timer.scheduledTimer(timeInterval: 0.3, target: self, selector: #selector(useSharpMode), userInfo: nil, repeats: true)
        }
        guard let d = display else {
            s.hangUp()
            return show(problem: "This version of macOS would not add an extra screen.")
        }
        extendIfMirrored(d.displayID)
        useSharpMode()

        let p = Pipeline(session: s, displayID: d.displayID, fps: fps)
        p.onStats = { [weak self] st in DispatchQueue.main.async { self?.showStats(st, for: s) } }
        p.onFailure = { [weak self] m in DispatchQueue.main.async { self?.show(problem: m) } }
        setPipeline(p)
        if h.drawsCursor == true {
            shape = CursorShape(session: s, displayID: d.displayID)
            shape?.start()
        }
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Showing the second screen")
        }
        Task {
            do { try await p.start() } catch {
                s.hangUp()
                DispatchQueue.main.async { self.show(problem: error.localizedDescription) }
            }
        }
        refresh()
    }

    private func disconnected(_ s: Session) {
        guard let p = pipeline, p.session === s else { return }
        p.stop()
        setPipeline(nil)
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        // Keep the screen for a few seconds so a Wi-Fi blip doesn't shuffle every window.
        retire?.invalidate()
        retire = Timer.scheduledTimer(timeInterval: 10, target: self, selector: #selector(removeScreen), userInfo: nil, repeats: false)
        refresh()
    }
    @objc private func removeScreen() {
        guard pipeline == nil else { return }
        display = nil
        refresh()
    }

    /// Makes sure macOS picked the sharp version of the size, not the blurry one with half the pixels.
    /// A new screen can take a moment to list its versions, so this is tried a few times.
    @objc private func useSharpMode() {
        sharpenTries += 1
        guard let id = display?.displayID, sharpenTries <= 10 else { sharpen?.invalidate(); return }
        let want = displayWidth
        if let now = CGDisplayCopyDisplayMode(id), now.width == want, now.pixelWidth == want * 2 { return }
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let all = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
              let sharp = all.first(where: { $0.width == want && $0.pixelWidth == want * 2 }) else { return }
        CGDisplaySetDisplayMode(id, sharp, nil)
    }

    /// macOS sometimes starts a new screen as a copy of the main one.
    private func extendIfMirrored(_ id: CGDirectDisplayID) {
        guard CGDisplayIsInMirrorSet(id) != 0 else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    // MARK: window

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 366),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "SideGlass"
        window.isReleasedWhenClosed = false

        status.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        detail.textColor = .secondaryLabelColor
        detail.preferredMaxLayoutWidth = 352
        codeLabel.font = NSFont.monospacedSystemFont(ofSize: 28, weight: .medium)
        codeLabel.isSelectable = true
        address.textColor = .secondaryLabelColor
        address.isSelectable = true

        let caption = NSTextField(labelWithString: "Code for the Windows laptop (typed once)")
        caption.textColor = .secondaryLabelColor
        let renew = NSButton(title: "New code", target: self, action: #selector(newCode))
        renew.bezelStyle = .rounded
        action.bezelStyle = .rounded
        action.target = self
        action.action = #selector(act)

        speed.addItems(withTitles: ["60 frames per second", "120 frames per second (warmer, faster)"])
        speed.selectItem(at: fps == 120 ? 1 : 0)
        speed.target = self
        speed.action = #selector(changeSpeed)

        size.addItems(withTitles: ["Text size: largest", "Text size: large", "Text size: medium", "Text size: small"])
        size.selectItem(at: Controller.widths.firstIndex(of: points) ?? 1)
        size.target = self
        size.action = #selector(changeSize)

        let buttons = NSStackView(views: [renew, action])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [status, detail, caption, codeLabel, address, size, speed, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(22, after: detail)
        stack.setCustomSpacing(22, after: address)
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        window.contentView = stack
        window.setContentSize(NSSize(width: 400, height: 366))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func buildMenu() {
        let bar = NSMenu(), item = NSMenuItem(), menu = NSMenu()
        menu.addItem(withTitle: "Hide SideGlass", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(withTitle: "Quit SideGlass", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = menu
        bar.addItem(item)
        NSApplication.shared.mainMenu = bar
    }

    private enum Mode { case permission, disconnect, none }
    private var mode = Mode.none

    @objc private func refresh() {
        codeLabel.stringValue = Wire.pretty(code)
        let ips = localAddresses()
        address.stringValue = ips.isEmpty ? "Not on a network" : "This Mac's address: " + ips.joined(separator: " or ")
        if !CGPreflightScreenCaptureAccess() {
            mode = .permission
            status.stringValue = "Needs permission"
            detail.stringValue = "Turn on SideGlass under Screen & System Audio Recording, then quit and open it again."
            action.title = "Open Settings"
        } else if let p = pipeline {
            mode = .disconnect
            status.stringValue = "Connected to \(p.session.hello.name)"
            if detail.stringValue.isEmpty || !detail.stringValue.contains("ms") { detail.stringValue = "Starting the picture…" }
            action.title = "Disconnect"
        } else {
            mode = .none
            status.stringValue = problem == nil ? "Ready" : "Something went wrong"
            detail.stringValue = problem ?? "Open SideGlass on the Windows laptop. Both must be on the same Wi-Fi."
        }
        action.isHidden = mode == .none
    }
    private func show(problem p: String) { problem = p; refresh() }

    private func showStats(_ s: Stats, for session: Session) {
        guard let p = pipeline, p.session === session else { return }
        detail.stringValue = "\(s.ms) ms delay, \(s.mbps) Mbps. Drag windows off the edge of this screen to move them across."
    }

    @objc private func act() {
        switch mode {
        case .permission:
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(u)
            }
        case .disconnect: server.disconnect()
        case .none: break
        }
    }
    @objc private func newCode() {
        let c = Wire.newCode()
        store.set(c, forKey: "code")
        codeBox.value = c
        problem = nil
        server.disconnect()         // the old code must stop working at once
        refresh()
    }
    @objc private func changeSize() {
        store.set(Controller.widths[min(max(size.indexOfSelectedItem, 0), 3)], forKey: "points")
        server.disconnect()         // the laptop reconnects by itself with the new size
    }
    @objc private func changeSpeed() {
        store.set(speed.indexOfSelectedItem == 1 ? 120 : 60, forKey: "fps")
        server.disconnect()         // the laptop reconnects by itself with the new speed
    }

    private func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [String] = []
        var p = list
        while let i = p {
            defer { p = i.pointee.ifa_next }
            guard let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  String(cString: i.pointee.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                found.append(String(cString: host))
            }
        }
        return found
    }
}

/// A value that several threads may read and change.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ x: T) { v = x }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
