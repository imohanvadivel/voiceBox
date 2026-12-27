import AppKit
import SwiftUI

// MARK: - Pane pieces

/// Full-width message row between panes (errors, permissions), instead of a floating banner.
struct PaneNotice: View {
    enum Kind { case info, warning, error }

    let kind: Kind
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?
    var onDismiss: (() -> Void)?

    private var color: Color {
        switch kind {
        case .info: return .accentColor
        case .warning: return Theme.Colors.warning
        case .error: return Theme.Colors.danger
        }
    }

    private var symbol: String {
        switch kind {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: symbol)
                .font(Theme.Dense.small)
                .foregroundStyle(color)
            Text(message)
                .font(Theme.Dense.ui)
                .foregroundStyle(Theme.Surface.textPrimary)
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.compact)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.toolbarIcon(size: 20))
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(color.opacity(0.08))
    }
}

// MARK: - Options (advanced settings)

/// ⚙ next to the model chip. Opens the model's advanced settings; a dot marks changed values.
/// Hidden when the model has no advanced settings.
struct ModelOptionsButton: View {
    let modelID: String
    let modelName: String
    let parameters: [CapabilityParameter]
    /// The model is in memory (a load-time setting then needs a reload).
    let modelLoaded: Bool

    @EnvironmentObject private var app: AppState
    @ObservedObject private var store = ModelParamStore.shared
    @State private var showOptions = false

    var body: some View {
        if !parameters.isEmpty {
            let changed = store.hasNonDefault(parameters, modelID: modelID)
            Button {
                showOptions.toggle()
            } label: {
                Image(systemName: "gearshape")
                    .overlay(alignment: .topTrailing) {
                        if changed {
                            Circle().fill(Color.accentColor).frame(width: 5, height: 5).offset(x: 3, y: -2)
                        }
                    }
            }
            .buttonStyle(.toolbarIcon(isActive: showOptions))
            .help(changed ? "Options for \(modelName) (changed)" : "Options for \(modelName)")
            .accessibilityLabel("Options")
            .accessibilityValue(changed ? "Changed" : "Defaults")
            .popover(isPresented: $showOptions, arrowEdge: .bottom) {
                ModelOptionsPopover(modelID: modelID, modelName: modelName, parameters: parameters,
                                    modelLoaded: modelLoaded, onReload: reload)
            }
            .onChange(of: modelLoaded) { _, loaded in
                if !loaded { store.clearPendingReload(modelID) }
            }
        }
    }

    /// Unloads and loads the model again so load-time settings apply.
    private func reload() {
        let id = modelID
        store.clearPendingReload(id)
        let app = self.app
        Task {
            _ = try? await app.api.unload(modelID: id)
            app.load(modelID: id)
        }
    }
}

/// LM Studio-style settings list: label, current value, control and help, then Reset / Reload.
struct ModelOptionsPopover: View {
    let modelID: String
    let modelName: String
    let parameters: [CapabilityParameter]
    let modelLoaded: Bool
    let onReload: () -> Void

    @ObservedObject private var store = ModelParamStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                Text("Options").font(Theme.Dense.title)
                Text(modelName)
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, 10)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.md + 2) {
                    ForEach(parameters) { param in
                        ParamRow(param: param, modelID: modelID, modelLoaded: modelLoaded)
                    }
                }
                .padding(Theme.Spacing.md)
            }
            .frame(maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            Hairline()
            HStack(spacing: Theme.Spacing.sm) {
                Button("Reset to Defaults") {
                    store.reset(parameters, modelID: modelID, modelLoaded: modelLoaded)
                }
                .buttonStyle(.compact)
                .disabled(!store.hasNonDefault(parameters, modelID: modelID))
                Spacer(minLength: 0)
                if modelLoaded, store.pendingReload.contains(modelID) {
                    Text("Reload to apply")
                        .font(Theme.Dense.small)
                        .foregroundStyle(Theme.Surface.textSecondary)
                    Button("Reload", action: onReload)
                        .buttonStyle(.compactProminent)
                        .help("Reload \(modelName) so the changed settings take effect")
                }
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
        }
        .frame(width: 320)
        .background(Theme.Surface.raised)
    }
}

/// One setting in the Options popover.
private struct ParamRow: View {
    let param: CapabilityParameter
    let modelID: String
    let modelLoaded: Bool

    @ObservedObject private var store = ModelParamStore.shared

    private var value: ParamValue? { store.effectiveValue(param, modelID: modelID) }
    private var isDefault: Bool { store.storedValue(param, modelID: modelID) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.xs) {
                Text(param.label)
                    .font(Theme.Dense.uiMedium)
                    .foregroundStyle(Theme.Surface.textPrimary)
                if param.requiresReload {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.Surface.textTertiary)
                        .help("Applies after reloading the model")
                }
                Spacer(minLength: Theme.Spacing.sm)
                if !isDefault {
                    Button {
                        store.set(nil, for: param, modelID: modelID, modelLoaded: modelLoaded)
                    } label: {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.toolbarIcon(size: 18))
                    .help("Reset to \(ParamResolver.display(param.defaultValue, for: param))")
                    .accessibilityLabel("Reset \(param.label)")
                }
                if param.type == .bool {
                    ParamEditor(param: param, modelID: modelID, modelLoaded: modelLoaded, style: .popover)
                } else if param.type != .string {
                    Text(ParamResolver.display(value, for: param))
                        .font(Theme.Dense.digits)
                        .foregroundStyle(isDefault ? Theme.Surface.textSecondary : Color.accentColor)
                        .lineLimit(1)
                }
            }
            if param.type != .bool {
                ParamEditor(param: param, modelID: modelID, modelLoaded: modelLoaded, style: .popover)
            }
            if let help = param.help, !help.isEmpty {
                Text(help)
                    .font(Theme.Dense.small)
                    .foregroundStyle(Theme.Surface.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Controls

/// The native control for one setting. `.inline` is the compact form for the control strip.
struct ParamEditor: View {
    enum Style { case inline, popover }

    let param: CapabilityParameter
    let modelID: String
    var modelLoaded = false
    var style: Style = .inline

    @ObservedObject private var store = ModelParamStore.shared

    private var value: ParamValue? { store.effectiveValue(param, modelID: modelID) }

    private func set(_ newValue: ParamValue?) {
        store.set(newValue, for: param, modelID: modelID, modelLoaded: modelLoaded)
    }

    var body: some View {
        Group {
            switch param.type {
            case .bool: boolControl
            case .enum: enumControl
            case .string: stringControl
            case .int, .float:
                if ParamResolver.usesTextField(param) { numberField } else if style == .inline { presetMenu } else { slider }
            }
        }
        .help(helpText)
        .accessibilityLabel(param.label)
    }

    private var helpText: String {
        [param.label, param.help].compactMap { $0 }.joined(separator: ": ")
    }

    private var boolControl: some View {
        let binding = Binding<Bool>(get: { value?.boolValue ?? false }, set: { set(.bool($0)) })
        return Group {
            if style == .inline {
                Toggle(param.label, isOn: binding).toggleStyle(.checkbox)
            } else {
                Toggle(param.label, isOn: binding).toggleStyle(.switch).labelsHidden()
            }
        }
        .controlSize(style == .inline ? .small : .mini)
        .font(Theme.Dense.ui)
        .fixedSize()
    }

    @ViewBuilder
    private var enumControl: some View {
        let current = value
        let binding = Binding<Int>(
            get: {
                guard let current else { return -1 }
                return param.options.firstIndex { option in ParamResolver.matches(option.value, current) } ?? -1
            },
            set: { index in if param.options.indices.contains(index) { set(param.options[index].value) } })
        let picker = Picker(param.label, selection: binding) {
            ForEach(Array(param.options.enumerated()), id: \.offset) { index, option in
                Text(option.label).tag(index)
            }
        }
        if style == .inline {
            Menu {
                picker.pickerStyle(.inline).labelsHidden()
            } label: {
                Text("\(param.label): \(ParamResolver.display(current, for: param))")
            }
            .menuStyle(.borderlessButton)
            .font(Theme.Dense.ui)
            .fixedSize()
        } else {
            picker.pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
        }
    }

    private var presetMenu: some View {
        let current = value?.doubleValue
        let presets = ParamResolver.presets(for: param, including: current)
        let binding = Binding<Double>(get: { current ?? param.min ?? 0 }, set: { set(numeric($0)) })
        return Menu {
            Picker(param.label, selection: binding) {
                ForEach(presets, id: \.self) { preset in
                    let label = ParamResolver.display(numeric(preset), for: param)
                    let isDefault = param.defaultValue?.doubleValue.map { abs($0 - preset) < 1e-9 } ?? false
                    Text(isDefault ? "\(label) (default)" : label).tag(preset)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text("\(param.label) \(ParamResolver.display(value, for: param))")
        }
        .menuStyle(.borderlessButton)
        .font(Theme.Dense.ui)
        .fixedSize()
    }

    @ViewBuilder
    private var slider: some View {
        if let min = param.min, let max = param.max, max > min {
            let binding = Binding<Double>(get: { value?.doubleValue ?? min }, set: { set(numeric($0)) })
            if let step = param.step, step > 0 {
                Slider(value: binding, in: min...max, step: step).controlSize(.small)
            } else {
                Slider(value: binding, in: min...max).controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var numberField: some View {
        let placeholder = param.defaultValue.map { ParamResolver.display($0, for: param) }
            ?? (param.nullable ? "Automatic" : param.label)
        let width: CGFloat = style == .inline ? 84 : 140
        if param.type == .int {
            let binding = Binding<Int?>(
                get: { store.storedValue(param, modelID: modelID).flatMap { $0.doubleValue }.map { Int($0) } },
                set: { set($0.map(ParamValue.int)) })
            TextField(placeholder, value: binding, format: IntegerFormatStyle<Int>().grouping(.never))
                .textFieldStyle(.compact)
                .frame(width: width)
        } else {
            let binding = Binding<Double?>(
                get: { store.storedValue(param, modelID: modelID)?.doubleValue },
                set: { set($0.map(ParamValue.double)) })
            TextField(placeholder, value: binding, format: FloatingPointFormatStyle<Double>().grouping(.never))
                .textFieldStyle(.compact)
                .frame(width: width)
        }
    }

    @ViewBuilder
    private var stringControl: some View {
        let binding = Binding<String>(
            get: { store.storedValue(param, modelID: modelID)?.stringValue ?? "" },
            set: { set($0.isEmpty ? nil : .string($0)) })
        let placeholder = param.defaultValue?.stringValue ?? param.label
        if style == .inline {
            TextField(placeholder, text: binding)
                .textFieldStyle(.compact)
                .frame(width: 140)
        } else {
            TextField(placeholder, text: binding, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(Theme.Dense.ui)
                .lineLimit(1...4)
        }
    }

    private func numeric(_ d: Double) -> ParamValue {
        param.type == .int ? .int(Int(d.rounded())) : .double(d)
    }
}

/// Basic settings shown inline in a control strip.
struct InlineParamControls: View {
    let parameters: [CapabilityParameter]
    let modelID: String
    var modelLoaded = false

    var body: some View {
        ForEach(parameters) { param in
            ParamEditor(param: param, modelID: modelID, modelLoaded: modelLoaded, style: .inline)
        }
    }
}

// MARK: - Samples

/// "Samples" menu: picking one replaces the editor text (undoably).
struct SamplesMenu: View {
    let samples: [ModelCapabilities.Sample]
    var compact = false
    let onPick: (ModelCapabilities.Sample) -> Void

    var body: some View {
        Menu {
            ForEach(samples) { sample in
                Button {
                    onPick(sample)
                } label: {
                    Label(sample.title, systemImage: sample.symbol ?? "text.quote")
                }
            }
        } label: {
            if compact {
                Image(systemName: "text.badge.plus")
            } else {
                Text("Samples")
            }
        }
        .menuStyle(.borderlessButton)
        .font(Theme.Dense.ui)
        .fixedSize()
        .help("Replace the text with a sample of what this model can do (undo with ⌘Z)")
        .accessibilityLabel("Samples")
    }
}
