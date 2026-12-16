// Inspired by IndentBeeper by Pitermach and Talon (https://github.com/pitermach/IndentBeeper, MIT)
// and NVDA's line indentation reporting.

import Foundation

/// How line indentation is reported when moving between lines.
enum IndentOutput: String, Codable, CaseIterable, Identifiable {
    case beep, speak, both

    var id: String { rawValue }
    var title: String {
        switch self {
        case .beep: return "Beep"
        case .speak: return "Speak"
        case .both: return "Beep and speak"
        }
    }
}

/// When indentation is reported in editable text.
enum IndentReportTiming: String, Codable, CaseIterable, Identifiable {
    case whenChanged, everyIndentedLine

    var id: String { rawValue }
    var title: String {
        switch self {
        case .whenChanged: return "When indentation changes"
        case .everyIndentedLine: return "On every indented line"
        }
    }
}

/// How indent beeps sound.
enum IndentBeepStyle: String, Codable, CaseIterable, Identifiable {
    case classic, pleasant

    var id: String { rawValue }
    var title: String {
        switch self {
        case .classic: return "Classic (NVDA)"
        case .pleasant: return "Pleasant"
        }
    }
}

/// Musical interval between successive indentation steps.
enum IndentPitchScale: String, Codable, CaseIterable, Identifiable {
    case quarterTone, semitone, wholeTone

    var id: String { rawValue }
    var title: String {
        switch self {
        case .quarterTone: return "Quarter tone (24 steps per octave)"
        case .semitone: return "Semitone (12 steps per octave)"
        case .wholeTone: return "Whole tone (6 steps per octave)"
        }
    }

    var stepsPerOctave: Int {
        switch self {
        case .quarterTone: return 24
        case .semitone: return 12
        case .wholeTone: return 6
        }
    }
}

/// How indentation columns map to steps up in pitch.
enum IndentPitchMode: String, Codable, CaseIterable, Identifiable {
    case byLevel, wholeLevelsOnly, everySpace

    var id: String { rawValue }
    var title: String {
        switch self {
        case .byLevel: return "By indent level (stray spaces sound in between)"
        case .wholeLevelsOnly: return "Full indent levels only (ignores stray spaces)"
        case .everySpace: return "Every single space"
        }
    }
}

/// Where indent beeps are placed in stereo.
enum IndentPlacement: String, Codable, CaseIterable, Identifiable {
    case leftToRight, centerToRight, rightToLeft, fixed

    var id: String { rawValue }
    var title: String {
        switch self {
        case .leftToRight: return "Move left to right as indent deepens"
        case .centerToRight: return "Move center to right as indent deepens"
        case .rightToLeft: return "Move right to left as indent deepens"
        case .fixed: return "Fixed, set with Beep pan"
        }
    }
}

/// Settings for NVDA / IndentBeeper-style line indentation reporting.
struct IndentBeeperSettings: Codable, Equatable {
    /// Off until turned on: it watches text fields in every app.
    var enabled = false
    var output: IndentOutput = .beep
    var timing: IndentReportTiming = .whenChanged
    var ignoreBlankLines = true
    var indentWidth = 4
    var tabWidth = 4
    var pitchMode: IndentPitchMode = .byLevel
    var scale: IndentPitchScale = .wholeTone
    var baseHz = 220
    var octaves = 3
    var beepStyle: IndentBeepStyle = .classic
    var beepWaveform: BeepWaveform = .sine
    var beepEnvelope: BeepEnvelope = .cosine
    var beepLengthMs = 40
    var volume = 0.4
    var placement: IndentPlacement = .leftToRight
    var stereoWidth = 80
    var sweepLevels = 6
    var pan = 0

    static let indentWidthRange = 1...8
    static let tabWidthRange = 1...16
    static let baseHzRange = 55...880
    static let octavesRange = 1...4
    static let beepLengthRange = 15...100
    static let stereoWidthRange = 10...100
    static let sweepLevelsRange = 2...20
    static let panRange = -100...100
    static let maxLap = 3
    static let lapExtraSeconds = 0.06

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = c.value(.enabled, default: false)
        output = c.value(.output, default: .beep)
        timing = c.value(.timing, default: .whenChanged)
        ignoreBlankLines = c.value(.ignoreBlankLines, default: true)
        indentWidth = c.value(.indentWidth, default: 4)
        tabWidth = c.value(.tabWidth, default: 4)
        pitchMode = c.value(.pitchMode, default: .byLevel)
        scale = c.value(.scale, default: .wholeTone)
        baseHz = c.value(.baseHz, default: 220)
        octaves = c.value(.octaves, default: 3)
        beepStyle = c.value(.beepStyle, default: .classic)
        beepWaveform = c.value(.beepWaveform, default: .sine)
        beepEnvelope = c.value(.beepEnvelope, default: .cosine)
        beepLengthMs = c.value(.beepLengthMs, default: 40)
        volume = c.value(.volume, default: 0.4)
        placement = c.value(.placement, default: .leftToRight)
        stereoWidth = c.value(.stereoWidth, default: 80)
        sweepLevels = c.value(.sweepLevels, default: 6)
        pan = c.value(.pan, default: 0)
    }

    static func clamp<T: Comparable>(_ value: T, _ range: ClosedRange<T>) -> T {
        min(max(value, range.lowerBound), range.upperBound)
    }

    static func panDescription(_ pan: Int) -> String {
        if pan == 0 { return "Center" }
        return "\(abs(pan)) percent \(pan < 0 ? "left" : "right")"
    }

    /// Integer identity used by `IndentTracker` to tell whether indentation changed.
    func trackingToken(forColumns columns: Int) -> Int {
        let cols = max(0, columns)
        let width = max(1, Self.clamp(indentWidth, Self.indentWidthRange))
        switch pitchMode {
        case .byLevel, .everySpace: return cols
        case .wholeLevelsOnly: return cols / width
        }
    }

    /// Steps above `baseHz` in units of `scale`.
    func pitchUnits(forColumns columns: Int) -> Double {
        let cols = max(0, columns)
        let width = max(1, Self.clamp(indentWidth, Self.indentWidthRange))
        switch pitchMode {
        case .byLevel: return Double(cols) / Double(width)
        case .wholeLevelsOnly: return Double(cols / width)
        case .everySpace: return Double(cols)
        }
    }

    /// Frequency and duration for `columns` of leading whitespace. Past the top
    /// of the configured octave span, the scale wraps back to `baseHz` with a
    /// slightly longer duration per lap (capped at `maxLap`), so deep nesting
    /// never turns piercing and cannot be mistaken for shallow indentation.
    func pitchAndDuration(forColumns columns: Int) -> (frequency: Double, duration: TimeInterval) {
        let units = max(0, pitchUnits(forColumns: columns))
        let width = max(1, Self.clamp(indentWidth, Self.indentWidthRange))
        let minStep = pitchMode == .byLevel ? (1.0 / Double(width)) : 1.0
        let spo = Double(scale.stepsPerOctave)
        let oct = Double(Self.clamp(octaves, Self.octavesRange))
        let topUnits = spo * oct
        let lapSpan = topUnits + minStep
        let rawLap = Int(((units + 1e-9) / lapSpan).rounded(.down))
        let lap = min(rawLap, Self.maxLap)
        let unitsInLap = rawLap > Self.maxLap ? topUnits : max(0, units - Double(rawLap) * lapSpan)
        let base = Double(Self.clamp(baseHz, Self.baseHzRange))
        let frequency = base * pow(2.0, unitsInLap / spo)
        let baseDuration = Double(Self.clamp(beepLengthMs, Self.beepLengthRange)) / 1000.0
        let duration = baseDuration + Double(lap) * Self.lapExtraSeconds
        return (frequency, duration)
    }

    /// Left/right stereo pan (-1...1) for `columns` of leading whitespace.
    func pan(forColumns columns: Int) -> Float {
        if placement == .fixed {
            return Float(Self.clamp(pan, Self.panRange)) / 100
        }
        let width = Float(Self.clamp(stereoWidth, Self.stereoWidthRange)) / 100
        let indentSize = max(1, Self.clamp(indentWidth, Self.indentWidthRange))
        let fullColumns = Double(indentSize * Self.clamp(sweepLevels, Self.sweepLevelsRange))
        let fraction = Float(min(1.0, max(0.0, Double(max(0, columns)) / fullColumns)))
        switch placement {
        case .leftToRight: return -width + 2 * width * fraction
        case .centerToRight: return width * fraction
        case .rightToLeft: return width - 2 * width * fraction
        case .fixed: return Float(Self.clamp(pan, Self.panRange)) / 100
        }
    }
}

/// Measured leading indentation on one line of text.
struct IndentMeasurement: Equatable {
    let spaces: Int
    let tabs: Int
    let columns: Int
    let hasContent: Bool
    let spoken: String

    var isCompletelyEmpty: Bool { columns == 0 && !hasContent }

    private enum RunKind {
        case space
        case tab
    }

    private static func isLineBreakScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x000A, 0x000D, 0x2028, 0x2029: return true
        default: return false
        }
    }

    private static func isLineBreakUnit(_ unit: unichar) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }

    /// Counts leading indentation only (spaces, non-breaking spaces, and tabs),
    /// stopping at any other character or line break so trailing newlines and
    /// interior whitespace are never counted.
    static func measure(_ line: String, tabWidth: Int = 4) -> IndentMeasurement {
        let width = max(1, tabWidth)
        var spaces = 0
        var tabs = 0
        var columns = 0
        var hasContent = false
        var inIndent = true
        var runs: [(kind: RunKind, count: Int)] = []

        func record(_ kind: RunKind) {
            if let last = runs.last, last.kind == kind {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((kind, 1))
            }
        }

        for scalar in line.unicodeScalars {
            if inIndent {
                if scalar.value == 0x0020 || scalar.value == 0x00A0 {
                    spaces += 1
                    columns += 1
                    record(.space)
                } else if scalar.value == 0x0009 {
                    tabs += 1
                    columns += width
                    record(.tab)
                } else {
                    inIndent = false
                    if !isLineBreakScalar(scalar) {
                        hasContent = true
                        break
                    }
                }
            } else if !isLineBreakScalar(scalar) {
                hasContent = true
                break
            }
        }

        let spoken: String
        if columns == 0 {
            spoken = "No indent"
        } else {
            spoken = runs.map { run in
                switch run.kind {
                case .space: return run.count == 1 ? "1 space" : "\(run.count) spaces"
                case .tab: return run.count == 1 ? "1 tab" : "\(run.count) tabs"
                }
            }.joined(separator: ", ")
        }

        return IndentMeasurement(spaces: spaces, tabs: tabs, columns: columns, hasContent: hasContent, spoken: spoken)
    }

    /// Extracts the 0-based line number and line text at `utf16CaretOffset`
    /// from a full document string (used when AX parameterized line queries
    /// are unavailable).
    static func extractLine(from text: String, utf16CaretOffset: Int) -> (lineNumber: Int, line: String) {
        let ns = text as NSString
        let len = ns.length
        if len == 0 { return (0, "") }
        let offset = min(max(0, utf16CaretOffset), len)

        func countLineBreaks(upTo limit: Int) -> Int {
            var count = 0
            var i = 0
            while i < limit {
                let ch = ns.character(at: i)
                if ch == 0x0D {
                    count += 1
                    if i + 1 < limit && ns.character(at: i + 1) == 0x0A {
                        i += 2
                        continue
                    }
                } else if ch == 0x0A || ch == 0x2028 || ch == 0x2029 {
                    count += 1
                }
                i += 1
            }
            return count
        }

        if offset == len && isLineBreakUnit(ns.character(at: len - 1)) {
            return (countLineBreaks(upTo: len), "")
        }

        let probe: Int
        if offset < len && offset > 0 && ns.character(at: offset - 1) == 0x0D && ns.character(at: offset) == 0x0A {
            probe = offset - 1
        } else {
            probe = offset
        }

        var lineStart = probe
        while lineStart > 0 && !isLineBreakUnit(ns.character(at: lineStart - 1)) {
            lineStart -= 1
        }

        var lineEnd = probe
        while lineEnd < len && !isLineBreakUnit(ns.character(at: lineEnd)) {
            lineEnd += 1
        }

        let lineNumber = countLineBreaks(upTo: lineStart)
        let line = ns.substring(with: NSRange(location: lineStart, length: lineEnd - lineStart))
        return (lineNumber, line)
    }
}

/// Tracks indentation state per focused control and decides when a cursor move
/// or edit should be reported.
struct IndentTracker<ElementID: Equatable> {
    private(set) var currentElement: ElementID?
    private(set) var lastToken = 0
    private(set) var lastLine: Int?

    init() {}

    mutating func reset() {
        currentElement = nil
        lastToken = 0
        lastLine = nil
    }

    mutating func update(element: ElementID, lineNumber: Int?, line: String,
                         settings: IndentBeeperSettings) -> IndentMeasurement? {
        if currentElement != element {
            currentElement = element
            lastToken = 0
            lastLine = nil
        }

        let measurement = IndentMeasurement.measure(line, tabWidth: settings.tabWidth)
        if settings.ignoreBlankLines && measurement.isCompletelyEmpty {
            lastLine = lineNumber
            return nil
        }

        let token = settings.trackingToken(forColumns: measurement.columns)
        let shouldReport: Bool
        switch settings.timing {
        case .whenChanged:
            shouldReport = (token != lastToken)
        case .everyIndentedLine:
            let lineChanged = (lineNumber != nil && lineNumber != lastLine)
            shouldReport = (token != lastToken) || (lineChanged && token > 0)
        }

        lastToken = token
        lastLine = lineNumber
        return shouldReport ? measurement : nil
    }
}
