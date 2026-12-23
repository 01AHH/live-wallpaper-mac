import SwiftUI
import AppKit
import Combine

/// A short-lived announcement the island springs open to show.
struct IslandEvent: Equatable {
    let icon: String
    let title: String
    var subtitle: String?
    /// Artwork shown on the right (album art); the wallpaper poster otherwise.
    var image: NSImage?
    var duration: Double = 3
    let id = UUID()

    static func == (a: IslandEvent, b: IslandEvent) -> Bool { a.id == b.id }
}

/// State behind the Dynamic Island. It shows, in priority order: an AI or
/// other tool activity that's running or needs attention, the music that's
/// playing, then the wallpaper. Events open it briefly; hovering expands it
/// into a stack of live cards; otherwise it rests at the top of the screen —
/// around the notch, or as a small pill on a monitor without one (hidden
/// there when nothing is live).
@MainActor
final class IslandModel: ObservableObject {
    enum Mode { case resting, event, expanded }

    /// What the resting pill is about.
    enum Focus: Equatable { case activity(LiveActivity), music, wallpaper }

    @Published private(set) var mode: Mode = .resting
    @Published private(set) var event: IslandEvent?
    @Published var poster: NSImage?
    @Published var pauseReason: WallpaperController.PauseReason?
    @Published var geometry: IslandGeometry

    let settings: AppSettings
    let activities: ActivityCenter
    var onTogglePause: () -> Void = {}
    var onShuffle: () -> Void = {}
    var onOpenControls: () -> Void = {}

    private var dismissTask: Task<Void, Never>?
    private var forward: AnyCancellable?
    private var spotifyChanges: AnyCancellable?

    init(settings: AppSettings, activities: ActivityCenter, geometry: IslandGeometry) {
        self.settings = settings
        self.activities = activities
        self.geometry = geometry
        // Re-render (and resize) whenever music or activities change.
        forward = activities.objectWillChange.sink { [weak self] _ in
            withAnimation(Self.spring) { self?.objectWillChange.send() }
        }
        spotifyChanges = settings.$spotifyItems.dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        activities.onEvent = { [weak self] in self?.announce($0) }
    }

    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.78)

    var isHovering = false {
        didSet {
            guard isHovering != oldValue else { return }
            updateMode()
            if isHovering { activities.syncPosition() }
        }
    }

    var isPlaying: Bool { pauseReason == nil }

    var focus: Focus {
        if let activity = activities.currentActivity { return .activity(activity) }
        if activities.isMusicPlaying { return .music }
        return .wallpaper
    }

    /// Show an event for a while. A new event replaces the current one and
    /// restarts the timer, so a dragged speed slider reads as one event.
    func announce(_ newEvent: IslandEvent) {
        event = newEvent
        updateMode()
        dismissTask?.cancel()
        dismissTask = Task {
            try? await Task.sleep(for: .seconds(newEvent.duration))
            guard !Task.isCancelled else { return }
            event = nil
            updateMode()
        }
    }

    private func updateMode() {
        withAnimation(Self.spring) {
            mode = isHovering ? .expanded : (event != nil ? .event : .resting)
        }
    }

    // MARK: Layout

    enum Metrics {
        static let musicCard: CGFloat = 44
        static let spotifyRow: CGFloat = 32
        static let activityRow: CGFloat = 40
        static let wallpaperCard: CGFloat = 104
        static let limitsHeader: CGFloat = 14
        static let limitsRow: CGFloat = 34
        static let tokensRow: CGFloat = 30
        static let spacing: CGFloat = 10
        static let padding: CGFloat = 14
        static let maxActivities = 4
        static let moreLine: CGFloat = 14
    }

    /// The activities the expanded island lists, most important first. Each
    /// source gets its top activity in before any source gets a second, so
    /// one busy tool (several Claude Code sessions waiting) can't crowd out
    /// the rest.
    var visibleActivities: [LiveActivity] {
        let ordered = activities.ordered
        var seenSources = Set<String>()
        var picks = ordered.filter { seenSources.insert($0.source).inserted }.prefix(Metrics.maxActivities).map(\.id)
        for activity in ordered where picks.count < Metrics.maxActivities && !picks.contains(activity.id) {
            picks.append(activity.id)
        }
        return ordered.filter { picks.contains($0.id) }
    }

    /// Activities that didn't fit.
    var hiddenActivityCount: Int { activities.ordered.count - visibleActivities.count }

    /// Saved Spotify playlists to offer, while the music source is on.
    var spotifyItems: [SpotifyItem] {
        activities.enabledSources.contains(.music) ? settings.spotifyItems : []
    }

    /// With music on, the playlists sit beside the player; otherwise they get
    /// a row of their own.
    var showsSpotifyRow: Bool { activities.nowPlaying == nil && !spotifyItems.isEmpty }

    /// Start a saved playlist, saying so if Spotify didn't take it.
    func play(_ item: SpotifyItem) {
        item.play { [weak self] worked in
            guard !worked else { return }
            self?.announce(IslandEvent(icon: "exclamationmark.triangle.fill", title: "Couldn't play \(item.name)",
                                       subtitle: "Check Spotify, and Automation in System Settings", duration: 6))
        }
    }

    /// Tools with plan limits to show, in a steady order.
    var limitTools: [LimitTool] {
        activities.enabledSources.contains(.planLimits) ? LimitTool.allCases.filter { activities.limits[$0]?.isEmpty == false } : []
    }

    var limitsCardHeight: CGFloat {
        let rows = CGFloat(limitTools.count)
        return Metrics.limitsHeader + rows * Metrics.limitsRow + rows * 6
    }

    /// Tools with token counts to show, in a steady order.
    var tokenTools: [LimitTool] {
        activities.enabledSources.contains(.tokenUsage) ? LimitTool.allCases.filter { activities.tokens[$0] != nil } : []
    }

    var tokensCardHeight: CGFloat {
        let rows = CGFloat(tokenTools.count)
        return Metrics.limitsHeader + rows * Metrics.tokensRow + rows * 6
    }

    /// The island's current size, which the window controller also uses to
    /// decide where clicks should land.
    var size: CGSize {
        let g = geometry
        switch mode {
        case .resting:
            if g.hasNotch { return CGSize(width: g.notchWidth + 84, height: g.notchHeight) }
            // No notch: a small pill while something is live, otherwise hidden.
            return focus == .wallpaper ? .zero : CGSize(width: 300, height: max(g.menuBarHeight, 30))
        case .event:
            return CGSize(width: max(g.notchWidth + 84, 380), height: g.topInset + 60)
        case .expanded:
            var cards: [CGFloat] = [Metrics.wallpaperCard]
            if activities.nowPlaying != nil { cards.append(Metrics.musicCard) }
            if showsSpotifyRow { cards.append(Metrics.spotifyRow) }
            if !limitTools.isEmpty { cards.append(limitsCardHeight) }
            if !tokenTools.isEmpty { cards.append(tokensCardHeight) }
            cards += visibleActivities.map { _ in Metrics.activityRow }
            if hiddenActivityCount > 0 { cards.append(Metrics.moreLine) }
            let content = cards.reduce(0, +) + Metrics.spacing * CGFloat(cards.count - 1)
            return CGSize(width: 460, height: g.topInset + content + Metrics.padding * 2)
        }
    }
}

/// Where the island sits. It's always attached to the top edge of the screen:
/// on a notched display it grows out of the notch, and on an external monitor
/// it behaves like a virtual notch, dropping down over the middle of the menu
/// bar rather than floating below it.
struct IslandGeometry: Equatable {
    let hasNotch: Bool
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let menuBarHeight: CGFloat

    /// Space reserved at the top of the island for the notch itself.
    var topInset: CGFloat { hasNotch ? notchHeight : 0 }

    init(screen: NSScreen) {
        let inset = screen.safeAreaInsets.top
        if inset > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            hasNotch = true
            notchWidth = screen.frame.width - left.width - right.width
            notchHeight = inset
        } else {
            hasNotch = false
            notchWidth = 0
            notchHeight = 0
        }
        menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
    }
}

// MARK: - View

struct DynamicIslandView: View {
    @ObservedObject var model: IslandModel
    private typealias M = IslandModel.Metrics

    private var activities: ActivityCenter { model.activities }

    private var radius: CGFloat {
        switch model.mode {
        case .resting:  return model.geometry.hasNotch ? 12 : 16
        case .event:    return 26
        case .expanded: return 32
        }
    }

    var body: some View {
        let size = model.size
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                islandShape.fill(.black)
                content
                    .padding(.top, model.geometry.topInset)
                    .opacity(size == .zero ? 0 : 1)
            }
            .frame(width: size.width, height: size.height)
            .clipShape(islandShape)
            .shadow(color: .black.opacity(model.mode == .resting ? 0 : 0.35), radius: 18, y: 8)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    /// Square top corners where the island meets the top of the screen (or
    /// the notch), generous rounded bottom corners.
    private var islandShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: radius,
                               bottomTrailingRadius: radius, topTrailingRadius: 0,
                               style: .continuous)
    }

    @ViewBuilder
    private var content: some View {
        switch model.mode {
        case .resting:  resting
        case .event:    eventRow
        case .expanded: expanded
        }
    }

    // MARK: Resting

    /// Leading artwork and trailing status glyph; on a monitor without a notch
    /// there's room for the title in between.
    private var resting: some View {
        HStack(spacing: 10) {
            restingLeading
            if model.geometry.hasNotch {
                Spacer(minLength: model.geometry.notchWidth)
            } else {
                Text(restingTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            restingTrailing
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .padding(.top, -model.geometry.topInset)   // beside the notch, not below it
        .transition(.opacity)
    }

    private var restingTitle: String {
        switch model.focus {
        case .activity(let a): return a.title
        case .music:           return activities.nowPlaying.map { "\($0.title) · \($0.artist)" } ?? ""
        case .wallpaper:       return model.settings.currentVideo?.wallpaperName ?? ""
        }
    }

    @ViewBuilder
    private var restingLeading: some View {
        switch model.focus {
        case .activity(let a):
            Image(systemName: a.state == .attention ? "exclamationmark.bubble.fill" : "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Brand.accent)
        case .music:
            artwork(activities.artwork, size: CGSize(width: 18, height: 18), radius: 4, fallback: "music.note")
        case .wallpaper:
            artwork(model.poster, size: CGSize(width: 22, height: 14), radius: 4, fallback: "photo")
        }
    }

    @ViewBuilder
    private var restingTrailing: some View {
        switch model.focus {
        case .activity(let a):
            if a.state == .attention {
                Circle().fill(Brand.accent).frame(width: 7, height: 7)
            } else {
                // Static on purpose: a resting island that animates forever
                // redraws its whole window every frame and makes the app stutter.
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Brand.accent)
            }
        case .music:
            Image(systemName: "waveform")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Brand.accent)
        case .wallpaper:
            wallpaperGlyph.font(.system(size: 12, weight: .semibold))
        }
    }

    // MARK: Event

    private var eventRow: some View {
        HStack(spacing: 12) {
            if let event = model.event {
                Image(systemName: event.icon)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Brand.accent)
                    .frame(width: 32, height: 32)
                    .background(Brand.accent.opacity(0.18), in: .circle)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 1) {
                    if let subtitle = event.subtitle {
                        Text(subtitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    Text(event.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if let image = event.image {
                    artwork(image, size: CGSize(width: 36, height: 36), radius: 8, fallback: "music.note")
                } else if event.icon != "sparkles" && !event.icon.hasPrefix("checkmark") && !event.icon.hasPrefix("exclamation") {
                    artwork(model.poster, size: CGSize(width: 54, height: 30), radius: 7, fallback: "photo")
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 60)
        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
    }

    // MARK: Expanded

    private var expanded: some View {
        VStack(spacing: M.spacing) {
            ForEach(model.visibleActivities) { activity in
                ActivityRow(activity: activity,
                            open: { activities.open(activity) },
                            clear: { activities.dismiss(id: activity.id) },
                            clearAll: { activities.dismissAll() })
            }
            if model.hiddenActivityCount > 0 {
                Text("+\(model.hiddenActivityCount) more")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: M.moreLine)
            }
            if !model.limitTools.isEmpty { limitsCard }
            if !model.tokenTools.isEmpty { tokensCard }
            if activities.nowPlaying != nil { musicCard }
            if model.showsSpotifyRow {
                SpotifyShelfRow(items: model.spotifyItems) { model.play($0) }
            }
            wallpaperCard
        }
        .padding(M.padding)
        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
    }

    /// How much of each plan limit is used and when it resets.
    private var limitsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Plan limits")
                .font(.system(size: 10, weight: .semibold))
                .textCase(.uppercase)
                .tracking(1)
                .foregroundStyle(Brand.glow)
                .frame(height: M.limitsHeader)
            ForEach(model.limitTools) { tool in
                HStack(alignment: .center, spacing: 14) {
                    Text(tool.label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 64, alignment: .leading)
                    ForEach(activities.limits[tool] ?? []) { LimitGauge(limit: $0) }
                    if (activities.limits[tool] ?? []).count < 2 { Spacer(minLength: 0) }
                }
                .frame(height: M.limitsRow)
            }
        }
        .frame(height: model.limitsCardHeight, alignment: .top)
    }

    /// Tokens used today, this week, this month and this year, per tool.
    private var tokensCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tokens")
                .font(.system(size: 10, weight: .semibold))
                .textCase(.uppercase)
                .tracking(1)
                .foregroundStyle(Brand.glow)
                .frame(height: M.limitsHeader)
            ForEach(model.tokenTools) { tool in
                HStack(alignment: .center, spacing: 14) {
                    Text(tool.label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 64, alignment: .leading)
                    ForEach(UsagePeriod.allCases) { period in
                        TokenFigure(period: period, count: activities.tokens[tool]?[period] ?? TokenCount())
                    }
                }
                .frame(height: M.tokensRow)
            }
        }
        .frame(height: model.tokensCardHeight, alignment: .top)
    }

    /// Saved playlists on the left, what's playing on the right.
    private var musicCard: some View {
        HStack(spacing: 12) {
            if !model.spotifyItems.isEmpty {
                SpotifyShelfRow(items: model.spotifyItems, compact: model.spotifyItems.count > 1) { model.play($0) }
                    .frame(width: model.spotifyItems.count > 1 ? 112 : 120)
            }
            if let track = activities.nowPlaying {
                MusicPlayer(track: track, artwork: activities.artwork) { activities.send($0) }
            }
        }
        .frame(height: M.musicCard)
    }

    private var wallpaperCard: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                artwork(model.poster, size: CGSize(width: 86, height: 48), radius: 9, fallback: "photo")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Wallpaper")
                        .font(.system(size: 10, weight: .semibold))
                        .textCase(.uppercase)
                        .tracking(1)
                        .foregroundStyle(Brand.glow)
                    Text(model.settings.currentVideo?.wallpaperName ?? "No wallpaper")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                IslandButton(icon: model.isPlaying ? "pause.fill" : "play.fill",
                             label: model.isPlaying ? "Pause wallpaper" : "Play wallpaper",
                             action: model.onTogglePause)
                IslandButton(icon: "shuffle", label: "Shuffle wallpaper", action: model.onShuffle)
                speedMenu
                Spacer()
                IslandButton(icon: "square.grid.2x2", label: "Open LiveWall", action: model.onOpenControls)
            }
        }
        .frame(height: M.wallpaperCard)
    }

    private var speedMenu: some View {
        Menu {
            ForEach([0.25, 0.5, 0.75, 1.0, 1.25, 1.5], id: \.self) { speed in
                Button(speed.formatted(.number.precision(.fractionLength(0...2))) + "×") {
                    if let url = model.settings.currentVideo { model.settings.setSpeed(speed, for: url) }
                }
            }
        } label: {
            Text(currentSpeed.formatted(.number.precision(.fractionLength(0...2))) + "×")
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(currentSpeed == 1 ? .white : Brand.accent)
                .frame(width: 44, height: 30)
                .background(.white.opacity(0.1), in: .capsule)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Wallpaper playback speed")
    }

    private var currentSpeed: Double { model.settings.speed(for: model.settings.currentVideo) }

    private var statusText: String {
        switch model.pauseReason {
        case .user:           return "Paused"
        case .hidden:         return "Paused while covered"
        case .displaysAsleep: return "Paused — displays asleep"
        case .battery:        return "Paused on battery"
        case .lowPower:       return "Paused — Low Power Mode"
        case .hot:            return "Paused while your Mac cools down"
        case nil:
            let speed = currentSpeed
            return speed == 1 ? "Playing" : "Playing at \(speed.formatted(.number.precision(.fractionLength(0...2))))×"
        }
    }

    @ViewBuilder
    private var wallpaperGlyph: some View {
        if model.isPlaying {
            Image(systemName: "waveform")
                .foregroundStyle(Brand.accent)
        } else {
            Image(systemName: "pause.fill").foregroundStyle(.white.opacity(0.6))
        }
    }

    private func artwork(_ image: NSImage?, size: CGSize, radius: CGFloat, fallback: String) -> some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Rectangle().fill(.white.opacity(0.12))
                    Image(systemName: fallback)
                        .font(.system(size: min(size.width, size.height) * 0.4))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// An activity in the expanded island. Clicking it brings forward the app
/// and chat it came from, when that's known. Hovering offers a button to
/// clear it, for a chat that's stuck; right-clicking can clear them all.
private struct ActivityRow: View {
    let activity: LiveActivity
    let open: () -> Void
    let clear: () -> Void
    let clearAll: () -> Void
    @State private var hovering = false
    @State private var hoveringClear = false

    private var canOpen: Bool { activity.app != nil || activity.url != nil || activity.relaunches }
    private var a: LiveActivity { activity }

    private var row: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Group {
                    switch a.state {
                    case .running:   ProgressView().controlSize(.small).tint(Brand.accent)
                    case .done:      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .attention: Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(Brand.accent)
                    }
                }
                .font(.system(size: 16))
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(a.source)
                        .font(.system(size: 10, weight: .semibold))
                        .textCase(.uppercase)
                        .tracking(1)
                        .foregroundStyle(.white.opacity(0.5))
                    Text(a.detail.map { "\(a.title) · \($0)" } ?? a.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if hovering && canOpen {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Brand.accent)
                } else if !hovering {
                    Text(a.updated, style: .relative)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .padding(.leading, 6)
            .frame(height: IslandModel.Metrics.activityRow)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(a.relaunches ? "Restart LiveWall" : a.url != nil ? "Open System Settings" : canOpen ? "Open \(a.source)" : "")
        .accessibilityLabel("\(a.source): \(a.title)")
    }

    var body: some View {
        HStack(spacing: 4) {
            row
            if hovering {
                Button(action: clear) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(hoveringClear ? 1 : 0.6))
                        .frame(width: 22, height: 22)
                        .background(.white.opacity(hoveringClear ? 0.2 : 0.1), in: .circle)
                }
                .buttonStyle(.plain)
                .onHover { hoveringClear = $0 }
                .help("Clear")
                .accessibilityLabel("Clear \(a.source): \(a.title)")
                .transition(.opacity)
            }
        }
        .padding(.trailing, 6)
        .background(.white.opacity(hovering ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, -6)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Clear", action: clear)
            Button("Clear All", action: clearAll)
        }
    }
}

/// One plan limit: its window, a bar of how much is used, and when it resets.
private struct LimitGauge: View {
    let limit: PlanLimit

    var body: some View {
        let used = limit.currentPercent
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(limit.label)
                    .font(.system(size: 10, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.5))
                Spacer(minLength: 4)
                Text("\(Int(used.rounded()))% used")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(used >= 90 ? Brand.accent : .white.opacity(0.8))
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    Capsule().fill(Brand.accent)
                        .frame(width: proxy.size.width * min(max(used, 0), 100) / 100)
                }
            }
            .frame(height: 4)
            Text(resetText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .help("Recorded \(limit.asOf.formatted(.relative(presentation: .named)))")
    }

    private var resetText: String {
        if limit.hasReset { return "Reset, starting fresh" }
        let soon = limit.resetsAt.timeIntervalSinceNow < 20 * 60 * 60
        let when = soon ? limit.resetsAt.formatted(date: .omitted, time: .shortened)
                        : limit.resetsAt.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return "Resets \(when)"
    }
}

/// One period's token total, ticking up as replies come in.
private struct TokenFigure: View {
    let period: UsagePeriod
    let count: TokenCount

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(period.label)
                .font(.system(size: 10, weight: .semibold))
                .textCase(.uppercase)
                .tracking(1)
                .foregroundStyle(.white.opacity(0.5))
            Text(TokenCount.compact(count.total))
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(period == .today ? Brand.accent : .white.opacity(0.85))
                .contentTransition(.numericText(value: Double(count.total)))
                .animation(.spring(duration: 0.5), value: count.total)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("Input \(count.input.formatted()), output \(count.output.formatted()), "
              + "cache writes \(count.cacheWrite.formatted()), cache reads \(count.cacheRead.formatted())")
    }
}

/// What's playing: play/pause, artist and title, how far through it is, and
/// the artwork badged with the app it's playing in. Pointing at it swaps the
/// progress bar for previous and next.
private struct MusicPlayer: View {
    let track: NowPlaying
    let artwork: NSImage?
    let send: (ActivityCenter.MusicCommand) -> Void
    private static let barWidth: CGFloat = 92
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            IslandButton(icon: track.isPlaying ? "pause.fill" : "play.fill",
                         label: track.isPlaying ? "Pause music" : "Play music",
                         prominent: true, size: 26, fill: .white) { send(.playPause) }
            VStack(alignment: .leading, spacing: 1) {
                Text(track.artist)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.6))
                Text(track.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help("\(track.title), \(track.artist)")
            ZStack(alignment: .trailing) {
                if hovering {
                    HStack(spacing: 6) {
                        IslandButton(icon: "backward.fill", label: "Previous", size: 26) { send(.previous) }
                        IslandButton(icon: "forward.fill", label: "Next", size: 26) { send(.next) }
                    }
                } else {
                    progressBar
                }
            }
            .frame(width: Self.barWidth, alignment: .trailing)
            cover
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: IslandModel.Metrics.musicCard)
        .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onHover { over in withAnimation(Brand.spring) { hovering = over } }
    }

    /// Ticks once a second, and only while the island is open to show it.
    private var progressBar: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let progress = track.progress(at: context.date) {
                Capsule().fill(.white.opacity(0.2))
                    .overlay(alignment: .leading) {
                        Capsule().fill(.white).frame(width: Self.barWidth * progress)
                    }
                    .clipShape(.capsule)
                    .frame(width: Self.barWidth, height: 3)
                    .accessibilityLabel("\(Int(progress * 100))% played")
            }
        }
    }

    private var cover: some View {
        Group {
            if let artwork {
                Image(nsImage: artwork).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.white.opacity(0.12))
                    .overlay { Image(systemName: "music.note").foregroundStyle(.white.opacity(0.5)) }
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if let icon = track.app.icon {
                Image(nsImage: icon).resizable().frame(width: 15, height: 15).offset(x: 3, y: -3)
                    .accessibilityLabel(track.app.rawValue)
            }
        }
    }
}

/// A round icon button for the expanded island.
private struct IslandButton: View {
    let icon: String
    let label: String
    var prominent = false
    var size: CGFloat = 30
    var fill = Brand.accent   // when prominent
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: (size * 0.43).rounded(), weight: .semibold))
                .foregroundStyle(prominent ? Color.black : .white)
                .frame(width: size, height: size)
                .background(prominent ? AnyShapeStyle(fill)
                                      : AnyShapeStyle(.white.opacity(hovering ? 0.2 : 0.1)), in: .circle)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

// MARK: - Window

/// A transparent, click-through panel across the top of one screen that hosts
/// the island. Clicks only land when the cursor is over the island itself, so
/// the menu bar and windows underneath keep working.
@MainActor
final class DynamicIslandController {
    let model: IslandModel
    let activities = ActivityCenter()
    private let codexWatcher = CodexSessionWatcher()
    private let chatAppWatcher = ChatAppWatcher()
    private let limitsWatcher = PlanLimitsWatcher()
    private let tokenWatcher = TokenUsageWatcher()
    private let panel: NSPanel
    private var monitors: [Any] = []
    /// Tall enough for every card at once.
    private static let canvas = CGSize(width: 560, height: 780)

    /// The display with the menu bar — the external monitor when one is
    /// plugged in and set as main, otherwise the built-in screen.
    private static var hostScreen: NSScreen { NSScreen.screens.first ?? NSScreen.main! }

    private static func frame(on screen: NSScreen) -> NSRect {
        NSRect(x: screen.frame.midX - canvas.width / 2, y: screen.frame.maxY - canvas.height,
               width: canvas.width, height: canvas.height)
    }

    init(settings: AppSettings) {
        let screen = Self.hostScreen
        model = IslandModel(settings: settings, activities: activities,
                            geometry: IslandGeometry(screen: screen))

        let frame = Self.frame(on: screen)
        panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.contentView = NSHostingView(rootView: DynamicIslandView(model: model))
        panel.setFrame(frame, display: true)

        codexWatcher.onActivity = { [weak activities] in activities?.report($0) }
        chatAppWatcher.onActivity = { [weak activities] in activities?.report($0) }
        chatAppWatcher.onClear = { [weak activities] in activities?.remove(id: $0) }
        chatAppWatcher.onPermissionGranted = { [weak model] in
            model?.announce(IslandEvent(icon: "checkmark.circle.fill", title: "Claude chats connected",
                                        subtitle: "Accessibility allowed"))
        }
        activities.onOpen = { [weak chatAppWatcher] in chatAppWatcher?.opened($0) }
        limitsWatcher.onChange = { [weak activities] in activities?.limits = $0 }
        tokenWatcher.onChange = { [weak activities] in activities?.tokens = $0 }

        let track: (NSEvent) -> Void = { [weak self] _ in self?.trackMouse() }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: track) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { track($0); return $0 }) {
            monitors.append(local)
        }
    }

    /// Apply the person's choice of sources: filter what's shown and only run
    /// the watchers that are needed.
    func setSources(_ sources: Set<IslandSource>) {
        activities.enabledSources = sources
        if sources.contains(.chatGPT) { codexWatcher.start() } else { codexWatcher.stop() }
        if sources.contains(.planLimits) { limitsWatcher.start() } else { limitsWatcher.stop() }
        if sources.contains(.tokenUsage) { tokenWatcher.start() } else { tokenWatcher.stop() }

        var apps: [ChatAppWatcher.App] = []
        if sources.contains(.chatGPT) { apps.append(.init(bundleID: "com.openai.codex", source: "ChatGPT")) }
        if sources.contains(.claudeApp) { apps.append(.init(bundleID: "com.anthropic.claudefordesktop", source: "Claude")) }
        chatAppWatcher.apps = apps
        if apps.isEmpty { chatAppWatcher.stop() } else { chatAppWatcher.start() }
    }

    /// Re-home the island after monitors are plugged in, unplugged or
    /// rearranged.
    func screensChanged() {
        let screen = Self.hostScreen
        model.geometry = IslandGeometry(screen: screen)
        panel.setFrame(Self.frame(on: screen), display: true)
    }

    var isShown = false {
        didSet {
            if isShown { panel.orderFrontRegardless() } else { panel.orderOut(nil) }
        }
    }

    /// The island's rectangle in screen coordinates. When it's hidden (no
    /// notch, nothing live), a thin strip at the top centre of the screen
    /// acts as the hover target that reveals it.
    private var hotRect: NSRect {
        let top = panel.frame.maxY
        let size = model.size
        guard size != .zero else {
            return NSRect(x: panel.frame.midX - 120, y: top - 4, width: 240, height: 4)
        }
        return NSRect(x: panel.frame.midX - size.width / 2, y: top - size.height,
                      width: size.width, height: size.height)
    }

    private func trackMouse() {
        guard isShown else { return }
        let inside = hotRect.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation)
        panel.ignoresMouseEvents = !inside
        model.isHovering = inside
    }
}
