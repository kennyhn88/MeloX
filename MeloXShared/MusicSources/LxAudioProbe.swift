import Foundation

/// Result of probing an LX-resolved audio URL.
struct LxAudioInfo {
    /// Duration in milliseconds (0 when it could not be determined).
    let durationMs: Int
    let mimeType: String
    /// Bitrate in bits per second (0 when unknown).
    let bitrate: Int
    let sampleRate: Int
    let bitDepth: Int
    /// Content-Length in bytes, when the server reported one.
    let length: Int?
    /// LX quality label derived from the format (`standard` / `exhigh` /
    /// `lossless` / `hires`), mirroring Android `CompatibilityAudioInfo`.
    var quality: String {
        switch mimeType {
        case "audio/flac", "audio/alac":
            return (sampleRate > 48_000 || bitDepth > 16) ? "hires" : "lossless"
        default:
            return bitrate >= 256_000 ? "exhigh" : "standard"
        }
    }

    /// Android `CompatibilityAudioInfo.matches`: rejects preview-only audio
    /// (a ~30 s clip for a >= 45 s track) and requires the duration to be
    /// within 15 s of the expected track length.
    func matches(expectedMs: Int) -> Bool {
        if expectedMs >= 45_000, let length, length > 0 {
            let estBps = Double(length * 8) / (Double(expectedMs) / 1_000.0)
            let isMp4Aac = ["audio/mp4a-latm", "audio/mp4", "audio/aac"].contains(mimeType)
            let minBps = isMp4Aac ? 48_000.0 : 96_000.0
            if estBps < minBps { return false }
        }
        if expectedMs <= 0 || durationMs <= 0 { return true }
        if expectedMs >= 45_000, (25_000...32_000).contains(durationMs) { return false }
        return abs(durationMs - expectedMs) <= 15_000
    }
}

/// Validates an LX-resolved audio URL with limited range requests, ported
/// from Android `CompatibilityAudioProbe.probeCompatibilityAudio`.
///
/// Android sniffs the stream with Media3 extractors; iOS has no equivalent
/// here, so the format and duration are parsed from the file headers:
/// FLAC STREAMINFO, MP3 Xing/CBR estimate, MP4 `mvhd`, WAV header.
/// Returns nil when the URL is not recognisable audio or its duration
/// cannot be determined (Android rejects those too).
enum LxAudioProbe {
    private static let userAgent = "Mozilla/5.0"
    /// How much of the head to fetch (Android reads at most 512 KB).
    private static let probeBytes = 128 * 1024

    static func probe(url: String, expectedDurationMs: Int) async -> LxAudioInfo? {
        guard let requestURL = URL(string: url), requestURL.scheme == "https" || requestURL.scheme == "http" else {
            return nil
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3.5
        configuration.timeoutIntervalForResource = 3.5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: requestURL)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-\(probeBytes - 1)", forHTTPHeaderField: "Range")
        let data: Data
        let length: Int?
        do {
            let (fetched, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            guard !isErrorBody(http: http, data: fetched) else { return nil }
            data = fetched
            length = contentLength(from: http)
        } catch {
            return nil
        }
        guard data.count >= 16 else { return nil }
        if let info = parseFlac(data, length: length) { return info }
        if let info = parseMp3(data, length: length) { return info }
        if let info = parseMp4(data, length: length) { return info }
        if let info = parseWav(data, length: length) { return info }
        return nil
    }

    /// Rejects HTML/JSON error pages masquerading as audio.
    private static func isErrorBody(http: HTTPURLResponse, data: Data) -> Bool {
        let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        return mime.contains("text/html") || mime.contains("application/json")
    }

    private static func contentLength(from http: HTTPURLResponse) -> Int? {
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = range.split(separator: "/").last, let value = Int(total) {
            return value
        }
        if let value = http.value(forHTTPHeaderField: "Content-Length"), let parsed = Int(value) {
            return parsed
        }
        return nil
    }

    // MARK: - FLAC

    private static func parseFlac(_ data: Data, length: Int?) -> LxAudioInfo? {
        guard data.count >= 42, data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 else { return nil } // "fLaC"
        // STREAMINFO starts at offset 8 (after the 4-byte "fLaC" + 4-byte block header).
        // Block header: last-block flag (bit 7) + type (bits 6-0, 0 = STREAMINFO)
        // + 24-bit length (34 = 0x22). The flag may be set when STREAMINFO
        // is the only metadata block.
        guard (data[4] & 0x7F) == 0x00, data[5] == 0x00, data[6] == 0x00, data[7] == 0x22 else { return nil }
        // Packed: sample rate (20 bits), channels-1 (3), bits per sample-1 (5), total samples (36).
        let packed = data[18..<26].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let sampleRate = Int((packed >> 44) & 0xFFFFF)
        let bitDepth = Int(((packed >> 36) & 0x1F) + 1)
        let totalSamples = packed & 0xFFFFFFFFF
        guard sampleRate > 0, totalSamples > 0 else { return nil }
        let durationMs = Int(totalSamples * 1_000 / UInt64(sampleRate))
        return LxAudioInfo(durationMs: durationMs, mimeType: "audio/flac", bitrate: 0,
                           sampleRate: sampleRate, bitDepth: bitDepth, length: length)
    }

    // MARK: - MP3

    private static let mp3BitratesMpeg1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0] // kbps
    private static let mp3BitratesMpeg2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0] // kbps
    private static let mp3SampleRates = [44100, 48000, 32000, 22050, 24000, 16000, 11025, 12000, 8000]

    private static func parseMp3(_ data: Data, length: Int?) -> LxAudioInfo? {
        var offset = 0
        // Skip an ID3v2 tag.
        if data.count >= 10, data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 {
            let size = Int(data[6] & 0x7F) << 21 | Int(data[7] & 0x7F) << 14
                | Int(data[8] & 0x7F) << 7 | Int(data[9] & 0x7F)
            offset = 10 + size
        }
        // Find the first frame sync.
        var frameOffset: Int?
        var i = offset
        while i + 1 < data.count {
            if data[i] == 0xFF, (data[i + 1] & 0xE0) == 0xE0 {
                frameOffset = i
                break
            }
            i += 1
        }
        guard let frameOffset, frameOffset + 4 <= data.count else { return nil }
        let b1 = Int(data[frameOffset + 1])
        let b2 = Int(data[frameOffset + 2])
        let versionBits = (b1 >> 3) & 0x3
        let layerBits = (b1 >> 1) & 0x3
        guard layerBits == 0x1 else { return nil } // Layer III only
        let bitrateIndex = (b2 >> 4) & 0xF
        let sampleRateIndex = (b2 >> 2) & 0x3
        guard bitrateIndex > 0, bitrateIndex < 15 else { return nil }
        // MPEG1 = 0, MPEG2 = 1, MPEG2.5 = 2 (versionBits 3 is reserved).
        let versionRow: Int
        switch versionBits {
        case 0x3: versionRow = 0 // MPEG1
        case 0x2: versionRow = 1 // MPEG2
        case 0x0: versionRow = 2 // MPEG2.5
        default: return nil
        }
        let sampleRate = mp3SampleRates[versionRow * 3 + sampleRateIndex]
        // MPEG-1 Layer III uses the full bitrate table and 1152 samples per
        // frame; MPEG-2/2.5 use a lower table and 576 samples per frame.
        let bitrateTable = versionRow == 0 ? mp3BitratesMpeg1 : mp3BitratesMpeg2
        let bitrateKbps = bitrateTable[bitrateIndex]
        let bitrate = bitrateKbps * 1_000
        let samplesPerFrame = versionRow == 0 ? 1152 : 576
        // Xing / Info header (VBR): after the frame header + side info.
        let channels = (b2 >> 6) & 0x3 == 0x3 ? 1 : 2
        let sideInfoSize = versionRow == 0 ? (channels == 1 ? 17 : 32) : (channels == 1 ? 9 : 17)
        let xingOffset = frameOffset + 4 + sideInfoSize
        if xingOffset + 8 <= data.count,
           (data[xingOffset..<xingOffset + 4].elementsEqual([0x58, 0x69, 0x6E, 0x67]) // "Xing"
               || data[xingOffset..<xingOffset + 4].elementsEqual([0x49, 0x6E, 0x66, 0x6F])) { // "Info"
            let flags = Int(data[xingOffset + 7])
            if flags & 0x1 == 0x1, xingOffset + 12 <= data.count {
                let frames = data[xingOffset + 8..<xingOffset + 12].reduce(0) { ($0 << 8) | Int($1) }
                if frames > 0 {
                    let durationMs = frames * samplesPerFrame * 1_000 / sampleRate
                    return LxAudioInfo(durationMs: durationMs, mimeType: "audio/mpeg",
                                       bitrate: bitrate, sampleRate: sampleRate, bitDepth: 16, length: length)
                }
            }
        }
        // CBR estimate from Content-Length and the first frame's bitrate.
        if let length, length > 0, bitrate > 0 {
            let durationMs = length * 8 * 1_000 / bitrate
            return LxAudioInfo(durationMs: durationMs, mimeType: "audio/mpeg",
                               bitrate: bitrate, sampleRate: sampleRate, bitDepth: 16, length: length)
        }
        return nil
    }

    // MARK: - MP4 / M4A

    private static func parseMp4(_ data: Data, length: Int?) -> LxAudioInfo? {
        guard data.count >= 8, data[4] == 0x66, data[5] == 0x74, data[6] == 0x79, data[7] == 0x70 else { return nil } // "ftyp"
        // Find the mvhd atom in the fetched prefix. `i` points at the "mvhd"
        // type field; the box body starts at i+4 (version + flags), then
        // v0: creation(4) modification(4) timescale(4) duration(4);
        // v1: creation(8) modification(8) timescale(4) duration(8).
        var i = 0
        while i + 4 <= data.count {
            if data[i] == 0x6D, data[i + 1] == 0x76, data[i + 2] == 0x68, data[i + 3] == 0x64 { // "mvhd"
                let version = data[i + 4]
                if version == 0, i + 24 <= data.count {
                    let timescale = readUInt32(data, at: i + 16)
                    let duration = readUInt32(data, at: i + 20)
                    guard timescale > 0, duration > 0 else { return nil }
                    return LxAudioInfo(durationMs: Int(duration) * 1_000 / Int(timescale),
                                       mimeType: "audio/mp4", bitrate: 0, sampleRate: 0, bitDepth: 16, length: length)
                } else if version == 1, i + 36 <= data.count {
                    let timescale = readUInt32(data, at: i + 24)
                    let duration = readUInt64(data, at: i + 28)
                    guard timescale > 0, duration > 0 else { return nil }
                    return LxAudioInfo(durationMs: Int(duration) * 1_000 / Int(timescale),
                                       mimeType: "audio/mp4", bitrate: 0, sampleRate: 0, bitDepth: 16, length: length)
                }
                return nil
            }
            i += 1
        }
        return nil
    }

    // MARK: - WAV

    private static func parseWav(_ data: Data, length: Int?) -> LxAudioInfo? {
        guard data.count >= 44,
              data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46, // "RIFF"
              data[8] == 0x57, data[9] == 0x41, data[10] == 0x56, data[11] == 0x45 else { return nil } // "WAVE"
        var offset = 12
        var byteRate: Int?
        var dataSize: Int?
        while offset + 8 <= data.count {
            let chunkID = String(bytes: data[offset..<offset + 4], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            // fmt chunk body: audioFormat(2) numChannels(2) sampleRate(4)
            // byteRate(4) — byteRate sits at chunk start + 8 + 12 = +20.
            if chunkID == "fmt ", offset + 20 <= data.count {
                byteRate = Int(readUInt32LE(data, at: offset + 16))
            } else if chunkID == "data" {
                dataSize = chunkSize
            }
            if byteRate != nil, dataSize != nil { break }
            // Chunks are word-aligned: an odd-sized chunk has a pad byte.
            offset += 8 + chunkSize + (chunkSize % 2)
        }
        guard let byteRate, byteRate > 0, let dataSize, dataSize > 0 else { return nil }
        return LxAudioInfo(durationMs: dataSize * 1_000 / byteRate, mimeType: "audio/wav",
                           bitrate: byteRate * 8, sampleRate: 0, bitDepth: 16, length: length)
    }

    // MARK: - Byte helpers

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        data[offset..<offset + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<offset + 4].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
    }
}
