import SwiftUI
import UIKit

// Keep the accent scoped to library controls. The reader and its popups have
// independent, user-configurable colors.
extension UIColor {
    static let seiunAccent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 180/255, green: 182/255, blue: 1, alpha: 1)
            : UIColor(red: 72/255, green: 75/255, blue: 195/255, alpha: 1)
    }
}

extension Color {
    static let seiunAccent = Color(uiColor: .seiunAccent)
    static let seiunMetadata = Color(uiColor: UIColor { traits in
        UIColor.label.withAlphaComponent(traits.accessibilityContrast == .high ? 1 : 0.64)
    })
    static let seiunOnAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.08, alpha: 1) : .white
    })
}

extension View {
    @ViewBuilder
    func seiunAddButton() -> some View {
        if #available(iOS 26, *) {
            // A prominent toolbar Menu always draws the plus in white, even
            // when the dark-mode accent is too pale for a white glyph.
            buttonStyle(.borderedProminent)
                .tint(.indigo)
                .foregroundStyle(.white)
        } else {
            tint(Color.seiunAccent)
        }
    }

    /// Use on the root of a screen, outside scroll content. Reader pages and
    /// playback surfaces own their own palettes, independent of the controls.
    func seiunScreen() -> some View {
        seiunBackground().tint(Color.seiunAccent)
    }

    func seiunGroupedScreen() -> some View {
        scrollContentBackground(.hidden)
            .seiunBackground(grouped: true)
            .tint(Color.seiunAccent)
    }

    // Keep a row's label and control within reach of each other on large windows.
    // A large title can start at the window edge and be masked by the narrower
    // iPad list during a push. Keep the title in the full-width navigation bar.
    @ViewBuilder func seiunSettingsScreen() -> some View {
        let screen = frame(maxWidth: 840)
            .frame(maxWidth: .infinity)
            .seiunGroupedScreen()
        if UIDevice.current.userInterfaceIdiom == .pad {
            screen.navigationBarTitleDisplayMode(.inline)
        } else {
            screen
        }
    }

    func seiunProminentButton() -> some View {
        buttonStyle(.borderedProminent)
            .tint(Color.seiunAccent)
            .foregroundStyle(Color.seiunOnAccent)
    }

    func seiunBackground(grouped: Bool = false) -> some View {
        background {
            LibraryBackground(grouped: grouped)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct LibraryBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let grouped: Bool

    private var surface: Color {
        if contrast == .increased {
            return Color(uiColor: grouped ? .systemGroupedBackground : .systemBackground)
        }
        if scheme == .dark {
            return Color(red: 16/255, green: 17/255, blue: 24/255)
        }
        return grouped
            ? Color(red: 243/255, green: 243/255, blue: 251/255)
            : Color(red: 252/255, green: 252/255, blue: 1)
    }

    var body: some View {
        surface.overlay(alignment: .top) {
            if contrast != .increased && !reduceTransparency {
                LinearGradient(
                    colors: [Color(red: 0.35, green: 0.57, blue: 1), Color(red: 0.66, green: 0.46, blue: 1)],
                    startPoint: .leading, endPoint: .trailing
                )
                .opacity(scheme == .dark ? 0.21 : 0.23)
                .overlay(LinearGradient(colors: [.clear, surface], startPoint: .top, endPoint: .bottom))
                .frame(height: 160)
            }
        }
    }
}

struct SeiunIcon: View {
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 28
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.body.weight(.medium))
            .foregroundStyle(Color.seiunAccent)
            .frame(width: size, height: size)
            .background(Color.seiunAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: size / 4))
            .accessibilityHidden(true)
    }
}

struct SettingsLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let disclosure: Bool

    init(_ title: LocalizedStringKey, systemImage: String, disclosure: Bool = false) {
        self.title = title
        self.systemImage = systemImage
        self.disclosure = disclosure
    }

    var body: some View {
        HStack(spacing: 14) {
            SeiunIcon(systemName: systemImage)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            Text(title)
                .allowsTightening(true)
                .foregroundStyle(Color(uiColor: .label))
            // Buttons driving navigationDestination need the same cue as the links.
            if disclosure {
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
    }
}
