// Waits for the Windows laptop, checks its code, then carries messages both ways.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
private let streamType = SOCK_STREAM
private let datagramType = SOCK_DGRAM
private let tcpProto = IPPROTO_TCP
#else
import Glibc
private let streamType = Int32(SOCK_STREAM.rawValue)
private let datagramType = Int32(SOCK_DGRAM.rawValue)
private let tcpProto = Int32(IPPROTO_TCP)
#endif

private func option(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) {
    var v = value
    _ = setsockopt(fd, level, name, &v, socklen_t(MemoryLayout<Int32>.size))
}
private func timeout(_ fd: Int32, _ name: Int32, seconds: Int) {
    var t = timeval()
    t.tv_sec = seconds
    _ = setsockopt(fd, SOL_SOCKET, name, &t, socklen_t(MemoryLayout<timeval>.size))
}
private func boundSocket(_ type: Int32, port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, type, 0)
    guard fd >= 0 else { throw ServerError.cannotOpen(port) }
    option(fd, SOL_SOCKET, SO_REUSEADDR, 1)
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    a.sin_addr.s_addr = 0
    let ok = withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard ok == 0 else { close(fd); throw ServerError.cannotOpen(port) }
    return fd
}

enum ServerError: LocalizedError {
    case cannotOpen(UInt16)
    var errorDescription: String? {
        switch self {
        case .cannotOpen(let p): return "Port \(p) is already in use. Is SideGlass open twice?"
        }
    }
}

final class Session {
    let hello: Hello
    private let fd: Int32
    private var out: Seal
    private let sender = DispatchQueue(label: "sideglass.send", qos: .userInteractive)
    private let lock = NSLock()
    private var closed = false
    private var bytes = 0

    fileprivate init(fd: Int32, out: Seal, hello: Hello) { self.fd = fd; self.out = out; self.hello = hello }

    func send(_ type: Wire.FromMac, _ payload: Data = Data()) {
        sender.async { [self] in
            guard !isClosed else { return }
            var plain = Data(capacity: payload.count + 1)
            plain.append(type.rawValue)
            plain.append(payload)
            guard let body = try? out.lock(plain) else { return hangUp() }
            if !writeAll(fd, be32(UInt32(body.count)) + body) { hangUp() }
            lock.lock(); bytes += body.count; lock.unlock()
        }
    }
    func send<T: Encodable>(_ type: Wire.FromMac, json: T) {
        if let d = try? JSONEncoder().encode(json) { send(type, d) }
    }
    func sendVideo(id: UInt32, key: Bool, annexB: Data) {
        var d = Data(capacity: annexB.count + 5)
        d.append(key ? 1 : 0)
        d.append(be32(id))
        d.append(annexB)
        send(.video, d)
    }
    func takeByteCount() -> Int { lock.lock(); defer { bytes = 0; lock.unlock() }; return bytes }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    /// Wakes the reading thread, which then does the clean-up.
    func hangUp() {
        lock.lock(); defer { lock.unlock() }
        if !closed { closed = true; _ = shutdown(fd, Int32(SHUT_RDWR)) }
    }
    fileprivate func finish() {
        hangUp()
        sender.sync {}          // let a half-finished send end before the number is reused
        close(fd)
    }
}

private func writeAll(_ fd: Int32, _ d: Data) -> Bool {
    d.withUnsafeBytes { p in
        var at = 0
        while at < p.count {
            let n = write(fd, p.baseAddress! + at, p.count - at)
            if n > 0 { at += n } else if n < 0 && errno == EINTR { continue } else { return false }
        }
        return true
    }
}
private func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
    var d = Data(count: count)
    try d.withUnsafeMutableBytes { p in
        var at = 0
        while at < count {
            let n = read(fd, p.baseAddress! + at, count - at)
            if n > 0 { at += n } else if n < 0 && errno == EINTR { continue } else { throw WireError.closed }
        }
    }
    return d
}
private func readRecord(_ fd: Int32, _ seal: inout Seal, limit: Int = 65536) throws -> Data {
    let n = Int(readBE32(try readExactly(fd, 4)))
    guard n >= 17, n <= limit else { throw WireError.bad }
    return try seal.unlock(try readExactly(fd, n))
}

/// The callbacks arrive on background threads.
final class Server {
    var code: () -> String = { "" }
    var onConnect: (Session) -> Void = { _ in }
    var onAck: (Session, UInt32) -> Void = { _, _ in }
    var onNeedKeyframe: (Session) -> Void = { _ in }
    var onVideo: (Session, _ key: Bool, _ id: UInt32, Data) -> Void = { _, _, _, _ in }
    var onDisconnect: (Session) -> Void = { _ in }
    var onWrongCode: () -> Void = {}

    private let name: String, deviceID: String, port: UInt16
    private let lock = NSLock()
    private var current: Session?
    private var greeting = 0

    init(name: String, deviceID: String, port: UInt16 = Wire.port) {
        self.name = name; self.deviceID = deviceID; self.port = port
    }

    func start() throws {
        signal(SIGPIPE, SIG_IGN)
        let tcp = try boundSocket(streamType, port: port)
        guard listen(tcp, 8) == 0 else { throw ServerError.cannotOpen(port) }
        let udp = try boundSocket(datagramType, port: port)
        thread("sideglass.accept") { [self] in acceptLoop(tcp) }
        thread("sideglass.discover") { [self] in discoverLoop(udp) }
    }

    func disconnect() { lock.lock(); let s = current; lock.unlock(); s?.hangUp() }

    private func thread(_ name: String, _ work: @escaping () -> Void) {
        let t = Thread(block: work)
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Answers "is there a Mac here?" so nobody has to type an address.
    private func discoverLoop(_ fd: Int32) {
        let question = Data("SIDEGLASS?1".utf8)
        let answer = Data("SIDEGLASS!1\n\(deviceID)\n\(name.replacingOccurrences(of: "\n", with: " "))\n\(port)".utf8)
        var buf = [UInt8](repeating: 0, count: 256)
        while true {
            var from = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
                    let n = recvfrom(fd, &buf, buf.count, 0, addr, &len)
                    if n < 0 { usleep(200_000) }
                    if n > 0, Data(buf[0..<n]) == question {
                        _ = answer.withUnsafeBytes { sendto(fd, $0.baseAddress!, $0.count, 0, addr, len) }
                    }
                }
            }
        }
    }

    private func acceptLoop(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { usleep(100_000); continue }
            lock.lock()
            let busy = greeting >= 4
            if !busy { greeting += 1 }
            lock.unlock()
            if busy { close(fd); continue }
            thread("sideglass.session") { [self] in serve(fd) }
        }
    }
    private func greeted() { lock.lock(); greeting -= 1; lock.unlock() }

    private func serve(_ fd: Int32) {
        option(fd, tcpProto, TCP_NODELAY, 1)
        timeout(fd, SO_RCVTIMEO, seconds: 5)
        timeout(fd, SO_SNDTIMEO, seconds: 5)
        #if canImport(Darwin)
        option(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
        option(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_RV)   // Wi-Fi treats this as live video
        #endif

        var incoming: Seal, session: Session
        do {
            let head = try readExactly(fd, 36)
            guard head.prefix(4) == Wire.magic else { throw WireError.closed }
            let key = Curve25519.KeyAgreement.PrivateKey()
            let (a, b) = try sessionKeys(mine: key, theirs: Data(head.suffix(32)), code: code())
            incoming = a
            guard writeAll(fd, Wire.magic + key.publicKey.rawRepresentation) else { throw WireError.closed }
            let first: Data
            do { first = try readRecord(fd, &incoming) } catch WireError.closed { throw WireError.closed } catch {
                onWrongCode()
                _ = writeAll(fd, be32(0))      // an empty message means "that code is wrong"
                sleep(1)                       // slows down anyone guessing
                throw error
            }
            guard first.first == Wire.FromLaptop.hello.rawValue,
                  let hello = try? JSONDecoder().decode(Hello.self, from: Data(first.dropFirst())), hello.isSane
            else { throw WireError.bad }
            session = Session(fd: fd, out: b, hello: hello)
        } catch {
            close(fd)
            greeted()
            return
        }
        greeted()

        lock.lock(); let old = current; current = session; lock.unlock()
        old?.hangUp()
        session.send(.ping)                    // proves to the laptop that its code was right
        onConnect(session)

        let limit = session.hello.isReverse ? Wire.maxRecord : 65536     // otherwise the laptop only sends small messages
        while !session.isClosed, let m = try? readRecord(fd, &incoming, limit: limit), let type = m.first.flatMap(Wire.FromLaptop.init) {
            switch type {
            case .ack where m.count >= 5: onAck(session, readBE32(Data(m.dropFirst())))
            case .needKeyframe: onNeedKeyframe(session)
            case .ping: session.send(.ping)
            case .video where m.count > 6:
                onVideo(session, m[m.startIndex + 1] == 1, readBE32(Data(m.dropFirst(2))), Data(m.dropFirst(6)))
            default: break
            }
        }
        session.finish()
        lock.lock(); if current === session { current = nil }; lock.unlock()
        onDisconnect(session)
    }
}
