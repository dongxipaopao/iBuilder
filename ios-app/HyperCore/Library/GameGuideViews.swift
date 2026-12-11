import SwiftUI
import PhotosUI
import UIKit

/// « Guide et carte »: the editor opened from the game page (notes, 1 to 5 images from Photos or Files, reorder, remove), and the read-only
/// viewer shared by the in-game menu and the exported player (`GameGuideViewer`). Storage and rules: `GameGuide` / `GameGuideLogic`.
struct GameGuideEditorSheet: View {
    let name: String
    let titleId: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var notes = ""
    @State private var images: [URL] = []
    @State private var loaded = false
    @State private var photos = false
    @State private var files = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var busy = false
    @State private var message: String?
    @State private var version = 0
    @FocusState private var notesFocused: Bool

    var body: some View {
        ZStack {
            Theme.sheet.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Notes").font(Theme.display(15, .bold)).foregroundStyle(Theme.text)
                        TextEditor(text: $notes)
                            .focused($notesFocused)
                            .font(Theme.body(14))
                            .foregroundStyle(Theme.text)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .frame(minHeight: 160)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line))
                            .accessibilityIdentifier("guide-notes")
                        Text("Un pense-bête affiché en jeu : objectifs, codes, astuces.").font(Theme.body(12)).foregroundStyle(Theme.muted)
                    }
                    imagesSection
                    if let message {
                        Text(message).font(Theme.body(12, .medium)).foregroundStyle(Theme.warn)
                    }
                }
                .padding(Theme.inset)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            GameGuide.compact(titleId)
            notes = GameGuide.notes(titleId)
            reloadImages()
        }
        .onDisappear { save() }
        .onChange(of: scenePhase) { _, p in if p != .active { save() } }
        .modifier(GuidePhotosPicker(isPresented: $photos, selection: $picked, maxCount: max(1, GameGuideLogic.room(count: images.count))))
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            busy = true
            Task {
                var failed = 0
                for it in items.prefix(GameGuideLogic.room(count: GameGuide.images(titleId).count)) {
                    if let data = try? await it.loadTransferable(type: Data.self), GameGuide.addImage(data: data, titleId: titleId) { continue }
                    failed += 1
                }
                picked = []
                busy = false
                if failed > 0 { message = String(localized: "Une image n'a pas pu être lue : elle n'a pas été ajoutée.") }
                reloadImages()
            }
        }
        .safeFileImporter(isPresented: $files, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            files = false
            guard case .success(let urls) = result else { return }
            busy = true
            DispatchQueue.global(qos: .userInitiated).async {
                var failed = 0
                for u in urls.prefix(GameGuideLogic.room(count: GameGuide.images(titleId).count)) where !GameGuide.addImage(fileURL: u, titleId: titleId) { failed += 1 }
                DispatchQueue.main.async {
                    busy = false
                    if failed > 0 { message = String(localized: "Une image n'a pas pu être lue : elle n'a pas été ajoutée.") }
                    reloadImages()
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Guide et carte").font(Theme.display(22, .bold)).foregroundStyle(Theme.text)
                Text(name).font(Theme.body(13)).foregroundStyle(Theme.muted).lineLimit(2)
            }
            Spacer()
            RoundIconButton(symbol: "xmark", size: 36, label: "Fermer") { save(); dismiss() }
        }
    }

    private var imagesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Images").font(Theme.display(15, .bold)).foregroundStyle(Theme.text)
                Text("\(images.count) / \(GameGuideLogic.maxImages)").font(Theme.body(12)).foregroundStyle(Theme.muted)
                Spacer()
                if busy { ProgressView() }
                Menu {
                    Button { notesFocused = false; photos = true } label: { Label("Photothèque…", systemImage: "photo.on.rectangle") }
                    Button { notesFocused = false; files = true } label: { Label("Fichiers…", systemImage: "folder") }
                } label: {
                    Label("Ajouter", systemImage: "plus")
                        .font(Theme.display(13, .bold))
                        .foregroundStyle(Theme.accent)
                }
                .disabled(!GameGuideLogic.canAddImage(count: images.count) || busy)
                .accessibilityIdentifier("guide-add-image")
            }
            if images.isEmpty {
                Text("Ajoute une carte ou une page de guide : elle s'affiche en jeu, zoomable.")
                    .font(Theme.body(13)).foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .shellStitched(radius: 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(images.enumerated()), id: \.element) { i, url in
                        if i > 0 { Hairline() }
                        imageRow(i, url)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line))
            }
        }
    }

    private func imageRow(_ i: Int, _ url: URL) -> some View {
        HStack(spacing: 12) {
            Group {
                if let img = GuideImageCache.image(at: url, maxPixels: 240) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Color.clear.overlay(Image(systemName: "photo").foregroundStyle(Theme.dim))
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text("Image \(i + 1)").font(Theme.body(14, .medium)).foregroundStyle(Theme.text)
            Spacer()
            rowButton("chevron.up", enabled: i > 0, label: "Monter") { move(i, i - 1) }
            rowButton("chevron.down", enabled: i < images.count - 1, label: "Descendre") { move(i, i + 1) }
            rowButton("trash", enabled: true, tint: Theme.error, label: "Retirer") {
                GameGuide.removeImage(at: i, titleId: titleId)
                reloadImages()
            }
        }
        .padding(10)
    }

    private func rowButton(_ symbol: String, enabled: Bool, tint: Color = Theme.text, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? tint : Theme.dim)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Theme.raised))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func move(_ from: Int, _ to: Int) {
        GameGuide.moveImage(from: from, to: to, titleId: titleId)
        reloadImages()
    }

    private func reloadImages() {
        GuideImageCache.removeAll()
        images = GameGuide.images(titleId)
    }

    private func save() {
        guard loaded else { return }
        GameGuide.saveNotes(notes, titleId: titleId)
    }
}

/// The guide, read only: notes then the images, one page each (swipe), images zoomable and pannable. Full screen, opaque to touches: the
/// layer under it (the game's touch pad, the player's tap gestures) never sees one. The close button is the only way out.
struct GameGuideViewer: View {
    let titleId: String
    let name: String
    let onClose: () -> Void
    @State private var notes = ""
    @State private var images: [URL] = []
    @State private var page = 0

    private var pageCount: Int { (notes.isEmpty ? 0 : 1) + images.count }

    var body: some View {
        ZStack {
            Color.black.opacity(0.94)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "map").foregroundStyle(Theme.accent)
                    Text("Guide").font(Theme.display(17, .bold)).foregroundStyle(.white)
                    Text(name).font(Theme.body(12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Fermer")
                    .accessibilityIdentifier("guide-close")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                if pageCount == 0 {
                    Spacer()
                    Text("Aucun guide pour ce jeu : ajoute des notes ou des images depuis sa page.")
                        .font(Theme.body(14)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center).padding(24)
                    Spacer()
                } else {
                    TabView(selection: $page) {
                        if !notes.isEmpty {
                            ScrollView {
                                Text(notes)
                                    .font(Theme.body(16))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: 640, alignment: .leading)
                                    .frame(maxWidth: .infinity)
                                    .padding(20)
                                    .tvSafeTextSelectionEnabled()
                            }
                            .tag(0)
                        }
                        ForEach(Array(images.enumerated()), id: \.element) { i, url in
                            ZoomableGuideImage(url: url).tag(i + (notes.isEmpty ? 0 : 1))
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: pageCount > 1 ? .always : .never))
                    .indexViewStyle(.page(backgroundDisplayMode: .always))
                }
            }
        }
        .onAppear {
            notes = GameGuide.notes(titleId)
            images = GameGuide.images(titleId)
        }
        .onDisappear { GuideImageCache.removeAll() }
        .accessibilityAddTraits(.isModal)
    }
}

/// One image in a UIScrollView: pinch to zoom, pan when zoomed, double tap to switch between fit and 2.5x. Decoded through an ImageIO thumbnail.
private struct ZoomableGuideImage: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> ZoomScroll {
        let v = ZoomScroll()
        v.load(url)
        return v
    }

    func updateUIView(_ v: ZoomScroll, context: Context) {}

    final class ZoomScroll: UIScrollView, UIScrollViewDelegate {
        private let imageView = UIImageView()
        private var lastSize = CGSize.zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            bouncesZoom = true
            contentInsetAdjustmentBehavior = .never
            backgroundColor = .clear
            imageView.contentMode = .scaleAspectFit
            addSubview(imageView)
            let dbl = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
            dbl.numberOfTapsRequired = 2
            addGestureRecognizer(dbl)
        }

        required init?(coder: NSCoder) { fatalError() }

        func load(_ url: URL) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let img = GuideImageCache.image(at: url, maxPixels: GameGuideLogic.maxPixels)
                DispatchQueue.main.async {
                    guard let self, let img else { return }
                    self.imageView.image = img
                    self.lastSize = .zero
                    self.setNeedsLayout()
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard imageView.image != nil, bounds.width > 0, bounds.height > 0 else { return }
            if lastSize != bounds.size {
                lastSize = bounds.size
                zoomScale = 1
                imageView.frame = bounds
                contentSize = bounds.size
                minimumZoomScale = 1
                maximumZoomScale = 4
            }
            centre()
        }

        private func centre() {
            var f = imageView.frame
            f.origin.x = f.width < bounds.width ? (bounds.width - f.width) / 2 : 0
            f.origin.y = f.height < bounds.height ? (bounds.height - f.height) / 2 : 0
            imageView.frame = f
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }

        @objc private func doubleTap(_ g: UITapGestureRecognizer) {
            if zoomScale > 1.01 {
                setZoomScale(1, animated: true)
            } else {
                let p = g.location(in: imageView)
                let s: CGFloat = min(2.5, maximumZoomScale)
                let w = bounds.width / s, h = bounds.height / s
                zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}

/// `.photosPicker` does not exist on tvOS (weak-imported to zero by the tvOS export, so
/// evaluating it crashes): on a TV the guide editor simply has no Photos picker.
private struct GuidePhotosPicker: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var selection: [PhotosPickerItem]
    let maxCount: Int
    func body(content: Content) -> some View {
        if DeviceCompat.isTV {
            content
        } else {
            content.photosPicker(isPresented: $isPresented, selection: $selection, maxSelectionCount: maxCount, matching: .images)
        }
    }
}
