import SwiftUI

struct ConnectionBanner: View {
    let monitor: HubStatusMonitor
    @State private var showDisconnected = false

    /// Only surface the disconnect banner once a server has been configured, so a
    /// never-configured first launch (handled by onboarding) stays clean.
    private var isServerConfigured: Bool {
        ServerConnectionStore.shared.hasConfiguration
    }

    var body: some View {
        Group {
            if showDisconnected, isServerConfigured, !isConnected {
                Button {
                    monitor.reconnectNow()
                } label: {
                    capsule(text: "Disconnected. Tap to reconnect", color: .red.opacity(0.85))
                }
                .buttonStyle(.plain)
                .accessibilityHint("Reconnects to the server.")
                .padding(.vertical, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.default, value: showDisconnected)
        // Restart the grace period on every return to the foreground: the socket
        // usually died while suspended, and a sleep started before suspension
        // would otherwise expire the moment the app resumes.
        .task(id: [isConnected, monitor.isAppActive]) {
            showDisconnected = false
            guard !isConnected, monitor.isAppActive else { return }
            try? await Task.sleep(for: Self.gracePeriod)
            if !Task.isCancelled {
                showDisconnected = true
            }
        }
    }

    /// Covers a normal reconnect on resume (VPN wake-up plus handshake), so
    /// the banner only reports a connection that really could not be made.
    private static let gracePeriod: Duration = .seconds(4)

    private var isConnected: Bool { monitor.connectionState == .connected }

    private func capsule(text: String, color: Color) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(color, in: Capsule())
    }
}
