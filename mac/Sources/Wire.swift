// The language the Mac and the Windows laptop speak: pairing code, encryption, message types.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum Wire {
    static let port: UInt16 = 47800
    static let magic = Data("SGL1".utf8)
    static let maxRecord = 16 << 20

    /// swap to leave are only for showing the laptop's screen on the Mac.
    enum FromMac: UInt8 { case welcome = 1, video = 2, ping = 3, stats = 4, cursor = 5, cursorImage = 6, swap = 7, shown = 8, needKeyframe = 9, leave = 10 }
    enum FromLaptop: UInt8 { case hello = 10, ack = 11, needKeyframe = 12, ping = 13, video = 14 }

    static let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")

    /// 12 characters is about 59 bits: too many to guess, short enough to type once.
    static func newCode() -> String {
        String((0..<12).map { _ in alphabet.randomElement()! })
    }

    static func pretty(_ code: String) -> String {
        let c = Array(code)
        return stride(from: 0, to: c.count, by: 4)
            .map { String(c[$0..<min($0 + 4, c.count)]) }.joined(separator: "-")
    }
}

struct Hello: Codable {
    var name: String
    var width: Int
    var height: Int
    var mode: String?           // "reverse" = the laptop sends its own screen to the Mac
    var drawsCursor: Bool?      // missing from the first version, which expects the cursor in the video

    var isReverse: Bool { mode == "reverse" }

    /// Video encoders need even sizes, and a broken value must not reach the display system.
    var isSane: Bool {
        (640...5120).contains(width) && (480...3200).contains(height) && width % 2 == 0 && height % 2 == 0
    }
}

struct Welcome: Codable { var name: String; var width: Int; var height: Int; var fps: Int }
/// Sizes are fractions of the screen's width, so they fit any resolution.
struct CursorImage: Codable { var png: Data; var width: Double; var height: Double; var hotX: Double; var hotY: Double }
struct Stats: Codable { var ms: Int; var mbps: Double }

func be32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
func readBE32(_ d: Data) -> UInt32 { d.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }

/// One direction of an encrypted connection. Each message uses the next nonce, so nothing can be replayed.
struct Seal {
    private let key: SymmetricKey
    private var counter: UInt64 = 0
    init(key: Data) { self.key = SymmetricKey(data: key) }

    private mutating func nextNonce() throws -> AES.GCM.Nonce {
        var n = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { n.append(contentsOf: $0) }
        counter += 1
        return try AES.GCM.Nonce(data: n)
    }
    mutating func lock(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: try nextNonce())
        return box.ciphertext + box.tag
    }
    mutating func unlock(_ body: Data) throws -> Data {
        guard body.count >= 16 else { throw WireError.bad }
        let box = try AES.GCM.SealedBox(nonce: try nextNonce(), ciphertext: body.dropLast(16), tag: body.suffix(16))
        return try AES.GCM.open(box, using: key)
    }
}

enum WireError: Error { case bad, closed }

/// Returns (laptop→Mac, Mac→laptop) keys. The code is mixed in, so without it nothing decrypts.
func sessionKeys(mine: Curve25519.KeyAgreement.PrivateKey, theirs: Data, code: String) throws -> (Seal, Seal) {
    let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs)
    let shared = try mine.sharedSecretFromKeyAgreement(with: pub)
    let info = Data("sideglass-v1".utf8) + theirs + mine.publicKey.rawRepresentation
    let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(code.utf8), sharedInfo: info, outputByteCount: 64)
    let raw = key.withUnsafeBytes { Data($0) }
    return (Seal(key: Data(raw.prefix(32))), Seal(key: Data(raw.suffix(32))))
}
