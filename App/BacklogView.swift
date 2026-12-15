import KAGCore
import SwiftUI

/// Scrollable backlog with the newest line at the bottom.
struct BacklogView: View {
    let entries: [BacklogEntry]
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("Historial")
                        .font(.title3.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if let last = entries.last {
                        Button {
                            HapticsManager.shared.buttonPress()
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        } label: {
                            ViewThatFits(in: .horizontal) {
                                Label("Ir al final", systemImage: "arrow.down.to.line")
                                    .font(.subheadline.bold())
                                    .fixedSize()
                                    .padding(.horizontal, 12)
                                Image(systemName: "arrow.down.to.line")
                                    .font(.system(size: 17, weight: .semibold))
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .foregroundColor(GameTheme.accent)
                            .background(GameTheme.control, in: Capsule())
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Ir al final del historial")
                    }
                    Button {
                        HapticsManager.shared.buttonPress()
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .frame(width: 44, height: 44)
                            .background(GameTheme.control, in: Circle())
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Cerrar historial")
                }
                .buttonStyle(GameButtonStyle())
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(GameTheme.panel)
                if entries.isEmpty {
                    Text("Todavía no hay texto en el historial.")
                        .foregroundColor(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(entries) { entry in
                                VStack(alignment: .leading, spacing: 4) {
                                    if let speaker = entry.speaker, !speaker.isEmpty {
                                        Text(speaker)
                                            .font(.subheadline.bold())
                                            .foregroundColor(GameTheme.accent)
                                    }
                                    Text(entry.text)
                                        .font(.body)
                                        .lineSpacing(4)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityElement(children: .combine)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 14)
                                .overlay(alignment: .bottom) {
                                    if entry.id != entries.last?.id {
                                        Divider()
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .frame(maxWidth: 700)
                        .padding(.horizontal, 20)
                        .frame(maxWidth: .infinity)
                    }
                    .onAppear {
                        if let last = entries.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .foregroundColor(.white)
        .background(GameTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}
