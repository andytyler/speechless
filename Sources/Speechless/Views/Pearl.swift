import SwiftUI
import AppKit

/// The key press, hold confirmation and first camera frame are all part of
/// one pull. Only a real recording cue can release the drop and light it.
struct DropMotion {
    static let glintDuration = 0.36
    private(set) var cue: CaptureCue?
    private(set) var progress = 0.0
    private(set) var split = 0.0
    private var pullStart = 0.0
    private var litAt: Double?
    private var hasLit = false
    var priming: Bool { cue?.ready == false }

    mutating func setCue(_ next: CaptureCue?, at now: Double) {
        guard next != cue else { return }
        if next == nil {
            litAt = nil
            hasLit = false
        } else if next == .recording {
            // A momentary tracking loss must not create a second flash.
            if !hasLit { litAt = now; hasLit = true }
        } else if !priming {
            litAt = nil
            pullStart = now
            if cue == nil { progress = 0; split = 0 }
        }
        cue = next
    }

    func glint(at now: Double) -> Double {
        guard cue == .recording, let litAt else { return 0 }
        let age = (now - litAt) / Self.glintDuration
        return age > 0 && age < 1 ? age : 0
    }

    mutating func advance(at now: Double, dt: Double, extending: Bool, handsFree: Bool, reduce: Bool) {
        if reduce {
            progress = extending ? (priming ? 0.32 : 1) : 0
            split = handsFree && extending && !priming ? 1 : 0
        } else if !extending {
            split = max(0, split - dt / 0.16)
            if split < 0.42 { progress = max(0, progress - dt / 0.29) }
        } else if priming {
            // Stretch from the bezel, then ease back under surface tension.
            // The reflection keeps flowing for as long as the camera needs.
            let elapsed = max(0, now - pullStart)
            let pull = min(1, elapsed / 0.54)
            let recoil = 0.081 * (1 - cos(max(0, elapsed - 0.54) * 5.6))
            let reach = 0.12 + 0.31 * (1 - pow(1 - pull, 1.6)) - recoil
            progress = max(reach, progress - dt / 0.23)
            split = max(0, split - dt / 0.16)
        } else {
            progress = min(1, progress + dt / (cue == .recording ? 0.30 : 0.44))
            if handsFree && progress > 0.7 { split = min(1, split + dt / 0.34) }
            else { split = max(0, split - dt / 0.16) }
        }
    }
}

// A single render queue draws the shell and its internal reflections. The
// subtitle layout is independent of the motion stream and never follows it.
final class Pearl: ObservableObject {
    @Published var frame: CGImage?
    private var extending=false
    private var motion = DropMotion()
    var handsFree=false
    var recording:Bool { motion.cue == .recording }
    var target = SIMD3<Double>.zero
    var tone = Bubble.Tone.neutral
    private let draw = DispatchQueue(label:"Speechless.glass",qos:.userInteractive)
    private let makeRenderer: () throws -> GlassRendering
    private var gpu: GlassRendering? // Access only on the serial draw queue.
    private var retryAt = 0.0
    private var generation = 0
    private var lastFullFrame: CGImage?
    private var timer: Timer?
    private var busy=false
    private var pose=SIMD3<Double>.zero
    private var velocity=SIMD3<Double>.zero
    private var last=0.0
    private var phase=0.0
    private var cold=0.0
    var ready:Bool {frame != nil}

    init(makeRenderer: @escaping () throws -> GlassRendering = { try GlassRenderer() }) {
        self.makeRenderer = makeRenderer
    }
    func setCue(_ cue:CaptureCue?) {
        guard motion.cue != cue else { return }
        let beginning = motion.cue == nil
        // In-flight frames from a released key cannot light the next hold.
        if beginning || recording || cue == nil { generation &+= 1 }
        motion.setCue(cue, at:ProcessInfo.processInfo.systemUptime)
        if beginning && motion.priming {
            frame=nil
            pose = .zero; velocity = .zero; target = .zero
        }
    }
    func retract() { setCue(nil); extending=false }
    func start() {
        extending=true
        guard timer?.isValid != true else { return }
        last=ProcessInfo.processInfo.systemUptime-0.016
        let t=Timer(timeInterval:1/60,repeats:true) { [weak self] _ in self?.tick() }
        t.tolerance=0.001
        timer=t
        RunLoop.main.add(t,forMode:.common)
        tick()
    }
    func stop() {
        generation &+= 1
        retryAt = 0
        timer?.invalidate();timer=nil
        extending=false;motion=DropMotion();handsFree=false;frame=nil
        target = .zero; pose = .zero; velocity = .zero
    }
    private func tick() {
        guard !busy else {return}
        let now=ProcessInfo.processInfo.systemUptime
        let dt=min(0.045,max(now-last,0.001))
        last=now
        let reduce=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let to=reduce ? SIMD3(0,0,target.z*0.24) : target
        // Analytic near-critical spring with a faster response for the jaw.
        for i in 0...2 {
            let f = i==2 ? 36.0:22.0
            let delta=pose[i]-to[i]
            let decay=exp(-f*dt)
            let speed=velocity[i]+f*delta
            pose[i]=to[i]+(delta+speed*dt)*decay
            velocity[i]=(velocity[i]-speed*f*dt)*decay
        }
        let energy=pose.z
        if !reduce { phase += dt * ((tone == .busy ? 2.3:0.83)+energy*2.6) }
        cold += ((tone == .done ? 1.0:0.0)-cold)*min(1,dt*9)
        motion.advance(at:now,dt:dt,extending:extending,handsFree:handsFree,reduce:reduce)
        if !extending && motion.progress==0 {stop();return}
        let p=SIMD4<Float>(Float(pose.x),Float(pose.y),Float(energy),Float(phase))
        let s=SIMD4<Float>(Float(cold),Float(motion.glint(at:now)),Float(motion.progress),Float(motion.split))
        guard now >= retryAt else {return}
        let token = generation
        busy=true
        draw.async {
            if self.gpu == nil { self.gpu = try? self.makeRenderer() }
            let image = self.gpu?.render(p,s)
            if image == nil { self.gpu = nil }
            DispatchQueue.main.async {
                self.busy=false
                guard self.generation == token, self.timer != nil else {return}
                guard let image else {
                    // Preserve a visible indicator even if the first frame
                    // after idle failed. Recreate Metal on a bounded cadence.
                    if self.extending && !self.motion.priming { self.frame=self.lastFullFrame }
                    if self.retryAt == 0 { NSLog("Speechless: retrying overlay renderer") }
                    self.retryAt = ProcessInfo.processInfo.systemUptime + 0.5
                    return
                }
                self.retryAt = 0
                if s.z == 1 && s.y == 0 { self.lastFullFrame = image }
                self.frame=image
            }
        }
    }
}

struct Jewel: View {
    @ObservedObject var pearl: Pearl
    var body: some View {
        Group {
            if let image=pearl.frame {
                Image(decorative:image,scale:3).resizable().interpolation(.high)
                    .shadow(color:.black.opacity(0.32),radius:4,y:2.5)
            } else { Color.clear }
        }.frame(width:152,height:74)
         .accessibilityHidden(true)
    }
}
