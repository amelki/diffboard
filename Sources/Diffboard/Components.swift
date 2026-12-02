import SwiftUI

/// Shared look for the sidebar and the change tree.
enum Format {
    static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func ago(_ date: Date) -> String { relative.localizedString(for: date, relativeTo: Date()) }
}

// MARK: - Pill picker

/// A compact segmented control: a capsule track with a highlight that slides to the selected option.
struct PillPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String, symbol: String)]
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { selection = option.value }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: option.symbol).font(.system(size: 11, weight: .semibold))
                        Text(option.title).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Theme.pillSelected)
                                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "pill", in: namespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Theme.cardBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}

// MARK: - Chips

struct ChipLabel: View {
    let title: String
    let symbol: String
    var active = false
    var showsChevron = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
            Text(title).font(.system(size: 11, weight: .medium))
            if showsChevron {
                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).opacity(0.7)
            }
        }
        .foregroundStyle(active ? Color.accentColor : Color.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(active ? Color.accentColor.opacity(0.16) : Theme.cardBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(active ? Color.accentColor.opacity(0.35) : Theme.hairline, lineWidth: 0.5))
        .contentShape(Capsule())
    }
}

/// An on/off filter.
struct ToggleChip: View {
    let title: String
    let symbol: String
    @Binding var isOn: Bool
    var help = ""

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            ChipLabel(title: title, symbol: symbol, active: isOn)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// A chip that opens a menu of choices.
struct MenuChip<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    let symbol: String
    var help = ""

    var body: some View {
        let current = options.first { $0.value == selection }?.title ?? ""
        Menu {
            ForEach(options, id: \.value) { option in
                Button {
                    selection = option.value
                } label: {
                    if option.value == selection { Label(option.title, systemImage: "checkmark") } else { Text(option.title) }
                }
            }
        } label: {
            ChipLabel(title: current, symbol: symbol, showsChevron: true)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }
}

// MARK: - Search field

struct SearchField: View {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
            TextField("", text: $text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(focused ? Color.accentColor.opacity(0.6) : Theme.hairline, lineWidth: focused ? 1 : 0.5)
        )
        .animation(.easeOut(duration: 0.12), value: focused)
    }
}

// MARK: - Rows

/// Rounded hover and selection, with a small accent bar on the selected row.
struct RowChrome: ViewModifier {
    let selected: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Theme.selection : (hovered ? Theme.hover : .clear))
            }
            .overlay(alignment: .leading) {
                if selected {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 14)
                        .offset(x: 1)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .animation(.easeOut(duration: 0.1), value: hovered)
    }
}

extension View {
    func rowChrome(selected: Bool) -> some View { modifier(RowChrome(selected: selected)) }

    /// Exposes a custom row to VoiceOver (and UI automation) as one selectable button.
    func selectableRow(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, action)
    }
}

/// A foldable section header: chevron, icon, title, dim subtitle, count. With `onSelect`, the
/// chevron folds and the rest of the row selects (a repo header opening its main checkout).
struct SectionHeaderRow: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var tint: Color = Theme.folder
    let count: Int
    let expanded: Bool
    let toggle: () -> Void
    var onSelect: (() -> Void)? = nil
    var selected = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 14, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
            }
            Text(title)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            if onSelect != nil && (hovered || selected) {
                Image(systemName: "house.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .help("Open the main checkout")
            }
            Spacer(minLength: 4)
            Text("\(count)")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Theme.cardBackground, in: Capsule())
        }
        .padding(.leading, 2)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background {
            if onSelect != nil {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Theme.selection : (hovered ? Theme.hover : .clear))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { (onSelect ?? toggle)() }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default) { (onSelect ?? toggle)() }
    }
}
