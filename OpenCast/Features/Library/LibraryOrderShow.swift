struct LibraryOrderShow: Identifiable {
    let id: String
    let title: String
    let artworkURL: String?

    init(_ subscription: SubscriptionRecord) {
        id = subscription.feedURL
        title = subscription.title
        artworkURL = subscription.artworkURL
    }
}
