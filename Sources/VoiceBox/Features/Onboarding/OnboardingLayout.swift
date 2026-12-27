import SwiftUI

/// Shared frame for the onboarding screens: a fixed-width column centered in the window.
///
/// Only `main` is centered. `below` (e.g. an expandable log) hangs underneath it, so opening it
/// grows the column downward instead of pushing everything above it up. Short windows scroll.
struct OnboardingLayout<Main: View, Below: View>: View {
    var width: CGFloat = 440
    @ViewBuilder let main: Main
    @ViewBuilder let below: Below

    @State private var mainHeight: CGFloat = 0

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: Theme.Spacing.sm) {
                    main
                        .background(GeometryReader { geo in
                            Color.clear.preference(key: MainHeightKey.self, value: geo.size.height)
                        })
                    below
                }
                .frame(maxWidth: width)
                .padding(.horizontal, Theme.Spacing.screen)
                .padding(.top, max(Theme.Spacing.xxl, (viewport.size.height - mainHeight) / 2))
                .padding(.bottom, Theme.Spacing.xxl)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onPreferenceChange(MainHeightKey.self) { height in
            // The first measurement places the column; later ones (a new stage) glide to the new center.
            if mainHeight == 0 {
                mainHeight = height
            } else if height != mainHeight {
                withAnimation(Theme.Animation.standard) { mainHeight = height }
            }
        }
    }
}

extension OnboardingLayout where Below == EmptyView {
    init(width: CGFloat = 440, @ViewBuilder main: () -> Main) {
        self.init(width: width, main: main, below: { EmptyView() })
    }
}

private struct MainHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
