// Checks indentation measurement, blank-line handling, change tracking,
// configurable indent width, pitch/lap calculation, stereo sweep panning,
// UTF-16 line extraction, and settings decoding. Run with `make check`.
import Foundation

// Settings.swift is not built here; this is the helper IndentBeeperSettings needs from it.
extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, default defaultValue: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? defaultValue
    }
}

@main
struct IndentBeeperCheck {
    static var failures = 0

    static func check(_ condition: Bool, _ name: String) {
        print("\(condition ? "PASS" : "FAIL"): \(name)")
        if !condition { failures += 1 }
    }

    static func approx(_ a: Double, _ b: Double, tol: Double = 1e-6) -> Bool {
        abs(a - b) <= tol
    }

    static func approx(_ a: Float, _ b: Float, tol: Float = 1e-5) -> Bool {
        abs(a - b) <= tol
    }

    static func main() {
        // Leading spaces and interior whitespace.
        check(IndentMeasurement.measure("").columns == 0, "empty string has 0 columns")
        check(IndentMeasurement.measure("   x").columns == 3, "3 leading spaces")
        check(IndentMeasurement.measure("  ").columns == 2, "2 spaces without content")
        check(IndentMeasurement.measure("x   ").columns == 0, "interior/trailing spaces ignored")

        // Tabs and mixed indentation (tabs never double-counted; stray space before tab detected).
        check(IndentMeasurement.measure("\tx").columns == 4, "1 tab is 4 columns")
        check(IndentMeasurement.measure("\t\tx").columns == 8, "2 tabs is 8 columns")
        check(IndentMeasurement.measure(" \tx").columns == 5, "1 space + 1 tab is 5 columns")

        // Blank indented lines with trailing newlines (fixes pitermach/IndentBeeper Issue #4).
        let blankTabLF = IndentMeasurement.measure("\t\n")
        let blankTabCRLF = IndentMeasurement.measure("\t\r\n")
        let codeTabLF = IndentMeasurement.measure("\tx\n")
        check(blankTabLF.columns == 4 && !blankTabLF.hasContent, "tab + LF stays 4 columns")
        check(blankTabCRLF.columns == 4 && !blankTabCRLF.hasContent, "tab + CRLF stays 4 columns")
        check(codeTabLF.columns == 4 && codeTabLF.hasContent, "tab + content + LF is 4 columns")

        // Non-breaking spaces (macOS Option+Space).
        check(IndentMeasurement.measure("\u{00A0}\u{00A0}x").columns == 2, "NBSP counts as space")

        // Spoken descriptions.
        check(IndentMeasurement.measure("abc").spoken == "No indent", "spoken: no indent")
        check(IndentMeasurement.measure(" abc").spoken == "1 space", "spoken: 1 space")
        check(IndentMeasurement.measure("    abc").spoken == "4 spaces", "spoken: 4 spaces")
        check(IndentMeasurement.measure("\tabc").spoken == "1 tab", "spoken: 1 tab")
        check(IndentMeasurement.measure("\t\tabc").spoken == "2 tabs", "spoken: 2 tabs")
        check(IndentMeasurement.measure("\t  abc").spoken == "1 tab, 2 spaces", "spoken: 1 tab, 2 spaces")
        check(IndentMeasurement.measure(" \tabc").spoken == "1 space, 1 tab", "spoken: 1 space, 1 tab")

        // Tracker in .whenChanged mode.
        var settings = IndentBeeperSettings()
        var tracker = IndentTracker<String>()
        check(tracker.update(element: "editor", lineNumber: 0, line: "def foo():", settings: settings) == nil,
              "focusing unindented line is silent")
        check(tracker.update(element: "editor", lineNumber: 1, line: "    x = 1", settings: settings)?.columns == 4,
              "moving onto 4-space line reports 4")
        check(tracker.update(element: "editor", lineNumber: 2, line: "\n", settings: settings) == nil,
              "blank line skipped when ignoreBlankLines is true")
        check(tracker.update(element: "editor", lineNumber: 3, line: "    return x", settings: settings) == nil,
              "resuming same 4-space indent after blank line is silent")

        var reportBlanks = settings
        reportBlanks.ignoreBlankLines = false
        var blankTracker = IndentTracker<String>()
        _ = blankTracker.update(element: "editor", lineNumber: 1, line: "    x = 1", settings: reportBlanks)
        check(blankTracker.update(element: "editor", lineNumber: 2, line: "", settings: reportBlanks)?.spoken == "No indent",
              "blank line reports No indent when ignoreBlankLines is false")

        check(tracker.update(element: "editor", lineNumber: 4, line: "}", settings: settings)?.spoken == "No indent",
              "returning to 0 spaces in same control reports No indent")
        check(tracker.update(element: "editor", lineNumber: 5, line: "\t", settings: settings)?.columns == 4,
              "typing tab on empty line still reports even with ignoreBlankLines")

        _ = tracker.update(element: "editor", lineNumber: 1, line: "        nested()", settings: settings)
        check(tracker.update(element: "find", lineNumber: 0, line: "search", settings: settings) == nil,
              "switching to unindented Find field is silent")
        check(tracker.update(element: "editor", lineNumber: 1, line: "        nested()", settings: settings)?.columns == 8,
              "returning to indented editor line reports 8")

        // Tracker in .everyIndentedLine mode.
        var everySettings = settings
        everySettings.timing = .everyIndentedLine
        var everyTracker = IndentTracker<String>()
        check(everyTracker.update(element: "ed", lineNumber: 1, line: "    a", settings: everySettings)?.columns == 4,
              "everyIndentedLine reports initial indented line")
        check(everyTracker.update(element: "ed", lineNumber: 1, line: "    ab", settings: everySettings) == nil,
              "same-line caret movement stays silent")
        check(everyTracker.update(element: "ed", lineNumber: 2, line: "    b", settings: everySettings)?.columns == 4,
              "new line with same 4-space indent reports")
        check(everyTracker.update(element: "ed", lineNumber: 3, line: "prose 1", settings: everySettings)?.spoken == "No indent",
              "dropping back to 0 reports No indent")
        check(everyTracker.update(element: "ed", lineNumber: 4, line: "prose 2", settings: everySettings) == nil,
              "subsequent 0-space lines stay silent")

        // Default pitch & lap math (indentWidth=4, pitchMode=.byLevel, scale=.wholeTone matches NVDA).
        let p0 = settings.pitchAndDuration(forColumns: 0)
        let p1 = settings.pitchAndDuration(forColumns: 1)
        let p4 = settings.pitchAndDuration(forColumns: 4)
        let p24 = settings.pitchAndDuration(forColumns: 24)
        let p72 = settings.pitchAndDuration(forColumns: 72)
        let p73 = settings.pitchAndDuration(forColumns: 73)
        let pHuge = settings.pitchAndDuration(forColumns: 10_000)
        check(approx(p0.frequency, 220.0) && approx(p0.duration, 0.04), "0 cols is 220 Hz, 40 ms")
        check(approx(p1.frequency, 220.0 * pow(2.0, 1.0 / 24.0)), "1 col is 1 quarter-tone up")
        check(approx(p4.frequency, 220.0 * pow(2.0, 4.0 / 24.0)), "4 cols is 1 level / 4 quarter-tones up")
        check(approx(p24.frequency, 440.0), "24 cols is 440 Hz (1 octave)")
        check(approx(p72.frequency, 1760.0) && approx(p72.duration, 0.04), "72 cols is 1760 Hz, 40 ms (lap 0)")
        check(approx(p73.frequency, 220.0) && approx(p73.duration, 0.10), "73 cols wraps to 220 Hz, 100 ms (lap 1)")
        check(pHuge.duration <= 0.25, "10,000-space line caps duration at maxLap")

        // Configurable indentWidth = 2 scales level pitches proportionally and catches stray spaces.
        var twoSpace = settings
        twoSpace.indentWidth = 2
        check(approx(twoSpace.pitchAndDuration(forColumns: 2).frequency, 220.0 * pow(2.0, 1.0 / 6.0)),
              "indentWidth=2: 2 cols is 1 whole tone up")
        check(approx(twoSpace.pitchAndDuration(forColumns: 1).frequency, 220.0 * pow(2.0, 1.0 / 12.0)),
              "indentWidth=2: 1 stray space is 1 semitone up")
        check(approx(twoSpace.pitchAndDuration(forColumns: 36).frequency, 1760.0),
              "indentWidth=2: 36 cols (18 levels) reaches 1760 Hz")

        // .wholeLevelsOnly ignores stray off-grid spaces.
        var wholeOnly = twoSpace
        wholeOnly.pitchMode = .wholeLevelsOnly
        var wholeTracker = IndentTracker<String>()
        check(wholeTracker.update(element: "ed", lineNumber: 0, line: " a", settings: wholeOnly) == nil,
              "wholeLevelsOnly ignores 1 stray space at level 0")
        check(wholeTracker.update(element: "ed", lineNumber: 1, line: "  b", settings: wholeOnly)?.columns == 2,
              "wholeLevelsOnly reports full 2-space level")
        check(wholeTracker.update(element: "ed", lineNumber: 2, line: "   c", settings: wholeOnly) == nil,
              "wholeLevelsOnly ignores 3 spaces when already at level 1")

        // .everySpace with .quarterTone ignores indentWidth.
        var rawQuarter = twoSpace
        rawQuarter.pitchMode = .everySpace
        rawQuarter.scale = .quarterTone
        check(approx(rawQuarter.pitchAndDuration(forColumns: 1).frequency, 220.0 * pow(2.0, 1.0 / 24.0)),
              "everySpace + quarterTone: 1 col is 1 quarter-tone")
        check(approx(rawQuarter.pitchAndDuration(forColumns: 24).frequency, 440.0),
              "everySpace + quarterTone: 24 cols is 440 Hz")
        check(approx(rawQuarter.pitchAndDuration(forColumns: 72).frequency, 1760.0),
              "everySpace + quarterTone: 72 cols is 1760 Hz")

        // Stereo sweep pan across placements and indent widths.
        check(approx(settings.pan(forColumns: 0), -0.8), "leftToRight starts at -0.8")
        check(approx(settings.pan(forColumns: 12), 0.0), "leftToRight hits center at half sweep (12 cols)")
        check(approx(settings.pan(forColumns: 24), 0.8), "leftToRight reaches +0.8 at 6 levels (24 cols)")
        check(approx(settings.pan(forColumns: 40), 0.8), "leftToRight clamps at +0.8 past sweepLevels")

        check(approx(twoSpace.pan(forColumns: 6), 0.0), "indentWidth=2 centers at 3 levels (6 cols)")
        check(approx(twoSpace.pan(forColumns: 12), 0.8), "indentWidth=2 reaches +0.8 at 6 levels (12 cols)")

        var centerRight = settings
        centerRight.placement = .centerToRight
        check(approx(centerRight.pan(forColumns: 0), 0.0) && approx(centerRight.pan(forColumns: 24), 0.8),
              "centerToRight moves 0.0 to +0.8")

        var rightLeft = settings
        rightLeft.placement = .rightToLeft
        check(approx(rightLeft.pan(forColumns: 0), 0.8) && approx(rightLeft.pan(forColumns: 12), 0.0)
              && approx(rightLeft.pan(forColumns: 24), -0.8),
              "rightToLeft moves +0.8 through 0.0 to -0.8")

        var fixedPan = settings
        fixedPan.placement = .fixed
        fixedPan.pan = -40
        check(approx(fixedPan.pan(forColumns: 0), -0.4) && approx(fixedPan.pan(forColumns: 24), -0.4),
              "fixed placement holds configured pan across depths")
        check(IndentBeeperSettings.panDescription(0) == "Center", "panDescription uses Center")

        // UTF-16 line extraction.
        let lfText = "first\n  second\n\tthird\n"
        check(IndentMeasurement.extractLine(from: lfText, utf16CaretOffset: 8) == (1, "  second"),
              "LF extraction middle line")
        check(IndentMeasurement.extractLine(from: lfText, utf16CaretOffset: lfText.utf16.count) == (3, ""),
              "LF extraction trailing empty line at EOF")

        let crlfText = "a\r\n  b\r\nc"
        check(IndentMeasurement.extractLine(from: crlfText, utf16CaretOffset: 5) == (1, "  b"),
              "CRLF extraction middle line")
        check(IndentMeasurement.extractLine(from: crlfText, utf16CaretOffset: 2) == (0, "a"),
              "CRLF extraction mid-CRLF stays on first line")

        let emojiText = "😀\n    ok"
        // 😀 is 2 UTF-16 code units, \n is 1, then 4 spaces + "ok".
        check(IndentMeasurement.extractLine(from: emojiText, utf16CaretOffset: 5) == (1, "    ok"),
              "UTF-16 surrogate pair offset aligns with line 1")

        let noTrailingNL = "line0\n  line1"
        check(IndentMeasurement.extractLine(from: noTrailingNL, utf16CaretOffset: noTrailingNL.utf16.count) == (1, "  line1"),
              "EOF without trailing newline stays on last line")

        // Partial JSON decoding falls back per field to defaults.
        let decoded = try? JSONDecoder().decode(IndentBeeperSettings.self,
                                                from: Data(#"{"tabWidth": 2, "indentWidth": 2, "ignoreBlankLines": false}"#.utf8))
        check(decoded?.tabWidth == 2 && decoded?.indentWidth == 2 && decoded?.ignoreBlankLines == false
              && decoded?.baseHz == 220 && decoded?.enabled == false && decoded?.placement == .leftToRight
              && decoded?.stereoWidth == 80 && decoded?.sweepLevels == 6 && decoded?.pitchMode == .byLevel,
              "partial IndentBeeperSettings decoding falls back per field")

        print(failures == 0 ? "All Indent Beeper checks passed." : "\(failures) Indent Beeper check(s) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
