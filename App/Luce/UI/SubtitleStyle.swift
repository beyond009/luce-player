// Subtitle style (Settings → Audio & Subtitles, or ⌥= ⌥- ⌥↑ ⌥↓ ⌥0 while playing): size, colour, look, position. Applies at once.
// - Text subtitles (SRT / WebVTT / mov_text…): everything
// - ASS: size and position only (colours, outline and fonts are the subtitle author's design); position only upwards
// - Bitmap subtitles (PGS / VobSub): size and position

import AppKit

struct SubtitleStyle: Equatable {
    enum Look: String, CaseIterable { case shadow, outline, box }

    var scale: Double   // Font-size factor, 1 = default (4.5% of the picture height)
    var color: String   // id in SubtitleStyle.colors
    var look: Look
    var raise: Double   // Distance from the subtitle baseline to the picture bottom, as a percentage of the picture height

    static let scaleKey = "subtitleScale", colorKey = "subtitleColor", lookKey = "subtitleLook", raiseKey = "subtitleRaise"
    static let defaultRaise = 6.0

    /// Size: 50 %…300 %. Position: % of the picture height between the picture's bottom edge and the subtitle's;
    /// negative values put the subtitle below the picture, in the black bar (clamped to the window)
    static let scaleRange = 0.5...3.0
    static let raiseRange = -20.0...60.0
    static let scaleStep = 0.05, raiseStep = 1.0   // keyboard: 2 steps of size, 2 % of position per press
    static var colors: [(id: String, title: String, color: NSColor)] {
        [("white", String(localized: "白色"), .white),
         ("yellow", String(localized: "黄色"), NSColor(red: 1, green: 0.9, blue: 0.25, alpha: 1)),
         ("gray", String(localized: "浅灰"), NSColor(white: 0.82, alpha: 1)),
         ("cyan", String(localized: "青色"), NSColor(red: 0.45, green: 0.9, blue: 1, alpha: 1))]
    }
    static func lookTitle(_ l: Look) -> String {
        switch l {
        case .shadow: return String(localized: "阴影")
        case .outline: return String(localized: "黑色描边")
        case .box: return String(localized: "半透明底框")
        }
    }

    static var current: SubtitleStyle {
        let d = UserDefaults.standard
        let s = d.double(forKey: scaleKey)
        let r = d.object(forKey: raiseKey) == nil ? defaultRaise : d.double(forKey: raiseKey)
        return SubtitleStyle(scale: s > 0 ? min(max(s, scaleRange.lowerBound), scaleRange.upperBound) : 1,
                             color: d.string(forKey: colorKey) ?? "white",
                             look: Look(rawValue: d.string(forKey: lookKey) ?? "") ?? .shadow,
                             raise: min(max(r, raiseRange.lowerBound), raiseRange.upperBound))
    }

    // MARK: Adjusting (keyboard / menu / settings sliders all write UserDefaults; the player redraws on change)

    static func setScale(_ v: Double) {
        let q = (v / scaleStep).rounded() * scaleStep
        UserDefaults.standard.set(min(max(q, scaleRange.lowerBound), scaleRange.upperBound), forKey: scaleKey)
    }
    static func setRaise(_ v: Double) {
        UserDefaults.standard.set(min(max(v.rounded(), raiseRange.lowerBound), raiseRange.upperBound), forKey: raiseKey)
    }
    static func resetSizeAndPosition() {
        UserDefaults.standard.set(1.0, forKey: scaleKey)
        UserDefaults.standard.set(defaultRaise, forKey: raiseKey)
    }

    var scaleText: String { "\(Int((scale * 100).rounded()))%" }
    var raiseText: String {
        let r = Int(raise.rounded())
        if r == Int(Self.defaultRaise) { return String(localized: "离底部 \(r)% (默认)") }
        return r >= 0 ? String(localized: "离底部 \(r)%") : String(localized: "画面下方 \(-r)%")
    }

    /// Bitmap subtitle (PGS / VobSub) frame after size and position: scaled around its bottom centre and moved with
    /// the position setting. Subtitles in the upper half (signs, top-positioned lines) scale around their top edge and stay put.
    /// Coordinates are the view's (origin bottom left); `picture` is the visible picture.
    func placeBitmap(_ f: CGRect, picture: CGRect) -> CGRect {
        guard scale != 1 || raise != Self.defaultRaise, picture.height > 0 else { return f }
        let w = f.width * scale, h = f.height * scale
        if f.midY >= picture.midY {
            return CGRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h)
        }
        let dy = picture.height * (raise - Self.defaultRaise) / 100
        return CGRect(x: f.midX - w / 2, y: f.minY + dy, width: w, height: h)
    }

    var nsColor: NSColor { Self.colors.first { $0.id == color }?.color ?? .white }

    /// libass line_position (0 = no move, 100 = to the top): only settings higher than the default take effect;
    /// below the default, ASS subtitles keep the file's own margins (not pushed to the very bottom)
    var assLinePosition: Double { max(0, raise - Self.defaultRaise) }
}
