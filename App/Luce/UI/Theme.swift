// Luce's colours, shared with the app icon (scripts/make_icon.swift) and the website:
//   apricot oklch(0.83 0.09 68), rose oklch(0.71 0.13 8), violet oklch(0.65 0.12 312).
// Values are Display P3. Selection, library progress and checkmarks keep the system accent colour.

import AppKit
import SwiftUI

enum Palette {
    static let apricot = NSColor(displayP3Red: 0.905, green: 0.748, blue: 0.559, alpha: 1)
    static let rose = NSColor(displayP3Red: 0.844, green: 0.510, blue: 0.575, alpha: 1)
    static let violet = NSColor(displayP3Red: 0.630, green: 0.481, blue: 0.750, alpha: 1)

    /// Library badges: the same hues, darker so the white label reads well
    static let badgeDV = Color(.displayP3, red: 0.499, green: 0.353, blue: 0.613)
    static let badgeHDR10 = Color(.displayP3, red: 0.678, green: 0.470, blue: 0.274)
    static let badgeHLG = Color(.displayP3, red: 0.324, green: 0.501, blue: 0.653)
}
