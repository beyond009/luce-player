// 网络来源: 识别网络地址、FFmpeg 的网络选项、可中断的阻塞读取、SMB 共享挂载。
//
// http/https/ftp/rtsp/rtmp 直接交给 FFmpeg 读。
// smb:// 先用系统 (NetFS, 和 Finder“连接服务器”相同) 挂载共享, 再按本地文件打开:
// 这样同文件夹连续播放、外挂字幕都照常可用, 只是按网络来源加大缓冲。

import CFNetwork
import Foundation
import NetFS

// FFmpeg 的错误码宏 (FFERRTAG) Swift 里用不了, 手工算
private func fferrtag(_ a: Character, _ b: Character, _ c: Character, _ d: Character) -> Int32 {
    let v = UInt32(a.asciiValue!) | UInt32(b.asciiValue!) << 8 | UInt32(c.asciiValue!) << 16 | UInt32(d.asciiValue!) << 24
    return -Int32(bitPattern: v)
}
let AVERROR_EOF_ = fferrtag("E", "O", "F", " ")
let AVERROR_EXIT_ = fferrtag("E", "X", "I", "T")

func ffErrorString(_ code: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 256)
    av_strerror(code, &buf, buf.count)
    return String(cString: buf)
}

/// FFmpeg 阻塞 I/O 的中断开关。FFmpeg 在等待网络时会反复调用回调, 回调返回 1 就放弃当前操作。
/// abort: 关闭/跳转时让正在进行的读取立刻返回; deadline: 打开阶段的总超时。
final class IOInterrupt {
    private let lock = NSLock()
    private var _abort = false
    private var deadline: CFAbsoluteTime = 0
    private var _timedOut = false

    var abort: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _abort }
        set { lock.lock(); _abort = newValue; lock.unlock() }
    }
    /// 最近一次中断是不是因为超时
    var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return _timedOut }

    func setDeadline(_ seconds: Double?) {
        lock.lock()
        deadline = seconds.map { CFAbsoluteTimeGetCurrent() + $0 } ?? 0
        _timedOut = false
        lock.unlock()
    }

    fileprivate func check() -> Int32 {
        lock.lock(); defer { lock.unlock() }
        if _abort { return 1 }
        if deadline > 0 && CFAbsoluteTimeGetCurrent() > deadline { _timedOut = true; return 1 }
        return 0
    }

    /// 交给 AVFormatContext.interrupt_callback。opaque 不持有引用: 由 Demuxer 持有本对象, 保证比 FFmpeg 上下文活得久
    var callback: AVIOInterruptCB {
        AVIOInterruptCB(callback: { opaque in
            guard let opaque else { return 0 }
            return Unmanaged<IOInterrupt>.fromOpaque(opaque).takeUnretainedValue().check()
        }, opaque: Unmanaged.passUnretained(self).toOpaque())
    }
}

enum NetSource {
    /// FFmpeg 直接读取的协议
    static let streamSchemes: Set<String> = ["http", "https", "ftp", "rtsp", "rtsps", "rtmp", "rtmps", "rtmpt", "mms", "mmsh", "udp", "rtp", "srt"]
    /// 先挂载再按本地文件打开的协议
    static let mountSchemes: Set<String> = ["smb", "cifs", "afp", "nfs"]

    static func isSupported(_ url: URL) -> Bool {
        guard let s = url.scheme?.lowercased() else { return false }
        return url.isFileURL || streamSchemes.contains(s) || mountSchemes.contains(s)
    }

    static func needsMount(_ url: URL) -> Bool { mountSchemes.contains(url.scheme?.lowercased() ?? "") }

    /// 把用户输入变成 URL: 去掉空白, 没写协议的当 http
    static func parse(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("/") || t.hasPrefix("~") { return URL(fileURLWithPath: (t as NSString).expandingTildeInPath) }
        if !t.contains("://") { t = "http://" + t }
        // 允许粘贴带空格/中文的地址
        let u = URL(string: t) ?? t.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap { URL(string: $0) }
        guard let u, u.host != nil || u.isFileURL, isSupported(u) else { return nil }
        return u
    }

    /// 显示用: 去掉密码
    static func displayString(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        if c.password != nil { c.password = "•••" }
        // 服务器令牌不显示
        c.queryItems = c.queryItems?.map { ["api_key", "apikey", "token", "x-emby-token"].contains($0.name.lowercased()) ? URLQueryItem(name: $0.name, value: "•••") : $0 }
        return c.string ?? url.absoluteString
    }

    /// 窗口标题用的名字: 文件名 (解码 %xx), 没有文件名时用主机名
    static func title(_ url: URL) -> String {
        if let t = RemotePlayback.shared.title(for: url) { return t }
        let n = url.lastPathComponent
        if n.isEmpty || n == "/" { return url.host ?? url.absoluteString }
        return n.removingPercentEncoding ?? n
    }

    /// 文件在网络磁盘上 (例如 Finder 挂载的 SMB/NFS 共享)
    static func isOnNetworkVolume(_ url: URL) -> Bool {
        guard url.isFileURL, let v = try? url.resourceValues(forKeys: [.volumeIsLocalKey]) else { return false }
        return v.volumeIsLocal == false
    }

    /// The system's HTTP(S) proxy for this address (System Settings → Network → Proxies), as FFmpeg's http_proxy value.
    /// FFmpeg does its own networking and would otherwise ignore the system proxy that URLSession (library, TMDB) follows.
    /// nil = connect directly: no proxy set, or the address is on the bypass list (local network).
    /// Not covered: automatic configuration (PAC) and SOCKS-only setups, which FFmpeg cannot use.
    static func systemProxy(for url: URL) -> String? {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else { return nil }
        return proxy(from: CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]] ?? [])
    }

    /// The first usable entry of the system's proxy list for an address (in the order the system would try them)
    static func proxy(from list: [[String: Any]]) -> String? {
        for p in list {
            guard let type = p[kCFProxyTypeKey as String] as? String else { continue }
            if type == kCFProxyTypeNone as String { return nil }
            guard type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String,
                  let host = p[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
                  let port = p[kCFProxyPortNumberKey as String] as? Int else { continue }
            return "http://\(host.contains(":") ? "[\(host)]" : host):\(port)"
        }
        return nil
    }

    static func ffmpegOptions(for url: URL) -> [String: String] {
        let scheme = url.scheme?.lowercased() ?? ""
        var o: [String: String] = [
            "rw_timeout": "15000000",   // 单次读写 15 秒没有进展就报错 (微秒)
        ]
        if scheme == "http" || scheme == "https" {
            o["reconnect"] = "1"                    // 连接断开后从断点重新请求
            o["reconnect_streamed"] = "1"
            o["reconnect_on_network_error"] = "1"
            o["reconnect_delay_max"] = "8"
            o["user_agent"] = "Luce/0.1"
            o["seekable"] = "-1"
            if let proxy = systemProxy(for: url) { o["http_proxy"] = proxy }
        }
        if scheme.hasPrefix("rtsp") { o["rtsp_transport"] = "tcp" }
        return o
    }

    // MARK: SMB 挂载

    enum MountError: Error, CustomStringConvertible {
        case badURL, failed(Int32), cancelled
        var description: String {
            switch self {
            case .badURL: return String(localized: "地址格式不对, 应为 smb://服务器/共享/路径/文件")
            case .cancelled: return String(localized: "已取消")
            case .failed(let c):
                let msg = String(cString: strerror(c))
                return c == EAUTH || c == EACCES || c == EPERM ? String(localized: "登录失败或没有权限 (\(msg))") : String(localized: "挂载失败: \(msg) (\(c))")
            }
        }
    }

    /// 挂载 smb://服务器/共享 (已挂载就直接用), 返回共享内路径对应的本地文件 URL。
    /// 需要密码时系统会弹出登录框 (可以存进钥匙串)。completion 在主线程调用。
    static func mount(_ url: URL, completion: @escaping (Result<URL, MountError>) -> Void) {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = c.host else {
            completion(.failure(.badURL)); return
        }
        let parts = c.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let share = parts.first else { completion(.failure(.badURL)); return }
        let rest = parts.dropFirst().map { $0.removingPercentEncoding ?? $0 }
        let user = c.user?.removingPercentEncoding, pass = c.password?.removingPercentEncoding
        c.password = nil
        c.user = nil
        c.path = "/" + share
        c.query = nil
        guard let shareURL = c.url else { completion(.failure(.badURL)); return }

        func resolved(_ mountPoint: URL) -> URL {
            rest.reduce(mountPoint) { $0.appendingPathComponent($1) }
        }
        // 已经挂载 (例如在 Finder 里连接过): 直接用
        if let mp = existingMount(host: host, share: share.removingPercentEncoding ?? share) {
            completion(.success(resolved(mp))); return
        }

        netFSMount(shareURL, user: user, password: pass) { status, mountpoints in
            print("[smb] 挂载 \(host)/\(share): 状态 \(status) \(mountpoints)"); fflush(stdout)
            if status == 0, let mp = mountpoints.first {
                completion(.success(resolved(URL(fileURLWithPath: mp))))
            } else if status == EEXIST, let mp = existingMount(host: host, share: share.removingPercentEncoding ?? share) {
                completion(.success(resolved(mp)))
            } else {
                completion(.failure(mountError(status)))
            }
        }
    }

    /// Connects to smb://server[/share[/path]] and returns the local folder for it. With no share in the
    /// address, the system asks which share to mount (and for a login if needed) and the root of the first
    /// share chosen is returned. completion runs on the main thread.
    static func connect(_ url: URL, completion: @escaping (Result<URL, MountError>) -> Void) {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = c.host, !host.isEmpty else {
            completion(.failure(.badURL)); return
        }
        if c.path.split(separator: "/").first != nil { mount(url, completion: completion); return }
        let user = c.user?.removingPercentEncoding, pass = c.password?.removingPercentEncoding
        c.user = nil
        c.password = nil
        c.path = ""
        c.query = nil
        guard let serverURL = c.url else { completion(.failure(.badURL)); return }
        netFSMount(serverURL, user: user, password: pass) { status, mountpoints in
            print("[smb] connect \(host): status \(status) \(mountpoints)"); fflush(stdout)
            if status == 0, let mp = mountpoints.first {
                completion(.success(URL(fileURLWithPath: mp, isDirectory: true)))
            } else {
                completion(.failure(mountError(status)))
            }
        }
    }

    private static func mountError(_ status: Int32) -> MountError {
        status == ECANCELED || status == Int32(userCanceledErr) ? .cancelled : .failed(status)
    }

    /// NetFS mount with the system UI allowed (login, Keychain, share picker). Calls back on the main queue.
    private static func netFSMount(_ url: URL, user: String?, password: String?,
                                   completion: @escaping (Int32, [String]) -> Void) {
        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey] = kNAUIOptionAllowUI
        var request: AsyncRequestID?
        let r = NetFSMountURLAsync(url as CFURL, nil, user as CFString?, password as CFString?,
                                   openOptions as CFMutableDictionary, nil, &request, DispatchQueue.main) { status, _, mountpoints in
            completion(status, mountpoints as? [String] ?? [])
        }
        if r != 0 { completion(r, []) }
    }

    /// The address with any password removed (the user name stays), for anything that is saved to disk
    static func withoutPassword(_ s: String) -> String {
        guard var c = URLComponents(string: s), c.password != nil else { return s }
        c.password = nil
        return c.string ?? s
    }

    /// smb://<name>._smb._tcp.local for a server found by Bonjour: the form Finder uses; NetFS resolves it itself
    static func smbURL(bonjourName name: String) -> URL? {
        guard let host = name.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) else { return nil }
        return URL(string: "smb://\(host)._smb._tcp.local")
    }

    /// An address typed by the user, as a mountable URL: "nas.local" → smb://nas.local,
    /// \\nas\share → smb://nas/share. Schemes other than smb/cifs/afp/nfs give nil.
    static func smbURL(typed text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let full = t.contains("://") ? t
            : "smb://" + t.replacingOccurrences(of: "\\", with: "/").drop { $0 == "/" }
        guard let u = URL(string: full) ?? full.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)),
              let scheme = u.scheme?.lowercased(), mountSchemes.contains(scheme), u.host?.isEmpty == false else { return nil }
        return u
    }

    /// 在已挂载的卷里找 服务器/共享
    private static func existingMount(host: String, share: String) -> URL? {
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        for v in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [] {
            guard let r = try? v.resourceValues(forKeys: Set(keys)).volumeURLForRemounting,
                  let h = r.host, h.caseInsensitiveCompare(host) == .orderedSame else { continue }
            let s = r.path.split(separator: "/").first.map { String($0).removingPercentEncoding ?? String($0) } ?? ""
            if s.caseInsensitiveCompare(share) == .orderedSame { return v }
        }
        return nil
    }
}
