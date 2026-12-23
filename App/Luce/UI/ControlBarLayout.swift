// Pure geometry calculator for the player control bar's bottom button row.
// Kept separate from AppKit views so it can be unit-tested headlessly across window widths.

import CoreGraphics

struct ControlBarLayout: Equatable {
    let volumeButton: CGRect
    let volumeSlider: CGRect
    let prev: CGRect
    let back: CGRect
    let play: CGRect
    let forward: CGRect
    let next: CGRect
    let audio: CGRect
    let sub: CGRect
    let quick: CGRect
    let pip: CGRect
    let full: CGRect

    static func compute(width: CGFloat, showTrackButtons: Bool) -> ControlBarLayout {
        let pad: CGFloat = 16
        let rowY: CGFloat = 10
        let s: CGFloat = 18
        let big: CGFloat = 26
        let skip: CGFloat = 20
        let minSep: CGFloat = 12

        let idealCGap: CGFloat = showTrackButtons ? 22 : 26
        let idealRGap: CGFloat = 18
        let centerFixed: CGFloat = showTrackButtons ? (big / 2 + skip + s) : (big / 2 + skip)
        let cGapCount: CGFloat = showTrackButtons ? 2 : 1
        let rightFixed: CGFloat = 5 * s
        let avail = width / 2 - pad - rightFixed - minSep - centerFixed
        let idealNeed = cGapCount * idealCGap + 4 * idealRGap
        let scale = idealNeed > 0 ? min(1, max(0, avail / idealNeed)) : 1
        let cGap = (idealCGap * scale).rounded(.down)
        let rGap = (idealRGap * scale).rounded(.down)

        let play = CGRect(x: ((width - big) / 2).rounded(), y: rowY, width: big, height: big)
        let back = CGRect(x: play.minX - cGap - skip, y: rowY + 3, width: skip, height: skip)
        let forward = CGRect(x: play.maxX + cGap, y: rowY + 3, width: skip, height: skip)
        let prev = CGRect(x: back.minX - cGap - s, y: rowY + 4, width: s, height: s)
        let next = CGRect(x: forward.maxX + cGap, y: rowY + 4, width: s, height: s)

        var x = width - pad - s
        let full = CGRect(x: x, y: rowY + 4, width: s, height: s); x -= s + rGap
        let pip = CGRect(x: x, y: rowY + 4, width: s, height: s); x -= s + rGap
        let quick = CGRect(x: x, y: rowY + 4, width: s, height: s); x -= s + rGap
        let sub = CGRect(x: x, y: rowY + 4, width: s, height: s); x -= s + rGap
        let audio = CGRect(x: x, y: rowY + 4, width: s, height: s)

        let volumeButton = CGRect(x: pad, y: rowY + 4, width: s, height: s)
        let centerLeft = showTrackButtons ? prev.minX : back.minX
        let sliderX = volumeButton.maxX + 8
        let maxSliderW = max(24, centerLeft - minSep - sliderX)
        let sliderW = min(90, width * 0.14, maxSliderW)
        let volumeSlider = CGRect(x: sliderX, y: rowY + 5, width: sliderW, height: 16)

        return ControlBarLayout(
            volumeButton: volumeButton,
            volumeSlider: volumeSlider,
            prev: prev,
            back: back,
            play: play,
            forward: forward,
            next: next,
            audio: audio,
            sub: sub,
            quick: quick,
            pip: pip,
            full: full
        )
    }
}
