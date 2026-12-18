import Foundation
@testable import MemusicServer
import Testing

/// Songs played from search: who can fetch them, that they follow their files, and that unkept ones expire.
@Suite struct ShelfTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "shelf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func song(_ path: String) throws -> URL {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: url)
        return url
    }

    @Test func onlyItsOwnerCanFetchIt() async throws {
        let shelf = Shelf(file: root.appending(path: "shelf.json"))
        let file = try song("inbox/j1/01.flac")
        await shelf.add(track: "t1", file: file, album: "a1", folder: nil, user: "marcus", keep: true)
        #expect(await shelf.file("t1", for: "marcus") == file)
        #expect(await shelf.file("t1", for: "friend") == nil)
        #expect(await shelf.file("t1", for: nil) == file) // the server's command line
        #expect(await shelf.file("nope", for: "marcus") == nil)
    }

    @Test func entriesFollowTheirFolderAndSurviveARestart() async throws {
        let shelf = Shelf(file: root.appending(path: "shelf.json"))
        let inbox = root.appending(path: "inbox/j1")
        let file = try song("inbox/j1/01.flac")
        _ = try song("inbox/j1/cover.jpg")
        await shelf.add(track: "t1", file: file, album: "a1", folder: inbox, user: "marcus", keep: true)

        let library = root.appending(path: "library/Artist - Album")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        for name in ["01.flac", "cover.jpg"] {
            try FileManager.default.moveItem(at: inbox.appending(path: name), to: library.appending(path: name))
        }
        await shelf.moved(from: inbox, to: library, coverHere: true)

        let reopened = Shelf(file: root.appending(path: "shelf.json"))
        #expect(await reopened.file("t1", for: "marcus")?.path == library.appending(path: "01.flac").path)
        #expect(await reopened.cover("a1", for: "marcus")?.lastPathComponent == "cover.jpg")
    }

    @Test func aDroppedCopyIsForgotten() async throws {
        let shelf = Shelf(file: root.appending(path: "shelf.json"))
        let inbox = root.appending(path: "inbox/j2")
        await shelf.add(track: "t2", file: try song("inbox/j2/01.flac"), album: "a2", folder: inbox, user: "marcus", keep: true)
        await shelf.forget(inbox)
        #expect(await shelf.file("t2", for: "marcus") == nil)
        #expect(await shelf.cover("a2", for: "marcus") == nil)
    }

    @Test func unkeptSongsGoAWeekAfterTheirLastPlay() async throws {
        let shelf = Shelf(file: root.appending(path: "shelf.json"))
        let streamRoot = root.appending(path: "stream")
        let unkept = try song("stream/marcus/j3/01.flac")
        _ = try song("stream/marcus/j3/cover.jpg")
        let kept = try song("library/Songs/02.flac")
        await shelf.add(track: "t3", file: unkept, album: "a3", folder: nil, user: "marcus", keep: false)
        await shelf.add(track: "t4", file: kept, album: "a4", folder: nil, user: "marcus", keep: true)

        await shelf.sweep(streamRoot: streamRoot, now: Date().addingTimeInterval(6 * 86400))
        #expect(FileManager.default.fileExists(atPath: unkept.path)) // six days: still here

        await shelf.sweep(streamRoot: streamRoot, now: Date().addingTimeInterval(8 * 86400))
        #expect(!FileManager.default.fileExists(atPath: unkept.path))
        #expect(!FileManager.default.fileExists(atPath: unkept.deletingLastPathComponent().path)) // its folder, cover and all
        #expect(await shelf.file("t3", for: "marcus") == nil)
        #expect(await shelf.file("t4", for: "marcus") == kept) // kept: stays
    }
}
