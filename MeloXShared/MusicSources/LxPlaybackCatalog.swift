import Foundation

/// Ported from Android `source/script/LxPlaybackCatalog.kt`.
/// Finds the same recording on wy/tx/kw/kg/mg (NetEase/QQ/Kuwo/Kugou/Migu)
/// by searching the platform's public catalog, matching with `TrackMatcher`,
/// and building the `musicInfo` object an LX script expects.
@MainActor
final class LxPlaybackCatalog {
    static let platforms = ["wy", "tx", "kw", "kg", "mg"]
    private static let tiers = ["128k", "320k", "flac", "flac24bit"]
    private static let safeOpaqueTrackIdPattern = "^[A-Za-z0-9]{1,80}$"

    /// Which origin tracks an LX resolver may handle (Android
    /// `LxPlaybackCatalog.supportsOriginalTrack`).
    static func supportsOriginalTrack(providerID: String, trackID: String) -> Bool {
        switch providerID {
        case "netease":
            return (Int(trackID) ?? 0) > 0
        case "qqmusic", "applemusic":
            return trackID.range(of: safeOpaqueTrackIdPattern, options: .regularExpression) != nil
        default:
            return false
        }
    }

    // MARK: - Candidate cache (64 entries, hit 300 s, empty 5 s)

    private struct LookupKey: Hashable {
        let title: String
        let artist: String
        let durationMs: Int
        let providerID: String
        let trackID: String
        let platform: String
    }

    private struct Entry {
        let expiresAt: Date
        let candidates: [[String: Any]]
    }

    private var cache: [LookupKey: Entry] = [:]
    private var cacheOrder: [LookupKey] = []

    /// Returns the matched `musicInfo` objects for `track` on `platform`
    /// (usually 0 or 1). Throws on network/timeout, like Android.
    func candidates(for track: LxTrack, platform: String) async throws -> [[String: Any]] {
        guard Self.platforms.contains(platform) else { return [] }
        if platform == "wy" {
            if track.providerID == "netease" {
                guard (Int(track.trackID) ?? 0) > 0 else { return [] }
                return [Self.metadata(for: track, platform: platform, id: track.trackID)]
            }
            guard track.providerID == "qqmusic" || track.providerID == "applemusic" else { return [] }
        }
        let key = LookupKey(
            title: track.title.trimmingCharacters(in: .whitespaces).lowercased(),
            artist: track.artists.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? "",
            durationMs: track.durationMs, providerID: track.providerID,
            trackID: track.trackID, platform: platform)
        if let entry = cache[key], entry.expiresAt > Date() { return entry.candidates }
        // 5 s lookup timeout (Android `withTimeoutOrNull(5_000)`); the
        // session below enforces it per request.
        let rows = try await Self.lookup(track: track, platform: platform)
        let lifetime: TimeInterval = rows.isEmpty ? 5 : 300
        cache[key] = Entry(expiresAt: Date().addingTimeInterval(lifetime), candidates: rows)
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        if cacheOrder.count > 64, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        return rows
    }

    // MARK: - Platform lookup

    private static func lookup(track: LxTrack, platform: String) async throws -> [[String: Any]] {
        if platform == "tx" && track.providerID == "qqmusic" {
            let id = track.trackID
            guard id.range(of: safeOpaqueTrackIdPattern, options: .regularExpression) != nil else { return [] }
            let node: [String: Any] = [
                "module": "music.pf_song_detail_svr",
                "method": "get_song_detail_yqq",
                "param": ["song_mid": id],
            ]
            let data = try await fetchJSON(
                url: "https://u.y.qq.com/cgi-bin/musicu.fcg",
                params: ["data": jsonString(["req": node])])
            let song = obj(obj(obj(data, "req"), "data"), "track_info")
            guard str(song, "mid") == id, !str(song, "id").isEmpty else { return [] }
            var info = metadata(for: track, platform: platform, id: str(song, "id"))
            info["songmid"] = id
            info["strMediaMid"] = str(obj(song, "file"), "media_mid")
            info["albumId"] = str(obj(song, "album"), "mid")
            info["albumMid"] = str(obj(song, "album"), "mid")
            return [info]
        }
        let query = ([track.title] + track.artists.prefix(2)).joined(separator: " ").prefix(256)
        let queryString = String(query)
        let matched: [String: Any]?
        switch platform {
        case "wy":
            let payload = try await fetchJSON(
                url: "https://interface.music.163.com/api/search/get/",
                params: ["s": queryString, "type": "1", "offset": "0", "limit": "5"])
            matched = match(origin: track, platform: platform, rows: rows(obj(payload, "result"), "songs").prefix(5))
        case "tx":
            let payload = try await fetchJSON(
                url: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp",
                params: ["w": queryString, "format": "json", "p": "1", "n": "5"])
            matched = match(origin: track, platform: platform, rows: rows(obj(obj(payload, "data"), "song"), "list").prefix(5))
        case "kw":
            let payload = try await fetchJSON(
                url: "https://search.kuwo.cn/r.s",
                params: ["all": queryString, "stype": "comprehensive", "correct": "1", "vipver": "1",
                         "encoding": "utf8", "rformat": "json", "mobi": "1",
                         "show_copyright_off": "1", "searchapi": "6"])
            let abslist = rows(payload, "content").flatMap { rows(obj($0, "musicpage"), "abslist") }
            matched = match(origin: track, platform: platform, rows: Array(abslist.prefix(5)))
        case "kg":
            let payload = try await fetchJSON(
                url: "https://songsearch.kugou.com/song_search_v2",
                params: ["keyword": queryString, "page": "1", "pagesize": "5",
                         "platform": "WebFilter", "filter": "2", "privilege_filter": "0"])
            matched = match(origin: track, platform: platform, rows: rows(obj(payload, "data"), "lists").prefix(5))
        case "mg":
            let payload = try await fetchJSON(
                url: "https://c.musicapp.migu.cn/v1.0/content/search_all.do",
                params: ["text": queryString, "pageNo": "1", "pageSize": "5", "isCopyright": "1",
                         "sort": "1", "searchSwitch": "{\"song\":1}"])
            let initial = Array(rows(obj(payload, "songResultData"), "result").prefix(5))
            // Migu search omits duration: read the catalog record first.
            let enriched = await withTaskGroup(of: [String: Any]?.self) { group in
                for row in initial where str(row, "name").trimmingCharacters(in: .whitespaces)
                    .caseInsensitiveCompare(track.title.trimmingCharacters(in: .whitespaces)) == .orderedSame {
                    group.addTask {
                        guard !str(row, "copyrightId").isEmpty else { return nil }
                        guard let details = try? await fetchJSON(
                            url: "https://c.musicapp.migu.cn/MIGUM3.0/v1.0/content/resourceinfo.do",
                            params: ["copyrightId": str(row, "copyrightId"), "resourceType": "2"]) else { return nil }
                        var row = row
                        if let detail = rows(details, "resource").first(where: {
                            str($0, "copyrightId") == str(row, "copyrightId")
                                && str($0, "contentId") == str(row, "contentId")
                        }) {
                            row["length"] = str(detail, "length")
                            row["songId"] = str(detail, "songId")
                            return row
                        }
                        return nil
                    }
                }
                var out: [[String: Any]] = []
                for await value in group { if let value { out.append(value) } }
                return out
            }
            matched = match(origin: track, platform: platform, rows: enriched.prefix(5))
        default:
            return []
        }
        return matched.map { [$0] } ?? []
    }

    // MARK: - Matching

    /// Matches platform search rows against `origin` and builds the LX `musicInfo`.
    static func match(origin: LxTrack, platform: String, rows: some Collection<[String: Any]>) -> [String: Any]? {
        var parsed: [(track: LxTrack, row: [String: Any])] = []
        for row in rows {
            guard let candidate = parseRow(row, platform: platform, origin: origin) else { continue }
            parsed.append((candidate, row))
        }
        let ranked = TrackMatcher.rank(origin: origin, candidates: parsed.map { $0.track })
        let selected = TrackMatcher.automatic(ranked)?.track
            ?? TrackMatcher.relaxedMatch(origin: origin, candidates: parsed.map { $0.track })
        guard let selected,
              let row = parsed.first(where: { $0.track == selected })?.row else { return nil }
        var info = metadata(for: selected, platform: platform, id: selected.trackID)
        switch platform {
        case "wy":
            info["albumId"] = str(obj(row, "album"), "id")
        case "tx":
            info["songmid"] = str(row, "songmid")
            let mediaMid = str(row, "strMediaMid")
            info["strMediaMid"] = mediaMid.isEmpty ? str(row, "media_mid") : mediaMid
            info["albumId"] = str(row, "albummid")
            info["albumMid"] = str(row, "albummid")
        case "kw":
            info["albumId"] = str(row, "ALBUMID")
        case "kg":
            info["hash"] = str(row, "FileHash")
            info["albumId"] = str(row, "AlbumID")
            var hashes: [(quality: String, hash: String)] = []
            for (tier, field) in zip(tiers, ["FileHash", "HQFileHash", "SQFileHash", "ResFileHash"]) {
                let hash = str(row, field)
                if !hash.isEmpty && hash.contains(where: { $0 != "0" }) { hashes.append((tier, hash)) }
            }
            setTypes(&info, hashes: hashes)
        case "mg":
            info["copyrightId"] = str(row, "copyrightId")
            info["contentId"] = str(row, "contentId")
            let song = str(row, "songId").isEmpty ? str(row, "id") : str(row, "songId")
            guard !song.isEmpty else { return nil }
            info["songmid"] = song
            info["songId"] = exactId(song)
            info["albumId"] = Self.rows(row, "albums").first.map { str($0, "id") } ?? ""
        default:
            break
        }
        return info
    }

    private static func parseRow(_ row: [String: Any], platform: String, origin: LxTrack) -> LxTrack? {
        let id: String
        let title: String
        let artists: [String]
        let album: String
        let durationMs: Int
        var version: String?
        switch platform {
        case "wy":
            id = str(row, "id")
            guard (Int(id) ?? 0) > 0 else { return nil }
            title = str(row, "name")
            artists = rows(row, "artists").map { str($0, "name") }
            album = str(obj(row, "album"), "name")
            durationMs = Int(str(row, "duration")) ?? 0
            if let alias = row["alias"] as? [Any] {
                version = alias.compactMap { $0 as? String }.joined(separator: " ")
            }
            // The catalog lists some demos under the studio title, even with the same duration.
            let demoPattern = "(?i)(?<![a-z])demo(?![a-z])|小样|小樣"
            let candidateText = "\(title) \(album) \(version ?? "")"
            let originText = "\(origin.title) \(origin.album) \(origin.version ?? "")"
            if containsDemo(candidateText, pattern: demoPattern) != containsDemo(originText, pattern: demoPattern) {
                return nil
            }
        case "tx":
            id = str(row, "songid")
            guard !str(row, "songmid").isEmpty else { return nil }
            title = str(row, "songname")
            artists = rows(row, "singer").map { str($0, "name") }
            album = str(row, "albumname")
            durationMs = secondsAsMillis(row, "interval")
        case "kw":
            id = str(row, "MUSICRID").components(separatedBy: "_").last ?? ""
            title = str(row, "SONGNAME")
            artists = str(row, "ARTIST").components(separatedBy: "&")
            album = str(row, "ALBUM")
            durationMs = secondsAsMillis(row, "DURATION")
        case "kg":
            id = str(row, "Audioid")
            guard !str(row, "FileHash").isEmpty else { return nil }
            let suffix = str(row, "Suffix")
            title = [str(row, "OriSongName"), suffix].filter { !$0.isEmpty }.joined(separator: " ")
            let singers = rows(row, "Singers").map { str($0, "name") }
            artists = singers.isEmpty ? str(row, "SingerName").components(separatedBy: "、") : singers
            album = str(row, "AlbumName")
            durationMs = secondsAsMillis(row, "Duration")
        case "mg":
            id = str(row, "contentId")
            guard !str(row, "copyrightId").isEmpty else { return nil }
            title = str(row, "name")
            artists = rows(row, "singers").map { str($0, "name") }
            album = rows(row, "albums").first.map { str($0, "name") } ?? ""
            let parts = str(row, "length").components(separatedBy: ":")
            guard (2...3).contains(parts.count),
                  parts.allSatisfy({ (Int($0) ?? -1) >= 0 && (Int($0) ?? 60) <= 59 }) else { return nil }
            durationMs = parts.reduce(0) { $0 * 60 + (Int($1) ?? 0) } * 1_000
        default:
            return nil
        }
        guard !id.isEmpty, !title.isEmpty, (1...86_400_000).contains(durationMs) else { return nil }
        return LxTrack(
            providerID: platform, trackID: id, title: title,
            artists: artists.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
            album: album, durationMs: durationMs, version: version, isrc: nil, explicit: nil)
    }

    private static func containsDemo(_ text: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // MARK: - musicInfo

    /// The `musicInfo` object an LX script's `playback.resolve` expects.
    static func metadata(for track: LxTrack, platform: String, id: String) -> [String: Any] {
        let seconds = track.durationMs / 1_000
        var info: [String: Any] = [
            "source": platform,
            "name": track.title,
            "singer": track.artists.joined(separator: "、"),
            "albumName": track.album,
            "albumId": "",
            "songmid": id,
            "songId": exactId(id),
            "interval": String(format: "%02d:%02d", seconds / 60, seconds % 60),
            "_interval": seconds,
            "img": track.artworkUrl.hasPrefix("https://") ? track.artworkUrl : "",
            "typeUrl": [String: Any](),
        ]
        setTypes(&info, hashes: tiers.map { ($0, "") })
        return info
    }

    private static func exactId(_ id: String) -> Any {
        if let number = Int64(id), (1...9_007_199_254_740_991).contains(number) { return number }
        return id
    }

    /// `types` is an ordered list (tier order, like Android's
    /// `tiers.associateWith`), so scripts iterating it see a stable order.
    private static func setTypes(_ info: inout [String: Any], hashes: [(quality: String, hash: String)]) {
        var list: [[String: Any]] = []
        var indexed: [String: [String: Any]] = [:]
        for (quality, hash) in hashes {
            var fields: [String: Any] = [:]
            if !hash.isEmpty { fields["hash"] = hash }
            indexed[quality] = fields
            var entry = fields
            entry["type"] = quality
            list.append(entry)
        }
        info["types"] = list
        info["_types"] = indexed
    }

    // MARK: - HTTP

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        return URLSession(configuration: configuration)
    }()

    private static func fetchJSON(url: String, params: [String: String]) async throws -> [String: Any] {
        guard var components = URLComponents(string: url) else { throw MusicSourceError("INVALID_RESPONSE") }
        components.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let requestURL = components.url else { throw MusicSourceError("INVALID_RESPONSE") }
        var request = URLRequest(url: requestURL)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        if requestURL.host?.hasSuffix(".qq.com") == true {
            request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MusicSourceError("NETWORK")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MusicSourceError("INVALID_RESPONSE")
        }
        return json
    }

    private static func jsonString(_ value: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    // MARK: - JSON helpers

    // Pure helpers, called from task-group (nonisolated) contexts too.
    nonisolated static func str(_ dict: [String: Any], _ key: String) -> String {
        switch dict[key] {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    nonisolated static func obj(_ dict: [String: Any], _ key: String) -> [String: Any] {
        dict[key] as? [String: Any] ?? [:]
    }

    nonisolated static func rows(_ dict: [String: Any], _ key: String) -> [[String: Any]] {
        dict[key] as? [[String: Any]] ?? []
    }

    nonisolated static func secondsAsMillis(_ dict: [String: Any], _ key: String) -> Int {
        (Int(str(dict, key)) ?? 0) * 1_000
    }
}
