import Foundation

/// A lightweight track record used only for cross-platform matching.
/// Ported from Android `TrackMatcher` / `LxPlaybackCatalog.relaxedMatch`.
struct LxTrack: Hashable {
    var providerID: String
    var trackID: String
    var title: String
    var artists: [String]
    var album: String
    var durationMs: Int
    var version: String?
    var isrc: String?
    /// nil means "unknown" (matches Android explicitKnown == false).
    var explicit: Bool?
    /// Cover art URL (https only, like Android's `img`); empty when unknown.
    var artworkUrl: String = ""

    var primaryArtist: String { artists.first ?? "" }
}

extension LxTrack {
    /// Build from a plugin track dictionary (Apple Music `catalog.track` /
    /// `catalog.search` shape): artists may be strings or `{name}` objects,
    /// album may be a string or `{title}` object.
    /// (In an extension so the memberwise initializer stays available.)
    init?(trackDictionary dict: [String: Any], providerID: String, trackID: String) {
        guard let title = dict["title"] as? String, !title.isEmpty else { return nil }
        self.providerID = providerID
        self.trackID = trackID
        self.title = title
        var artists: [String] = []
        if let names = dict["artists"] as? [String] {
            artists = names
        } else if let objects = dict["artists"] as? [[String: Any]] {
            artists = objects.compactMap { $0["name"] as? String }
        }
        self.artists = artists
        if let album = dict["album"] as? [String: Any] {
            self.album = album["title"] as? String ?? ""
        } else {
            self.album = dict["album"] as? String ?? ""
        }
        if let duration = dict["durationMs"] as? NSNumber {
            self.durationMs = duration.intValue
        } else if let duration = dict["durationMs"] as? String, let ms = Int(duration) {
            self.durationMs = ms
        } else {
            self.durationMs = 0
        }
        self.version = dict["version"] as? String
        self.isrc = dict["isrc"] as? String
        self.explicit = dict["explicit"] as? Bool
        self.artworkUrl = dict["artworkUrl"] as? String ?? ""
    }
}

struct LxMatchCandidate {
    let track: LxTrack
    let confidence: Double
    let reasons: [String]
}

/// Ported from Android `source/core/TrackMatcher.kt` (Coda AudioSourceTrackMatcher).
/// Scores candidate recordings against an origin track; ISRC wins outright,
/// otherwise title + primary artist + duration (<= 5 s) must agree.
enum TrackMatcher {
    static let maxDurationDifferenceMs = 5_000
    static let candidateLimit = 5

    private static let versionMarkers = [
        "live", "remix", "伴奏", "dj", "cover", "翻唱",
        "instrumental", "karaoke", "现场", "纯音乐",
    ]
    private static let artistSplitCharacters = CharacterSet(charactersIn: "/&、,，;；")
    /// Word-boundary version tags used by the relaxed matcher (Android
    /// `LxPlaybackCatalog.relaxedMatch`); includes the traditional forms.
    private static let relaxedVersionPattern =
        "(?i)\\b(live|remix|cover|instrumental|acoustic|karaoke|sped|slowed)\\b|伴奏|翻唱|现场|現場|纯音乐|純音樂"

    static func rank(origin: LxTrack, candidates: [LxTrack]) -> [LxMatchCandidate] {
        var seen = Set<String>()
        var unique: [LxTrack] = []
        for candidate in candidates {
            guard seen.insert(candidate.providerID + "\n" + candidate.trackID).inserted else { continue }
            unique.append(candidate)
        }
        return unique.prefix(candidateLimit).compactMap { score(origin: origin, candidate: $0) }
            .sorted { $0.confidence > $1.confidence }
    }

    static func automatic(_ candidates: [LxMatchCandidate]) -> LxMatchCandidate? {
        candidates.first
    }

    /// Drops bracketed annotations and a trailing " - subtitle",
    /// e.g. "晴天 (电影《XX》插曲)" -> "晴天".
    static func stripped(_ title: String) -> String {
        var result = title
        let pairs: [(Character, Character)] = [
            ("(", ")"), ("（", "）"), ("[", "]"), ("\u{3010}", "\u{3011}"), ("《", "》"),
        ]
        for (open, close) in pairs {
            while let start = result.firstIndex(of: open),
                  let end = result[start...].firstIndex(of: close) {
                result.removeSubrange(start...end)
            }
        }
        if let dash = result.range(of: " - ") {
            result = String(result[..<dash.lowerBound])
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    static func searchTitle(_ title: String) -> String {
        let stripped = stripped(title)
        return stripped.isEmpty ? title.trimmingCharacters(in: .whitespaces) : stripped
    }

    /// Relaxed fallback (Android `LxPlaybackCatalog.relaxedMatch`): cleaned titles
    /// equal, artists overlap, version tags agree, duration within 15 s.
    static func relaxedMatch(origin: LxTrack, candidates: [LxTrack]) -> LxTrack? {
        guard !origin.title.isEmpty, origin.durationMs > 0 else { return nil }
        let originClean = normalize(cleanTitle(origin.title))
        guard !originClean.isEmpty else { return nil }
        let originArtists = Set(origin.artists.map { normalize($0) }.filter { !$0.isEmpty })
        let originVersions = versionTags(in: "\(origin.title) \(origin.album)")
        var best: (track: LxTrack, difference: Int)?
        for candidate in candidates {
            guard candidate.durationMs > 0,
                  abs(origin.durationMs - candidate.durationMs) <= 15_000 else { continue }
            guard versionTags(in: "\(candidate.title) \(candidate.album)") == originVersions else { continue }
            guard normalize(cleanTitle(candidate.title)) == originClean else { continue }
            if !originArtists.isEmpty {
                let candidateArtists = Set(candidate.artists.map { normalize($0) }.filter { !$0.isEmpty })
                let overlaps = originArtists.contains { o in
                    candidateArtists.contains { c in
                        o == c || (o.count >= 2 && c.count >= 2 && (o.contains(c) || c.contains(o)))
                    }
                }
                guard overlaps else { continue }
            }
            let difference = abs(origin.durationMs - candidate.durationMs)
            if best == nil || difference < best!.difference {
                best = (candidate, difference)
            }
        }
        return best?.track
    }

    /// QQLyricMatcher.cleanTitle: strip (...) / （...） and collapse whitespace.
    static func cleanTitle(_ title: String) -> String {
        var result = title
        // Remove parenthesised segments, both half- and full-width.
        while let start = result.firstIndex(where: { $0 == "(" || $0 == "（" }) {
            let close = result[start...].firstIndex(where: { $0 == ")" || $0 == "）" })
            guard let close else { break }
            result.removeSubrange(start...close)
        }
        return result
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// QQLyricMatcher.normalize: Traditional -> Simplified, NFKC, lowercase,
    /// punctuation/whitespace runs become a single space.
    static func normalize(_ value: String) -> String {
        let simplified = value.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? value
        let nfkc = simplified.precomposedStringWithCompatibilityMapping
        let lowered = nfkc.lowercased(with: Locale(identifier: "und"))
        // Collapse every run of punctuation / separator / whitespace to one space.
        var result = ""
        var inSeparator = false
        for scalar in lowered.unicodeScalars {
            let isSeparator = CharacterSet.punctuationCharacters.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.symbols.contains(scalar)
            if isSeparator {
                if !inSeparator && !result.isEmpty { result.append(" ") }
                inSeparator = true
            } else {
                result.unicodeScalars.append(scalar)
                inSeparator = false
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func score(origin: LxTrack, candidate: LxTrack) -> LxMatchCandidate? {
        if let o = origin.explicit, let c = candidate.explicit, o != c { return nil }
        if let originIsrc = validIsrc(origin.isrc), let candidateIsrc = validIsrc(candidate.isrc) {
            if origin.durationMs > 0 && candidate.durationMs > 0,
               abs(candidate.durationMs - origin.durationMs) > maxDurationDifferenceMs {
                return nil
            }
            return originIsrc == candidateIsrc
                ? LxMatchCandidate(track: candidate, confidence: 1.0, reasons: ["isrc"])
                : nil
        }
        guard origin.durationMs > 0, candidate.durationMs > 0 else { return nil }
        let difference = abs(candidate.durationMs - origin.durationMs)
        guard difference <= maxDurationDifferenceMs else { return nil }

        let exactTitle = normalized(candidate.title) == normalized(origin.title)
        let strippedOrigin = normalized(stripped(origin.title))
        let strippedCandidate = normalized(stripped(candidate.title))
        guard exactTitle || (!strippedOrigin.isEmpty && strippedCandidate == strippedOrigin) else { return nil }
        guard !hasVersionConflict(original: origin.title, candidate: candidate.title) else { return nil }

        let expected = expectedArtists(origin)
        guard let primary = expected.first else { return nil }
        let offered = artistNames(candidate)
        guard offered.contains(primary) || expected.contains(where: offered.contains) else { return nil }

        var points = 100.0 - Double(difference) / 100.0
        if exactTitle { points += 20.0 }
        let albumMatches = !normalized(origin.album).isEmpty
            && normalized(candidate.album) == normalized(origin.album)
        if albumMatches { points += 15.0 }
        if Set(offered) == Set(expected) { points += 10.0 }
        let confidence = min(max(points / 145.0, 0.0), 0.99)
        return LxMatchCandidate(
            track: candidate, confidence: confidence,
            reasons: ["title", "artists", "duration"] + (albumMatches ? ["album"] : []))
    }

    private static func hasVersionConflict(original: String, candidate: String) -> Bool {
        let normOrig = normalized(original)
        let normCand = normalized(candidate)
        let origMarkers = Set(versionMarkers.filter { normOrig.contains($0) })
        let candMarkers = Set(versionMarkers.filter { normCand.contains($0) })
        return origMarkers != candMarkers
    }

    private static func versionTags(in text: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: relaxedVersionPattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return Set(regex.matches(in: text, range: range).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range]).lowercased()
        })
    }

    private static func expectedArtists(_ track: LxTrack) -> [String] {
        track.artists
            .flatMap { $0.components(separatedBy: artistSplitCharacters) }
            .map { normalized($0) }.filter { !$0.isEmpty }
    }

    private static func artistNames(_ track: LxTrack) -> [String] {
        expectedArtists(track)
    }

    /// TrackMatcher.normalized: Traditional -> Simplified, NFKC, lowercase,
    /// strip every non-letter/non-digit.
    private static func normalized(_ value: String) -> String {
        let simplified = value.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? value
        let nfkc = simplified.precomposedStringWithCompatibilityMapping
        let lowered = nfkc.lowercased(with: Locale(identifier: "und"))
        return String(lowered.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map { Character($0) })
    }

    private static func validIsrc(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = value.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map { Character($0) }
        let upper = String(cleaned).uppercased()
        guard upper.count == 12 else { return nil }
        let chars = Array(upper)
        guard chars[0].isLetter && chars[1].isLetter,
              chars[2].isLetter || chars[2].isNumber,
              chars[3].isLetter || chars[3].isNumber,
              chars[4].isLetter || chars[4].isNumber,
              chars[5...].allSatisfy({ $0.isNumber }) else { return nil }
        return upper
    }
}
