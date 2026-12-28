import AppKit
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
        /// Dense controls: buttons, fields, tabs, rows.
        static let xs: CGFloat = 4
        /// Panels, banners and consoles.
        static let sm: CGFloat = 6
    }

    enum Layout {
        /// The window's fixed content size: the editor pane plus the 300pt history pane. The window
        /// adds its title bar (~38pt) on top, for about 820 × 678 in all.
        static let windowSize = CGSize(width: 820, height: 640)
    }

    enum Animation {
        static let swap = SwiftUI.Animation.easeInOut(duration: 0.20)
        static let quick = SwiftUI.Animation.easeOut(duration: 0.15)
        static let standard = SwiftUI.Animation.spring(response: 0.35, dampingFraction: 0.85)
    }

    /// Editor-style surfaces (dense, near-black in dark mode), adapting to light mode.
    /// Dark values are sampled from the reference editor screenshot.
    enum Surface {
        /// Main canvas: the text editor, result and transcript panes.
        static let canvas = adaptive(light: 0xFFFFFF, dark: 0x10141D)
        /// Title bar, status bar, control strips and side panes.
        static let chrome = adaptive(light: 0xF1F1F3, dark: 0x2B2C34)
        /// Popovers, menus and raised controls (bordered buttons).
        static let raised = adaptive(light: 0xFFFFFF, dark: 0x303238)
        /// Inset text-field fill.
        static let field = adaptive(light: 0xFFFFFF, dark: 0x1B1F27)
        /// Selected tab, selected or hovered row.
        static let selection = adaptive(light: 0xE2E3E8, dark: 0x4A4C51)
        /// 1px separators between panes.
        static let hairline = adaptive(light: 0xDCDDE2, dark: 0x3C3E44)
        /// Control borders (bordered buttons, text fields).
        static let hairlineStrong = adaptive(light: 0xC9CACF, dark: 0x4C4E51)
        static let textPrimary = adaptive(light: 0x1F2024, dark: 0xD4D3CE)
        static let textSecondary = adaptive(light: 0x6B6C72, dark: 0x9A9996)
        static let textTertiary = adaptive(light: 0x9A9BA1, dark: 0x6A6B6F)

        private static func adaptive(light: UInt32, dark: UInt32) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                               green: CGFloat((hex >> 8) & 0xFF) / 255,
                               blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
            })
        }
    }

    /// Compact, editor-like type scale.
    enum Dense {
        static let ui = Font.system(size: 12)
        static let uiMedium = Font.system(size: 12, weight: .medium)
        static let small = Font.system(size: 11)
        static let title = Font.system(size: 13, weight: .semibold)
        static let editor = Font.system(size: 13, design: .monospaced)
        /// Paths, addresses, log lines and other code-like values.
        static let mono = Font.system(size: 11, design: .monospaced)
        static let digits = Font.system(size: 11).monospacedDigit()
        /// Title bar and status bar heights.
        static let titleBarHeight: CGFloat = 38
        static let statusBarHeight: CGFloat = 24
        static let rowHeight: CGFloat = 28
    }

    enum Colors {
        static let success = Color.green
        static let warning = Color.orange
        static let danger = Color.red
        static let subtleFill = Color.primary.opacity(0.05)
    }
}
