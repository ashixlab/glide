import SwiftUI

/// Product name and look, in one place.
/// Visual language: native macOS materials and SF type, with Glide's blue→violet used for the
/// logo, the voice button, the agent orb and primary actions, plus a soft tint at the top of the panel.
enum Brand {
    static let name = "Glide"
    static let accent = Color(red: 0.22, green: 0.44, blue: 1.0)
    static let accent2 = Color(red: 0.52, green: 0.34, blue: 1.0)
    static let accentNS = NSColor(red: 0.22, green: 0.44, blue: 1.0, alpha: 1)
    static let gradient = LinearGradient(colors: [accent, accent2], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let danger = Color(red: 0.92, green: 0.26, blue: 0.24)
    static let hairline = Color.primary.opacity(0.09)
}
