import Foundation
import OpenCastCore

enum RemoteTranscriptionLanguage {
    private static let supported: Set<String> = [
        "af", "am", "ar", "as", "az", "ba", "be", "bg", "bn", "bo", "br", "bs", "ca", "cs", "cy",
        "da", "de", "el", "en", "es", "et", "eu", "fa", "fi", "fo", "fr", "gl", "gu", "ha", "haw",
        "he", "hi", "hr", "ht", "hu", "hy", "id", "is", "it", "ja", "jw", "ka", "kk", "km", "kn",
        "ko", "la", "lb", "ln", "lo", "lt", "lv", "mg", "mi", "mk", "ml", "mn", "mr", "ms", "mt",
        "my", "ne", "nl", "nn", "no", "oc", "pa", "pl", "ps", "pt", "ro", "ru", "sa", "sd", "si",
        "sk", "sl", "sn", "so", "sq", "sr", "su", "sv", "sw", "ta", "te", "tg", "th", "tk", "tl",
        "tr", "tt", "uk", "ur", "uz", "vi", "yi", "yo", "yue", "zh",
    ]

    private static let aliases = [
        "in": "id", "iw": "he", "ji": "yi", "mo": "ro", "nb": "no", "nob": "no",
        "jv": "jw", "jav": "jw", "fil": "tl", "tgl": "tl", "cmn": "zh",
        "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my", "chi": "zh", "cze": "cs",
        "dut": "nl", "fre": "fr", "geo": "ka", "ger": "de", "gre": "el", "ice": "is",
        "mac": "mk", "mao": "mi", "may": "ms", "per": "fa", "rum": "ro", "slo": "sk",
        "tib": "bo", "wel": "cy",
    ]

    static func hint(for podcastLanguageCode: String?) -> String? {
        guard let tag = RSSLanguageNormalizer.normalized(podcastLanguageCode) else { return nil }
        let primary = tag.prefix { $0 != "-" && $0 != "_" }.lowercased()
        let standard = if primary.count == 3 && !supported.contains(primary) {
            Locale.LanguageCode(primary).identifier(.alpha2) ?? primary
        } else {
            primary
        }
        let hint = aliases[standard] ?? standard
        return hint != "en" && supported.contains(hint) ? hint : nil
    }
}
