import AppKit

/// "Copy Diagnostics": a plain-text report the user can paste into a GitHub issue. Built only when asked for and
/// never sent anywhere by Luce. It holds no file names, paths, addresses or account details.
enum Diagnostics {
    /// Shown with the report so people know what they are pasting
    /// Times in the report: 24-hour and plain ASCII (localized times can hold narrow spaces that paste badly)
    static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    static let issuesURL = URL(string: "https://github.com/beyond009/luce-player/issues/new/choose")!

    static func report(player: PlayerWindowController?) -> String {
        var out = ["Luce diagnostics", ""]
        out += system()
        out.append("")
        if let p = player, let playback = p.diagnostics() {
            out += playback
        } else {
            out.append("Nothing playing")
        }
        let hangs = HangWatch.shared.recent
        if !hangs.isEmpty {
            out += ["", "Unresponsive moments (main thread blocked over \(Int(HangWatch.threshold)) s):"] + hangs.map { "  " + $0 }
        }
        return out.joined(separator: "\n")
    }

    private static func system() -> [String] {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let mem = ProcessInfo.processInfo.physicalMemory >> 30
        var lines = [
            "Luce \(version) (\(build))",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Mac \(sysctl("hw.model")) · \(sysctl("machdep.cpu.brand_string")) · \(mem) GB",
            "Language \(Locale.preferredLanguages.first ?? "?")",
        ]
        var settings = ["hardware decoding \(Prefs.hardwareDecode ? "on" : "off")",
                        "deinterlace \(Prefs.deinterlace ? "on" : "off")"]
        if #available(macOS 26.0, *) { settings.append("HDR output \(Prefs.hdrOutput ? "on" : "off")") }
        lines.append("Settings: " + settings.joined(separator: ", "))
        for (k, s) in NSScreen.screens.enumerated() {
            let size = s.frame.size, scale = s.backingScaleFactor
            lines.append(String(format: "Display %d: %@, %.0fx%.0f @%.0fx, EDR %.2f (max %.2f)%@", k + 1, s.localizedName,
                                size.width, size.height, scale, s.maximumExtendedDynamicRangeColorComponentValue,
                                s.maximumPotentialExtendedDynamicRangeColorComponentValue, k == 0 ? ", main" : ""))
        }
        return lines
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buf)
    }
}
