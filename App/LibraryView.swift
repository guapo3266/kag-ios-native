import SwiftUI

/// Neutral surfaces for the app's own screens: the colour comes from the games.
enum Shell {
    static let surface = Color(white: 0.11)
    static let raised = Color(white: 0.2)
    static let corner: CGFloat = 10
}

/// A shelf of covers, the last game played first, and a place at the end for one more.
struct LibraryView: View {
    @ObservedObject var library: PAKLibrary
    /// Asks for a file. `true` plays it where it is, without a copy in the app.
    let addGame: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var openingId: String? {
        if case .opening(let id) = library.phase { return id }
        return nil
    }

    private var empty: Bool { library.items.isEmpty && library.missing.isEmpty }

    private var busy: Bool {
        if case .library = library.phase { return false }
        return true
    }

    var body: some View {
        GeometryReader { proxy in
            let height = min(proxy.size.height * 0.64, 340)
            let cover = CGSize(width: height * 16 / 9, height: height)
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 20) {
                        if case .copying(let name) = library.phase {
                            tile(title: name, size: cover) {
                                ProgressView().tint(.white)
                            }
                            .id("copying")
                        }
                        ForEach(library.shelf) { item in
                            game(item, size: cover)
                        }
                        ForEach(library.missing, id: \.self) { name in
                            missing(name, size: cover)
                        }
                        if library.phase != .searching {
                            add(size: empty ? cover : CGSize(width: height * 0.56, height: height))
                        }
                    }
                    .padding(.horizontal, 24)
                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                }
                .onChange(of: library.phase) { phase in
                    if case .copying = phase { scroll.scrollTo("copying") }
                }
            }
            if case .library(let message?) = library.phase {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .frame(maxWidth: 560)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: library.phase)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: library.items)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: library.missing)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: library.covers)
        .task { await library.watchFolder() }
        .task(id: library.phase) { await library.introduceGames() }
    }

    private func game(_ item: PakItem, size: CGSize) -> some View {
        let title = library.title(of: item)
        let image = library.covers[item.id]
        return Button {
            HapticsManager.shared.buttonPress()
            library.open(item)
        } label: {
            // Without a cover yet, the title takes its place instead of repeating below.
            tile(title: image == nil ? nil : title, size: size) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .transition(.opacity)
                } else if library.introduced.contains(item.id) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.leading)
                        .lineLimit(4)
                        .minimumScaleFactor(0.7)
                        .padding(20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
                if openingId == item.id {
                    Color.black.opacity(0.4)
                    ProgressView().tint(.white)
                }
            }
        }
        .buttonStyle(GameButtonStyle())
        .allowsHitTesting(!busy)
        .opacity(openingId == nil || openingId == item.id ? 1 : 0.25)
        .accessibilityLabel(title)
        .contextMenu {
            if let name = item.linkName { unlinkButton(name) }
        }
    }

    /// A linked game whose file is not there now: it keeps its place, and a tap looks for the file
    /// again or asks for it.
    private func missing(_ name: String, size: CGSize) -> some View {
        let title = library.title(ofMissing: name)
        return Button {
            HapticsManager.shared.buttonPress()
            if !library.openMissing(name) { addGame(true) }
        } label: {
            tile(title: title, size: size) {
                if let image = library.covers[PAKLibrary.linkId(name)] {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .saturation(0)
                        .opacity(0.35)
                }
                Image(systemName: "questionmark.folder")
                    .font(.system(size: 34, weight: .light))
            }
        }
        .buttonStyle(GameButtonStyle())
        .allowsHitTesting(!busy)
        .opacity(openingId == nil ? 1 : 0.25)
        .accessibilityLabel("\(title), archivo no encontrado")
        .contextMenu { unlinkButton(name) }
    }

    private func unlinkButton(_ name: String) -> some View {
        Button(role: .destructive) {
            library.unlink(name)
        } label: {
            Label("Quitar", systemImage: "trash")
        }
    }

    private func add(size: CGSize) -> some View {
        Menu {
            Button { addGame(false) } label: { Label("Copiar a la app", systemImage: "square.and.arrow.down") }
            Button { addGame(true) } label: { Label("Usar sin copiar", systemImage: "link") }
            if let folder = PAKLibrary.folderInFiles {
                Button { UIApplication.shared.open(folder) } label: { Label("Abrir carpeta", systemImage: "folder") }
            }
        } label: {
            tile(title: empty ? ".pak" : nil, size: size) {
                Image(systemName: "plus")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .disabled(busy)
        .opacity(openingId == nil ? 1 : 0.25)
        .accessibilityLabel("Añadir juego")
    }

    private func tile<Content: View>(title: String?, size: CGSize, @ViewBuilder content: () -> Content) -> some View {
        ZStack { content() }
            .frame(width: size.width, height: size.height)
            .background(Shell.surface)
            .clipShape(RoundedRectangle(cornerRadius: Shell.corner, style: .continuous))
            // The title hangs below without taking part in the layout: the covers stay in the
            // middle of the screen. It is moved by the height of the cover: on a device, an
            // alignment guide had no effect here.
            .overlay(alignment: .topLeading) {
                if let title {
                    ViewThatFits(in: .horizontal) {
                        Text(title).lineLimit(1)
                        Text(LibraryView.short(title)).lineLimit(1)
                    }
                    .font(.headline)
                    .frame(width: size.width, alignment: .leading)
                    .offset(y: size.height + 10)
                }
            }
            .foregroundStyle(.white)
            .contentShape(Rectangle())
    }

    /// The name alone, for a title that does not fit: without the version or the credits that
    /// follow it in a window title.
    private static func short(_ title: String) -> String {
        var name = title
        for mark in [" (", " [", " - ", " – ", " | "] {
            if let cut = name.range(of: mark), cut.lowerBound > name.startIndex {
                name = String(name[..<cut.lowerBound])
            }
        }
        return name
    }
}
