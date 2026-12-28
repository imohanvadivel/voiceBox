import AppKit
import SwiftUI

/// Anchor both steps to the same top edge from the very first layout pass. The installer
/// can grow downwards (including its log) without recentering the title or the buttons.
struct OnboardingLayout<Main: View, Below: View>: View {
    @ViewBuilder let main: Main
    @ViewBuilder let below: Below

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: Theme.Spacing.sm) {
                    main
                    below
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, Theme.Spacing.screen)
                .padding(.top, max(Theme.Spacing.xxl, (viewport.size.height - 392) / 2))
                .padding(.bottom, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

extension OnboardingLayout where Below == EmptyView {
    init(@ViewBuilder main: () -> Main) {
        self.init(main: main, below: { EmptyView() })
    }
}

struct OnboardingHeader: View {
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 80, height: 80)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 23, weight: .semibold))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Theme.Surface.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
    }
}
