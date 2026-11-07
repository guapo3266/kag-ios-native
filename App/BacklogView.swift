import KAGCore
import SwiftUI

/// Scrollable backlog (`maxBackLogNum` entries, speaker name + body), newest at the bottom.
struct BacklogView: View {
    let entries: [BacklogEntry]
    let onClose: () -> Void

    var body: some View {
        NavigationView {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if entries.isEmpty {
                            Text("Todavía no hay texto en el historial.")
                                .foregroundColor(.secondary)
                                .padding(.top, 40)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                if let speaker = entry.speaker, !speaker.isEmpty {
                                    Text(speaker)
                                        .font(.subheadline.bold())
                                        .foregroundColor(.accentColor)
                                }
                                Text(entry.text)
                                    .font(.body)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(entry.id)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                }
                .onAppear {
                    if let last = entries.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .navigationTitle("Historial")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") {
                        HapticsManager.shared.buttonPress()
                        onClose()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
