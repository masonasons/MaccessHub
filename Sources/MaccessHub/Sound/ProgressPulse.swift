import Foundation

/// Progress bar sounds from Progress Pulse, an NVDA add-on by Mohd Farhan
/// Hussain (https://github.com/mohd-farhan-developer/Progress_Pulse, GPL-2).
/// The 14 files ship unmodified in Resources/ProgressPulse with the licence;
/// see CREDITS.txt there. The behaviour below follows the add-on's: a sound
/// for each step whose pitch rises as the bar fills, and optional sounds for
/// the start, the halfway point and the end. Written for MaccessHub, not a
/// port of the add-on's code. Free of AVFoundation so it can be checked alone.
enum ProgressPulse {
    struct Sound: Identifiable {
        let id: String
        let title: String
    }

    /// The add-on's names and order: sounds for each step first, then the
    /// whoosh for a start, the ding-dong for halfway and three for the end.
    static let sounds: [Sound] = [
        Sound(id: "drop", title: "Water drop"),
        Sound(id: "tick", title: "Soft tick"),
        Sound(id: "marimba", title: "Marimba"),
        Sound(id: "bubble", title: "Bubble"),
        Sound(id: "kalimba", title: "Kalimba"),
        Sound(id: "glass", title: "Glass tap"),
        Sound(id: "wood", title: "Wood knock"),
        Sound(id: "pluck", title: "Soft pluck"),
        Sound(id: "pop", title: "Pop"),
        Sound(id: "whoosh", title: "Rising whoosh"),
        Sound(id: "dingdong", title: "Ding-dong"),
        Sound(id: "chime", title: "Success chime"),
        Sound(id: "bell", title: "Single bell"),
        Sound(id: "levelup", title: "Level complete"),
    ]

    /// The bundled file for a sound, or nil for none ("").
    static func url(_ id: String) -> URL? {
        guard !id.isEmpty else { return nil }
        return Bundle.main.url(forResource: id, withExtension: "wav", subdirectory: "ProgressPulse")
    }

    enum Milestone: Equatable {
        case start, halfway, finish
    }

    /// What a bar's new percentage means, given the last one seen for it (nil
    /// for a bar not seen before). A bar starts when it first appears below 10
    /// percent or drops back below 10 (the next file of several).
    static func milestone(from previous: Int?, to percent: Int) -> Milestone? {
        guard let previous else { return percent < 10 ? .start : nil }
        if percent < 10, previous >= 10 { return .start }
        if previous < 100, percent >= 100 { return .finish }
        if previous < 50, percent >= 50 { return .halfway }
        return nil
    }

    /// Playback rate for a percentage: 50 percent plays at the file's own
    /// pitch, and the pitch rises by `semitones` in all from 0 to 100.
    static func rate(percent: Int, semitones: Int) -> Double {
        let fraction = Double(min(max(percent, 0), 100)) / 100
        return pow(2, (fraction - 0.5) * Double(semitones) / 12)
    }

    /// Plays `samples` back `rate` times as fast (2 is an octave up and half as
    /// long), with linear interpolation, as the add-on does.
    static func resample(_ samples: [Float], rate: Double) -> [Float] {
        guard rate > 0, samples.count > 1 else { return samples }
        if abs(rate - 1) < 0.0001 { return samples }
        let last = samples.count - 1
        let count = Int(Double(last) / rate) + 1
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let position = Double(i) * rate
            let index = min(Int(position), last)
            let next = min(index + 1, last)
            let t = Float(position - Double(index))
            out[i] = samples[index] + (samples[next] - samples[index]) * t
        }
        return out
    }
}

/// How far the pitch of the step sound rises from 0 to 100 percent.
enum PulsePitchChange: String, Codable, CaseIterable, Identifiable {
    case none, small, medium, large
    var id: String { rawValue }
    var semitones: Int {
        switch self {
        case .none: return 0
        case .small: return 6
        case .medium: return 12
        case .large: return 24
        }
    }
    var title: String {
        switch self {
        case .none: return "No change"
        case .small: return "A little (half an octave)"
        case .medium: return "Medium (an octave)"
        case .large: return "A lot (two octaves)"
        }
    }
}
