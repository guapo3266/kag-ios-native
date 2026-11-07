import KAGCore
import SwiftUI

/// Native system menu (`role=menu`, `[showmenu]`, menu button): save, load, backlog, auto,
/// skip, hide window, back to title and leave the game.
struct GameMenuView: View {
    @ObservedObject var session: GameSession

    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .onTapGesture { session.showMenu = false }
            VStack(spacing: 14) {
                Text(session.title)
                    .font(.title2.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
                    menuButton("Guardar", "square.and.arrow.down") {
                        session.showMenu = false
                        session.openSaveLoad(.save)
                    }
                    menuButton("Cargar", "folder") {
                        session.showMenu = false
                        session.openSaveLoad(.load)
                    }
                    menuButton("Historial", "text.bubble") {
                        session.showMenu = false
                        session.openBacklog()
                    }
                    menuButton(session.isAuto ? "Detener auto" : "Auto", "play.circle") {
                        session.showMenu = false
                        session.toggleAuto()
                    }
                    menuButton(session.isSkipping ? "Detener salto" : "Saltar", "forward.end") {
                        session.showMenu = false
                        session.toggleSkip()
                    }
                    menuButton("Ocultar ventana", "eye.slash") {
                        session.showMenu = false
                        session.toggleMessageWindow()
                    }
                    menuButton("Volver al título", "house") {
                        session.showMenu = false
                        session.confirm("¿Volver a la pantalla de título? Se perderá el progreso no guardado.") { ok in
                            if ok { session.restart() }
                        }
                    }
                    menuButton(session.showPerformance ? "Ocultar medidor" : "Medidor de rendimiento", "speedometer") {
                        session.showMenu = false
                        session.showPerformance.toggle()
                    }
                    menuButton("Cambiar assets.pak", "externaldrive") {
                        session.showMenu = false
                        session.confirm("¿Cerrar el juego y volver al selector de assets.pak? Se perderá el progreso no guardado.") { ok in
                            if ok { session.exitGame() }
                        }
                    }
                }
                Button("Cerrar menú") {
                    HapticsManager.shared.buttonPress()
                    session.showMenu = false
                }
                .font(.headline)
                .foregroundColor(.white.opacity(0.8))
                .padding(.top, 4)
                Text("Compilación \(BuildInfo.label)")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.5))
            }
            .padding(28)
            .frame(maxWidth: 720)
            .background(RoundedRectangle(cornerRadius: 20).fill(Color(white: 0.1).opacity(0.95)))
        }
    }

    private func menuButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            HapticsManager.shared.buttonPress()
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
                .foregroundColor(.white)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}
