enum NoticeRegistry {
    /// In priority order.
    static let rules: [any NoticeRule] = [AccurateModelNoticeRule()]
}
