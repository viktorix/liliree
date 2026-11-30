import Core
import SwiftUI
import UIKit

/// Theme, typography and reading mode, from the reader's "Aa" button.
/// PDFs have fixed layout, so they only get theme and reading mode.
struct ReaderSettingsSheet: View {
    @Bindable var settings: ReaderSettings
    let format: BookFormat
    @Binding var modeOverride: ReadingMode?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(String(localized: "Theme", bundle: .module), selection: $settings.preferences.theme) {
                        ForEach(ReaderPreferences.Theme.allCases) { Text($0.name).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if format == .epub {
                    typography
                }

                Section {
                    Picker(String(localized: "Reading Mode", bundle: .module), selection: $modeOverride) {
                        Text("Use Default (\(settings.preferences.defaultReadingMode.name))", bundle: .module)
                            .tag(ReadingMode?.none)
                        ForEach(ReadingMode.allCases, id: \.self) { mode in
                            Text(mode.name).tag(ReadingMode?.some(mode))
                        }
                    }
                } footer: {
                    Text("Applies to this book. Change the default in Settings.", bundle: .module)
                }
            }
            .navigationTitle(String(localized: "Appearance", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done", bundle: .module)) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }

    private var fontSizePercent: String {
        settings.preferences.fontSize.formatted(.percent.precision(.fractionLength(0)))
    }

    /// nil at the upper limit, which disables the Stepper's "+" half.
    private var increaseFontSize: (() -> Void)? {
        guard settings.preferences.canIncreaseFontSize else { return nil }
        return { settings.preferences.adjustFontSize(by: 1) }
    }

    /// nil at the lower limit, which disables the Stepper's "−" half.
    private var decreaseFontSize: (() -> Void)? {
        guard settings.preferences.canDecreaseFontSize else { return nil }
        return { settings.preferences.adjustFontSize(by: -1) }
    }

    @ViewBuilder
    private var typography: some View {
        Section {
            // A Stepper, not two buttons in a row: a Form row fires every button in it on one tap,
            // so "smaller" and "larger" cancelled out (#20).
            // Not bound to fontSize directly, so adjustFontSize keeps the value on the 0.1 grid.
            Stepper(onIncrement: increaseFontSize, onDecrement: decreaseFontSize) {
                HStack {
                    Text("Text Size", bundle: .module)
                    Spacer()
                    Text(fontSizePercent)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .accessibilityLabel(Text("Text Size", bundle: .module))
            .accessibilityValue(fontSizePercent)

            Picker(String(localized: "Font", bundle: .module), selection: $settings.preferences.font) {
                ForEach(ReaderPreferences.Font.allCases) { font in
                    Text(font.name)
                        .font(font.previewFont)
                        .tag(font)
                }
            }
            .pickerStyle(.navigationLink)

            Picker(String(localized: "Line Spacing", bundle: .module), selection: $settings.preferences.lineSpacing) {
                ForEach(ReaderPreferences.Spacing.allCases) { Text($0.lineSpacingName).tag($0) }
            }

            Picker(String(localized: "Margins", bundle: .module), selection: $settings.preferences.margins) {
                ForEach(ReaderPreferences.Spacing.allCases) { Text($0.marginsName).tag($0) }
            }
        }
    }
}

extension ReadingMode {
    public var name: String {
        switch self {
        case .paged: String(localized: "Paged", bundle: .module)
        case .scroll: String(localized: "Scroll", bundle: .module)
        }
    }
}

private extension ReaderPreferences.Font {
    var previewFont: Font {
        switch self {
        case .system: .body
        case .newYork: .system(.body, design: .serif)
        case .georgia, .iowan: .custom(uiFontName ?? "", size: UIFont.preferredFont(forTextStyle: .body).pointSize, relativeTo: .body)
        }
    }
}

private extension ReaderPreferences.Spacing {
    var lineSpacingName: String {
        switch self {
        case .compact: String(localized: "Tight", bundle: .module)
        case .normal: String(localized: "Normal", bundle: .module)
        case .relaxed: String(localized: "Loose", bundle: .module)
        }
    }

    var marginsName: String {
        switch self {
        case .compact: String(localized: "Narrow", bundle: .module)
        case .normal: String(localized: "Normal", bundle: .module)
        case .relaxed: String(localized: "Wide", bundle: .module)
        }
    }
}
