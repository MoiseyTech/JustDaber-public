import AppKit
import SwiftUI

// The parts that every window is built from. Colours and sizes come from `Theme`.

/// What the pointer is over. An object, because the command line tools cannot build SwiftUI's @State.
@MainActor
final class Hover: ObservableObject { @Published var id: String? }

// MARK: - Windows

extension Theme {
    /// Always dark, with a title bar that continues the graphite below it.
    @MainActor static func dress(_ window: NSWindow) {
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(Color(hex: Graphite.top))
    }
}

extension View {
    /// The graphite surface, with the text styles that fit it.
    func themedWindow() -> some View {
        background(LinearGradient(colors: [Color(hex: Theme.Graphite.top), Color(hex: Theme.Graphite.bottom)],
                                  startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .font(Theme.Font.body)
            .foregroundStyle(Theme.Ink.primary)
            .tint(Theme.accent)
            .buttonStyle(.theme)
            .toggleStyle(ThemeCheckStyle())
            .environment(\.colorScheme, .dark)
    }

    /// A card for text or a list row.
    func group() -> some View { background(Color.white.opacity(Theme.Fill.group), in: Theme.rounded(Theme.Corner.card)) }

    func field() -> some View { modifier(ThemeField()) }

    /// One row of a group: 40 pt, or 48 with a line of detail.
    func row(detail: Bool = false) -> some View {
        padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: detail ? 48 : 40, alignment: .leading)
    }

    /// A soft white card that brightens under the pointer.
    func card(_ id: String, rest: Double, hover: Double = Theme.Fill.hover, radius: CGFloat, hovered: Binding<String?>) -> some View {
        background(Color.white.opacity(hovered.wrappedValue == id ? hover : rest), in: Theme.rounded(radius))
            .contentShape(Theme.rounded(radius))
            .onHover { inside in
                if inside { hovered.wrappedValue = id } else if hovered.wrappedValue == id { hovered.wrappedValue = nil }
            }
    }
}

/// A title, rows on a soft card, and a note below them.
struct CardGroup<Content: View, Accessory: View, Footer: View>: View {
    private let title: String?
    private let content: Content, accessory: Accessory, footer: Footer

    init(_ title: String? = nil, @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder footer: () -> Footer = { EmptyView() }) {
        self.title = title
        self.content = content()
        self.accessory = accessory()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.tight) {
            if let title {
                HStack(spacing: Theme.Space.tight) {
                    Text(title).font(Theme.Font.group).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    accessory
                }
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(.horizontal, Theme.Space.edge).padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .group()
            footer.font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
        }
    }
}

/// The name on the left and its control on the right.
struct ThemeRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Theme.Space.edge) {
            configuration.label
            Spacer(minLength: 0)
            configuration.content
        }
    }
}

// MARK: - Buttons

struct ThemeButtonStyle: ButtonStyle {
    enum Kind { case normal, main, icon }
    var kind = Kind.normal
    var height: CGFloat = 32
    var size: CGFloat = 13

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }

    private struct Face: View {
        let style: ThemeButtonStyle
        let configuration: Configuration
        @StateObject private var hover = Hover()
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let isIcon = style.kind == .icon
            let rest = isIcon ? 0 : style.kind == .main ? Theme.Fill.main : Theme.Fill.card
            let over = isIcon ? Theme.Fill.card : style.kind == .main ? Theme.Fill.mainHover : Theme.Fill.hover
            configuration.label
                .font(.system(size: isIcon ? 15 : style.size, weight: style.kind == .main ? .semibold : .regular))
                .foregroundStyle(isIcon && hover.id == nil ? Theme.Ink.secondary : Theme.Ink.primary)
                .lineLimit(1)
                .padding(.horizontal, isIcon ? 0 : 12)
                .frame(minWidth: isIcon ? 28 : nil, minHeight: isIcon ? 28 : style.height)
                .card("button", rest: rest, hover: isEnabled ? over : rest, radius: isIcon ? Theme.Corner.icon : Theme.Corner.small, hovered: $hover.id)
                .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
        }
    }
}

extension ButtonStyle where Self == ThemeButtonStyle {
    static var theme: ThemeButtonStyle { .init() }
    static var themeMain: ThemeButtonStyle { .init(kind: .main) }
    static var themeIcon: ThemeButtonStyle { .init(kind: .icon) }
}

/// The words of a button that opens a list.
struct MenuTitle: View {
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Text(text).lineLimit(1).truncationMode(.middle).frame(maxWidth: 260)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.Ink.secondary)
        }
    }
}

extension View {
    func themedMenu(icon: Bool = false) -> some View {
        menuStyle(.button).buttonStyle(icon ? .themeIcon : .theme).menuIndicator(.hidden).fixedSize()
    }
}

/// A list of choices that shows the current one.
struct ChoiceMenu<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, name: String)]

    var body: some View {
        let current = options.first { $0.value == selection }?.name ?? ""
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options.indices, id: \.self) { Text(options[$0].name).tag(options[$0].value) }
            }.pickerStyle(.inline).labelsHidden()
        } label: { MenuTitle(text: current) }
            .themedMenu()
            .accessibilityLabel(title).accessibilityValue(current)
    }
}

/// Equal segments in place of the system control, which cannot be drawn without its container.
/// Tab, the arrow keys, VoiceOver and the tooltips work as they do there.
struct Segments<Value: Hashable>: View {
    struct Option { let value: Value, name: String; var help = "" }
    let title: String
    let options: [Option]
    let selected: Value
    @Binding var hovered: String?
    let choose: (Value) -> Void
    @FocusState private var focused: Int?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options.indices, id: \.self) { index in
                let isSelected = options[index].value == selected
                Button { choose(options[index].value) } label: {
                    Text(options[index].name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Theme.Ink.primary : Theme.Ink.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity).frame(height: 30)
                        .card("segment \(index)", rest: isSelected ? Theme.Fill.prominent : 0, hover: isSelected ? Theme.Fill.hover : Theme.Fill.card,
                              radius: Theme.Corner.small, hovered: $hovered)
                }
                .buttonStyle(.plain).help(options[index].help)
                .focused($focused, equals: index)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .onMoveCommand { direction in
            guard let from = focused else { return }
            let to = direction == .left ? from - 1 : direction == .right ? from + 1 : from
            guard to != from, options.indices.contains(to) else { return }
            focused = to
            choose(options[to].value)
        }
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }
}

/// Segments that keep their own pointer state, for a window.
struct WindowSegments<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, name: String)]
    let selected: Value
    let choose: (Value) -> Void
    @StateObject private var hover = Hover()

    var body: some View {
        Segments(title: title, options: options.map { .init(value: $0.value, name: $0.name) }, selected: selected, hovered: $hover.id, choose: choose)
    }
}

// MARK: - Switches, check boxes and fields

/// Orange when on. VoiceOver meets the system's own switch.
struct ThemeSwitchStyle: ToggleStyle {
    var showsLabel = true

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Theme.Space.edge) {
            if showsLabel {
                configuration.label
                Spacer(minLength: 0)
            }
            Button { configuration.isOn.toggle() } label: { Knob(isOn: configuration.isOn) }.buttonStyle(.plain)
        }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }

    private struct Knob: View {
        let isOn: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            Circle().fill(.white).padding(2)
                .frame(width: 36, height: 20, alignment: isOn ? .trailing : .leading)
                .background(isOn ? Theme.accent : .white.opacity(Theme.Fill.off), in: Capsule())
                .contentShape(Capsule())
                .animation(Theme.motion(reduced: reduceMotion), value: isOn)
        }
    }
}

struct ThemeCheckStyle: ToggleStyle {
    var showsLabel = true

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: Theme.Space.tight) {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .opacity(configuration.isOn ? 1 : 0)
                    .frame(width: 16, height: 16)
                    .background(configuration.isOn ? Theme.accent : .white.opacity(Theme.Fill.off), in: Theme.rounded(Theme.Corner.check))
                if showsLabel { configuration.label }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.checkbox) }
    }
}

/// A soft field with a ring while it has the keyboard.
private struct ThemeField: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 10).padding(.vertical, 7).frame(minHeight: 32)
            .background(Color.white.opacity(Theme.Fill.card), in: Theme.rounded(Theme.Corner.small))
            .overlay(Theme.rounded(Theme.Corner.small).strokeBorder(Theme.accent, lineWidth: focused ? 2 : 0))
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
    }
}

/// A text field whose hint is readable on the graphite.
struct HintField: View {
    let hint: String
    @Binding var text: String
    let axis: Axis
    let isRightToLeft: Bool

    init(_ hint: String, text: Binding<String>, axis: Axis = .horizontal, isRightToLeft: Bool = false) {
        self.hint = hint
        _text = text
        self.axis = axis
        self.isRightToLeft = isRightToLeft
    }

    var body: some View {
        // The system draws its own hint as bright as typed text here.
        TextField(hint, text: $text, prompt: Text(verbatim: ""), axis: axis).labelsHidden()
            .multilineTextAlignment(isRightToLeft ? .trailing : .leading)
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(hint).lineLimit(1).foregroundStyle(Theme.Ink.secondary).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .field()
            .fixedSize(horizontal: false, vertical: true)
    }
}
