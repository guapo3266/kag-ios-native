import SwiftUI
import UIKit

/// Full-screen Diesel game: stage, native menu (swipe down), script message boxes, diagnostics.
struct DieselContainerView: View {
    @ObservedObject var session: DieselSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            DieselStageView(session: session)
                .ignoresSafeArea()

            menuButton

            if session.needsAudioResume {
                Button { session.resumeAudio() } label: {
                    Label("Reanudar audio", systemImage: "speaker.wave.2")
                }
                .buttonStyle(.borderedProminent)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if session.showPerformance {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(session.performanceReport())
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.leading)
                        .padding(8)
                        .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)
            }

            if let box = session.messageBox {
                DieselMessageBoxView(box: box) { session.answer($0, for: box) }
                    .transition(.opacity)
            }

            if session.showMenu {
                DieselMenuView(session: session)
                    .transition(.opacity)
            }

            if let error = session.startupError {
                startupErrorView(error)
            }

            if let toast = session.toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.callout)
                        .lineLimit(4)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .multilineTextAlignment(.center)
                        .background(GameTheme.panel.opacity(0.95), in: RoundedRectangle(cornerRadius: 14))
                        .foregroundColor(.white)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 12)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: session.showMenu)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: session.toast)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear { session.start() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            session.enterBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            session.enterForeground()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            session.resignActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            session.becomeActive()
        }
    }

    /// Menu button only where the letterbox leaves room for it (never over the game).
    private var menuButton: some View {
        GeometryReader { proxy in
            let canvas = session.scene.size
            let margin = (proxy.size.width - proxy.size.height * canvas.width / max(1, canvas.height)) / 2
            if margin >= 52 && !session.showMenu && session.messageBox == nil {
                Button {
                    session.openMenu()
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(GameTheme.accent)
                        .frame(width: 44, height: 44)
                        .background(GameTheme.panel.opacity(0.92), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.22)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(GameButtonStyle())
                .accessibilityLabel("Abrir menú")
                .padding(.trailing, (margin - 44) / 2)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }

    private func startupErrorView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundStyle(GameTheme.accent)
            Text(message)
                .font(.body)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                HapticsManager.shared.buttonPress()
                session.exitGame()
            } label: {
                Label("Volver a la biblioteca", systemImage: "books.vertical")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(GameTheme.ink)
                    .background(GameTheme.accent, in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(GameButtonStyle())
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: 420)
        .background(GameTheme.panel, in: RoundedRectangle(cornerRadius: 22))
        .padding(24)
    }
}

/// Native version of the script's showMessageBox (MB_OK / MB_OKCANCEL / MB_YESNO).
struct DieselMessageBoxView: View {
    let box: DSLMessageBox
    let answer: (Int) -> Void

    private struct Choice: Identifiable {
        let title: String
        let result: Int
        let primary: Bool
        var id: Int { result }
    }

    private var buttons: [Choice] {
        switch box.buttons & 0x0F {
        case 1: return [Choice(title: "Cancelar", result: 2, primary: false), Choice(title: "Aceptar", result: 1, primary: true)]
        case 3: return [Choice(title: "Cancelar", result: 2, primary: false), Choice(title: "No", result: 7, primary: false),
                        Choice(title: "Sí", result: 6, primary: true)]
        case 4: return [Choice(title: "No", result: 7, primary: false), Choice(title: "Sí", result: 6, primary: true)]
        default: return [Choice(title: "Aceptar", result: 1, primary: true)]
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                if !box.title.isEmpty {
                    Text(box.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }
                ScrollView {
                    Text(box.text)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: 220)
                HStack(spacing: 10) {
                    ForEach(buttons) { button in
                        Button {
                            HapticsManager.shared.buttonPress()
                            answer(button.result)
                        } label: {
                            Text(button.title)
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .foregroundStyle(button.primary ? GameTheme.ink : Color.white)
                                .background(button.primary ? GameTheme.accent : GameTheme.control,
                                            in: RoundedRectangle(cornerRadius: 13))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(GameButtonStyle())
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(18)
            .frame(maxWidth: 460)
            .background(GameTheme.panel, in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.12)))
            .padding(20)
        }
        .accessibilityAddTraits(.isModal)
    }
}

/// Native Diesel menu (independent of the game's own menus).
struct DieselMenuView: View {
    @ObservedObject var session: DieselSession
    @State private var confirmExit = false
    @State private var confirmRestart = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.64)
                .ignoresSafeArea()
                .onTapGesture { session.showMenu = false }
                .accessibilityHidden(true)
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        // Long game titles wrap to a second line (shrinking a little first) and only
                        // then end in "…", instead of being cut on one line.
                        Text(session.title)
                            .font(.title3.bold())
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text("Diesel · compilación \(BuildInfo.label)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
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
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    item("Reiniciar", "arrow.counterclockwise") { confirmRestart = true }
                    item("Cambiar juego", "books.vertical") { confirmExit = true }
                    item(session.muted ? "Activar audio" : "Silencio", session.muted ? "speaker.wave.2" : "speaker.slash",
                         active: session.muted) {
                        session.muted.toggle()
                        session.showMenu = false
                    }
                    item(session.showPerformance ? "Ocultar medidor" : "Medidor de rendimiento", "speedometer",
                         active: session.showPerformance) {
                        session.showPerformance.toggle()
                        session.showMenu = false
                    }
                    if let url = session.logURL {
                        ShareLink(item: url) {
                            itemLabel("Compartir registro", "doc.text.magnifyingglass")
                        }
                        .buttonStyle(GameButtonStyle())
                        .accessibilityHint("Envía el registro de diagnóstico del motor")
                    }
                }
                .onAppear { session.flushLog() }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Un dedo: tocar = clic / avanzar texto · deslizar hacia abajo desde el borde superior = este menú (también el botón ☰ del margen)")
                    Text("Dos dedos: arrastrar arriba o abajo = rueda (historial) · tocar = clic derecho")
                }
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            .padding(16)
            .frame(maxWidth: 560)
            .background(GameTheme.panel, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.12)))
            .padding(16)
        }
        .foregroundStyle(.white)
        .accessibilityAddTraits(.isModal)
        .confirmationDialog("¿Reiniciar el juego? Se perderá el progreso no guardado.", isPresented: $confirmRestart,
                            titleVisibility: .visible) {
            Button("Reiniciar", role: .destructive) { session.restart() }
            Button("Cancelar", role: .cancel) {}
        }
        .confirmationDialog("¿Cerrar el juego y volver a la biblioteca? Se perderá el progreso no guardado.",
                            isPresented: $confirmExit, titleVisibility: .visible) {
            Button("Cambiar juego", role: .destructive) { session.exitGame() }
            Button("Cancelar", role: .cancel) {}
        }
    }

    private func item(_ title: String, _ icon: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            HapticsManager.shared.buttonPress()
            action()
        } label: {
            itemLabel(title, icon, active: active)
        }
        .buttonStyle(GameButtonStyle())
    }

    private func itemLabel(_ title: String, _ icon: String, active: Bool = false) -> some View {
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
}
