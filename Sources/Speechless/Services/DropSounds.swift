import AppKit

/// Short, soft cues generated once in memory. NSSound uses the Mac's output level.
final class DropSounds {
    private let rise = NSSound(data: wave(opening: true))
    private let fall = NSSound(data: wave(opening: false))

    func open() { rise?.play() }
    func close() { fall?.play() }

    private static func wave(opening: Bool) -> Data {
        let rate = 48_000
        let count = opening ? 4_320 : 4_800
        let bytes = UInt32(count * 2)
        var data = Data(capacity: 44 + Int(bytes))
        func write<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        write(bytes + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        write(UInt32(16))
        write(UInt16(1)) // Linear PCM
        write(UInt16(1)) // Mono
        write(UInt32(rate))
        write(UInt32(rate * 2))
        write(UInt16(2))
        write(UInt16(16))
        data.append(contentsOf: "data".utf8)
        write(bytes)

        // A rounded pressure pulse with a slight pitch bend and a rapidly
        // damped second resonance. Both ends taper to zero to avoid clicks.
        let start = opening ? 285.0 : 362.0
        let end = opening ? 420.0 : 240.0
        let gain = opening ? 0.042 : 0.035
        var phase = 0.0
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            let frequency = end + (start - end) * exp(-t / 0.015)
            let attack = min(1.0, t / 0.005)
            let release = min(1.0, Double(count - 1 - i) / 720.0)
            let envelope = (0.5 - 0.5 * cos(.pi * attack)) * exp(-t / 0.022) * release * release
            let voice = sin(phase) + 0.14 * exp(-t / 0.012) * sin(1.91 * phase)
            write(Int16((gain * envelope * voice * 32_767).rounded()))
            phase += 2 * .pi * frequency / Double(rate)
        }
        return data
    }
}
