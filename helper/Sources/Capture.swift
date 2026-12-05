import Foundation
@preconcurrency import ScreenCaptureKit
import CoreMedia
import VideoToolbox
import ImageIO
import UniformTypeIdentifiers

struct CaptureConfig: Equatable {
    var displayID: CGDirectDisplayID
    var width: Int
    var height: Int
    var fps: Int
    var bitrate: Int
    var h264: Bool
    var jpeg: Bool
}

/// Hardware H.264 encoder. Output is AVCC, ready for WebCodecs with the avcC bytes as its description.
final class H264Encoder {
    private var session: VTCompressionSession?
    private var lastAvcC: Data?
    var onConfig: ((String, Data) -> Void)?
    var onFrame: ((Data, Bool) -> Void)?

    init?(width: Int, height: Int, fps: Int, bitrate: Int) {
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { log("encoder create failed: \(st)"); return nil }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 7200 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 240 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    func encode(_ pb: CVPixelBuffer, pts: CMTime, forceKey: Bool) {
        guard let session else { return }
        let props: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard status == noErr, let sb, let self else { return }
            self.handle(sb)
        }
    }

    private func handle(_ sb: CMSampleBuffer) {
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = arr.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        if isKey, let fmt = CMSampleBufferGetFormatDescription(sb), let avcc = H264Encoder.avcC(fmt), avcc != lastAvcC {
            lastAvcC = avcc
            let codec = avcc.count >= 4 ? String(format: "avc1.%02x%02x%02x", avcc[1], avcc[2], avcc[3]) : "avc1.640028"
            onConfig?(codec, avcc)
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        let len = CMBlockBufferGetDataLength(bb)
        guard len > 0 else { return }
        var data = Data(count: len)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            return CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: base) == noErr
        }
        if ok { onFrame?(data, isKey) }
    }

    private static func avcC(_ fmt: CMFormatDescription) -> Data? {
        if let atoms = CMFormatDescriptionGetExtension(fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let avcc = atoms["avcC"] as? Data {
            return avcc
        }
        // Fall back to building it from the parameter sets.
        var sps: UnsafePointer<UInt8>?, pps: UnsafePointer<UInt8>?
        var spsLen = 0, ppsLen = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &sps, parameterSetSizeOut: &spsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &pps, parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              let sps, let pps, spsLen >= 4 else { return nil }
        var d = Data([1, sps[1], sps[2], sps[3], 0xFF, 0xE1, UInt8(spsLen >> 8), UInt8(spsLen & 0xFF)])
        d.append(sps, count: spsLen)
        d.append(contentsOf: [1, UInt8(ppsLen >> 8), UInt8(ppsLen & 0xFF)])
        d.append(pps, count: ppsLen)
        return d
    }
}

/// Films one display and hands encoded pictures to the hub. Only runs while a phone is watching.
final class CaptureManager: NSObject, SCStreamOutput, SCStreamDelegate {
    static let shared = CaptureManager()

    private let ctlQ = DispatchQueue(label: "telehand.capture.control")
    private let frameQ = DispatchQueue(label: "telehand.capture.frames", qos: .userInteractive)

    // ctlQ
    private var desired: CaptureConfig?
    private var current: CaptureConfig?
    private var stream: SCStream?
    private var busy = false

    // frameQ
    private var active: CaptureConfig?
    private var encoder: H264Encoder?
    private var forceKey = true
    private var lastBuffer: CVPixelBuffer?
    private var lastJPEG = 0.0
    private var lastPTS = CMTime.zero

    /// What the hub wants filmed; nil stops filming.
    func set(_ cfg: CaptureConfig?) {
        ctlQ.async {
            self.desired = cfg
            self.reconcile()
        }
    }

    private func reconcile() {
        guard !busy, desired != current else { return }
        busy = true
        let target = desired
        let old = stream
        stream = nil
        Task {
            if let old { try? await old.stopCapture() }
            self.frameQ.sync {
                self.encoder = nil
                self.active = nil
                self.lastBuffer = nil
            }
            var started: SCStream?
            var failure: String?
            if let target {
                do { started = try await self.makeStream(target) } catch { failure = "\(error.localizedDescription)" }
            }
            self.ctlQ.async {
                self.stream = started
                self.busy = false
                if let failure {
                    log("screen capture failed: \(failure)")
                    self.current = nil
                    self.desired = nil   // wait for the phone to ask again rather than retrying forever
                    Hub.shared.captureFailed(failure)
                } else {
                    self.current = target
                }
                self.reconcile()
            }
        }
    }

    private func makeStream(_ t: CaptureConfig) async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == t.displayID }) ?? content.displays.first else {
            throw NSError(domain: "Telehand", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display found"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.width = t.width
        cfg.height = t.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(t.fps))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        cfg.queueDepth = 5
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: frameQ)
        frameQ.sync {
            self.active = t
            self.forceKey = true
            self.lastJPEG = 0
            if t.h264 {
                let enc = H264Encoder(width: t.width, height: t.height, fps: t.fps, bitrate: t.bitrate)
                enc?.onConfig = { codec, desc in Hub.shared.h264Config(codec: codec, desc: desc, width: t.width, height: t.height) }
                enc?.onFrame = { data, key in Hub.shared.deliver(kind: key ? 1 : 2, data) }
                self.encoder = enc
            }
        }
        try await s.startCapture()
        Hub.shared.captureStarted(t)
        log("filming display \(t.displayID) at \(t.width)x\(t.height), \(t.fps) fps, h264=\(t.h264) jpeg=\(t.jpeg)")
        return s
    }

    /// Next picture sent will be a full one. If the screen is still, the last picture is sent again.
    func requestKey() {
        frameQ.async {
            self.forceKey = true
            self.lastJPEG = 0
            guard let pb = self.lastBuffer else { return }
            var pts = CMClockGetTime(CMClockGetHostTimeClock())
            if pts <= self.lastPTS { pts = CMTimeAdd(self.lastPTS, CMTime(value: 1, timescale: 1000)) }
            self.process(pb, pts: pts)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sb), let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = arr.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete {
            return
        }
        var pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if pts <= lastPTS { pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000)) }
        lastBuffer = pb
        process(pb, pts: pts)
    }

    private func process(_ pb: CVPixelBuffer, pts: CMTime) {
        guard let cfg = active else { return }
        lastPTS = pts
        if cfg.h264, let encoder {
            encoder.encode(pb, pts: pts, forceKey: forceKey)
            forceKey = false
        }
        if cfg.jpeg {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastJPEG >= 1.0 / 12.5 {
                lastJPEG = now
                if let data = CaptureManager.jpeg(pb) { Hub.shared.deliver(kind: 3, data) }
            } else {
                // Too soon: make sure the final state of the screen still gets sent.
                let stamp = pts
                frameQ.asyncAfter(deadline: .now() + 0.09) {
                    guard self.lastPTS == stamp, let last = self.lastBuffer, self.active?.jpeg == true else { return }
                    self.lastJPEG = ProcessInfo.processInfo.systemUptime
                    if let data = CaptureManager.jpeg(last) { Hub.shared.deliver(kind: 3, data) }
                }
            }
        }
    }

    private static func jpeg(_ pb: CVPixelBuffer) -> Data? {
        var cg: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &cg)
        guard let cg else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("screen capture stopped: \(error.localizedDescription)")
        ctlQ.async {
            if self.stream === stream {
                self.stream = nil
                self.current = nil
                self.desired = nil
                Hub.shared.captureFailed(error.localizedDescription)
            }
        }
    }
}
