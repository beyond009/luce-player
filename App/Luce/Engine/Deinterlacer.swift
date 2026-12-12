// Deinterlacing for the software decode path: libavfilter's bwdif (LGPL, NEON-optimised).
//
// mode=send_field outputs one frame per field, so 25i becomes 50p and motion stays smooth.
// deint=interlaced only touches frames the decoder flags as interlaced; progressive frames (film DVDs,
// mixed broadcasts) pass through once, unchanged. The graph is built from the first frame and rebuilt
// when the frame size or format changes, or after a seek (reset()).

import Foundation

/// Set by the app from the "deinterlace" setting: interlaced video goes to the software path and through bwdif
var deinterlaceEnabled = true

final class Deinterlacer {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var src: UnsafeMutablePointer<AVFilterContext>?
    private var sink: UnsafeMutablePointer<AVFilterContext>?
    private var key = ""
    private var failed = false              // the graph could not be built: frames pass through untouched
    private let inTimeBase: AVRational
    private let out = av_frame_alloc()!
    /// Time base of the frames that come out (bwdif halves it in field mode)
    private(set) var outTimeBase: AVRational

    init(timeBase: AVRational) {
        inTimeBase = timeBase
        outTimeBase = timeBase
    }

    deinit {
        avfilter_graph_free(&graph)
        var f: UnsafeMutablePointer<AVFrame>? = out
        av_frame_free(&f)
    }

    /// Drops the graph (and the fields it holds); the next frame builds a new one
    func reset() {
        avfilter_graph_free(&graph)
        src = nil; sink = nil; key = ""
    }

    /// Feeds a decoded frame (nil at the end of the stream) and hands every frame that comes out to `emit`,
    /// which must not keep the frame after it returns
    func filter(_ frame: UnsafeMutablePointer<AVFrame>?, emit: (UnsafeMutablePointer<AVFrame>) -> Void) {
        if failed {
            if let frame { emit(frame) }
            return
        }
        if let frame {
            let k = "\(frame.pointee.width)x\(frame.pointee.height)-\(frame.pointee.format)"
            if graph == nil || k != key {
                if graph != nil { drain(emit) }   // what the old graph still holds
                guard build(frame) else {
                    failed = true
                    outTimeBase = inTimeBase
                    emit(frame)
                    return
                }
                key = k
            }
            guard av_buffersrc_add_frame_flags(src, frame, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)) >= 0 else { return }
        } else {
            guard graph != nil else { return }
            _ = av_buffersrc_add_frame_flags(src, nil, 0)
        }
        while av_buffersink_get_frame(sink, out) >= 0 {
            emit(out)
            av_frame_unref(out)
        }
    }

    private func drain(_ emit: (UnsafeMutablePointer<AVFrame>) -> Void) {
        _ = av_buffersrc_add_frame_flags(src, nil, 0)
        while av_buffersink_get_frame(sink, out) >= 0 {
            emit(out)
            av_frame_unref(out)
        }
        reset()
    }

    private func build(_ f: UnsafeMutablePointer<AVFrame>) -> Bool {
        reset()
        guard let g = avfilter_graph_alloc() else { return false }
        graph = g
        let sar = f.pointee.sample_aspect_ratio
        let args = "video_size=\(f.pointee.width)x\(f.pointee.height):pix_fmt=\(f.pointee.format)"
            + ":time_base=\(inTimeBase.num)/\(inTimeBase.den)"
            + ":pixel_aspect=\(max(sar.num, 0))/\(max(sar.den, 1))"
            // Colour tags as well, or buffersrc warns that every frame "changes properties on the fly"
            + ":colorspace=\(f.pointee.colorspace.rawValue):range=\(f.pointee.color_range.rawValue)"
            + ":chroma_location=\(f.pointee.chroma_location.rawValue)"
        var deint: UnsafeMutablePointer<AVFilterContext>?
        guard avfilter_graph_create_filter(&src, avfilter_get_by_name("buffer"), "in", args, nil, g) >= 0,
              avfilter_graph_create_filter(&deint, avfilter_get_by_name("bwdif"), "deint",
                                           "mode=send_field:parity=auto:deint=interlaced", nil, g) >= 0,
              avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", nil, nil, g) >= 0,
              avfilter_link(src, 0, deint, 0) >= 0,
              avfilter_link(deint, 0, sink, 0) >= 0,
              avfilter_graph_config(g, nil) >= 0 else {
            print("[deinterlace] could not build the bwdif graph for \(args)")
            reset()
            return false
        }
        outTimeBase = av_buffersink_get_time_base(sink)
        return true
    }
}
