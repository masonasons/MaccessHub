// Checks Progress Pulse's start, halfway and finish logic, its pitch curve and
// the resampler. Run with `make check`.
import Foundation

@main
struct ProgressPulseCheck {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        print("\(condition ? "PASS" : "FAIL"): \(name)")
        if !condition { failures += 1 }
    }

    static func main() {
        typealias P = ProgressPulse
        check(P.milestone(from: nil, to: 0) == .start, "a new bar near 0 starts")
        check(P.milestone(from: nil, to: 40) == nil, "a bar first seen part way does not start")
        check(P.milestone(from: 80, to: 2) == .start, "dropping back below 10 starts again")
        check(P.milestone(from: 5, to: 2) == nil, "moving about below 10 is not a new start")
        check(P.milestone(from: 49, to: 50) == .halfway, "crossing 50 is halfway")
        check(P.milestone(from: 30, to: 70) == .halfway, "jumping past 50 is halfway")
        check(P.milestone(from: 50, to: 51) == nil, "past halfway, nothing")
        check(P.milestone(from: 99, to: 100) == .finish, "reaching 100 finishes")
        check(P.milestone(from: 40, to: 100) == .finish, "a jump to 100 finishes rather than halfway")
        check(P.milestone(from: 100, to: 100) == nil, "staying at 100 does not finish twice")

        check(P.rate(percent: 50, semitones: 12) == 1, "halfway plays at the file's pitch")
        check(abs(P.rate(percent: 0, semitones: 12) - pow(2, -0.5)) < 1e-9, "0 percent is half an octave down")
        check(abs(P.rate(percent: 100, semitones: 24) - 2) < 1e-9, "100 percent with two octaves is an octave up")
        check(P.rate(percent: 0, semitones: 0) == 1, "no pitch change keeps the pitch")

        let ramp: [Float] = (0..<9).map(Float.init)
        check(P.resample(ramp, rate: 1) == ramp, "rate 1 leaves the sound alone")
        check(P.resample(ramp, rate: 2) == [0, 2, 4, 6, 8], "an octave up skips every other sample")
        check(P.resample(ramp, rate: 0.5) == (0..<17).map { Float($0) / 2 }, "an octave down interpolates")

        let ids = Set(P.sounds.map(\.id))
        check(P.sounds.count == 14 && ids.count == 14, "14 distinct sounds")
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/ProgressPulse")
        let missing = ids.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0).wav").path) }
        check(missing.isEmpty, "every sound has its file (missing: \(missing.sorted()))")
        check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("LICENSE.txt").path), "the licence ships with them")

        print(failures == 0 ? "All Progress Pulse checks passed." : "\(failures) Progress Pulse check(s) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
