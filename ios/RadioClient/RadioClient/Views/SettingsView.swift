import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var api: APIService
    @EnvironmentObject var audioPlayer: AudioPlayer
    @State private var testResult: String?
    @State private var isTesting = false
    @State private var showScanner = false
    @State private var showFindServer = false
    @State private var setupHint: String?
    @State private var cacheCleared = false
    @State private var confirmResetQueue = false
    @State private var twentiesServerURL = TwentiesLibrary.serverURL

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showFindServer = true
                    } label: {
                        Label("Find a Server on This Network", systemImage: "wifi")
                    }
                    Button {
                        showScanner = true
                    } label: {
                        Label("Scan the Server's QR Code", systemImage: "qrcode.viewfinder")
                    }
                    if let setupHint {
                        Text(setupHint)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Your Own Server")
                } footer: {
                    Text("Add a radioserver with your own music. Its channels appear next to \(TwentiesLibrary.channel.name). The QR code is on the server's admin page under API keys.")
                }

                Section("Server") {
                    TextField("Local IP (e.g. 192.168.1.50)", text: $api.localURL)
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    TextField("Remote IP (e.g. 100.64.0.1)", text: $api.remoteURL)
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    HStack {
                        Text("Using")
                        Spacer()
                        Text(api.isOnLocalNetwork ? "Local" : "Remote")
                            .foregroundColor(.secondary)
                    }

                    Toggle("Download away from home", isOn: $api.allowRemoteDownloads)
                    Text("When off, new songs only download while connected to the local server. Cached music always plays.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    HStack {
                        TextField("API Key", text: $api.apiKey)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .fontDesign(.monospaced)

                        Button {
                            showScanner = true
                        } label: {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.title2)
                        }
                    }
                }

                Section {
                    Button(action: testConnection) {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if isTesting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(!api.isConfigured || isTesting)

                    if let result = testResult {
                        Text(result)
                            .font(.caption)
                            .foregroundColor(result.hasPrefix("Connected") ? .green : .red)
                    }
                }

                Section("Cache") {
                    // No server means no All Music — don't show it as an empty row.
                    ForEach(audioPlayer.cachedChannelStats.filter { $0.channelId != nil || !audioPlayer.allMusicRow.isEmpty }, id: \.name) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.name)
                                Spacer()
                                Text(CacheFormat.bytes(entry.sizeBytes))
                                    .foregroundColor(.secondary)
                            }
                            ChannelCacheLimitWidget(channelId: entry.channelId, channelName: entry.name)
                        }
                    }

                    let artworkSize = CacheManager.shared.totalArtworkSizeMB()
                    HStack {
                        Text("Artwork")
                        Spacer()
                        Text(String(format: "%.1f MB", artworkSize))
                            .foregroundColor(.secondary)
                    }

                    let totalAudio = CacheManager.shared.totalCacheSizeMB()
                    HStack {
                        Text("Total Cache")
                            .fontWeight(.semibold)
                        Spacer()
                        Text(String(format: "%.1f MB", totalAudio + artworkSize))
                            .foregroundColor(.secondary)
                            .fontWeight(.semibold)
                    }

                    Button {
                        audioPlayer.fillAllCaches()
                    } label: {
                        HStack {
                            Text("Fill All Caches")
                            Spacer()
                            if audioPlayer.isFillingCache {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(audioPlayer.isFillingCache)

                    Button("Clear Cache", role: .destructive) {
                        audioPlayer.clearAllCaches()
                        cacheCleared = true
                    }
                    if cacheCleared {
                        Text("Cache cleared.")
                            .font(.caption)
                            .foregroundColor(.green)
                    }

                    Button(role: .destructive) {
                        confirmResetQueue = true
                    } label: {
                        HStack {
                            Text("Reset Queue")
                            Spacer()
                            if audioPlayer.isResettingQueue {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(audioPlayer.isResettingQueue)
                    .confirmationDialog(
                        "Reset the queue for every channel?",
                        isPresented: $confirmResetQueue,
                        titleVisibility: .visible
                    ) {
                        Button("Reset Queue", role: .destructive) {
                            audioPlayer.resetQueue()
                        }
                    } message: {
                        Text("Deletes every downloaded upcoming song, has the server pick new ones, then downloads them. The song playing now keeps playing.")
                    }
                    if let error = audioPlayer.resetQueueError {
                        Text("Couldn't reset the queue: \(error)")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                Section {
                    NavigationLink("Built-in Song Credits") { StarterSetCreditsView() }
                    TextField(TwentiesLibrary.defaultServerURL, text: $twentiesServerURL)
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit {
                            let trimmed = twentiesServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            let new = trimmed.isEmpty ? TwentiesLibrary.defaultServerURL : trimmed
                            guard new != TwentiesLibrary.serverURL else { return }
                            TwentiesLibrary.serverURL = new
                            twentiesServerURL = new
                            audioPlayer.configurationChanged()
                        }
                } header: {
                    Text(TwentiesLibrary.channel.name)
                } footer: {
                    Text("\(TwentiesLibrary.channel.name) is always in your channel list. It plays public-domain recordings from the server above, plus songs built into the app so there's music even with no internet. Leave the address blank for the standard server. After changing it, use Reset Queue.")
                }
            }
            .onAppear {
                cacheCleared = false
                // Stats are computed on-device — no server round trip just for looking.
                audioPlayer.recalculateCacheStats()
            }
            // Pick up a newly entered server/key right away — otherwise nothing would
            // talk to the server until the next tab switch or app foreground.
            .onChange(of: api.localURL) { _, _ in audioPlayer.configurationChanged() }
            .onChange(of: api.remoteURL) { _, _ in audioPlayer.configurationChanged() }
            .onChange(of: api.allowRemoteDownloads) { _, _ in audioPlayer.configurationChanged() }
            .onChange(of: api.apiKey) { _, _ in audioPlayer.configurationChanged() }
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showFindServer) {
                FindServerView { server in
                    api.localURL = server.url
                    setupHint = api.apiKey.isEmpty
                        ? "Found \(server.name). Now scan its QR code, or type its API key below."
                        : "Using \(server.name) at \(server.url)."
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerView { code in
                    guard let link = ServerLink(string: code) else {
                        setupHint = "That QR code isn't a radioserver code."
                        return
                    }
                    link.apply(to: api)
                    setupHint = link.local == nil && link.remote == nil
                        ? "API key added. This older server's code has no address in it, so also enter the server's address below."
                        : "Server added."
                }
            }
        }
    }

    private func testConnection() {
        isTesting = true
        testResult = nil
        Task {
            let which = api.isOnLocalNetwork ? "local" : "remote"
            let result = await api.testConnection()
            await MainActor.run {
                switch result {
                case .success(let count):
                    testResult = "Connected via \(which) — \(count) songs available"
                case .failure(let error):
                    testResult = "Failed via \(which): \(error.localizedDescription)"
                }
                isTesting = false
            }
        }
    }
}
