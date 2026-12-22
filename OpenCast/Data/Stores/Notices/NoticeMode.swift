enum NoticeMode {
    case live
    case suppressed
    case forced(Notice, runsClock: Bool)
}
