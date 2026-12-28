import SwiftData
import SwiftUI

struct LibraryOrderSheet: View {
    @Environment(OpenCastAppModel.self) private var appModel
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var shows: [LibraryOrderShow]
    @State private var saveError: String?
    @State private var hasMovedShows = false

    init(shows: [LibraryOrderShow]) {
        self.shows = shows
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(shows) { show in
                        let cache = appModel.library.podcastCache(for: show.id)
                        HStack(spacing: 12) {
                            ArtworkPlaceholder(
                                title: show.title,
                                imageURL: cache?.artworkURL ?? show.artworkURL,
                                size: 40,
                                preview: cache.flatMap { appModel.library.artworkPreview(for: $0) }
                            )
                            .accessibilityHidden(true)
                            Text(show.title)
                        }
                    }
                    .onMove(perform: moveShows)
                } footer: {
                    Text("This order applies to the Library on this device and in CarPlay. New shows appear at the end.")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reorder Shows")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(hasMovedShows)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: dismiss.callAsFunction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: save)
                }
            }
            .alert("Couldn’t Save Library Order", item: $saveError) { _ in
            } message: { message in
                Text(message)
            }
        }
    }

    private func moveShows(from offsets: IndexSet, to destination: Int) {
        shows.move(fromOffsets: offsets, toOffset: destination)
        hasMovedShows = true
    }

    private func save() {
        let settings = appModel.libraryDisplaySettings
        if settings.setManualOrder(shows.map(\.id), modelContext: modelContext) {
            dismiss()
        } else {
            saveError = settings.lastErrorMessage
        }
    }
}
