import SwiftUI

/// Indent beeps, inspired by Pitermach and Talon's IndentBeeper and NVDA.
struct IndentBeeperSettingsView: View {
    @Bindable var store: SettingsStore
    @State private var simulating = false

    private var indent: IndentBeeperSettings { store.data.indentBeeper }

    var body: some View {
        Form {
            Section {
                Toggle("Report line indentation in text", isOn: $store.data.indentBeeper.enabled)
                Text("Moving onto an indented line plays a short tone that rises in pitch and can move across stereo as the indentation deepens. You can turn indent beeps on or off from the menu bar or under Shortcuts, give an app its own setting on the Apps tab, and adjust EQ or reverb under Sound Processing.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("When and how") {
                Picker("Report indentation by", selection: $store.data.indentBeeper.output) {
                    ForEach(IndentOutput.allCases) { Text($0.title).tag($0) }
                }
                Picker("Report when", selection: $store.data.indentBeeper.timing) {
                    ForEach(IndentReportTiming.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Ignore empty blank lines", isOn: $store.data.indentBeeper.ignoreBlankLines)
                Text("An empty line between two indented lines stays quiet instead of reporting no indent and then reporting the indent again.")
                    .font(.callout).foregroundStyle(.secondary)
                Stepper(value: $store.data.indentBeeper.indentWidth, in: IndentBeeperSettings.indentWidthRange) {
                    Text("Indent width: \(indent.indentWidth) \(indent.indentWidth == 1 ? "space" : "spaces")")
                }
                .accessibilityLabel("Indent width")
                .accessibilityValue("\(indent.indentWidth) \(indent.indentWidth == 1 ? "space" : "spaces")")
                Text("How many spaces make one level of indentation in your code, such as 2 or 4. Pitch steps, the stereo sweep and the previews below all follow this width.")
                    .font(.callout).foregroundStyle(.secondary)
                Stepper(value: $store.data.indentBeeper.tabWidth, in: IndentBeeperSettings.tabWidthRange) {
                    Text("Spaces per tab: \(indent.tabWidth)")
                }
                .accessibilityLabel("Spaces per tab")
                .accessibilityValue("\(indent.tabWidth) \(indent.tabWidth == 1 ? "space" : "spaces")")
            }
            .disabled(!indent.enabled)
            Section("Tone") {
                Picker("Beep sound", selection: $store.data.indentBeeper.beepStyle) {
                    ForEach(IndentBeepStyle.allCases) { Text($0.title).tag($0) }
                }
                if indent.beepStyle == .pleasant {
                    Picker("Wave shape", selection: $store.data.indentBeeper.beepWaveform) {
                        ForEach(BeepWaveform.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Fade", selection: $store.data.indentBeeper.beepEnvelope) {
                        ForEach(BeepEnvelope.allCases) { Text($0.title).tag($0) }
                    }
                }
                Picker("Pitch rises", selection: $store.data.indentBeeper.pitchMode) {
                    ForEach(IndentPitchMode.allCases) { Text($0.title).tag($0) }
                }
                Picker("Pitch step", selection: $store.data.indentBeeper.scale) {
                    ForEach(IndentPitchScale.allCases) { Text($0.title).tag($0) }
                }
                Stepper(value: $store.data.indentBeeper.baseHz, in: IndentBeeperSettings.baseHzRange, step: 5) {
                    Text("Pitch with no indent: \(indent.baseHz) Hz")
                }
                .accessibilityLabel("Pitch with no indent")
                .accessibilityValue("\(indent.baseHz) hertz")
                Stepper(value: $store.data.indentBeeper.octaves, in: IndentBeeperSettings.octavesRange) {
                    Text("Octaves before wrapping: \(indent.octaves)")
                }
                .accessibilityLabel("Octaves before wrapping")
                .accessibilityValue("\(indent.octaves) \(indent.octaves == 1 ? "octave" : "octaves")")
                Stepper(value: $store.data.indentBeeper.beepLengthMs, in: IndentBeeperSettings.beepLengthRange, step: 5) {
                    Text("Beep length: \(indent.beepLengthMs) ms")
                }
                .accessibilityLabel("Beep length")
                .accessibilityValue("\(indent.beepLengthMs) milliseconds")
                Slider(value: $store.data.indentBeeper.volume, in: 0...1) { Text("Beep volume") }
                    .accessibilityValue("\(Int((indent.volume * 100).rounded())) percent")
                Text(scaleNote)
                    .font(.callout).foregroundStyle(.secondary)
            }
            .disabled(!indent.enabled || indent.output == .speak)
            Section("Where beeps come from") {
                Picker("Beep position", selection: $store.data.indentBeeper.placement) {
                    ForEach(IndentPlacement.allCases) { Text($0.title).tag($0) }
                }
                if indent.placement == .fixed {
                    Slider(value: Binding(get: { Double(store.data.indentBeeper.pan) },
                                          set: { store.data.indentBeeper.pan = Int($0.rounded()) }),
                           in: -100...100, step: 10) {
                        Text("Beep pan")
                    } minimumValueLabel: { Text("Left") } maximumValueLabel: { Text("Right") }
                    .accessibilityValue(IndentBeeperSettings.panDescription(indent.pan))
                } else {
                    Slider(value: Binding(get: { Double(store.data.indentBeeper.stereoWidth) },
                                          set: { store.data.indentBeeper.stereoWidth = Int($0.rounded()) }),
                           in: 10...100, step: 5) {
                        Text("Stereo width")
                    } minimumValueLabel: { Text("Narrow") } maximumValueLabel: { Text("Wide") }
                    .accessibilityValue("\(indent.stereoWidth) percent")
                    Stepper(value: $store.data.indentBeeper.sweepLevels, in: IndentBeeperSettings.sweepLevelsRange) {
                        Text("Indent levels for full sweep: \(indent.sweepLevels)")
                    }
                    .accessibilityLabel("Indent levels for full sweep")
                    .accessibilityValue("\(indent.sweepLevels) levels, \(indent.sweepLevels * indent.indentWidth) spaces")
                }
                Text(placementNote)
                    .font(.callout).foregroundStyle(.secondary)
            }
            .disabled(!indent.enabled || indent.output == .speak)
            Section("Try it") {
                HStack {
                    Button("Play Sample") { AppController.shared.playIndentSample() }
                        .accessibilityHint("Plays tones for 0, 1, 2 and 3 indent levels with these settings.")
                        .disabled(!indent.enabled || indent.output == .speak)
                    Button(simulating ? "Stop" : "Hear in Context") {
                        if simulating {
                            AppController.shared.stopIndentSimulation()
                        } else {
                            simulating = true
                            AppController.shared.startIndentSimulation { simulating = false }
                        }
                    }
                    .accessibilityLabel(simulating ? "Stop indent beep simulation" : "Hear in context")
                    .accessibilityHint(simulating ? "" : "Plays tones as if stepping into and back out of nested blocks of code.")
                    .disabled(!indent.enabled || indent.output == .speak)
                    Spacer()
                    Button("Reset to Defaults") {
                        var reset = IndentBeeperSettings()
                        reset.enabled = store.data.indentBeeper.enabled
                        store.data.indentBeeper = reset
                        announce("Indent beeps reset to defaults")
                    }
                    .accessibilityHint("Puts back the default timing, pitch scale, stereo and tone settings.")
                }
            }
            Section("Credits") {
                Text("Inspired by IndentBeeper by Pitermach and Talon (MIT license) and NVDA's line indentation tones.")
                    .font(.callout).foregroundStyle(.secondary)
                Link("IndentBeeper on GitHub", destination: URL(string: "https://github.com/pitermach/IndentBeeper")!)
            }
        }
        .formStyle(.grouped)
        .onDisappear { AppController.shared.stopIndentSimulation() }
    }

    private var scaleNote: String {
        let width = max(1, IndentBeeperSettings.clamp(indent.indentWidth, IndentBeeperSettings.indentWidthRange))
        let topUnits = indent.scale.stepsPerOctave * IndentBeeperSettings.clamp(indent.octaves, IndentBeeperSettings.octavesRange)
        let topColumns = indent.pitchMode == .everySpace ? topUnits : topUnits * width
        let topHz = Int(indent.pitchAndDuration(forColumns: topColumns).frequency.rounded())
        if indent.pitchMode == .everySpace {
            return "Pitches rise from \(indent.baseHz) Hz at no indent up to \(topHz) Hz at \(topColumns) spaces, then wrap back to \(indent.baseHz) Hz with a longer tone so deep indentation is never piercing."
        }
        return "Pitches rise from \(indent.baseHz) Hz at no indent up to \(topHz) Hz at \(topUnits) levels (\(topColumns) spaces), then wrap back to \(indent.baseHz) Hz with a longer tone so deep indentation is never piercing."
    }

    private var placementNote: String {
        let spanSpaces = indent.sweepLevels * indent.indentWidth
        switch indent.placement {
        case .leftToRight:
            return "No indent starts on the left (\(indent.stereoWidth) percent) and moves right up to \(indent.sweepLevels) indent levels (\(spanSpaces) spaces), staying on the right beyond that. Needs headphones or two speakers."
        case .centerToRight:
            return "No indent starts in the center and moves right up to \(indent.sweepLevels) indent levels (\(spanSpaces) spaces), staying on the right beyond that. Needs headphones or two speakers."
        case .rightToLeft:
            return "No indent starts on the right (\(indent.stereoWidth) percent) and moves left up to \(indent.sweepLevels) indent levels (\(spanSpaces) spaces), staying on the left beyond that. Needs headphones or two speakers."
        case .fixed:
            return "Plays every indent beep at a fixed left/right position. Left and right need headphones or two speakers."
        }
    }
}
