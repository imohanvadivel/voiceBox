import SwiftUI

// Shared compact, editor-like control styles. Feature files use these instead of one-off button chrome.
//
//   Button("Export") { … }.buttonStyle(.compact)                 // small bordered/secondary button
//   Button("Generate") { … }.buttonStyle(.compactProminent)      // accent-filled primary action
//   Button { … } label: { Image(systemName: "gearshape") }
//       .buttonStyle(.toolbarIcon)                               // 24pt icon button with hover fill
//   TaskTabs(selection: $task, items: [(.speak, "Text to Speech"), (.transcribe, "Speech to Text")])
//   TextField("Filter models…", text: $q).textFieldStyle(.compact)
//   TextField("Hint", text: $h, axis: .vertical).lineLimit(2...5).textFieldStyle(.compactMultiline)
//   Hairline()                                                   // 1px pane separator

// MARK: - Compact bordered button

/// Small bordered (secondary) button: 22pt tall, 12pt text, raised fill with a hairline border.
struct CompactButtonStyle: ButtonStyle {
    /// Accent-filled primary variant, for Generate / Transcribe.
    var prominent = false
    /// Destructive tint (text in red; prominent variant fills red).
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        CompactButtonBody(configuration: configuration, prominent: prominent, destructive: destructive)
    }
}

private struct CompactButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    let destructive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @State private var hovering = false

    private var height: CGFloat {
        switch controlSize {
        case .mini: return 18
        case .small: return 20
        case .large, .extraLarge: return 26
        default: return 22
        }
    }

    private var tint: Color { destructive ? Theme.Colors.danger : .accentColor }

    private var fill: Color {
        if prominent {
            return tint.opacity(configuration.isPressed ? 0.75 : (hovering ? 0.9 : 1))
        }
        if configuration.isPressed { return Theme.Surface.selection }
        return hovering ? Theme.Surface.selection.opacity(0.7) : Theme.Surface.raised
    }

    private var foreground: Color {
        if prominent { return .white }
        return destructive ? Theme.Colors.danger : Theme.Surface.textPrimary
    }

    var body: some View {
        configuration.label
            .font(prominent ? Theme.Dense.uiMedium : Theme.Dense.ui)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .frame(minHeight: height)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous).fill(fill))
            .overlay {
                if !prominent {
                    RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                        .strokeBorder(Theme.Surface.hairlineStrong)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 && isEnabled }
            .animation(Theme.Animation.quick, value: hovering)
    }
}

extension ButtonStyle where Self == CompactButtonStyle {
    static var compact: CompactButtonStyle { CompactButtonStyle() }
    static var compactProminent: CompactButtonStyle { CompactButtonStyle(prominent: true) }
    static var compactDestructive: CompactButtonStyle { CompactButtonStyle(destructive: true) }
}

// MARK: - Toolbar icon button

/// 24pt square icon button with a hover fill (title bar, pane headers, row actions).
struct ToolbarIconButtonStyle: ButtonStyle {
    /// Keeps the fill on, e.g. while the button's popover is open.
    var isActive = false
    var size: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        ToolbarIconBody(configuration: configuration, isActive: isActive, size: size)
    }
}

private struct ToolbarIconBody: View {
    let configuration: ButtonStyleConfiguration
    let isActive: Bool
    let size: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var fill: Color {
        if configuration.isPressed { return Theme.Surface.selection }
        if isActive { return Theme.Surface.selection.opacity(0.85) }
        return hovering ? Theme.Surface.selection.opacity(0.6) : .clear
    }

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: .regular))
            .imageScale(.medium)
            .foregroundStyle(hovering || isActive ? Theme.Surface.textPrimary : Theme.Surface.textSecondary)
            .frame(minWidth: size, minHeight: size)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous).fill(fill))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous))
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovering = $0 && isEnabled }
    }
}

extension ButtonStyle where Self == ToolbarIconButtonStyle {
    static var toolbarIcon: ToolbarIconButtonStyle { ToolbarIconButtonStyle() }
    static func toolbarIcon(isActive: Bool = false, size: CGFloat = 24) -> ToolbarIconButtonStyle {
        ToolbarIconButtonStyle(isActive: isActive, size: size)
    }
}

// MARK: - Plain row / menu-like button

/// Full-width row with a hover fill and no border (list rows, menu-like popover items).
struct RowButtonStyle: ButtonStyle {
    var isSelected = false

    func makeBody(configuration: Configuration) -> some View {
        RowButtonBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct RowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(Theme.Dense.ui)
            .foregroundStyle(Theme.Surface.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                    .fill(configuration.isPressed || isSelected
                          ? Theme.Surface.selection
                          : (hovering ? Theme.Surface.selection.opacity(0.55) : .clear))
            )
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 && isEnabled }
    }
}

extension ButtonStyle where Self == RowButtonStyle {
    static var row: RowButtonStyle { RowButtonStyle() }
    static func row(isSelected: Bool) -> RowButtonStyle { RowButtonStyle(isSelected: isSelected) }
}

// MARK: - Task tabs

/// Text tab with a subtle selected fill, like the "Changes | History" tabs of an editor sidebar.
struct TaskTabStyle: ButtonStyle {
    var isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        TaskTabBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct TaskTabBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(isSelected ? Theme.Dense.uiMedium : Theme.Dense.ui)
            .foregroundStyle(isSelected || hovering ? Theme.Surface.textPrimary : Theme.Surface.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                    .fill(isSelected ? Theme.Surface.selection
                          : (hovering || configuration.isPressed ? Theme.Surface.selection.opacity(0.45) : .clear))
            )
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// Row of `TaskTabStyle` tabs bound to a selection. Accessible as a tab group.
struct TaskTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let items: [(value: Value, title: String)]

    init(selection: Binding<Value>, items: [(value: Value, title: String)]) {
        _selection = selection
        self.items = items
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                Button(item.title) { selection = item.value }
                    .buttonStyle(TaskTabStyle(isSelected: selection == item.value))
                    .accessibilityAddTraits(selection == item.value ? [.isSelected] : [])
            }
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Compact text field

/// Small rounded text field on a raised fill with a hairline border (filters, search, short values).
/// `multiline` lets a `TextField(_:text:axis: .vertical)` grow with its lines (pair with `.lineLimit(2...5)`).
struct CompactTextFieldStyle: TextFieldStyle {
    var systemImage: String?
    var multiline = false

    func _body(configuration: TextField<Self._Label>) -> some View {
        HStack(alignment: multiline ? .firstTextBaseline : .center, spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Surface.textTertiary)
            }
            configuration
                .textFieldStyle(.plain)
                .font(Theme.Dense.ui)
                .foregroundStyle(Theme.Surface.textPrimary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, multiline ? 5 : 0)
        .frame(minHeight: 24)
        .frame(height: multiline ? nil : 24)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous).fill(Theme.Surface.field))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.xs, style: .continuous)
                .strokeBorder(Theme.Surface.hairlineStrong)
        )
    }
}

extension TextFieldStyle where Self == CompactTextFieldStyle {
    static var compact: CompactTextFieldStyle { CompactTextFieldStyle() }
    static func compact(systemImage: String) -> CompactTextFieldStyle { CompactTextFieldStyle(systemImage: systemImage) }
    /// Grows vertically with a `TextField(_:text:axis: .vertical)`'s lines.
    static var compactMultiline: CompactTextFieldStyle { CompactTextFieldStyle(multiline: true) }
}

// MARK: - Hairline

/// 1px separator between panes, in `Theme.Surface.hairline`.
struct Hairline: View {
    var axis: Axis = .horizontal

    var body: some View {
        Rectangle()
            .fill(Theme.Surface.hairline)
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
            .accessibilityHidden(true)
    }
}

// MARK: - Section header

/// Small secondary section label inside panes and popovers ("Downloading", "Downloaded").
struct DenseSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Text(title)
                .font(Theme.Dense.uiMedium)
                .foregroundStyle(Theme.Surface.textSecondary)
            Spacer(minLength: 0)
            trailing()
        }
        .accessibilityAddTraits(.isHeader)
    }
}
