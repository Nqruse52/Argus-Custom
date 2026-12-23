import SwiftUI

struct ProcessGroup: Identifiable {
    let id: String
    let title: String
    let exeName: String
    let iconId: UInt32?
    let isApp: Bool
    let members: [ProcessRowData]
    let totalCpu: Double
    let totalMem: UInt64
    let totalGpu: Double
    let totalDisk: UInt64
    let totalNet: UInt64
}

struct ProcessesView: View {
    @ObservedObject var client: ArgusClient

    enum PageMode: String, CaseIterable, Identifiable {
        case processes = "プロセス"
        case launcher = "ランチャー"
        var id: String { rawValue }
    }

    enum SortKey: String, CaseIterable, Identifiable {
        case cpu = "CPU"
        case mem = "メモリ"
        case gpu = "GPU"
        case disk = "Disk"
        case net = "Net"
        case name = "名前"

        var id: String { rawValue }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @AppStorage("argus.proc.pageMode") private var pageMode: PageMode = .processes
    @State private var searchText = ""
    @State private var launcherSearchText = ""
    @AppStorage("argus.proc.sortKey") private var sortKey: SortKey = .cpu

    private var isWide: Bool { horizontalSizeClass == .regular }
    @State private var expandedGroups: Set<String> = []
    @State private var selectedProcess: ProcessRowData?
    @State private var pendingKillTitle: String = ""
    @State private var pendingKillMessage: String = ""
    @State private var pendingKillTargets: [(pid: UInt32, birthMs: Int64)] = []
    @State private var pendingKillAction: String = "kill"
    @State private var showKillConfirm = false
    @State private var pendingLaunchItem: LauncherItem?
    @State private var showLaunchConfirm = false
    @State private var showAllLauncherApps = false
    @State private var openedFolderId: String?
    @State private var newFolderTargetItem: LauncherItem?
    @State private var newFolderName = ""
    @State private var showNewFolderAlert = false
    @State private var renameFolderTargetId: String?
    @State private var renameFolderName = ""
    @State private var showRenameFolderAlert = false

    private var groupedSections: (apps: [ProcessGroup], background: [ProcessGroup]) {
        let list = client.snapshot?.processes ?? []
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = trimmed.isEmpty
            ? list
            : list.filter {
                $0.name.lowercased().contains(trimmed)
                    || String($0.pid).contains(trimmed)
                    || ($0.description?.lowercased().contains(trimmed) ?? false)
            }

        var buckets: [String: [ProcessRowData]] = [:]
        for proc in filtered {
            let title = (proc.description?.isEmpty == false ? proc.description! : proc.name)
            let isApp = proc.appWindow == true
            let key = "\(isApp ? "app" : "bg")::\(title.lowercased())"
            buckets[key, default: []].append(proc)
        }

        // Merge background processes that share the same title+exe with an app group,
        // matching how Argus groups an app's helper processes under the main app.
        let appTitles = Set(
            buckets.keys
                .filter { $0.hasPrefix("app::") }
                .map { String($0.dropFirst(5)) }
        )
        for titleKey in appTitles {
            let bgKey = "bg::\(titleKey)"
            let appKey = "app::\(titleKey)"
            if let bgMembers = buckets.removeValue(forKey: bgKey) {
                buckets[appKey, default: []].append(contentsOf: bgMembers)
            }
        }

        var apps: [ProcessGroup] = []
        var background: [ProcessGroup] = []

        for (key, members) in buckets {
            let sortedMembers = sortMembers(members)
            guard let lead = sortedMembers.first else { continue }
            let isApp = key.hasPrefix("app::") || members.contains(where: { $0.appWindow == true })
            let title = (lead.description?.isEmpty == false ? lead.description! : lead.name)
            let iconId = members.compactMap(\.icon).first
            let totalCpu = members.reduce(0.0) { $0 + $1.cpu }
            let totalMem = members.reduce(UInt64(0)) { acc, p in
                acc + (p.privateWs > 0 ? p.privateWs : (p.workingSet ?? 0))
            }
            let totalGpu = members.reduce(0.0) { $0 + $1.gpu }
            let totalDisk = members.reduce(UInt64(0)) { $0 + ($1.diskRead ?? 0) + ($1.diskWrite ?? 0) }
            let totalNet = members.reduce(UInt64(0)) { $0 + ($1.netReceived ?? 0) + ($1.netSent ?? 0) }

            let group = ProcessGroup(
                id: key,
                title: title,
                exeName: lead.name,
                iconId: iconId,
                isApp: isApp,
                members: sortedMembers,
                totalCpu: totalCpu,
                totalMem: totalMem,
                totalGpu: totalGpu,
                totalDisk: totalDisk,
                totalNet: totalNet
            )
            if isApp {
                apps.append(group)
            } else {
                background.append(group)
            }
        }

        return (sortGroups(apps), sortGroups(background))
    }

    private func sortGroups(_ groups: [ProcessGroup]) -> [ProcessGroup] {
        groups.sorted { a, b in
            switch sortKey {
            case .cpu:
                if a.totalCpu != b.totalCpu { return a.totalCpu > b.totalCpu }
                return a.totalMem > b.totalMem
            case .mem:
                if a.totalMem != b.totalMem { return a.totalMem > b.totalMem }
                return a.totalCpu > b.totalCpu
            case .gpu:
                if a.totalGpu != b.totalGpu { return a.totalGpu > b.totalGpu }
                return a.totalMem > b.totalMem
            case .disk:
                if a.totalDisk != b.totalDisk { return a.totalDisk > b.totalDisk }
                return a.totalMem > b.totalMem
            case .net:
                if a.totalNet != b.totalNet { return a.totalNet > b.totalNet }
                return a.totalMem > b.totalMem
            case .name:
                return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            }
        }
    }

    private func sortMembers(_ members: [ProcessRowData]) -> [ProcessRowData] {
        members.sorted { a, b in
            let memA = a.privateWs > 0 ? a.privateWs : (a.workingSet ?? 0)
            let memB = b.privateWs > 0 ? b.privateWs : (b.workingSet ?? 0)
            switch sortKey {
            case .cpu: return a.cpu > b.cpu
            case .mem: return memA > memB
            case .gpu: return a.gpu > b.gpu
            case .disk: return ((a.diskRead ?? 0) + (a.diskWrite ?? 0)) > ((b.diskRead ?? 0) + (b.diskWrite ?? 0))
            case .net: return ((a.netReceived ?? 0) + (a.netSent ?? 0)) > ((b.netReceived ?? 0) + (b.netSent ?? 0))
            case .name: return a.pid < b.pid
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if pageMode == .processes {
                    processesBody
                } else {
                    launcherBody
                }
            }
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Mode", selection: $pageMode) {
                        ForEach(PageMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
                if pageMode == .launcher {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            Task { await client.fetchLauncher() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundColor(.white)
                        }
                    }
                }
            }
            .sheet(
                item: Binding(
                    get: { isWide ? nil : selectedProcess },
                    set: { selectedProcess = $0 }
                )
            ) { proc in
                ProcessDetailSheet(client: client, process: proc)
            }
            .alert(pendingKillTitle, isPresented: $showKillConfirm) {
                Button("キャンセル", role: .cancel) {}
                Button("実行", role: .destructive) {
                    let targets = pendingKillTargets
                    let action = pendingKillAction
                    Task {
                        if targets.count == 1, let only = targets.first {
                            _ = await client.sendProcessAction(
                                pid: only.pid,
                                birthMs: only.birthMs,
                                action: action
                            )
                        } else {
                            await client.sendBatchProcessAction(targets: targets, action: action)
                        }
                    }
                }
            } message: {
                Text(pendingKillMessage)
            }
            .alert("アプリを起動", isPresented: $showLaunchConfirm) {
                Button("キャンセル", role: .cancel) {}
                Button("起動する") {
                    if let item = pendingLaunchItem {
                        Task {
                            await client.launchApp(id: item.id, name: item.name)
                        }
                    }
                }
            } message: {
                Text("PC上で「\(pendingLaunchItem?.name ?? "")」を起動しますか？")
            }
            .alert("新しいフォルダを作成", isPresented: $showNewFolderAlert) {
                TextField("フォルダ名 (例: ゲーム)", text: $newFolderName)
                Button("キャンセル", role: .cancel) {}
                Button("作成") {
                    if let item = newFolderTargetItem {
                        client.createFolder(name: newFolderName, initialItemId: item.id)
                    }
                }
            } message: {
                Text("「\(newFolderTargetItem?.name ?? "")」を入れるフォルダ名を入力してください")
            }
            .alert("フォルダ名を変更", isPresented: $showRenameFolderAlert) {
                TextField("フォルダ名", text: $renameFolderName)
                Button("キャンセル", role: .cancel) {}
                Button("変更") {
                    if let fid = renameFolderTargetId {
                        client.renameFolder(folderId: fid, name: renameFolderName)
                    }
                }
            } message: {
                Text("新しいフォルダ名を入力してください")
            }
            .sheet(
                isPresented: Binding(
                    get: { openedFolderId != nil },
                    set: { if !$0 { openedFolderId = nil } }
                )
            ) {
                if let fid = openedFolderId,
                   let folder = client.launcherFolders.first(where: { $0.id == fid }) {
                    LauncherFolderSheet(
                        client: client,
                        folder: folder,
                        onLaunch: { item in
                            openedFolderId = nil
                            pendingLaunchItem = item
                            showLaunchConfirm = true
                        }
                    )
                }
            }
            .task(id: pageMode) {
                if pageMode == .launcher && client.launcherItems.isEmpty && client.isConfigured {
                    await client.fetchLauncher()
                }
            }
        }
    }

    private var processesBody: some View {
        let sections = groupedSections
        let listPane = VStack(spacing: 0) {
            headerControls

            List {
                if !sections.apps.isEmpty {
                    Section {
                        ForEach(sections.apps) { group in
                            groupRows(group)
                        }
                    } header: {
                        sectionHeader("アプリ", count: sections.apps.count)
                    }
                }

                if !sections.background.isEmpty {
                    Section {
                        ForEach(sections.background) { group in
                            groupRows(group)
                        }
                    } header: {
                        sectionHeader("バックグラウンド プロセス", count: sections.background.count)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }

        return Group {
            if isWide {
                HStack(spacing: 0) {
                    listPane
                        .frame(maxWidth: 460)
                    Divider()
                        .background(ArgusTheme.border)
                    if let proc = selectedProcess {
                        ProcessDetailSheet(client: client, process: proc, embedded: true)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "sidebar.right")
                                .font(.title2)
                                .foregroundColor(ArgusTheme.textMuted)
                            Text("左のリストからプロセスを選択すると詳細・操作が表示されます")
                                .font(.caption)
                                .foregroundColor(ArgusTheme.textMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ArgusTheme.bgPrimary)
                    }
                }
            } else {
                listPane
            }
        }
    }

    private var launcherBody: some View {
        let trimmed = launcherSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isSearching = !trimmed.isEmpty
        let itemMap = Dictionary(uniqueKeysWithValues: client.launcherItems.map { ($0.id, $0) })
        let folderItemIds = Set(client.launcherFolders.flatMap(\.itemIds))
        let pinnedSoloItems = client.pinnedLauncherIds
            .filter { !folderItemIds.contains($0) }
            .compactMap { itemMap[$0] }

        let filteredItems = isSearching
            ? client.launcherItems.filter {
                $0.name.lowercased().contains(trimmed)
                    || $0.category.lowercased().contains(trimmed)
            }
            : client.launcherItems

        let groupedByCategory = Dictionary(grouping: filteredItems, by: \.category)
        let sortedCategories = groupedByCategory.keys.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }

        let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: isWide ? 8 : 4)

        return VStack(spacing: 0) {
            TextField("アプリを検索 (Windows 検索)", text: $launcherSearchText)
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(ArgusTheme.bgElevated)
                .cornerRadius(8)
                .foregroundColor(ArgusTheme.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(ArgusTheme.bgSecondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !isSearching && !showAllLauncherApps {
                        HStack {
                            Text("ピン留め済み")
                                .font(.caption.bold())
                                .foregroundColor(ArgusTheme.textSecondary)
                            Spacer()
                            Button {
                                showAllLauncherApps = true
                            } label: {
                                HStack(spacing: 3) {
                                    Text("すべて")
                                    Image(systemName: "chevron.right")
                                }
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(ArgusTheme.bgElevated)
                                .foregroundColor(ArgusTheme.textPrimary)
                                .cornerRadius(6)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)

                        if client.launcherFolders.isEmpty && pinnedSoloItems.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.title2)
                                    .foregroundColor(ArgusTheme.textMuted)
                                Text("ピン留めされたアプリはまだありません")
                                    .font(.caption)
                                    .foregroundColor(ArgusTheme.textSecondary)
                                Button {
                                    showAllLauncherApps = true
                                } label: {
                                    Text("すべてのアプリから選ぶ")
                                        .font(.caption.bold())
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(ArgusTheme.accent)
                                        .foregroundColor(ArgusTheme.accentText)
                                        .cornerRadius(8)
                                }
                                .buttonStyle(.plain)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                            .background(ArgusTheme.cardBg)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
                            .cornerRadius(12)
                            .padding(.horizontal, 14)
                        } else {
                            LazyVGrid(columns: gridColumns, spacing: 14) {
                                ForEach(client.launcherFolders) { folder in
                                    launcherFolderTile(folder)
                                }
                                ForEach(pinnedSoloItems) { item in
                                    launcherAppTile(item, isPinned: true)
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                    } else {
                        HStack {
                            Text(isSearching ? "検索結果 (\(filteredItems.count))" : "すべてのアプリ (\(filteredItems.count))")
                                .font(.caption.bold())
                                .foregroundColor(ArgusTheme.textSecondary)
                            Spacer()
                            if !isSearching {
                                Button {
                                    showAllLauncherApps = false
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "chevron.left")
                                        Text("ピン留め")
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(ArgusTheme.bgElevated)
                                    .foregroundColor(ArgusTheme.textPrimary)
                                    .cornerRadius(6)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)

                        let pinnedSet = Set(client.pinnedLauncherIds)
                        ForEach(sortedCategories, id: \.self) { category in
                            let catItems = groupedByCategory[category] ?? []
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "folder")
                                        .font(.caption2)
                                        .foregroundColor(ArgusTheme.textMuted)
                                    Text(category)
                                        .font(.caption.bold())
                                        .foregroundColor(ArgusTheme.textSecondary)
                                    Text("\(catItems.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(ArgusTheme.textMuted)
                                }
                                .padding(.horizontal, 14)

                                LazyVGrid(columns: gridColumns, spacing: 12) {
                                    ForEach(catItems) { item in
                                        launcherAppTile(item, isPinned: pinnedSet.contains(item.id))
                                    }
                                }
                                .padding(.horizontal, 14)
                            }
                        }
                    }
                }
                .padding(.vertical, 10)
            }
        }
    }

    private func launcherAppTile(_ item: LauncherItem, isPinned: Bool) -> some View {
        Button {
            pendingLaunchItem = item
            showLaunchConfirm = true
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(ArgusTheme.cardBg)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
                        .frame(width: 54, height: 54)
                        .overlay(
                            LauncherIconView(client: client, itemId: item.id, size: 34)
                        )
                    if isPinned && showAllLauncherApps {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundColor(.white)
                            .padding(3)
                            .background(ArgusTheme.bgElevated)
                            .clipShape(Circle())
                            .offset(x: 3, y: -3)
                    }
                }
                Text(item.name)
                    .font(.system(size: 11))
                    .foregroundColor(ArgusTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(height: 28, alignment: .top)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                pendingLaunchItem = item
                showLaunchConfirm = true
            } label: {
                Label("起動する", systemImage: "play.fill")
            }
            Button {
                client.togglePin(id: item.id)
            } label: {
                Label(isPinned ? "ピン留め解除" : "ピン留め", systemImage: isPinned ? "pin.slash" : "pin")
            }
            Divider()
            Button {
                newFolderTargetItem = item
                newFolderName = item.category == "アプリ" ? "" : item.category
                showNewFolderAlert = true
            } label: {
                Label("新しいフォルダにまとめる", systemImage: "folder.badge.plus")
            }
            if !client.launcherFolders.isEmpty {
                Menu {
                    ForEach(client.launcherFolders) { folder in
                        Button(folder.name) {
                            client.addToFolder(folderId: folder.id, itemId: item.id)
                        }
                    }
                } label: {
                    Label("既存フォルダに追加", systemImage: "folder")
                }
            }
        }
    }

    private func launcherFolderTile(_ folder: LauncherFolder) -> some View {
        let previewIds = Array(folder.itemIds.prefix(4))
        return Button {
            openedFolderId = folder.id
        } label: {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(ArgusTheme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
                    .frame(width: 54, height: 54)
                    .overlay(
                        LazyVGrid(
                            columns: [GridItem(.fixed(18), spacing: 4), GridItem(.fixed(18), spacing: 4)],
                            spacing: 4
                        ) {
                            ForEach(previewIds, id: \.self) { id in
                                LauncherIconView(client: client, itemId: id, size: 18)
                            }
                        }
                    )
                Text(folder.name)
                    .font(.system(size: 11))
                    .foregroundColor(ArgusTheme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(height: 28, alignment: .top)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                openedFolderId = folder.id
            } label: {
                Label("フォルダを開く", systemImage: "folder")
            }
            Button {
                renameFolderTargetId = folder.id
                renameFolderName = folder.name
                showRenameFolderAlert = true
            } label: {
                Label("名前を変更", systemImage: "pencil")
            }
            Button(role: .destructive) {
                client.deleteFolder(folderId: folder.id)
            } label: {
                Label("フォルダを削除", systemImage: "trash")
            }
        }
    }

    private var headerControls: some View {
        VStack(spacing: 8) {
            TextField("アプリ名 / exe名 / PID で検索", text: $searchText)
                .textFieldStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(ArgusTheme.bgElevated)
                .cornerRadius(8)
                .foregroundColor(ArgusTheme.textPrimary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(SortKey.allCases) { key in
                        Button {
                            sortKey = key
                        } label: {
                            Text(key.rawValue)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(sortKey == key ? ArgusTheme.accent : ArgusTheme.bgElevated)
                                .foregroundColor(sortKey == key ? ArgusTheme.accentText : ArgusTheme.textSecondary)
                                .cornerRadius(14)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(ArgusTheme.bgSecondary)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption.bold())
                .foregroundColor(ArgusTheme.textSecondary)
            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(ArgusTheme.bgElevated)
                .foregroundColor(ArgusTheme.textMuted)
                .cornerRadius(8)
        }
    }

    @ViewBuilder
    private func groupRows(_ group: ProcessGroup) -> some View {
        let isExpanded = expandedGroups.contains(group.id)
        let hasMultiple = group.members.count > 1

        Button {
            if hasMultiple {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if isExpanded {
                        expandedGroups.remove(group.id)
                    } else {
                        expandedGroups.insert(group.id)
                    }
                }
            } else if let only = group.members.first {
                selectedProcess = only
            }
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if hasMultiple {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.bold())
                        .foregroundColor(ArgusTheme.textMuted)
                        .frame(width: 12)
                }

                ProcessIconView(client: client, iconId: group.iconId, size: 24)

                VStack(alignment: .leading, spacing: 2) {
                    // 上段: 表示名 + プロセス数バッジ + exe名
                    HStack(spacing: 6) {
                        Text(group.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(ArgusTheme.textPrimary)
                            .lineLimit(1)

                        if hasMultiple {
                            Text("\(group.members.count)")
                                .font(.caption2.bold().monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(ArgusTheme.bgElevated)
                                .foregroundColor(ArgusTheme.textSecondary)
                                .cornerRadius(4)
                        }

                        if group.title.lowercased() != group.exeName.lowercased() {
                            Text(group.exeName)
                                .font(.caption2)
                                .foregroundColor(ArgusTheme.textMuted)
                                .lineLimit(1)
                        }
                    }

                    // 下段: CPU / RAM / GPU / Disk / Net（レイアウト固定のため0でも常に表示）
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 12) {
                            metricChip(
                                label: "CPU",
                                value: ArgusFormat.percent(group.totalCpu),
                                highlight: group.totalCpu > 20,
                                active: group.totalCpu > 0.05
                            )
                            metricChip(
                                label: "RAM",
                                value: ArgusFormat.bytes(group.totalMem),
                                highlight: sortKey == .mem,
                                active: group.totalMem > 0
                            )
                            metricChip(
                                label: "GPU",
                                value: ArgusFormat.percent(group.totalGpu),
                                highlight: sortKey == .gpu,
                                active: group.totalGpu > 0.05
                            )
                        }
                        HStack(spacing: 12) {
                            metricChip(
                                label: "Disk",
                                value: ArgusFormat.speed(group.totalDisk),
                                highlight: sortKey == .disk,
                                active: group.totalDisk > 0
                            )
                            metricChip(
                                label: "Net",
                                value: ArgusFormat.speed(group.totalNet),
                                highlight: sortKey == .net,
                                active: group.totalNet > 0
                            )
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 1)
        }
        .listRowInsets(EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12))
        .listRowBackground(ArgusTheme.cardBg)
        .contextMenu {
            if hasMultiple {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if isExpanded {
                            expandedGroups.remove(group.id)
                        } else {
                            expandedGroups.insert(group.id)
                        }
                    }
                } label: {
                    Label(isExpanded ? "折りたたむ" : "展開する", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                }

                if let lead = group.members.first {
                    Button {
                        selectedProcess = lead
                    } label: {
                        Label("代表プロセスの詳細", systemImage: "info.circle")
                    }
                }

                Divider()

                Button(role: .destructive) {
                    pendingKillTitle = "タスクの終了"
                    pendingKillMessage = "「\(group.title)」の \(group.members.count) 個のプロセスをすべて終了しますか？"
                    pendingKillTargets = group.members.map { ($0.pid, $0.createTime ?? 0) }
                    pendingKillAction = "kill"
                    showKillConfirm = true
                } label: {
                    Label("すべてのタスクを終了 (\(group.members.count)個)", systemImage: "xmark.circle")
                }

                Button(role: .destructive) {
                    pendingKillTitle = "すべて強制終了"
                    pendingKillMessage = "「\(group.title)」の \(group.members.count) 個のプロセスをすべて強制終了しますか？"
                    pendingKillTargets = group.members.map { ($0.pid, $0.createTime ?? 0) }
                    pendingKillAction = "force_kill"
                    showKillConfirm = true
                } label: {
                    Label("すべて強制終了 (\(group.members.count)個)", systemImage: "bolt.slash.circle")
                }
            } else if let only = group.members.first {
                singleProcessMenu(only)
            }
        }

        if hasMultiple && isExpanded {
            ForEach(group.members) { member in
                Button {
                    selectedProcess = member
                } label: {
                    let mem = member.privateWs > 0 ? member.privateWs : (member.workingSet ?? 0)
                    HStack(spacing: 10) {
                        Spacer().frame(width: 22)
                        ProcessIconView(client: client, iconId: member.icon, size: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(member.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(ArgusTheme.textSecondary)
                                    .lineLimit(1)
                                Text("PID \(member.pid)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(ArgusTheme.textMuted)
                                if member.efficiency == true {
                                    Text("省電力")
                                        .font(.system(size: 9, weight: .semibold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(ArgusTheme.bgElevated)
                                        .foregroundColor(ArgusTheme.statusOk)
                                        .cornerRadius(3)
                                }
                            }
                            if let subText = subprocessSummary(member) {
                                Text(subText)
                                    .font(.caption2)
                                    .foregroundColor(ArgusTheme.textMuted)
                                    .lineLimit(1)
                            }
                            HStack(spacing: 10) {
                                Text("CPU \(ArgusFormat.percent(member.cpu))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(ArgusTheme.textMuted)
                                Text("RAM \(ArgusFormat.bytes(mem))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(ArgusTheme.textMuted)
                                Text("GPU \(ArgusFormat.percent(member.gpu))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(ArgusTheme.textMuted)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundColor(ArgusTheme.textMuted)
                    }
                    .padding(.vertical, 2)
                }
                .listRowBackground(ArgusTheme.bgSecondary)
                .contextMenu {
                    singleProcessMenu(member)
                }
            }
        }
    }

    @ViewBuilder
    private func singleProcessMenu(_ proc: ProcessRowData) -> some View {
        Button {
            selectedProcess = proc
        } label: {
            Label("詳細を表示", systemImage: "info.circle")
        }

        if proc.suspended == true {
            Button {
                Task {
                    _ = await client.sendProcessAction(pid: proc.pid, birthMs: proc.createTime ?? 0, action: "resume")
                }
            } label: {
                Label("プロセスを再開", systemImage: "play.circle")
            }
        } else {
            Button {
                Task {
                    _ = await client.sendProcessAction(pid: proc.pid, birthMs: proc.createTime ?? 0, action: "suspend")
                }
            } label: {
                Label("プロセスを一時停止", systemImage: "pause.circle")
            }
        }

        Divider()

        Button(role: .destructive) {
            pendingKillTitle = "タスクの終了"
            pendingKillMessage = "\(proc.name) (PID \(proc.pid)) を終了しますか？"
            pendingKillTargets = [(proc.pid, proc.createTime ?? 0)]
            pendingKillAction = "kill"
            showKillConfirm = true
        } label: {
            Label("タスクを終了", systemImage: "xmark.circle")
        }

        Button(role: .destructive) {
            pendingKillTitle = "強制終了"
            pendingKillMessage = "\(proc.name) (PID \(proc.pid)) を強制終了しますか？"
            pendingKillTargets = [(proc.pid, proc.createTime ?? 0)]
            pendingKillAction = "force_kill"
            showKillConfirm = true
        } label: {
            Label("強制終了", systemImage: "bolt.slash.circle")
        }
    }

    private func subprocessSummary(_ proc: ProcessRowData) -> String? {
        if let units = proc.subprocess?.workUnits, !units.isEmpty {
            return units.map(\.title).joined(separator: " • ")
        }
        if let role = proc.subprocess?.role, role != "unknown" {
            return "Role: \(role)"
        }
        if let win = client.snapshot?.windows?.first(where: { $0.pid == proc.pid && !$0.title.isEmpty }) {
            return win.title
        }
        return nil
    }

    private func metricChip(label: String, value: String, highlight: Bool, active: Bool) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption2)
                .foregroundColor(ArgusTheme.textMuted)
            Text(value)
                .font(.caption2.bold().monospacedDigit())
                .foregroundColor(
                    highlight
                        ? ArgusTheme.textPrimary
                        : (active ? ArgusTheme.textSecondary : ArgusTheme.textMuted)
                )
        }
    }
}

struct ProcessIconView: View {
    @ObservedObject var client: ArgusClient
    let iconId: UInt32?
    var size: CGFloat = 28

    var body: some View {
        Group {
            if let iconId, let img = client.iconImages[iconId] {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(ArgusTheme.bgElevated)
                    .overlay(
                        Image(systemName: "app.fill")
                            .font(.system(size: size * 0.45))
                            .foregroundColor(ArgusTheme.textMuted)
                    )
            }
        }
        .frame(width: size, height: size)
        .cornerRadius(6)
        .onAppear {
            client.loadIconIfNeeded(iconId)
        }
        .onChange(of: iconId) { newId in
            client.loadIconIfNeeded(newId)
        }
    }
}

struct LauncherIconView: View {
    @ObservedObject var client: ArgusClient
    let itemId: String
    var size: CGFloat = 28

    var body: some View {
        Group {
            if let img = client.launcherIcons[itemId] {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(ArgusTheme.bgElevated)
                    .overlay(
                        Image(systemName: "app.dashed")
                            .font(.system(size: size * 0.45))
                            .foregroundColor(ArgusTheme.textMuted)
                    )
            }
        }
        .frame(width: size, height: size)
        .cornerRadius(6)
        .onAppear {
            client.loadLauncherIconIfNeeded(itemId)
        }
    }
}

struct ProcessDetailSheet: View {
    @ObservedObject var client: ArgusClient
    let process: ProcessRowData
    var embedded: Bool = false
    @Environment(\.dismiss) private var dismiss

    @State private var confirmAction: (title: String, action: String, value: String?)?
    @State private var showConfirm = false
    @State private var showInspector = false

    var body: some View {
        Group {
            if embedded {
                detailList
            } else {
                NavigationStack {
                    detailList
                        .navigationTitle(process.description ?? process.name)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("閉じる") { dismiss() }
                            }
                        }
                }
            }
        }
        .alert(confirmAction?.title ?? "確認", isPresented: $showConfirm) {
            Button("キャンセル", role: .cancel) {}
            Button("実行", role: .destructive) {
                guard let act = confirmAction else { return }
                Task {
                    let ok = await client.sendProcessAction(
                        pid: process.pid,
                        birthMs: process.createTime ?? 0,
                        action: act.action,
                        value: act.value
                    )
                    if !embedded && ok && (act.action == "kill" || act.action == "force_kill" || act.action == "kill_tree") {
                        dismiss()
                    }
                }
            }
        }
        .sheet(isPresented: $showInspector) {
            ProcessInspectSheet(
                client: client,
                pid: process.pid,
                birthMs: process.createTime ?? 0,
                title: process.description ?? process.name
            )
        }
    }

    private var detailList: some View {
        let matchedWindows = client.snapshot?.windows?.filter { $0.pid == process.pid && !$0.title.isEmpty } ?? []
        return List {
                Section("基本情報") {
                    row("名前", process.name)
                    row("PID / PPID", "\(process.pid) / \(process.ppid ?? 0)")
                    if let desc = process.description, !desc.isEmpty {
                        row("説明", desc)
                    }
                    if let company = process.company, !company.isEmpty {
                        row("発行元", company)
                    }
                    if let ver = process.version, !ver.isEmpty {
                        row("バージョン", ver)
                    }
                    if let path = process.path, !path.isEmpty {
                        row("パス", path)
                    }
                    if let sub = process.subprocess {
                        if let role = sub.role {
                            row("サブプロセス種別", role)
                        }
                        if let units = sub.workUnits, !units.isEmpty {
                            row("タスク / タブ", units.map(\.title).joined(separator: "\n"))
                        }
                    }
                    if !matchedWindows.isEmpty {
                        row("ウィンドウ", matchedWindows.map(\.title).joined(separator: "\n"))
                    }
                    let states = [
                        process.efficiency == true ? "効率モード" : nil,
                        process.suspended == true ? "一時停止" : nil,
                        process.frozen == true ? "凍結" : nil,
                    ].compactMap { $0 }
                    if !states.isEmpty {
                        row("状態", states.joined(separator: " • "))
                    }
                }
                .listRowBackground(ArgusTheme.cardBg)

                Section("リソース使用量") {
                    let mem = process.privateWs > 0 ? process.privateWs : (process.workingSet ?? 0)
                    row("CPU", ArgusFormat.percent(process.cpu))
                    row("メモリ (Private WS)", ArgusFormat.bytes(mem))
                    if let commit = process.commit {
                        row("コミットサイズ", ArgusFormat.bytes(commit))
                    }
                    row("GPU", ArgusFormat.percent(process.gpu))
                    if let engine = process.gpuEngine {
                        row("GPU エンジン", engine)
                    }
                    if let vram = process.gpuDedicated, vram > 0 {
                        row("専用 VRAM", ArgusFormat.bytes(vram))
                    }
                    row("スレッド / ハンドル", "\(process.threads ?? 0) / \(process.handles ?? 0)")
                    row("Disk 読込 / 書込", "\(ArgusFormat.speed(process.diskRead ?? 0)) / \(ArgusFormat.speed(process.diskWrite ?? 0))")
                    row("I/O 読込 / 書込", "\(ArgusFormat.speed(process.ioRead ?? 0)) / \(ArgusFormat.speed(process.ioWrite ?? 0))")
                    row("Net 受信 / 送信", "\(ArgusFormat.speed(process.netReceived ?? 0)) / \(ArgusFormat.speed(process.netSent ?? 0))")
                }
                .listRowBackground(ArgusTheme.cardBg)

                Section("検査・状態") {
                    Button {
                        showInspector = true
                    } label: {
                        Label("プロセス検査 (ハンドル / ファイル / DLL / スレッド)", systemImage: "magnifyingglass")
                            .foregroundColor(ArgusTheme.textPrimary)
                    }
                    if let io = process.ioPriority { row("現在の I/O 優先度", io) }
                    if let mp = process.memoryPriority { row("現在のメモリ優先度", mp) }
                    if let cs = process.cpuSets { row("現在の CPU セット", cs) }
                }
                .listRowBackground(ArgusTheme.cardBg)

                Section("操作") {
                    actionButton("プロセスを終了", role: .destructive) {
                        confirmAction = ("\(process.name) (PID \(process.pid)) を終了しますか？", "kill", nil)
                        showConfirm = true
                    }
                    actionButton("強制終了", role: .destructive) {
                        confirmAction = ("\(process.name) を強制終了しますか？", "force_kill", nil)
                        showConfirm = true
                    }
                    actionButton("プロセスツリーを終了", role: .destructive) {
                        confirmAction = ("\(process.name) と子プロセスをすべて終了しますか？", "kill_tree", nil)
                        showConfirm = true
                    }
                    if process.suspended == true {
                        actionButton("プロセスを再開", role: nil) {
                            confirmAction = ("\(process.name) を再開しますか？", "resume", nil)
                            showConfirm = true
                        }
                    } else {
                        actionButton("プロセスを一時停止", role: nil) {
                            confirmAction = ("\(process.name) を一時停止しますか？", "suspend", nil)
                            showConfirm = true
                        }
                    }
                    let ecoNext = !(process.efficiency ?? false)
                    actionButton(ecoNext ? "効率モードをオンにする" : "効率モードをオフにする", role: nil) {
                        confirmAction = ("\(process.name) の効率モードを\(ecoNext ? "オン" : "オフ")にしますか？", "efficiency", ecoNext ? "true" : "false")
                        showConfirm = true
                    }
                }
                .listRowBackground(ArgusTheme.cardBg)

                Section("優先度変更") {
                    ForEach([("高 (High)", "high"), ("通常以上", "aboveNormal"), ("通常 (Normal)", "normal"), ("通常以下", "belowNormal"), ("低 (Idle)", "idle")], id: \.1) { item in
                        Button(item.0) {
                            confirmAction = ("優先度を「\(item.0)」に変更しますか？", "priority", item.1)
                            showConfirm = true
                        }
                        .foregroundColor(ArgusTheme.textPrimary)
                    }
                }
                .listRowBackground(ArgusTheme.cardBg)

                Section("I/O ・メモリ優先度・CPU セット") {
                    ForEach([("I/O: 通常", "normal"), ("I/O: 低", "low"), ("I/O: 非常に低い", "veryLow")], id: \.1) { item in
                        Button(item.0) {
                            confirmAction = ("I/O 優先度を「\(item.0)」に変更しますか？", "io_priority", item.1)
                            showConfirm = true
                        }
                        .foregroundColor(ArgusTheme.textPrimary)
                    }
                    ForEach([("メモリ: 通常", "normal"), ("メモリ: 通常以下", "belowNormal"), ("メモリ: 中", "medium"), ("メモリ: 低", "low"), ("メモリ: 非常に低い", "veryLow")], id: \.1) { item in
                        Button(item.0) {
                            confirmAction = ("メモリ優先度を「\(item.0)」に変更しますか？", "memory_priority", item.1)
                            showConfirm = true
                        }
                        .foregroundColor(ArgusTheme.textPrimary)
                    }
                    if process.cpuSets != nil {
                        ForEach([("CPU セット: すべて", "all"), ("CPU セット: Pコア優先", "performance"), ("CPU セット: Eコア優先", "efficient")], id: \.1) { item in
                            Button(item.0) {
                                confirmAction = ("「\(item.0)」を設定しますか？", "cpu_sets", item.1)
                                showConfirm = true
                            }
                            .foregroundColor(ArgusTheme.textPrimary)
                        }
                    }
                }
                .listRowBackground(ArgusTheme.cardBg)
            }
            .scrollContentBackground(.hidden)
            .background(ArgusTheme.bgPrimary)
        }

    private func row(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundColor(ArgusTheme.textMuted)
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundColor(ArgusTheme.textPrimary)
                .textSelection(.enabled)
        }
    }

    private func actionButton(_ title: String, role: ButtonRole?, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(title)
                .foregroundColor(role == .destructive ? ArgusTheme.statusDanger : ArgusTheme.textPrimary)
        }
    }
}

struct LauncherFolderSheet: View {
    @ObservedObject var client: ArgusClient
    let folder: LauncherFolder
    let onLaunch: (LauncherItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let itemMap = Dictionary(uniqueKeysWithValues: client.launcherItems.map { ($0.id, $0) })
        let items = folder.itemIds.compactMap { itemMap[$0] }
        let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

        return NavigationStack {
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 14) {
                    ForEach(items) { item in
                        Button {
                            onLaunch(item)
                        } label: {
                            VStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(ArgusTheme.cardBg)
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
                                    .frame(width: 54, height: 54)
                                    .overlay(
                                        LauncherIconView(client: client, itemId: item.id, size: 34)
                                    )
                                Text(item.name)
                                    .font(.system(size: 11))
                                    .foregroundColor(ArgusTheme.textPrimary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .frame(height: 28, alignment: .top)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                onLaunch(item)
                            } label: {
                                Label("起動する", systemImage: "play.fill")
                            }
                            Button(role: .destructive) {
                                client.removeFromFolder(folderId: folder.id, itemId: item.id)
                                if folder.itemIds.count <= 1 {
                                    dismiss()
                                }
                            } label: {
                                Label("フォルダから外す", systemImage: "folder.badge.minus")
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationTitle(folder.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct ProcessInspectSheet: View {
    @ObservedObject var client: ArgusClient
    let pid: UInt32
    let birthMs: Int64
    let title: String
    @Environment(\.dismiss) private var dismiss

    enum InspectKind: String, CaseIterable, Identifiable {
        case handles = "ハンドル"
        case files = "ファイル"
        case modules = "DLL"
        case threads = "スレッド"

        var id: String { rawValue }
        var apiKey: String {
            switch self {
            case .handles: return "handles"
            case .files: return "files"
            case .modules: return "modules"
            case .threads: return "threads"
            }
        }
    }

    @State private var selectedKind: InspectKind = .handles
    @State private var searchText = ""
    @State private var report: ProcessInspectReport?
    @State private var isLoading = false

    private var filteredEntries: [ProcessInspectEntry] {
        let entries = report?.entries ?? []
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return entries }
        return entries.filter { e in
            (e.name?.lowercased().contains(q) ?? false)
                || (e.path?.lowercased().contains(q) ?? false)
                || (e.objectType?.lowercased().contains(q) ?? false)
                || (e.tid.map(String.init)?.contains(q) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    Picker("Kind", selection: $selectedKind) {
                        ForEach(InspectKind.allCases) { k in
                            Text(k.rawValue).tag(k)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("名前 / パス / TID で絞り込み", text: $searchText)
                        .textFieldStyle(.plain)
                        .padding(8)
                        .background(ArgusTheme.bgElevated)
                        .cornerRadius(8)
                        .foregroundColor(ArgusTheme.textPrimary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(ArgusTheme.bgSecondary)

                if isLoading {
                    ProgressView("検査データを取得中...")
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredEntries.isEmpty {
                    Text("項目が見つかりませんでした")
                        .font(.caption)
                        .foregroundColor(ArgusTheme.textMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(filteredEntries) { item in
                        entryRow(item)
                            .listRowBackground(ArgusTheme.cardBg)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationTitle("検査: \(title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .task(id: selectedKind) {
                await load()
            }
        }
        .preferredColorScheme(.dark)
    }

    private func load() async {
        isLoading = true
        report = await client.inspectProcess(pid: pid, birthMs: birthMs, kind: selectedKind.apiKey)
        isLoading = false
    }

    @ViewBuilder
    private func entryRow(_ item: ProcessInspectEntry) -> some View {
        switch item.kind {
        case "handle":
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(item.objectType ?? "Handle")
                        .font(.caption.bold())
                        .foregroundColor(ArgusTheme.textPrimary)
                    Spacer()
                    if let v = item.value {
                        Text(String(format: "0x%llX", v))
                            .font(.caption2.monospaced())
                            .foregroundColor(ArgusTheme.textMuted)
                    }
                }
                if let name = item.name, !name.isEmpty {
                    Text(name)
                        .font(.caption2)
                        .foregroundColor(ArgusTheme.textSecondary)
                }
            }
        case "file":
            VStack(alignment: .leading, spacing: 2) {
                Text(item.path ?? "(unknown)")
                    .font(.caption)
                    .foregroundColor(ArgusTheme.textPrimary)
                if let v = item.value {
                    Text(String(format: "Handle 0x%llX", v))
                        .font(.caption2.monospaced())
                        .foregroundColor(ArgusTheme.textMuted)
                }
            }
        case "module":
            VStack(alignment: .leading, spacing: 2) {
                Text(item.path ?? "(module)")
                    .font(.caption)
                    .foregroundColor(ArgusTheme.textPrimary)
                HStack {
                    if let b = item.base {
                        Text(String(format: "0x%llX", b))
                            .font(.caption2.monospaced())
                            .foregroundColor(ArgusTheme.textMuted)
                    }
                    if let sz = item.size {
                        Text("• \(ArgusFormat.bytes(UInt64(sz)))")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(ArgusTheme.textMuted)
                    }
                }
            }
        case "thread":
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("TID \(item.tid ?? 0)")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundColor(ArgusTheme.textPrimary)
                    Spacer()
                    Text("優先度 \(item.priority ?? 0) • CPU \(item.cpuMs ?? 0) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(ArgusTheme.textSecondary)
                }
                Text("State \(item.state ?? 0) • Wait \(item.waitReason ?? 0) • Switches \(item.switches ?? 0)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(ArgusTheme.textMuted)
            }
        default:
            Text(item.kind)
                .font(.caption)
                .foregroundColor(ArgusTheme.textPrimary)
        }
    }
}
