import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public extension URLSession {
    /// `data(for:)`, for anything that may be cancelled in a process that has to stay up.
    ///
    /// On Linux, a request that's cancelled just as it starts can bring the whole process down
    /// (https://github.com/swiftlang/swift-corelibs-foundation/issues/3296). So there only the waiting for it stops: the
    /// request ends by itself, or at its timeout, and nobody hears of it.
    func answer(to request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        let (answers, out) = AsyncThrowingStream<(Data, URLResponse), Error>.makeStream()
        Task.detached {
            do {
                out.yield(try await self.data(for: request))
                out.finish()
            } catch {
                out.finish(throwing: error)
            }
        }
        for try await answer in answers { return answer }
        throw CancellationError() // a stream ends early when whoever reads it is cancelled
        #else
        return try await data(for: request)
        #endif
    }
}
