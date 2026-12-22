/// Why somebody doesn't get what they asked for, in words for them. The rules of what friends share (`Social`, `Together`,
/// `Air`, `Taste`, `Lending`) say no with this and know nothing of HTTP; `Answers.swift` turns it into a status.
struct Refusal: Error, Equatable, CustomStringConvertible {
    enum Reason: String { case bad, forbidden, gone, tooMany, unusable, full, notYet }
    let reason: Reason
    let message: String?

    init(_ reason: Reason, _ message: String? = nil) { (self.reason, self.message) = (reason, message) }

    var description: String { [reason.rawValue, message].compactMap { $0 }.joined(separator: ": ") }
}
