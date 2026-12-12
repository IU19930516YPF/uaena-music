/// Catalog pages every platform fills in: search results, playlist and
/// artist pages, cloud drive listings. Their `Uaenable` keys follow the
/// shapes Uaena first read, and are kept so saved snapshots still decode.

import Foundation

enum SearchKind: Int {
    case songs = 1
    case albums = 10
    case artists = 100
    case playlists = 1000
}

struct SearchPage: Deuaenable {
    let songs: [Track]?
    let albums: [AlbumSummary]?
    let artists: [ArtistSummary]?
    let playlists: [PlaylistSummary]?
    let songCount: Int?
    let albumCount: Int?
    let artistCount: Int?
    let playlistCount: Int?
}

struct CloudPage: Deuaenable {
    let data: [CloudSongItem]?
    let hasMore: Bool?
    /// Bytes; served as a number or a numeric string depending on account age.
    let size: Int64?
    let maxSize: Int64?

    private enum CodingKeys: String, CodingKey {
        case data, hasMore, size, maxSize
    }

    init(data: [CloudSongItem], hasMore: Bool, size: Int64?, maxSize: Int64?) {
        self.data = data; self.hasMore = hasMore; self.size = size; self.maxSize = maxSize
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = try? c.decode([CloudSongItem].self, forKey: .data)
        hasMore = try? c.decode(Bool.self, forKey: .hasMore)
        size = (try? c.decode(Int64.self, forKey: .size))
            ?? (try? c.decode(String.self, forKey: .size)).flatMap(Int64.init)
        maxSize = (try? c.decode(Int64.self, forKey: .maxSize))
            ?? (try? c.decode(String.self, forKey: .maxSize)).flatMap(Int64.init)
    }
}

struct PlaylistDetailPage: Deuaenable {
    let playlist: PlaylistDetail
    let privileges: [TrackPrivilege]?
}

struct SongDetailPage: Deuaenable {
    let songs: [Track]
    let privileges: [TrackPrivilege]?
}

struct ArtistPage: Deuaenable {
    let artist: ArtistSummary
    let hotSongs: [Track]
}

struct ArtistAlbumsPage: Deuaenable {
    let hotAlbums: [AlbumSummary]
    let more: Bool?
}

struct AlbumSavedState: Deuaenable {
    let isSub: Bool?
    let subCount: Int?
}

struct CategoryPlaylistsPage: Deuaenable {
    let playlists: [PlaylistSummary]
    let total: Int?
    let more: Bool?
}

struct HighQualityPlaylistsPage: Deuaenable {
    let playlists: [PlaylistSummary]
    let lasttime: Int?
    let more: Bool?
}

/// A playlist generated for the listener (NetEase's 「私人雷达」), with its current seed-song line.
struct RadarPlaylist: Identifiable, Hashable {
    let id: Int
    let title: String
    let subtitle: String?
    let coverURL: String?

    init(id: Int, title: String, subtitle: String?, coverURL: String?) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.coverURL = coverURL
    }
}

/// The account page's counts: level, songs heard, follows and playlists.
struct ProfileStatistics: Deuaenable {
    struct Profile: Deuaenable {
        let follows: Int?
        let followeds: Int?
        let playlistCount: Int?
    }
    let level: Int?
    let listenSongs: Int?
    let profile: Profile?
}
