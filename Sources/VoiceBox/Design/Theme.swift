import SwiftUI

/// Design tokens shared by all screens.
enum Theme {
    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        /// Standard outer padding for feature screens.
        static let screen: CGFloat = 24
    }

    enum Radius {
        static let sm: CGFloat = 6
        static let md: CGFloat = 10
        static let lg: CGFloat = 14
        static let xl: CGFloat = 20
    }

    enum Typography {
        static let largeTitle = Font.system(size: 26, weight: .semibold)
        static let title = Font.system(.title2, weight: .semibold)
        static let headline = Font.headline
        static let body = Font.body
        static let editor = Font.system(size: 15)
        static let caption = Font.caption
        static let mono = Font.system(.caption, design: .monospaced)
        static let monoDigits = Font.system(.body, design: .rounded).monospacedDigit()
    }

    enum Layout {
        static let sidebarMinWidth: CGFloat = 190
        static let sidebarIdealWidth: CGFloat = 210
        static let contentMaxWidth: CGFloat = 820
        static let windowDefaultSize = CGSize(width: 1000, height: 680)
        static let windowMinSize = CGSize(width: 760, height: 520)
    }

    enum Animation {
        static let quick = SwiftUI.Animation.easeOut(duration: 0.15)
        static let standard = SwiftUI.Animation.spring(response: 0.35, dampingFraction: 0.85)
    }

    enum Colors {
        static let success = Color.green
        static let warning = Color.orange
        static let danger = Color.red
        static let subtleFill = Color.primary.opacity(0.05)
        static let subtleStroke = Color.primary.opacity(0.08)
        static let tts = Color.accentColor
        static let stt = Color.purple
    }
}
