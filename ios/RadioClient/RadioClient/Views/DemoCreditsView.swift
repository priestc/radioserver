import SwiftUI

/// Lists every recording in the demo, with where it came from.
struct DemoCreditsView: View {
    @State private var tracks: [DemoLibrary.Track] = []
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Text("The \(DemoLibrary.channel.name) channel plays recordings made between 1920 and 1925. They are in the public domain in the United States and were taken from Wikimedia Commons.")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
            if let error {
                Section {
                    Text(error).foregroundColor(.red)
                }
            }
            Section("Recordings") {
                ForEach(tracks, id: \.file) { track in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title).fontWeight(.medium)
                        Text("\(track.artist) · \(String(track.year))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let url = URL(string: track.source) {
                            Link("Source", destination: url)
                                .font(.caption2)
                        }
                    }
                }
            }
        }
        .navigationTitle("Demo Channel")
        .onAppear {
            do {
                tracks = try DemoLibrary.bundledTracks()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
