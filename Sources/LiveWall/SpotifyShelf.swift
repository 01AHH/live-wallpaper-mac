import AppKit
import SwiftUI

/// Something on Spotify saved to play from the island: a playlist, album,
/// artist, song, podcast or episode.
struct SpotifyItem: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case playlist, album, artist, track, show, episode

        var label: String {
            switch self {
            case .track: return "Song"
            case .show:  return "Podcast"
            default:     return rawValue.capitalized
            }
        }
    }

    let kind: Kind
    let spotifyID: String
    /// Missing when Spotify wouldn't say, as with a private playlist.
    var title: String?
    var artwork: URL?

    var id: String { uri }
    var uri: String { "spotify:\(kind.rawValue):\(spotifyID)" }
    var webURL: URL { URL(string: "https://open.spotify.com/\(kind.rawValue)/\(spotifyID)")! }
    var name: String { title ?? "Spotify \(kind.label.lowercased())" }

    init(kind: Kind, spotifyID: String) {
        self.kind = kind
        self.spotifyID = spotifyID
    }

    /// Reads a share link (`https://open.spotify.com/playlist/…?si=…`, with or
    /// without a language prefix) or a `spotify:playlist:…` URI. The ID ends up
    /// in an AppleScript, so only letters and digits are let through.
    init?(link: String) {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String]
        if text.lowercased().hasPrefix("spotify:") {
            parts = text.split(separator: ":").dropFirst().map(String.init)
        } else {
            let full = text.contains("://") ? text : "https://" + text
            guard let url = URLComponents(string: full), url.host?.lowercased() == "open.spotify.com" else { return nil }
            parts = url.path.split(separator: "/").map(String.init)
        }
        while let first = parts.first, Kind(rawValue: first) == nil { parts.removeFirst() }
        guard parts.count >= 2, let kind = Kind(rawValue: parts[0]),
              parts[1].range(of: "^[A-Za-z0-9]{22}$", options: .regularExpression) != nil else { return nil }
        self.init(kind: kind, spotifyID: parts[1])
    }

    /// This item with its name and artwork from Spotify's public oEmbed
    /// endpoint, which needs no login; unchanged if that can't be reached.
    func withDetails() async -> SpotifyItem {
        var oembed = URLComponents(string: "https://open.spotify.com/oembed")!
        oembed.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        guard let (data, response) = try? await URLSession.shared.data(from: oembed.url!),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return self }
        var item = self
        if let title = json["title"] as? String, !title.isEmpty { item.title = title }
        if let art = json["thumbnail_url"] as? String { item.artwork = URL(string: art) }
        return item
    }

    /// Play it in the Spotify app, opening Spotify first if need be. Reports
    /// back whether Spotify took the command.
    func play(then done: @escaping @MainActor (Bool) -> Void) {
        // A freshly opened Spotify refuses commands for a few seconds.
        let source = """
        tell application "Spotify"
            launch
            repeat 20 times
                try
                    get player state
                    exit repeat
                on error number code
                    if code is -1743 then error number code
                    delay 0.5
                end try
            end repeat
            play track "\(uri)"
        end tell
        """
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&error)
            if let error { NSLog("LiveWall: couldn't play from Spotify: \(error)") }
            let worked = error == nil
            DispatchQueue.main.async { MainActor.assumeIsolated { done(worked) } }
        }
    }
}

/// Settings: paste a Spotify link to save it, and remove saved ones.
struct SpotifySettingsSection: View {
    @ObservedObject var settings: AppSettings
    @State private var link = ""
    @State private var problem: String?
    @State private var adding = false

    var body: some View {
        Section {
            HStack {
                TextField("Spotify link", text: $link, prompt: Text("Paste a playlist link"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                    .onChange(of: link) { problem = nil }
                Button("Add", action: add)
                    .disabled(adding || link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            ForEach(settings.spotifyItems) { item in
                HStack(spacing: 10) {
                    SpotifyArtwork(item: item, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1)
                        Text(item.kind.label).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        settings.spotifyItems.removeAll { $0.id == item.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove")
                    .accessibilityLabel("Remove \(item.name)")
                }
            }
        } header: {
            Text("Spotify")
        } footer: {
            Text("In Spotify, choose Share, then Copy link. Saved playlists, albums, artists, songs and podcasts play from the Dynamic Island while Music is on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func add() {
        guard !adding, !link.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        guard let item = SpotifyItem(link: link) else {
            problem = "That isn't a Spotify link. It should start with https://open.spotify.com/"
            return
        }
        guard !settings.spotifyItems.contains(where: { $0.id == item.id }) else {
            problem = "You've already added that one."
            return
        }
        adding = true
        Task {
            let detailed = await item.withDetails()
            settings.spotifyItems.append(detailed)
            link = ""
            adding = false
        }
    }
}

struct SpotifyArtwork: View {
    let item: SpotifyItem
    let size: CGFloat

    var body: some View {
        AsyncImage(url: item.artwork) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            ZStack {
                Rectangle().fill(.gray.opacity(0.25))
                Image(systemName: "music.note.list")
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2, style: .continuous))
    }
}

/// The island's row of saved Spotify items; click one to play it.
struct SpotifyShelfRow: View {
    let items: [SpotifyItem]
    /// Artwork only, to fit several beside the player.
    var compact = false
    let play: (SpotifyItem) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(items) { item in SpotifyChip(item: item, compact: compact) { play(item) } }
            }
        }
        .scrollIndicators(.never)   // hidden still leaves room for one with a mouse
        .frame(height: IslandModel.Metrics.spotifyRow)
    }
}

private struct SpotifyChip: View {
    let item: SpotifyItem
    let compact: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                SpotifyArtwork(item: item, size: 22)
                    .overlay {
                        if hovering {
                            RoundedRectangle(cornerRadius: 4.4, style: .continuous).fill(.black.opacity(0.5))
                            Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(.white)
                        }
                    }
                if !compact {
                    Text(item.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: 140, alignment: .leading)
                        .fixedSize()
                }
            }
            .padding(.leading, 5)
            .padding(.trailing, compact ? 5 : 10)
            .frame(height: IslandModel.Metrics.spotifyRow)
            .background(.white.opacity(hovering ? 0.2 : 0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Play \(item.name)")
        .accessibilityLabel("Play \(item.name)")
    }
}
