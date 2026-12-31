import Foundation

/// Turns folder and file names as people save them into something readable.
///
/// Much of it is "scene" naming: underscores for spaces, hyphens between fields, tags at the end:
///     No_Doubt-Tragic_Kingdom-CD-FLAC-1995-PERFECT     → No Doubt · Tragic Kingdom · 1995
///     Wet_Leg-Moisturizer-24BIT-96KHZ-WEB-FLAC-2025-X  → Wet Leg · Moisturizer · 2025
///     10-no_doubt-dont_speak.flac                      → No Doubt · Dont Speak
/// Everything else is usually "Artist - Album (Year) [Format]" and "03 - Title".
public enum Names {
    public struct Folder: Equatable, Sendable {
        public let artist: String?
        public let album: String
        public let year: String?
    }

    public static func folder(_ raw: String) -> Folder {
        let year = raw.firstMatch(of: #/(?:^|[^0-9])((?:19|20)\d\d)(?:[^0-9]|$)/#).map { String($0.1) }
        guard isScene(raw) else {
            let guess = CoverFetcher.guess(fromFolder: raw)
            // "Tragic Kingdom FLAC 24bit" → "Tragic Kingdom"
            var words = guess.album.split(separator: " ").map(String.init)
            while let last = words.last, words.count > 1, isTag(last) || isYear(last) { words.removeLast() }
            let album = words.joined(separator: " ")
            // "1991 - Nevermind": the part before the dash is the year, not the artist.
            let artist = guess.artist.flatMap { isYear($0.trimmingCharacters(in: .whitespaces)) ? nil : $0 }
            return Folder(artist: artist, album: album.isEmpty ? raw : album, year: year)
        }
        // Fields run until the first tag or year; after that it's format, source and release group.
        var head: [String] = []
        for token in raw.split(separator: "-").map(String.init) {
            if isYear(token) || isTag(token) { break }
            head.append(token)
        }
        switch head.count {
        case 0: return Folder(artist: nil, album: words(raw), year: year)
        case 1: return Folder(artist: nil, album: words(head[0]), year: year)
        default: return Folder(artist: words(head[0]), album: head.dropFirst().map(words).joined(separator: " - "), year: year)
        }
    }

    /// A file name (with or without its path and extension) → artist and title.
    public static func song(_ filename: String, folderArtist: String?) -> (artist: String?, title: String) {
        let base = Track.titleFromFilename(URL(fileURLWithPath: filename)) // drops extension and "03 - "
        if isScene(base) {
            let tokens = base.split(separator: "-").map(String.init)
            // Scene puts the artist first and the title last; a hyphen inside a name stays with the artist.
            guard tokens.count >= 2 else { return (folderArtist, words(base)) }
            return (words(tokens.dropLast().joined(separator: "-")), words(tokens.last!))
        }
        let parts = base.components(separatedBy: " - ")
        if parts.count >= 2, folderArtist == nil || key(parts[0]) == key(folderArtist!) {
            return (parts[0], parts.dropFirst().joined(separator: " - "))
        }
        return (folderArtist, base)
    }

    /// Whose song it is: the artist without the guests. "Mira Vale feat. Halden", "Mira Vale (ft. Halden)" → "Mira Vale".
    /// A plain "&" or "," isn't cut by itself, as it may be part of the name (Simon & Garfunkel; Tyler, The Creator):
    /// only when what's before it is the album's artist.
    public static func lead(_ artist: String, albumArtist: String? = nil) -> String {
        // Asked of every song in the library at once, and nearly all of them have no guests: a regex is only made for one that may.
        let cut = (mayHaveGuests(artist)
            ? artist.replacing(#/\s*[\(\[]?\s*\b(?:feat\.?|ft\.?|featuring)\s.*$/#.ignoresCase(), with: "") : artist)
            .trimmingCharacters(in: .whitespaces)
        let name = cut.isEmpty ? artist : cut
        if let album = albumArtist?.trimmingCharacters(in: .whitespaces), !album.isEmpty, name != album,
           let start = name.range(of: album, options: [.anchored, .caseInsensitive, .diacriticInsensitive]),
           name[start.upperBound...].prefixMatch(of: #/\s*[,;\/&]|\s+(?:x|and|with|vs\.?)\s/#.ignoresCase()) != nil {
            return String(name[start])
        }
        return name
    }

    /// Whether a word in it begins with "ft" or "feat". Says yes when in doubt.
    static func mayHaveGuests(_ artist: String) -> Bool {
        var before: UInt8 = 0x20, last: UInt8 = 0
        for byte in artist.utf8 {
            let lower = byte | 0x20
            // "f" at the start of a word (or after a letter that isn't plain ASCII), then "t" or "e".
            if last == 0x66, lower == 0x74 || lower == 0x65, !isPlain(before) { return true }
            before = last == 0 ? 0x20 : last
            last = lower
        }
        return false
    }

    private static func isPlain(_ byte: UInt8) -> Bool { (0x61 ... 0x7A).contains(byte) || (0x30 ... 0x39).contains(byte) }

    /// An album by many: "Various Artists" and the other ways of writing it. Nobody's name.
    public static func isVarious(_ artist: String) -> Bool {
        ["variousartists", "various", "va", "verschiedeneinterpreten", "diverseartister", "artistesdivers", "variosartistas"].contains(key(artist))
    }

    /// Lowercase letters and digits only: for comparing names written differently.
    public static func key(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: Pieces

    private static func isScene(_ s: String) -> Bool {
        s.contains("_") && !s.contains(" ")
    }

    private static func isYear(_ t: String) -> Bool {
        t.wholeMatch(of: #/(19|20)\d\d/#) != nil
    }

    private static let tags: Set = [
        "cd", "cdm", "cds", "cdr", "cdep", "web", "flac", "mp3", "vinyl", "lp", "rerip", "repack", "proper", "dirfix",
        "nfofix", "bootleg", "promo", "retail", "hdtracks", "qobuz", "tidal", "bandcamp", "deezer", "dvd", "sacd", "hr",
    ]

    private static func isTag(_ t: String) -> Bool {
        let lower = t.lowercased()
        if tags.contains(lower) { return true }
        if lower.wholeMatch(of: #/\d+(bit|khz)|\d{1,2}cd|flac\d*/#) != nil { return true }
        // Catalogue numbers: MOB036, SPV089
        return t.wholeMatch(of: #/[A-Z]{2,}\d{2,}/#) != nil
    }

    /// "dont_speak_(extended_version)" → "Dont Speak (Extended Version)". Only all-lowercase names get title-cased, so
    /// "AC_DC" or "deadmau5" style names someone typed with care are left as they are.
    public static func words(_ token: String) -> String {
        let spaced = token.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        guard spaced == spaced.lowercased() else { return spaced }
        var out = ""
        var capitalizeNext = true
        for ch in spaced {
            out.append(capitalizeNext ? Character(ch.uppercased()) : ch)
            capitalizeNext = ch == " " || ch == "(" || ch == "[" || ch == "-"
        }
        return out
    }
}
