import AppIntents

@AppEntity(schema: .audio.warmupAudioQueueResult)
struct OpenCastAudioQueueResult {
    static let defaultQuery = OpenCastAudioQueueResultQuery()

    @available(iOS 27.3, *)
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    let id: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "Audio Queue") }
}
