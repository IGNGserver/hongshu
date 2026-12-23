import SwiftUI

struct SenderAvatar: View {
    let title: String
    var compact = false
    @ScaledMetric(relativeTo: .headline) private var size: CGFloat = 48

    static func monogram(_ title: String) -> String? {
        guard let first = title.trimmingCharacters(in: .whitespacesAndNewlines).first, first.isLetter else {
            return nil
        }
        return String(first)
    }

    private var color: Color {
        let palette: [Color] = [.indigo, .teal, .purple, .blue, .mint]
        let index = title.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return palette[index]
    }

    var body: some View {
        let diameter = compact ? min(32, size * 0.625) : min(48, max(44, size))
        Group {
            if let letter = Self.monogram(title) {
                Text(verbatim: letter)
            } else {
                Image(systemName: "person.fill")
            }
        }
        .font(compact ? .subheadline.bold() : .headline)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(width: diameter, height: diameter)
        .foregroundStyle(.primary)
        .background(color.opacity(0.14), in: Circle())
        .accessibilityHidden(true)
    }
}
