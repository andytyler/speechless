import ApplicationServices
import Carbon.HIToolbox
import Combine
import Foundation
import IOKit.hidsystem

/// Only a physical right Option transition can start a hold. Once interrupted,
/// the key has to come all the way up before the next hold can begin.
struct RightOptionGesture {
    enum Action { case arm, release, cancel, none }
    private(set) var pressed = false
    private(set) var armed = false

    static func alone(_ flags: CGEventFlags) -> Bool {
        let left = flags.rawValue & UInt64(NX_DEVICELALTKEYMASK) != 0
        return flags.contains(.maskAlternate) && !left &&
            flags.intersection([.maskControl, .maskCommand, .maskShift, .maskSecondaryFn]).isEmpty
    }

    mutating func flagsChanged(key: Int, flags: CGEventFlags) -> Action {
        guard key == kVK_RightOption else {
            // Recover if another modifier was released after a missed Option up.
            if !flags.contains(.maskAlternate) { pressed = false }
            return interrupt()
        }
        let right = flags.rawValue & UInt64(NX_DEVICERALTKEYMASK) != 0
        let eitherSide = UInt64(NX_DEVICERALTKEYMASK | NX_DEVICELALTKEYMASK)
        // Some drivers omit device bits. Use the generic flag only on key code 61.
        let down = right || (flags.rawValue & eitherSide == 0 && flags.contains(.maskAlternate))
        if !down {
            pressed = false
            guard armed else { return .none }
            armed = false
            return flags.intersection([.maskAlternate, .maskShift, .maskCommand, .maskControl, .maskSecondaryFn]).isEmpty
                ? .release : .cancel
        }
        guard !pressed else { return Self.alone(flags) ? .none : interrupt() }
        pressed = true
        armed = Self.alone(flags)
        return armed ? .arm : .none
    }

    mutating func interrupt() -> Action {
        guard armed else { return .none }
        armed = false
        return .cancel
    }
}

final class CaptureShortcut: ObservableObject {
    let combo = "Right Option"
    var isRegistered: Bool {
        guard let tap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }
    @Published private(set) var error: String?
    /// Prepare on the physical down edge. This is provisional until onStart
    /// accepts a hold or the second tap. A provisional press never pastes.
    var onArm: (_ timestamp: Double) -> Void = { _ in }
    var onDisarm: () -> Void = {}
    var onStart: (_ handsFree: Bool) -> Bool = { _ in false }
    var onUp: () -> Void = {}
    var onCancel: () -> Void = {}
    var onEscape: () -> Bool = {false}
    private var consumingEscape = false

    private var active = false
    private var provisional = false
    private var sequence = TapSequence()
    var locked: Bool {sequence.locked}
    private var tap: CFMachPort?
    private var tapHasAccessibility = false
    private var source: CFRunLoopSource?
    private var gesture = RightOptionGesture()
    private var timer: Timer?
    private var missedRelease = false

    /// Retrying after a privacy settings change never registers a different key.
    func start() {
        let trusted = AXIsProcessTrusted()
        guard trusted || CGPreflightListenEventAccess() else {
            unregisterTap()
            report("Right Option needs Accessibility")
            return
        }
        guard !isRegistered || tapHasAccessibility != trusted else { report(nil); return }
        unregisterTap()
        if installTap(trusted: trusted) {
            tapHasAccessibility = trusted
            report(nil)
        } else {
            unregisterTap()
            report(CGPreflightListenEventAccess()
                ? "Right Option disconnected · Retry in Speechless"
                : "Right Option needs Input Monitoring")
        }
    }

    private func report(_ value: String?) {
        if error != value { error = value }
    }

    func stop() {
        unregisterTap()
        report(nil)
    }

    /// Suppress only the Escape that cancels Speechless. No characters are read.
    /// Without Accessibility the listen-only tap still cancels our capture.
    private func installTap(trusted: Bool) -> Bool {
        let events: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = events.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                            options: trusted ? .defaultTap : .listenOnly, eventsOfInterest: mask,
                                            callback: { _, type, event, context in
            if let context {
                let owner = Unmanaged<CaptureShortcut>.fromOpaque(context).takeUnretainedValue()
                if owner.handleEscape(type,event) { return nil }
                if type != .keyUp {owner.receive(type,event)}
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        self.tap = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }

    func handleEscape(_ type:CGEventType, _ event:CGEvent) -> Bool {
        guard type == .keyDown || type == .keyUp,
              event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape) else {return false}
        if type == .keyUp {
            defer {consumingEscape=false}
            return consumingEscape
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {return consumingEscape}
        // Give the app a chance to recognise an in-progress key-down
        // before disarming the provisional hold erases that state.
        consumingEscape=onEscape()
        clearSession()
        return consumingEscape
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        guard let tap else { return }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            resetHold()
            CGEvent.tapEnable(tap: tap, enable: true)
            if !isRegistered {
                unregisterTap()
                report("Right Option disconnected · Retry")
            }
            return
        }
        if IsSecureEventInputEnabled() { resetHold(); return }
        let time=Double(event.timestamp)*1e-9
        if type == .flagsChanged {
            let key=Int(event.getIntegerValueField(.keyboardEventKeycode))
            let action=gesture.flagsChanged(key:key, flags:event.flags)
            if action == .none && key != kVK_RightOption { dispatch(sequence.interrupt()) }
            route(action,at:time)
        } else {
            _ = gesture.interrupt()
            route(.cancel,at:time)
        }
    }

    func route(_ action: RightOptionGesture.Action, at time:Double) {
        switch action {
        case .arm:
            dispatch(sequence.down(at:time))
            if !sequence.locked && !active && !provisional {
                provisional = true
                onArm(time)
            }
            timer?.invalidate()
            missedRelease=false
            let timer=Timer(timeInterval:0.12,repeats:true) { [weak self] _ in self?.checkHold() }
            timer.fireDate=Date(timeIntervalSinceNow:0.20)
            self.timer=timer
            RunLoop.main.add(timer,forMode:.common)
        case .release:
            timer?.invalidate()
            timer=nil
            dispatch(sequence.up(at:time))
            disarm()
        case .cancel:
            timer?.invalidate()
            timer=nil
            dispatch(sequence.interrupt())
            disarm()
        case .none:
            break
        }
    }

    func dispatch(_ action:TapSequence.Action) {
        switch action {
        case .startHeld,.startLocked:
            active=onStart(action == .startLocked)
            if active {
                provisional=false
            } else {
                disarm()
                sequence.reset()
            }
        case .endHeld,.endLocked:
            guard active else{return}
            active=false
            onUp()
        case .cancelHeld:
            guard active else{return}
            active=false
            onCancel()
        case .none: break
        }
    }

    /// Secure input and interrupted sessions can hide a release. Never finalize a missed one.
    private func checkHold() {
        guard gesture.armed, let tap, CGEvent.tapIsEnabled(tap: tap),
              !IsSecureEventInputEnabled() else {
            resetHold()
            return
        }
        // The physical state can change just before the matching event is delivered.
        // Allow one timer tick for that event, then cancel if it really went missing.
        guard RightOptionGesture.alone(CGEventSource.flagsState(.combinedSessionState)) else {
            if missedRelease { resetHold() } else { missedRelease = true }
            return
        }
        missedRelease = false
        // A deliberate single press always finishes hands-free on key-up,
        // even if held slightly longer than the normal double-tap dwell.
        if !sequence.locked { dispatch(sequence.dwell()) }
    }

    private func disarm() {
        guard provisional else { return }
        provisional=false
        onDisarm()
    }

    func clearSession() {
        timer?.invalidate()
        timer=nil
        gesture=RightOptionGesture()
        sequence.reset()
        active=false
        disarm()
    }

    private func resetHold() {
        let notify=active
        clearSession()
        if notify {onCancel()}
    }

    func checkConnection() {
        if (active || provisional) && (!isRegistered || IsSecureEventInputEnabled()) {resetHold()}
    }

    private func unregisterTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        resetHold()
    }

    deinit {
        active=false
        unregisterTap()
    }
}
