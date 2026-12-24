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
	/// A folder of loose songs (Songs/, Singles/, anything mixed) rather than an album: its songs are listed one by
	/// one. nil from servers before 0.2 and from Jellyfin and Subsonic.
	public var loose: Bool?
	/// Played from search and not kept: when the server lets it go, seconds since 1970. nil when it stays.
	public var expires: Double?
	/// One of your playlists as the server has its songs (an imported playlist, its songs matched against what's
	/// there), not a folder: `songs` is how many of them it has. nil for an album.
	public var playlist: Bool?
	/// The one asking may delete it from the server (`POST /v1/catalog/remove`): what the server got for them, or
	/// its library for its owner; never the server's own music folders. nil from servers before 0.3 and from Jellyfin
	/// and Subsonic, which can't.
	public var removable: Bool?
	/// Who got it onto the server, when they share that with the one asking (`SocialSettings.music`). nil otherwise, for
	/// the server's own music folders, from servers without "social", and from Jellyfin and Subsonic.
	public var brought: AlbumCredit?
	/// A friend's, here to be played for a while and not theirs to keep: sent to them, or on in a jam (`LendRequest`).
	/// nil for everything else, and from servers without "reports".
	public var lent: Bool?
	/// Whether the one asking may copy it to their phone when only their own music is theirs to keep (`KeepRule`): they got
	/// it, or they run the server, or its owner lets everyone. false: it's here to be played. nil from servers without
	/// "keeps", and from Jellyfin and Subsonic, which decide that themselves.
	public var keep: Bool?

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
	/// The server's own loudness measurement or the file's ReplayGain tags, when it says (Jellyfin, OpenSubsonic).
	/// Tags read from the file once it's on the phone take precedence.
	public var loudness: Loudness?
	/// As with an album's.
	public var lent: Bool?
	/// As with an album's. A playlist can have both kinds in it.
	public var keep: Bool?

	public init(id: String, title: String, artist: String? = nil, number: Int? = nil, seconds: Double, bytes: Int64, format: AudioFormat, file: String,
				loudness: Loudness? = nil) {
		self.id = id
		self.title = title
		self.artist = artist
		self.number = number
		self.seconds = seconds
		self.bytes = bytes
		self.format = format
		self.file = file
		self.loudness = loudness
	}
}

public struct CatalogAlbumDetail: Codable, Sendable, Hashable {
	
	public var album: CatalogAlbum
	public var tracks: [CatalogTrack]
	
	public init(album: CatalogAlbum, tracks: [CatalogTrack]) {
		self.album = album
		self.tracks = tracks
	}
}

/// Delete from the server (`POST /v1/catalog/remove`): an album (or one of your playlists) by its id, or songs by
/// theirs (catalogue ids, or the ids a song played from search was offered with). Deleted music goes to the server's
/// trash, from where `POST /v1/catalog/restore/{undo}` puts it back. Nothing on any phone is touched.
public struct CatalogRemoveRequest: Codable, Sendable {
	public var album: String?
	public var tracks: [String]?
	/// Songs a playlist on the server would lose (it has them, and nothing else there stands in) stay, moved to the
	/// Songs folder beside them: deleting an album. Off, deleting a song you chose: it goes, and leaves its playlists.
	public var keepPlaylistSongs: Bool
	/// Only say what would happen.
	public var dryRun: Bool

	public init(album: String? = nil, tracks: [String]? = nil, keepPlaylistSongs: Bool, dryRun: Bool) {
		self.album = album
		self.tracks = tracks
		self.keepPlaylistSongs = keepPlaylistSongs
		self.dryRun = dryRun
	}
}

/// What deleting did, or would do.
public struct CatalogRemoval: Codable, Sendable, Hashable {
	public var title: String
	/// Songs going to the trash, and their size.
	public var songs: Int
	public var bytes: Int64
	/// Songs staying for a playlist's sake (deleting an album); a playlist's songs, when only the playlist goes.
	public var kept: Int
	/// The playlists those songs are kept for; with `keepPlaylistSongs` off, the playlists that lose a song. Somebody
	/// else's is only `friends`, except to the server's owner.
	public var playlists: [String]
	/// Only the list goes (one of your playlists): its songs stay.
	public var playlist: Bool
	/// After the real thing: the id to put it back with.
	public var undo: String?

	/// Stands for any playlist of somebody else's: its name isn't for the one asking.
	public static let friends = "a friend's playlist"

	public init(title: String, songs: Int, bytes: Int64, kept: Int, playlists: [String], playlist: Bool = false, undo: String? = nil) {
		self.title = title
		self.songs = songs
		self.bytes = bytes
		self.kept = kept
		self.playlists = playlists
		self.playlist = playlist
		self.undo = undo
	}
}
