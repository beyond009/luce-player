// 字幕样式 (设置 → 音频和字幕): 字号、颜色、效果、位置。改了立即生效。
// - 文本字幕 (SRT / WebVTT / mov_text 等): 全部生效
// - ASS 特效字幕: 只用字号和位置 (颜色、描边、字体按字幕文件自己的样式, 那是制作者设计好的)
// - 图形字幕 (PGS / VobSub): 不变

import AppKit

struct SubtitleStyle: Equatable {
    enum Look: String, CaseIterable { case shadow, outline, box }

    var scale: Double   // 字号倍数, 1 = 默认 (画面高度的 4.5%)
    var color: String   // SubtitleStyle.colors 里的 id
    var look: Look
    var raise: Double   // 字幕底边离画面底边的距离, 占画面高度的百分比

    static let scaleKey = "subtitleScale", colorKey = "subtitleColor", lookKey = "subtitleLook", raiseKey = "subtitleRaise"
    static let defaultRaise = 6.0

    static let scales: [Double] = [0.75, 1, 1.25, 1.5, 2]
    static let raises: [Double] = [2, 6, 10, 15, 20, 30]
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
        return SubtitleStyle(scale: scales.contains(s) ? s : 1,
                             color: d.string(forKey: colorKey) ?? "white",
                             look: Look(rawValue: d.string(forKey: lookKey) ?? "") ?? .shadow,
                             raise: min(40, max(0, r)))
    }

    var nsColor: NSColor { Self.colors.first { $0.id == color }?.color ?? .white }

    /// libass 的 line_position (0 = 不移动, 100 = 移到顶部): 只让比默认位置更高的设置生效,
    /// 低于默认时 ASS 字幕保持文件自己的边距 (不会贴到画面最底下)
    var assLinePosition: Double { max(0, raise - Self.defaultRaise) }
}
