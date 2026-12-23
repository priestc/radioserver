import SwiftUI

/// Searches the Wi-Fi network for radioservers and lets the user pick one.
struct FindServerView: View {
    @Environment(\.dismiss) private var dismiss
    var onPick: (LANScanner.Found) -> Void

    @State private var found: [LANScanner.Found] = []
    @State private var scanning = false
    @State private var error: String?
    @State private var scannedOnce = false

    var body: some View {
        NavigationStack {
            List {
                if scanning {
                    HStack {
                        ProgressView()
                        Text("Searching this network…").foregroundColor(.secondary)
                    }
                }
                if let error {
                    Text(error).foregroundColor(.red)
                }
                ForEach(found) { server in
                    Button {
                        onPick(server)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name).foregroundColor(.primary)
                            Text(server.url).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                if scannedOnce && !scanning && found.isEmpty && error == nil {
                    Text("No radioserver found on this network. If iOS just asked to allow Local Network access, allow it and search again. The server must be running and listening on port \(String(LANScanner.port)).")
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Find a Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Search Again") { Task { await scan() } }
                        .disabled(scanning)
                }
            }
            .task { await scan() }
        }
    }

    private func scan() async {
        scanning = true
        error = nil
        do {
            found = try await LANScanner.scan()
            AppLogger.shared.log(.apiSuccess, "Network search found \(found.count) server\(found.count == 1 ? "" : "s")")
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
            AppLogger.shared.log(.apiFailure, "Network search failed — \(error.localizedDescription)")
        }
        scanning = false
        scannedOnce = true
    }
}
