import SwiftUI

struct SenderAvatar: View {
    let title: String
    var kind: SenderIdentityKind = .knownContact
    var compact = false
    @ScaledMetric(relativeTo: .headline) private var size: CGFloat = 39

    static func rowDiameter(for scaled: CGFloat) -> CGFloat {
        min(40, max(38, scaled))
    }

    static func headerDiameter(for scaled: CGFloat) -> CGFloat {
        min(30, max(26, scaled * 0.72))
    }

    static func monogram(_ title: String, kind: SenderIdentityKind = .knownContact) -> String? {
        guard kind == .knownContact else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first.isLetter else {
            return nil
        }
        guard first.isASCII else {
            return String(first)
        }
        let words = trimmed
            .components(separatedBy: CharacterSet(charactersIn: " \t\n-._/"))
            .compactMap { part -> Character? in
                guard let ch = part.first, ch.isASCII, ch.isLetter else { return nil }
                return ch
            }
        if words.count >= 2 {
            return (String(words[0]) + String(words[1])).uppercased()
        }
        return String(first).uppercased()
    }

    private var fallbackSymbol: String {
        switch kind {
        case .serviceID: "message.fill"
        case .phoneNumber, .knownContact: "person.fill"
        }
    }

    private var color: Color {
        let palette: [Color] = [.blue, .teal, .indigo, .mint, .cyan]
        let index = title.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return palette[index]
    }

    var body: some View {
        let diameter = compact ? Self.headerDiameter(for: size) : Self.rowDiameter(for: size)
        let letters = Self.monogram(title, kind: kind)
        Group {
            if let letters {
                Text(verbatim: letters)
                    .font(compact
                          ? .caption.weight(.semibold)
                          : (letters.count > 1 ? .subheadline.weight(.semibold) : .callout.weight(.semibold)))
            } else {
                Image(systemName: fallbackSymbol)
                    .font(compact ? .caption.weight(.medium) : .subheadline.weight(.medium))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .frame(width: diameter, height: diameter)
        .foregroundStyle(letters == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary.opacity(0.88)))
        .background(
            letters == nil ? AnyShapeStyle(Color(.tertiarySystemFill)) : AnyShapeStyle(color.opacity(0.13)),
            in: Circle()
        )
        .accessibilityHidden(true)
    }
}
