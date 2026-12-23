import Cocoa

/// Every LiveWall window opens the same way: its standard size, centred on
/// the screen in use, never filling it. Sizes aren't remembered between
/// openings, since a window once zoomed, or saved on a bigger display, would
/// keep coming back covering the whole screen.
@MainActor
enum WindowPlacement {
    /// The most of a screen's usable width or height a window opens at.
    private static let maxShare: CGFloat = 0.9

    /// One-time setup: the green button zooms rather than going full screen.
    static func configure(_ window: NSWindow) {
        window.collectionBehavior.insert(.fullScreenNone)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
    }

    /// Bring the window forward. If it was closed, it opens fresh at
    /// `contentSize`; if it's already open or minimised, it stays as it is.
    static func show(_ window: NSWindow, contentSize: NSSize) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        } else if !window.isVisible, let screen = screenInUse {
            let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
            window.setFrame(frame(for: size, in: screen.visibleFrame), display: false)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    static func frame(for size: NSSize, in area: NSRect) -> NSRect {
        let width = min(size.width, (area.width * maxShare).rounded())
        let height = min(size.height, (area.height * maxShare).rounded())
        return NSRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(),
                      width: width, height: height)
    }

    /// The screen with the pointer, where the click that opened this was.
    private static var screenInUse: NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main ?? NSScreen.screens.first
    }
}
