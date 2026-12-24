import Foundation
import MeMusicCore

/// Whether everyone may copy everything on the server to their phones, or only what they got themselves (`KeepRule`). The
/// owner's choice, made on their phone (data/downloads.json) or as the server starts (MEMUSIC_DOWNLOADS). Read each time, so
/// whoever asks has the same answer.
struct Keeping: Sendable {
    private let store: JSONFile<DownloadSetting>
    private let otherwise: Bool

    init(config: ServerConfig) {
        store = JSONFile(url: config.data.appending(path: "downloads.json"))
        otherwise = config.everyoneDownloads
    }

    var everyone: Bool { store.load()?.everyone ?? otherwise }
    var setting: DownloadSetting { DownloadSetting(everyone: everyone) }

    func set(_ new: DownloadSetting) -> DownloadSetting {
        store.save(new)
        log("downloads: \(new.everyone ? "everyone may keep everything on the server" : "people keep what they got themselves")")
        return setting
    }
}
