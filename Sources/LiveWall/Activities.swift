import AppKit
import Foundation

/// A music app LiveWall can follow and control. Both broadcast track changes
/// as distributed notifications, so following them needs no permissions;
/// controlling them goes through AppleScript (macOS asks once per app).
enum MusicApp: String {
    case spotify = "Spotify"
    case music = "Music"

    var notification: Notification.Name {
        switch self {
        case .spotify: return Notification.Name("com.spotify.client.PlaybackStateChanged")
        case .music:   return Notification.Name("com.apple.Music.playerInfo")
        }
    }

    var bundleID: String {
        switch self {
        case .spotify: return "com.spotify.client"
        case .music:   return "com.apple.Music"
        }
    }

    /// The app's own icon, to badge its artwork with.
    var icon: NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    /// Whether macOS already lets LiveWall control the app. Never prompts.
    var isControllable: Bool {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else { return false }
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        guard let address = target.aeDesc else { return false }
        return AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, false) == noErr
    }
}

struct NowPlaying: Equatable {
    var app: MusicApp
    var title: String
    var artist: String
    var album: String?
    var isPlaying: Bool
    var trackID: String?
    /// Seconds into the track at `asOf`, and its length, where known.
    var position: TimeInterval?
    var duration: TimeInterval?
    var asOf = Date()

    /// How far through the track is, from 0 to 1.
    func progress(at date: Date) -> Double? {
        guard let position, let duration, duration > 0 else { return nil }
        let now = position + (isPlaying ? max(date.timeIntervalSince(asOf), 0) : 0)
        return min(max(now / duration, 0), 1)
    }
}

/// A long-running task reported by another tool — typically an AI agent such
/// as Claude Code — through LiveWall's activity notification.
struct LiveActivity: Equatable, Identifiable {
    enum State: String { case running, done, attention }

    let id: String
    var source: String
    var title: String
    var detail: String?
    var state: State
    /// The app to bring forward when the activity is clicked (a bundle ID),
    /// and a title to pick out its window, such as the chat's name.
    var app: String?
    var window: String?
    /// Opened instead of an app when clicked, such as a System Settings pane.
    var url: URL?
    /// Clicking restarts LiveWall, so a permission just granted in System
    /// Settings takes effect.
    var relaunches = false
    var updated = Date()
}

/// Collects everything the Dynamic Island can show besides the wallpaper:
/// what's playing in Spotify or Music, and activities other tools report.
///
/// Any tool can report an activity by posting the distributed notification
/// `com.livewall.activity` with string keys `id`, `source`, `title`, `state`
/// (`running` / `done` / `attention`) and optional `detail`, `app` (bundle ID
/// to open on click), `window` (title of the window to raise) and `url` (a
/// link to open on click instead) — see
/// `scripts/livewall-activity`.
@MainActor
final class ActivityCenter: ObservableObject {
    static let activityNotification = Notification.Name("com.livewall.activity")

    @Published private(set) var nowPlaying: NowPlaying?
    @Published private(set) var artwork: NSImage?
    @Published private(set) var activities: [LiveActivity] = []
    /// Claude and ChatGPT plan limits, when that source is on.
    @Published var limits: [LimitTool: [PlanLimit]] = [:]
    /// Tokens used per tool, today, this week, month and year, when that source is on.
    @Published var tokens: TokenTotals = [:]

    /// Something worth announcing happened (new track, task finished…).
    var onEvent: ((IslandEvent) -> Void)?
    /// An activity was clicked.
    var onOpen: ((LiveActivity) -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var artworkKey: String?
    /// Activities the person cleared by hand, and the state they were in.
    /// Repeat reports of that state stay hidden; a new state shows again.
    private var dismissed: [String: LiveActivity.State] = [:]

    /// Sources the person has switched on. Turning one off clears whatever it
    /// was showing.
    var enabledSources: Set<IslandSource> = Set(IslandSource.allCases) {
        didSet {
            if !enabledSources.contains(.music) { nowPlaying = nil; artwork = nil; artworkKey = nil }
            activities.removeAll { !isEnabled(source: $0.source) }
        }
    }

    private func isEnabled(source name: String) -> Bool {
        IslandSource.forActivity(named: name).map(enabledSources.contains) ?? true
    }

    init() {
        let center = DistributedNotificationCenter.default()
        for app in [MusicApp.spotify, .music] {
            observers.append(center.addObserver(forName: app.notification, object: nil, queue: .main) { [weak self] note in
                let info = note.userInfo ?? [:]
                MainActor.assumeIsolated { self?.musicChanged(app: app, info: info) }
            })
        }
        observers.append(center.addObserver(forName: Self.activityNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            MainActor.assumeIsolated { self?.report(info) }
        })
    }

    /// The most important running activity, if any.
    var currentActivity: LiveActivity? {
        activities.first { $0.state == .attention } ?? activities.first { $0.state == .running }
    }

    var isMusicPlaying: Bool { nowPlaying?.isPlaying == true }

    // MARK: - Music

    private func musicChanged(app: MusicApp, info: [AnyHashable: Any]) {
        guard enabledSources.contains(.music) else { return }
        let state = info["Player State"] as? String ?? "Stopped"
        guard state != "Stopped", let title = info["Name"] as? String else {
            if nowPlaying?.app == app { nowPlaying = nil; artwork = nil }
            return
        }
        let track = NowPlaying(app: app, title: title,
                               artist: info["Artist"] as? String ?? "",
                               album: info["Album"] as? String,
                               isPlaying: state == "Playing",
                               trackID: info["Track ID"] as? String,
                               position: (info["Playback Position"] as? NSNumber)?.doubleValue,
                               duration: ((info["Duration"] ?? info["Total Time"]) as? NSNumber).map { $0.doubleValue / 1000 })
        let isNewTrack = track.title != nowPlaying?.title || track.artist != nowPlaying?.artist
        nowPlaying = track
        if track.position == nil { syncPosition() }   // Music doesn't say

        if isNewTrack {
            Task {
                await loadArtwork(for: track)
                if track.isPlaying {
                    onEvent?(IslandEvent(icon: "music.note", title: track.title,
                                         subtitle: track.artist, image: artwork))
                }
            }
        }
    }

    /// Spotify's artwork comes from its public oEmbed endpoint; Music's from
    /// the iTunes Search API by artist and album. Neither needs a login.
    private func loadArtwork(for track: NowPlaying) async {
        let key = "\(track.artist)|\(track.album ?? track.title)"
        guard key != artworkKey else { return }
        artworkKey = key
        artwork = nil

        var imageURL: URL?
        if track.app == .spotify, let id = track.trackID, id.hasPrefix("spotify:track:") {
            let trackURL = "https://open.spotify.com/track/" + id.dropFirst("spotify:track:".count)
            var oembed = URLComponents(string: "https://open.spotify.com/oembed")!
            oembed.queryItems = [URLQueryItem(name: "url", value: trackURL)]
            if let data = try? await URLSession.shared.data(from: oembed.url!).0,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let thumb = json["thumbnail_url"] as? String {
                imageURL = URL(string: thumb)
            }
        } else {
            var search = URLComponents(string: "https://itunes.apple.com/search")!
            search.queryItems = [URLQueryItem(name: "term", value: "\(track.artist) \(track.album ?? track.title)"),
                                 URLQueryItem(name: "entity", value: "album"),
                                 URLQueryItem(name: "limit", value: "1")]
            if let data = try? await URLSession.shared.data(from: search.url!).0,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let first = (json["results"] as? [[String: Any]])?.first,
               let art = first["artworkUrl100"] as? String {
                imageURL = URL(string: art.replacingOccurrences(of: "100x100", with: "600x600"))
            }
        }
        guard artworkKey == key, let imageURL,
              let data = try? await URLSession.shared.data(from: imageURL).0 else { return }
        artwork = NSImage(data: data)
    }

    /// Ask the app where it is in the track, since skipping around within one
    /// isn't broadcast. Only if LiveWall may already control it.
    func syncPosition() {
        guard let track = nowPlaying else { return }
        let app = track.app
        DispatchQueue.global(qos: .userInitiated).async {
            guard app.isControllable else { return }
            let source = "tell application \"\(app.rawValue)\" to return {player position, duration of current track, name of current track}"
            var error: NSDictionary?
            guard let reply = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil,
                  reply.numberOfItems == 3, let position = reply.atIndex(1)?.doubleValue,
                  let length = reply.atIndex(2)?.doubleValue else { return }
            let name = reply.atIndex(3)?.stringValue
            let asOf = Date()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, var current = nowPlaying, current.app == app, current.title == name else { return }
                    current.position = position
                    current.duration = app == .spotify ? length / 1000 : length   // Spotify counts in ms
                    current.asOf = asOf
                    nowPlaying = current
                }
            }
        }
    }

    enum MusicCommand: String {
        case playPause = "playpause"
        case next = "next track"
        case previous = "previous track"
    }

    func send(_ command: MusicCommand) {
        guard let app = nowPlaying?.app else { return }
        let source = "tell application \"\(app.rawValue)\" to \(command.rawValue)"
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&error)
            if let error { NSLog("LiveWall: music control failed: \(error)") }
        }
    }

    // MARK: - Activities

    /// Record an activity update — from the distributed notification, or
    /// from LiveWall's own watchers of the ChatGPT and Claude apps.
    func report(_ info: [AnyHashable: Any]) {
        let source = info["source"] as? String ?? "Activity"
        guard isEnabled(source: source) else { return }
        let id = info["id"] as? String ?? source
        let state = LiveActivity.State(rawValue: info["state"] as? String ?? "") ?? .running
        if dismissed[id] == state { return }
        dismissed[id] = nil
        let previous = activities.first { $0.id == id }

        // An empty title means "same task, new state" — e.g. Claude Code
        // carrying on after a permission prompt. Ignore it if there's no
        // task to carry on, or if nothing actually changed.
        var title = info["title"] as? String ?? ""
        if title.isEmpty {
            guard let previous, previous.state != state else { return }
            title = previous.title
        }
        let activity = LiveActivity(id: id, source: source, title: title,
                                    detail: info["detail"] as? String ?? previous?.detail, state: state,
                                    app: nonEmpty(info["app"]) ?? previous?.app,
                                    window: nonEmpty(info["window"]) ?? previous?.window,
                                    url: nonEmpty(info["url"]).flatMap(URL.init(string:)) ?? previous?.url,
                                    relaunches: info["relaunch"] as? String == "true")

        activities.removeAll { $0.id == id }
        activities.insert(activity, at: 0)

        // Announce changes of state, not every progress update.
        if previous?.state != state {
            switch state {
            case .running:
                onEvent?(IslandEvent(icon: "sparkles", title: title, subtitle: source))
            case .attention:
                onEvent?(IslandEvent(icon: "exclamationmark.bubble.fill", title: title,
                                     subtitle: "\(source) needs you", duration: 6))
            case .done:
                onEvent?(IslandEvent(icon: "checkmark.circle.fill", title: title,
                                     subtitle: "\(source) finished", duration: 4))
            }
        }

        // Finished activities stay a while so they can be clicked, then clear.
        if state == .done {
            Task {
                try? await Task.sleep(for: .seconds(15 * 60))
                activities.removeAll { $0.id == id && $0.state == .done }
            }
        }
    }

    /// Start a fresh copy of LiveWall once this one has quit.
    private static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; open \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    /// Drop an activity that no longer applies, without announcing it.
    func remove(id: String) {
        activities.removeAll { $0.id == id }
    }

    /// Clear an activity the person no longer wants to see, such as one
    /// that got stuck. It stays gone until its tool reports a new state.
    func dismiss(id: String) {
        guard let activity = activities.first(where: { $0.id == id }) else { return }
        dismissed[id] = activity.state
        activities.removeAll { $0.id == id }
    }

    /// Clear every activity the island is listing.
    func dismissAll() {
        for activity in activities { dismissed[activity.id] = activity.state }
        activities.removeAll()
    }

    private func nonEmpty(_ value: Any?) -> String? {
        (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Activities in the order the island lists them: needing you, then
    /// running, then finished; most recent first within each.
    var ordered: [LiveActivity] {
        let rank: [LiveActivity.State: Int] = [.attention: 0, .running: 1, .done: 2]
        return activities.enumerated()
            .sorted { (rank[$0.element.state]!, $0.offset) < (rank[$1.element.state]!, $1.offset) }
            .map(\.element)
    }

    /// Bring forward the app (and, where known, the window) an activity came
    /// from. A finished one is cleared once opened.
    func open(_ activity: LiveActivity) {
        onOpen?(activity)
        if activity.state == .done { activities.removeAll { $0.id == activity.id } }
        if activity.relaunches { Self.relaunch(); return }
        if let url = activity.url { NSWorkspace.shared.open(url); return }
        guard let bundleID = activity.app else { return }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            running.activate()
            if let window = activity.window {
                ChatAppWatcher.focus(chat: window, of: running.processIdentifier)
            }
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
