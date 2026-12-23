import AppKit

/// How the video is scaled into each screen / the spanning canvas.
enum FillMode: String, CaseIterable, Identifiable, Codable {
    case fill   // resizeAspectFill — no bars, crops overflow
    case fit    // resizeAspect     — whole frame, letterbox bars
    case stretch // resize          — fills exactly, distorts aspect ratio

    var id: String { rawValue }
    var title: String {
        switch self {
        case .fill:    return "Fill"
        case .fit:     return "Fit"
        case .stretch: return "Stretch"
        }
    }

    var label: String {
        switch self {
        case .fill:    return "Fill (crop)"
        case .fit:     return "Fit (bars)"
        case .stretch: return "Stretch (distort)"
        }
    }
}

/// Light or dark for LiveWall's windows. The welcome, the Dynamic Island and
/// anything laid over video stay dark either way.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "Match System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }

    /// nil follows the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light:  return NSAppearance(named: .aqua)
        case .dark:   return NSAppearance(named: .darkAqua)
        }
    }
}

/// Observable, persisted app state. Mutating any property writes through to
/// UserDefaults; the AppDelegate watches these to rebuild the wallpaper.
final class AppSettings: ObservableObject {
    @Published var libraryFolder: URL? { didSet { persist() } }
    @Published var currentVideo: URL?  { didSet { persist() } }
    @Published var spanScreens: Bool   { didSet { persist() } }
    /// Wallpapers chosen for individual displays (keyed by `NSScreen.stableID`).
    /// Screens without one show `currentVideo`. Ignored while spanning.
    @Published private(set) var screenVideos: [String: URL] { didSet { persist() } }
    @Published var fillMode: FillMode  { didSet { persist() } }
    /// Playback speed per video, keyed by filename (like categories.json),
    /// so each wallpaper remembers its own pace. Missing means 1×.
    @Published private(set) var speeds: [String: Double] { didSet { persist() } }

    /// Set once the first-run welcome has been completed or skipped.
    @Published var hasOnboarded: Bool { didSet { persist() } }
    /// Whether the Dynamic Island is shown at the top of the screen.
    @Published var showIsland: Bool { didSet { persist() } }
    /// Power rules: pause on battery (off by default — plugged-in desktops and
    /// most laptop use don't need it), in Low Power Mode, and when hot.
    @Published var pauseOnBattery: Bool  { didSet { persist() } }
    @Published var pauseInLowPower: Bool { didSet { persist() } }
    @Published var pauseWhenHot: Bool    { didSet { persist() } }
    /// Which kinds of activity the island shows.
    @Published var islandSources: Set<IslandSource> { didSet { persist() } }
    @Published var appearance: AppAppearance { didSet { persist() } }
    /// Playlists and the like the island can play, in the order they were added.
    @Published var spotifyItems: [SpotifyItem] { didSet { persist() } }

    static let speedRange: ClosedRange<Double> = 0.25...1.5

    private let defaults = UserDefaults.standard

    init() {
        // First run: an empty library in ~/Movies/LiveWall, filled from the
        // online gallery. Saved choices always win.
        libraryFolder = defaults.url(forKey: Keys.libraryFolder) ?? Self.defaultLibrary()
        currentVideo  = defaults.url(forKey: Keys.currentVideo)
        spanScreens   = defaults.object(forKey: Keys.spanScreens) as? Bool ?? true
        screenVideos  = (defaults.dictionary(forKey: Keys.screenVideos) as? [String: String] ?? [:])
            .mapValues { URL(fileURLWithPath: $0) }
        fillMode      = FillMode(rawValue: defaults.string(forKey: Keys.fillMode) ?? "") ?? .fill
        speeds        = defaults.dictionary(forKey: Keys.speeds) as? [String: Double] ?? [:]
        showIsland    = defaults.object(forKey: Keys.showIsland) as? Bool ?? true
        hasOnboarded  = defaults.bool(forKey: Keys.hasOnboarded)
        pauseOnBattery  = defaults.object(forKey: Keys.pauseOnBattery) as? Bool ?? false
        pauseInLowPower = defaults.object(forKey: Keys.pauseInLowPower) as? Bool ?? true
        pauseWhenHot    = defaults.object(forKey: Keys.pauseWhenHot) as? Bool ?? true
        // Claude app chats need Accessibility permission, so new users opt in.
        islandSources = (defaults.stringArray(forKey: Keys.islandSources)?.compactMap(IslandSource.init(rawValue:)))
            .map(Set.init) ?? [.music, .claudeCode, .chatGPT]
        appearance = AppAppearance(rawValue: defaults.string(forKey: Keys.appearance) ?? "") ?? .system
        spotifyItems = defaults.data(forKey: Keys.spotifyItems)
            .flatMap { try? JSONDecoder().decode([SpotifyItem].self, from: $0) } ?? []
    }

    /// `~/Movies/LiveWall`, created if it doesn't exist yet.
    static func defaultLibrary() -> URL {
        let folder = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Movies/LiveWall", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The wallpaper a display shows when not spanning.
    func video(forScreen id: String) -> URL? {
        screenVideos[id] ?? currentVideo
    }

    /// Give one display its own wallpaper, or (with `screen` nil) set the
    /// wallpaper for every display, clearing the per-display choices.
    func setVideo(_ url: URL, forScreen screen: String?) {
        if let screen {
            screenVideos[screen] = url == currentVideo ? nil : url
        } else {
            screenVideos = [:]
            currentVideo = url
        }
    }

    /// Clean up after a wallpaper is removed: drop its speed, any display
    /// using it, and — if it was the main wallpaper — switch to `replacement`.
    func forget(_ url: URL, replacement: URL?) {
        speeds[url.lastPathComponent] = nil
        screenVideos = screenVideos.filter { $0.value != url }
        if currentVideo == url { currentVideo = replacement }
    }

    func speed(for url: URL?) -> Double {
        guard let url else { return 1 }
        return speeds[url.lastPathComponent] ?? 1
    }

    func setSpeed(_ speed: Double, for url: URL) {
        let clamped = min(max(speed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        // Store only non-default speeds so the dictionary stays small.
        speeds[url.lastPathComponent] = abs(clamped - 1) < 0.001 ? nil : clamped
    }

    private func persist() {
        defaults.set(libraryFolder, forKey: Keys.libraryFolder)
        defaults.set(currentVideo, forKey: Keys.currentVideo)
        defaults.set(spanScreens, forKey: Keys.spanScreens)
        defaults.set(screenVideos.mapValues(\.path), forKey: Keys.screenVideos)
        defaults.set(fillMode.rawValue, forKey: Keys.fillMode)
        defaults.set(speeds, forKey: Keys.speeds)
        defaults.set(showIsland, forKey: Keys.showIsland)
        defaults.set(hasOnboarded, forKey: Keys.hasOnboarded)
        defaults.set(pauseOnBattery, forKey: Keys.pauseOnBattery)
        defaults.set(pauseInLowPower, forKey: Keys.pauseInLowPower)
        defaults.set(pauseWhenHot, forKey: Keys.pauseWhenHot)
        defaults.set(islandSources.map(\.rawValue).sorted(), forKey: Keys.islandSources)
        defaults.set(appearance.rawValue, forKey: Keys.appearance)
        defaults.set(try? JSONEncoder().encode(spotifyItems), forKey: Keys.spotifyItems)
    }

    private enum Keys {
        static let libraryFolder = "libraryFolder"
        static let currentVideo  = "currentVideo"
        static let spanScreens   = "spanScreens"
        static let screenVideos  = "screenVideos"
        static let fillMode      = "fillMode"
        static let speeds        = "videoSpeeds"
        static let showIsland    = "showDynamicIsland"
        static let hasOnboarded  = "hasOnboarded"
        static let pauseOnBattery  = "pauseOnBattery"
        static let pauseInLowPower = "pauseInLowPower"
        static let pauseWhenHot    = "pauseWhenHot"
        static let islandSources = "islandSources"
        static let appearance    = "appearance"
        static let spotifyItems  = "spotifyItems"
    }
}
