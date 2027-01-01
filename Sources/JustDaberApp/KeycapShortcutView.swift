import SwiftUI
import JustDaberCore

/// Renders a `HotkeyBinding` as crisp, macOS-native keyboard keycap pills ALWAYS in strict Left-to-Right order
/// (e.g. `[⌥] [Space]`, `[⌃] [⌥] [V]`, `[Right ⌥]`) — zero reversed parentheses inside RTL Hebrew UI!
public struct KeycapShortcutView: View {
    public let binding: HotkeyBinding
    public var compact: Bool = false
    public var onAccentBackground: Bool = false

    public init(binding: HotkeyBinding, compact: Bool = false, onAccentBackground: Bool = false) {
        self.binding = binding
        self.compact = compact
        self.onAccentBackground = onAccentBackground
    }

    public var body: some View {
        HStack(spacing: compact ? 3 : 4) {
            ForEach(Array(binding.keycapTokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: compact ? 10.5 : 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(onAccentBackground ? Color.white : Color.primary)
                    .padding(.horizontal, compact ? 5.5 : 8)
                    .padding(.vertical, compact ? 2 : 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                            .fill(onAccentBackground ? Color.white.opacity(0.22) : Color.primary.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                            .strokeBorder(onAccentBackground ? Color.white.opacity(0.28) : Color.primary.opacity(0.14), lineWidth: 0.75)
                    )
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}
