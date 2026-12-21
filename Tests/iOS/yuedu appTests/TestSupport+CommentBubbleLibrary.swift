import Foundation
@testable import yuedu_app

/// Test-only helpers for putting the comment-bubble library and its selection back the way a
/// test found them, through the same public mutators the app uses.
@MainActor
extension GlobalSettings {
    /// Replaces the saved bubble library with `styles` (removing any style not named) and
    /// repairs a selection that pointed at a removed style, as deleting a worn style does.
    func testSetCommentBubbleStyles(_ styles: [ReaderCommentBubbleCustomStyle]) {
        let wanted = Set(styles.map(\.id))
        for style in commentBubbleCustomStyles where !wanted.contains(style.id) {
            deleteCommentBubbleCustomStyle(id: style.id)
        }
        for style in styles {
            storeCommentBubbleCustomStyle(style)
        }
        guard commentBubblePresetMode == .custom,
              let selectedID = commentBubbleSelectedCustomStyleID,
              ReaderCommentBubbleCustomStyleLibrary.validatedSelectedID(selectedID, in: commentBubbleCustomStyles) == nil
        else { return }
        applyCommentBubbleChoice(presetMode: .builtin, customStyleID: nil)
    }

    /// Selects a saved custom style, or falls back to the built-in bubble for nil.
    func testSetCommentBubbleSelection(_ selection: UUID?) {
        applyCommentBubbleChoice(presetMode: selection == nil ? .builtin : .custom, customStyleID: selection)
    }
}
