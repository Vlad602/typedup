import SwiftUI

/// The layout grid every window uses (decision 2026-11-30): spaces, sizes and radii come from here,
/// not from numbers in the views. 8 pt unit; spaces only from 4 8 12 16 24 32. The Windows app has
/// the same grid as CSS custom properties (`windows/app/ui/style.css`, `:root`).
enum Layout {
    /// The spacing scale.
    static let space1: CGFloat = 4
    static let space2: CGFloat = 8
    static let space3: CGFloat = 12
    static let space4: CGFloat = 16
    static let space5: CGFloat = 24
    static let space6: CGFloat = 32

    /// Outer margin of every window and sheet.
    static let margin = space5
    /// Inside every card.
    static let cardPadding = space4
    /// Between sections of a window.
    static let sectionSpacing = space5
    /// A section title → its first card or row.
    static let titleSpacing = space2
    /// A label → its note (caption) under it.
    static let noteSpacing = space1
    /// Label column → trailing control.
    static let trailingGap = space3
    /// Icon buttons and badges in a row: one column width, so names and meta lines line up row to row.
    static let iconColumn = space6
    /// A list row's vertical padding (a row is then 40 pt: the 32 pt column and 4 above and below).
    static let rowPadding = space1
    /// Cards and grouped boxes; small controls (menu highlights).
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 6
    /// The status dot.
    static let dot: CGFloat = 8
}

/// A row's label column: the name, and its note under it at the note gap, wrapping inside the column.
struct LabelWithNote: View {
    let title: String
    let note: String

    init(_ title: String, note: String) {
        self.title = title
        // No short word left alone on the last line.
        self.note = note.replacingOccurrences(of: " (\\S{1,6})$", with: "\u{00A0}$1", options: .regularExpression)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.noteSpacing) {
            Text(title)
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
