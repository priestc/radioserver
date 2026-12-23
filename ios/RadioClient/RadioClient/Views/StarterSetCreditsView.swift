import SwiftUI

/// Lists every recording in the built-in starter set, with where it came from.
struct StarterSetCreditsView: View {
    @State private var tracks: [TwentiesLibrary.Track] = []
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Text("These recordings are built into the app, so \(TwentiesLibrary.channel.name) can play from the first launch, even with no internet. All were made between 1920 and 1925, are in the public domain in the United States, and come from Wikimedia Commons.")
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
        .navigationTitle("Built-in Songs")
        .onAppear {
            do {
                tracks = try TwentiesLibrary.bundledTracks()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
