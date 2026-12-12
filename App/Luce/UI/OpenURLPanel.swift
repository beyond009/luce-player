// "Open URL…" dialog and recently opened network addresses

import AppKit

enum URLHistory {
    private static let key = "urlHistory"
    private static let maxEntries = 30

    static var items: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func add(_ url: URL) {
        if RemotePlayback.shared.isRemote(url) { return }   // Server playback URLs carry a token and are not recorded
        let s = NetSource.withoutPassword(url.absoluteString)   // passwords are not kept; type them again
        var list = items.filter { $0 != s }
        list.insert(s, at: 0)
        UserDefaults.standard.set(Array(list.prefix(maxEntries)), forKey: key)
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

enum OpenURLPanel {
    static func run(for window: NSWindow?, completion: @escaping (URL) -> Void) {
        let a = NSAlert()
        a.messageText = String(localized: "打开网络地址")
        a.informativeText = String(localized: """
            支持 http(s)、ftp、rtsp、rtmp 直链和 smb://服务器/共享/路径。
            需要登录的 http 地址可以写成 http://用户名:密码@服务器/…；smb 会弹出系统登录框。
            """)
        let box = NSComboBox(frame: NSRect(x: 0, y: 0, width: 480, height: 26))
        box.addItems(withObjectValues: URLHistory.items)
        box.numberOfVisibleItems = 12
        box.completes = true
        box.usesDataSource = false
        // Prefill with a URL from the clipboard, otherwise the most recent one
        if let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           s.contains("://"), NetSource.parse(s) != nil {
            box.stringValue = s
        } else {
            box.stringValue = URLHistory.items.first ?? ""
        }
        a.accessoryView = box
        a.addButton(withTitle: String(localized: "打开"))
        a.addButton(withTitle: String(localized: "取消"))
        if !URLHistory.items.isEmpty { a.addButton(withTitle: String(localized: "清除记录")) }
        a.window.initialFirstResponder = box

        let handle: (NSApplication.ModalResponse) -> Void = { r in
            if r == .alertThirdButtonReturn { URLHistory.clear(); return }
            guard r == .alertFirstButtonReturn else { return }
            guard let u = NetSource.parse(box.stringValue) else {
                let e = NSAlert()
                e.messageText = String(localized: "无法识别这个地址")
                e.informativeText = box.stringValue
                e.runModal()
                return
            }
            completion(u)
        }
        if let w = window, w.isVisible { a.beginSheetModal(for: w, completionHandler: handle) } else { handle(a.runModal()) }
    }
}
