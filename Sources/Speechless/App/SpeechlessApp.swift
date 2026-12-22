import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

@main
@MainActor
final class SpeechlessApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let studio = Studio()
    private let shortcut = CaptureShortcut()
    private let paste = AutoPaste()
    private lazy var hud = NotchHost()
    private var status: NSStatusItem!
    private var watches = Set<AnyCancellable>()
    private var started = false
    private var holding = false
    private var seenFace = false {
        didSet {
            if started && oldValue != seenFace {
                updateIcon()
            }
        }
    }
    private var practice: PracticeWindow?
    private var practicePress = false
    private let models = ModelSetup()
    private var booted = false
    private var closeAfterSetup = false
    private var waitingForReader: Bool?
    private var arming = false
    private var lastSeen = 0.0
    private var lastFrame = 0.0
    private var withdrawing = false
    private var session = 0
    private var waiting = false
    private var acknowledged = false
    private var accepting = false
    private var pasteWanted = false
    private var refine = false
    private var demo = false
    private var cleanup: DispatchWorkItem?

    private var lastBoard = 0
    private var replayEnd=0.0
    private var startedAt=0.0
    private var replayMotion=[SIMD3<Double>]()
    private var checkedReady = false
    private var pendingRight:Bool { !shortcut.isRegistered }
    private var requestedAccess=false
    private var requestedCamera=false
    private let sounds = DropSounds()
    private let haptics = TrackpadHaptics()
    private var soundEnabled:Bool { prefs.bool(forKey:"soundEffects") }
    private var replayMode:Bool { CommandLine.arguments.contains("--replay") }
    private var lastSetup = ""
    private var previousTitle = ""
    private let prefs = UserDefaults.standard
    private var testDir: URL? {
        guard let i=CommandLine.arguments.firstIndex(of:"--check"),CommandLine.arguments.count>i+1 else { return nil }
        return URL(fileURLWithPath:CommandLine.arguments[i+1])
    }
    static func main() {
        let app=NSApplication.shared
        let delegate=SpeechlessApp()
        app.setActivationPolicy(.accessory)
        app.delegate=delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ note:Notification) {
        prefs.register(defaults:["pasteOnRelease":true,"soundEffects":true,"trackpadHaptics":true,"waitForFinal":true])
        haptics.enabled=prefs.bool(forKey:"trackpadHaptics")
        status=NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
        let menu=NSMenu()
        menu.delegate=self
        status.menu=menu
        if !replayMode { PracticeRecorder.removeStaleFiles() }
        shortcut.onArm={ [weak self] time in self?.arm(at:time) }
        shortcut.onDisarm={ [weak self] in self?.disarm() }
        shortcut.onStart={ [weak self] handsFree in
            guard let self else {return false}
            if self.practicePress {
                // Guided takes are always hold-to-record, never hands-free.
                guard !handsFree, let practice=self.practice, practice.window.isKeyWindow,
                      practice.session.active else {return false}
                self.haptics.begin()
                practice.session.confirmHold()
                return true
            }
            self.press(handsFree:handsFree)
            return self.waitingForReader != nil || (self.holding && self.started)
        }
        shortcut.onUp={ [weak self] in
            guard let self else {return}
            if self.practicePress {
                self.practicePress=false
                self.practice?.session.release()
            } else if self.waitingForReader != nil { self.cancel() }
            else { self.release() }
        }
        shortcut.onCancel={ [weak self] in
            guard let self else {return}
            if self.practicePress { self.disarm() }
            else if self.holding || self.waitingForReader != nil { self.cancel() }
        }
        shortcut.onEscape={ [weak self] in self?.cancelByUser() ?? false }
        studio.onFirstFrame={ [weak self] in
            guard let self,self.arming || self.holding,!self.seenFace else {return}
            self.hud.signal(.finding)
        }
        if !replayMode { shortcut.start() }
        Timer.publish(every:1.25,on:.main,in:.common).autoconnect().sink { [weak self] _ in
            guard let self,!self.replayMode else{return}
            self.shortcut.checkConnection()
            if self.started || self.practice?.session.active == true { self.hud.checkCaptureVisibility() }
            if self.holding { self.checkTracking() }
            if let window=self.practice, window.window.isVisible {
                self.refreshPracticeAccess()
                return
            }
            guard !self.started,!self.waiting,!self.arming,self.waitingForReader==nil,self.studio.ready else{return}
            self.refreshSetup()
        }.store(in:&watches)
        updateIcon()
        studio.onEvent={ [weak self] event in self?.handle(event) }
        studio.onReplayEnd={ [weak self] in self?.endDemo() }
        studio.$warning.filter{!$0.isEmpty}.sink { [weak self] message in
            guard let self else {return}
            if self.started && !self.studio.live || self.arming || self.waitingForReader != nil { self.cancel() }
            if self.practice?.window.isKeyWindow == true {return}
            self.hud.display(message,tone:.warning,seconds:6)
        }.store(in:&watches)
        let center=NSWorkspace.shared.notificationCenter
        for notification in [NSWorkspace.willSleepNotification,NSWorkspace.sessionDidResignActiveNotification,NSWorkspace.screensDidSleepNotification] {
            center.publisher(for:notification).receive(on:DispatchQueue.main).sink { [weak self] _ in self?.cancel() }.store(in:&watches)
        }
        if let id=prefs.string(forKey:"device") {studio.camera.select(id)}
        models.onApply = { [weak self] in self?.applyModels() }
        models.onBack = { [weak self] in self?.dismissModels() }
        let firstRun = !prefs.bool(forKey:"practiceIntroduced")
        if models.needsSetup && !replayMode {
            showModels(returnToPlayground: true)
            return
        }
        configureReader()
        if !replayMode && testDir == nil && (firstRun || !permissionsReady || CommandLine.arguments.contains("--practice")) {
            openPractice()
        } else {
            hud.display("Speechless","Warming up…",tone:.busy)
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        refreshPracticeAccess()
    }

    func applicationWillTerminate(_ note:Notification) {
        models.dismiss()
        practice?.session.dispose()
        cancel()
        shortcut.stop()
        studio.shutdown()
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        if let practice { practice.show() }
        else if !booted { showModels(returnToPlayground:true) }
        else if !started && !waiting && (!prefs.bool(forKey:"practiceIntroduced") || !permissionsReady) { openPractice() }
        else if !started && !waiting { hint() }
        return false
    }
    private func updateIcon() {
        // Match the notch’s ready cue, including when tracking is lost.
        let recording = (started && seenFace) || practice?.session.cue == .recording
        let readingVideo = started && demo
        status.button?.image = SpeechlessMark.image(active: recording || readingVideo)
        status.button?.setAccessibilityLabel(readingVideo ? "Speechless reading video" :
                                             recording ? "Speechless recording" : "Speechless")
        status.button?.toolTip=pendingRight ? "Speechless · Set up Right Option" :
            shortcut.locked ? "Speechless · Tap Right Option to finish" : "Speechless · Hold or double-tap Right Option"
    }
    private var needsCamera:Bool { AVCaptureDevice.authorizationStatus(for:.video) != .authorized }
    private var needsAX:Bool { !paste.trusted && (pendingRight || prefs.bool(forKey:"pasteOnRelease")) }
    private var setupAccess: SetupAccess {
        let reconnect = pendingRight && !needsAX
        let input = reconnect && !CGPreflightListenEventAccess()
        return SetupAccess(needsAccessibility: needsAX, camera: AVCaptureDevice.authorizationStatus(for:.video),
                           needsInputMonitoring: input, needsShortcutRetry: reconnect && !input)
    }
    private var permissionsReady: Bool { setupAccess.step == .ready }

    // System Settings usually owns focus when access changes. Observe without
    // prompting or opening the camera, and leave in-flight gestures alone.
    private func refreshPracticeAccess() {
        guard let session = practice?.session, !replayMode, !started, !waiting, !arming,
              waitingForReader == nil, !practicePress, !session.busy, !session.sending,
              session.page == .playground || session.page == .prompt else { return }
        shortcut.start()
        let access = setupAccess
        let ready = access.step == .ready
        let wasReady = !session.needsPermission
        guard wasReady != ready else { return }
        session.permissions(available: ready, hint: ready ? "" : access.instruction)
        updateIcon()
    }

    private func refreshSetup(force:Bool=false) {
        guard !replayMode else{return}
        shortcut.start()
        let state="Right Option \(shortcut.isRegistered ? "registered" : "disconnected") · Accessibility \(paste.trusted) · Camera \(AVCaptureDevice.authorizationStatus(for:.video).rawValue)"
        guard state != lastSetup || force else{return}
        lastSetup=state
        if let d=testDir {
            try? state.write(to:d.appendingPathComponent("live-status.txt"),atomically:true,encoding:.utf8)
        }
        updateIcon()
        guard practice == nil,!arming,waitingForReader == nil,!started else {return}
        hint()
    }
    private func hint() {
        if replayMode {hud.display("Speechless","Video preview",seconds:2);return}
        if needsAX {
            hud.display("Allow Speechless in Accessibility","Right Option and automatic paste",tone:.warning,seconds:6)
        } else if pendingRight {
            hud.display(shortcut.error ?? "Right Option disconnected","Check the Speechless menu",tone:.warning,seconds:6)
        } else if needsCamera {
            hud.display("Right Option connected","Allow camera access in the Speechless menu",seconds:5)
        } else {
            hud.display("Hold Right Option","Double-tap for hands-free · Esc to cancel", seconds:4)
        }
    }
    private func arm(at time:Double) {
        haptics.reset()
        guard !models.showing, booted else { return }
        if let practice, practice.window.isKeyWindow {
            practicePress=true
            guard !started, !waiting, waitingForReader == nil else { return }
            practice.session.press(at:time)
            return
        }
        guard !started, !needsAX, !needsCamera else {return}
        // An unfocused practice window must yield the reader to dictation.
        if practice?.session.processing == true { practice?.session.cancelTake() }
        arming=true
        seenFace=false
        if studio.ready {
            studio.prepareCapture(at:time)
            hud.beginCapture(cue:.starting)
        } else {
            hud.beginCapture(cue:.warming)
        }
    }
    private func disarm() {
        if practicePress {
            practicePress=false
            // A new press is ignored while the previous take is encoding.
            // Disarming that press must not cancel the previous take.
            if let session=practice?.session {
                if session.active || session.needsRelease { session.cancelTake() }
            }
        } else if arming {
            arming=false
            studio.discardPreparation()
            hud.hide()
        }
    }
    private func press(handsFree:Bool) {
        guard !models.showing, booted else {
            if !models.showing { showModels(returnToPlayground:true) }
            return
        }
        arming=false
        if needsAX || needsCamera {
            studio.discardPreparation()
            hud.hide()
            hint()
            if needsCamera && AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {allowCamera()}
            return
        }
        if started { if !holding { cancel() };return }
        if !studio.ready {
            waitingForReader=handsFree
            hud.beginCapture(handsFree:handsFree,cue:.warming)
            if studio.failed { studio.restart() }
            return
        }
        waitingForReader=nil
        begin(handsFree:handsFree)
        haptics.begin()
        holding=true
        lastSeen=0
        lastFrame=startedAt
        hud.beginCapture(handsFree:handsFree,cue:studio.hasFirstFrame ? .finding : .starting)
        studio.toggle()
        if !studio.live { cancel() }
    }
    private func checkTracking() {
        let now=ProcessInfo.processInfo.systemUptime
        if now-lastFrame > 5 {
            cancel()
            hud.display("Camera unavailable","Release and hold Right Option to retry",tone:.warning,seconds:3)
        } else if now-lastFrame > 1 && seenFace {
            seenFace=false
            hud.signal(.finding)
        }
    }
    private func begin(handsFree:Bool=false, video:Bool=false) {
        cleanup?.cancel()
        paste.cancel()
        session+=1
        seenFace=false
        started=true; waiting=false; acknowledged=false; accepting=false;demo=video
        previousTitle=""
        startedAt=ProcessInfo.processInfo.systemUptime
        hud.track()
        studio.clear()
        updateIcon()
        // Hands-free sessions run until stopped, interrupted or cancelled.
        if handsFree { cleanup=nil;return }
        let token=session
        let task=DispatchWorkItem { [weak self] in
            guard let self,self.session==token,self.started else {return}
            self.cancel()
            self.hud.display("Capture stopped","Hold the shortcut again",seconds:2)
        }
        cleanup=task
        DispatchQueue.main.asyncAfter(deadline:.now()+120,execute:task)
    }
    private func release() {
        guard holding,started else { return }
        holding=false; started=false; waiting=true
        hud.retract()
        haptics.finish()
        if seenFace && soundEnabled { sounds.close() }
        cleanup?.cancel()
        pasteWanted=prefs.bool(forKey:"pasteOnRelease")
        refine=prefs.bool(forKey:"waitForFinal") || studio.llm=="ready"
        lastBoard=NSPasteboard.general.changeCount
        studio.stop(refine ? 5:4)
        updateIcon()
        if pasteWanted { paste.captureTarget() }
        hud.track()
        hud.display(studio.phrases.isEmpty ? "" : previousTitle,tone:.busy)
        let token=session
        DispatchQueue.main.asyncAfter(deadline:.now()+0.40) { [weak self] in
            guard let self,self.session==token,self.waiting else{return}
            let draft=self.studio.phrases.isEmpty ? "" : self.previousTitle
            self.hud.display(draft.isEmpty ? "Finishing…" : draft,"Refining · Esc to cancel",tone:.busy)
        }
        timeout()
    }
    private func timeout() {
        let token=session
        let task=DispatchWorkItem { [weak self] in
            guard let self, self.session==token, self.waiting else {return}
            self.paste.cancel()
            self.pasteWanted=false
            if self.accepting {self.complete()}
            else {self.cancel();self.hud.display("Reader timed out",tone:.warning,seconds:3)}
        }
        cleanup=task
        DispatchQueue.main.asyncAfter(deadline:.now()+(refine ? 15:3),execute:task)
    }
    @discardableResult
    private func cancelByUser() -> Bool {
        if let session=practice?.session, session.busy {
            disarm()
            session.cancelTake()
            haptics.cancelled()
            return true
        }
        guard arming || started || waiting || paste.pending || waitingForReader != nil else {return false}
        let liveCapture = !demo || arming || waitingForReader != nil
        cancel()
        if liveCapture { haptics.cancelled() }
        return true
    }
    private func cancel() {
        haptics.reset()
        waitingForReader=nil
        disarm()
        practice?.session.cancelTake()
        shortcut.clearSession()
        session+=1; started=false; holding=false; waiting=false; accepting=false
        cleanup?.cancel();paste.cancel()
        studio.stop(1)
        previousTitle=""
        hud.track()
        hud.hide()
        updateIcon()
    }
    private func openVideo(_ url:URL) {
        begin(video:true);holding=false
        hud.beginCapture(handsFree:replayMode)
        studio.play(url)
    }
    private func endDemo() {
        if !demo || !started {return}
        hud.retract()
        if replayMode {replayEnd=ProcessInfo.processInfo.systemUptime}
        cleanup?.cancel(); started=false; waiting=true; refine=true
        pasteWanted=false
        updateIcon()
        hud.track()
        hud.display(studio.phrases.isEmpty ? "" : previousTitle,tone:.busy)
        timeout()
    }
    private func handle(_ event: ReaderEvent) {
        switch event.event {
        case "ready":
            practice?.session.updateReader(ready:true,failed:false)
            if models.useFlare && prefs.bool(forKey:"deepModel") {studio.reader.command(2)}
            if let locked=waitingForReader {
                press(handsFree:locked)
            } else if replayMode { hint() } else { refreshSetup(force:true) }
            if let d=testDir,!checkedReady {
                checkedReady=true
                try? (shortcut.combo+" "+(shortcut.error ?? (shortcut.isRegistered ? "registered":"inactive"))+"\n").write(to:d.appendingPathComponent("registration.txt"),atomically:true,encoding:.utf8)
                DispatchQueue.main.asyncAfter(deadline:.now()+0.65) { if self.session == 0 && !self.started && !self.waiting {
                    self.hud.snapshot(d.appendingPathComponent("hint.png"))
                    let info="Metal \(self.hud.pearl.ready) AX \(self.paste.trusted) Camera \(AVCaptureDevice.authorizationStatus(for:.video) == .authorized)"
                    try? info.write(to:d.appendingPathComponent("status.txt"),atomically:true,encoding:.utf8)
                    if !self.replayMode && CommandLine.arguments.contains("--practice") { self.openPractice() }
                } }
                if let i=CommandLine.arguments.firstIndex(of:"--replay"),CommandLine.arguments.count>i+1 {
                    let url=URL(fileURLWithPath:CommandLine.arguments[i+1])
                    DispatchQueue.main.asyncAfter(deadline:.now()+1) { self.openVideo(url) }
                }
            }
        case "llm":
            if event.text == "failed" {prefs.set(false,forKey:"deepModel")}
        case "reset": accepting=started || waiting
        case "face":
            guard started,accepting else{return}
            if holding {
                let now=ProcessInfo.processInfo.systemUptime
                lastFrame=now
                if studio.found {
                    lastSeen=now
                    if !seenFace {
                        seenFace=true
                        hud.signal(.recording)
                        haptics.ready()
                        if soundEnabled { sounds.open() }
                        if !previousTitle.isEmpty {
                            hud.display(previousTitle,tone:.live)
                        }
                    }
                } else if studio.hasFirstFrame && now-max(startedAt,lastSeen)>0.5 {
                    seenFace=false
                    hud.signal(.position)
                }
            }
            hud.track(x:event.x ?? 0,y:event.y ?? 0,power:event.motion ?? 0)
            if demo,replayMode,let d=testDir {
                replayMotion.append(hud.pearl.target)
                if replayMotion.count==62 {hud.snapshot(d.appendingPathComponent("floating.png"))}
            }
            if !holding && studio.phrases.isEmpty {
                let t = studio.found || ProcessInfo.processInfo.systemUptime-startedAt<0.7 ? "" : "Move into view"
                if t != previousTitle || (studio.found && hud.b.tone != .live) {
                    previousTitle=t
                    hud.display(t,tone:studio.found ? .live:.neutral)
                }
            }
        case "boundary":
            guard waiting,accepting else{return}
            acknowledged=true
            if !refine || studio.phrases.allSatisfy({$0.done}) {complete()}
        case "pending","partial","final":
            guard accepting, started || waiting else { return }
            if waiting && acknowledged && studio.phrases.allSatisfy({$0.done}) { complete();return }
            updateCaption()
        case "exited":
            practice?.session.updateReader(ready:false,failed:true)
            cancel();hud.display("Reader stopped","Restart from the Speechless menu",tone:.warning,seconds:5)
        default:break
        }
    }
    private func updateCaption() {
        // Keep Studio's recognition results raw for the final whole-message pass.
        // The visible title is also reused on release and after tracking resumes.
        let token = session
        studio.reader.preview(studio.phrases.last?.text ?? "") { [weak self] caption in
            guard let self, self.session == token, self.accepting, self.started || self.waiting else { return }
            self.previousTitle = caption
            guard !self.holding || self.seenFace else { return }
            self.hud.display(caption, self.waiting && !self.demo ? "Refining · Esc to cancel" : "",
                             tone: self.waiting ? .busy : .live)
        }
    }
    private var capturedWords: String {
        studio.phrases.map(\.text).filter{!$0.isEmpty}.joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private func complete() {
        guard waiting, accepting else {return}
        accepting=false;cleanup?.cancel()
        let text=capturedWords
        let token=session
        studio.reader.format(text) { [weak self] formatted in
            guard let self, self.session == token, self.waiting else { return }
            self.deliver(formatted)
        }
    }
    private func deliver(_ text:String) {
        waiting=false
        // Keep only the pending clipboard handoff and the visible caption.
        defer {
            previousTitle = ""
            studio.clear()
        }
        guard !text.isEmpty else {
            paste.cancel()
            hud.display("No phrase detected","Hold Right Option and wait for “Speak now”",seconds:2)
            return
        }
        if demo {
            hud.display(text,"Video · "+(studio.phrases.last?.model ?? "Preview"),tone:.done,seconds:4)
            if let d=testDir, CommandLine.arguments.contains("--replay") {
                let timing=ProcessInfo.processInfo.systemUptime-replayEnd
                let report="Final after \(timing) s. Decoder: \(studio.phrases.map(\.model))"
                try? report.write(to:d.appendingPathComponent("timing.txt"),atomically:true,encoding:.utf8)
                DispatchQueue.main.asyncAfter(deadline:.now()+0.7) {
                    guard self.demo,!self.started else{return}
                    self.hud.snapshot(d.appendingPathComponent("final.png"))
                    let stats=self.replayMotion.map { "\($0.x) \($0.y) \($0.z)" }.joined(separator:"\n")
                    try? stats.write(to:d.appendingPathComponent("tracking.txt"),atomically:true,encoding:.utf8)
                    try? "Video processed. Clipboard untouched.".write(to:d.appendingPathComponent("replay-success.txt"),atomically:true,encoding:.utf8)
                }
            }
            return
        }
        guard NSPasteboard.general.changeCount==lastBoard else {
            paste.cancel()
            hud.display(text,"Clipboard changed · skipped copy",tone:.warning,seconds:4)
            return
        }
        let token=session
        paste.deliver(text,paste:pasteWanted) { [weak self] result in
            guard let self,self.session==token else{return}
            let msg=self.pasteWanted && !self.paste.trusted && result.hasPrefix("Copied") ? "Copied · enable Accessibility for auto-paste" : result
            self.hud.display(text,msg,tone:.done,seconds:2.8)
        }
    }
}

extension SpeechlessApp {
    @discardableResult
    private func item(_ menu:NSMenu,_ title:String,_ action:Selector?=nil,checked:Bool=false,value:String?=nil)-> NSMenuItem {
        let entry=NSMenuItem(title:title,action:action,keyEquivalent:"")
        entry.target=self;entry.state=checked ? .on:.off;entry.representedObject=value
        menu.addItem(entry)
        return entry
    }
    private func submenu(_ menu:NSMenu,_ title:String)->NSMenu {
        let nested=NSMenu(title:title)
        item(menu,title).submenu=nested
        return nested
    }
    func menuNeedsUpdate(_ menu:NSMenu) {
        menu.removeAllItems()
        let version = Bundle.main.object(forInfoDictionaryKey: "SpeechlessDisplayVersion") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        item(menu,version.map { "Speechless  \($0)" } ?? "Speechless")
        if started || waiting || paste.pending {
            if shortcut.locked && started {
                item(menu,"Tap Right Option to finish")
                item(menu,"Finish transcription",#selector(finishHandsFree))
            }
            item(menu,"Cancel · Esc",#selector(abortCapture))
        } else if !booted {
            item(menu,"Set up models…",#selector(openModels))
        } else if studio.failed {
            item(menu,"Restart reader",#selector(restartReader))
        } else if !studio.ready {
            item(menu,"Warming up…")
        } else if needsAX {
            item(menu,"Open Accessibility Settings…",#selector(permission))
        } else if pendingRight {
            if !CGPreflightListenEventAccess() {item(menu,"Enable Input Monitoring…",#selector(permission))}
            item(menu,"Retry Right Option",#selector(retrySetup))
        } else {
            item(menu,needsCamera ? "Right Option connected" : "Hold Right Option to dictate",#selector(showHint))
        }
        if booted && !models.showing && !started && !waiting && !pendingRight && !needsCamera && !needsAX {
            item(menu,"Double-tap for hands-free",#selector(showHint))
        }
        if booted && !models.showing && !started && !waiting && !arming && waitingForReader == nil {
            item(menu,"Playground & Practice…",#selector(openPractice))
        }
        if let e=shortcut.error { item(menu,e) }
        if !studio.warning.isEmpty {item(menu,studio.warning)}
        if needsCamera { item(menu,"Allow camera access…",#selector(allowCamera)) }
        if needsAX || pendingRight {
            item(menu,"Show installed app in Finder",#selector(revealApp))
        }
        menu.addItem(.separator())
        item(menu,"Sound effects",#selector(toggleSound),checked:soundEnabled)
        item(menu,"Trackpad haptics",#selector(toggleHaptics),checked:haptics.enabled)
            .toolTip="One tap when ready, one when you finish, two on cancel. Rest a finger on a Force Touch trackpad."
        item(menu,"Automatic punctuation",canChangeModels ? #selector(togglePunctuation) : nil,checked:models.usePunctuation)
            .toolTip="Add capitals and punctuation to live captions and finished dictation on this Mac."
        item(menu,"Paste when finished",#selector(togglePaste),checked:prefs.bool(forKey:"pasteOnRelease"))
        item(menu,"Wait for refined text",#selector(toggleWait),checked:prefs.bool(forKey:"waitForFinal")).toolTip="Wait for the slower model to finish before copying and pasting."
        let settings=submenu(menu,"Settings")
        item(settings,"Models…",canChangeModels || models.showing ? #selector(openModels) : nil)
        if Bundle.main.url(forResource:"Acknowledgements",withExtension:"txt") != nil {
            item(settings,"Acknowledgements",#selector(openAcknowledgements))
        }
        if PracticeUpload().configured && PracticeUpload().hasReceipts && !withdrawing && practice?.session.sending != true {
            item(settings,"Remove shared clips…",#selector(removePractice))
        }
        if haptics.enabled && !started && !waiting && !arming && waitingForReader == nil && practice?.session.active != true {
            item(settings,"Test trackpad haptics",#selector(testHaptics))
                .toolTip="Rest a finger on your trackpad to feel the ready tap."
        }
        let cameras=submenu(settings,"Camera")
        for device in studio.camera.devices {
            item(cameras,device.localizedName,#selector(selectCamera(_:)),checked:device.uniqueID==studio.camera.selectedID,value:device.uniqueID)
        }
        if models.useFlare && FileManager.default.fileExists(atPath:ModelFiles().root.appendingPathComponent("Qwen/config.json").path) {
            item(settings,studio.llm=="loading" ? "Loading FLARE-LLM…" : "Use FLARE-LLM",#selector(setModel),checked:["ready","loading"].contains(studio.llm)).toolTip="Refines finished phrases with the larger model. Uses approximately 16 GB."
        }
        if booted { item(settings,"Restart reader",#selector(restartReader)) }
        menu.addItem(.separator())
        if !models.showing && !started && !waiting && studio.ready && practice?.session.busy != true {item(menu,"Read video…",#selector(readVideo))}
        menu.addItem(.separator())
        item(menu,"Quit Speechless",#selector(quit)).keyEquivalent="q"
    }
    @objc private func showHint(){hint()}
    @objc private func restartReader(){
        cancel()
        studio.restart()
        practice?.session.updateReader(ready:studio.ready,failed:studio.failed)
        if practice == nil {hud.display("Restarting reader…",tone:.busy)}
    }
    @objc private func finishHandsFree(){
        guard shortcut.locked,started,holding else{return}
        shortcut.clearSession()
        release()
    }
    @objc private func abortCapture(){cancelByUser()}
    @objc private func allowCamera(){
        if AVCaptureDevice.authorizationStatus(for:.video) == .notDetermined {
            guard !requestedCamera else{return}
            requestedCamera=true
            AVCaptureDevice.requestAccess(for:.video){ _ in DispatchQueue.main.async {
                self.requestedCamera=false
                if self.practice != nil { self.refreshPracticeAccess() }
                else if !self.started && !self.waiting { self.refreshSetup(force:true) }
            } }
        } else { openPrivacyPane(.camera) }
    }
    private func openPrivacyPane(_ step: SetupAccess.Step) {
        guard let destination = step.settingsURL else { return }
        if !NSWorkspace.shared.open(destination) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security")!)
        }
    }

    @objc private func permission(){
        if paste.trusted {
            if setupAccess.step == .inputMonitoring {
                _ = CGRequestListenEventAccess()
                openPrivacyPane(.inputMonitoring)
            }
            else { retrySetup() }
            return
        }
        if !requestedAccess {
            requestedAccess=true
            paste.requestPermission()
        }
        // The prompt alone can be suppressed after an earlier denial.
        openPrivacyPane(.accessibility)
    }
    @objc private func openAcknowledgements() {
        if let url = Bundle.main.url(forResource:"Acknowledgements",withExtension:"txt") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func togglePaste(){
        let next = !prefs.bool(forKey:"pasteOnRelease")
        prefs.set(next,forKey:"pasteOnRelease")
        if !next {pasteWanted=false;paste.cancel()}
        if next && !paste.trusted {permission()}
    }
    @objc private func toggleWait(){
        let next = !prefs.bool(forKey:"waitForFinal")
        if !next && prefs.bool(forKey:"deepModel") {setModel()}
        prefs.set(next,forKey:"waitForFinal")
    }
    @objc private func toggleSound(){prefs.set(!soundEnabled,forKey:"soundEffects")}
    @objc private func toggleHaptics(){
        haptics.enabled.toggle()
        prefs.set(haptics.enabled,forKey:"trackpadHaptics")
    }
    @objc private func testHaptics(){ haptics.preview() }
    @objc private func retrySetup(){refreshSetup(force:true)}
    @objc private func revealApp(){NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])}
    @objc private func selectCamera(_ sender:NSMenuItem) {
        if let id=sender.representedObject as? String { cancel();studio.camera.select(id);prefs.set(id,forKey:"device") }
    }
    @objc private func setModel(){
        let next = !["ready","loading"].contains(studio.llm)
        prefs.set(next,forKey:"deepModel")
        studio.reader.command(next ? 2:3)
        if next {prefs.set(true,forKey:"waitForFinal");hud.display("Loading FLARE-LLM…",tone:.busy,seconds:2)}
    }
    @objc private func readVideo(){
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.movie,.video]
        panel.allowsMultipleSelection=false
        panel.level = .floating
        panel.begin { [weak self] response in
            guard let self, response == .OK,let url=panel.url,!self.started,!self.waiting else{return}
            self.openVideo(url)
        }
    }
    @objc private func quit(){NSApp.terminate(nil)}
}

extension SpeechlessApp {
    private var canChangeModels: Bool {
        !started && !waiting && !arming && waitingForReader == nil && !models.showing &&
            practice?.session.busy != true && practice?.session.sending != true
    }

    private func configureReader() {
        let changed = studio.reader.useFlare != models.useFlare
        studio.reader.useFlare = models.useFlare
        studio.reader.usePunctuation = models.usePunctuation
        if !booted {
            booted = true
            studio.boot()
        } else if changed || studio.failed {
            studio.restart()
        }
        practice?.session.updateReader(ready:studio.ready,failed:studio.failed)
    }

    @objc private func togglePunctuation() {
        guard canChangeModels else { return }
        let enabled = !models.usePunctuation
        if !models.setPunctuation(enabled) {
            showModels(enablePunctuation: true)
        } else if booted {
            studio.reader.usePunctuation = enabled
        }
    }

    @objc private func openModels() { showModels(returnToPlayground: !booted) }

    private func showModels(returnToPlayground: Bool = false, enablePunctuation: Bool = false) {
        if models.showing { practice?.show(); return }
        guard canChangeModels else { return }
        closeAfterSetup = !returnToPlayground && practice == nil
        models.show(enablePunctuation: enablePunctuation)
        openPractice()
    }

    private func applyModels() {
        configureReader()
        if closeAfterSetup { practice?.window.performClose(nil) }
    }

    private func dismissModels() {
        models.dismiss()
        if !booted && models.ready { configureReader() }
        if closeAfterSetup || !booted { practice?.window.performClose(nil) }
    }

    @objc private func openPractice() {
        guard !started,!waiting,!arming,waitingForReader == nil else {return}
        if let practice { practice.show(); return }
        if !booted && !models.showing { showModels(returnToPlayground:true); return }
        paste.cancel()
        shortcut.clearSession()
        hud.hide()
        let session=PracticeSession(deviceID:prefs.string(forKey:"device"),reader:studio.reader)
        session.updateReader(ready:studio.ready,failed:studio.failed)
        session.onPermissions={ [weak self] in self?.checkPracticePermissions() }
        session.needsAccessibility={ [weak self] in self?.needsAX ?? true }
        session.needsInputMonitoring={ [weak self] in self?.setupAccess.step == .inputMonitoring }
        session.needsShortcutRetry={ [weak self] in self?.setupAccess.step == .reconnect }
        session.permissions(available:permissionsReady, hint:permissionsReady ? "" : setupAccess.instruction)
        let controller=PracticeWindow(session:session,setup:models)
        practice=controller
        session.onRestart={ [weak self] in self?.restartReader() }
        session.onFinish={ [weak self] in self?.haptics.finish() }
        session.onCue={ [weak self] cue in
            guard let self else {return}
            if let cue {
                if cue == .starting || cue == .warming { self.hud.beginCapture(cue:cue) }
                else { self.hud.signal(cue) }
                if cue.ready {
                    self.haptics.ready()
                    if self.soundEnabled {self.sounds.open()}
                }
            } else {
                self.haptics.reset()
                self.hud.hide()
            }
            self.updateIcon()
        }
        controller.onInterruption={ [weak self] in
            guard let self,self.practicePress else {return}
            self.disarm()
            self.shortcut.clearSession()
        }
        controller.onDismiss={ [weak self] in
            guard let self else{return}
            if self.practicePress {
                self.practicePress=false
                self.shortcut.clearSession()
            }
            if self.booted && !self.models.showing && !self.closeAfterSetup &&
                self.practice?.session.needsPermission == false && self.permissionsReady {
                self.prefs.set(true,forKey:"practiceIntroduced")
            }
            self.closeAfterSetup = false
            if self.models.showing { self.models.dismiss() }
            self.practice=nil
            if !self.booted && self.models.ready { self.configureReader() }
            if self.booted && !self.started && !self.waiting {self.refreshSetup(force:true)}
        }
        controller.show()
    }

    private func checkPracticePermissions() {
        guard let session=practice?.session, !session.busy else {return}
        switch setupAccess.step {
        case .accessibility, .inputMonitoring: permission()
        case .reconnect, .ready: refreshPracticeAccess()
        case .camera: allowCamera()
        }
    }

    @objc private func removePractice() {
        let client=PracticeUpload()
        guard !withdrawing,client.hasReceipts else {return}
        let confirm=NSAlert()
        confirm.messageText="Remove shared practice clips?"
        confirm.informativeText="This removes the original practice sets shared from this Mac from Speechless storage. It can’t undo training that has already happened."
        confirm.addButton(withTitle:"Cancel")
        confirm.addButton(withTitle:"Remove clips")
        NSApp.activate(ignoringOtherApps:true)
        guard confirm.runModal() == .alertSecondButtonReturn else {return}
        withdrawing=true
        Task { @MainActor in
            defer { self.withdrawing=false }
            do {
                try await client.withdrawAll()
                self.hud.display("Shared clips removed",tone:.done,seconds:3)
            } catch {
                self.hud.display(error.localizedDescription,tone:.warning,seconds:5)
            }
        }
    }
}
