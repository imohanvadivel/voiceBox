import SwiftUI

struct RootView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            Sidebar()
                .navigationSplitViewColumnWidth(min: Theme.Layout.sidebarMinWidth,
                                                ideal: Theme.Layout.sidebarIdealWidth, max: 280)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: Theme.Layout.windowMinSize.width, minHeight: Theme.Layout.windowMinSize.height)
        .alert("Something went wrong",
               isPresented: Binding(get: { app.lastError != nil }, set: { if !$0 { app.lastError = nil } }),
               presenting: app.lastError) { _ in
            Button("OK", role: .cancel) { app.lastError = nil }
        } message: { message in
            Text(message)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if needsSetup {
            SetupView()
        } else {
            switch app.selectedSection {
            case .speak: SpeakView()
            case .transcribe: TranscribeView()
            case .models: ModelsView()
            case .history: HistoryView()
            }
        }
    }

    private var needsSetup: Bool {
        switch app.backendStatus {
        case .notInstalled, .installing: return true
        case .failed: return !backend.isInstalled || backend.isSettingUp
        default: return backend.isSettingUp
        }
    }
}

private struct Sidebar: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        List(selection: Binding(get: { Optional(app.selectedSection) },
                                set: { if let s = $0 { app.selectedSection = s } })) {
            Section {
                ForEach(SidebarSection.allCases) { section in
                    Label(section.title, systemImage: section.symbol)
                        .badge(badge(for: section))
                        .tag(section)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BackendStatusFooter()
        }
    }

    private func badge(for section: SidebarSection) -> Int {
        section == .models ? app.activeDownloads.count : 0
    }
}

/// Engine status + quick actions, pinned to the sidebar bottom.
private struct BackendStatusFooter: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var backend: BackendManager

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Divider().padding(.bottom, Theme.Spacing.xs)
            HStack(spacing: Theme.Spacing.sm) {
                StatusPill(status: app.backendStatus)
                Spacer(minLength: 0)
                Menu {
                    switch app.backendStatus {
                    case .ready:
                        Button("Restart Engine") { Task { await backend.restart() } }
                        Button("Stop Engine") { Task { await backend.stop() } }
                    case .stopped, .failed:
                        if backend.isInstalled {
                            Button("Start Engine") { backend.startIfNeeded() }
                        }
                    default:
                        EmptyView()
                    }
                    Divider()
                    Button("Show Engine Log") { NSWorkspace.shared.open(backend.logFileURL) }
                    Button("Open Data Folder") { NSWorkspace.shared.open(AppPaths.appSupport) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Engine options")
            }
            if let detail = detailText {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(detail)
            }
            if case .stopped = app.backendStatus, backend.isInstalled {
                Button("Start Engine") { backend.startIfNeeded() }
                    .buttonStyle(.secondary)
                    .controlSize(.small)
            } else if case .failed = app.backendStatus, backend.isInstalled {
                Button("Retry") { Task { await backend.restart() } }
                    .buttonStyle(.secondary)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.bottom, Theme.Spacing.md)
    }

    private var detailText: String? {
        switch app.backendStatus {
        case .ready:
            let device = backend.health?.device.map { $0.uppercased() } ?? nil
            return device.map { "Running locally on \($0)" } ?? "Running locally"
        case .failed(let message):
            return message.components(separatedBy: "\n").first
        case .installing(let log):
            return log
        default:
            return nil
        }
    }
}
