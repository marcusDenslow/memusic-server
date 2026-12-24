import Foundation
import MeMusicCore

/// Playlists on the server: each playlist imported to the phone (Spotify and the like) is also a playlist here, made
/// of the songs the server has for it. Not a stored list of files: the import's songs (title, artist, length) are
/// matched against what the server has each time, so a song the server had before the import counts, and one moved
/// or re-filed is still found. Several imports into the same playlist are one playlist, the newest's order first.
enum ServerPlaylists {
    /// One playlist: its name and its songs, in order.
    struct Wanted: Sendable {
        let name: String
        let tracks: [ImportTrack]
        let updated: Double
    }

    /// A playlist's id: the same for the same name and person, whatever was imported into it.
    static func id(_ user: String, _ name: String) -> String { stableID("p", user + "|" + name.lowercased()) }

    /// Finds songs by title, artist and length among what's there. Built once for a whole set of playlists.
    struct Finder {
        private var byTitle: [String: [CatalogTrack]] = [:]

        init(_ tracks: [CatalogTrack]) {
            for t in tracks { byTitle[key(t.title), default: []].append(t) }
        }

        /// The song here that is this one: same title (give or take a remaster or a featured artist), an artist that
        /// agrees, a length within ten seconds. A lossless copy first if there are several.
        func find(_ wanted: ImportTrack) -> CatalogTrack? {
            let same = all(wanted)
            return same.first(where: \.format.isLossless) ?? same.first
        }

        /// Every copy of it here: a song is often on more than one album.
        func all(_ wanted: ImportTrack) -> [CatalogTrack] {
            guard let candidates = byTitle[key(wanted.title)] else { return [] }
            let artist = key(String(wanted.artist.split(separator: ",").first ?? ""))
            return candidates.filter { have in
                let theirs = key(have.artist ?? "")
                let sameArtist = theirs.isEmpty || artist.isEmpty || theirs.contains(artist) || artist.contains(theirs)
                let sameLength = wanted.seconds.map { abs(Double($0) - have.seconds) <= 10 || have.seconds == 0 } ?? true
                return sameArtist && sameLength
            }
        }
    }

    /// "Song - Remastered 2011", "Song (feat. X)" → "song": the phone's matching (OnPhone.key), so both agree.
    static func key(_ s: String) -> String {
        var t = s
        if let dash = t.range(of: " - ") { t = String(t[..<dash.lowerBound]) }
        t = t.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*(feat|with|remaster|version|edit|mono|stereo|live)[^\)\]]*[\)\]]"#,
                                   with: "", options: [.regularExpression, .caseInsensitive])
        return t.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }
}
