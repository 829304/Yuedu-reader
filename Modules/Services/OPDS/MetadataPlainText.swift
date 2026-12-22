import Foundation
import SwiftSoup

/// Metadata that may carry markup (feed entries, an EPUB's description, Calibre's comments),
/// reduced to bounded plain text (`OPDSClient.plainMetadata`). Apart from the OPDS client so
/// EPUB import builds where OPDS is not ported.
enum MetadataPlainText {
    static func bounded(_ value: String, limit: Int) -> String {
        let bounded = String(value.prefix(limit * 4))
        if isPlainText(bounded) { return String(bounded.prefix(limit)) }
        do { return String(try SwiftSoup.parse(bounded).text().prefix(limit)) }
        catch {
            AppLogger.error("Unable to sanitize OPDS metadata: \(error)")
            return String(bounded.prefix(limit))
        }
    }

    /// Whether SwiftSoup would return `value` unchanged: no markup, entities, line/tab
    /// whitespace, surrounding whitespace or runs of spaces. Most OPDS titles, authors and
    /// identifiers are already plain text; parsing them with SwiftSoup is the dominant cost
    /// of a 300-entry feed.
    static func isPlainText(_ value: String) -> Bool {
        guard !value.isEmpty else { return true }
        var previousWasSpace = true
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x3C, 0x26, 0x0A, 0x0D, 0x09: // < & LF CR TAB
                return false
            default:
                break
            }
            let isSpace = scalar == " "
            if isSpace && previousWasSpace { return false }
            let isWhitespace = CharacterSet.whitespacesAndNewlines.contains(scalar)
            if !isSpace && isWhitespace { return false }
            previousWasSpace = isSpace || isWhitespace
        }
        return !previousWasSpace
    }
}
