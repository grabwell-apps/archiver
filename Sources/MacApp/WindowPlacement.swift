import AppKit
import SwiftUI
import ArchiverCore

enum WindowPlacement {
    /// The screen the user is working on: the key window's screen, else the one under the pointer (G-A13.17).
    static var activeScreen: NSScreen? {
        if let s = NSApp.keyWindow?.screen { return s }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// Centres a new window on the active screen and keeps it inside the visible area (G-A13.18: sizes are clamped
    /// to the current screen).
    static func place(_ w: NSWindow) {
        guard let screen = activeScreen else { w.center(); return }
        let v = screen.visibleFrame
        var f = w.frame
        f.size.width = min(f.width, v.width)
        f.size.height = min(f.height, v.height)
        f.origin.x = v.midX - f.width / 2
        f.origin.y = v.midY - f.height / 2 + v.height * 0.1
        f.origin.y = min(f.origin.y, v.maxY - f.height)
        w.setFrame(f, display: false)
    }

    /// Clamps a restored window to the screen it is on (G-A13.18).
    static func clamp(_ w: NSWindow) {
        guard let v = (w.screen ?? activeScreen)?.visibleFrame else { return }
        var f = w.frame
        f.size.width = min(max(f.width, w.minSize.width), v.width)
        f.size.height = min(max(f.height, w.minSize.height), v.height)
        f.origin.x = min(max(f.minX, v.minX), v.maxX - f.width)
        f.origin.y = min(max(f.minY, v.minY), v.maxY - f.height)
        w.setFrame(f, display: false)
    }
}
