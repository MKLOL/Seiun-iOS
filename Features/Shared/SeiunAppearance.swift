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
