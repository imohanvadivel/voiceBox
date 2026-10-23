import SwiftUI

// MARK: - Pill button

/// Compact control used in the Speak control row: icon, title, optional subtitle and a chevron.
/// Clicking opens a popover with `content`.
struct PillPopoverButton<Content: View>: View {
    let systemImage: String
    let title: String
    var subtitle: String?
    var help: String
    var isLoading: Bool = false
    @Binding var isPresented: Bool
    @ViewBuilder var content: () -> Content

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            PillLabel(systemImage: systemImage, title: title, subtitle: subtitle,
                      isLoading: isLoading, showsChevron: true, isHovering: isHovering && isEnabled)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .popover(isPresented: $isPresented, arrowEdge: .bottom, content: content)
        .accessibilityLabel(Text(help))
        .accessibilityValue(Text(title))
    }
}

struct PillLabel: View {
    let systemImage: String
    let title: String
    var subtitle: String?
    var isLoading: Bool = false
    var showsChevron: Bool = true
    var isHovering: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 7) {
            if isLoading {
                ProgressView().controlSize(.mini).frame(width: 14)
            } else {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if showsChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous)
                .fill(Color.primary.opacity(isHovering ? 0.09 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous)
                .strokeBorder(Theme.Colors.subtleStroke)
        )
        .opacity(isEnabled ? 1 : 0.5)
        .contentShape(Rectangle())
        .animation(Theme.Animation.quick, value: isHovering)
    }
}

// MARK: - Model picker

struct ModelPickerList: View {
    let models: [ModelInfo]
    let selectedID: String
    let warmIDs: Set<String>
    let onSelect: (ModelInfo) -> Void
    let onManage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Speech Model")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.top, Theme.Spacing.md)
                .padding(.bottom, Theme.Spacing.xs)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(models) { model in
                        PickerRow(isSelected: model.id == selectedID, action: { onSelect(model) }) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(model.name).font(.body.weight(.medium))
                                    if model.isRecommended { ModelBadge("Recommended", style: .accent) }
                                    if warmIDs.contains(model.id) {
                                        ModelBadge("Loaded", systemImage: "bolt.fill", style: .success)
                                            .help("Already in memory: generation starts immediately")
                                    }
                                }
                                Text(subtitle(for: model))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Spacing.xs)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.top, Theme.Spacing.xs)
            Button(action: onManage) {
                Label("Browse & Manage Models…", systemImage: "square.stack.3d.up")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm + 2)
        }
        .frame(width: 320)
    }

    private func subtitle(for model: ModelInfo) -> String {
        var parts: [String] = []
        if let engine = model.engine { parts.append(engine.capitalized) }
        if let langs = model.languages, !langs.isEmpty {
            parts.append(langs.count > 3 ? "\(langs.count) languages" : langs.map(LanguageNames.short).joined(separator: ", "))
        }
        if let size = model.sizeBytes { parts.append(Format.bytes(size)) }
        return parts.isEmpty ? model.id : parts.joined(separator: " · ")
    }
}

/// Selectable list row used by the popover pickers.
struct PickerRow<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder var label: () -> Label
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isSelected ? 1 : 0)
                    .frame(width: 14)
                label()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                    .fill(isHovering ? Color.primary.opacity(0.07) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Voice picker

/// Searchable voice list grouped by language.
struct VoicePickerList: View {
    let voices: [VoiceInfo]
    let selectedID: String?
    let defaultID: String?
    let onSelect: (VoiceInfo) -> Void

    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private var groups: [(language: String, voices: [VoiceInfo])] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = q.isEmpty ? voices : voices.filter { voice in
            [voice.name, voice.id, voice.gender ?? "", LanguageNames.display(voice.language)]
                .contains { $0.lowercased().contains(q) }
        }
        var order: [String] = []
        var buckets: [String: [VoiceInfo]] = [:]
        for voice in filtered {
            let key = LanguageNames.display(voice.language)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(voice)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search \(voices.count) voices", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = groups.first?.voices.first { onSelect(first) }
                    }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, Theme.Spacing.sm + 2)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).fill(Theme.Colors.subtleFill))
            .padding(Theme.Spacing.sm)

            Divider()

            if groups.isEmpty {
                Text("No voices match “\(query)”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2, pinnedViews: [.sectionHeaders]) {
                            ForEach(groups, id: \.language) { group in
                                Section {
                                    ForEach(group.voices) { voice in
                                        PickerRow(isSelected: voice.id == selectedID, action: { onSelect(voice) }) {
                                            VoiceRowLabel(voice: voice, isDefault: voice.id == defaultID)
                                        }
                                        .id(voice.id)
                                    }
                                } header: {
                                    Text(group.language.uppercased())
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, Theme.Spacing.sm)
                                        .padding(.vertical, 5)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.regularMaterial)
                                }
                            }
                        }
                        .padding(.horizontal, Theme.Spacing.xs)
                        .padding(.bottom, Theme.Spacing.xs)
                    }
                    .onAppear {
                        if let selectedID { proxy.scrollTo(selectedID, anchor: .center) }
                    }
                }
            }
        }
        .frame(width: 300, height: 380)
        .onAppear { searchFocused = true }
    }
}

private struct VoiceRowLabel: View {
    let voice: VoiceInfo
    let isDefault: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: genderSymbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 14)
            Text(voice.name)
            if isDefault { ModelBadge("Default") }
            Spacer(minLength: 0)
            Text(voice.id)
                .font(Theme.Typography.mono)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }

    private var genderSymbol: String {
        switch voice.gender?.lowercased() {
        case "female": return "person.crop.circle"
        case "male": return "person.crop.circle.fill"
        default: return "person.wave.2"
        }
    }
}

// MARK: - Language picker

struct LanguagePickerList: View {
    let languages: [String]
    let selected: String?
    let onSelect: (String?) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                PickerRow(isSelected: selected == nil, action: { onSelect(nil) }) {
                    Text("Automatic")
                }
                Divider().padding(.vertical, 2)
                ForEach(languages, id: \.self) { lang in
                    PickerRow(isSelected: selected == lang, action: { onSelect(lang) }) {
                        Text(LanguageNames.display(lang))
                    }
                }
            }
            .padding(Theme.Spacing.xs)
        }
        .frame(width: 220)
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Speed control

struct SpeedControl: View {
    @Binding var speed: Double

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: "tortoise")
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(value: $speed, in: SpeakSession.speedRange, step: 0.05)
                .controlSize(.small)
                .frame(width: 96)
            Image(systemName: "hare")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(String(format: "%.2f×", speed))
                .font(.callout.monospacedDigit().weight(.medium))
                .frame(width: 44, alignment: .trailing)
                .onTapGesture(count: 2) { withAnimation(Theme.Animation.quick) { speed = 1.0 } }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous).fill(Theme.Colors.subtleFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.sm + 2, style: .continuous).strokeBorder(Theme.Colors.subtleStroke)
        )
        .help("Speaking speed. Double-click the value to reset to 1×.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed")
        .accessibilityValue(String(format: "%.2f times", speed))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: speed = min(speed + 0.05, SpeakSession.speedRange.upperBound)
            case .decrement: speed = max(speed - 0.05, SpeakSession.speedRange.lowerBound)
            @unknown default: break
            }
        }
    }
}

// MARK: - Language names

enum LanguageNames {
    private static let overrides: [String: String] = [
        "en-us": "American English", "en-gb": "British English", "en-ca": "Canadian English",
        "en-in": "Indian English", "pt-br": "Brazilian Portuguese", "fr-fr": "French",
        "zh": "Mandarin Chinese", "multilingual": "Multilingual",
    ]

    /// "en-us" → "American English", "de" → "German", nil → "Other".
    static func display(_ code: String?) -> String {
        guard let code, !code.isEmpty else { return "Other" }
        let key = code.lowercased()
        if let name = overrides[key] { return name }
        let identifier = key.replacingOccurrences(of: "_", with: "-")
        return Locale(identifier: "en").localizedString(forIdentifier: identifier)?.capitalized ?? code
    }

    /// Short label for compact lists: "EN", "DE".
    static func short(_ code: String) -> String {
        code.split(separator: "-").first.map { $0.uppercased() } ?? code.uppercased()
    }
}
