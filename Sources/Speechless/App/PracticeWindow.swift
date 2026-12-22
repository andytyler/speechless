import AppKit
import SwiftUI

/// A single utility window in an otherwise menu-bar-only application.
final class PracticeWindow: NSObject, NSWindowDelegate {
    let session:PracticeSession
    let window:NSWindow
    var onDismiss: (() -> Void)?
    var onInterruption: (() -> Void)?

    init(session:PracticeSession) {
        self.session=session
        window=NSWindow(contentRect:NSRect(x:0,y:0,width:660,height:570),
                        styleMask:[.titled,.closable,.fullSizeContentView],backing:.buffered,defer:false)
        super.init()
        window.title="Speechless"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent=true
        window.isReleasedWhenClosed=false
        window.isRestorable=false
        window.isMovableByWindowBackground=true
        window.appearance=NSAppearance(named:.darkAqua)
        window.backgroundColor=NSColor(white:0.06,alpha:1)
        window.delegate=self
        window.contentView=NSHostingView(rootView:Onboarding(session:session).ignoresSafeArea())
        window.center()
        session.onClose={ [weak self] in self?.window.performClose(nil) }
    }
    func show() {
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(nil)
    }
    func windowDidBecomeKey(_ notification:Notification) {
        session.refreshAccess()
    }
    func windowDidResignKey(_ notification:Notification) {
        if session.active || session.needsRelease { onInterruption?() }
    }
    func windowShouldClose(_ sender:NSWindow) -> Bool {
        guard !session.sending else { NSSound.beep(); return false }
        return true
    }
    func windowWillClose(_ notification:Notification) {
        session.dispose()
        onDismiss?()
    }
}
