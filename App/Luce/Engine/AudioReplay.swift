// The audio most recently handed to the renderer, kept so it can be handed over again.
// When the system flushes the audio renderer by itself (AirPods or another output reconnecting, the output format
// changing), AVSampleBufferAudioRendererWasFlushedAutomatically gives the time from which audio was lost: the app is
// to enqueue again from there. Doing that for the audio alone leaves the picture and the clock running.

import CoreMedia

struct AudioReplay {
    /// Kept: everything not yet heard at the clock time, plus this margin behind it
    var margin: Double = 0.5
    private var buffers: [CMSampleBuffer] = []

    /// now: the playback clock (what ends before now - margin is dropped)
    mutating func append(_ sb: CMSampleBuffer, now: CMTime) {
        buffers.append(sb)
        guard now.isValid else { return }
        let cut = now - CMTime(seconds: margin, preferredTimescale: 48000)
        if let k = buffers.firstIndex(where: { Self.end($0) > cut }), k > 0 { buffers.removeFirst(k) }
        if buffers.count > 2000 { buffers.removeFirst(buffers.count - 2000) }   // a clock that is not running
    }

    mutating func clear() { buffers.removeAll() }

    /// The buffers still to be heard at `time` (the first may start a little before it), or nil when what is kept
    /// does not reach back that far
    func from(_ time: CMTime) -> [CMSampleBuffer]? {
        guard time.isValid, let first = buffers.first else { return nil }
        guard CMSampleBufferGetPresentationTimeStamp(first) <= time else { return nil }
        return buffers.filter { Self.end($0) > time }
    }

    static func end(_ sb: CMSampleBuffer) -> CMTime {
        CMSampleBufferGetPresentationTimeStamp(sb) + CMSampleBufferGetDuration(sb)
    }
}
