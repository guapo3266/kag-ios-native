import KAGCore
import SwiftUI

/// The native menu is independent of the game's canvas resolution and artwork.
struct GameMenuView: View {
    @ObservedObject var session: GameSession
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ZStack {
            Color.black.opacity(0.64)
                .ignoresSafeArea()
                .onTapGesture { session.showMenu = false }
                .accessibilityHidden(true)
            GeometryReader { proxy in
                let width = min(680, max(0, proxy.size.width - 24))
                let count = typeSize.isAccessibilitySize || width < 394 ? 1
                    : (width >= 590 && typeSize <= .xLarge ? 3 : 2)
                VStack(spacing: 14) {
                    header
                    ViewThatFits(in: .vertical) {
                        actions(columns: count).fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            actions(columns: count)
                        }
                    }
                }
                .padding(16)
                .frame(width: width)
                .background(GameTheme.panel, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.12)))
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(.white)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { session.showMenu = false }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title.isEmpty ? "Menú" : session.title)
                    .font(.title2.bold())
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if !typeSize.isAccessibilitySize {
                    Text("Compilación \(BuildInfo.label)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.68))
                }
            }
            Spacer(minLength: 0)
            Button {
                HapticsManager.shared.buttonPress()
                session.showMenu = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(GameTheme.control, in: Circle())
                    .contentShape(Rectangle())
            }
            .buttonStyle(GameButtonStyle())
            .accessibilityLabel("Cerrar menú")
            .keyboardShortcut(.cancelAction)
        }
    }

    private func actions(columns: Int) -> some View {
        let column = GridItem(.flexible(minimum: 0), spacing: 10)
        return LazyVGrid(columns: Array(repeating: column, count: columns), spacing: 10) {
            menuButton("Guardar", "square.and.arrow.down") { session.openSaveLoad(.save) }
            menuButton("Cargar", "folder") { session.openSaveLoad(.load) }
            menuButton("Historial", "text.bubble") { session.openBacklog() }
            menuButton(session.isAuto ? "Detener auto" : "Auto", session.isAuto ? "pause.circle" : "play.circle",
                       active: session.isAuto) { session.toggleAuto() }
            menuButton(session.isSkipping ? "Detener salto" : "Saltar", session.isSkipping ? "stop.circle" : "forward",
                       active: session.isSkipping) { session.toggleSkip() }
            menuButton("Ocultar texto", "eye.slash") { session.toggleMessageWindow() }
            menuButton("Volver al título", "house") {
                session.confirm("¿Volver a la pantalla de título? Se perderá el progreso no guardado.") { ok in
                    if ok { session.restart() }
                }
            }
            menuButton(session.showPerformance ? "Ocultar medidor" : "Rendimiento", "speedometer",
                       active: session.showPerformance) { session.showPerformance.toggle() }
            menuButton("Cambiar juego", "externaldrive") {
                session.confirm("¿Cerrar el juego y volver al selector de assets.pak? Se perderá el progreso no guardado.") { ok in
                    if ok { session.exitGame() }
                }
            }
        }
    }

    private func menuButton(_ title: String, _ icon: String, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button {
            HapticsManager.shared.buttonPress()
            session.showMenu = false
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 22)
                    .foregroundStyle(active ? GameTheme.ink : GameTheme.accent)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(active ? GameTheme.ink : Color.white)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(active ? GameTheme.accent : GameTheme.control, in: RoundedRectangle(cornerRadius: 13))
            .contentShape(Rectangle())
        }
        .buttonStyle(GameButtonStyle())
    }
}
