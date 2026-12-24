import Foundation

// What keeps friends decent to each other: reporting somebody to whoever runs the server, and words that can't be sent.
// Blocking is `SocialSettings.hidden`: neither sees anything of the other.

/// `POST /v1/social/reports`: something about a friend, or from one, that whoever runs the server should look at. The one
/// it's about isn't told. (Servers with "reports".)
public struct ReportRequest: Codable, Sendable, Hashable {
    public var about: String
    /// One of `Report.kinds`.
    public var kind: String
    /// What it says, when it's something written: whoever looks at it later may not be able to see it themselves.
    public var words: String?

    public init(about: String, kind: String, words: String? = nil) {
        self.about = about
        self.kind = kind
        self.words = words
    }
}

/// One of them, for the owner: `GET /v1/owner/reports`, and `DELETE /v1/owner/reports/{id}` once it's been dealt with.
public struct Report: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var from: String
    public var about: String
    public var kind: String
    public var words: String?
    public var at: Double

    public init(id: String, from: String, about: String, kind: String, words: String? = nil, at: Double) {
        self.id = id
        self.from = from
        self.about = about
        self.kind = kind
        self.words = words
        self.at = at
    }

    /// Their name, their picture, something they wrote, their voice on a tape, music they've no right to send, or how
    /// they behave.
    public static let kinds = ["name", "picture", "note", "voice", "music", "behaviour"]
    public static let wordsLimit = 300
}

/// Words nobody has to read from somebody else: slurs, threats and sexual violence. Looked for in what people write
/// themselves (names, notes, what a tape or a playlist is called), never in what songs, albums and artists are called.
/// Ordinary swearing is between friends.
public enum Words {
    /// Whether it has one of them, also when it's spelt to get past: "K.Y.S", "r4pe". Whole words only, as "Scunthorpe"
    /// and "Rapeseed" are nobody's fault.
    public static func areFoul(_ text: String) -> Bool {
        let words = plain(text)
        if words.contains(where: { foul.contains($0) || $0.count > 3 && $0.hasSuffix("s") && foul.contains(String($0.dropLast())) }) { return true }
        let line = " " + words.joined(separator: " ") + " "
        return phrases.contains { line.contains(" \($0) ") }
    }

    /// The text, unless it has one of them.
    public static func fit(_ text: String) -> String? { areFoul(text) ? nil : text }

    /// Lower case, no accents, digits that stand for letters read as those, and letters set apart from each other put
    /// back together.
    private static func plain(_ text: String) -> [String] {
        let low = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en"))
            .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        let parts = low.split { !$0.isLetter && !$0.isNumber && !"@$!".contains($0) }.map { part -> String in
            // "1999" is a year; "n1ce" is a word.
            guard part.contains(where: \.isLetter) else { return String(part) }
            return String(part.map { stands[$0] ?? $0 }.filter(\.isLetter))
        }
        var out: [String] = [], letters = ""
        for part in parts where !part.isEmpty {
            if part.count == 1 { letters += part; continue }
            if !letters.isEmpty { out.append(letters); letters = "" }
            out.append(part)
        }
        if !letters.isEmpty { out.append(letters) }
        return out
    }

    private static let stands: [Character: Character] = ["0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "@": "a", "$": "s"]

    /// Turned 13 letters on, so nobody comes across them by reading this file.
    private static func turned(_ text: String) -> [String] {
        text.split(separator: ",").map { word in
            String(String.UnicodeScalarView(word.unicodeScalars.map { c in
                (97 ... 122).contains(c.value) ? Unicode.Scalar((c.value - 97 + 13) % 26 + 97)! : c
            }))
        }
    }

    private static let foul = Set(turned("avttre,avttn,snttbg,xvxr,genaal,puvax,tbbx,jrgonpx,cnxv,fcvp,ergneq,xlf,encr,encvfg,encrq,encvat,crqb,artre,arter,ibyqgrxg,ibyqgn"))
    private static let phrases = turned("xvyy lbhefrys,unat lbhefrys,tb qvr,qerc qrt,qerc qrt fryi,urvy uvgyre,fvrt urvy,tnf gur wrjf")
}
