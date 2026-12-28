import Hummingbird
import MeMusicCore

// What friends share, as answers over HTTP: the statuses of what's refused, and what is sent as JSON.

extension Refusal: HTTPResponseError {
    var status: HTTPResponse.Status {
        switch reason {
        case .bad: .badRequest
        case .forbidden: .forbidden
        case .gone: .notFound
        case .tooMany: .conflict
        case .unusable: .unprocessableContent
        case .full: .init(code: 507, reasonPhrase: "Insufficient Storage")
        case .notYet: .serviceUnavailable
        }
    }

    func response(from request: Request, context: some RequestContext) throws -> Response {
        try (message.map { HTTPError(status, message: $0) } ?? HTTPError(status)).response(from: request, context: context)
    }
}

extension SocialOverview: @retroactive ResponseEncodable {}
extension MeMusicCore.Together: @retroactive ResponseEncodable {}
extension SharedPlaylist: @retroactive ResponseEncodable {}
extension Mixtape: @retroactive ResponseEncodable {}
extension AirNow: @retroactive ResponseEncodable {}
extension JamDesk: @retroactive ResponseEncodable {}
extension JamAnswer: @retroactive ResponseEncodable {}
extension Parcel: @retroactive ResponseEncodable {}
extension ParcelSent: @retroactive ResponseEncodable {}
extension LendAnswer: @retroactive ResponseEncodable {}
extension LendParts: @retroactive ResponseEncodable {}
extension SocialNews: @retroactive ResponseEncodable {}
extension Blend: @retroactive ResponseEncodable {}
