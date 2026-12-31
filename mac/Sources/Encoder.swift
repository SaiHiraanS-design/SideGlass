// Turns screen pictures into H.264 video with the Mac's hardware encoder, tuned for speed.
import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

final class Encoder {
    private let session: VTCompressionSession

    init(width: Int, height: Int, fps: Int, bitrate: Int) throws {
        func make(lowLatency: Bool) -> VTCompressionSession? {
            var s: VTCompressionSession?
            let spec = lowLatency
                ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true] as CFDictionary : nil
            let err = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            return err == noErr ? s : nil
        }
        // Older Intel Macs lack the low-latency mode; the ordinary real-time encoder still works.
        guard let s = make(lowLatency: true) ?? make(lowLatency: false) else {
            throw Problem("This Mac's video encoder could not be started.")
        }
        session = s
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        // Full pictures are big and cause hitches, so they are only sent when asked for.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000 as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        // The worst quality ever allowed (1 = perfect, 51 = mush). Without this, a sudden change such as a new
        // window is squeezed until text is unreadable. With it, the encoder skips a frame instead.
        set(kVTCompressionPropertyKey_MaxAllowedFrameQP, 30 as CFNumber)
        setBitrate(bitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }
    deinit { VTCompressionSessionInvalidate(session) }

    private func set(_ key: CFString, _ value: CFTypeRef) { _ = VTSessionSetProperty(session, key: key, value: value) }
    func setBitrate(_ bps: Int) { set(kVTCompressionPropertyKey_AverageBitRate, bps as CFNumber) }

    /// `done` gets nil when the encoder skipped the frame.
    func encode(_ picture: CVPixelBuffer, forceKey: Bool, done: @escaping ((key: Bool, data: Data)?) -> Void) {
        let options = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary : nil
        let err = VTCompressionSessionEncodeFrame(
            session, imageBuffer: picture,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), duration: CMTime.invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { status, _, sample in
            guard status == noErr, let sample = sample else { return done(nil) }
            done(Encoder.annexB(sample))
        }
        if err != noErr { done(nil) }
    }

    /// Apple stores each piece as [length][bytes]; the browser wants [00 00 00 01][bytes].
    private static func annexB(_ sample: CMSampleBuffer) -> (key: Bool, data: Data)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let size = CMBlockBufferGetDataLength(block)
        guard size > 4 else { return nil }
        var raw = [UInt8](repeating: 0, count: size)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: &raw) == noErr else { return nil }

        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
        let key = !((info?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool) ?? false)

        var out = Data(capacity: size + 128)
        let start: [UInt8] = [0, 0, 0, 1]
        if key, let format = CMSampleBufferGetFormatDescription(sample) {
            for i in 0..<2 {        // 0 = SPS, 1 = PPS: the settings a decoder needs before it can begin
                var p: UnsafePointer<UInt8>?
                var n = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = p else { return nil }
                out.append(contentsOf: start)
                out.append(p, count: n)
            }
        }
        var at = 0
        while at + 4 <= size {
            let n = Int(raw[at]) << 24 | Int(raw[at + 1]) << 16 | Int(raw[at + 2]) << 8 | Int(raw[at + 3])
            at += 4
            guard n > 0, at + n <= size else { return nil }
            out.append(contentsOf: start)
            out.append(contentsOf: raw[at..<at + n])
            at += n
        }
        return (key, out)
    }
}

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}
