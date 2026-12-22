import AppKit

// Native smoke test with no event tap, camera, reader, or clipboard.
// swiftc -O Sources/Speechless/Views/{Notch,Pearl,GlassRenderer}.swift Sources/Speechless/Models/CaptureCue.swift script/CheckOverlay.swift -o .build/check-overlay && .build/check-overlay
@main struct CheckOverlay {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let hud = NotchHost()
        let panel = app.windows.first { $0 is NSPanel && $0.level.rawValue == NSWindow.Level.statusBar.rawValue+1 }!
        if CommandLine.arguments.contains("--hidden") { panel.alphaValue = 0 }
        var failures = 0
        func checkChrome(_ phase:String, red:Bool) {
            guard let frame=hud.pearl.frame, let data=frame.dataProvider?.data,
                  let rgba=CFDataGetBytePtr(data), frame.bitsPerPixel==32 else {
                failures += 1
                print(phase, "missing RGBA frame FAIL")
                return
            }
            var visible=0, warm=0, coloured=0
            for i in stride(from:0,to:CFDataGetLength(data),by:4) where rgba[i+3]>128 {
                visible += 1
                if Int(rgba[i])-Int(rgba[i+1])>40 {warm += 1}
                if rgba[i] != rgba[i+1] || rgba[i] != rgba[i+2] { coloured += 1 }
            }
            let ok=visible>150 && (red ? warm>150 : coloured==0)
            if !ok {failures += 1}
            print(phase, "red pixels",warm,"of",visible,ok ? "PASS" : "FAIL")
        }
        func after(_ seconds: Double, _ action: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now()+seconds, execute: action)
        }
        func check(_ name: String, visible: Bool, title: String? = nil) {
            let correct = hud.b.open == visible && hud.pearl.ready == visible && panel.isVisible == visible
                && (title == nil || hud.b.title == title)
            if !correct { failures += 1 }
            print(name, "open", hud.b.open, "frame", hud.pearl.ready, "shown", panel.isVisible, correct ? "PASS" : "FAIL")
        }

        after(0.1) { hud.beginCapture() }
        after(1.0) { check("first hold",visible:true); hud.hide() }
        // Multiple notifications can schedule dismissals just before the next hold.
        after(1.6) { check("idle",visible:false); hud.hide() }
        after(1.65) { hud.hide() }
        after(1.7) { hud.beginCapture() }
        after(2.4) { check("interrupted hides",visible:true); hud.hide() }
        after(3.0) { hud.beginCapture(handsFree:true); hud.display("Caption",tone:.live) }
        after(3.2) { hud.display("Temporary message",tone:.warning,seconds:0.1) }
        after(4.0) {
            check("expired message",visible:true,title:"Caption")
            panel.orderOut(nil)
            hud.checkCaptureVisibility()
        }
        after(4.3) {
            check("lost panel",visible:true,title:"Caption")
            hud.display("Temporary message",seconds:0.25)
            hud.retract()
            hud.display("Finished",tone:.done,seconds:0.6)
        }
        after(5.6) {
            hud.checkCaptureVisibility()
            check("no resurrection",visible:false)
            hud.beginCapture(cue:.starting)
        }
        after(5.9) {
            let ok = panel.isVisible && hud.b.open && hud.b.title == CaptureCue.starting.title
                && hud.b.cue == .starting && !hud.pearl.recording && hud.pearl.ready
            if !ok { failures += 1 }
            print("silver drop visible before first crop",ok ? "PASS" : "FAIL")
            checkChrome("waiting",red:false)
            hud.beginCapture(cue:.starting)
            hud.signal(.finding)
            check("same drop across hold confirmation",visible:true,title:CaptureCue.finding.title)
        }
        after(6.0) {
            hud.signal(.recording)
        }
        after(6.14) { checkChrome("ready flash",red:true) }
        after(6.6) {
            check("recording",visible:true,title:"Speak now")
            checkChrome("settled",red:false)
            if !hud.pearl.recording || hud.b.cue != .recording { failures += 1 }
            hud.hide()
            hud.signal(.recording)
        }
        after(7.2) {
            check("late recording signal",visible:false)
            exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }
}
