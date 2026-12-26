import SwiftUI

enum LibraryFilter {
    case all, favorites, recent

    var title: String {
        switch self {
        case .all: "All Games"
        case .favorites: "Favorites"
        case .recent: "Recently Played"
        }
    }

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2.fill"
        case .favorites: "star.fill"
        case .recent: "clock.fill"
        }
    }

    var tint: Color {
        switch self {
        case .all: Color(red: 0.74, green: 0.3, blue: 0.68)
        case .favorites: .orange
        case .recent: .blue
        }
    }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case name, lastPlayed, playtime, added
    var id: Self { self }

    var title: String {
        switch self {
        case .name: "Name"
        case .lastPlayed: "Recently Played"
        case .playtime: "Most Played"
        case .added: "Date Added"
        }
    }

    func sorted(_ games: [Game]) -> [Game] {
        games.sorted { a, b in
            switch self {
            case .lastPlayed where a.lastPlayedAt != b.lastPlayedAt: (a.lastPlayedAt ?? .distantPast) > (b.lastPlayedAt ?? .distantPast)
            case .playtime where a.totalPlaytime != b.totalPlaytime: a.totalPlaytime > b.totalPlaytime
            case .added where a.addedAt != b.addedAt: a.addedAt > b.addedAt
            default: a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }
}

/// Which of the library's games All Games lists.
enum LibraryScope: String, CaseIterable, Identifiable {
    case installed, steam, other, attention, hidden
    var id: Self { self }

    var title: String {
        switch self {
        case .installed: "All Installed"
        case .steam: "Steam Games"
        case .other: "Not from Steam"
        case .attention: "Needs Attention"
        case .hidden: "Hidden"
        }
    }
}

enum LibraryLayout: String { case grid, list }

extension GameLibrary {
    func games(in scope: LibraryScope) -> [Game] {
        switch scope {
        case .installed: shownGames
        case .steam: shownGames.filter(\.isSteamGame)
        case .other: shownGames.filter { !$0.isSteamGame }
        case .attention: shownGames.filter { attention($0) != nil }
        case .hidden: games.filter { $0.libraryStatus == .hidden }
        }
    }

    /// What keeps a game from playing, or went wrong last time.
    func attention(_ game: Game) -> String? {
        guard let executable = game.executableURL else { return "Needs an executable" }
        if !executable.exists { return "Its executable is missing" }
        if engines.engine(named: (launcher(of: game) ?? game).engineName) == nil { return "Its Wine engine isn't installed" }
        if game.lastSession?.isQuickCrash == true { return "Quit right after starting" }
        return nil
    }
}

/// Recently played games grouped by day, with Finder's Recents headings.
struct RecentSection {
    let title: String
    var games: [Game]
    let offset: Int

    static func group(_ games: [Game], now: Date = Date(), calendar: Calendar = .current) -> [RecentSection] {
        var sections: [RecentSection] = []
        for (index, game) in games.enumerated() {
            let title = heading(for: game.lastPlayedAt ?? .distantPast, now: now, calendar: calendar)
            if sections.last?.title == title {
                sections[sections.count - 1].games.append(game)
            } else {
                sections.append(RecentSection(title: title, games: [game], offset: index))
            }
        }
        return sections
    }

    static func heading(for date: Date, now: Date, calendar: Calendar) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        if days <= 0 { return "Today" }
        if days == 1 { return "Yesterday" }
        // "Previous 7 Days" counts the seven days before today, as Finder does.
        if days <= 7 { return "Previous 7 Days" }
        if days <= 30 { return "Previous 30 Days" }
        return "Earlier"
    }
}

struct LibraryGridView: View {
    @Environment(GameLibrary.self) private var library
    @Environment(EngineManager.self) private var engines
    @Environment(RuntimeManager.self) private var runtime
    @Environment(AppNavigation.self) private var navigation

    let filter: LibraryFilter
    @AppStorage("librarySort") private var sort = LibrarySort.name
    @AppStorage("libraryLayout") private var layout = LibraryLayout.grid
    /// The game the arrow keys are on.
    @State private var highlighted: UUID?
    @State private var width: CGFloat = 0
    @FocusState private var isFocused: Bool

    private static let cardWidth: CGFloat = 168
    private static let cardSpacing: CGFloat = 24

    private var games: [Game] {
        var result = filter == .all ? library.games(in: navigation.scope) : library.shownGames
        switch filter {
        case .all: result = sort.sorted(result)
        case .favorites: result = sort.sorted(result.filter(\.isFavorite))
        case .recent:
            result = result.filter { $0.lastPlayedAt != nil }
                .sorted { ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast) }
        }
        let query = navigation.searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { result = result.filter { $0.name.localizedCaseInsensitiveContains(query) } }
        return result
    }

    /// The game shown in the "Continue playing" banner: whatever is running, else the most recently played.
    private var featured: Game? {
        guard filter == .all, navigation.scope == .installed, navigation.searchText.isEmpty, library.shownGames.count > 1 else { return nil }
        if let running = library.games.first(where: { library.state(of: $0.id).isRunning }) { return running }
        return library.shownGames.filter { $0.lastPlayedAt != nil && !$0.executablePath.isEmpty }
            .max { ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast) }
    }

    private var needsSetup: Bool {
        runtime.current == nil || engines.installed.isEmpty || !runtime.isRosettaInstalled
    }

    /// The games as they're laid out, for moving through them with the arrow keys.
    private var rows: [[UUID]] {
        let sections = filter == .recent ? RecentSection.group(games).map { $0.games.map(\.id) } : [games.map(\.id)]
        return GridNavigation.rows(sections, columns: layout == .list ? 1
            : GridNavigation.columns(width: width, minimum: Self.cardWidth, spacing: Self.cardSpacing))
    }

    private func move(_ direction: MoveCommandDirection, _ proxy: ScrollViewProxy) {
        highlighted = GridNavigation.move(from: highlighted, direction, in: rows)
        if let highlighted { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(highlighted) } }
    }

    private func keyPress(_ press: KeyPress, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        switch press.key {
        case .leftArrow: move(.left, proxy)
        case .rightArrow: move(.right, proxy)
        case .upArrow: move(.up, proxy)
        case .downArrow: move(.down, proxy)
        case .return:
            guard let highlighted else { return .ignored }
            navigation.selection = .game(highlighted)
        case .space:
            guard let highlighted, library.state(of: highlighted) == .idle else { return .ignored }
            library.play(highlighted)
        default: return .ignored
        }
        return .handled
    }

    var body: some View {
        ScrollViewReader { proxy in
            page
                // `.edit` takes focus from Tab and clicks even when macOS's keyboard navigation is off.
                .focusable(interactions: .edit)
                .focusEffectDisabled()
                .focused($isFocused)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return, .space], phases: [.down, .repeat]) { keyPress($0, proxy) }
                .onChange(of: isFocused) { _, focused in
                    if focused, highlighted == nil { highlighted = rows.first?.first }
                }
        }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                ForEach(filter == .all ? library.updateNotices : []) { UpdateBanner(notice: $0) }

                if needsSetup {
                    SetupView()
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let featured {
                    FeaturedGameBanner(game: featured)
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                }

                if games.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, minHeight: needsSetup ? 220 : 420)
                } else if filter == .recent {
                    ForEach(RecentSection.group(games), id: \.title) { section in
                        VStack(alignment: .leading, spacing: 14) {
                            Text(section.title)
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                            grid(section.games, startIndex: section.offset)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        if featured != nil {
                            Text("Library")
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                        }
                        grid(games)
                    }
                }
            }
            .background { GeometryReader { proxy in Color.clear.onChange(of: proxy.size.width, initial: true) { width = proxy.size.width } } }
            // 20pt matches the navigation title's inset, so the content lines up under it.
            .padding(20)
            .animation(.smooth(duration: 0.35), value: needsSetup)
            .animation(.smooth(duration: 0.35), value: featured?.id)
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: games.map(\.id))
        }
        .navigationTitle(filter.title)
        .navigationSubtitle([filter == .all && navigation.scope != .installed ? navigation.scope.title : nil,
                             games.isEmpty ? nil : "\(games.count) game\(games.count == 1 ? "" : "s")"].compactMap { $0 }.joined(separator: " · "))
        .toolbar {
            ToolbarItem {
                Picker("Layout", selection: $layout) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(LibraryLayout.grid)
                    Label("List", systemImage: "list.bullet").tag(LibraryLayout.list)
                }
                .pickerStyle(.segmented)
                .help("Show games as a grid or a list")
            }
            if filter == .all {
                ToolbarItem {
                    @Bindable var navigation = navigation
                    Menu {
                        Picker("Show", selection: $navigation.scope) {
                            ForEach(LibraryScope.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Filter", systemImage: navigation.scope == .installed ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .help("Showing \(navigation.scope.title.lowercased())")
                }
            }
            if filter != .recent {
                ToolbarItem {
                    Menu {
                        Picker("Sort By", selection: $sort) {
                            ForEach(LibrarySort.allCases) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Sort By", systemImage: "arrow.up.arrow.down")
                    }
                    .help("Sort by \(sort.title.lowercased())")
                }
            }
        }
    }

    @ViewBuilder
    private func grid(_ games: [Game], startIndex: Int = 0) -> some View {
        if layout == .list {
            LazyVStack(spacing: 2) {
                ForEach(games) { game in
                    GameRow(game: game, isHighlighted: isFocused && highlighted == game.id).id(game.id)
                }
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cardWidth, maximum: 210), spacing: Self.cardSpacing)], spacing: 28) {
                ForEach(Array(games.enumerated()), id: \.element.id) { index, game in
                    GameCard(game: game, showsPlaytime: filter != .recent && sort == .playtime, isHighlighted: isFocused && highlighted == game.id)
                        .staggeredAppear(startIndex + index, id: game.id)
                        .id(game.id)
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch filter {
        case .all where navigation.searchText.isEmpty && navigation.scope != .installed:
            ContentUnavailableView {
                Label(navigation.scope == .attention ? "Nothing Needs Attention" : "No Games Here", systemImage: navigation.scope == .attention ? "checkmark.circle" : "line.3.horizontal.decrease.circle")
            } description: {
                Text("The library is showing \(navigation.scope.title.lowercased()).")
            } actions: {
                Button("Show All Installed") { navigation.scope = .installed }
            }
        case .all where navigation.searchText.isEmpty:
            ContentUnavailableView {
                Label {
                    Text("No Games Yet")
                } icon: {
                    BreathingSymbol(name: "gamecontroller.fill")
                }
            } description: {
                Text("Add a game you've already installed, run a setup file into a fresh prefix, or bring over a Sikarugir wrapper. You can also drop an .exe anywhere in this window.")
            } actions: {
                Button("Add Installed Game…") { navigation.addGameMode = .existing }
                    .buttonStyle(.borderedProminent)
                Button("Install from Setup File…") { navigation.addGameMode = .installer }
                Button("Import Sikarugir Wrapper…") { navigation.importWrapper(into: library) }
                    .buttonStyle(.link)
            }
        case .favorites:
            ContentUnavailableView {
                Label { Text("No Favorites") } icon: { SymbolTile(symbol: filter.symbol, tint: filter.tint, size: 64) }
            } description: {
                Text("Right-click a game and choose Add to Favorites.")
            }
        case .recent:
            ContentUnavailableView {
                Label { Text("Nothing Played Yet") } icon: { SymbolTile(symbol: filter.symbol, tint: filter.tint, size: 64) }
            } description: {
                Text("Games you launch show up here.")
            }
        default:
            ContentUnavailableView.search(text: navigation.searchText)
        }
    }
}

struct BreathingSymbol: View {
    let name: String

    var body: some View {
        if #available(macOS 15.0, *) {
            Image(systemName: name).symbolEffect(.breathe)
        } else {
            Image(systemName: name).symbolEffect(.pulse)
        }
    }
}

// MARK: - Featured banner

struct FeaturedGameBanner: View {
    @Environment(GameLibrary.self) private var library
    @Environment(AppNavigation.self) private var navigation
    let game: Game
    @State private var hovering = false

    var body: some View {
        let state = library.state(of: game.id)
        let icon = library.icons[game.id]
        let palette = library.palettes[game.id]

        HStack(spacing: 26) {
            GameIconView(icon: icon, size: 112)
                .shadow(color: (palette?.glow ?? .black).opacity(0.6), radius: 22, y: 8)
                .scaleEffect(hovering ? 1.05 : 1)
                .rotationEffect(.degrees(hovering ? -2 : 0))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    if state.isRunning { PixelInvader(pixel: 1, color: .white) }
                    Text(state.isRunning ? "NOW PLAYING" : "CONTINUE PLAYING")
                        .font(.system(.caption, design: .monospaced).weight(.heavy))
                        .tracking(1.2)
                        .foregroundStyle(.white.opacity(0.75))
                }
                Text(game.name)
                    .font(.system(size: 34, weight: .heavy))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                HStack(spacing: 14) {
                    Label(state.isRunning && game.totalPlaytime == 0 ? "First session" : Format.playtime(game.totalPlaytime), systemImage: "clock")
                    Label(state.isRunning ? "Running" : Format.relative(game.lastPlayedAt), systemImage: state.isRunning ? "dot.radiowaves.left.and.right" : "calendar")
                }
                .font(.callout)
                .foregroundStyle(.white.opacity(0.8))

                PlayControl(game: game, tint: .white, foreground: .black.opacity(0.85))
                    .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(30)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .leading)
        .background {
            ArtworkBackground(backdrop: library.backdrops[game.id], palette: palette)
                .scaleEffect(hovering ? 1.06 : 1)
        }
        .overlay {
            if state.isRunning { RunningGlow(cornerRadius: 24, lineWidth: 2.5) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.14)))
        .shadow(color: (palette?.primary ?? .black).opacity(0.35), radius: 24, y: 12)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onHover { h in withAnimation(.smooth(duration: 0.5)) { hovering = h } }
        .onTapGesture { navigation.selection = .game(game.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(game.name)
        .accessibilityAction(named: "Show \(game.name)") { navigation.selection = .game(game.id) }
        .contextMenu { GameContextMenu(game: game) }
    }
}

/// Play / Stop / progress control shared by the banner and the game page.
struct PlayControl: View {
    @Environment(GameLibrary.self) private var library
    let game: Game
    var tint: Color = .accentColor
    var foreground: Color = .white
    @State private var bounce = 0

    var body: some View {
        let state = library.state(of: game.id)
        HStack(spacing: 12) {
            switch state {
            case .idle:
                Button {
                    bounce += 1
                    library.play(game.id)
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .symbolEffect(.bounce, value: bounce)
                        .foregroundStyle(foreground)
                }
                .buttonStyle(PlayButtonStyle(tint: tint))
                .disabled(game.executablePath.isEmpty)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            case .preparing(let message):
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(message)
                }
                .font(.callout.weight(.medium))
                .padding(.horizontal, 16)
                .frame(height: 38)
                .background(.thinMaterial, in: Capsule())
                .transition(.scale(scale: 0.9).combined(with: .opacity))
                pill("Cancel") { library.stop(game.id) }
                if library.waitingForSteam.contains(game.id) {
                    pill("Open Steam") { library.showSteamWindow(for: game.id) }
                        .help("Show Steam's window, in case it's asking you to sign in")
                }
            case .running(let since):
                Button { library.stop(game.id) } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(PlayButtonStyle(tint: .red))
                .transition(.scale(scale: 0.9).combined(with: .opacity))
                HStack(spacing: 7) {
                    PixelInvader(pixel: 1)
                    Text(since, style: .timer).monospacedDigit()
                }
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(.thinMaterial, in: Capsule())
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.75), value: state)
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 16)
                .frame(height: 38)
                .background(.thinMaterial, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Card

struct GameCard: View {
    @Environment(GameLibrary.self) private var library
    @Environment(AppNavigation.self) private var navigation
    let game: Game
    var showsPlaytime = false
    var isHighlighted = false
    @State private var isHovering = false
    @State private var isDropTargeted = false
    @State private var playBounce = 0

    var body: some View {
        let state = library.state(of: game.id)
        let icon = library.icons[game.id]
        let palette = library.palettes[game.id]

        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                ArtworkBackground(backdrop: library.backdrops[game.id], palette: palette)
                if let cover = library.covers[game.id] {
                    // Whole, since titles sit at the edges of box art.
                    Color.clear.overlay {
                        Image(nsImage: cover)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.15)))
                    }
                    .padding(12)
                    .shadow(color: .black.opacity(0.45), radius: isHovering ? 16 : 9, y: isHovering ? 10 : 4)
                    .scaleEffect(isHovering ? 1.03 : 1)
                } else {
                    GameIconView(icon: icon, size: 88)
                        .shadow(color: .black.opacity(0.4), radius: isHovering ? 16 : 9, y: isHovering ? 10 : 4)
                        .scaleEffect(isHovering ? 1.08 : 1)
                        .offset(y: isHovering && state == .idle ? -6 : 0)
                }

                if isHovering || state.isBusy {
                    LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
                        .transition(.opacity)
                    VStack {
                        Spacer()
                        playOverlay(state)
                            .padding(.bottom, 14)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.white.opacity(isHovering ? 0.3 : 0.12), lineWidth: 1)
            }
            .overlay {
                if state.isRunning { RunningGlow() }
            }
            .overlay {
                if isHighlighted || isDropTargeted { RoundedRectangle(cornerRadius: 21, style: .continuous).inset(by: -4).strokeBorder(Color.accentColor, lineWidth: 3) }
            }
            .overlay(alignment: .topLeading) {
                if game.isSteamGame {
                    Label("Steam", systemImage: "cloud.fill")
                        .font(.caption2.weight(.bold))
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if game.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.yellow)
                        .padding(6)
                        .background(.ultraThinMaterial, in: Circle())
                        .padding(8)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .tiltOnHover()
            .shadow(color: (palette?.primary ?? .black).opacity(isHovering ? 0.45 : 0.18), radius: isHovering ? 20 : 8, y: isHovering ? 12 : 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(game.name)
                    .font(.headline)
                    .lineLimit(1)
                Group {
                    switch state {
                    case .running:
                        HStack(spacing: 5) {
                            PixelInvader(pixel: 1)
                            Text("Playing now").foregroundStyle(.green)
                        }
                    case .preparing(let message): Text(message)
                    case .idle where game.executablePath.isEmpty: Text("Needs an executable")
                    case .idle: Text(showsPlaytime ? Format.playtime(game.totalPlaytime) : Format.relative(game.lastPlayedAt))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .contentTransition(.opacity)
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .onHover { hovering in withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { isHovering = hovering } }
        // Waiting to see whether a click becomes a double click would delay every click.
        .onTapGesture { navigation.selection = .game(game.id) }
        .gameAccessibility(game, state: state)
        .contextMenu { GameContextMenu(game: game) }
        .onDrop(of: [.image], isTargeted: $isDropTargeted) { providers in
            // Finder offers pictures as data too. Anything else, such as an .exe, is for the window.
            _ = providers.first?.loadDataRepresentation(for: .image) { data, _ in
                guard let data else { return }
                Task { @MainActor in library.setCover(data, for: game.id) }
            }
            return true
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: state)
        .animation(.spring(response: 0.35, dampingFraction: 0.6), value: game.isFavorite)
        .help(game.name)
    }

    @ViewBuilder
    private func playOverlay(_ state: RunState) -> some View {
        switch state {
        case .idle:
            Button {
                playBounce += 1
                library.play(game.id)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .symbolEffect(.bounce, value: playBounce)
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 30)
            }
            .buttonStyle(.plain)
            .background(.white, in: Capsule())
            .foregroundStyle(.black)
            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            .disabled(game.executablePath.isEmpty)
        case .preparing:
            Button { library.stop(game.id) } label: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Cancel").font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 14)
                .frame(height: 30)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .background(.ultraThinMaterial, in: Capsule())
            .help("Cancel")
        case .running:
            Button { library.stop(game.id) } label: {
                Label("Stop", systemImage: "stop.fill")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 30)
            }
            .buttonStyle(.plain)
            .background(.ultraThinMaterial, in: Capsule())
            .help("Stop")
        }
    }
}

// MARK: - Row

/// A game in the library's compact list.
struct GameRow: View {
    @Environment(GameLibrary.self) private var library
    @Environment(AppNavigation.self) private var navigation
    let game: Game
    var isHighlighted = false
    @State private var isHovering = false

    var body: some View {
        let state = library.state(of: game.id)
        HStack(spacing: 12) {
            GameIconView(icon: library.icons[game.id], size: 28)
            HStack(spacing: 6) {
                Text(game.name).lineLimit(1)
                if game.isFavorite { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow) }
                if game.isSteamGame { Image(systemName: "cloud.fill").font(.caption2).foregroundStyle(.secondary).help("Steam") }
            }
            Spacer(minLength: 12)
            Group {
                switch state {
                case .running: Text("Playing now").foregroundStyle(.green)
                case .preparing(let message): Text(message)
                case .idle: Text(game.executablePath.isEmpty ? "Needs an executable" : Format.relative(game.lastPlayedAt))
                }
            }
            .lineLimit(1)
            .frame(width: 150, alignment: .trailing)
            Text(game.totalPlaytime > 0 ? Format.playtime(game.totalPlaytime) : "—")
                .monospacedDigit()
                .frame(width: 110, alignment: .trailing)
            Button { state.isBusy ? library.stop(game.id) : library.play(game.id) } label: {
                Image(systemName: state.isRunning ? "stop.fill" : state.isBusy ? "xmark" : "play.fill")
                    .frame(width: 26, height: 26)
                    .background(.quaternary, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(game.executablePath.isEmpty)
            .opacity(isHovering || isHighlighted || state.isBusy ? 1 : 0)
            .help(state.isRunning ? "Stop" : state.isBusy ? "Cancel" : "Play")
        }
        .font(.callout)
        .foregroundStyle(.primary, .secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background((isHovering ? Color.primary.opacity(0.06) : .clear), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay { if isHighlighted { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2) } }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture { navigation.selection = .game(game.id) }
        .gameAccessibility(game, state: state)
        .contextMenu { GameContextMenu(game: game) }
    }
}

private struct GameAccessibility: ViewModifier {
    @Environment(GameLibrary.self) private var library
    @Environment(AppNavigation.self) private var navigation
    let game: Game
    let state: RunState

    func body(content: Content) -> some View {
        let play = state.isRunning ? "Stop" : state.isBusy ? "Cancel" : "Play"
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(game.name)
            .accessibilityValue(value)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { navigation.selection = .game(game.id) }
            .accessibilityAction(named: play) { state.isBusy ? library.stop(game.id) : library.play(game.id) }
    }

    private var value: String {
        let status = switch state {
        case .running: "Playing now"
        case .preparing(let message): message
        case .idle: game.executablePath.isEmpty ? "Needs an executable" : Format.relative(game.lastPlayedAt)
        }
        return [status, game.isFavorite ? "Favorite" : nil, game.isSteamGame ? "Steam" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

private extension View {
    /// Reads a game as one button that opens it, with Play or Stop as an extra action.
    func gameAccessibility(_ game: Game, state: RunState) -> some View { modifier(GameAccessibility(game: game, state: state)) }
}
