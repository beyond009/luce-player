// 播放引擎:
// 视频 -> AVSampleBufferVideoRenderer (系统硬件解码 + 原生 HDR / 杜比视界处理)
// 音频 -> AVSampleBufferAudioRenderer
// 两者挂在同一个 AVSampleBufferRenderSynchronizer 上, 以音频时钟为准。
//
// 两个线程:
// - 读取线程: 调 demuxer.readPacket() (可能因为网络阻塞), 读到的包放进预读缓冲。
//   跳转、换音轨等对 demuxer 的操作都以命令的形式交给它执行。
// - 送数据队列 (queue): 从预读缓冲取包送给渲染器, 不会被网络卡住;
//   数据跟不上时暂停时钟 (缓冲中), 攒够了再继续。
// 公开方法可以在主线程调用。

import AVFoundation
import CoreMedia

final class PlaybackEngine {
    let demuxer: Demuxer
    let videoRenderer: AVSampleBufferVideoRenderer
    let audioRenderer: AVSampleBufferAudioRenderer?
    let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "playback.feed", qos: .userInitiated)

    /// 预读上限: 网络来源多读一些, 抵消网速波动
    struct Limits {
        var maxAhead: Double          // 最多预读多少秒
        var maxBytes: Int             // 预读缓冲最多占多少内存
        var startAhead: Double        // 开始/跳转后, 攒够多少秒再开始播放
        var resumeAhead: Double       // 卡顿后, 攒够多少秒再继续
        static let local = Limits(maxAhead: 10, maxBytes: 256 << 20, startAhead: 0, resumeAhead: 0.5)
        static let network = Limits(maxAhead: 60, maxBytes: 400 << 20, startAhead: 1.5, resumeAhead: 5)
    }
    let limits: Limits

    // MARK: 读取线程和送数据队列共享的状态 (cond 保护)
    private let cond = NSCondition()
    private var buffer: [Packet?] = []
    private var bufferHead = 0
    private var bufferBytes = 0
    private var readGen = 0                 // 每次跳转加 1, 旧的读取结果作废
    private var commands: [() -> Void] = []
    private var commandsIssued = 0          // 发出的命令批次 / 读取线程已取走的批次: 用来判断读取是否卡住
    private var commandsTaken = 0
    private var readerEOF = false
    private var readerHalted = false        // 网络放弃了: 不再读, 但也不当作播完 (时钟停在缓冲状态)
    private var readerQuit = false
    private var readAheadUntil = -Double.infinity   // 已读到的最远视频时间 (纯音频时为音频时间, 秒)
    private var playheadOverride: Double? = 0      // 时钟启动前, 当作当前播放位置 (时钟还停在跳转前的位置)
    private var retries = 0
    private var shared = Stats()

    /// 给界面显示的状态
    struct Stats {
        var buffering = true          // 正在等数据 (开始、跳转或卡顿后)
        var stalls = 0                // 播放中卡顿次数
        var aheadSeconds = 0.0        // 预读了多少秒
        var targetAhead = 0.0         // 等数据时, 攒够多少秒开始播放
        var bufferedBytes = 0
        var bytesRead: Int64 = 0      // 累计读到的字节 (算下载速度)
        var reconnecting = 0          // > 0: 正在第 N 次重连
        var error: String?            // 重连也失败, 放弃了
    }
    var stats: Stats {
        cond.lock(); defer { cond.unlock() }
        var s = shared
        s.aheadSeconds = max(0, readAheadUntil - playhead)
        s.bufferedBytes = bufferBytes
        return s
    }

    // MARK: 以下只在 queue 上访问
    private var pendingVideo: [CMSampleBuffer] = []
    private var pendingAudio: [CMSampleBuffer] = []
    private var eof = false
    private var generation = 0          // 每次跳转/停止加 1, 作废旧的回调
    private var waiting = true          // 等数据: 时钟停着, 攒够了再启动
    private var resumeAhead: Double
    private var startTime: CMTime = .zero
    private var audioBufferedUntil: CMTime = .invalid
    private var videoBufferedUntil: CMTime = .invalid
    private var audioExpected: Bool     // 当前选了音轨 (避免在这个线程读 demuxer.audio)
    private var stallStarted: CFAbsoluteTime = 0
    private var clockStartedAt: CFAbsoluteTime = 0   // 最近一次启动时钟的时刻
    private var wantPlaying = true
    private var wantRate: Float = 1
    private var audioShift = CMTime.zero   // 音频延迟: 正值 = 声音晚于画面
    private var stopped = false
    private var starved = false         // 暂时没有数据可给: 已停止渲染器的"要数据"回调 (否则它会不停回调, 空转占满 CPU)
    // Counted on the engine queue, read by the info panel on the main thread: behind a lock
    private let countLock = NSLock()
    private var _videoEnqueued = 0, _audioEnqueued = 0
    var videoEnqueued: Int { countLock.withLock { _videoEnqueued } }
    var audioEnqueued: Int { countLock.withLock { _audioEnqueued } }

    // 主线程状态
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

    /// 字幕回调 (主线程)
    var onSubtitle: ((SubEvent) -> Void)?
    var onSubtitleReset: (() -> Void)?

    var duration: Double { demuxer.info.duration }
    /// 时长未知 (直播) 时不能拖动
    var canSeek: Bool { duration > 0 }
    /// 当前播放位置。跳转后时钟还没在新位置走起来时, 返回跳转目标 (连续快速跳转要以它为准)
    var currentTime: Double {
        cond.lock(); defer { cond.unlock() }
        return playhead
    }
    /// 时钟的原始读数 (setRate(_:time:) 后有一小段时间还是旧值)
    private var clockTime: Double {
        let t = synchronizer.currentTime().seconds
        return t.isFinite ? t : 0
    }
    var isAtEnd: Bool { queue.sync { eof && pendingVideo.isEmpty && (hasVideo || pendingAudio.isEmpty) } }
    /// false: 纯音频文件, 只用音频渲染器, 时钟不等视频帧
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
            let needPCM = v > 1 && demuxer.audio?.passthrough == true
            let t = currentTime
            if needPCM {
                command { d in
                    d.preferPassthrough = false
                    if let idx = d.audio?.index { d.selectAudio(idx) }
                }
            }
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
    private static func amplified(_ sb: CMSampleBuffer, by gain: Float) -> CMSampleBuffer? {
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
        audioExpected = demuxer.audio != nil
        audioRenderer = demuxer.audioTracks.isEmpty ? nil : AVSampleBufferAudioRenderer()
        synchronizer.addRenderer(videoRenderer)
        if let a = audioRenderer { synchronizer.addRenderer(a) }
        installObservers()
    }

    /// 开始播放; at > 0 时从该位置开始 (续播)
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
        // 安全网: 渲染器"就绪但暂时没给数据"时不一定会再回调, 定时补一次; 同时检查卡顿
        pumpTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.pump() }
            self.checkRendererStatus()
        }
        updateActivity()
    }

    /// 停止并释放渲染器上的数据, 之后这个引擎不能再用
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
        demuxer.interrupt.abort = true   // 打断正在进行的网络读取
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
            self.gainObservers.forEach { self.synchronizer.removeTimeObserver($0) }
            self.gainObservers.removeAll()
            self.pendingVideo.removeAll()
            self.pendingAudio.removeAll()
        }
    }

    // MARK: 读取线程

    /// 交给读取线程执行的 demuxer 操作 (按顺序)。
    private func command(_ c: @escaping (Demuxer) -> Void) {
        cond.lock()
        enqueueCommandLocked { [demuxer] in c(demuxer) }
        cond.unlock()
    }

    /// 调用时持有 cond。正在进行的读取一般很快结束, 让它正常读完;
    /// 0.5 秒后命令还没被取走, 说明读取卡在网络上, 才打断它。
    /// (立刻打断会让 Matroska 解封装器在一个簇读到一半时出错, 进入重新同步, 之后状态不可靠)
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
    /// 调用时持有 cond
    private var playhead: Double { playheadOverride ?? clockTime }

    /// 调用时持有 cond
    private var bufferFull: Bool {
        guard bufferedCount > 0 else { return false }
        return bufferBytes >= limits.maxBytes || readAheadUntil - playhead >= limits.maxAhead
    }

    private func readLoop() {
        while true {
            cond.lock()
            while !readerQuit && commands.isEmpty && (readerEOF || readerHalted || bufferFull) {
                // 播放进度在走, 预读量会变少: 定时醒来重新判断
                cond.wait(until: Date(timeIntervalSinceNow: 0.25))
            }
            if readerQuit { cond.unlock(); return }
            let cmds = commands
            commands.removeAll()
            if !cmds.isEmpty { demuxer.interrupt.abort = false; commandsTaken = commandsIssued }
            cond.unlock()

            if !cmds.isEmpty {
                for c in cmds { c() }
                continue   // 期间可能来了新命令, 先重新判断
            }

            cond.lock()
            let gen = readGen
            cond.unlock()
            let p = demuxer.readPacket()
            let err = demuxer.readError
            let total = demuxer.bytesRead

            cond.lock()
            shared.bytesRead = total
            guard gen == readGen, !readerQuit else { cond.unlock(); continue }   // 期间跳转过, 这个结果作废
            if let p {
                retries = 0
                shared.reconnecting = 0
                append(p)
                cond.unlock()
                continue
            }
            if err == AVERROR_EXIT_ { cond.unlock(); continue }   // 被命令打断, 下一轮执行命令
            let premature = demuxer.isNetwork && err == AVERROR_EOF_ && demuxer.endedEarly
            if err == AVERROR_EOF_ && !premature {
                readerEOF = true
                cond.unlock()
                continue
            }
            // 网络错误, 或者网络来源在结尾之前就"读完了" (连接被断开): 等一下, 从读到的位置重新跳转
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
            cond.wait(until: Date(timeIntervalSinceNow: Double(retries)))   // 1, 2, 3… 秒后重试; 跳转/关闭会提前叫醒
            let stillSame = gen == readGen && !readerQuit && commands.isEmpty
            cond.unlock()
            if stillSame { demuxer.reconnect(at: resumeAt) }
        }
    }

    /// 调用时持有 cond
    private func append(_ p: Packet) {
        let wasEmpty = bufferedCount == 0
        if bufferHead > 256 && bufferHead * 2 > buffer.count { buffer.removeFirst(bufferHead); bufferHead = 0 }
        buffer.append(p)
        bufferBytes += Self.cost(p)
        switch p {
        case .video(let sb):
            let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if t.isFinite && t > readAheadUntil { readAheadUntil = t }
        case .audio(let bufs) where !hasVideo:   // 纯音频: 预读进度按音频算, 否则永远等不到开播
            if let sb = bufs.last {
                let t = (CMSampleBufferGetPresentationTimeStamp(sb) + CMSampleBufferGetDuration(sb)).seconds
                if t.isFinite && t > readAheadUntil { readAheadUntil = t }
            }
        default: break
        }
        if wasEmpty { queue.async { self.pump() } }
    }

    /// 送数据队列取包 (不阻塞)
    private func takePacket() -> (Packet?, eof: Bool) {
        cond.lock(); defer { cond.unlock() }
        guard bufferedCount > 0, let p = buffer[bufferHead] else { return (nil, readerEOF) }
        buffer[bufferHead] = nil   // 释放引用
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
        if let ib = CMSampleBufferGetImageBuffer(sb) {   // 软件解码出来的画面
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

    // MARK: 送数据

    private func beginFeeding() {
        let gen = generation
        // 纯音频不向视频渲染器要数据 (它一直"就绪", 回调会空转)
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

    /// 从预读缓冲取包分发给两个渲染器: 哪边缺数据就继续取; 任一边积压超过上限就先停。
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
                // 有新数据时 append() 会再调 pump 重新开始; 渲染器里剩下的由定时器补送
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

    /// 启动/暂停时钟: 等数据时攒够了再启动; 播放中数据断了就暂停 (缓冲中)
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
        // 时钟已经在新位置走起来了: 不再用跳转目标代替当前位置
        cond.lock()
        if playheadOverride != nil {
            let c = clockTime, st = startTime.seconds
            if c >= st - 0.05 && c < st + 1.5 { playheadOverride = nil }
        }
        cond.unlock()
        // 播放中: 渲染器里的数据快播完了, 后面又没有新数据 -> 暂停等缓冲
        guard !eof, wantPlaying else { return }
        // setRate(_:time:) 之后 currentTime() 有一小段时间还是旧值 (例如往回跳转后仍是跳转前的时间):
        // 启动后 1 秒内不判断, 早于起点的读数也不算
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
            observers.append(nc.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: a, queue: .main) { [weak self] _ in
                self?.recover(String(localized: "音频输出设备变了"), skipAhead: false)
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

    /// 网络一直没有进展: 放弃读取并报错 (之后跳转会重新连接)
    func giveUp(_ reason: String) {
        cond.lock()
        guard shared.error == nil, !readerQuit else { cond.unlock(); return }
        shared.error = reason
        shared.reconnecting = 0
        readGen += 1           // 正在进行的读取结果作废
        readerHalted = true
        demuxer.interrupt.abort = true
        cond.broadcast()
        cond.unlock()
        log("[net] 放弃: \(reason)")
    }

    // MARK: 控制

    /// 播放速度。非 1 倍速时 AC3/EAC3 改为解码成 PCM (压缩音频不能变速), 并保持音调不变
    func setRate(_ r: Float) {
        let needPCM = r != 1 && demuxer.audio?.passthrough == true
        rate = r
        audioRenderer?.audioTimePitchAlgorithm = .spectral
        let t = currentTime
        if needPCM {
            command { d in
                d.preferPassthrough = false
                if let idx = d.audio?.index { d.selectAudio(idx) }
            }
        }
        queue.async {
            self.wantRate = r
            if !needPCM && !self.waiting && self.wantPlaying { self.synchronizer.rate = r }
        }
        if needPCM { seek(to: t) }
    }

    /// 音频延迟 (秒, 正值 = 声音更晚)。重新填充缓冲后生效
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

    /// 切换音轨/字幕轨 (流序号, -1 关闭): 在读取线程上换解码器, 然后原地跳转一次重新填充缓冲
    func selectAudio(_ index: Int32) {
        let t = currentTime
        command { $0.selectAudio(index) }
        queue.async { self.audioExpected = index >= 0 }
        seek(to: t)
    }

    func selectSubtitle(_ index: Int32) {
        let t = currentTime
        command { $0.selectSubtitle(index) }
        seek(to: t)
    }

    func seek(to target: Double) {
        guard canSeek else { return }
        let t = min(max(0, target), max(0, duration - 0.5))
        cond.lock(); playheadOverride = t; cond.unlock()   // 立刻生效: 紧接着再跳转时以这里为基准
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
            self.resetGainSwitches()
            self.pendingVideo.removeAll()
            self.pendingAudio.removeAll()
            self.eof = false
            self.audioBufferedUntil = .invalid
            self.videoBufferedUntil = .invalid

            self.cond.lock()
            self.readGen += 1
            self.playheadOverride = t
            // 和 readGen 加 1 在同一把锁里, 保证读取线程不会在跳转命令之前用新的 gen 读到旧位置的包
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
