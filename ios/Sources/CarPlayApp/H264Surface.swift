import UIKit
import AVFoundation
import TDSCarKitCore

/// Receives complete Annex-B access units; transport decryption/demux precedes this layer.
/// ESPCarKit: H.264 (unchanged path) or H.265 (`codec`, set by ReceiverViewController from the stream's
/// VideoConfig record before its parameter sets arrive). Picture options: `touchSize`, `backlogLimit`.
final class H264Surface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private var format: CMVideoFormatDescription?
    /// ESPCarKit: the latest parameter set of each NAL type of `codec` (was `sps` / `pps`; H.264: 7 / 8,
    /// H.265: 32 / 33 / 34).
    private var parameterSets: [UInt8: Data] = [:]
    /// ESPCarKit: the codec of the access units that follow. A change drops the parameter sets, the format, the
    /// queue and the decoded size (the next parameter sets build a new format, logged even at the same size). Main thread.
    var codec: VideoStreamCodec = .avc {
        didSet {
            guard codec != oldValue else { return }
            display.stopRequestingMediaData(); requesting = false
            counters.add(droppedParameterChange: pending.count) // ESPCarKit: diagnostics, as on a format change
            pending.removeAll(); pendingBytes = 0
            display.flush(); format = nil; parameterSets.removeAll(); decodedSize = nil
            onLog?("display: video codec \(codec.label)")
        }
    }
    /// ESPCarKit: the negotiated picture size (`/info` widthPixels / heightPixels, the touch descriptor's
    /// maxima). Touches are scaled to it; nil: the decoded size. The receiver sets it for every session. Equal to the
    /// decoded size unless the phone sends a different size than negotiated.
    var touchSize: CGSize?
    /// ESPCarKit: frames waiting for the decoder before flushing (`PictureSettings.displayBacklogLimit`: about
    /// 2 s of video; 60 at 30 fps, the former constant; 120 at the default 60 fps; set at every Connect).
    var backlogLimit = 60
    /// ESPCarKit: the size of the decoded picture (from the current format), for the statistics.
    private(set) var decodedSize: CGSize?
    private var pending: [(CMSampleBuffer, Int)] = []
    private var pendingBytes = 0
    private var requesting = false
    private var awaitingKeyframe = false
    /// ESPCarKit: a picture access unit (not only parameter sets) was handed on for display since the last
    /// `reset` — Fit to Window's fast path ends its wait on it, not on the stream's parameter-set-only VideoConfig record.
    private(set) var hasPicture = false
    /// ESPCarKit: the touch in progress at the last `reset` belongs to the old session: its moves and its end are
    /// not sent (the new session would get an "up" without a "down"); cleared when the next touch begins.
    private var ignoresCurrentTouch = false
    var onLog: ((String) -> Void)?
    var onTouch: ((CGPoint, Bool) -> Void)?
    /// ESPCarKit: the picture needs a keyframe (renderer failed / backlog resync / waiting for an IDR); the
    /// receiver asks the phone (`forceKeyFrame`). Called at most once per second.
    var onKeyframeNeeded: ((String) -> Void)?
    /// ESPCarKit: no IDR for `NativeReceiver.keyframeWaitRequestUIDelay` while waiting; the receiver asks the phone
    /// for a fresh stream (`requestUI`). At most once per wait.
    var onRequestUI: ((String) -> Void)?
    /// ESPCarKit: shared video diagnostics and keyframe-wait clock (set to NativeReceiver.videoCounters; a private
    /// instance until then, so the wait still gives up when not wired).
    var counters = VideoPipelineCounters()
    private var lastKeyframeRequest: CFTimeInterval = 0 // ESPCarKit
    private var keyframeWaitReason = "waiting for keyframe" // ESPCarKit: why awaitingKeyframe was set
    private let sessionEndedOverlay = UIView() // ESPCarKit: dims the frozen last frame after the session ended
    private let sessionEndedLabel = UILabel() // ESPCarKit

    override init(frame: CGRect) {
        super.init(frame: frame); backgroundColor = .black; display.videoGravity = .resizeAspect
        // ESPCarKit: session-ended overlay (hidden until showSessionEnded).
        sessionEndedOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        sessionEndedOverlay.isUserInteractionEnabled = false; sessionEndedOverlay.isHidden = true
        sessionEndedLabel.textColor = .white; sessionEndedLabel.textAlignment = .center; sessionEndedLabel.numberOfLines = 0
        sessionEndedLabel.font = .preferredFont(forTextStyle: .title2); sessionEndedLabel.adjustsFontForContentSizeCategory = true
        [sessionEndedOverlay, sessionEndedLabel].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(sessionEndedOverlay); sessionEndedOverlay.addSubview(sessionEndedLabel)
        NSLayoutConstraint.activate([
            sessionEndedOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            sessionEndedOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            sessionEndedOverlay.topAnchor.constraint(equalTo: topAnchor),
            sessionEndedOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            sessionEndedLabel.centerXAnchor.constraint(equalTo: sessionEndedOverlay.centerXAnchor),
            sessionEndedLabel.centerYAnchor.constraint(equalTo: sessionEndedOverlay.centerYAnchor),
            sessionEndedLabel.widthAnchor.constraint(lessThanOrEqualTo: sessionEndedOverlay.widthAnchor, constant: -40)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// ESPCarKit: `keepingImage` (Fit to Window's fast path, 2026-12-09): `flush()` instead of
    /// `flushAndRemoveImage()`, so the last decoded picture stays on screen (as in `showSessionEnded`) until the next
    /// session's first frame replaces it; queue, format, parameter sets and decoded size are dropped all the same, so
    /// touches are not mapped (`send` needs a format) until the next session's parameter sets arrive. With the image
    /// kept, the next session's pictures are dropped until its first keyframe (as after `showSessionEnded`), so a
    /// non-IDR first picture cannot be decoded against nothing and smear over the kept image.
    /// Both forms: `hasPicture` false, and a touch still in progress is ignored until the next one begins.
    func reset(keepingImage: Bool = false) {
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0; awaitingKeyframe = false
        counters.keyframeWaitEnded(.display) // ESPCarKit: shared wait clock
        if keepingImage {
            display.flush()
            awaitingKeyframe = true; keyframeWaitReason = "new session" // its clock starts at the first frame dropped
        } else {
            display.flushAndRemoveImage()
        }
        format = nil; parameterSets.removeAll(); decodedSize = nil // ESPCarKit: was sps/pps = nil; + decodedSize
        hasPicture = false
        ignoresCurrentTouch = true
        sessionEndedOverlay.isHidden = true // ESPCarKit
    }
    /// ESPCarKit: the session that fed this surface ended while the receiver keeps running. Queued frames are
    /// discarded (flush keeps the last image, so no black flash); the frozen image is dimmed under `message` so it is not
    /// mistaken for a live picture. Display resumes (overlay hidden) at the next keyframe. Main thread.
    func showSessionEnded(_ message: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        display.stopRequestingMediaData(); requesting = false
        pending.removeAll(); pendingBytes = 0; display.flush(); awaitingKeyframe = true
        // ESPCarKit: a new wait for the next session; its clock starts at the first frame dropped (not now, so a
        // phone that reconnects after 20 s is not given up on at once).
        counters.keyframeWaitEnded(.display); keyframeWaitReason = "session ended"
        sessionEndedLabel.text = message; sessionEndedOverlay.isHidden = false
        bringSubviewToFront(sessionEndedOverlay)
    }
    private func requestKeyframe(_ reason: String) { // ESPCarKit: main-side rate limit (the receiver limits too)
        let now = CACurrentMediaTime()
        guard now - lastKeyframeRequest >= 1 else { return }
        lastKeyframeRequest = now; onKeyframeNeeded?(reason)
    }
    func enqueue(accessUnit: Data) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        let units = try AnnexB.units(in: accessUnit)
        var picture: [Data] = []
        var changed = false
        // ESPCarKit: parameter sets by `codec`'s NAL tables (H.264: first byte & 0x1f, 7 / 8 as before; H.265:
        // 32 / 33 / 34). AnnexB.units never returns an empty unit.
        for unit in units {
            let type = codec.nalType(firstByte: unit.first!)
            if codec.isParameterSet(type: type) {
                if parameterSets[type] != unit { parameterSets[type] = unit; changed = true }
            } else {
                picture.append(unit)
            }
        }
        // ESPCarKit: all of the codec's parameter sets in CoreMedia's order (H.264: SPS, PPS into the same call as
        // before; H.265: VPS, SPS, PPS into the HEVC variant). 4-byte NAL lengths for both.
        let ordered = codec.parameterSetTypes.compactMap { parameterSets[$0] }
        if changed || format == nil, ordered.count == codec.parameterSetTypes.count {
            var newFormat: CMVideoFormatDescription?
            let sizes = ordered.map(\.count)
            let status = Self.withBaseAddresses(ordered[...]) { pointers in
                switch codec {
                case .avc:
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: ordered.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4, formatDescriptionOut: &newFormat)
                case .hevc:
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: ordered.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &newFormat)
                }
            }
            guard status == noErr else {
                throw ProtocolError.malformed(codec == .avc ? "H.264 parameters (\(status))" : "H.265 parameters (\(status))")
            }
            display.stopRequestingMediaData(); requesting = false
            counters.add(droppedParameterChange: pending.count) // ESPCarKit: diagnostics (old-parameter frames discarded)
            pending.removeAll(); pendingBytes = 0
            display.flush(); format = newFormat
            formatChanged() // ESPCarKit
        }
        guard !picture.isEmpty else { return }
        guard let format else {
            throw ProtocolError.malformed(codec == .avc ? "H.264 frame arrived before SPS/PPS" : "H.265 frame arrived before VPS/SPS/PPS")
        }
        let keyframe = picture.contains { codec.startsKeyFrame(firstByte: $0.first!) } // H.264: type 5, as before
        // ESPCarKit: + requiresFlushToResumeDecoding; counters, distinct log lines and a keyframe request (Showcase:
        // renderer failed → flush + forceKeyFrame, source/Showcase.m:5858-5866). Bounds: `backlogLimit` frames (60 at
        // 30 fps as before, 2 s of video at the configured rate) / 16 MiB.
        let failed = display.status == .failed || display.requiresFlushToResumeDecoding
        if failed || pending.count >= backlogLimit || pendingBytes > 16 * 1024 * 1024 {
            let backlog = pending.count
            display.stopRequestingMediaData(); requesting = false
            pending.removeAll(); pendingBytes = 0; display.flush(); awaitingKeyframe = true
            counters.add(dropped: backlog, flushes: 1)
            if failed {
                onLog?("Video renderer failed (\(display.error?.localizedDescription ?? "needs flush")); flushed, resyncing at next keyframe")
            } else { onLog?("video backlog \(backlog) frames; resyncing at next keyframe") }
            // ESPCarKit: the keyframe request is made below when this frame is dropped (after the wait clock
            // started); none when this frame is itself an IDR.
            keyframeWaitReason = failed ? "renderer failed" : "display backlog"
        }
        if awaitingKeyframe {
            // ESPCarKit: count, and keep asking (rate-limited) while no IDR arrives; requestUI once after
            // NativeReceiver.keyframeWaitRequestUIDelay; after keyframeWaitGiveUp (combined with the receiver's own
            // wait) stop waiting and decode this frame: a possibly corrupted but moving picture beats a frozen one.
            if keyframe {
                awaitingKeyframe = false
                if let wait = counters.keyframeWaitEnded(.display) {
                    onLog?(String(format: "display: video resynchronized at keyframe (waited %.1f s, %d keyframe requests sent)",
                                  wait.seconds, wait.keyFrameRequests))
                }
            } else {
                switch counters.keyframeWaitDrop(.display) {
                case .giveUp:
                    awaitingKeyframe = false
                    let wait = counters.keyframeWaitEnded(.display)
                    onLog?("display: no keyframe after \(Int(NativeReceiver.keyframeWaitGiveUp)) s; resuming without resync"
                        + (wait.map { " (\($0.keyFrameRequests) keyframe requests sent)" } ?? ""))
                case .requestUI:
                    counters.add(dropped: 1)
                    onRequestUI?("display: no keyframe for \(Int(NativeReceiver.keyframeWaitRequestUIDelay)) s")
                    requestKeyframe(keyframeWaitReason); return
                case .wait:
                    counters.add(dropped: 1); requestKeyframe(keyframeWaitReason); return
                }
            }
        }
        sessionEndedOverlay.isHidden = true // ESPCarKit: a decodable picture of a live session arrived
        let bytes = try AnnexB.lengthPrefixed(picture)
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        guard status == noErr, let block else { throw ProtocolError.malformed("video buffer allocation") }
        status = bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) }
        guard status == noErr else { throw ProtocolError.malformed("video buffer copy") }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw ProtocolError.malformed("video sample construction") }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        pending.append((sample, bytes.count)); pendingBytes += bytes.count
        hasPicture = true // ESPCarKit: a picture of the current session is on its way to the display
        // Retain dependent compressed frames until the decoder is ready. Dropping
        // an arbitrary P-frame corrupts every dependent frame up to the next IDR.
        if !requesting {
            requesting = true
            display.requestMediaDataWhenReady(on: .main) { [weak self] in self?.drain() }
        }
    }
    private func drain() {
        while display.isReadyForMoreMediaData, !pending.isEmpty {
            let (sample, bytes) = pending.removeFirst(); pendingBytes -= bytes
            display.enqueue(sample)
            counters.add(decoded: 1) // ESPCarKit: diagnostics (frames handed to the decoder)
        }
        if pending.isEmpty {
            display.stopRequestingMediaData(); requesting = false
        }
    }
    /// ESPCarKit: a new format: note the decoded size; log it once per change, with the negotiated size when the
    /// phone sends a different one (the touches are still scaled to the negotiated size, see `send`).
    private func formatChanged() {
        guard let format else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let size = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        guard size != decodedSize else { return }
        decodedSize = size
        var line = "display: \(codec.label) picture \(Int(size.width))×\(Int(size.height))"
        if let touchSize, touchSize != size {
            line += " (negotiated \(Int(touchSize.width))×\(Int(touchSize.height)): the iPhone sends another size)"
        }
        onLog?(line)
    }
    /// ESPCarKit: runs `body` with the base address of each (non-empty) parameter set, valid during the call.
    private static func withBaseAddresses<R>(_ sets: ArraySlice<Data>, _ collected: [UnsafePointer<UInt8>] = [],
                                             _ body: ([UnsafePointer<UInt8>]) -> R) -> R {
        guard let first = sets.first else { return body(collected) }
        return first.withUnsafeBytes { raw in
            withBaseAddresses(sets.dropFirst(), collected + [raw.bindMemory(to: UInt8.self).baseAddress!], body)
        }
    }
    /// Touch mapping: the picture is drawn aspect-fit (`.resizeAspect`), so `rect` — the aspect-fit rect of the decoded
    /// picture in the current bounds — is exactly where it is on screen (letterbox bars outside it, e.g. a fixed 16:9
    /// picture or the other orientation). A point inside maps linearly to 0…size−1; outside, it is clamped to the
    /// nearest edge (as before). ESPCarKit: scaled to `touchSize` (the touch descriptor's maxima) when set; the
    /// rect still comes from the decoded picture. Both are the same size unless the phone sends a different size.
    private func send(_ touches: Set<UITouch>, down: Bool) {
        guard let touch = touches.first, let format else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let picture = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        let rect = AVMakeRect(aspectRatio: picture, insideRect: bounds)
        guard rect.width > 0, rect.height > 0 else { return }
        let size = touchSize ?? picture
        let point = touch.location(in: self)
        let x = min(max((point.x - rect.minX) / rect.width, 0), 1) * max(size.width - 1, 0)
        let y = min(max((point.y - rect.minY) / rect.height, 0), 1) * max(size.height - 1, 0)
        onTouch?(CGPoint(x: x, y: y), down)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        ignoresCurrentTouch = false // ESPCarKit: a new touch, after any reset
        send(touches, down: true)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !ignoresCurrentTouch else { return }
        send(touches, down: true)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !ignoresCurrentTouch else { return }
        send(touches, down: false)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !ignoresCurrentTouch else { return }
        send(touches, down: false)
    }
}
