// Network shares: finds SMB servers on the local network (Bonjour _smb._tcp, as Finder's Network
// sidebar does) and a small sheet to connect to one. Login and share choice are left to the system
// dialogs (NetFS); the chosen folder then goes through the normal "Add Folder" path, which records
// the smb:// address so the library can remount it later.

import Foundation
import Network
import SwiftUI

/// Browses the local network for SMB servers while a view is showing.
final class SMBBrowser: ObservableObject {
    struct Server: Identifiable, Hashable {
        let name: String
        var id: String { name }
        var url: URL? { NetSource.smbURL(bonjourName: name) }
    }

    @Published private(set) var servers: [Server] = []
    /// Local network access was refused (System Settings › Privacy & Security › Local Network)
    @Published private(set) var denied = false
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: params)
        // Handlers run on the main queue (see start(queue:) below)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = Set(results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint { return name }
                return nil
            })
            self?.servers = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(Server.init)
        }
        b.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(let e), .failed(let e):
                if case .dns(let code) = e, code == Int32(kDNSServiceErr_PolicyDenied) { self?.denied = true }
            case .ready:
                self?.denied = false
            default: break
            }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}

struct NetworkShareView: View {
    @ObservedObject var model: LibraryModel
    @StateObject private var browser = SMBBrowser()
    @State private var selection: SMBBrowser.Server.ID?
    @State private var address = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    /// A typed address wins over the list selection
    private var target: URL? {
        if !address.trimmingCharacters(in: .whitespaces).isEmpty { return NetSource.smbURL(typed: address) }
        return browser.servers.first { $0.id == selection }?.url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接网络共享").font(.headline)
            Text("局域网里的 SMB 服务器 (NAS、其他电脑)。连接后由系统登录、选择共享, 再选要加入片库的文件夹。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(browser.servers, selection: $selection) { s in
                Label(s.name, systemImage: "server.rack")
            }
            .contextMenu(forSelectionType: SMBBrowser.Server.ID.self, menu: { _ in }) { ids in
                if let id = ids.first, let u = browser.servers.first(where: { $0.id == id })?.url { connect(u) }
            }
            .frame(height: 170)
            .overlay {
                if browser.servers.isEmpty {
                    if browser.denied {
                        Text("Luce 没有本地网络权限。请在“系统设置 › 隐私与安全性 › 本地网络”里打开。")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                    } else {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在查找…").foregroundStyle(.secondary) }
                    }
                }
            }
            .onChange(of: selection) { if selection != nil { address = "" } }
            TextField("或输入地址, 例如 smb://192.168.1.10/影视", text: $address)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if let u = target { connect(u) } }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("连接") { if let u = target { connect(u) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil || busy)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    private func connect(_ url: URL) {
        guard !busy else { return }
        busy = true
        error = nil
        model.connectShare(url) { result in
            busy = false
            switch result {
            case .success(let folder):
                dismiss()
                // Let the sheet close before the open panel runs modally
                DispatchQueue.main.async { model.addFolder(startingAt: folder) }
            case .failure(.cancelled): break
            case .failure(let e): error = e.description
            }
        }
    }
}
