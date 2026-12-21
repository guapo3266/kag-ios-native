import SwiftUI
import UIKit

/// Full-screen Diesel game: stage, controls beside it, script message boxes, diagnostics.
struct DieselContainerView: View {
    @ObservedObject var session: DieselSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var asking: Bool { session.messageBox != nil || session.startupError != nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            DieselStageView(session: session)
                .ignoresSafeArea()

            DieselControls(session: session)
                .ignoresSafeArea()
                .opacity(asking ? 0 : 1)
                .allowsHitTesting(!asking)
                .accessibilityHidden(asking)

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
                        .background(Shell.raised.opacity(0.95), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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

    private func startupErrorView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(message)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                HapticsManager.shared.buttonPress()
                session.exitGame()
            } label: {
                Text("Volver")
                    .font(.headline)
                    .frame(minWidth: 120, minHeight: 44)
                    .foregroundStyle(.black)
                    .background(.white, in: RoundedRectangle(cornerRadius: Shell.corner, style: .continuous))
            }
            .buttonStyle(GameButtonStyle())
        }
        .foregroundStyle(.white)
        .frame(maxWidth: 480, alignment: .leading)
        .padding(24)
    }
}

/// The app's controls sit in the black bar beside the game (or under it on an iPad), so they never
/// cover it. A 16:9 screen has no bar: there they come out over the edge of the game, and a handle
/// at the top shows for a moment where to pull from.
private struct DieselControls: View {
    @ObservedObject var session: DieselSession
    @State private var leading = false
    @State private var showHandle = true
    @State private var confirmation: Confirmation?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Confirmation {
        case exit, restart
        var verb: String { self == .exit ? "Salir" : "Reiniciar" }
    }

    private enum Place: Equatable {
        case side(CGFloat), bottom(CGFloat), over

        init(view: CGSize, canvas: CGSize) {
            let scale = min(view.width / max(1, canvas.width), view.height / max(1, canvas.height))
            let side = (view.width - canvas.width * scale) / 2
            let bottom = (view.height - canvas.height * scale) / 2
            if side >= 52 {
                self = .side(side)
            } else if bottom >= 52 {
                self = .bottom(bottom)
            } else {
                self = .over
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if session.showMenu {
                    // The game is on hold.
                    Color.black.opacity(0.5)
                        .onTapGesture { session.showMenu = false }
                        .accessibilityHidden(true)
                }
                dock(Place(view: proxy.size, canvas: session.scene.size))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.showMenu)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: showHandle)
        .accessibilityAction(.escape) { session.showMenu = false }
        .onAppear { leading = DieselControls.sensorsOnTheRight }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            Task { @MainActor in
                // The interface turns a moment after the device.
                try? await Task.sleep(nanoseconds: 400_000_000)
                leading = DieselControls.sensorsOnTheRight
            }
        }
        .confirmationDialog("Se perderá lo que no hayas guardado.",
                            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                            titleVisibility: .visible, presenting: confirmation) { choice in
            Button(choice.verb, role: .destructive) {
                if choice == .exit { session.exitGame() } else { session.restart() }
            }
            Button("Cancelar", role: .cancel) {}
        }
    }

    /// The controls keep away from the notch or the Dynamic Island.
    private static var sensorsOnTheRight: Bool {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.interfaceOrientation == .landscapeLeft
    }

    @ViewBuilder
    private func dock(_ place: Place) -> some View {
        let open = session.showMenu
        let edge: HorizontalAlignment = leading ? .leading : .trailing
        let corner = Alignment(horizontal: edge, vertical: .bottom)
        let middle = Alignment(horizontal: edge, vertical: .center)
        switch place {
        case .side(let width):
            VStack(spacing: 6) { controls(open: open) }
                .frame(width: width)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
        case .bottom(let height):
            HStack(spacing: 10) { controls(open: open) }
                .frame(height: height)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner)
        case .over:
            if open || session.needsAudioResume {
                VStack(spacing: 6) { controls(open: open) }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 6)
                    .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: middle)
            } else if showHandle {
                handle
            }
        }
    }

    private var handle: some View {
        Capsule()
            .fill(Color.white.opacity(0.6))
            .shadow(color: .black.opacity(0.6), radius: 3)
            .frame(width: 44, height: 5)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                showHandle = false
            }
    }

    @ViewBuilder
    private func controls(open: Bool) -> some View {
        if open {
            control("rectangle.portrait.and.arrow.right", "Salir del juego") { confirmation = .exit }
            control("arrow.counterclockwise", "Reiniciar") { confirmation = .restart }
            // Apart from the two that end the run.
            Color.clear.frame(width: 8, height: 8)
            Menu {
                Toggle(isOn: Binding(get: { session.showPerformance }, set: { session.showPerformance = $0; session.showMenu = false })) {
                    Label("Medidor", systemImage: "speedometer")
                }
                if let url = session.logURL {
                    ShareLink(item: url) { Label("Compartir registro", systemImage: "doc.text") }
                }
            } label: {
                icon("ellipsis", "Diagnóstico")
            }
            .onAppear { session.flushLog() }
            control("text.bubble", "Historial") { session.openHistory() }
        }
        // iOS cut the sound and only the player can bring it back: the crossed speaker stays in
        // sight, menu or not.
        if open || session.needsAudioResume {
            let silent = session.muted || session.needsAudioResume
            control(silent ? "speaker.slash.fill" : "speaker.wave.2.fill", silent ? "Activar sonido" : "Silenciar") {
                if session.needsAudioResume { session.resumeAudio() } else { session.muted.toggle() }
            }
        }
        control(open ? "xmark" : "line.3.horizontal", open ? "Cerrar menú" : "Menú", dim: !open) {
            if open { session.showMenu = false } else { session.openMenu() }
        }
        .keyboardShortcut(.cancelAction)
    }

    private func control(_ symbol: String, _ name: String, dim: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            HapticsManager.shared.buttonPress()
            action()
        } label: {
            icon(symbol, name, dim: dim)
        }
        .buttonStyle(GameButtonStyle())
    }

    private func icon(_ symbol: String, _ name: String, dim: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(.white.opacity(dim ? 0.5 : 0.95))
            .frame(width: 46, height: 46)
            .contentShape(Rectangle())
            .accessibilityLabel(name)
            .accessibilityShowsLargeContentViewer { Label(name, systemImage: symbol) }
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
            Color.black.opacity(0.5).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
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
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .foregroundStyle(button.primary ? Color.black : Color.white)
                                .background(button.primary ? Color.white : Shell.raised,
                                            in: RoundedRectangle(cornerRadius: Shell.corner, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(GameButtonStyle())
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(20)
            .frame(maxWidth: 440)
            .background(Shell.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(20)
        }
        .accessibilityAddTraits(.isModal)
    }
}
