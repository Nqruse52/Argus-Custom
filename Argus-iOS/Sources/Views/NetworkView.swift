import SwiftUI

struct NetworkView: View {
    @ObservedObject var client: ArgusClient

    enum FilterState: String, CaseIterable, Identifiable {
        case all = "すべて"
        case established = "通信中"
        case listen = "待機中"

        var id: String { rawValue }
    }

    @State private var searchText = ""
    @State private var filterState: FilterState = .all
    @State private var confirmCloseTarget: ConnectionItem?

    private var filteredConnections: [ConnectionItem] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return client.connections.filter { conn in
            switch filterState {
            case .all:
                break
            case .established:
                if conn.state?.lowercased() != "established" { return false }
            case .listen:
                if conn.state?.lowercased() != "listen" { return false }
            }
            if trimmed.isEmpty { return true }
            return (conn.processName?.lowercased().contains(trimmed) ?? false)
                || conn.localAddress.lowercased().contains(trimmed)
                || String(conn.localPort).contains(trimmed)
                || (conn.remoteAddress?.lowercased().contains(trimmed) ?? false)
        }
    }

    private func canClose(_ conn: ConnectionItem) -> Bool {
        conn.protocolName.lowercased() == "tcp"
            && conn.state?.lowercased() == "established"
            && conn.remoteAddress != nil
            && (conn.remotePort ?? 0) > 0
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    TextField("プロセス名 / IP / ポートで検索", text: $searchText)
                        .textFieldStyle(.plain)
                        .padding(8)
                        .background(ArgusTheme.bgElevated)
                        .cornerRadius(8)
                        .foregroundColor(ArgusTheme.textPrimary)

                    Picker("状態", selection: $filterState) {
                        ForEach(FilterState.allCases) { st in
                            Text(st.rawValue).tag(st)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(ArgusTheme.bgSecondary)

                List(filteredConnections) { conn in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(conn.processName ?? "PID \(conn.pid)")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(ArgusTheme.textPrimary)
                            Spacer()
                            Text("\(conn.protocolName.uppercased()) • \(conn.state ?? "-")")
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(ArgusTheme.bgElevated)
                                .foregroundColor(
                                    conn.state == "established" ? ArgusTheme.statusOk : ArgusTheme.textSecondary
                                )
                                .cornerRadius(4)
                        }
                        Text("\(conn.localAddress):\(conn.localPort)  →  \(conn.remoteAddress ?? "*"):\(conn.remotePort.map(String.init) ?? "*")")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(ArgusTheme.textMuted)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if canClose(conn) {
                            confirmCloseTarget = conn
                        }
                    }
                    .contextMenu {
                        if canClose(conn) {
                            Button(role: .destructive) {
                                confirmCloseTarget = conn
                            } label: {
                                Label("接続を切断", systemImage: "xmark.octagon")
                            }
                        }
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable {
                    await client.fetchConnections()
                }
            }
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationTitle("接続 (\(filteredConnections.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await client.fetchConnections() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.white)
                    }
                }
            }
            .task {
                if client.connections.isEmpty && client.isConfigured {
                    await client.fetchConnections()
                }
            }
            .alert(
                "接続を切断",
                isPresented: Binding(
                    get: { confirmCloseTarget != nil },
                    set: { if !$0 { confirmCloseTarget = nil } }
                )
            ) {
                Button("キャンセル", role: .cancel) { confirmCloseTarget = nil }
                Button("切断する", role: .destructive) {
                    if let target = confirmCloseTarget {
                        confirmCloseTarget = nil
                        Task { _ = await client.closeConnection(target) }
                    }
                }
            } message: {
                if let target = confirmCloseTarget {
                    Text("\(target.processName ?? "PID \(target.pid)") の接続 \(target.localAddress):\(target.localPort) → \(target.remoteAddress ?? ""):\(target.remotePort ?? 0) を切断しますか？")
                }
            }
        }
    }
}
