import Foundation

/// The built-in demo channel: public-domain recordings from 1920–1925 bundled in
/// DemoMusic/ (sources in demo_tracks.json). It is always in the channel list, next to
/// the server's channels, so the app plays music with no server at all — which is also
/// how App Review tries it.
///
/// It answers the same calls APIService makes of the real server — sync, download,
/// cover art, reset — so AudioPlayer's queueing, caching and offline logic treat it
/// like any other channel. Like the server, it hands out playlist items with
/// ever-increasing ids and keeps track of which are still unplayed.
actor DemoLibrary {
    static let shared = DemoLibrary()

    /// Server channel ids are positive, so this can never collide with one.
    static let channelId = -1

    static let channel = Channel(
        id: channelId, name: "Roaring Twenties (Demo)", yearMin: 1920, yearMax: 1925,
        genreGroup: nil, genre: "Jazz, blues & dance bands · built in", artist: nil
    )

    struct Track: Codable {
        let file: String
        let artwork: String
        let title: String
        let artist: String
        let album: String
        let year: Int
        let duration: Double
        let source: String
        let license: String
    }

    /// Demo playlist item ids are `idBase + sequence * 100 + trackIndex`. Real server ids
    /// are nowhere near this range, so the two can never be confused, and the track is
    /// recoverable from the id alone (no lookup table to lose).
    private static let idBase = 1_000_000_000_000
    /// Album ids for the demo's cover art (one per track), far above any server album id.
    private static let albumIdBase = 1_000_000_000
    /// Rough per-track file size, for when the channel's cache limit is set by size.
    private static let approxTrackMB = 1.5

    private let tracks: [Track]
    private let loadError: String?
    private var state: State

    private struct State: Codable {
        var nextSequence = 1
        /// Unplayed item ids handed out, in order.
        var outstanding: [Int] = []
        /// Track indexes played most recently, newest last.
        var recent: [Int] = []
    }

    private static var stateURL: URL { AppPaths.file("demo_channel_state.json") }

    init() {
        do {
            tracks = try Self.bundledTracks()
            loadError = nil
        } catch {
            tracks = []
            loadError = error.localizedDescription
        }
        if let data = try? Data(contentsOf: Self.stateURL),
           let saved = try? JSONDecoder().decode(State.self, from: data) {
            state = saved
        } else {
            state = State()
        }
    }

    static func isDemoItem(_ id: Int) -> Bool { id >= idBase }

    static func isDemoAlbum(_ albumId: Int) -> Bool {
        albumId >= albumIdBase && albumId < albumIdBase + 100
    }

    /// The bundled track list (also shown in Settings → Demo Channel Credits).
    static func bundledTracks() throws -> [Track] {
        guard let url = Bundle.main.url(forResource: "demo_tracks", withExtension: "json") else {
            throw DemoError.unavailable("Demo music is missing from the app bundle")
        }
        do {
            return try JSONDecoder().decode([Track].self, from: Data(contentsOf: url))
        } catch {
            throw DemoError.unavailable("Demo track list is unreadable: \(error.localizedDescription)")
        }
    }

    // MARK: - Server-like calls

    func sync(played: [PlayedSong], channelId: Int?, bufferCacheMB: Int, targetDurationSeconds: Double?) throws -> [SongItem] {
        if let loadError { throw DemoError.unavailable(loadError) }
        recordPlayed(played)

        // Leave a few tracks out of every hand-out so the same song can't come round
        // again immediately — the library is small.
        let maxItems = max(1, tracks.count - 3)
        var items = state.outstanding
        func queuedSeconds() -> Double {
            items.reduce(0) { $0 + tracks[Self.trackIndex(of: $1)].duration }
        }
        func wantsMore() -> Bool {
            guard items.count < maxItems else { return false }
            if let target = targetDurationSeconds { return queuedSeconds() < target }
            return Double(items.count) * Self.approxTrackMB < Double(bufferCacheMB)
        }
        while wantsMore() {
            let queuedTracks = Set(items.map(Self.trackIndex(of:)))
            let recent = Set(state.recent)
            let unqueued = tracks.indices.filter { !queuedTracks.contains($0) }
            let fresh = unqueued.filter { !recent.contains($0) }
            guard let pick = (fresh.isEmpty ? unqueued : fresh).randomElement() else { break }
            items.append(Self.idBase + state.nextSequence * 100 + pick)
            state.nextSequence += 1
        }
        state.outstanding = items
        save()
        return items.map(song(for:))
    }

    /// Marks demo songs as played so they aren't handed out again. Songs from a server
    /// in the list are ignored.
    func recordPlayed(_ played: [PlayedSong]) {
        let ids = Set(played.map(\.song.id).filter(Self.isDemoItem))
        guard !ids.isEmpty else { return }
        let finished = state.outstanding.filter { ids.contains($0) }
        guard !finished.isEmpty else { return }
        state.outstanding.removeAll { ids.contains($0) }
        state.recent = Array((state.recent + finished.map(Self.trackIndex(of:))).suffix(3))
        save()
    }

    func resetQueue(played: [PlayedSong], keepId: Int?) {
        recordPlayed(played)
        state.outstanding = state.outstanding.filter { $0 == keepId }
        save()
    }

    /// Copies the bundled recording into the song cache, exactly where a download from
    /// the server would have put it.
    func downloadSong(playlistItemId: Int) throws -> URL {
        if let loadError { throw DemoError.unavailable(loadError) }
        let index = Self.trackIndex(of: playlistItemId)
        guard tracks.indices.contains(index) else {
            throw DemoError.unavailable("Demo song #\(playlistItemId) doesn't exist")
        }
        let track = tracks[index]
        let ext = (track.file as NSString).pathExtension
        let cache = CacheManager.shared
        if cache.hasCached(playlistItemId: playlistItemId, ext: ext) {
            return cache.fileURL(for: playlistItemId, ext: ext)
        }
        guard let source = Bundle.main.url(forResource: (track.file as NSString).deletingPathExtension, withExtension: ext) else {
            throw DemoError.unavailable("\(track.file) is missing from the app bundle")
        }
        let dest = cache.prepareDestination(for: playlistItemId, ext: ext)
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }

    /// The bundled cover for a demo album id, or nil if there isn't one.
    static func coverArt(albumId: Int) -> Data? {
        guard isDemoAlbum(albumId), let tracks = try? bundledTracks() else { return nil }
        let index = albumId - albumIdBase
        guard tracks.indices.contains(index) else { return nil }
        let name = tracks[index].artwork
        guard let url = Bundle.main.url(forResource: (name as NSString).deletingPathExtension,
                                        withExtension: (name as NSString).pathExtension) else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: - Helpers

    private static func trackIndex(of itemId: Int) -> Int {
        (itemId - idBase) % 100
    }

    private func song(for itemId: Int) -> SongItem {
        let index = Self.trackIndex(of: itemId)
        let track = tracks[index]
        return SongItem(
            id: itemId, title: track.title, artist: track.artist, album: track.album,
            albumId: Self.albumIdBase + index, year: track.year, duration: track.duration,
            fileFormat: (track.file as NSString).pathExtension,
            // The bundled files are already loudness-normalized.
            replaygainTrackGain: nil
        )
    }

    private func save() {
        do {
            try JSONEncoder().encode(state).write(to: Self.stateURL, options: .atomic)
        } catch {
            AppLogger.shared.log(.playbackError, "Couldn't save the demo channel's queue — \(error.localizedDescription)")
        }
    }
}

enum DemoError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        }
    }
}
