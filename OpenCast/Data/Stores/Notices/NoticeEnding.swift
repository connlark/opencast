enum NoticeEnding: String, Codable {
    // Raw values are persisted in LocalPreferenceRecord; do not rename.
    case timedOut
    case dismissed
    case acted
}
