import Foundation
import OpenCastCore
import OpenCastPlayback

extension OpenCastAppModel {
    static let progressiveMP3PreferenceKey = "playback.progressiveMP3"
    private static let disablesProgressiveMP3 = ProcessInfo.processInfo.arguments.contains("--opencast-disable-progressive-mp3")

    func mp3Stream(for episode: Episode) -> ProgressiveMP3Download? {
        guard !Self.disablesProgressiveMP3, !isNukingData,
              let url = episode.audioURL,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host()?.isEmpty == false, url.pathExtension.lowercased() == "mp3",
              progressiveMP3Defaults.object(forKey: Self.progressiveMP3PreferenceKey) as? Bool != false
        else {
            return nil
        }
        return .streaming(sourceURL: url)
    }
}
