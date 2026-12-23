import Foundation
import UIKit

@MainActor
final class ArgusClient: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case error(String)

        var label: String {
            switch self {
            case .disconnected: return "未接続"
            case .connecting: return "接続中..."
            case .connected: return "接続済み"
            case .error(let msg): return "エラー: \(msg)"
            }
        }
    }

    @Published var host: String {
        didSet { UserDefaults.standard.set(host, forKey: "argus.host") }
    }
    @Published var port: String {
        didSet { UserDefaults.standard.set(port, forKey: "argus.port") }
    }
    @Published var token: String {
        didSet { UserDefaults.standard.set(token, forKey: "argus.token") }
    }
    @Published var autoConnect: Bool {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "argus.autoConnect") }
    }
    @Published var keepScreenAwake: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenAwake, forKey: "argus.keepScreenAwake")
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        }
    }

    @Published var connectionState: ConnectionState = .disconnected
    @Published var snapshot: SnapshotData?
    @Published var history: [HistoryPoint] = []
    @Published var connections: [ConnectionItem] = []
    @Published var services: [ServiceItem] = []
    @Published var startupItems: [StartupItem] = []
    @Published var volumes: [VolumeItem] = []
    @Published var lastActionMessage: String?
    @Published var iconImages: [UInt32: UIImage] = [:]

    // Per-core / per-engine / per-device short ring buffers (max 60 points)
    @Published var coreHistory: [[Double]] = []
    @Published var gpuEngineHistory: [String: [[Double]]] = [:]
    @Published var diskHistory: [String: [Double]] = [:]
    @Published var nicHistory: [String: [Double]] = [:]

    // Launcher
    @Published var launcherItems: [LauncherItem] = []
    @Published var launcherIcons: [String: UIImage] = [:]
    @Published var pinnedLauncherIds: [String] {
        didSet { UserDefaults.standard.set(pinnedLauncherIds, forKey: "argus.pinnedLauncherIds") }
    }
    @Published var launcherFolders: [LauncherFolder] {
        didSet {
            if let data = try? JSONEncoder().encode(launcherFolders) {
                UserDefaults.standard.set(data, forKey: "argus.launcherFolders")
            }
        }
    }

    // Profiles & Tailscale
    @Published var profiles: [ServerProfile] {
        didSet {
            if let data = try? JSONEncoder().encode(profiles) {
                UserDefaults.standard.set(data, forKey: "argus.profiles")
            }
        }
    }
    @Published var activeProfileId: String? {
        didSet { UserDefaults.standard.set(activeProfileId, forKey: "argus.activeProfileId") }
    }
    @Published var tailscaleProfiles: [TailscaleProfile] = []
    @Published var tailscaleCurrentIp: String?
    @Published var isSwitchingTailscale: Bool = false

    private var inFlightIcons: Set<UInt32> = []
    private var inFlightLauncherIcons: Set<String> = []
    private var lastSnapshotSeq: UInt64 = 0
    private let maxDeviceHistory = 60

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var shouldReconnect = false
    private let maxHistoryPoints = 300
    private let session: URLSession

    init() {
        self.host = UserDefaults.standard.string(forKey: "argus.host") ?? ""
        self.port = UserDefaults.standard.string(forKey: "argus.port") ?? "19420"
        self.token = UserDefaults.standard.string(forKey: "argus.token") ?? ""
        self.pinnedLauncherIds = UserDefaults.standard.stringArray(forKey: "argus.pinnedLauncherIds") ?? []
        if let folderData = UserDefaults.standard.data(forKey: "argus.launcherFolders"),
           let decoded = try? JSONDecoder().decode([LauncherFolder].self, from: folderData) {
            self.launcherFolders = decoded
        } else {
            self.launcherFolders = []
        }
        if UserDefaults.standard.object(forKey: "argus.autoConnect") == nil {
            self.autoConnect = true
        } else {
            self.autoConnect = UserDefaults.standard.bool(forKey: "argus.autoConnect")
        }
        self.keepScreenAwake = UserDefaults.standard.bool(forKey: "argus.keepScreenAwake")

        if let profData = UserDefaults.standard.data(forKey: "argus.profiles"),
           let decoded = try? JSONDecoder().decode([ServerProfile].self, from: profData) {
            self.profiles = decoded
        } else {
            self.profiles = []
        }
        self.activeProfileId = UserDefaults.standard.string(forKey: "argus.activeProfileId")

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        UIApplication.shared.isIdleTimerDisabled = self.keepScreenAwake

        if self.profiles.isEmpty && !self.host.isEmpty && !self.token.isEmpty {
            let initial = ServerProfile(
                id: UUID().uuidString,
                name: self.host,
                host: self.host,
                port: self.port,
                token: self.token
            )
            self.profiles = [initial]
            self.activeProfileId = initial.id
        }

        if autoConnect && !host.isEmpty && !token.isEmpty {
            connect()
        }
    }

    var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func baseURLString() -> String? {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 19420
        guard !cleanHost.isEmpty else { return nil }
        return "http://\(cleanHost):\(cleanPort)"
    }

    func applyPairing(jsonString: String) -> Bool {
        guard let data = jsonString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(PairingPayload.self, from: data) else {
            return false
        }
        self.host = payload.host
        self.port = String(payload.port)
        self.token = payload.token
        upsertProfile(name: payload.name ?? payload.host, host: payload.host, port: String(payload.port), token: payload.token)
        if let lan = payload.lanHost, !lan.isEmpty, lan != payload.host {
            upsertProfile(name: "自宅LAN (\(lan))", host: lan, port: String(payload.port), token: payload.token, activate: false)
        }
        connect()
        return true
    }

    func upsertProfile(name: String, host: String, port: String, token: String, activate: Bool = true) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanToken.isEmpty else { return }

        if let idx = profiles.firstIndex(where: { $0.host == cleanHost && $0.port == cleanPort }) {
            profiles[idx].token = cleanToken
            if !name.isEmpty {
                profiles[idx].name = name
            }
            if activate {
                activeProfileId = profiles[idx].id
            }
        } else {
            let newProfile = ServerProfile(
                id: UUID().uuidString,
                name: name.isEmpty ? cleanHost : name,
                host: cleanHost,
                port: cleanPort,
                token: cleanToken
            )
            profiles.append(newProfile)
            if activate {
                activeProfileId = newProfile.id
            }
        }
    }

    func saveCurrentAsProfile(name: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        upsertProfile(
            name: cleanName.isEmpty ? host : cleanName,
            host: host,
            port: port,
            token: token,
            activate: true
        )
    }

    func selectProfile(_ profile: ServerProfile) {
        self.activeProfileId = profile.id
        self.host = profile.host
        self.port = profile.port
        self.token = profile.token
        connect()
    }

    func deleteProfile(id: String) {
        profiles.removeAll { $0.id == id }
        if activeProfileId == id {
            activeProfileId = profiles.first?.id
        }
    }

    func handleScenePhaseActive() {
        guard autoConnect, isConfigured else { return }
        if connectionState != .connected && connectionState != .connecting {
            connect()
        }
    }

    func connect() {
        disconnect(manual: false)
        guard isConfigured, let base = baseURLString() else {
            connectionState = .error("ホストとトークンを設定してください")
            return
        }
        shouldReconnect = true
        connectionState = .connecting
        iconImages.removeAll()
        inFlightIcons.removeAll()
        lastSnapshotSeq = 0

        Task {
            await fetchHistory()
            await fetchVolumes()
            await fetchTailscaleProfiles()
            startWebSocket(baseHTTP: base)
        }
    }

    func disconnect(manual: Bool = true) {
        if manual {
            shouldReconnect = false
        }
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        if manual {
            connectionState = .disconnected
        }
    }

    private func startWebSocket(baseHTTP: String) {
        let wsBase = baseHTTP.replacingOccurrences(of: "http://", with: "ws://")
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(wsBase)/ws/stream?token=\(cleanToken)") else {
            connectionState = .error("URLが不正です")
            return
        }

        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 8 * 1024 * 1024
        self.wsTask = task
        task.resume()

        receiveTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    await MainActor.run {
                        self.connectionState = .connected
                        self.handleWSMessage(message)
                    }
                } catch {
                    await MainActor.run {
                        if !Task.isCancelled {
                            self.connectionState = .error("切断 (\(error.localizedDescription))")
                            self.scheduleReconnect()
                        }
                    }
                    break
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard shouldReconnect else { return }
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled, self.shouldReconnect else { return }
            await MainActor.run {
                if let base = self.baseURLString() {
                    self.connectionState = .connecting
                    self.startWebSocket(baseHTTP: base)
                }
            }
        }
    }

    private func handleWSMessage(_ message: URLSessionWebSocketTask.Message) {
        let data: Data?
        switch message {
        case .string(let text):
            data = text.data(using: .utf8)
        case .data(let raw):
            data = raw
        @unknown default:
            data = nil
        }
        guard let data,
              let envelope = try? JSONDecoder().decode(StreamEnvelope.self, from: data) else {
            return
        }
        if let snap = envelope.snapshot {
            if snap.seq < lastSnapshotSeq {
                iconImages.removeAll()
                inFlightIcons.removeAll()
            }
            lastSnapshotSeq = snap.seq
            self.snapshot = snap
            appendDeviceHistories(snap)
        }
        if let pt = envelope.point {
            if self.history.last?.timestamp != pt.timestamp {
                self.history.append(pt)
                if self.history.count > maxHistoryPoints {
                    self.history.removeFirst(self.history.count - maxHistoryPoints)
                }
            }
        }
    }

    private func makeRequest(path: String, method: String = "GET", body: Data? = nil) -> URLRequest? {
        guard let base = baseURLString(),
              let url = URL(string: "\(base)\(path)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func testHealth() async -> Result<String, Error> {
        guard let base = baseURLString(),
              let url = URL(string: "\(base)/api/health") else {
            return .failure(URLError(.badURL))
        }
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failure(URLError(.badServerResponse))
            }
            let text = String(data: data, encoding: .utf8) ?? "OK"
            return .success(text)
        } catch {
            return .failure(error)
        }
    }

    func fetchHistory() async {
        guard let req = makeRequest(path: "/api/history") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            let points = try JSONDecoder().decode([HistoryPoint].self, from: data)
            self.history = points
        } catch {}
    }

    func fetchConnections() async {
        guard let req = makeRequest(path: "/api/connections") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            self.connections = try JSONDecoder().decode([ConnectionItem].self, from: data)
        } catch {}
    }

    func fetchServices() async {
        guard let req = makeRequest(path: "/api/services") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            self.services = try JSONDecoder().decode([ServiceItem].self, from: data)
        } catch {}
    }

    func fetchVolumes() async {
        guard let req = makeRequest(path: "/api/volumes") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            self.volumes = try JSONDecoder().decode([VolumeItem].self, from: data)
        } catch {}
    }

    func sendProcessAction(pid: UInt32, birthMs: Int64, action: String, value: String? = nil) async -> Bool {
        var payload: [String: Any] = [
            "pid": pid,
            "birthMs": birthMs,
            "action": action,
        ]
        if let value {
            payload["value"] = value
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/process/action", method: "POST", body: body) else {
            return false
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            if http.statusCode == 200 {
                self.lastActionMessage = "プロセス操作 (\(action)) を実行しました"
                return true
            } else {
                let err = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                self.lastActionMessage = "失敗: \(err)"
                return false
            }
        } catch {
            self.lastActionMessage = "通信エラー: \(error.localizedDescription)"
            return false
        }
    }

    func inspectProcess(pid: UInt32, birthMs: Int64, kind: String) async -> ProcessInspectReport? {
        guard let req = makeRequest(path: "/api/process/inspect?pid=\(pid)&createTime=\(birthMs)&kind=\(kind)&limit=800") else {
            return nil
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(ProcessInspectReport.self, from: data)
        } catch {
            return nil
        }
    }

    func closeConnection(_ conn: ConnectionItem) async -> Bool {
        let payload: [String: Any] = [
            "localAddress": conn.localAddress,
            "localPort": Int(conn.localPort),
            "remoteAddress": conn.remoteAddress ?? "",
            "remotePort": Int(conn.remotePort ?? 0),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/connection/close", method: "POST", body: body) else {
            return false
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            if http.statusCode == 200 {
                self.lastActionMessage = "接続を切断しました"
                await fetchConnections()
                return true
            } else {
                let err = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                self.lastActionMessage = "切断失敗: \(err)"
                return false
            }
        } catch {
            self.lastActionMessage = "通信エラー: \(error.localizedDescription)"
            return false
        }
    }

    func fetchDiskDetails(index: UInt32) async -> DiskDetailsResponse? {
        guard let req = makeRequest(path: "/api/disk/details?index=\(index)") else {
            return nil
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(DiskDetailsResponse.self, from: data)
        } catch {
            return nil
        }
    }

    func fetchStartupItems() async {
        guard let req = makeRequest(path: "/api/startup") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            self.startupItems = try JSONDecoder().decode([StartupItem].self, from: data)
        } catch {}
    }

    func sendStartupAction(id: String, action: String, enabled: Bool? = nil) async -> Bool {
        var payload: [String: Any] = [
            "id": id,
            "action": action,
        ]
        if let enabled {
            payload["enabled"] = enabled
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/startup/action", method: "POST", body: body) else {
            return false
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            if http.statusCode == 200 {
                self.lastActionMessage = action == "delete" ? "スタートアップ項目を削除しました" : "スタートアップ設定を変更しました"
                await fetchStartupItems()
                return true
            } else {
                let err = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                self.lastActionMessage = "失敗: \(err)"
                return false
            }
        } catch {
            self.lastActionMessage = "通信エラー: \(error.localizedDescription)"
            return false
        }
    }

    func fetchHistoryRange() async -> HistoryRangeResponse? {
        guard let req = makeRequest(path: "/api/history/range") else { return nil }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(HistoryRangeResponse.self, from: data)
        } catch {
            return nil
        }
    }

    func fetchLongHistory(from: Int64, to: Int64, keys: [String]) async -> HistorySeriesResponse? {
        let joined = keys.joined(separator: ",")
        let bucket = max((to - from) / 90, 1000)
        guard let req = makeRequest(path: "/api/history/points?from=\(from)&to=\(to)&bucket=\(bucket)&keys=\(joined)") else {
            return nil
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(HistorySeriesResponse.self, from: data)
        } catch {
            return nil
        }
    }

    func fetchHistoryTable(from: Int64, to: Int64, trend: String = "cpu") async -> HistoryTableResponse? {
        guard let req = makeRequest(path: "/api/history/table?from=\(from)&to=\(to)&trend=\(trend)") else {
            return nil
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(HistoryTableResponse.self, from: data)
        } catch {
            return nil
        }
    }

    func sendServiceAction(name: String, action: String) async -> Bool {
        let payload: [String: Any] = [
            "name": name,
            "action": action,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/service/action", method: "POST", body: body) else {
            return false
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            if http.statusCode == 200 {
                self.lastActionMessage = "サービス \(name): \(action) 完了"
                await fetchServices()
                return true
            } else {
                let err = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                self.lastActionMessage = "失敗: \(err)"
                return false
            }
        } catch {
            self.lastActionMessage = "通信エラー: \(error.localizedDescription)"
            return false
        }
    }

    func sendBatchProcessAction(targets: [(pid: UInt32, birthMs: Int64)], action: String) async {
        guard !targets.isEmpty else { return }
        var succeeded = 0
        var failed = 0
        for target in targets {
            let ok = await sendProcessActionSilent(pid: target.pid, birthMs: target.birthMs, action: action)
            if ok {
                succeeded += 1
            } else {
                failed += 1
            }
        }
        if failed == 0 {
            self.lastActionMessage = "\(succeeded) 個のプロセスに「\(action)」を実行しました"
        } else {
            self.lastActionMessage = "成功: \(succeeded) 個 / 失敗: \(failed) 個 (\(action))"
        }
    }

    private func sendProcessActionSilent(pid: UInt32, birthMs: Int64, action: String) async -> Bool {
        let payload: [String: Any] = [
            "pid": pid,
            "birthMs": birthMs,
            "action": action,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/process/action", method: "POST", body: body) else {
            return false
        }
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    func loadIconIfNeeded(_ iconId: UInt32?) {
        guard let iconId,
              iconImages[iconId] == nil,
              !inFlightIcons.contains(iconId),
              var req = makeRequest(path: "/api/icon/\(iconId)") else {
            return
        }
        req.cachePolicy = .reloadIgnoringLocalCacheData
        inFlightIcons.insert(iconId)
        Task {
            defer { inFlightIcons.remove(iconId) }
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse,
                      http.statusCode == 200,
                      let img = UIImage(data: data) else {
                    return
                }
                if self.iconImages.count > 256 {
                    self.iconImages.removeAll(keepingCapacity: true)
                }
                self.iconImages[iconId] = img
            } catch {}
        }
    }

    private func appendDeviceHistories(_ snap: SnapshotData) {
        if let cores = snap.system.cores {
            if coreHistory.count != cores.count {
                coreHistory = Array(repeating: [], count: cores.count)
            }
            for (idx, val) in cores.enumerated() {
                coreHistory[idx].append(val ?? 0.0)
                if coreHistory[idx].count > maxDeviceHistory {
                    coreHistory[idx].removeFirst(coreHistory[idx].count - maxDeviceHistory)
                }
            }
        }

        if let gpus = snap.hardware.gpus {
            for gpu in gpus {
                let engines = gpu.engines ?? []
                var arr = gpuEngineHistory[gpu.id] ?? Array(repeating: [], count: engines.count)
                if arr.count != engines.count {
                    arr = Array(repeating: [], count: engines.count)
                }
                for (idx, val) in engines.enumerated() {
                    arr[idx].append(val)
                    if arr[idx].count > maxDeviceHistory {
                        arr[idx].removeFirst(arr[idx].count - maxDeviceHistory)
                    }
                }
                gpuEngineHistory[gpu.id] = arr
            }
        }

        if let disks = snap.hardware.disks {
            for disk in disks {
                let mbps = Double((disk.read ?? 0) + (disk.write ?? 0)) / (1024.0 * 1024.0)
                var arr = diskHistory[disk.id] ?? []
                arr.append(mbps)
                if arr.count > maxDeviceHistory {
                    arr.removeFirst(arr.count - maxDeviceHistory)
                }
                diskHistory[disk.id] = arr
            }
        }

        if let nics = snap.hardware.nics {
            for nic in nics {
                let kbps = Double(nic.rx + nic.tx) / 1024.0
                var arr = nicHistory[nic.id] ?? []
                arr.append(kbps)
                if arr.count > maxDeviceHistory {
                    arr.removeFirst(arr.count - maxDeviceHistory)
                }
                nicHistory[nic.id] = arr
            }
        }
    }

    func fetchLauncher() async {
        guard let req = makeRequest(path: "/api/launcher") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            self.launcherItems = try JSONDecoder().decode([LauncherItem].self, from: data)
        } catch {}
    }

    func loadLauncherIconIfNeeded(_ id: String) {
        guard launcherIcons[id] == nil,
              !inFlightLauncherIcons.contains(id),
              let req = makeRequest(path: "/api/launcher/icon/\(id)") else {
            return
        }
        inFlightLauncherIcons.insert(id)
        Task {
            defer { inFlightLauncherIcons.remove(id) }
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse,
                      http.statusCode == 200,
                      let img = UIImage(data: data) else {
                    return
                }
                if self.launcherIcons.count > 256 {
                    self.launcherIcons.removeAll(keepingCapacity: true)
                }
                self.launcherIcons[id] = img
            } catch {}
        }
    }

    func togglePin(id: String) {
        if let idx = pinnedLauncherIds.firstIndex(of: id) {
            pinnedLauncherIds.remove(at: idx)
        } else {
            pinnedLauncherIds.append(id)
        }
    }

    func createFolder(name: String, initialItemId: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let folder = LauncherFolder(
            id: UUID().uuidString,
            name: trimmed,
            itemIds: [initialItemId]
        )
        launcherFolders.append(folder)
        if !pinnedLauncherIds.contains(initialItemId) {
            pinnedLauncherIds.append(initialItemId)
        }
    }

    func addToFolder(folderId: String, itemId: String) {
        guard let idx = launcherFolders.firstIndex(where: { $0.id == folderId }) else { return }
        if !launcherFolders[idx].itemIds.contains(itemId) {
            launcherFolders[idx].itemIds.append(itemId)
        }
    }

    func removeFromFolder(folderId: String, itemId: String) {
        guard let idx = launcherFolders.firstIndex(where: { $0.id == folderId }) else { return }
        launcherFolders[idx].itemIds.removeAll { $0 == itemId }
        if launcherFolders[idx].itemIds.isEmpty {
            launcherFolders.remove(at: idx)
        }
    }

    func deleteFolder(folderId: String) {
        launcherFolders.removeAll { $0.id == folderId }
    }

    func renameFolder(folderId: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = launcherFolders.firstIndex(where: { $0.id == folderId }) else { return }
        launcherFolders[idx].name = trimmed
    }

    func launchApp(id: String, name: String) async {
        let payload: [String: Any] = ["id": id]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/launcher/launch", method: "POST", body: body) else {
            return
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 200 {
                self.lastActionMessage = "「\(name)」を起動しました"
            } else {
                let err = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                self.lastActionMessage = "起動失敗: \(err)"
            }
        } catch {
            self.lastActionMessage = "通信エラー: \(error.localizedDescription)"
        }
    }

    func fetchTailscaleProfiles() async {
        guard let req = makeRequest(path: "/api/tailscale/profiles") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            let decoded = try JSONDecoder().decode(TailscaleProfilesResponse.self, from: data)
            self.tailscaleProfiles = decoded.profiles
            self.tailscaleCurrentIp = decoded.currentIp
        } catch {}
    }

    func switchTailscaleProfile(_ profile: TailscaleProfile) async {
        guard !isSwitchingTailscale else { return }
        let payload: [String: Any] = ["id": profile.id]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = makeRequest(path: "/api/tailscale/switch", method: "POST", body: body) else {
            return
        }
        isSwitchingTailscale = true
        defer { isSwitchingTailscale = false }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 200 {
                let label = profile.tailnet.isEmpty ? profile.id : profile.tailnet
                self.lastActionMessage = "PCのTailscaleを「\(label)」へ切り替えました。別のTailnetへ移動した場合は、iPhone側のTailscaleも同じアカウントに切り替えてから再接続してください。"
            } else {
                let err = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                self.lastActionMessage = "Tailscale切替失敗: \(err)"
            }
        } catch {
            self.lastActionMessage = "通信エラー: \(error.localizedDescription)"
        }
    }
}
