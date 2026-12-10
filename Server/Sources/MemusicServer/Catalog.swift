import Foundation
import MeMusicCore

actor Catalog {
    private let index: LibrarySource
    private var albums: [CatalogAlbum] = []
    private var tracks: [String: [CatalogTrack]] = [:]
    private var files: [String: String] = [:]
    private var covers: [String: String] = [:]
    private var build: Date?
	
	init(config: ServerConfig) {
		var roots = config.libraryPaths
		if !roots.contains(where: { $0.standardizedFileURL.path == config.library.standardizedFileURL.path }) {
			roots.append(config.library)
		}
		index = LibrarySource(roots: roots, cache: config.data.appending(path: "catalog-index.json"))
	}
	
	func list() async -> [CatalogAlbum] {
		await refresh()
		return albums
	}
	
	func album(_ id: String) async -> CatalogAlbumDetail? {
		await refresh()
		guard let album = albums.first(where: { $0.id == id }) else { return nil }
		return CatalogAlbumDetail(album: album, tracks: tracks[id] ?? [])
	}

    func file(_ id: String) async -> URL? {
        await refresh()
        return files[id].map { URL(fileURLWithPath: $0) }
    }

    func cover(_ id: String) async -> URL? {
        await refresh()
        return covers[id].map { URL(fileURLWithPath: $0) }
    }

    /// The index rescans itself when it's ten minutes old; the lookups are rebuilt from it at most once a minute.
    private func refresh() async {
        if let build, build.timeIntervalSinceNow > -60 { return }
        var albums: [CatalogAlbum] = [], tracks: [String: [CatalogTrack]] = [:]
        var files: [String: String] = [:], covers: [String: String] = [:]
        for album in await index.snapshot() {
            let id = stableID("a", album.folder)
            tracks[id] = album.tracks.map { t in
                let tid = stableID("t", t.path)
                files[tid] = t.path
                return CatalogTrack(id: tid, title: t.title, artist: t.artist ?? album.artist, number: t.number, seconds: t.seconds,
                                    bytes: t.bytes, format: t.format, file: URL(fileURLWithPath: t.path).lastPathComponent)
            }
            let image = Self.pickCover(album.images)
            covers[id] = image
            let formats = Set(album.tracks.map(\.format))
            let format = formats.count == 1 ? formats.first?.short : (album.tracks.allSatisfy(\.format.isLossless) ? "Lossless" : nil)
            albums.append(CatalogAlbum(id: id, title: album.title, artist: album.artist, year: album.year, songs: album.tracks.count,
                                       seconds: album.tracks.reduce(0) { $0 + $1.seconds }, bytes: album.tracks.reduce(0) { $0 + $1.bytes },
                                       format: format, hasCover: image != nil))
        }
        (self.albums, self.tracks, self.files, self.covers) = (albums, tracks, files, covers)
        build = .now
    }

    /// cover.jpg, folder.png, front.jpg… else whatever image there is.
    private static func pickCover(_ images: [String]) -> String? {
        let named = { (name: String) in images.first { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent.lowercased() == name } }
        return ["cover", "folder", "front", "album", "artwork"].lazy.compactMap(named).first ?? images.first
    }
}
