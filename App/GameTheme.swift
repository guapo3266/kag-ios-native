import SwiftUI

/// Native overlays share a palette. Artwork and colors supplied by the game stay independent.
enum GameTheme {
    static let background = Color(red: 0.045, green: 0.068, blue: 0.108)
    static let panel = Color(red: 0.075, green: 0.11, blue: 0.169)
    static let control = Color.white.opacity(0.09)
    static let accent = Color(red: 0.49, green: 0.91, blue: 0.82)
    static let ink = Color(red: 0.025, green: 0.115, blue: 0.135)
}

struct GameButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.74 : 1) : 0.46)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
