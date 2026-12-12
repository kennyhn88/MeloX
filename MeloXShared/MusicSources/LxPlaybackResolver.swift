import Foundation

/// iOS port of Android's LX fallback (`PlaybackResolver` + `ScriptMusicProvider
/// .resolveOriginalTrack`).
///
/// When a catalog source (e.g. Apple Music) has no `playback.resolve`, or its
/// own resolve fails, the track is matched on wy/tx/kw/kg/mg
/// (`LxPlaybackCatalog` + `TrackMatcher`) and an installed LX resolver
/// plugin supplies the audio URL, which is probed (`LxAudioProbe`) before
/// playback so preview-only clips are rejected.
///
/// LX scripts run through the existing `LxCompatibility` shim in a session
/// worker (`MusicSourceOperation.run(..., sessionScript:)`), which keeps the
/// handler alive across host fetch turns.
@MainActor
final class LxPlaybackResolver {
    static let shared = LxPlaybackResolver()

    /// Inspect results per package digest (Android caches per provider revision).
    private var qualitiesCache: [String: [String: [String]]] = [:]
    private let catalog = LxPlaybackCatalog()

    /// Quality ladder for a requested quality (Android `resolveOriginalTrack`).
    /// iOS always asks for "standard" today; the ladder is kept so a higher
    /// request degrades gracefully.
    static func levels(for quality: String) -> [String] {
        switch quality.lowercased() {
        case "standard", "128k": return ["128k"]
        case "higher", "exhigh", "320k": return ["320k", "128k"]
        case "lossless", "flac": return ["flac", "320k", "128k"]
        default: return ["flac24bit", "flac", "320k", "128k"]
        }
    }

    static func musicQuality(for lxQuality: String) -> MusicQuality? {
        switch lxQuality.lowercased() {
        case "128k", "standard": return .standard
        case "320k", "exhigh": return .high
        case "flac", "lossless": return .lossless
        case "flac24bit", "hires": return .hiResolution
        default: return nil
        }
    }

    /// Enabled LX resolver plugins, Kulao LX first (Android's default
    /// fallback order), then by name.
    func lxPackages(in library: MusicSourceLibrary) -> [MusicSourcePackage] {
        library.enabled.filter { $0.manifest.isLxResolver }.sorted { a, b in
            if a.id == LxCompatibility.preferredResolverID { return true }
            if b.id == LxCompatibility.preferredResolverID { return false }
            return a.manifest.name.localizedStandardCompare(b.manifest.name) == .orderedAscending
        }
    }

    /// The platform -> quality levels an LX plugin declares (`inspect`).
    func qualities(for package: MusicSourcePackage) async throws -> [String: [String]] {
        if let cached = qualitiesCache[package.digest] { return cached }
        guard let sessionScript = LxCompatibility.workerScript(lxScript: package.script) else {
            throw MusicSourceError("UNSUPPORTED")
        }
        let operation = try await MusicSourceOperation(package: package)
        let result = try await operation.run("inspect", parameters: [:], sessionScript: sessionScript)
        guard let qualities = result["qualities"] as? [String: [String]] else {
            throw MusicSourceError("INVALID_RESPONSE")
        }
        qualitiesCache[package.digest] = qualities
        return qualities
    }

    /// Resolve `track` to playable audio via LX plugins. Returns the first
    /// probed-valid URL; throws `UNAVAILABLE` when nothing resolves.
    func resolve(_ track: LxTrack, quality: String, in library: MusicSourceLibrary) async throws -> PlaybackSource {
        let levels = Self.levels(for: quality)
        // Android resolves the origin platform first (wy for NetEase/Apple Music).
        let origin = track.providerID == "netease" || track.providerID == "applemusic" ? "wy" : "tx"
        let packages = lxPackages(in: library)
        guard !packages.isEmpty else { throw MusicSourceError("UNAVAILABLE") }
        // Up to 3 resolver plugins (Kulao first); each tries its platforms.
        for package in packages.prefix(3) {
            try Task.checkCancellation()
            let qualities: [String: [String]]
            do { qualities = try await self.qualities(for: package) } catch {
                if error is CancellationError { throw error }
                continue
            }
            let platforms = LxPlaybackCatalog.platforms.filter { platform in
                guard let supported = qualities[platform] else { return false }
                return levels.contains(where: supported.contains)
            }.sorted { a, b in
                if a == origin { return true }
                if b == origin { return false }
                return a < b
            }
            guard !platforms.isEmpty else { continue }
            if let source = await resolveViaPlatforms(track, levels: levels, platforms: platforms, package: package) {
                return source
            }
        }
        throw MusicSourceError("UNAVAILABLE")
    }

    /// Try the platforms concurrently (first probed-valid audio wins),
    /// mirroring Android's 3-way race.
    private func resolveViaPlatforms(_ track: LxTrack, levels: [String], platforms: [String], package: MusicSourcePackage) async -> PlaybackSource? {
        await withTaskGroup(of: PlaybackSource?.self) { group in
            for platform in platforms {
                group.addTask {
                    try? await self.resolveViaPlatform(track, levels: levels, platform: platform, package: package)
                }
            }
            for await result in group {
                if let source = result {
                    group.cancelAll()
                    return source
                }
            }
            return nil
        }
    }

    private func resolveViaPlatform(_ track: LxTrack, levels: [String], platform: String, package: MusicSourcePackage) async throws -> PlaybackSource {
        try Task.checkCancellation()
        let candidates = try await catalog.candidates(for: track, platform: platform)
        guard let musicInfo = candidates.first else { throw MusicSourceError("NOT_FOUND") }
        guard let sessionScript = LxCompatibility.workerScript(lxScript: package.script) else {
            throw MusicSourceError("UNSUPPORTED")
        }
        let operation = try await MusicSourceOperation(package: package)
        for quality in levels {
            try Task.checkCancellation()
            // Kugou only has a URL for a tier it actually lists.
            if platform == "kg",
               let types = musicInfo["_types"] as? [String: [String: Any]],
               types[quality] == nil {
                continue
            }
            let result: [String: Any]
            do {
                result = try await operation.run(
                    "playback.resolve",
                    parameters: ["platform": platform, "quality": quality, "musicInfo": musicInfo],
                    sessionScript: sessionScript)
            } catch {
                if error is CancellationError { throw error }
                continue
            }
            guard let uri = result["uri"] as? String, !uri.isEmpty else { continue }
            guard let info = await LxAudioProbe.probe(url: uri, expectedDurationMs: track.durationMs),
                  info.matches(expectedMs: track.durationMs) else { continue }
            guard let url = URL(string: uri), url.scheme == "https" || url.scheme == "http" else { continue }
            return PlaybackSource(
                url: url, bitrate: info.bitrate > 0 ? info.bitrate : nil,
                format: url.pathExtension.isEmpty ? nil : url.pathExtension,
                quality: Self.musicQuality(for: info.quality) ?? Self.musicQuality(for: quality),
                headers: ["User-Agent": "Mozilla/5.0"])
        }
        throw MusicSourceError("UNAVAILABLE")
    }

    /// Fetch a track's metadata from its origin source (`catalog.track`) so
    /// the LX matcher has title/artists/duration/ISRC to work with. This is
    /// Android's hydration step (`PlaybackResolver` fetches the track when
    /// the queued identity lacks metadata).
    func hydrateTrack(_ ref: MusicSourceTrackID, in library: MusicSourceLibrary) async throws -> LxTrack {
        guard let package = library.enabled.first(where: { $0.id == ref.packageID }) else {
            throw MusicSourceError("MISSING_PROVIDER")
        }
        guard package.manifest.capabilities.contains("catalog.track") else {
            throw MusicSourceError("UNSUPPORTED")
        }
        let operation = try await MusicSourceOperation(package: package)
        let details = try await operation.run("catalog.track", parameters: ["trackId": ref.trackID])
        guard let track = LxTrack(
            trackDictionary: details,
            providerID: package.manifest.providerId,
            trackID: ref.trackID
        ) else {
            throw MusicSourceError("INVALID_RESPONSE")
        }
        return track
    }
}
