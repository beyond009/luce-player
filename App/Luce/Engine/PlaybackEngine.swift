// Playback engine:
// Video -> AVSampleBufferVideoRenderer (system hardware decoding + native HDR / Dolby Vision handling)
// Audio -> AVSampleBufferAudioRenderer
// Both hang off one AVSampleBufferRenderSynchronizer, timed by the audio clock.
//
// Two threads:
// - Read thread: calls demuxer.readPacket() (which can block on the network) and puts packets in the read-ahead buffer.
//   Seeking, switching tracks and other demuxer operations are handed to it as commands.
// - Feed queue (queue): takes packets from the read-ahead buffer to the renderers and is never held up by the network;
//   when data falls behind it pauses the clock (buffering) and resumes once enough has arrived.
// Public methods may be called on the main thread.

import AVFoundation
import CoreMedia

final class PlaybackEngine {
    let demuxer: Demuxer
    let videoRenderer: AVSampleBufferVideoRenderer
    let audioRenderer: AVSampleBufferAudioRenderer?
    let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "playback.feed", qos: .userInitiated)

    /// Read-ahead limits: network sources read further ahead to absorb bandwidth swings
    struct Limits {
        var maxAhead: Double          // Most seconds to read ahead
        var maxBytes: Int             // Most memory for the read-ahead buffer
        var startAhead: Double        // Seconds to collect before playing after a start / seek
        var resumeAhead: Double       // Seconds to collect before resuming after a stall
        static let local = Limits(maxAhead: 10, maxBytes: 256 << 20, startAhead: 0, resumeAhead: 0.5)
        static let network = Limits(maxAhead: 60, maxBytes: 400 << 20, startAhead: 1.5, resumeAhead: 5)
    }
    let limits: Limits

    // MARK: State shared by the read thread and the feed queue (guarded by cond)
    private let cond = NSCondition()
    private var buffer: [Packet?] = []
    private var bufferHead = 0
    private var bufferBytes = 0
    private var readGen = 0                 // Incremented on every seek; older read results are discarded
    private var commands: [() -> Void] = []
    private var commandsIssued = 0          // Command batches issued / taken by the read thread: tells whether reading is stuck
    private var commandsTaken = 0
    private var readerEOF = false
    private var readerHalted = false        // The network gave up: no more reading, but not treated as finished either (the clock stays in buffering)
    private var readerQuit = false
    private var readAheadUntil = -Double.infinity   // Furthest video time read so far (audio time for audio-only, seconds)
    private var playheadOverride: Double? = 0      // Taken as the current position before the clock starts (the clock is still at the pre-seek position)
    private var retries = 0
    private var shared = Stats()

    /// Status for the UI
    struct Stats {
        var buffering = true          // Waiting for data (after a start, seek or stall)
        var stalls = 0                // Number of stalls during playback
        var aheadSeconds = 0.0        // Seconds read ahead
        var targetAhead = 0.0         // While waiting for data: seconds to collect before playing
        var bufferedBytes = 0
        var bytesRead: Int64 = 0      // Total bytes read (for the download speed)
        var reconnecting = 0          // > 0: reconnect attempt N in progress
        var error: String?            // Reconnecting failed too; gave up
    }
    var stats: Stats {
        cond.lock(); defer { cond.unlock() }
        var s = shared
        s.aheadSeconds = max(0, readAheadUntil - playhead)
        s.bufferedBytes = bufferBytes
        return s
    }

    // MARK: Accessed only on queue
    private var pendingVideo: [CMSampleBuffer] = []
    private var pendingAudio: [CMSampleBuffer] = []
    private var eof = false
    private var generation = 0          // Incremented on every seek/stop; invalidates older callbacks
    private var waiting = true          // Waiting for data: the clock is stopped and starts once enough has arrived
    private var resumeAhead: Double
    private var startTime: CMTime = .zero
    private var audioBufferedUntil: CMTime = .invalid
    private var videoBufferedUntil: CMTime = .invalid
    private var audioExpected: Bool     // An audio track is selected (avoids reading demuxer.audio on this thread)
    private var stallStarted: CFAbsoluteTime = 0
    private var clockStartedAt: CFAbsoluteTime = 0   // When the clock was last started
    private var wantPlaying = true
    private var wantRate: Float = 1
    private var audioShift = CMTime.zero   // Audio delay: positive = sound later than picture
    private var stopped = false
    private var starved = false         // Nothing to give for now: the renderers' "request data" callbacks are stopped (otherwise they keep firing and spin the CPU)
    // Counted on the engine queue, read by the info panel on the main thread: behind a lock
    private let countLock = NSLock()
    private var _videoEnqueued = 0, _audioEnqueued = 0
    var videoEnqueued: Int { countLock.withLock { _videoEnqueued } }
    var audioEnqueued: Int { countLock.withLock { _audioEnqueued } }

    // Main-thread state
    private(set) var playing = true
    private(set) var rate: Float = 1
    private(set) var audioDelay: Double = 0
    private var pumpTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var closed = false               // main thread: no recovery after stop()
    private var lastRecovery: CFAbsoluteTime = 0
    private var recoveryStreak = 0
    private var activity: NSObjectProtocol?  // while playing: blocks idle system sleep and App Nap
    /// Called on the main thread when recovering, with the reason; gaveUp = true after repeated failures
    var onRecover: ((_ reason: String, _ gaveUp: Bool) -> Void)?
    /// Called on the main thread when the system decoder keeps failing on this file (a profile or bit depth it cannot handle).
    /// The owner should reopen the file with software decoding; the engine pauses and does nothing further.
    var onSystemDecoderFailed: ((_ reason: String) -> Void)?
    private var probe: FrameProbe?   // diagnostics: LUCE_FRAME_PROBE=1

    /// Called on the main thread after the system flushed the audio renderer (an output reconnecting) and the audio was
    /// handed over again from that time, with the picture left alone
    var onAudioRefed: ((Double) -> Void)?
    private var replay = AudioReplay()   // queue

    /// Called on the main thread when the audio queued in the renderer ran nearly dry during playback without a stall
    /// being declared (a short dropout may be heard). Diagnostics only: nothing is changed
    var onAudioShort: ((String) -> Void)?
    private var audioShortNoted = false   // queue: one report per dip

    /// Subtitle callback (main thread)
    var onSubtitle: ((SubEvent) -> Void)?
    var onSubtitleReset: (() -> Void)?

    var duration: Double { demuxer.info.duration }
    /// No seeking when the duration is unknown (live)
    var canSeek: Bool { duration > 0 }
    /// Current position. Right after a seek, before the clock runs at the new position, returns the seek target (rapid repeated seeks must build on it)
    var currentTime: Double {
        cond.lock(); defer { cond.unlock() }
        return playhead
    }
    /// The clock's raw reading (still the old value for a short while after setRate(_:time:))
    private var clockTime: Double {
        let t = synchronizer.currentTime().seconds
        return t.isFinite ? t : 0
    }
    var isAtEnd: Bool { queue.sync { eof && pendingVideo.isEmpty && (hasVideo || pendingAudio.isEmpty) } }
    /// false: audio-only file; only the audio renderer is used and the clock does not wait for video frames
    let hasVideo: Bool

    // MARK: Volume
    // 0…1 is the renderer's own volume and takes effect at once. Above 1 (up to maxVolume) the renderer cannot amplify,
    // so decoded PCM is multiplied (with a soft limiter) before it is enqueued, and the renderer's volume makes up the rest:
    // renderer volume = wanted volume / gain baked into the audio now playing. Audio already queued in the renderer keeps
    // its old gain, so a boundary observer switches the renderer's volume at the exact time the new gain starts playing.
    // Turning up past the baked gain is therefore heard after the queued audio (a fraction of a second); turning down is immediate.
    // AC3 / E-AC3 passthrough cannot be amplified: above 1 the track is decoded to PCM instead, as for speed changes.
    static let maxVolume: Float = 2
    private var wantedVolume: Float = 1          // main thread
    private var volumeTarget: Float = 1          // queue: copy of wantedVolume
    private var gainEnqueue: Float = 1           // queue: gain baked into PCM enqueued from now on
    private var gainLive: Float = 1              // queue: gain baked into the audio playing now
    private var gainObservers: [Any] = []        // queue: pending switches of gainLive

    var volume: Float {
        get { wantedVolume }
        set {
            let v = (max(0, min(Self.maxVolume, newValue)) * 100).rounded() / 100   // whole percent: repeated ±0.1 steps do not drift past 1
            wantedVolume = v
            guard audioRenderer != nil else { return }
            let needPCM = v > 1 && demuxer.selection.audioPassthrough
            let t = currentTime
            if needPCM { reselectAudioAsPCM() }
            queue.async {
                self.volumeTarget = v
                // In steps of 0.1, so dragging does not schedule a switch for every pixel; the renderer's volume does the fine part
                self.setGain(v > 1 ? min(Self.maxVolume, (v * 10).rounded(.up) / 10) : 1)
                self.applyVolume()
            }
            if needPCM && audioFed { seek(to: t) }
        }
    }
    /// Main thread: playback has started, so switching the audio decoder needs a refill (seek in place)
    private var audioFed = false

    /// Queue. Change the gain baked into PCM from the next buffer on, and switch the renderer's volume when that buffer starts playing
    private func setGain(_ g: Float) {
        guard g != gainEnqueue else { return }
        gainEnqueue = g
        let from = audioBufferedUntil
        guard from.isValid, from > synchronizer.currentTime() else {   // nothing queued: effective at once
            gainLive = g
            return
        }
        log(String(format: "[volume] gain ×%.1f from %.2f s (%.2f s queued)", g, from.seconds, (from - synchronizer.currentTime()).seconds))
        let token = synchronizer.addBoundaryTimeObserver(forTimes: [NSValue(time: from)], queue: queue) { [weak self] in
            guard let self else { return }
            self.gainLive = g
            self.applyVolume()
        }
        gainObservers.append(token)
    }

    /// Queue. After a flush nothing with an older gain is left in the renderer
    private func resetGainSwitches() {
        gainObservers.forEach { synchronizer.removeTimeObserver($0) }
        gainObservers.removeAll()
        gainLive = gainEnqueue
        applyVolume()
    }

    /// Queue
    private func applyVolume() {
        audioRenderer?.volume = max(0, min(1, volumeTarget / gainLive))
    }

    /// A copy of a float PCM buffer multiplied by gain. Peaks are rounded off above 0.8 instead of clipping hard. nil for compressed audio
    static func amplified(_ sb: CMSampleBuffer, by gain: Float) -> CMSampleBuffer? {
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32,
              let src = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let len = CMBlockBufferGetDataLength(src)
        var bb: CMBlockBuffer?
        guard len >= 4,
              CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: len,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: len,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr, let bb else { return nil }
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &ptr) == noErr,
              let ptr, CMBlockBufferCopyDataBytes(src, atOffset: 0, dataLength: len, destination: ptr) == noErr else { return nil }
        let knee: Float = 0.8, room: Float = 1 - knee
        ptr.withMemoryRebound(to: Float.self, capacity: len / 4) { f in
            for k in 0..<(len / 4) {
                let x = f[k] * gain, a = abs(x)
                f[k] = a <= knee ? x : (x < 0 ? -1 : 1) * (knee + room * tanh((a - knee) / room))
            }
        }
        var out: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: fd,
            sampleCount: CMSampleBufferGetNumSamples(sb), presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
            packetDescriptions: nil, sampleBufferOut: &out) == noErr else { return nil }
        return out
    }

    init(demuxer: Demuxer, videoRenderer: AVSampleBufferVideoRenderer) {
        self.demuxer = demuxer
        self.videoRenderer = videoRenderer
        hasVideo = !demuxer.audioOnly
        limits = demuxer.isNetwork ? .network : .local
        resumeAhead = limits.startAhead
        shared.targetAhead = limits.startAhead
        audioExpected = demuxer.selection.audioIndex != nil
        audioRenderer = demuxer.audioTracks.isEmpty ? nil : AVSampleBufferAudioRenderer()
        synchronizer.addRenderer(videoRenderer)
        if let a = audioRenderer { synchronizer.addRenderer(a) }
        installObservers()
    }

    /// Starts playback; when at > 0, from that position (resume)
    func start(at t: Double = 0) {
        if t > 0 {
            command { $0.seek(to: t) }
            cond.lock(); playheadOverride = t; cond.unlock()
            queue.async { self.startTime = CMTime(seconds: t, preferredTimescale: 90000) }
        }
        audioFed = true
        let th = Thread { [self] in readLoop() }
        th.name = "playback.read"
        th.qualityOfService = .userInitiated
        th.start()
        if FrameProbe.enabled && hasVideo { probe = FrameProbe(renderer: videoRenderer) }
        queue.async { self.beginFeeding() }
        // Safety net: a renderer that is "ready but has no data for now" may not call back again, so top up on a timer; also checks for stalls
        pumpTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.pump() }
            self.checkRendererStatus()
        }
        updateActivity()
    }

    /// Stops and releases the renderers' data; the engine cannot be used afterwards
    func stop() {
        closed = true
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        probe?.stop(); probe = nil
        pumpTimer?.invalidate()
        pumpTimer = nil
        synchronizer.rate = 0
        cond.lock()
        readerQuit = true
        demuxer.interrupt.abort = true   // Interrupt a network read in progress
        buffer.removeAll(); bufferHead = 0; bufferBytes = 0
        cond.broadcast()
        cond.unlock()
        queue.sync {
            self.stopped = true
            self.generation += 1
            self.videoRenderer.stopRequestingMediaData()
            self.audioRenderer?.stopRequestingMediaData()
            self.videoRenderer.flush()
            self.resetUpcomingTimes()
            self.audioRenderer?.flush()
            self.replay.clear()
            self.gainObservers.forEach { self.synchronizer.removeTimeObserver($0) }
            self.gainObservers.removeAll()
            self.pendingVideo.removeAll()
            self.pendingAudio.removeAll()
        }
    }

    // MARK: Read thread

    /// Demuxer operations for the read thread to run (in order).
    private func command(_ c: @escaping (Demuxer) -> Void) {
        cond.lock()
        enqueueCommandLocked { [demuxer] in c(demuxer) }
        cond.unlock()
    }

    /// Called with cond held. A read in progress usually ends quickly and is allowed to finish;
    /// only if the command has not been taken after 0.5 s is the read stuck on the network and interrupted.
    /// (Interrupting at once makes the Matroska demuxer fail halfway through a cluster and resync, after which its state is unreliable)
    private func enqueueCommandLocked(_ c: @escaping () -> Void) {
        commands.append(c)
        commandsIssued += 1
        let serial = commandsIssued
        cond.broadcast()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.cond.lock()
            if self.commandsTaken < serial && !self.readerQuit { self.demuxer.interrupt.abort = true }
            self.cond.unlock()
        }
    }

    private var bufferedCount: Int { buffer.count - bufferHead }
    /// Called with cond held
    private var playhead: Double { playheadOverride ?? clockTime }

    /// Called with cond held
    private var bufferFull: Bool {
        guard bufferedCount > 0 else { return false }
        return bufferBytes >= limits.maxBytes || readAheadUntil - playhead >= limits.maxAhead
    }

    private func readLoop() {
        while true {
            cond.lock()
            while !readerQuit && commands.isEmpty && (readerEOF || readerHalted || bufferFull) {
                // Playback is moving and the read-ahead shrinks: wake on a timer and decide again
                cond.wait(until: Date(timeIntervalSinceNow: 0.25))
            }
            if readerQuit { cond.unlock(); return }
            let cmds = commands
            commands.removeAll()
            if !cmds.isEmpty { demuxer.interrupt.abort = false; commandsTaken = commandsIssued }
            cond.unlock()

            if !cmds.isEmpty {
                for c in cmds { c() }
                continue   // A new command may have arrived meanwhile; decide again first
            }

            cond.lock()
            let gen = readGen
            cond.unlock()
            let p = demuxer.readPacket()
            let err = demuxer.readError
            let total = demuxer.bytesRead

            cond.lock()
            shared.bytesRead = total
            guard gen == readGen, !readerQuit else { cond.unlock(); continue }   // There was a seek meanwhile; this result is discarded
            if let p {
                retries = 0
                shared.reconnecting = 0
                append(p)
                cond.unlock()
                continue
            }
            if err == AVERROR_EXIT_ { cond.unlock(); continue }   // Interrupted by a command; run the commands next round
            let premature = demuxer.isNetwork && err == AVERROR_EOF_ && demuxer.endedEarly
            if err == AVERROR_EOF_ && !premature {
                readerEOF = true
                cond.unlock()
                continue
            }
            // Network error, or a network source "finished" before its end (connection dropped): wait, then seek again to the position reached
            guard demuxer.isNetwork, retries < 5 else {
                if demuxer.isNetwork {
                    readerHalted = true
                    shared.error = err == AVERROR_EOF_ ? String(localized: "连接中途断开") : ffErrorString(err)
                } else {
                    readerEOF = true
                }
                log("[net] 放弃: \(err == AVERROR_EOF_ ? "提前结束" : ffErrorString(err))")
                cond.unlock()
                continue
            }
            retries += 1
            shared.reconnecting = retries
            let resumeAt = readAheadUntil.isFinite ? readAheadUntil : playhead
            log("[net] 读取出错 (\(err == AVERROR_EOF_ ? "提前结束" : ffErrorString(err))), \(retries)/5 次重连, 从 \(String(format: "%.2f", resumeAt)) 秒继续")
            cond.wait(until: Date(timeIntervalSinceNow: Double(retries)))   // Retry after 1, 2, 3… seconds; a seek or close wakes it early
            let stillSame = gen == readGen && !readerQuit && commands.isEmpty
            cond.unlock()
            if stillSame { demuxer.reconnect(at: resumeAt) }
        }
    }

    /// Called with cond held
    private func append(_ p: Packet) {
        let wasEmpty = bufferedCount == 0
        if bufferHead > 256 && bufferHead * 2 > buffer.count { buffer.removeFirst(bufferHead); bufferHead = 0 }
        buffer.append(p)
        bufferBytes += Self.cost(p)
        switch p {
        case .video(let sb):
            let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if t.isFinite && t > readAheadUntil { readAheadUntil = t }
        case .audio(let bufs) where !hasVideo:   // Audio-only: read-ahead is measured in audio, otherwise playback would never start
            if let sb = bufs.last {
                let t = (CMSampleBufferGetPresentationTimeStamp(sb) + CMSampleBufferGetDuration(sb)).seconds
                if t.isFinite && t > readAheadUntil { readAheadUntil = t }
            }
        default: break
        }
        if wasEmpty { queue.async { self.pump() } }
    }

    /// Takes a packet for the feed queue (non-blocking)
    private func takePacket() -> (Packet?, eof: Bool) {
        cond.lock(); defer { cond.unlock() }
        guard bufferedCount > 0, let p = buffer[bufferHead] else { return (nil, readerEOF) }
        buffer[bufferHead] = nil   // Release references
        bufferHead += 1
        bufferBytes -= Self.cost(p)
        if bufferedCount == 0 { buffer.removeAll(keepingCapacity: true); bufferHead = 0 }
        cond.signal()
        return (p, false)
    }

    private static func cost(_ p: Packet?) -> Int {
        switch p {
        case .none: return 0
        case .video(let sb): return sampleBytes(sb)
        case .audio(let bufs): return bufs.reduce(0) { $0 + sampleBytes($1) }
        case .subtitle: return 1024
        }
    }

    private static func sampleBytes(_ sb: CMSampleBuffer) -> Int {
        if let ib = CMSampleBufferGetImageBuffer(sb) {   // Pictures from the software decoder
            let n = CVPixelBufferGetPlaneCount(ib)
            if n == 0 { return CVPixelBufferGetDataSize(ib) }
            return (0..<n).reduce(0) { $0 + CVPixelBufferGetBytesPerRowOfPlane(ib, $1) * CVPixelBufferGetHeightOfPlane(ib, $1) }
        }
        return CMSampleBufferGetTotalSampleSize(sb)
    }

    private func log(_ s: String) {
        print(s)
        fflush(stdout)
    }

    // MARK: Feeding

    private func beginFeeding() {
        let gen = generation
        // Audio-only does not ask the video renderer for data (it is always "ready" and the callback would spin)
        if hasVideo {
            videoRenderer.requestMediaDataWhenReady(on: queue) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.pump()
            }
        }
        audioRenderer?.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.pump()
        }
    }

    /// Hands packets from the read-ahead buffer to the two renderers: keeps taking while either needs data; stops when either backs up past its limit.
    private func pump() {
        guard !stopped else { return }
        if starved {
            let has: Bool = { cond.lock(); defer { cond.unlock() }; return bufferedCount > 0 }()
            if has { starved = false; beginFeeding() }
        }
        while true {
            while !pendingVideo.isEmpty && videoRenderer.isReadyForMoreMediaData {
                let sb = pendingVideo.removeFirst()
                videoRenderer.enqueue(sb)
                promiseUpcomingTimes(after: sb)
                countLock.withLock { _videoEnqueued += 1 }
                let t = CMSampleBufferGetPresentationTimeStamp(sb)
                if t.isValid && (!videoBufferedUntil.isValid || t > videoBufferedUntil) { videoBufferedUntil = t }
            }
            if let a = audioRenderer {
                while !pendingAudio.isEmpty && a.isReadyForMoreMediaData {
                    var sb = pendingAudio.removeFirst()
                    if audioShift != .zero, let shifted = Self.shifted(sb, by: audioShift) { sb = shifted }
                    if gainEnqueue != 1, let louder = Self.amplified(sb, by: gainEnqueue) { sb = louder }
                    a.enqueue(sb)
                    replay.append(sb, now: synchronizer.currentTime())
                    countLock.withLock { _audioEnqueued += 1 }
                    audioBufferedUntil = CMSampleBufferGetPresentationTimeStamp(sb) + CMSampleBufferGetDuration(sb)
                }
            }

            let videoHungry = hasVideo && videoRenderer.isReadyForMoreMediaData && pendingVideo.isEmpty
            let audioHungry = (audioRenderer?.isReadyForMoreMediaData ?? false) && pendingAudio.isEmpty
            let backlogOK = pendingVideo.count < 240 && pendingAudio.count < 400
            guard !eof, videoHungry || audioHungry, backlogOK else { break }

            let (p, readerDone) = takePacket()
            guard let p else {
                if readerDone { eof = true }
                // When new data arrives append() calls pump again; what the renderers lack is topped up by the timer
                if !starved {
                    starved = true
                    videoRenderer.stopRequestingMediaData()
                    audioRenderer?.stopRequestingMediaData()
                }
                break
            }
            switch p {
            case .video(let sb): pendingVideo.append(sb)
            case .audio(let bufs): if audioRenderer != nil { pendingAudio.append(contentsOf: bufs) }
            case .subtitle(let ev): DispatchQueue.main.async { self.onSubtitle?(ev) }
            }
        }
        updateClock()
    }

    /// Starts/pauses the clock: while waiting for data, starts once enough is collected; during playback, pauses when data runs out (buffering)
    private func updateClock() {
        let ahead: Double = { cond.lock(); defer { cond.unlock() }; return readAheadUntil }() - startTime.seconds
        let full: Bool = { cond.lock(); defer { cond.unlock() }; return bufferFull }()
        if waiting {
            var ready = !hasVideo || (videoEnqueued > 0 && videoBufferedUntil.isValid)
            if audioRenderer != nil && audioExpected {
                ready = ready && audioBufferedUntil.isValid && (audioBufferedUntil - startTime).seconds >= 0.3
            }
            ready = ready && (ahead >= resumeAhead || full)
            guard ready || eof else { return }
            waiting = false
            setShared { $0.buffering = false }
            if stallStarted > 0 {
                log(String(format: "[buffer] 继续播放, 卡了 %.1f 秒", CFAbsoluteTimeGetCurrent() - stallStarted))
                stallStarted = 0
            }
            synchronizer.setRate(wantPlaying ? wantRate : 0, time: startTime)
            clockStartedAt = CFAbsoluteTimeGetCurrent()
            return
        }
        // The clock is running at the new position: stop substituting the seek target for the current position
        cond.lock()
        if playheadOverride != nil {
            let c = clockTime, st = startTime.seconds
            if c >= st - 0.05 && c < st + 1.5 { playheadOverride = nil }
        }
        cond.unlock()
        // Playing: the renderers are nearly out of data and nothing new is coming -> pause and buffer
        guard !eof, wantPlaying else { return }
        noteAudioLead()
        // After setRate(_:time:) currentTime() keeps the old value for a short while (e.g. the pre-seek time after seeking back):
        // no check in the first second after starting, and readings before the start point do not count
        guard CFAbsoluteTimeGetCurrent() - clockStartedAt > 1 else { return }
        let now = synchronizer.currentTime()
        guard now >= startTime else { return }
        let margin = CMTime(seconds: 0.15, preferredTimescale: 90000)
        let videoDry = hasVideo && pendingVideo.isEmpty && videoBufferedUntil.isValid && videoBufferedUntil < now + margin
        let audioDry = audioExpected && pendingAudio.isEmpty && audioBufferedUntil.isValid && audioBufferedUntil < now + margin
        guard videoDry || audioDry else { return }
        let empty: Bool = { cond.lock(); defer { cond.unlock() }; return bufferedCount == 0 }()
        guard empty else { return }
        waiting = true
        resumeAhead = limits.resumeAhead
        startTime = now
        synchronizer.setRate(0, time: now)
        stallStarted = CFAbsoluteTimeGetCurrent()
        setShared { $0.buffering = true; $0.stalls += 1; $0.targetAhead = limits.resumeAhead }
        cond.lock(); playheadOverride = now.seconds; cond.unlock()
        log(String(format: "[buffer] 数据不够, 在 %.2f 秒处暂停缓冲", now.seconds))
    }

    /// Queue. After an automatic flush: hands the renderer again what it lost, as it was enqueued (delay and gain
    /// already applied), ahead of the pending audio, which comes later in time.
    /// false when the kept audio does not reach back to that time (then the caller refills in place)
    private func refeedAudio(from time: CMTime) -> Bool {
        guard !stopped, !waiting, let a = audioRenderer, let lost = replay.from(time) else { return false }
        for sb in lost { a.enqueue(sb) }   // what the renderer held, whether or not it asks for more
        log(String(format: "[audio] renderer flushed by the system at %.2f s: %d buffers handed over again", time.seconds, lost.count))
        if starved { starved = false; beginFeeding() }
        pump()
        return true
    }

    /// Seconds of audio queued in the renderer ahead of the clock (diagnostics; nil when none is queued)
    var audioQueuedSeconds: Double? {
        queue.sync {
            guard audioBufferedUntil.isValid else { return nil }
            return (audioBufferedUntil - synchronizer.currentTime()).seconds
        }
    }

    /// Queue, while playing. Reports a dip of the queued audio below 0.2 s; re-armed once it is back above 0.5 s (normally 0.5–1 s is queued)
    private func noteAudioLead() {
        guard audioExpected, audioRenderer != nil, audioBufferedUntil.isValid,
              CFAbsoluteTimeGetCurrent() - clockStartedAt > 2 else { return }
        let now = synchronizer.currentTime()
        guard now >= startTime else { return }
        let lead = (audioBufferedUntil - now).seconds
        if lead > 0.5 { audioShortNoted = false; return }
        guard lead < 0.2, !audioShortNoted else { return }
        audioShortNoted = true
        let videoLead = videoBufferedUntil.isValid ? (videoBufferedUntil - now).seconds : -1
        let (count, bytes, ahead): (Int, Int, Double) = { cond.lock(); defer { cond.unlock() }
            return (bufferedCount, bufferBytes, readAheadUntil - now.seconds) }()
        let text = String(format: "audio ran short at %.1f s: %.2f s queued (video %.2f s), pending %d video / %d audio, "
                          + "read-ahead %d packets %.1f MB %.1f s", now.seconds, lead, videoLead, pendingVideo.count,
                          pendingAudio.count, count, Double(bytes) / 1e6, ahead)
        log("[audio] " + text)
        DispatchQueue.main.async { self.onAudioShort?(text) }
    }

    // MARK: Upcoming presentation time hints
    // Tell the renderer that no later frame will present before X (macOS 14.4+). With this promise the system can use its efficient direct path in full screen;
    // without it full-screen playback stutters (AVPlayer does call it, so QuickTime is smooth). Confirmed with a minimal test app.
    // Compressed frames arrive in decode order: later DTS are larger and PTS >= DTS, so this frame's DTS is a valid lower bound.
    // Software-decoded frames arrive in presentation order, so use the PTS. Promise nothing when there is no reliable time.
    private func promiseUpcomingTimes(after sb: CMSampleBuffer) {
        guard #available(macOS 14.4, *) else { return }
        let dts = CMSampleBufferGetDecodeTimeStamp(sb)
        let lower: CMTime
        if dts.isValid {
            lower = dts
        } else if CMSampleBufferGetImageBuffer(sb) != nil {
            lower = CMSampleBufferGetPresentationTimeStamp(sb)
        } else {
            return
        }
        guard lower.isValid else { return }
        videoRenderer.__expectMinimumUpcomingSampleBufferPresentationTime(lower)
    }

    /// Time can go backwards after a seek or flush; withdraw earlier promises
    private func resetUpcomingTimes() {
        guard #available(macOS 14.4, *) else { return }
        videoRenderer.__resetUpcomingSampleBufferPresentationTimeExpectations()
    }

    // MARK: System events and recovery
    // AVPlayer handles these itself; driving the renderers directly, we must too:
    // - Audio output device changed (AirPods, headphones): the audio renderer flushes itself; refeed from the current position or audio stays silent
    // - After wake or a GPU switch the video decoder needs a flush to continue (requiresFlushToResumeDecoding), or the picture freezes
    // - Decode failure / failed renderer status (damaged file): restart a little further on; give up and tell the user after repeated failures
    // All recover with an in-place seek: flush the renderers and refeed from a keyframe to the exact current position.
    private func installObservers() {
        let nc = NotificationCenter.default
        if let a = audioRenderer {
            observers.append(nc.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: a, queue: .main) { [weak self] n in
                guard let self else { return }
                let at = (n.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue ?? .invalid
                // Audio alone handed over again from the flush time; the picture keeps playing. Otherwise a refill in place
                self.queue.async {
                    let refed = self.refeedAudio(from: at)
                    DispatchQueue.main.async {
                        if refed { self.onAudioRefed?(at.seconds) }
                        else { self.recover(String(localized: "音频输出设备变了"), skipAhead: false) }
                    }
                }
            })
        }
        observers.append(nc.addObserver(forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
                                        object: videoRenderer, queue: .main) { [weak self] _ in
            guard let self, self.videoRenderer.requiresFlushToResumeDecoding else { return }
            self.recover(String(localized: "视频解码器需要重置"), skipAhead: false)
        })
        observers.append(nc.addObserver(forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: videoRenderer, queue: .main) { [weak self] n in
            let err = n.userInfo?[AVSampleBufferVideoRenderer.didFailToDecodeNotificationErrorKey] as? Error
            self?.recover(String(localized: "解码出错") + (err.map { ": \($0.localizedDescription)" } ?? ""), skipAhead: true)
        })
    }

    private func checkRendererStatus() {
        if hasVideo && videoRenderer.status == .failed {
            recover(String(localized: "视频渲染失败") + ": \(videoRenderer.error?.localizedDescription ?? "?")", skipAhead: true)
        } else if let a = audioRenderer, a.status == .failed {
            recover(String(localized: "音频渲染失败") + ": \(a.error?.localizedDescription ?? "?")", skipAhead: false)
        }
    }

    /// Main thread. Events in quick succession are coalesced; gives up after 6 within 10 s of each other
    private func recover(_ reason: String, skipAhead: Bool) {
        guard !closed, canSeek else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastRecovery > 0.5 else { return }
        recoveryStreak = now - lastRecovery < 10 ? recoveryStreak + 1 : 1
        lastRecovery = now
        log("[recover] \(reason) (#\(recoveryStreak))")
        // A second video failure right after the first: skipping ahead did not help, so the system decoder cannot take this stream.
        // Hand over to software decoding instead of skipping further (a damaged file is no worse off there).
        if skipAhead, recoveryStreak >= 2, demuxer.usesSystemDecoder, let fallback = onSystemDecoderFailed {
            closed = true   // no more recovery from this engine
            setPlaying(false)
            fallback(reason)
            return
        }
        if recoveryStreak > 6 {
            setPlaying(false)
            onRecover?(reason, true)
            return
        }
        // Decode errors: skip a bit further each time to get past the damage
        let t = currentTime + (skipAhead ? 0.5 * Double(recoveryStreak) : 0)
        seek(to: t)
        onRecover?(reason, false)
    }

    /// While playing, declare a user-initiated activity: no idle system sleep (audio-only too) and no App Nap throttling.
    /// Display sleep is handled by the video layer's preventsDisplaySleepDuringVideoPlayback.
    private func updateActivity() {
        if playing && !closed {
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                                 reason: "Media playback")
            }
        } else if let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    private func setShared(_ f: (inout Stats) -> Void) {
        cond.lock(); f(&shared); cond.unlock()
    }

    private static func shifted(_ sb: CMSampleBuffer, by d: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for k in timing.indices {
            timing[k].presentationTimeStamp = timing[k].presentationTimeStamp + d
            if timing[k].decodeTimeStamp.isValid { timing[k].decodeTimeStamp = timing[k].decodeTimeStamp + d }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sb, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }

    /// The network has made no progress for a long time: stop reading and report an error (a later seek reconnects)
    func giveUp(_ reason: String) {
        cond.lock()
        guard shared.error == nil, !readerQuit else { cond.unlock(); return }
        shared.error = reason
        shared.reconnecting = 0
        readGen += 1           // The result of the read in progress is discarded
        readerHalted = true
        demuxer.interrupt.abort = true
        cond.broadcast()
        cond.unlock()
        log("[net] 放弃: \(reason)")
    }

    // MARK: Controls

    /// Playback speed. At speeds other than 1× AC3/EAC3 are decoded to PCM instead (compressed audio cannot change speed), with pitch kept
    func setRate(_ r: Float) {
        let needPCM = r != 1 && demuxer.selection.audioPassthrough
        rate = r
        audioRenderer?.audioTimePitchAlgorithm = .spectral
        let t = currentTime
        if needPCM { reselectAudioAsPCM() }
        queue.async {
            self.wantRate = r
            if !needPCM && !self.waiting && self.wantPlaying { self.synchronizer.rate = r }
        }
        if needPCM { seek(to: t) }
    }

    /// Audio delay (seconds, positive = sound later). Takes effect when the buffer is refilled
    func setAudioDelay(_ d: Double) {
        audioDelay = d
        let t = currentTime
        queue.async { self.audioShift = CMTime(seconds: d, preferredTimescale: 48000) }
        seek(to: t)
    }

    func setPlaying(_ p: Bool) {
        playing = p
        updateActivity()
        queue.async {
            self.wantPlaying = p
            if !self.waiting { self.synchronizer.rate = p ? self.wantRate : 0 }
        }
    }

    func togglePause() { setPlaying(!playing) }

    /// The frame on screen, as the system decoded it (Dolby Vision already applied). The renderer only hands it
    /// out while the clock is stopped, so a running clock is stopped for the copy and restarted where it was.
    @available(macOS 14.4, *)
    func copyDisplayedFrame(_ done: @escaping (CVPixelBuffer?) -> Void) {
        queue.async {
            let r = self.synchronizer.rate
            if r != 0 { self.synchronizer.rate = 0 }
            let pb = self.videoRenderer.displayedPixelBuffer()
            if r != 0 { self.synchronizer.rate = r }
            DispatchQueue.main.async { done(pb) }
        }
    }

    /// Switches audio/subtitle track (stream index, -1 turns off): swaps the decoder on the read thread, then seeks in place to refill the buffer
    func selectAudio(_ index: Int32) {
        let t = currentTime
        command { [weak self] d in
            d.selectAudio(index)
            self?.noteAudioDecoder(d)
        }
        seek(to: t)
    }

    /// Passthrough audio cannot change speed or be amplified: the same track again, decoded to PCM (the caller then seeks in place)
    private func reselectAudioAsPCM() {
        command { [weak self] d in
            d.preferPassthrough = false
            if let idx = d.audio?.index { d.selectAudio(idx) }
            self?.noteAudioDecoder(d)
        }
    }

    /// Read thread, after the audio decoder was replaced. Audio is waited for only if a decoder was actually made:
    /// a track FFmpeg cannot decode leaves demuxer.audio nil, and waiting for it would keep the clock in buffering for good
    private func noteAudioDecoder(_ d: Demuxer) {
        let expected = d.audio != nil
        queue.async { self.audioExpected = expected }
    }

    func selectSubtitle(_ index: Int32) {
        let t = currentTime
        command { $0.selectSubtitle(index) }
        seek(to: t)
    }

    func selectSecondSubtitle(_ index: Int32) {
        let t = currentTime
        command { $0.selectSecondSubtitle(index) }
        seek(to: t)
    }

    func seek(to target: Double) {
        guard canSeek else { return }
        let t = min(max(0, target), max(0, duration - 0.5))
        cond.lock(); playheadOverride = t; cond.unlock()   // Takes effect at once: an immediately following seek builds on this
        onSubtitleReset?()
        queue.async {
            guard !self.stopped else { return }
            self.synchronizer.rate = 0
            self.generation += 1
            self.videoRenderer.stopRequestingMediaData()
            self.audioRenderer?.stopRequestingMediaData()
            self.videoRenderer.flush()
            self.resetUpcomingTimes()
            self.audioRenderer?.flush()
            self.replay.clear()
            self.resetGainSwitches()
            self.pendingVideo.removeAll()
            self.pendingAudio.removeAll()
            self.eof = false
            self.audioBufferedUntil = .invalid
            self.videoBufferedUntil = .invalid

            self.cond.lock()
            self.readGen += 1
            self.playheadOverride = t
            // In the same lock as the readGen increment, so the read thread cannot read old-position packets with the new gen before the seek command
            self.enqueueCommandLocked { [demuxer = self.demuxer] in demuxer.seek(to: t) }
            self.buffer.removeAll(); self.bufferHead = 0; self.bufferBytes = 0
            self.readerEOF = false
            self.readerHalted = false
            self.readAheadUntil = -.infinity
            self.retries = 0
            self.shared.buffering = true
            self.shared.targetAhead = self.limits.startAhead
            self.shared.reconnecting = 0
            self.shared.error = nil
            self.cond.unlock()

            self.startTime = CMTime(seconds: t, preferredTimescale: 90000)
            self.waiting = true
            self.resumeAhead = self.limits.startAhead
            self.stallStarted = 0
            self.starved = false
            self.beginFeeding()
            self.pump()
        }
    }
}
