import SwiftUI

struct DownloadKeepLimitPicker: View {
    @Binding var selection: DownloadKeepLimit?
    var followedDefault: DownloadKeepLimit?
    var requiresLimit = false

    var body: some View {
        Picker("Keep Downloaded", selection: $selection) {
            if let followedDefault {
                Text("Default (\(followedDefault.title))")
                    .tag(DownloadKeepLimit?.none)
                Divider()
            }
            ForEach(DownloadKeepLimit.allCases) { keepLimit in
                Text(keepLimit.title)
                    .tag(Optional(keepLimit))
                    .disabled(requiresLimit && keepLimit == .noLimit)
            }
        }
    }
}
