import SwiftUI

struct ContentView: View {
    @ObservedObject var client: ArgusClient

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            TabView {
                PerformanceView(client: client)
                    .tabItem {
                        Label("パフォーマンス", systemImage: "waveform.path.ecg")
                    }
                ProcessesView(client: client)
                    .tabItem {
                        Label("プロセス", systemImage: "list.bullet.rectangle")
                    }
                NetworkView(client: client)
                    .tabItem {
                        Label("接続", systemImage: "network")
                    }
                SystemView(client: client)
                    .tabItem {
                        Label("システム", systemImage: "internaldrive")
                    }
                SettingsView(client: client)
                    .tabItem {
                        Label("設定", systemImage: "gearshape")
                    }
            }
            .tint(.white)
        }
        .background(ArgusTheme.bgPrimary)
        .preferredColorScheme(.dark)
        .alert(
            "通知",
            isPresented: Binding(
                get: { client.lastActionMessage != nil },
                set: { if !$0 { client.lastActionMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(client.lastActionMessage ?? "")
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text("Argus iOS")
                .font(.caption.bold())
                .foregroundColor(ArgusTheme.textPrimary)
            Spacer()
            Text(client.connectionState.label)
                .font(.caption2)
                .foregroundColor(ArgusTheme.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(ArgusTheme.bgSecondary)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(ArgusTheme.border),
            alignment: .bottom
        )
    }

    private var statusColor: Color {
        switch client.connectionState {
        case .connected: return ArgusTheme.statusOk
        case .connecting: return ArgusTheme.statusWarn
        case .disconnected, .error: return ArgusTheme.statusDanger
        }
    }
}
