import SwiftUI

/// The Loop app mark — minimalist white Apple continuous squircle with a bold black ring,
/// matching `Scripts/make-app-icon.swift`.
struct AppMark: View {
    var size: CGFloat = 24
    /// Drop the shadow below 64px (`flat`).
    var flat = true

    private var scale: CGFloat { size / 1024 }

    var body: some View {
        ZStack {
            tile
            perimeterBorder
            ring
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var tile: some View {
        RoundedRectangle(cornerRadius: 218 * scale, style: .continuous)
            .fill(LinearGradient(colors: [Color(hex: 0xFFFFFF), Color(hex: 0xF7F7F8)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: 824 * scale, height: 824 * scale)
            .shadow(color: flat ? .clear : .black.opacity(0.16), radius: 18 * scale, x: 0, y: 12 * scale)
    }

    private var perimeterBorder: some View {
        RoundedRectangle(cornerRadius: 216.5 * scale, style: .continuous)
            .strokeBorder(Color.black.opacity(0.08), lineWidth: max(0.75, 3 * scale))
            .frame(width: 821 * scale, height: 821 * scale)
    }

    private var ring: some View {
        Circle()
            .stroke(Color(hex: 0x0B0B0C), lineWidth: 92 * scale)
            .frame(width: 472 * scale, height: 472 * scale)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}
