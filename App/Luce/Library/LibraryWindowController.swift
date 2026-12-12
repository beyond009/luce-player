// Library window: hosts the SwiftUI LibraryRootView. A chosen title is handed to the player window.

import AppKit
import SwiftUI

@MainActor
final class LibraryWindowController: NSWindowController, NSWindowDelegate {
    let model: LibraryModel
    /// Rescans changed folders while the window is open (LibraryWatcher.swift)
    private let watcher = LibraryWatcher()

    init(onPlay: @escaping (URL, Double?) -> Void) {
        model = LibraryModel()
        model.onPlay = onPlay
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = String(localized: "片库")
        w.minSize = NSSize(width: 760, height: 480)
        w.contentViewController = NSHostingController(rootView: LibraryRootView(model: model))
        w.setContentSize(NSSize(width: 1180, height: 760))
        w.center()
        w.setFrameAutosaveName("LibraryWindow")
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Opening the window also checks folders for changes (newly downloaded films)
    func showAndRefresh() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        model.reload()
        if !model.folders.isEmpty { model.rescan() }
        watcher.start()
    }

    func windowWillClose(_ notification: Notification) { watcher.stop() }
}
