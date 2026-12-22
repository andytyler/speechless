import SwiftUI
import AppKit

final class Bubble: ObservableObject {
    @Published var cue: CaptureCue?
    @Published var open=false
    @Published var retracted=false
    @Published var title=""
    @Published var detail=""
    @Published var tone:Tone = .neutral
    @Published var available:CGFloat=492
    enum Tone { case neutral, live, busy, done, warning }

    func dismiss() {
        cue = nil
        open = false
        title = ""
        detail = ""
    }
}

struct Notch: View {
    @ObservedObject var b:Bubble
    let pearl:Pearl
    @Environment(\.accessibilityReduceMotion) var reduce
    private var tint:Color { Color(white:0.83) }
    private var capsule: some View {
        VStack(spacing:3) {
            HStack(spacing:8) {
                if let cue=b.cue {
                    Circle().fill(cue.ready ? Color.white : Color.clear)
                        .overlay(Circle().strokeBorder(cue.color,lineWidth:1.25))
                        .frame(width:7,height:7)
                        .accessibilityHidden(true)
                }
                Text(b.title)
                .font(.system(size:15,weight:.semibold))
                .foregroundStyle(b.title == b.cue?.title ? b.cue?.color ?? .white : .white)
                .lineSpacing(2)
                .lineLimit(4).truncationMode(.head)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal:false,vertical:true)
                .contentTransition(b.cue == nil ? .opacity : .identity)
            }
            // Change both words and dot immediately within the moving shell.
            .animation(nil,value:b.cue)
            if !b.detail.isEmpty {
                Text(b.detail)
                    .font(.system(size:11,weight:.medium))
                    .lineLimit(1).foregroundStyle(tint.opacity(0.93))
            }
        }
        .padding(.horizontal,17).padding(.vertical,10)
        .background {
            let shell=RoundedRectangle(cornerRadius:20,style:.continuous)
            shell.fill(.ultraThinMaterial)
                .environment(\.colorScheme,.dark)
                .overlay(shell.fill(Color(white:0.045).opacity(0.88)))
                .overlay(shell.fill(RadialGradient(colors:[tint.opacity(0.06),.clear],center:.top,startRadius:0,endRadius:112)))
                .overlay(shell.strokeBorder(LinearGradient(colors:[.white.opacity(0.42),.white.opacity(0.10),.white.opacity(0.17)],startPoint:.top,endPoint:.bottom),lineWidth:0.75))
                .shadow(color:.black.opacity(0.22),radius:9,y:5)
        }
        .frame(maxWidth:b.available)
        .transition(.opacity.combined(with:.scale(scale:0.93,anchor:.top)))
    }
    var body: some View {
        VStack(spacing:0) {
            Jewel(pearl:pearl)
            if !b.title.isEmpty && b.open {
                capsule
                    .geometryGroup()
                    .offset(y:b.retracted ? -62 : (b.cue?.ready == false ? -23 : 0))
                    .animation(reduce ? nil:.easeOut(duration:0.18),value:b.cue?.ready == false)
                    .animation(reduce ? nil:.easeInOut(duration:0.24).delay(b.retracted ? 0.21:0),value:b.retracted)
            }
        }.animation(reduce ? nil:.easeOut(duration:0.18),value:b.title.isEmpty)
        .animation(reduce ? nil:.easeOut(duration:0.16),value:b.open)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
        .ignoresSafeArea()
    }
}

private final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
}

final class NotchHost {
    private let panel = NotchPanel(contentRect:.zero,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
    let b=Bubble()
    let pearl=Pearl()
    private struct Message {
        let title: String
        let detail: String
        let tone: Bubble.Tone
    }
    // An active capture owns the panel until release or explicit cancellation.
    private var capture: Message?
    private var captureStart = 0.0
    private var pending: DispatchWorkItem?
    init() {
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue+1)
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        let host=NSHostingView(rootView:Notch(b:b,pearl:pearl))
        host.sizingOptions=[]
        panel.contentView=host
        reposition()
        NotificationCenter.default.addObserver(self,selector:#selector(reposition),name:NSApplication.didChangeScreenParametersNotification,object:nil)
    }
    @objc func reposition() {
        guard let screen=NSScreen.screens.first(where:{$0.safeAreaInsets.top>0}) ?? NSScreen.main ?? NSScreen.screens.first else {return}
        let display=screen.frame, safe=screen.safeAreaInsets.top
        let w=min(560,display.width-28)
        let center:CGFloat
        if safe>0,let l=screen.auxiliaryTopLeftArea,let r=screen.auxiliaryTopRightArea {
            center=(l.maxX+r.minX)*0.5
        } else {center=display.midX}
        b.available=w-42
        let top=safe>0 ? display.maxY-safe+1 : screen.visibleFrame.maxY
        panel.setFrame(NSRect(x:round(center-w/2),y:top-216,width:w,height:216),display:true)
    }
    private func bringForward() {
        reposition()
        panel.orderFrontRegardless()
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    func beginCapture(handsFree:Bool=false, cue:CaptureCue?=nil) {
        b.cue=cue
        pearl.setCue(cue)
        pearl.handsFree=handsFree
        b.retracted=false
        let initial = Message(title:cue?.title ?? "", detail:"", tone:.busy)
        captureStart=ProcessInfo.processInfo.systemUptime
        capture=initial
        present(initial, forceFront:true)
    }
    func signal(_ cue:CaptureCue) {
        guard capture != nil, b.cue != cue else {return}
        b.cue=cue
        pearl.setCue(cue)
        display(cue.title,tone:cue.ready ? .live : .busy)
    }
    func retract() {
        b.cue=nil
        capture=nil
        pending?.cancel()
        b.retracted=true
        pearl.retract()
    }

    func display(_ title:String,_ detail:String="",tone:Bubble.Tone = .neutral,seconds:Double?=nil) {
        let message = Message(title:title, detail:detail, tone:tone)
        if capture != nil && seconds == nil { capture=message }
        present(message)
        if let seconds {
            schedule(after:seconds) { hud in
                if let live=hud.capture {
                    hud.present(live)
                } else {
                    hud.hide()
                }
            }
        }
    }

    private func present(_ message:Message, forceFront:Bool=false) {
        pending?.cancel()
        pending=nil
        if !panel.isVisible || !b.open || message.tone == .live {
            b.retracted=false
        }
        pearl.tone=message.tone
        if !b.retracted { pearl.start() }
        b.title=message.title; b.detail=message.detail; b.tone=message.tone
        if forceFront || !panel.isVisible { bringForward() }
        b.open=true
    }

    // Expiring a message and finishing the exit animation are successive
    // steps of the same dismissal. There must never be two queued exits.
    private func schedule(after delay:Double, _ action:@escaping (NotchHost) -> Void) {
        pending?.cancel()
        let task=DispatchWorkItem { [weak self] in
            guard let self else {return}
            self.pending=nil
            action(self)
        }
        pending=task
        DispatchQueue.main.asyncAfter(deadline:.now()+delay,execute:task)
    }

    func hide() {
        capture=nil
        b.dismiss()
        pearl.retract()
        schedule(after:0.44) { hud in
            guard !hud.b.open, hud.capture == nil else {return}
            hud.pearl.stop()
            hud.panel.orderOut(nil)
        }
    }

    func checkCaptureVisibility() {
        guard let live=capture else {return}
        if !panel.isVisible || !panel.isOnActiveSpace || !panel.occlusionState.contains(.visible) {
            bringForward()
        }
        pearl.start()
        // Use the existing caption area if no frame has arrived. Never
        // replace a subtitle or a temporary message with a status label.
        if pending == nil && live.title.isEmpty && ProcessInfo.processInfo.systemUptime-captureStart > 0.4 {
            let title = pearl.ready ? "" : "Reading lips…"
            if b.title != title { b.title=title }
        }
    }

    func track(x:Double=0,y:Double=0,power:Double=0) {
        pearl.target=SIMD3(x,y,power)
    }
    func snapshot(_ url:URL) {
        guard let view=panel.contentView,let image=view.bitmapImageRepForCachingDisplay(in:view.bounds) else{return}
        view.cacheDisplay(in:view.bounds,to:image)
        try? image.representation(using:.png,properties:[:])?.write(to:url)
    }
}
