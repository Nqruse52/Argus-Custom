import SwiftUI

struct SystemView: View {
    @ObservedObject var client: ArgusClient

    enum SystemTab: String, CaseIterable, Identifiable {
        case overviewAndServices = "概要・サービス"
        case startup = "スタートアップ"
        var id: String { rawValue }
    }

    @State private var activeTab: SystemTab = .overviewAndServices
    @State private var serviceSearch = ""
    @State private var onlyRunning = false
    @State private var selectedService: ServiceItem?
    @State private var confirmServiceAction: (name: String, display: String, action: String)?
    @State private var showServiceConfirm = false

    @State private var startupSearch = ""
    @State private var selectedStartup: StartupItem?
    @State private var confirmStartupDelete: StartupItem?

    private var filteredServices: [ServiceItem] {
        let trimmed = serviceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return client.services.filter { svc in
            if onlyRunning && svc.state != "running" { return false }
            if trimmed.isEmpty { return true }
            return svc.name.lowercased().contains(trimmed)
                || svc.displayName.lowercased().contains(trimmed)
        }
    }

    private var filteredStartup: [StartupItem] {
        let trimmed = startupSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return client.startupItems.filter { item in
            if trimmed.isEmpty { return true }
            return item.name.lowercased().contains(trimmed)
                || item.command.lowercased().contains(trimmed)
                || (item.publisher?.lowercased().contains(trimmed) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if activeTab == .overviewAndServices {
                    overviewAndServicesList
                } else {
                    startupList
                }
            }
            .scrollContentBackground(.hidden)
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Section", selection: $activeTab) {
                        ForEach(SystemTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task {
                            if activeTab == .overviewAndServices {
                                await client.fetchVolumes()
                                await client.fetchServices()
                            } else {
                                await client.fetchStartupItems()
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.white)
                    }
                }
            }
            .task(id: activeTab) {
                guard client.isConfigured else { return }
                if activeTab == .overviewAndServices {
                    if client.volumes.isEmpty { await client.fetchVolumes() }
                    if client.services.isEmpty { await client.fetchServices() }
                } else if client.startupItems.isEmpty {
                    await client.fetchStartupItems()
                }
            }
        }
    }

    private var overviewAndServicesList: some View {
        List {
            if let snap = client.snapshot {
                Section("ホスト概要") {
                    summaryRow("稼働時間", ArgusFormat.uptime(snap.system.uptimeMs ?? 0))
                    summaryRow("プロセス / スレッド", "\(snap.system.processCount ?? 0) / \(snap.system.threadCount ?? 0)")
                    summaryRow("ハンドル数", "\(snap.system.handleCount ?? 0)")
                }
                .listRowBackground(ArgusTheme.cardBg)

                if !client.volumes.isEmpty {
                    Section("ドライブ空き容量") {
                        ForEach(client.volumes) { vol in
                            let pct = vol.totalBytes > 0
                                ? Double(vol.usedBytes) / Double(vol.totalBytes)
                                : 0.0
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(vol.label.isEmpty ? vol.drive : "\(vol.drive) (\(vol.label))")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(ArgusTheme.textPrimary)
                                    Spacer()
                                    Text("空き \(ArgusFormat.bytes(vol.freeBytes))")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundColor(pct > 0.9 ? ArgusTheme.statusWarn : ArgusTheme.textPrimary)
                                }
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(ArgusTheme.bgElevated)
                                        RoundedRectangle(cornerRadius: 3)
                                            .fill(pct > 0.9 ? ArgusTheme.statusWarn : Color.white)
                                            .frame(width: max(4, geo.size.width * pct))
                                    }
                                }
                                .frame(height: 6)
                                HStack {
                                    Text("\(vol.fileSystem) • 使用 \(ArgusFormat.bytes(vol.usedBytes)) / \(ArgusFormat.bytes(vol.totalBytes))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(ArgusTheme.textMuted)
                                    Spacer()
                                    Text(String(format: "%.0f%%", pct * 100.0))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(ArgusTheme.textMuted)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }

                if let disks = snap.hardware.disks, !disks.isEmpty {
                    Section("ストレージ") {
                        ForEach(disks) { disk in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(disk.info.model ?? "Disk")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(ArgusTheme.textPrimary)
                                    Spacer()
                                    if let temp = disk.temperature {
                                        Text(String(format: "%.0f°C", temp))
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(ArgusTheme.textSecondary)
                                    }
                                }
                                let vols = disk.info.volumes?.joined(separator: ", ") ?? "—"
                                let size = disk.info.size.map { ArgusFormat.bytes($0) } ?? "—"
                                Text("ボリューム: \(vols)  •  容量: \(size)  •  \(disk.info.bus?.uppercased() ?? "")")
                                    .font(.caption2)
                                    .foregroundColor(ArgusTheme.textMuted)
                            }
                        }
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }
            }

            Section {
                HStack {
                    TextField("サービス検索", text: $serviceSearch)
                        .textFieldStyle(.plain)
                        .foregroundColor(ArgusTheme.textPrimary)
                    Toggle("実行中のみ", isOn: $onlyRunning)
                        .labelsHidden()
                        .tint(.white)
                }
                .listRowBackground(ArgusTheme.bgElevated)

                ForEach(filteredServices) { svc in
                    Button {
                        selectedService = svc
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(svc.displayName)
                                    .font(.subheadline)
                                    .foregroundColor(ArgusTheme.textPrimary)
                                    .lineLimit(1)
                                Text("\(svc.name) • \(svc.startType ?? "-")")
                                    .font(.caption2.monospaced())
                                    .foregroundColor(ArgusTheme.textMuted)
                            }
                            Spacer()
                            Text(svc.state)
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(ArgusTheme.bgElevated)
                                .foregroundColor(
                                    svc.state == "running" ? ArgusTheme.statusOk : ArgusTheme.textMuted
                                )
                                .cornerRadius(4)
                        }
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }
            } header: {
                Text("Windows サービス (\(filteredServices.count))")
            }
        }
        .refreshable {
            await client.fetchVolumes()
            await client.fetchServices()
        }
        .confirmationDialog(
            selectedService?.displayName ?? "サービス操作",
            isPresented: Binding(
                get: { selectedService != nil },
                set: { if !$0 { selectedService = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let svc = selectedService {
                if svc.state != "running" {
                    Button("開始 (Start)") {
                        confirmServiceAction = (svc.name, svc.displayName, "start")
                        showServiceConfirm = true
                    }
                }
                if svc.state == "running" && svc.canStop {
                    Button("停止 (Stop)", role: .destructive) {
                        confirmServiceAction = (svc.name, svc.displayName, "stop")
                        showServiceConfirm = true
                    }
                    Button("再起動 (Restart)") {
                        confirmServiceAction = (svc.name, svc.displayName, "restart")
                        showServiceConfirm = true
                    }
                }
                Button("キャンセル", role: .cancel) {}
            }
        }
        .alert("サービス「\(confirmServiceAction?.display ?? "")」を \(confirmServiceAction?.action ?? "") しますか？", isPresented: $showServiceConfirm) {
            Button("キャンセル", role: .cancel) {}
            Button("実行", role: .destructive) {
                if let act = confirmServiceAction {
                    Task {
                        _ = await client.sendServiceAction(name: act.name, action: act.action)
                    }
                }
            }
        }
    }

    private var startupList: some View {
        List {
            Section {
                TextField("スタートアップ項目を検索", text: $startupSearch)
                    .textFieldStyle(.plain)
                    .foregroundColor(ArgusTheme.textPrimary)
                    .listRowBackground(ArgusTheme.bgElevated)

                ForEach(filteredStartup) { item in
                    Button {
                        selectedStartup = item
                    } label: {
                        HStack(spacing: 10) {
                            ProcessIconView(client: client, iconId: item.icon, size: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(ArgusTheme.textPrimary)
                                        .lineLimit(1)
                                    if !item.exists {
                                        Text("参照先なし")
                                            .font(.system(size: 9))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(ArgusTheme.bgElevated)
                                            .foregroundColor(ArgusTheme.statusWarn)
                                            .cornerRadius(3)
                                    }
                                }
                                Text("\(item.location)\(item.publisher.map { " • \($0)" } ?? "")")
                                    .font(.caption2)
                                    .foregroundColor(ArgusTheme.textMuted)
                                    .lineLimit(1)
                                Text(item.command)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(ArgusTheme.textMuted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(item.blocked ?? (item.enabled ? "有効" : "無効"))
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(ArgusTheme.bgElevated)
                                .foregroundColor(
                                    item.blocked != nil
                                        ? ArgusTheme.statusWarn
                                        : (item.enabled ? ArgusTheme.statusOk : ArgusTheme.textMuted)
                                )
                                .cornerRadius(4)
                        }
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }
            } header: {
                Text("スタートアップ項目 (\(filteredStartup.count))")
            }
        }
        .refreshable {
            await client.fetchStartupItems()
        }
        .confirmationDialog(
            selectedStartup?.name ?? "スタートアップ操作",
            isPresented: Binding(
                get: { selectedStartup != nil },
                set: { if !$0 { selectedStartup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let item = selectedStartup {
                if item.blocked == nil {
                    Button(item.enabled ? "無効にする" : "有効にする") {
                        Task {
                            _ = await client.sendStartupAction(
                                id: item.id,
                                action: "toggle",
                                enabled: !item.enabled
                            )
                        }
                    }
                }
                Button("削除する", role: .destructive) {
                    confirmStartupDelete = item
                }
                Button("キャンセル", role: .cancel) {}
            }
        }
        .alert(
            "スタートアップ項目を削除",
            isPresented: Binding(
                get: { confirmStartupDelete != nil },
                set: { if !$0 { confirmStartupDelete = nil } }
            )
        ) {
            Button("キャンセル", role: .cancel) { confirmStartupDelete = nil }
            Button("削除する", role: .destructive) {
                if let target = confirmStartupDelete {
                    confirmStartupDelete = nil
                    Task {
                        _ = await client.sendStartupAction(id: target.id, action: "delete")
                    }
                }
            }
        } message: {
            if let target = confirmStartupDelete {
                Text("「\(target.name)」(\(target.location)) をスタートアップから削除しますか？この操作は元に戻せません。")
            }
        }
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(ArgusTheme.textMuted)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundColor(ArgusTheme.textPrimary)
        }
    }
}
