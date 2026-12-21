import YueduCoreText
import Foundation

/// A Codable snapshot of the reader's global settings, used to compare two
/// settings states and to publish 簡繁轉換 back into the settings batch.
struct ReaderPreferences: Codable, Equatable {
    var readerFontSize: Double
    var theme: String
    var lineHeightMultiple: Double
    var letterSpacing: Double
    var paragraphSpacingMultiplier: Double
    var pageMarginH: Double
    var pageMarginV: Double
    var pageMarginTop: Double?
    var pageMarginBottom: Double?
    var footerBottomPadding: Double
    var footerTextGap: Double
    var pageTurnStyle: String
    var readerWritingMode: String
    var textConversion: String
    var scrollMode: Bool
    // Header fields arrived later — optional so payloads written by older
    // builds still decode.
    var readerHeaderVisible: Bool?
    var readerHeaderTopPadding: Double?
    var readerHeaderTextGap: Double?
    var readerHeaderFieldPositions: [String: String]?
    /// Per-reading-background 文字顏色 (ReaderTheme raw value → RGB hex).
    var readerTextColorOverrides: [String: UInt32]?

    @MainActor
    static func current(settings: GlobalSettings = .shared) -> ReaderPreferences {
        ReaderPreferences(
            readerFontSize: settings.readerFontSize,
            theme: ReaderTheme.loadPersisted().rawValue,
            lineHeightMultiple: settings.lineHeightMultiple,
            letterSpacing: settings.letterSpacing,
            paragraphSpacingMultiplier: settings.paragraphSpacingMultiplier,
            pageMarginH: settings.pageMarginH,
            pageMarginV: settings.pageMarginV,
            pageMarginTop: settings.pageMarginTop,
            pageMarginBottom: settings.pageMarginBottom,
            footerBottomPadding: settings.footerBottomPadding,
            footerTextGap: settings.footerTextGap,
            pageTurnStyle: settings.pageTurnStyle.rawValue,
            readerWritingMode: settings.readerWritingMode.rawValue,
            textConversion: settings.textConversion.rawValue,
            scrollMode: settings.scrollMode,
            readerHeaderVisible: settings.readerHeaderVisible,
            readerHeaderTopPadding: settings.readerHeaderTopPadding,
            readerHeaderTextGap: settings.readerHeaderTextGap,
            readerHeaderFieldPositions: settings.readerHeaderFieldPositions,
            readerTextColorOverrides: settings.readerTextColorOverrides
        )
    }

    /// Applies the snapshot's 簡繁轉換 to the settings through `SettingsUpdateBatch`.
    ///
    /// The rest of the reading setup is not written back from a snapshot: every row is
    /// edited through 排版生效範圍 and its own setter.
    @MainActor
    func apply(to settings: GlobalSettings = .shared) {
        var updates = SettingsUpdateBatch(settings, reason: "readerPreferences")
        defer { updates.finish() }
        updates.set(\.textConversion, TextConversion(rawValue: textConversion) ?? settings.textConversion, field: "textConversion")
    }
}
