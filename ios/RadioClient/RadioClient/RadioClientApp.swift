import SwiftUI

@main
struct RadioClientApp: App {
    @StateObject private var apiService = APIService.shared
    @StateObject private var audioPlayer = AudioPlayer.shared
    @Environment(\.scenePhase) private var scenePhase
    /// A radioserver://add link opened from the Camera app, waiting for the user to confirm.
    @State private var pendingLink: ServerLink?

    var body: some Scene {
        WindowGroup {
            TabView {
                NowPlayingView()
                    .tabItem {
                        Label("Now Playing", systemImage: "music.note")
                    }

                ChannelsView()
                    .tabItem {
                        Label("Channels", systemImage: "dot.radiowaves.left.and.right")
                    }

                HistoryView()
                    .tabItem {
                        Label("History", systemImage: "clock")
                    }

                SettingsView()
                    .tabItem {
                        Label("Settings", systemImage: "gear")
                    }
            }
            .environmentObject(apiService)
            .environmentObject(audioPlayer)
            .onOpenURL { url in
                if let link = ServerLink(url: url) {
                    pendingLink = link
                } else {
                    AppLogger.shared.log(.apiFailure, "Ignored a link the app doesn't understand", details: url.absoluteString)
                }
            }
            // Never change servers from a link without asking: anyone can make a QR code.
            .alert("Add this server?", isPresented: Binding(get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }), presenting: pendingLink) { link in
                Button("Add Server") {
                    link.apply(to: apiService)
                    audioPlayer.configurationChanged()
                    pendingLink = nil
                }
                Button("Cancel", role: .cancel) { pendingLink = nil }
            } message: { link in
                Text([link.local, link.remote].compactMap { $0 }.joined(separator: "\n") + "\n\nIts channels will appear next to \(TwentiesLibrary.channel.name).")
            }
            .onAppear {
                audioPlayer.apiService = apiService
                audioPlayer.fetchChannels()
                // No separate initial sync call here — scenePhase below reliably fires
                // for the initial launch too, and firing both was causing two concurrent
                // sync requests right at startup (confirmed in server logs), one of which
                // would get cancelled moments later by the next trigger.
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                // Re-activate audio session in case iOS deactivated it while backgrounded
                audioPlayer.reactivateAudioSession()
                // Flush pendingPlayed immediately whenever the app becomes active
                // so plays recorded while offline are reported to the server promptly.
                // Covers both app launch and returning from background.
                audioPlayer.triggerSync(reason: "app foregrounded")
            case .inactive, .background:
                // Save where we are in the current song right away, so if the app is
                // killed from here (swiped away, jetsammed) the next launch resumes
                // from this spot rather than up to a couple of seconds earlier.
                audioPlayer.persistPlaybackPosition()
            @unknown default:
                break
            }
        }
    }
}
