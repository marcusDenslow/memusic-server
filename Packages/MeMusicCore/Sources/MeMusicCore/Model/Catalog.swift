import Foundation

public struct CatalogAlbum: Codable, Sendable, Hashable, Identifiable {
	
	public var id: String
	public var title: String
	public var artist: String?
	public var year: String?
	public var songs: Int
	public var seconds: Double
	public var bytes: Int64
	
	public var format: String?
	public var hasCover: Bool
	
	
	public init(id: String, title: String, artist: String? = nil, year: String? = nil, songs: Int, seconds: Double, bytes: Int64, format: String? = nil, hasCover: Bool) {
		self.id = id
		self.title = title
		self.artist = artist
		self.year = year
		self.songs = songs
		self.seconds = seconds
		self.bytes = bytes
		self.format = format
		self.hasCover = hasCover
	}
}

/// get a single song with GET /v1/catalog/tracks/{id}
public struct CatalogTrack: Codable, Sendable, Hashable, Identifiable {

	public var id: String
	public var title: String
	public var artist: String?
	public var number: Int?
	public var seconds: Double
	public var bytes: Int64
	public var format: AudioFormat
	
	public var file: String
	
	public init(id: String, title: String, artist: String? = nil, number: Int? = nil, seconds: Double, bytes: Int64, format: AudioFormat, file: String) {
		self.id = id
		self.title = title
		self.artist = artist
		self.number = number
		self.seconds = seconds
		self.bytes = bytes
		self.format = format
		self.file = file
	}
}

public struct CatalogAlbumDetail: Codable, Sendable {
	
	public var album: CatalogAlbum
	public var tracks: [CatalogTrack]
	
	public init(album: CatalogAlbum, tracks: [CatalogTrack]) {
		self.album = album
		self.tracks = tracks
	}
}
