import Foundation

struct NewEpisodeDownloadOverrides: Equatable {
    var downloads: Bool?
    var detectsAds: Bool?
    var detectAdsAfter: Date?

    func detectsAds(defaultDownloads: Bool, defaultDetectsAds: Bool) -> Bool {
        (downloads ?? defaultDownloads) && (detectsAds ?? defaultDetectsAds)
    }
}
