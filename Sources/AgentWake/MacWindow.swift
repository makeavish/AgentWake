import AppKit
import SwiftUI

/// A real window with a native title bar, keyboard equivalents and standard
/// traffic lights. SwiftUI draws up to the title bar for the welcome landscape.
@MainActor
final class MacWindow: NSWindow, NSWindowDelegate {
    var onClose: () -> Void = {}
    var onFocus: () -> Void = {}

    init<Content: View>(title: String, size: NSSize, @ViewBuilder content: () -> Content) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        self.title = title
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: content())
        host.sizingOptions = []
        contentView = host
        setContentSize(size)
        center()
        delegate = self
    }

    func present() {
        if isMiniaturized { deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }
    func windowWillClose(_ notification: Notification) { onClose() }
    func windowDidBecomeKey(_ notification: Notification) { onFocus() }
}
