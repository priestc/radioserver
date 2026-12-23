import Foundation

/// The built-in "Music of the 20's" channel. It is always in the channel list, next to
/// the channels of the user's own server (if they've added one).
///
/// Its songs come from two places:
/// * **The public server** (musicofthe20s.com by default): a radioserver in public
///   mode with every public-domain 1920s recording we could find. The app registers
///   for an anonymous listener token and gets its own queue.
/// * **The starter set**: 28 public-domain recordings (1920–1925) bundled in
///   DemoMusic/ (sources in demo_tracks.json). These play on first launch before
///   anything has downloaded, and whenever the public server can't be reached and the
///   cached server songs are running out. Offline playback must never depend on the
///   network (see CLAUDE.md).
///
/// It answers the same calls APIService makes of the user's own server (sync,
/// download, cover art, reset) so AudioPlayer's queueing, caching and offline logic
/// treat it like any other channel.
///
/// Ids are mapped into ranges of their own so they never collide with the user's
/// server: starter items `1e12 + seq*100 + trackIndex`, public-server items
/// `2e12 + serverItemId`, public-server albums `2e9 + serverAlbumId`.
actor TwentiesLibrary {
    static let shared = TwentiesLibrary()

    /// The user's server's channel ids are positive, so this can never collide with one.
    static let channelId = -1

    static let defaultServerURL = "https://musicofthe20s.com"

    /// The latest recording year that is public domain in the US right now (the year
    /// minus 101: 1925 during 2026, 1926 from 2027-01-01, …). The public server applies
    /// the same rule; this is only for display.
    static var publicDomainThroughYear: Int {
        Calendar(identifier: .gregorian).component(.year, from: Date()) - 101
    }

    static var channel: Channel {
        Channel(
            id: channelId, name: "Music of the 20's", yearMin: 1920,
            yearMax: min(1929, publicDomainThroughYear),
            genreGroup: nil, genre: "Public-domain recordings", artist: nil
        )
    }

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

    enum ItemSource: Hashable {
        case ownServer, starterSet, publicServer
    }

    private static let starterIdBase = 1_000_000_000_000
    private static let serverIdBase = 2_000_000_000_000
    private static let starterAlbumIdBase = 1_000_000_000
    private static let serverAlbumIdBase = 2_000_000_000
    /// Rough per-track file size, for when the channel's cache limit is set by size.
    private static let approxTrackMB = 1.5

    static func source(ofItem id: Int) -> ItemSource {
        if id >= serverIdBase { return .publicServer }
        if id >= starterIdBase { return .starterSet }
        return .ownServer
    }

    /// True for any song of this channel (starter set or public server).
    static func isTwentiesItem(_ id: Int) -> Bool { id >= starterIdBase }

    static func isTwentiesAlbum(_ albumId: Int) -> Bool { albumId >= starterAlbumIdBase }

    // MARK: - Settings

    /// The public server's address. Changeable in Settings → Advanced (for testing
    /// against another instance); a change forgets the listener token.
    static var serverURL: String {
        get {
            let saved = UserDefaults.standard.string(forKey: "twentiesServerURL")?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return saved.isEmpty ? defaultServerURL : saved
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "twentiesServerURL")
            UserDefaults.standard.removeObject(forKey: "twentiesListenerToken")
            UserDefaults.standard.removeObject(forKey: "twentiesServerChannelId")
        }
    }

    private static var serverBase: URL? {
        var text = serverURL
        if !text.hasPrefix("http") { text = "https://" + text }
        return URL(string: text)
    }

    // MARK: - State

    private let tracks: [Track]
    private let loadError: String?
    private var state: State
    private var registration: Task<String, Error>?

    private struct State: Codable {
        var nextSequence = 1
        /// Unplayed starter-set item ids handed out, in order.
        var outstanding: [Int] = []
        /// Starter-set track indexes played most recently, newest last.
        var recent: [Int] = []
        /// Public-server items from the last successful sync that haven't been
        /// reported played. Used to judge whether the cache is running dry while the
        /// server is unreachable.
        var serverUnplayed: [SongItem] = []
        var everSyncedWithServer = false

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            nextSequence = try c.decodeIfPresent(Int.self, forKey: .nextSequence) ?? 1
            outstanding = try c.decodeIfPresent([Int].self, forKey: .outstanding) ?? []
            recent = try c.decodeIfPresent([Int].self, forKey: .recent) ?? []
            serverUnplayed = try c.decodeIfPresent([SongItem].self, forKey: .serverUnplayed) ?? []
            everSyncedWithServer = try c.decodeIfPresent(Bool.self, forKey: .everSyncedWithServer) ?? false
        }
    }

    // Kept from when this was the demo channel, so an upgrade keeps its queue.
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

    /// The bundled starter set (also listed in Settings → Starter Set Credits).
    static func bundledTracks() throws -> [Track] {
        guard let url = Bundle.main.url(forResource: "demo_tracks", withExtension: "json") else {
            throw TwentiesError.unavailable("The built-in songs are missing from the app bundle")
        }
        do {
            return try JSONDecoder().decode([Track].self, from: Data(contentsOf: url))
        } catch {
            throw TwentiesError.unavailable("The built-in song list is unreadable: \(error.localizedDescription)")
        }
    }

    // MARK: - Sync

    func sync(played: [PlayedSong], nowPlaying: (id: Int, startedAt: Date)?, bufferCacheMB: Int,
              targetDurationSeconds: Double?, reason: String, silent: Bool) async throws -> [SongItem] {
        recordPlayed(played)
        let serverPlayed = played.filter { Self.source(ofItem: $0.song.id) == .publicServer }

        do {
            let serverItems = try await serverSync(
                played: serverPlayed, nowPlaying: nowPlaying, bufferCacheMB: bufferCacheMB,
                targetDurationSeconds: targetDurationSeconds, reason: reason, silent: silent
            )
            state.serverUnplayed = serverItems
            state.everSyncedWithServer = true
            save()
            // Starter songs already handed out stay queued (they're already on the
            // device); no new ones are added while the server is answering.
            return state.outstanding.compactMap(starterSong(for:)) + serverItems
        } catch {
            if error.isCancellation { throw error }
            // The public server is unreachable. Keep music going from the starter set
            // when what's left of the server's songs won't cover the cache target.
            // The failure is already logged by serverSync.
            guard loadError == nil else { throw error }
            let serverSeconds = state.serverUnplayed.reduce(0) { $0 + ($1.duration ?? 180) }
            let target = targetDurationSeconds ?? Double(bufferCacheMB) / Self.approxTrackMB * 180
            if state.everSyncedWithServer && serverSeconds >= target {
                throw error
            }
            topUpStarterSet(targetSeconds: max(0, target - serverSeconds))
            return state.outstanding.compactMap(starterSong(for:)) + state.serverUnplayed
        }
    }

    /// Marks songs as played: starter songs so they aren't handed out again, public
    /// server songs so they no longer count as cached-and-unplayed. Songs from the
    /// user's own server are ignored.
    func recordPlayed(_ played: [PlayedSong]) {
        let ids = Set(played.map(\.song.id).filter(Self.isTwentiesItem))
        guard !ids.isEmpty else { return }
        let finished = state.outstanding.filter { ids.contains($0) }
        state.outstanding.removeAll { ids.contains($0) }
        state.recent = Array((state.recent + finished.map(Self.trackIndex(of:))).suffix(3))
        state.serverUnplayed.removeAll { ids.contains($0.id) }
        save()
    }

    func resetQueue(played: [PlayedSong], keepId: Int?) async throws {
        recordPlayed(played)
        state.outstanding = state.outstanding.filter { $0 == keepId }
        state.serverUnplayed = state.serverUnplayed.filter { $0.id == keepId }
        save()

        let serverPlayed = played.filter { Self.source(ofItem: $0.song.id) == .publicServer }
        let serverKeep = keepId.flatMap { Self.source(ofItem: $0) == .publicServer ? $0 - Self.serverIdBase : nil }
        var body: [String: Any] = ["played": Self.playedPayload(serverPlayed)]
        if let channelId = try await serverChannelId() { body["channel_ids"] = [channelId] } else { body["channel_ids"] = [NSNull()] }
        if let serverKeep { body["keep_id"] = serverKeep }
        _ = try await authorizedPOST("/library/api/reset_queue/", body: body, timeout: 60, what: "Queue reset", silent: false)
        AppLogger.shared.log(.apiSuccess, "\(Self.channel.name): server reset the queue")
    }

    // MARK: - Downloads and artwork

    func downloadSong(playlistItemId: Int, lowBitrate: Bool, fileExtension: String) async throws -> URL {
        switch Self.source(ofItem: playlistItemId) {
        case .starterSet:
            return try copyStarterSong(playlistItemId)
        case .publicServer:
            return try await downloadServerSong(playlistItemId, lowBitrate: lowBitrate, fileExtension: fileExtension)
        case .ownServer:
            throw TwentiesError.unavailable("Song #\(playlistItemId) isn't from \(Self.channel.name)")
        }
    }

    /// Cover art for a starter-set or public-server album: (data, HTTP status).
    func coverArt(albumId: Int) async throws -> (Data, Int) {
        if albumId >= Self.serverAlbumIdBase {
            guard let base = Self.serverBase else { throw APIError.invalidURL }
            let url = base.appendingPathComponent("/library/cover/\(albumId - Self.serverAlbumIdBase)/")
            var request = URLRequest(url: url)
            request.timeoutInterval = 8
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let index = albumId - Self.starterAlbumIdBase
        guard tracks.indices.contains(index) else { return (Data(), 404) }
        let name = tracks[index].artwork
        guard let url = Bundle.main.url(forResource: (name as NSString).deletingPathExtension,
                                        withExtension: (name as NSString).pathExtension),
              let data = try? Data(contentsOf: url) else { return (Data(), 404) }
        return (data, 200)
    }

    // MARK: - Starter set

    private func topUpStarterSet(targetSeconds: Double) {
        // Leave a few tracks out of every hand-out so the same song can't come round
        // again immediately — the set is small.
        let maxItems = max(1, tracks.count - 3)
        var items = state.outstanding
        func queuedSeconds() -> Double {
            items.reduce(0) { $0 + tracks[Self.trackIndex(of: $1)].duration }
        }
        while items.count < maxItems && queuedSeconds() < targetSeconds {
            let queuedTracks = Set(items.map(Self.trackIndex(of:)))
            let recent = Set(state.recent)
            let unqueued = tracks.indices.filter { !queuedTracks.contains($0) }
            let fresh = unqueued.filter { !recent.contains($0) }
            guard let pick = (fresh.isEmpty ? unqueued : fresh).randomElement() else { break }
            items.append(Self.starterIdBase + state.nextSequence * 100 + pick)
            state.nextSequence += 1
        }
        state.outstanding = items
        save()
    }

    /// Copies the bundled recording into the song cache, exactly where a download
    /// would have put it.
    private func copyStarterSong(_ playlistItemId: Int) throws -> URL {
        if let loadError { throw TwentiesError.unavailable(loadError) }
        let index = Self.trackIndex(of: playlistItemId)
        guard tracks.indices.contains(index) else {
            throw TwentiesError.unavailable("Built-in song #\(playlistItemId) doesn't exist")
        }
        let track = tracks[index]
        let ext = (track.file as NSString).pathExtension
        let cache = CacheManager.shared
        if cache.hasCached(playlistItemId: playlistItemId, ext: ext) {
            return cache.fileURL(for: playlistItemId, ext: ext)
        }
        guard let source = Bundle.main.url(forResource: (track.file as NSString).deletingPathExtension, withExtension: ext) else {
            throw TwentiesError.unavailable("\(track.file) is missing from the app bundle")
        }
        let dest = cache.prepareDestination(for: playlistItemId, ext: ext)
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }

    private static func trackIndex(of itemId: Int) -> Int {
        (itemId - starterIdBase) % 100
    }

    private func starterSong(for itemId: Int) -> SongItem? {
        let index = Self.trackIndex(of: itemId)
        guard tracks.indices.contains(index) else { return nil }
        let track = tracks[index]
        return SongItem(
            id: itemId, title: track.title, artist: track.artist, album: track.album,
            albumId: Self.starterAlbumIdBase + index, year: track.year, duration: track.duration,
            fileFormat: (track.file as NSString).pathExtension,
            // The bundled files are already loudness-normalized.
            replaygainTrackGain: nil
        )
    }

    // MARK: - Public server

    private func serverSync(played: [PlayedSong], nowPlaying: (id: Int, startedAt: Date)?, bufferCacheMB: Int,
                            targetDurationSeconds: Double?, reason: String, silent: Bool) async throws -> [SongItem] {
        var body: [String: Any] = ["played": Self.playedPayload(played), "buffer_cache_mb": bufferCacheMB]
        if let np = nowPlaying, Self.source(ofItem: np.id) == .publicServer {
            body["now_playing"] = ["id": np.id - Self.serverIdBase, "started_at": Self.isoFormatter.string(from: np.startedAt)]
        }
        if let channelId = try await serverChannelId() { body["channel_id"] = channelId }
        if let target = targetDurationSeconds { body["target_duration_seconds"] = target }

        let data = try await authorizedPOST("/library/api/client_sync/", body: body, timeout: 10,
                                             what: "Sync (trigger: \(reason))", silent: silent)
        let items = try JSONDecoder().decode(SyncResponse.self, from: data).download
        return items.map { item in
            SongItem(
                id: item.id + Self.serverIdBase, title: item.title, artist: item.artist, album: item.album,
                albumId: item.albumId.map { $0 + Self.serverAlbumIdBase }, year: item.year,
                duration: item.duration, fileFormat: item.fileFormat,
                replaygainTrackGain: item.replaygainTrackGain
            )
        }
    }

    private func downloadServerSong(_ playlistItemId: Int, lowBitrate: Bool, fileExtension: String) async throws -> URL {
        let cache = CacheManager.shared
        let ext = lowBitrate ? "mp3" : fileExtension
        if cache.hasCached(playlistItemId: playlistItemId, ext: ext) {
            return cache.fileURL(for: playlistItemId, ext: ext)
        }
        guard let base = Self.serverBase else { throw APIError.invalidURL }
        let endpoint = lowBitrate ? "download_song_lowbitrate" : "download_song"
        let url = base.appendingPathComponent("/library/api/\(endpoint)/\(playlistItemId - Self.serverIdBase)/")
        let token = try await listenerToken()
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw APIError.serverError((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if let expected = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) {
            let actual = ((try? FileManager.default.attributesOfItem(atPath: tempURL.path))?[.size] as? NSNumber)?.int64Value ?? -1
            if actual != expected {
                try? FileManager.default.removeItem(at: tempURL)
                AppLogger.shared.log(.downloadFailure, "Download was cut off partway through", details: "GET \(url.absoluteString) — expected \(expected)B, got \(actual)B")
                throw APIError.incompleteDownload(expected: expected, actual: actual)
            }
        }
        let dest = cache.prepareDestination(for: playlistItemId, ext: ext)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    /// The public server's channel to play (its first), or nil for all of its music.
    /// Remembered so the lookup happens once per server.
    private func serverChannelId() async throws -> Int? {
        if let saved = UserDefaults.standard.object(forKey: "twentiesServerChannelId") as? Int {
            return saved == 0 ? nil : saved
        }
        guard let base = Self.serverBase else { throw APIError.invalidURL }
        let token = try await listenerToken()
        var request = URLRequest(url: base.appendingPathComponent("/library/api/channels/"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppLogger.shared.log(.apiFailure, "\(Self.channel.name): couldn't load the server's channels", details: "GET \(request.url!.absoluteString) → \(code)")
            throw APIError.serverError(code)
        }
        let id = try JSONDecoder().decode(ChannelsResponse.self, from: data).channels.first?.id
        UserDefaults.standard.set(id ?? 0, forKey: "twentiesServerChannelId")
        return id
    }

    /// The anonymous listener token for the public server, registering for one the
    /// first time. Concurrent callers share one registration.
    private func listenerToken() async throws -> String {
        if let token = UserDefaults.standard.string(forKey: "twentiesListenerToken"), !token.isEmpty {
            return token
        }
        if let registration { return try await registration.value }
        let task = Task<String, Error> {
            guard let base = Self.serverBase else { throw APIError.invalidURL }
            let url = base.appendingPathComponent("/library/api/listeners/")
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 10
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 201,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = json["token"] as? String else {
                AppLogger.shared.log(.apiFailure, "\(Self.channel.name): couldn't register with the server", details: "POST \(url.absoluteString) → \(code)")
                throw APIError.serverError(code)
            }
            UserDefaults.standard.set(token, forKey: "twentiesListenerToken")
            AppLogger.shared.log(.apiSuccess, "\(Self.channel.name): registered with \(base.host ?? "the server")")
            return token
        }
        registration = task
        defer { registration = nil }
        return try await task.value
    }

    /// POSTs JSON with the listener token. If the server no longer knows the token
    /// (its database was reset), registers again and retries once.
    private func authorizedPOST(_ path: String, body: [String: Any], timeout: TimeInterval, what: String, silent: Bool) async throws -> Data {
        guard let base = Self.serverBase else { throw APIError.invalidURL }
        let url = base.appendingPathComponent(path)
        for attempt in 0..<2 {
            let token = try await listenerToken()
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = timeout
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 && attempt == 0 {
                    UserDefaults.standard.removeObject(forKey: "twentiesListenerToken")
                    continue
                }
                guard code == 200 else {
                    if !silent {
                        AppLogger.shared.log(.apiFailure, "\(Self.channel.name): \(what) failed", details: "POST \(url.absoluteString) → \(code)")
                    }
                    throw APIError.serverError(code)
                }
                return data
            } catch let error as APIError {
                throw error
            } catch {
                if !silent && !error.isCancellation {
                    AppLogger.shared.log(.apiFailure, "\(Self.channel.name): \(what) failed — \(error.localizedDescription)", details: "POST \(url.absoluteString)")
                }
                throw error
            }
        }
        throw APIError.serverError(401)
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func playedPayload(_ played: [PlayedSong]) -> [[String: Any]] {
        played.map {
            ["id": $0.song.id - serverIdBase, "played_at": isoFormatter.string(from: $0.playedAt), "skipped": $0.skipped]
        }
    }

    private func save() {
        do {
            try JSONEncoder().encode(state).write(to: Self.stateURL, options: .atomic)
        } catch {
            AppLogger.shared.log(.playbackError, "Couldn't save the \(Self.channel.name) queue — \(error.localizedDescription)")
        }
    }
}

enum TwentiesError: LocalizedError {
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        }
    }
}
