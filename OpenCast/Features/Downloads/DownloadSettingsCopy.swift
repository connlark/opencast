enum DownloadSettingsCopy {
    /// Names the in-use states only; the trim's transcript-audio exception is left out on purpose.
    static let keptDownloadsSentence = "The current episode and episodes being transcribed or scanned for ads are kept."

    /// Shown always: showing it only when a scanned episode is removable takes a hash
    /// comparison per row.
    static let scannedEpisodesSentence = "Removing a scanned episode’s audio turns off its automatic ad skips until it is scanned again."

    static let detectAdsInNewEpisodesFooter = "Turning on ad detection also enables downloads. It scans the newest episode if already downloaded or downloaded by this change. Each scan uses your AI Services key or trial. Automatic scans pause while downloads are off."
}
