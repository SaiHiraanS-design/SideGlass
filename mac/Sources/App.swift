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
    private let swap = NSButton()

    private var server: Server!
    private var pipeline: Pipeline?
    private var shape: CursorShape?
    private var viewer: SGViewer?           // the laptop's screen, when the Mac is the second screen
    private var viewed: Session?
    private var closeViewer: Timer?
    private var display: SGDisplay?
    private var displayKey = ""
    private var sizes: [(width: Int, height: Int)] = []
    private var oneSizeOnly = false     // the fallback when macOS won't switch sizes on a live screen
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
    /// 0 = large text (also the sharpest on a high-resolution laptop), 1 = medium, 2 = small.
    private var textSize: Int { min(max(store.integer(forKey: "textSize"), 0), 2) }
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
        let watching = self.watching
        server.onVideo = { s, key, id, data in
            guard let w = watching.value, w.session === s else { return }
            if !w.viewer.show(data, key: key) { s.send(.needKeyframe) }
            s.send(.shown, be32(id))
        }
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
    private let watching = Locked<(session: Session, viewer: SGViewer)?>(nil)
    private func setPipeline(_ p: Pipeline?) {
        pipeline = p
        shape?.stop()
        shape = nil
        live.value = p
    }

    private func connected(_ s: Session) {
        guard !s.isClosed else { return }
        if s.hello.isReverse { return startViewing(s) }
        stopViewing()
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
        sizes = screenSizes(width: h.width, height: h.height)
        let wanted = sizes[textSize]
        let key = "\(h.width)x\(h.height)@\(fps)" + (oneSizeOnly ? " \(wanted.width)" : "")
        if display == nil || displayKey != key {
            display = nil
            let offered = [wanted] + (oneSizeOnly ? [] : sizes.filter { $0.width != wanted.width })
            display = SGDisplay(name: "SideGlass (\(h.name))", widths: offered.map { NSNumber(value: $0.width) },
                                heights: offered.map { NSNumber(value: $0.height) }, fps: Int32(fps))
            displayKey = key
        }
        guard let d = display else {
            s.hangUp()
            return show(problem: "This version of macOS would not add an extra screen.")
        }
        extendIfMirrored(d.displayID)
        startResizing()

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

    /// The other direction: the Mac becomes the laptop's second screen.
    private func startViewing(_ s: Session) {
        pipeline?.stop()
        setPipeline(nil)
        display = nil
        problem = nil
        closeViewer?.invalidate()
        viewed = s
        let v = viewer ?? SGViewer(title: s.hello.name) { [weak self] in self?.viewerClosed() }
        viewer = v
        watching.value = (s, v)
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled], reason: "Showing the laptop's screen")
        }
        s.send(.welcome, json: Welcome(name: Host.current().localizedName ?? "Mac", width: s.hello.width, height: s.hello.height, fps: 60))
        refresh()
    }
    private func viewerClosed() {
        viewed?.send(.leave)
        viewer = nil
        watching.value = nil
        refresh()
    }
    @objc private func stopViewing() {
        closeViewer?.invalidate()
        watching.value = nil
        viewed = nil
        viewer?.dismiss()
        viewer = nil
        if pipeline == nil { endActivity() }
        refresh()
    }
    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }
    @objc private func swapDirection() {
        if let s = viewed ?? pipeline?.session { s.send(.swap) }
    }

    private func disconnected(_ s: Session) {
        if viewed === s {
            viewed = nil
            watching.value = nil
            // Leave the window up for a moment in case this is only a Wi-Fi blip.
            closeViewer?.invalidate()
            closeViewer = Timer.scheduledTimer(timeInterval: 4, target: self, selector: #selector(stopViewing), userInfo: nil, repeats: false)
            return refresh()
        }
        guard let p = pipeline, p.session === s else { return }
        p.stop()
        setPipeline(nil)
        endActivity()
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

    /// Asks macOS for the chosen text size, in its sharp version, and checks until it has taken effect.
    /// The screen itself stays connected, so windows keep their places.
    private func startResizing() {
        sharpenTries = 0
        sharpen?.invalidate()
        sharpen = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(resizeStep), userInfo: nil, repeats: true)
        resizeStep()
    }
    @objc private func resizeStep() {
        guard let id = display?.displayID, textSize < sizes.count else { sharpen?.invalidate(); return }
        let want = sizes[textSize].width
        if let now = CGDisplayCopyDisplayMode(id), now.width == want, now.pixelWidth == want * 2 {
            sharpen?.invalidate()
            return
        }
        sharpenTries += 1
        if sharpenTries > 12 {
            sharpen?.invalidate()
            if !oneSizeOnly {       // make a new screen that has nothing but this size
                oneSizeOnly = true
                server.disconnect()
            }
            return
        }
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let all = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
              let sharp = all.first(where: { $0.width == want && $0.pixelWidth == want * 2 }) else { return }
        if CGDisplaySetDisplayMode(id, sharp, nil) == .success { pipeline?.screenChanged() }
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

        size.addItems(withTitles: ["Text size: large (sharpest)", "Text size: medium", "Text size: small"])
        size.selectItem(at: textSize)
        size.target = self
        size.action = #selector(changeSize)

        swap.title = "Swap direction"
        swap.bezelStyle = .rounded
        swap.target = self
        swap.action = #selector(swapDirection)

        let buttons = NSStackView(views: [renew, swap, action])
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
        menu.addItem(withTitle: "Swap Direction", action: #selector(swapDirection), keyEquivalent: "s").target = self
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
        swap.isHidden = viewed == nil && pipeline == nil
        if let s = viewed {
            mode = .disconnect
            status.stringValue = "Showing \(s.hello.name)"
            detail.stringValue = "This Mac is the laptop's second screen. Press Command-S in SideGlass to swap."
            action.title = "Disconnect"
        } else if !CGPreflightScreenCaptureAccess() {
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
        store.set(size.indexOfSelectedItem, forKey: "textSize")
        guard pipeline != nil else { return }
        if oneSizeOnly { server.disconnect() } else { startResizing() }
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
