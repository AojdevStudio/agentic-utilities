import SwiftUI
import UIKit

// Colors and shared chrome. Light is the default. Dark is true black with white primary text.
extension Color {
    /// Screen background. White in light mode, pure black in dark mode.
    static let hushBackground = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .systemBackground })

    /// Accent for buttons and selection. Purple on white, cyan on black, both above 4.5:1 contrast.
    static let hushTint = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(red: 0x22 / 255, green: 0xD3 / 255, blue: 0xEE / 255, alpha: 1)
            : UIColor(red: 0x6D / 255, green: 0x28 / 255, blue: 0xD9 / 255, alpha: 1)
    })

    /// Text on a button that is filled with the accent. White on cyan cannot be read.
    static let hushOnTint = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })

    /// Fill under text that iOS writes in white in both modes: Paste and the swipe actions. Dark mode needs a deeper cyan.
    static let hushFill = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(red: 0x0E / 255, green: 0x74 / 255, blue: 0x90 / 255, alpha: 1)
            : UIColor(red: 0x6D / 255, green: 0x28 / 255, blue: 0xD9 / 255, alpha: 1)
    })

    /// Small and second-rank text. The gray of the system stays under 4.5:1 on white.
    static let hushSecondary = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(white: 0.70, alpha: 1) : UIColor(white: 0.36, alpha: 1)
    })

    /// Errors and actions that remove something. The red of the system stays under 4.5:1 in small text.
    static let hushDanger = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(red: 0xFF / 255, green: 0x7B / 255, blue: 0x72 / 255, alpha: 1)
            : UIColor(red: 0xC2 / 255, green: 0x11 / 255, blue: 0x1C / 255, alpha: 1)
    })

    /// Fill under the white text of the Delete swipe action, in both modes.
    static let hushDangerFill = Color(red: 0xC2 / 255, green: 0x11 / 255, blue: 0x1C / 255)

    /// Behind the selected row. The full accent would hide the buttons in the row, which have that color too.
    static let hushSelection = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(red: 0x0B / 255, green: 0x33 / 255, blue: 0x3B / 255, alpha: 1)
            : UIColor(red: 0xEC / 255, green: 0xE4 / 255, blue: 0xFB / 255, alpha: 1)
    })

    static let hushCyan = Color(red: 0x22 / 255, green: 0xD3 / 255, blue: 0xEE / 255)
    static let hushPurple = Color(red: 0x8B / 255, green: 0x5C / 255, blue: 0xF6 / 255)
}

/// The Hush mark and name. Used only on the connect, locked, and privacy screens.
struct HushWordmark: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.title.weight(.semibold))
                .foregroundStyle(LinearGradient(colors: [.hushCyan, .hushPurple], startPoint: .topLeading, endPoint: .bottomTrailing))
                .accessibilityHidden(true)
            Text("Hush")
                .font(.largeTitle.bold())
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Opaque cover shown whenever the scene is not active, including during a Face ID prompt.
struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Color.hushBackground.ignoresSafeArea()
            HushWordmark()
        }
        .accessibilityIdentifier("privacy-cover")
    }
}

private struct PrivacyCovered: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.overlay {
            if scenePhase != .active { PrivacyCover() }
        }
    }
}

private struct FilledButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .foregroundStyle(isEnabled ? AnyShapeStyle(Color.hushOnTint) : AnyShapeStyle(Color.hushSecondary))
    }
}

/// A small button beside a field. The accent on its own pale fill stays under 4.5:1.
private struct QuietButton: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .foregroundStyle(isEnabled ? Color(uiColor: .label) : Color.hushSecondary)
    }
}

extension View {
    /// A second-rank action. Put `disabled` after it.
    func hushQuietButton() -> some View { modifier(QuietButton()) }

    /// The main action of a screen. Put `disabled` after it.
    func hushFilledButton() -> some View { modifier(FilledButton()) }

    /// Covers this view while the scene is inactive or in the background.
    /// Apply to the root and to every sheet, because sheets sit above the root overlay.
    func privacyCovered() -> some View { modifier(PrivacyCovered()) }

    /// Plain list on the Hush background, so dark mode stays true black.
    func hushListBackground() -> some View {
        scrollContentBackground(.hidden).background(Color.hushBackground)
    }
}
