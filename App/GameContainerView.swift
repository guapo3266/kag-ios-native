import AVFoundation
import Combine
import KAGCore
import SpriteKit
import SwiftUI

/// Hosts the SpriteKit stage (`SKView`, Metal backed) with gesture recognisers attached.
struct StageView: UIViewRepresentable {
    let session: GameSession

    func makeUIView(context: Context) -> SKView {
        let view = SKView(frame: .zero)
        view.ignoresSiblingOrder = false
        view.preferredFramesPerSecond = 60
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .black
        view.allowsTransparency = false
        view.shouldCullNonVisibleNodes = true
        view.presentScene(session.scene)
        session.attach(view: view)
        return view
    }

    func updateUIView(_ uiView: SKView, context: Context) {}
}

/// Full-screen `[movie]` overlay (tap to skip when `skip=true`).
struct VideoOverlayView: UIViewRepresentable {
    let presentation: MoviePresentation

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }

    final class Coordinator: NSObject {
        let presentation: MoviePresentation
        private var observer: NSObjectProtocol?
        private var finished = false

        init(presentation: MoviePresentation) {
            self.presentation = presentation
            super.init()
            observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                              object: presentation.player.currentItem, queue: .main) { [weak self] _ in
                self?.finish()
            }
        }

        func finish() {
            guard !finished else { return }
            finished = true
            presentation.player.pause()
            if let observer = observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            let completion = presentation.completion
            DispatchQueue.main.async {
                completion()
            }
        }

        @objc func tapped() {
            if presentation.skippable {
                finish()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(presentation: presentation)
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.backgroundColor = .black
        view.playerLayer?.player = presentation.player
        view.playerLayer?.videoGravity = .resizeAspect
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        view.addGestureRecognizer(tap)
        presentation.player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {}
}

struct GameContainerView: View {
    @ObservedObject var session: GameSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Prefer the letterbox margin, leaving game choices and text unobstructed.
    private var menuControl: some View {
        GeometryReader { proxy in
            let canvas = session.scene.size
            let margin = (proxy.size.width - proxy.size.height * canvas.width / max(1, canvas.height)) / 2
            Button {
                HapticsManager.shared.buttonPress()
                session.showMenu = true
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
            .padding(.trailing, margin >= 44 ? (margin - 44) / 2 : 8)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            StageView(session: session)
                .ignoresSafeArea(.keyboard)
                .allowsHitTesting(!session.isOverlayPresented)

            if session.showsMenuButton && !session.isOverlayPresented {
                menuControl
            }

            if session.showPerformance {
                PerformanceOverlayView(session: session)
            }

            if session.isAuto || session.isSkipping {
                VStack {
                    HStack {
                        Spacer()
                        Label(session.isSkipping ? "SALTAR" : "AUTO",
                              systemImage: session.isSkipping ? "forward.fill" : "play.fill")
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(GameTheme.panel.opacity(0.94), in: Capsule())
                            .foregroundColor(GameTheme.accent)
                            .padding(12)
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            if let hint = session.buttonHint, !session.isOverlayPresented {
                Text(hint.text)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(GameTheme.panel.opacity(0.96), in: RoundedRectangle(cornerRadius: 14))
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: hint.above ? .top : .bottom)
                    .allowsHitTesting(false)
            }

            if let movie = session.movie {
                VideoOverlayView(presentation: movie)
                    .ignoresSafeArea()
                    .id(movie.id)
            }

            if session.showMenu {
                GameMenuView(session: session)
                    .transition(.opacity)
            }

            if let dialog = session.dialog {
                DialogOverlayView(presentation: dialog, assets: session.assets,
                                  onConfirm: { session.resolveDialog(confirmed: true) },
                                  onCancel: { session.resolveDialog(confirmed: false) })
                    .transition(.opacity)
            }

            if let edit = session.editing {
                EditInputAccessoryView(edit: edit.edit,
                                       onCommit: { session.commitEdit($0) },
                                       onCancel: { session.cancelEdit() })
                    .id(edit.id)
            }

            if let toast = session.toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.callout)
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
        .sheet(isPresented: $session.showBacklog) {
            BacklogView(entries: session.backlogEntries) {
                session.showBacklog = false
            }
        }
        .fullScreenCover(item: $session.saveLoadMode) { mode in
            SaveLoadView(session: session, mode: mode) {
                session.saveLoadMode = nil
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            session.start()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            session.flush()
        }
    }
}
