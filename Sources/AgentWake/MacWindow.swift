import AppKit
import SwiftUI

/// A real window with a native title bar, keyboard equivalents and standard
/// traffic lights. SwiftUI draws up to the title bar for the welcome landscape.
@MainActor
final class MacWindow: NSWindow, NSWindowDelegate {
    var onClose: () -> Void = {}
    var onFocus: () -> Void = {}

    convenience init<Content: View>(title: String, size: NSSize, @ViewBuilder content: () -> Content) {
        self.init(title: title, size: size, fullSizeContent: true) { _ in content() }
    }

    init<Content: View>(title: String, size: NSSize, fullSizeContent: Bool,
                        @ViewBuilder content: (MacWindow) -> Content) {
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if fullSizeContent { style.insert(.fullSizeContentView) }
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: style, backing: .buffered, defer: false)
        self.title = title
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: content(self))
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
