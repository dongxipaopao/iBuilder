import SwiftUI

/// The iPad layout's frame (iBuilderRust patch 0081): the sidebar on the left in place of the capsule tab bar, the page beside
/// it, the game's page in a right INSPECTOR in place of the bottom sheet (`.inspector`: a trailing column in a regular width,
/// its `dismiss` closes it; the iPhone keeps `.sheet`).  Build and Settings use the room beside the sidebar.
struct PadShell: View {
    @Binding var tab: RootView.Tab
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf
    @ObservedObject private var prep = ShaderPrep.shared

    var body: some View {
        HStack(spacing: 0) {
            PadSidebar(tab: $tab)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .inspector(isPresented: Binding(get: { shelf.sheet != nil }, set: { if !$0 { shelf.sheet = nil } })) {
                    if let item = shelf.sheet {
                        GameSheet(item: item)
                            .id(item.id)
                            .environmentObject(library).environmentObject(chain).environmentObject(sources)
                            .environmentObject(queue).environmentObject(shelf)
                            .inspectorColumnWidth(min: 340, ideal: PadLayout.inspectorWidth, max: 440)
                            .accessibilityElement(children: .contain).accessibilityIdentifier("inspector")
                    }
                }
        }
        .environment(\.padLayout, true)
    }

    @ViewBuilder private var page: some View {
        ZStack {
            LibraryView()
                .opacity(tab == .library ? 1 : 0)
                .allowsHitTesting(tab == .library)
                .accessibilityHidden(tab != .library)
            BuildView()
                .opacity(tab == .build ? 1 : 0)
                .allowsHitTesting(tab == .build)
                .accessibilityHidden(tab != .build)
            SettingsHome(isActive: tab == .settings)
                .opacity(tab == .settings ? 1 : 0)
                .allowsHitTesting(tab == .settings)
                .accessibilityHidden(tab != .settings)
        }
    }
}

/// The sidebar (250 pt, `Theme.sheet`, a hairline edge): the mark, Bibliothèque / Build / Réglages (44 pt rows, the lit one an ink
/// capsule, with their counts), SOURCES (each opens Réglages › Sources), and a storage card at the bottom.
struct PadSidebar: View {
    @Binding var tab: RootView.Tab
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var chain: ChainRunner
    @EnvironmentObject private var sources: SourceStore
    @EnvironmentObject private var queue: BuildQueue
    @EnvironmentObject private var shelf: Shelf
    @ObservedObject private var prep = ShaderPrep.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            brand
            ForEach(RootView.Tab.allCases) { item in navRow(item) }
            if !sources.sources.isEmpty {
                SectionLabel(title: "Sources").padding(.top, 22).padding(.horizontal, 12).padding(.bottom, 4)
                ForEach(sources.sources) { source in sourceRow(source) }
            }
            Spacer(minLength: 12)
            storage
        }
        .padding(.horizontal, 16)
        .padding(.top, 28)
        .padding(.bottom, 20)
        .frame(width: PadLayout.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sheet.ignoresSafeArea())
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1).ignoresSafeArea() }
        .accessibilityElement(children: .contain).accessibilityIdentifier("sidebar")
    }

    private var brand: some View {
        HStack(spacing: 10) {
            Image(systemName: "hammer.fill").font(.system(size: 17, weight: .semibold)).foregroundStyle(.black)
                .frame(width: 34, height: 34).background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.accent))
                .accessibilityHidden(true)
            Text(verbatim: "iBuilderNX").font(Theme.display(20, .bold)).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
        }
        .padding(.bottom, 18).padding(.leading, 4)
    }

    private func navRow(_ item: RootView.Tab) -> some View {
        let on = tab == item
        let count = PadLayout.navCount(item, games: library.games.count + library.imports.count, queued: queue.queuedCount,
                                       building: chain.buildRunning && chain.currentContainer != nil)
        let showRing = item == .build && (chain.running || prep.current != nil)
        let ringFrac = chain.running ? chain.stageFraction : prep.live.fraction
        return Button {
            withAnimation(.snappy(duration: 0.18)) { tab = item }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Image(systemName: item.symbol).font(.system(size: 18, weight: .semibold)).frame(width: 24)
                    if showRing {
                        Circle()
                            .stroke(on ? Theme.onAccent.opacity(0.22) : Theme.accent.opacity(0.25), lineWidth: 2)
                            .frame(width: 26, height: 26)
                        Circle()
                            .trim(from: 0, to: max(0.05, min(1, ringFrac)))
                            .stroke(on ? Theme.onAccent : Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .frame(width: 26, height: 26)
                            .rotationEffect(.degrees(-90))
                    }
                }
                Text(item.title).font(Theme.body(15, .semibold))
                Spacer(minLength: 4)
                if !count.isEmpty {
                    Text(count).font(Theme.body(12, .medium)).foregroundStyle(on ? Color.black.opacity(0.6) : Theme.muted).lineLimit(1)
                }
            }
            .foregroundStyle(on ? Theme.onAccent : Theme.text)
            .padding(.horizontal, 12).frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? Theme.text : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(item.title)
        .accessibilityValue(count)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("tab-" + item.rawValue.lowercased())
    }

    private func sourceRow(_ s: GameSource) -> some View {
        let symbol = s.kind == .sftp ? "server.rack" : s.kind == .lan ? "network" : s.kind == .webdav ? "globe" : "icloud"
        return Button { shelf.requestedTab = "Sources" } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(Theme.accent).frame(width: 24)
                Text(s.name).font(Theme.body(14)).foregroundStyle(Color.white.opacity(0.8)).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(s.count)").font(Theme.body(12)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 12).frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(s.name), \(s.count) fichiers de jeu")
    }

    /// A bar of the space used on the device and what is free.
    private var storage: some View {
        let free = library.freeBytes
        let total = Self.totalBytes
        let used = total > 0 && free > 0 ? min(1, Double(total - free) / Double(total)) : 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Stockage").font(Theme.body(12, .semibold)).foregroundStyle(Theme.text)
                Spacer()
                Text(free > 0 ? "\(byteText(free)) libres" : "espace inconnu").font(Theme.body(12)).foregroundStyle(Theme.muted)
            }
            ProgressBar(value: used, height: 6)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line)))
        .accessibilityElement(children: .combine)
    }

    private static var totalBytes: Int64 {
        (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity).flatMap { $0 }.map(Int64.init) ?? 0
    }
}
