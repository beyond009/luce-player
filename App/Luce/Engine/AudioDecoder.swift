// Audio, two modes:
// 1. Passthrough: AC3 / EAC3 (including EAC3-JOC Atmos) go to the system as they are; the system decodes and spatializes them.
// 2. Decode: other formats (AAC/TrueHD/DTS/FLAC/ALAC...) are decoded by FFmpeg to float32,
//    keeping the original channels (up to 8, with the channel layout), and wrapped as LPCM for AVSampleBufferAudioRenderer.
//    The system then downmixes or applies spatial audio for the output device (speakers / headphones / external receiver).
// Limitation: Atmos in TrueHD and DTS:X object data are lost; only the channel bed is kept (up to 7.1).

import AVFoundation
import CoreMedia

var allowPassthrough = true

final class AudioDecoder {
    let index: Int32
    let codecName: String
    let channels: Int
    let sampleRate: Int
    let passthrough: Bool
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private var swr: OpaquePointer?
    private let frame: UnsafeMutablePointer<AVFrame>
    private let timeBase: AVRational
    private var formatDescription: CMAudioFormatDescription?
    private var nextPts: CMTime = .invalid
    private var outChannels = 2
    private var outLayoutName = ""
    /// Set when the output layout (part of `label`) changes; the demuxer clears it after republishing the label
    var labelChanged = false
    // What swr was set up for: the frame's own channel layout, sample format and rate
    private var inLayout = AVChannelLayout()
    private var inFormat: Int32 = -1
    private var inRate: Int32 = 0
    // Merging small frames: a TrueHD frame has only 40 samples (about 1200 frames a second); handing them over one by one makes the renderer's data callback fire every millisecond (100% CPU).
    // Samples are collected up to minChunk before output; on a time gap, a seek or the end of the file, what has been collected is sent first.
    private static let minChunk = 1024
    private var acc: [UInt8] = []
    private var accPts: CMTime = .invalid
    private var accFrames = 0

    init?(stream: UnsafeMutablePointer<AVStream>, index: Int32, passthroughAllowed: Bool = true) {
        let par = stream.pointee.codecpar!
        self.index = index
        timeBase = stream.pointee.time_base
        frame = av_frame_alloc()
        codecName = String(cString: avcodec_get_name(par.pointee.codec_id))
        channels = Int(par.pointee.ch_layout.nb_channels)
        sampleRate = Int(par.pointee.sample_rate)

        let id = par.pointee.codec_id
        if allowPassthrough && passthroughAllowed && (id == AV_CODEC_ID_EAC3 || id == AV_CODEC_ID_AC3) && sampleRate > 0 {
            passthrough = true
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Float64(sampleRate),
                mFormatID: id == AV_CODEC_ID_EAC3 ? kAudioFormatEnhancedAC3 : kAudioFormatAC3,
                mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1536, mBytesPerFrame: 0,
                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
            guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                                 magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                 formatDescriptionOut: &formatDescription) == noErr else { return nil }
            return
        }

        passthrough = false
        guard let codec = avcodec_find_decoder(id), let c = avcodec_alloc_context3(codec) else { return nil }
        ctx = c
        guard avcodec_parameters_to_context(c, par) >= 0 else { return nil }
        c.pointee.pkt_timebase = timeBase
        guard avcodec_open2(c, codec, nil) >= 0 else { return nil }
    }

    deinit {
        var f: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&f)
        avcodec_free_context(&ctx)
        swr_free(&swr)
        av_channel_layout_uninit(&inLayout)
    }

    var label: String {
        let base = "\(codecName) \(channels)ch \(sampleRate)Hz"
        if passthrough { return base + String(localized: " → 直通给系统") }
        return base + (outLayoutName.isEmpty ? "" : " → PCM \(outLayoutName)")
    }

    func flush() {
        if let ctx { avcodec_flush_buffers(ctx) }
        nextPts = .invalid
        acc.removeAll(keepingCapacity: true); accFrames = 0; accPts = .invalid
    }

    /// Processes one packet (nil means end of file). Audio that ends before skipUntil is dropped.
    func decode(_ pkt: UnsafeMutablePointer<AVPacket>?, skipUntil: CMTime) -> [CMSampleBuffer] {
        if passthrough {
            guard let pkt, let sb = wrapCompressed(pkt, skipUntil: skipUntil) else { return [] }
            return [sb]
        }
        var out: [CMSampleBuffer] = []
        guard avcodec_send_packet(ctx, pkt) >= 0 || pkt == nil else { return out }
        while avcodec_receive_frame(ctx, frame) >= 0 {
            defer { av_frame_unref(frame) }
            if inputChanged() {
                // The stream switched layout, sample format or rate mid-way (broadcast recordings switch between 2.0 and 5.1
                // around adverts): send what was collected in the old format, then set up again for the new one
                if let sb = emitAccumulated() { out.append(sb) }
                if frame.pointee.sample_rate != inRate { nextPts = .invalid }   // its timescale is the old rate
                swr_free(&swr)
                formatDescription = nil
            }
            guard let (bytes, pts, n) = convert(skipUntil: skipUntil) else { continue }
            // Discontinuous with the pending run (convert() already absorbed millisecond jitter, so this is a real jump): flush the pending run first
            let gap = (pts - (accPts + CMTime(value: Int64(accFrames), timescale: pts.timescale))).seconds
            if accFrames > 0, abs(gap) > 0.0005 {
                if let sb = emitAccumulated() { out.append(sb) }
            }
            if accFrames == 0 { accPts = pts }
            acc.append(contentsOf: bytes)
            accFrames += n
            if accFrames >= Self.minChunk, let sb = emitAccumulated() { out.append(sb) }
        }
        if pkt == nil, let sb = emitAccumulated() { out.append(sb) }   // End of file: send the rest too
        return out
    }

    // MARK: Passthrough

    private func wrapCompressed(_ pkt: UnsafeMutablePointer<AVPacket>, skipUntil: CMTime) -> CMSampleBuffer? {
        guard pkt.pointee.pts != AV_NOPTS, pkt.pointee.size > 0 else { return nil }
        let pts = CMTime(value: pkt.pointee.pts * Int64(timeBase.num), timescale: timeBase.den)
        let end = pts + CMTime(value: 1536, timescale: Int32(sampleRate))
        if skipUntil.isValid && end <= skipUntil { return nil }
        let size = Int(pkt.pointee.size)
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: size,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
              let bb else { return nil }
        CMBlockBufferReplaceDataBytes(with: pkt.pointee.data, blockBuffer: bb, offsetIntoDestination: 0, dataLength: size)
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(size))
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: formatDescription!,
            sampleCount: 1, presentationTimeStamp: pts, packetDescriptions: &desc,
            sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }

    // MARK: Decoding to PCM

    /// FFmpeg channel -> CoreAudio channel label
    private static func caLabel(_ ch: AVChannel, hasSide: Bool) -> AudioChannelLabel {
        switch ch {
        case AV_CHAN_FRONT_LEFT: return kAudioChannelLabel_Left
        case AV_CHAN_FRONT_RIGHT: return kAudioChannelLabel_Right
        case AV_CHAN_FRONT_CENTER: return kAudioChannelLabel_Center
        case AV_CHAN_LOW_FREQUENCY: return kAudioChannelLabel_LFEScreen
        case AV_CHAN_SIDE_LEFT: return kAudioChannelLabel_LeftSurround
        case AV_CHAN_SIDE_RIGHT: return kAudioChannelLabel_RightSurround
        case AV_CHAN_BACK_LEFT: return hasSide ? kAudioChannelLabel_RearSurroundLeft : kAudioChannelLabel_LeftSurround
        case AV_CHAN_BACK_RIGHT: return hasSide ? kAudioChannelLabel_RearSurroundRight : kAudioChannelLabel_RightSurround
        case AV_CHAN_BACK_CENTER: return kAudioChannelLabel_CenterSurround
        case AV_CHAN_FRONT_LEFT_OF_CENTER: return kAudioChannelLabel_LeftCenter
        case AV_CHAN_FRONT_RIGHT_OF_CENTER: return kAudioChannelLabel_RightCenter
        default: return kAudioChannelLabel_Unused
        }
    }

    /// The decoded frame differs from what swr was set up for (converting it with the old setup would read the wrong
    /// number of channel planes)
    private func inputChanged() -> Bool {
        guard swr != nil else { return false }
        return frame.pointee.format != inFormat || frame.pointee.sample_rate != inRate
            || av_channel_layout_compare(&inLayout, &frame.pointee.ch_layout) != 0
    }

    private func setup(rate: Int) -> Bool {
        av_channel_layout_uninit(&inLayout)
        av_channel_layout_copy(&inLayout, &frame.pointee.ch_layout)
        inFormat = frame.pointee.format
        inRate = frame.pointee.sample_rate
        var inL = AVChannelLayout()
        av_channel_layout_copy(&inL, &frame.pointee.ch_layout)
        if inL.order != AV_CHANNEL_ORDER_NATIVE {
            let n = inL.nb_channels
            av_channel_layout_uninit(&inL)
            av_channel_layout_default(&inL, n)
        }
        // Output: layouts of up to 8 channels are kept; larger ones are downmixed to 7.1
        var outL = AVChannelLayout()
        if inL.nb_channels <= 8 && inL.order == AV_CHANNEL_ORDER_NATIVE {
            av_channel_layout_copy(&outL, &inL)
        } else {
            av_channel_layout_default(&outL, 8)
        }
        defer { av_channel_layout_uninit(&inL); av_channel_layout_uninit(&outL) }
        outChannels = Int(outL.nb_channels)
        var nameBuf = [CChar](repeating: 0, count: 64)
        av_channel_layout_describe(&outL, &nameBuf, 64)
        let name = String(cString: nameBuf)
        if name != outLayoutName { outLayoutName = name; labelChanged = true }

        guard swr_alloc_set_opts2(&swr, &outL, AV_SAMPLE_FMT_FLT, Int32(rate),
                                  &inL, AVSampleFormat(frame.pointee.format), Int32(rate), 0, nil) >= 0,
              swr_init(swr) >= 0 else { return false }

        // AudioChannelLayout with per-channel descriptions
        var chans: [AVChannel] = []
        for k in 0..<outL.nb_channels { chans.append(av_channel_layout_channel_from_index(&outL, UInt32(k))) }
        let hasSide = chans.contains(AV_CHAN_SIDE_LEFT)
        let descOffset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let layoutSize = descOffset + chans.count * MemoryLayout<AudioChannelDescription>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: layoutSize, alignment: 8)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: layoutSize)
        let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.pointee.mNumberChannelDescriptions = UInt32(chans.count)
        let descs = (raw + descOffset).assumingMemoryBound(to: AudioChannelDescription.self)
        for (k, c) in chans.enumerated() {
            descs[k] = AudioChannelDescription(mChannelLabel: Self.caLabel(c, hasSide: hasSide), mChannelFlags: [],
                                               mCoordinates: (0, 0, 0))
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * outChannels), mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * outChannels), mChannelsPerFrame: UInt32(outChannels),
            mBitsPerChannel: 32, mReserved: 0)
        return CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                              layoutSize: layoutSize, layout: layout,
                                              magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                              formatDescriptionOut: &formatDescription) == noErr
    }

    /// Converts a frame to interleaved float32 PCM: (data, start time (in sample-rate units), sample count)
    private func convert(skipUntil: CMTime) -> ([UInt8], CMTime, Int)? {
        let rate = Int(frame.pointee.sample_rate)
        let n = Int(frame.pointee.nb_samples)
        guard n > 0 else { return nil }
        if swr == nil || formatDescription == nil {
            guard setup(rate: rate) else { return nil }
        }

        var pts: CMTime
        let raw = frame.pointee.best_effort_timestamp
        if raw != AV_NOPTS {
            pts = CMTime(value: raw * Int64(timeBase.num), timescale: timeBase.den)
        } else if nextPts.isValid {
            pts = nextPts
        } else {
            return nil
        }
        pts = pts.convertScale(Int32(rate), method: .roundHalfAwayFromZero)
        // Place each frame right after the previous one, sample-contiguous. MKV timestamps are millisecond-precise; using them as-is leaves gaps or overlaps of dozens of samples between PCM chunks,
        // and the renderer clicks at every seam. Re-sync to the file timestamp only when the drift exceeds 40 ms (a real discontinuity).
        if nextPts.isValid, nextPts.timescale == pts.timescale, abs((pts - nextPts).seconds) < 0.04 {
            pts = nextPts
        }
        nextPts = pts + CMTime(value: Int64(n), timescale: Int32(rate))
        if skipUntil.isValid && nextPts <= skipUntil { return nil }

        let maxOut = Int(swr_get_out_samples(swr, Int32(n)))
        let bytesPerFrame = 4 * outChannels
        var buf = [UInt8](repeating: 0, count: maxOut * bytesPerFrame)
        let got: Int32 = buf.withUnsafeMutableBufferPointer { bp in
            var outPtr: UnsafeMutablePointer<UInt8>? = bp.baseAddress
            let inPtr = UnsafeRawPointer(frame.pointee.extended_data!).assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
            return swr_convert(swr, &outPtr, Int32(maxOut), inPtr, Int32(n))
        }
        guard got > 0 else { return nil }
        if Int(got) < maxOut { buf.removeLast((maxOut - Int(got)) * bytesPerFrame) }
        return (buf, pts, Int(got))
    }

    private func emitAccumulated() -> CMSampleBuffer? {
        defer { acc.removeAll(keepingCapacity: true); accFrames = 0; accPts = .invalid }
        guard accFrames > 0, let formatDescription else { return nil }
        let len = acc.count

        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: len,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: len,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
              let bb else { return nil }
        CMBlockBufferReplaceDataBytes(with: acc, blockBuffer: bb, offsetIntoDestination: 0, dataLength: len)
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: formatDescription,
            sampleCount: CMItemCount(accFrames), presentationTimeStamp: accPts, packetDescriptions: nil,
            sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }
}
