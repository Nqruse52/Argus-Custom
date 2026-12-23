import Charts
import SwiftUI

struct PerformanceView: View {
    @ObservedObject var client: ArgusClient

    enum MetricTab: String, CaseIterable, Identifiable {
        case cpu = "CPU"
        case memory = "RAM"
        case gpu = "GPU"
        case disk = "Disk"
        case network = "Net"

        var id: String { rawValue }
    }

    enum CpuViewMode: String, CaseIterable, Identifiable {
        case overview = "概要"
        case allCores = "全コア"
        var id: String { rawValue }
    }

    enum GpuViewMode: String, CaseIterable, Identifiable {
        case overview = "概要"
        case allEngines = "全エンジン"
        var id: String { rawValue }
    }

    enum ChartSourceMode: String, CaseIterable, Identifiable {
        case live = "ライブ"
        case saved = "保存履歴"
        var id: String { rawValue }
    }

    enum HistoryWindow: String, CaseIterable, Identifiable {
        case m15 = "15分"
        case h1 = "1時間"
        case h6 = "6時間"
        case h24 = "24時間"

        var id: String { rawValue }
        var durationMs: Int64 {
            switch self {
            case .m15: return 15 * 60 * 1000
            case .h1: return 60 * 60 * 1000
            case .h6: return 6 * 60 * 60 * 1000
            case .h24: return 24 * 60 * 60 * 1000
            }
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @AppStorage("argus.perf.metric") private var selectedMetric: MetricTab = .cpu
    @AppStorage("argus.perf.cpuMode") private var cpuViewMode: CpuViewMode = .overview
    @AppStorage("argus.perf.gpuMode") private var gpuViewMode: GpuViewMode = .overview
    @State private var chartSource: ChartSourceMode = .live
    @State private var historyWindow: HistoryWindow = .h1
    @State private var longRange: HistoryRangeResponse?
    @State private var longSeries: HistorySeriesResponse?
    @State private var longTable: HistoryTableResponse?
    @State private var isLoadingLongHistory = false

    @State private var selectedDiskIndex: UInt32?
    @State private var selectedDiskTitle: String = ""
    @State private var diskDetailsData: DiskDetailsResponse?
    @State private var isLoadingDiskDetails = false

    private var isWide: Bool { horizontalSizeClass == .regular }

    var body: some View {
        NavigationStack {
            Group {
                if let snap = client.snapshot {
                    if isWide {
                        HStack(alignment: .top, spacing: 14) {
                            ScrollView {
                                wideSidebar(snap)
                                    .padding(.vertical, 12)
                                    .padding(.leading, 14)
                            }
                            .frame(width: 280)

                            ScrollView {
                                VStack(spacing: 14) {
                                    chartCard
                                    detailSection(snap)
                                }
                                .padding(.vertical, 12)
                                .padding(.trailing, 14)
                            }
                        }
                    } else {
                        ScrollView {
                            VStack(spacing: 14) {
                                summaryStrip(snap)
                                chartCard
                                detailSection(snap)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }
                } else {
                    ScrollView {
                        emptyStateView
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                    }
                }
            }
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationTitle("パフォーマンス")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(
                isPresented: Binding(
                    get: { selectedDiskIndex != nil },
                    set: { if !$0 { selectedDiskIndex = nil; diskDetailsData = nil } }
                )
            ) {
                DiskDetailsSheet(
                    title: selectedDiskTitle,
                    isLoading: isLoadingDiskDetails,
                    details: diskDetailsData,
                    onRefresh: {
                        if let idx = selectedDiskIndex {
                            Task { await loadDiskDetails(idx) }
                        }
                    }
                )
            }
        }
    }

    private func wideSidebar(_ snap: SnapshotData) -> some View {
        let memPct = snap.system.memTotal > 0
            ? Double(snap.system.memUsed) / Double(snap.system.memTotal) * 100.0
            : 0.0
        let gpuUtil = snap.hardware.gpus?.map(\.util).max() ?? 0.0
        let cpuTemp = snap.hardware.cpuSensors?.packageCelsius
        let gpuTemp = snap.hardware.gpus?.compactMap(\.temperature).first
        let diskR = snap.hardware.disks?.reduce(UInt64(0)) { $0 + ($1.read ?? 0) } ?? 0
        let diskW = snap.hardware.disks?.reduce(UInt64(0)) { $0 + ($1.write ?? 0) } ?? 0
        let netR = snap.hardware.nics?.reduce(UInt64(0)) { $0 + $1.rx } ?? 0
        let netT = snap.hardware.nics?.reduce(UInt64(0)) { $0 + $1.tx } ?? 0

        return VStack(spacing: 10) {
            selectableTile(
                metric: .cpu,
                title: "CPU",
                value: ArgusFormat.percent(snap.system.cpu),
                sub: [
                    snap.hardware.cpuMhz.map { "\($0) MHz" },
                    cpuTemp.map { String(format: "%.0f°C", $0) },
                ].compactMap { $0 }.joined(separator: " • ")
            )
            selectableTile(
                metric: .memory,
                title: "メモリ",
                value: ArgusFormat.percent(memPct),
                sub: "\(ArgusFormat.bytes(snap.system.memUsed)) / \(ArgusFormat.bytes(snap.system.memTotal))"
            )
            selectableTile(
                metric: .gpu,
                title: "GPU",
                value: ArgusFormat.percent(gpuUtil),
                sub: [
                    gpuTemp.map { String(format: "%.0f°C", $0) },
                    gpuPowerValue(snap.hardware.gpus?.first).map { String(format: "%.0fW", $0) },
                ].compactMap { $0 }.joined(separator: " • ")
            )
            selectableTile(
                metric: .disk,
                title: "ディスク",
                value: ArgusFormat.speed(diskR + diskW),
                sub: "R \(ArgusFormat.speed(diskR)) • W \(ArgusFormat.speed(diskW))"
            )
            selectableTile(
                metric: .network,
                title: "ネットワーク",
                value: ArgusFormat.speed(netR),
                sub: "送信 \(ArgusFormat.speed(netT))"
            )
            if let npus = snap.hardware.npus, !npus.isEmpty {
                let util = npus.compactMap(\.util).max() ?? 0
                statTile(
                    title: "NPU",
                    value: ArgusFormat.percent(util),
                    sub: npus.first?.name ?? "NPU"
                )
            }
            if let bats = snap.hardware.batteries, let bat = bats.first {
                statTile(
                    title: "バッテリー",
                    value: String(format: "%.0f%%", bat.percent),
                    sub: bat.pluggedIn ? "電源接続 (\(bat.state))" : bat.state
                )
            }
        }
    }

    private func selectableTile(metric: MetricTab, title: String, value: String, sub: String) -> some View {
        let selected = selectedMetric == metric
        return Button {
            selectedMetric = metric
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption)
                    .foregroundColor(selected ? ArgusTheme.textPrimary : ArgusTheme.textMuted)
                Text(value)
                    .font(.title3.bold().monospacedDigit())
                    .foregroundColor(ArgusTheme.textPrimary)
                Text(sub.isEmpty ? "—" : sub)
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(ArgusTheme.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(selected ? ArgusTheme.bgElevated : ArgusTheme.cardBg)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected ? Color.white.opacity(0.6) : ArgusTheme.border, lineWidth: selected ? 1.5 : 1)
            )
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 38))
                .foregroundColor(ArgusTheme.textMuted)
            Text(client.isConfigured ? "PCからのデータ待機中..." : "設定タブからPCとペアリングしてください")
                .font(.subheadline)
                .foregroundColor(ArgusTheme.textSecondary)
            Text(client.connectionState.label)
                .font(.caption)
                .foregroundColor(ArgusTheme.textMuted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
        .background(ArgusTheme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
        .cornerRadius(12)
    }

    private func summaryStrip(_ snap: SnapshotData) -> some View {
        let memPct = snap.system.memTotal > 0
            ? Double(snap.system.memUsed) / Double(snap.system.memTotal) * 100.0
            : 0.0
        let gpuUtil = snap.hardware.gpus?.map(\.util).max() ?? 0.0
        let cpuTemp = snap.hardware.cpuSensors?.packageCelsius
        let gpuTemp = snap.hardware.gpus?.compactMap(\.temperature).first

        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            statTile(
                title: "CPU",
                value: ArgusFormat.percent(snap.system.cpu),
                sub: [
                    snap.hardware.cpuMhz.map { "\($0) MHz" },
                    cpuTemp.map { String(format: "%.0f°C", $0) },
                ].compactMap { $0 }.joined(separator: " • ")
            )
            statTile(
                title: "メモリ",
                value: ArgusFormat.percent(memPct),
                sub: "\(ArgusFormat.bytes(snap.system.memUsed)) / \(ArgusFormat.bytes(snap.system.memTotal))"
            )
            statTile(
                title: "GPU",
                value: ArgusFormat.percent(gpuUtil),
                sub: [
                    gpuTemp.map { String(format: "%.0f°C", $0) },
                    gpuPowerValue(snap.hardware.gpus?.first).map { String(format: "%.0fW", $0) },
                ].compactMap { $0 }.joined(separator: " • ")
            )
            statTile(
                title: "ネットワーク",
                value: ArgusFormat.speed(snap.hardware.nics?.reduce(0) { $0 + $1.rx } ?? 0),
                sub: "送信 \(ArgusFormat.speed(snap.hardware.nics?.reduce(0) { $0 + $1.tx } ?? 0))"
            )
        }
    }

    private func statTile(title: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(ArgusTheme.textMuted)
            Text(value)
                .font(.title3.bold().monospacedDigit())
                .foregroundColor(ArgusTheme.textPrimary)
            Text(sub.isEmpty ? "—" : sub)
                .font(.caption2.monospacedDigit())
                .foregroundColor(ArgusTheme.textSecondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(ArgusTheme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(ArgusTheme.border, lineWidth: 1))
        .cornerRadius(10)
    }

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker("Metric", selection: $selectedMetric) {
                    ForEach(MetricTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Source", selection: $chartSource) {
                    ForEach(ChartSourceMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 132)
            }

            if chartSource == .live {
                let points = Array(client.history.suffix(90))
                if points.count >= 2 {
                    Chart {
                        ForEach(Array(points.enumerated()), id: \.offset) { idx, pt in
                            let val = metricValue(pt, for: selectedMetric)
                            AreaMark(
                                x: .value("T", idx),
                                y: .value("V", val)
                            )
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.28), Color.white.opacity(0.02)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            LineMark(
                                x: .value("T", idx),
                                y: .value("V", val)
                            )
                            .foregroundStyle(Color.white)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartYScale(domain: yDomain(for: points, metric: selectedMetric))
                    .chartYAxis {
                        AxisMarks(position: .leading) { val in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                .foregroundStyle(Color.white.opacity(0.08))
                            AxisValueLabel {
                                if let d = val.as(Double.self) {
                                    Text(formatChartAxis(d, metric: selectedMetric))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(ArgusTheme.textMuted)
                                }
                            }
                        }
                    }
                    .frame(height: 165)
                } else {
                    Text("グラフデータを収集中...")
                        .font(.caption)
                        .foregroundColor(ArgusTheme.textMuted)
                        .frame(height: 165)
                        .frame(maxWidth: .infinity)
                }
            } else {
                longHistorySection
            }
        }
        .padding(12)
        .background(ArgusTheme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
        .cornerRadius(12)
        .onChange(of: chartSource) { mode in
            if mode == .saved {
                Task { await loadLongHistory() }
            }
        }
        .onChange(of: historyWindow) { _ in
            if chartSource == .saved {
                Task { await loadLongHistory() }
            }
        }
    }

    private var longHistorySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Range", selection: $historyWindow) {
                    ForEach(HistoryWindow.allCases) { w in
                        Text(w.rawValue).tag(w)
                    }
                }
                .pickerStyle(.segmented)

                Button {
                    Task { await loadLongHistory() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                        .foregroundColor(ArgusTheme.textSecondary)
                        .padding(6)
                        .background(ArgusTheme.bgElevated)
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
            }

            if isLoadingLongHistory {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else if let range = longRange, !range.available {
                Text("PC 側に保存された履歴データがありません")
                    .font(.caption)
                    .foregroundColor(ArgusTheme.textMuted)
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else if let series = longSeries, series.ts.count >= 2 {
                let values = extractLongValues(series, for: selectedMetric)
                let maxVal = (selectedMetric == .cpu || selectedMetric == .memory || selectedMetric == .gpu)
                    ? 100.0
                    : max((values.max() ?? 1.0) * 1.2, 1.0)

                Chart {
                    ForEach(Array(values.enumerated()), id: \.offset) { idx, val in
                        AreaMark(
                            x: .value("T", idx),
                            y: .value("V", val)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.white.opacity(0.28), Color.white.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        LineMark(
                            x: .value("T", idx),
                            y: .value("V", val)
                        )
                        .foregroundStyle(Color.white)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                }
                .chartXAxis(.hidden)
                .chartYScale(domain: 0...maxVal)
                .chartYAxis {
                    AxisMarks(position: .leading) { val in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Color.white.opacity(0.08))
                        AxisValueLabel {
                            if let d = val.as(Double.self) {
                                Text(formatChartAxis(d, metric: selectedMetric))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(ArgusTheme.textMuted)
                            }
                        }
                    }
                }
                .frame(height: 150)

                if let firstTs = series.ts.first, let lastTs = series.ts.last {
                    Text("\(formatTimestamp(firstTs)) 〜 \(formatTimestamp(lastTs)) (間隔: \(series.bucket / 1000)秒)")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(ArgusTheme.textMuted)
                }

                if let table = longTable, !table.processes.isEmpty {
                    Divider().background(ArgusTheme.border)
                    Text("期間内の負荷上位プロセス")
                        .font(.caption.bold())
                        .foregroundColor(ArgusTheme.textSecondary)
                    ForEach(table.processes.prefix(5)) { proc in
                        HStack {
                            Text(proc.name)
                                .font(.caption2)
                                .foregroundColor(ArgusTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text("CPU \(ArgusFormat.percent(proc.cpu)) • RAM \(ArgusFormat.bytes(proc.mem))")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(ArgusTheme.textMuted)
                        }
                    }
                }
            } else {
                Text("履歴データが見つかりませんでした")
                    .font(.caption)
                    .foregroundColor(ArgusTheme.textMuted)
                    .frame(maxWidth: .infinity, minHeight: 140)
            }
        }
    }

    private func loadLongHistory() async {
        isLoadingLongHistory = true
        defer { isLoadingLongHistory = false }
        let range = await client.fetchHistoryRange()
        self.longRange = range
        guard let range, range.available, let last = range.last else { return }
        let first = range.first ?? (last - historyWindow.durationMs)
        let from = max(first, last - historyWindow.durationMs)
        let keys = ["cpu", "memUsed", "memTotal", "gpu", "diskRead", "diskWrite", "netReceive", "netSend"]
        async let sReq = client.fetchLongHistory(from: from, to: last, keys: keys)
        async let tReq = client.fetchHistoryTable(from: from, to: last, trend: longTrendKey(for: selectedMetric))
        self.longSeries = await sReq
        self.longTable = await tReq
    }

    private func longTrendKey(for metric: MetricTab) -> String {
        switch metric {
        case .cpu: return "cpu"
        case .memory: return "mem"
        case .gpu: return "gpu"
        case .disk: return "disk"
        case .network: return "net"
        }
    }

    private func extractLongValues(_ series: HistorySeriesResponse, for metric: MetricTab) -> [Double] {
        let n = series.ts.count
        switch metric {
        case .cpu:
            return (0..<n).map { series.series["cpu"]?.mean[$0] ?? 0 }
        case .memory:
            let used = series.series["memUsed"]?.mean ?? []
            let total = series.series["memTotal"]?.mean ?? []
            return (0..<n).map { i in
                let u = i < used.count ? (used[i] ?? 0) : 0
                let t = i < total.count ? (total[i] ?? 0) : 0
                return t > 0 ? (u / t * 100.0) : 0
            }
        case .gpu:
            return (0..<n).map { series.series["gpu"]?.mean[$0] ?? 0 }
        case .disk:
            let r = series.series["diskRead"]?.mean ?? []
            let w = series.series["diskWrite"]?.mean ?? []
            return (0..<n).map { i in
                let rv = i < r.count ? (r[i] ?? 0) : 0
                let wv = i < w.count ? (w[i] ?? 0) : 0
                return (rv + wv) / (1024.0 * 1024.0)
            }
        case .network:
            let rx = series.series["netReceive"]?.mean ?? []
            let tx = series.series["netSend"]?.mean ?? []
            return (0..<n).map { i in
                let rxv = i < rx.count ? (rx[i] ?? 0) : 0
                let txv = i < tx.count ? (tx[i] ?? 0) : 0
                return (rxv + txv) / 1024.0
            }
        }
    }

    private func formatTimestamp(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        let fmt = DateFormatter()
        fmt.dateFormat = "MM/dd HH:mm"
        return fmt.string(from: date)
    }

    private func metricValue(_ pt: HistoryPoint, for metric: MetricTab) -> Double {
        switch metric {
        case .cpu: return pt.cpu
        case .memory: return pt.memUsedPct
        case .gpu: return pt.gpuUtil
        case .disk: return Double(pt.diskReadBps + pt.diskWriteBps) / (1024.0 * 1024.0)
        case .network: return Double(pt.netRxBps + pt.netTxBps) / 1024.0
        }
    }

    private func yDomain(for points: [HistoryPoint], metric: MetricTab) -> ClosedRange<Double> {
        switch metric {
        case .cpu, .memory, .gpu:
            return 0...100
        case .disk, .network:
            let maxVal = points.map { metricValue($0, for: metric) }.max() ?? 1.0
            return 0...max(maxVal * 1.2, 1.0)
        }
    }

    private func formatChartAxis(_ value: Double, metric: MetricTab) -> String {
        switch metric {
        case .cpu, .memory, .gpu:
            return "\(Int(value))%"
        case .disk:
            return String(format: "%.1fMB/s", value)
        case .network:
            return String(format: "%.0fKB/s", value)
        }
    }

    @ViewBuilder
    private func detailSection(_ snap: SnapshotData) -> some View {
        switch selectedMetric {
        case .cpu:
            cpuDetails(snap)
        case .memory:
            memoryDetails(snap)
        case .gpu:
            gpuDetails(snap)
        case .disk:
            diskDetails(snap)
        case .network:
            networkDetails(snap)
        }
    }

    private func cpuDetails(_ snap: SnapshotData) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sectionHeader(snap.hardware.cpu?.name ?? "CPU 詳細")
                    Spacer()
                    Picker("CPU Mode", selection: $cpuViewMode) {
                        ForEach(CpuViewMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 150)
                }

                if cpuViewMode == .overview {
                    infoRow("論理 / 物理コア", "\(snap.hardware.cpu?.logicalCores ?? snap.system.logicalCpus ?? 0) / \(snap.hardware.cpu?.physicalCores ?? 0)")
                    if let mhz = snap.hardware.cpuMhz {
                        infoRow("現在クロック", "\(mhz) MHz")
                    }
                    if let pkg = snap.hardware.cpuSensors?.packageCelsius {
                        infoRow("パッケージ温度", String(format: "%.1f °C", pkg))
                    }
                    if let watts = snap.hardware.cpuSensors?.packageWatts ?? snap.hardware.power?.package {
                        infoRow("パッケージ電力", String(format: "%.1f W", watts))
                    }
                    if let coresW = snap.hardware.power?.cores {
                        infoRow("コア電力", String(format: "%.1f W", coresW))
                    }
                    if let v = snap.hardware.cpuSensors?.coreVoltage ?? snap.hardware.cpuSensors?.coreVid {
                        infoRow(snap.hardware.cpuSensors?.coreVoltage != nil ? "コア電圧" : "コア VID", String(format: "%.3f V", v))
                    }
                    if let throttle = snap.hardware.cpuSensors?.thermalThrottling {
                        infoRow("サーマルスロットリング", throttle ? "発生中" : "なし")
                    }
                    if let limits = snap.hardware.cpuSensors?.limits?.filter({ $0.active || $0.occurred }), !limits.isEmpty {
                        let activeNames = limits.map { "\($0.reason)\($0.active ? " (中)" : " (履歴)")" }.joined(separator: ", ")
                        infoRow("制限要因", activeNames)
                    }
                    if let ccds = snap.hardware.cpuSensors?.ccdTemperatures, !ccds.isEmpty {
                        Divider().background(ArgusTheme.border)
                        ForEach(ccds) { ccd in
                            infoRow("CCD \(ccd.index) 温度", String(format: "%.1f °C", ccd.celsius))
                        }
                    }
                } else {
                    let cores = snap.system.cores ?? []
                    let coreMhz = snap.hardware.coreMhz ?? []
                    let coreTemps = snap.hardware.cpuSensors?.coreTemperatures ?? []
                    let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: isWide ? 4 : 2)
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(Array(cores.enumerated()), id: \.offset) { idx, val in
                            let series = idx < client.coreHistory.count ? client.coreHistory[idx] : []
                            let mhzText = idx < coreMhz.count && coreMhz[idx] > 0
                                ? String(format: "%.2f GHz", Double(coreMhz[idx]) / 1000.0)
                                : ""
                            let tempText = coreTemps.first(where: { Int($0.processor ?? 255) == idx })
                                .map { String(format: " %.0f°C", $0.celsius) } ?? ""
                            miniGraphTile(
                                title: "コア \(idx)",
                                subtitle: mhzText + tempText,
                                valueText: val.map { "\(Int($0.rounded()))%" } ?? "—",
                                series: series,
                                fixedMax: 100
                            )
                        }
                    }
                }
            }
            .cardContainer()

            if let sensors = snap.hardware.cpuSensors,
               (sensors.boardSensor != nil || !(sensors.boardFans ?? []).isEmpty || !(sensors.boardMetrics ?? []).isEmpty) {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader(sensors.boardSensor ?? "マザーボードセンサー")
                    if let fans = sensors.boardFans, !fans.isEmpty {
                        ForEach(fans) { fan in
                            infoRow("ファン #\(fan.channel + 1)", String(format: "%.0f RPM", fan.rpm))
                        }
                    }
                    if let metrics = sensors.boardMetrics, !metrics.isEmpty {
                        ForEach(metrics) { m in
                            infoRow(formatBoardMetricLabel(m.kind), formatBoardMetricValue(m.kind, m.value))
                        }
                    }
                }
                .cardContainer()
            }

            if let npus = snap.hardware.npus, !npus.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("NPU")
                    ForEach(npus) { npu in
                        infoRow(npu.name, npu.util.map { ArgusFormat.percent($0) } ?? "—")
                    }
                }
                .cardContainer()
            }

            if let bats = snap.hardware.batteries, !bats.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("バッテリー")
                    ForEach(bats) { bat in
                        infoRow(bat.info.name.isEmpty ? "Battery" : bat.info.name, String(format: "%.0f%% (%@)", bat.percent, bat.state))
                        if let rate = bat.rate {
                            infoRow("充放電電力", String(format: "%.1f W", Double(rate) / 1000.0))
                        }
                        if let full = bat.info.fullCapacity, let design = bat.info.designedCapacity, design > 0 {
                            let health = Double(full) / Double(design) * 100.0
                            infoRow("容量 / 設計比", "\(full) / \(design) mWh (\(String(format: "%.0f%%", health)))")
                        }
                        if let cycles = bat.info.cycleCount {
                            infoRow("充放電回数", "\(cycles)")
                        }
                    }
                }
                .cardContainer()
            }
        }
    }

    private func formatBoardMetricLabel(_ kind: String) -> String {
        switch kind {
        case "chipsetCelsius": return "チップセット温度"
        case "vrmCelsius": return "VRM 温度"
        case "motherboardCelsius": return "マザーボード温度"
        case "plus12Volts": return "+12V"
        case "plus5Volts": return "+5V"
        case "plus3v3Volts": return "+3.3V"
        case "avccVolts": return "AVCC"
        case "standby3v3Volts": return "+3.3VSB"
        case "batteryVolts": return "VBAT"
        default: return kind
        }
    }

    private func formatBoardMetricValue(_ kind: String, _ value: Double) -> String {
        if kind.hasSuffix("Celsius") {
            return String(format: "%.1f °C", value)
        }
        if kind.hasSuffix("Volts") {
            return String(format: "%.3f V", value)
        }
        return String(format: "%.2f", value)
    }

    private func memoryDetails(_ snap: SnapshotData) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                sectionHeader("メモリ詳細")
                infoRow("使用中", ArgusFormat.bytes(snap.system.memUsed))
                if let avail = snap.system.memAvailable {
                    infoRow("利用可能", ArgusFormat.bytes(avail))
                }
                if let installed = snap.hardware.memory?.installed {
                    infoRow("物理実装容量", ArgusFormat.bytes(installed))
                }
                if let commitUsed = snap.system.commitUsed, let commitLimit = snap.system.commitLimit {
                    infoRow("コミット済み", "\(ArgusFormat.bytes(commitUsed)) / \(ArgusFormat.bytes(commitLimit))")
                }
                if let cached = snap.system.cached {
                    infoRow("キャッシュ", ArgusFormat.bytes(cached))
                }
                if let kind = snap.hardware.memory?.kind {
                    let ff = snap.hardware.memory?.formFactor.map { " (\($0))" } ?? ""
                    infoRow("規格", "\(kind)\(ff)")
                }
                if let speed = snap.hardware.memory?.speed {
                    infoRow("クロック速度", "\(speed) MT/s")
                }
                if let used = snap.hardware.memory?.slotsUsed, let total = snap.hardware.memory?.slotsTotal {
                    infoRow("スロット", "\(used) / \(total)")
                }
            }
            .cardContainer()

            if let ms = snap.hardware.memorySensors {
                let temps = ms.temperatures ?? []
                let timings = ms.timings ?? []
                if !temps.isEmpty || !timings.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        sectionHeader("メモリセンサー・タイミング")
                        ForEach(temps) { t in
                            infoRow(String(format: "モジュール温度 (0x%02X)", t.address), String(format: "%.1f °C", t.celsius))
                        }
                        ForEach(timings) { tm in
                            let base = "CL\(tm.cl)-\(tm.rcd)-\(tm.rp)-\(tm.ras)"
                            let extra = [
                                tm.rc.map { "tRC \($0)" },
                                tm.rfc.map { "tRFC \($0)" },
                                tm.refi.map { "tREFI \($0)" },
                            ].compactMap { $0 }.joined(separator: " • ")
                            infoRow("タイミング (Ch \(tm.controller)-\(tm.channel))", extra.isEmpty ? base : "\(base) (\(extra))")
                        }
                    }
                    .cardContainer()
                }
            }

            if let slots = snap.hardware.memory?.slots?.filter(\.populated), !slots.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("メモリスロット構成")
                    ForEach(slots) { slot in
                        let title = slot.locator ?? "スロット"
                        let cap = slot.capacity.map { ArgusFormat.bytes($0) } ?? "—"
                        let spd = slot.configuredSpeed ?? slot.speed
                        let spdText = spd.map { "\($0) MT/s" } ?? ""
                        let maxSpdText = (slot.speed != nil && slot.configuredSpeed != nil && slot.speed != slot.configuredSpeed)
                            ? " / 最大 \(slot.speed!) MT/s" : ""
                        let rankText = slot.ranks.map { "\($0)R" } ?? ""
                        let voltText = slot.configuredMv.map { String(format: "%.2fV", Double($0) / 1000.0) } ?? ""
                        let detail = [cap, spdText + maxSpdText, rankText, voltText]
                            .filter { !$0.isEmpty }
                            .joined(separator: " • ")
                        infoRow(title, detail)
                    }
                }
                .cardContainer()
            }
        }
    }

    private func gpuPowerValue(_ gpu: GpuStatsData?) -> Double? {
        guard let gpu else { return nil }
        return gpu.boardPower ?? gpu.details?.averageWatts ?? gpu.details?.instantWatts ?? gpu.power
    }

    private func gpuDetails(_ snap: SnapshotData) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let gpus = snap.hardware.gpus, !gpus.isEmpty {
                ForEach(gpus) { gpu in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            sectionHeader(gpu.info.name)
                            Spacer()
                            if let engNames = gpu.info.engines, !engNames.isEmpty {
                                Picker("GPU Mode", selection: $gpuViewMode) {
                                    ForEach(GpuViewMode.allCases) { mode in
                                        Text(mode.rawValue).tag(mode)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 165)
                            }
                        }

                        if gpuViewMode == .overview {
                            infoRow("使用率", ArgusFormat.percent(gpu.util))
                            if let used = gpu.dedicatedUsed, let total = gpu.info.dedicatedTotal {
                                infoRow("専用 VRAM", "\(ArgusFormat.bytes(used)) / \(ArgusFormat.bytes(total))")
                            }
                            if let temp = gpu.temperature {
                                infoRow("GPU 温度", String(format: "%.1f °C", temp))
                            }
                            if let hot = gpu.details?.hotspotC {
                                infoRow("ホットスポット温度", String(format: "%.1f °C", hot))
                            }
                            if let memTemp = gpu.details?.memoryC {
                                infoRow("VRAM 温度", String(format: "%.1f °C", memTemp))
                            }
                            if let margin = gpu.details?.thermalMarginC {
                                infoRow("温度余力", String(format: "%.1f °C", margin))
                            }
                            if let power = gpu.boardPower ?? gpu.power {
                                let limit = gpu.boardPowerLimit.map { String(format: " / %.0f W", $0) } ?? ""
                                infoRow("消費電力", String(format: "%.1f W%@", power, limit))
                            }
                            if let avgW = gpu.details?.averageWatts, let instW = gpu.details?.instantWatts {
                                infoRow("1秒平均 / 瞬時電力", String(format: "%.1f W / %.1f W", avgW, instW))
                            }
                            if let clk = gpu.clockMhz {
                                let eff = gpu.details?.effectiveMhz.map { String(format: " (実効 %.0f MHz)", $0) } ?? ""
                                infoRow("コアクロック", String(format: "%.0f MHz%@", clk, eff))
                            }
                            if let mclk = gpu.memoryClockMhz {
                                infoRow("メモリクロック", String(format: "%.0f MHz", mclk))
                            }
                            if let act = gpu.details?.memoryActivity {
                                infoRow("VRAM アクティビティ", ArgusFormat.percent(act))
                            }
                            if gpu.fanRpm != nil || gpu.details?.fanPercent != nil {
                                let rpmStr = gpu.fanRpm.map { "\($0) RPM" } ?? ""
                                let pctStr = gpu.details?.fanPercent.map { String(format: "%.0f%%", $0) } ?? ""
                                let val = [rpmStr, pctStr].filter { !$0.isEmpty }.joined(separator: " • ")
                                infoRow("ファン", val)
                            }
                            if let gen = gpu.details?.generation, let lanes = gpu.details?.lanes {
                                let tx = gpu.details?.txKbps.map { " Tx \(ArgusFormat.speed(UInt64($0) * 1024))" } ?? ""
                                let rx = gpu.details?.rxKbps.map { " Rx \(ArgusFormat.speed(UInt64($0) * 1024))" } ?? ""
                                infoRow("PCIe リンク", "Gen\(gen) x\(lanes)\(tx)\(rx)")
                            }
                            if let replays = gpu.details?.replays, replays > 0 {
                                infoRow("PCIe 再送回数", "\(replays)")
                            }
                            if let slow = gpu.details?.slowdown {
                                let parts = [
                                    slow.powerCap.map { String(format: "電力 %.1fs", $0) },
                                    slow.softwareThermal.map { String(format: "SW熱 %.1fs", $0) },
                                    slow.hardwareThermal.map { String(format: "HW熱 %.1fs", $0) },
                                    slow.powerBrake.map { String(format: "ブレーキ %.1fs", $0) },
                                ].compactMap { $0 }
                                if !parts.isEmpty {
                                    infoRow("制限累積時間", parts.joined(separator: " / "))
                                }
                            }
                            if let drv = gpu.info.driverVersion {
                                let date = gpu.info.driverDate.map { " (\($0))" } ?? ""
                                infoRow("ドライバー", "\(drv)\(date)")
                            }
                            if let dx = gpu.info.directX {
                                infoRow("DirectX", "DX\(dx.version) (\(dx.featureLevel))")
                            }
                        } else {
                            let engineNames = gpu.info.engines ?? []
                            let engineVals = gpu.engines ?? []
                            let historyList = client.gpuEngineHistory[gpu.id] ?? []
                            let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: isWide ? 3 : 2)
                            LazyVGrid(columns: cols, spacing: 8) {
                                ForEach(Array(engineNames.enumerated()), id: \.offset) { idx, engName in
                                    let val = idx < engineVals.count ? engineVals[idx] : 0.0
                                    let series = idx < historyList.count ? historyList[idx] : []
                                    miniGraphTile(
                                        title: engName,
                                        subtitle: "",
                                        valueText: String(format: "%.0f%%", val),
                                        series: series,
                                        fixedMax: 100
                                    )
                                }
                            }
                        }
                    }
                    .cardContainer()
                }
            } else {
                Text("GPU情報はありません")
                    .font(.caption)
                    .foregroundColor(ArgusTheme.textMuted)
                    .cardContainer()
            }
        }
    }

    private func diskDetails(_ snap: SnapshotData) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !client.volumes.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        sectionHeader("ドライブ空き容量")
                        Spacer()
                        Button {
                            Task { await client.fetchVolumes() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                                .foregroundColor(ArgusTheme.textMuted)
                        }
                    }
                    ForEach(client.volumes) { vol in
                        let pct = vol.totalBytes > 0
                            ? Double(vol.usedBytes) / Double(vol.totalBytes)
                            : 0.0
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(vol.label.isEmpty ? vol.drive : "\(vol.drive) (\(vol.label))")
                                    .font(.caption.bold())
                                    .foregroundColor(ArgusTheme.textPrimary)
                                Spacer()
                                Text("空き \(ArgusFormat.bytes(vol.freeBytes)) / \(ArgusFormat.bytes(vol.totalBytes))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(ArgusTheme.textSecondary)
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
                        }
                    }
                }
                .cardContainer()
            }

            if let disks = snap.hardware.disks, !disks.isEmpty {
                ForEach(disks) { disk in
                    VStack(alignment: .leading, spacing: 8) {
                        let vols = disk.info.volumes?.joined(separator: " ") ?? ""
                        HStack {
                            sectionHeader("ディスク \(disk.info.index ?? 0) \(vols.isEmpty ? "" : "(\(vols))")")
                            if let ssd = disk.info.ssd {
                                Text(ssd ? "SSD" : "HDD")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(ArgusTheme.bgElevated)
                                    .foregroundColor(ArgusTheme.textSecondary)
                                    .cornerRadius(4)
                            }
                            Spacer()
                            if let temp = disk.temperature {
                                Text(String(format: "%.0f °C", temp))
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundColor(ArgusTheme.textSecondary)
                            }
                        }
                        if let model = disk.info.model, !model.isEmpty {
                            Text(model)
                                .font(.caption2)
                                .foregroundColor(ArgusTheme.textMuted)
                        }

                        let series = client.diskHistory[disk.id] ?? []
                        deviceMiniChart(series: series, unitLabel: "MB/s", fixedMax: nil)

                        infoRow("アクティブ時間", disk.active.map { ArgusFormat.percent($0) } ?? "—")
                        infoRow("読み取り / 書き込み", "\(ArgusFormat.speed(disk.read ?? 0)) / \(ArgusFormat.speed(disk.write ?? 0))")
                        if let resp = disk.responseMs {
                            infoRow("平均応答時間", String(format: "%.2f ms", resp))
                        }
                        if let size = disk.info.size {
                            infoRow("容量 (\(disk.info.bus?.uppercased() ?? ""))", ArgusFormat.bytes(size))
                        }

                        if let idx = disk.info.index {
                            Button {
                                selectedDiskTitle = disk.info.model ?? "ディスク \(idx)"
                                selectedDiskIndex = idx
                                Task { await loadDiskDetails(idx) }
                            } label: {
                                HStack {
                                    Image(systemName: "externaldrive.badge.checkmark")
                                    Text("SMART / 接続詳細を取得")
                                }
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(ArgusTheme.bgElevated)
                                .foregroundColor(ArgusTheme.textPrimary)
                                .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .cardContainer()
                }
            }
        }
    }

    private func loadDiskDetails(_ index: UInt32) async {
        isLoadingDiskDetails = true
        diskDetailsData = await client.fetchDiskDetails(index: index)
        isLoadingDiskDetails = false
    }

    private func networkDetails(_ snap: SnapshotData) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let nics = snap.hardware.nics, !nics.isEmpty {
                ForEach(nics) { nic in
                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader(nic.info.name)
                        if let desc = nic.info.description, !desc.isEmpty {
                            Text(desc)
                                .font(.caption2)
                                .foregroundColor(ArgusTheme.textMuted)
                        }

                        let series = client.nicHistory[nic.id] ?? []
                        deviceMiniChart(series: series, unitLabel: "KB/s", fixedMax: nil)

                        infoRow("受信 (Rx) / 送信 (Tx)", "\(ArgusFormat.speed(nic.rx)) / \(ArgusFormat.speed(nic.tx))")
                        if let ipv4 = nic.info.ipv4, !ipv4.isEmpty {
                            infoRow("IPv4", ipv4.joined(separator: ", "))
                        }
                        if let speed = nic.info.linkSpeed, speed > 0 {
                            infoRow("リンク速度", "\(speed / 1_000_000) Mbps")
                        }
                    }
                    .cardContainer()
                }
            }
        }
    }

    private func miniGraphTile(
        title: String,
        subtitle: String,
        valueText: String,
        series: [Double],
        fixedMax: Double?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption2.bold())
                    .foregroundColor(ArgusTheme.textSecondary)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(ArgusTheme.textMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                Text(valueText)
                    .font(.caption2.bold().monospacedDigit())
                    .foregroundColor(ArgusTheme.textPrimary)
            }
            deviceMiniChart(series: series, unitLabel: "", fixedMax: fixedMax, height: 48)
        }
        .padding(8)
        .background(ArgusTheme.bgElevated)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ArgusTheme.border, lineWidth: 1))
        .cornerRadius(8)
    }

    @ViewBuilder
    private func deviceMiniChart(
        series: [Double],
        unitLabel: String,
        fixedMax: Double?,
        height: CGFloat = 78
    ) -> some View {
        if series.count >= 2 {
            let maxVal = fixedMax ?? max((series.max() ?? 1.0) * 1.2, 1.0)
            Chart {
                ForEach(Array(series.enumerated()), id: \.offset) { idx, val in
                    AreaMark(
                        x: .value("T", idx),
                        y: .value("V", val)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), Color.white.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    LineMark(
                        x: .value("T", idx),
                        y: .value("V", val)
                    )
                    .foregroundStyle(Color.white)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
            }
            .chartXAxis(.hidden)
            .chartYScale(domain: 0...maxVal)
            .chartYAxis {
                if !unitLabel.isEmpty {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 2)) { val in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Color.white.opacity(0.08))
                        AxisValueLabel {
                            if let d = val.as(Double.self) {
                                Text("\(Int(d.rounded())) \(unitLabel)")
                                    .font(.system(size: 9).monospacedDigit())
                                    .foregroundColor(ArgusTheme.textMuted)
                            }
                        }
                    }
                }
            }
            .frame(height: height)
        } else {
            Text("計測中...")
                .font(.caption2)
                .foregroundColor(ArgusTheme.textMuted)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.bold())
            .foregroundColor(ArgusTheme.textPrimary)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(ArgusTheme.textMuted)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundColor(ArgusTheme.textSecondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct DiskDetailsSheet: View {
    let title: String
    let isLoading: Bool
    let details: DiskDetailsResponse?
    let onRefresh: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("ドライブ詳細を読み込み中...")
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let d = details {
                    List {
                        Section("基本・インターフェイス") {
                            if let id = d.identity {
                                if let fw = id.firmwareRevision { row("ファームウェア", fw) }
                                if let sn = id.serialNumber { row("シリアル番号", sn) }
                                row("バス", id.bus.uppercased())
                            }
                            if let cap = d.capacityBytes { row("容量", ArgusFormat.bytes(cap)) }
                            if let ssd = d.solidState { row("種別", ssd ? "SSD" : "HDD") }
                            if let trim = d.trimEnabled { row("TRIM", trim ? "有効" : "無効") }
                            if let l = d.logicalSectorBytes, let p = d.physicalSectorBytes {
                                row("セクタサイズ", "論理 \(l) B / 物理 \(p) B")
                            }
                            if let pcie = d.pcieLink {
                                let cur = pcie.current.map { "Gen\($0.generation) x\($0.lanes)" } ?? "—"
                                let max = pcie.maximum.map { "Gen\($0.generation) x\($0.lanes)" } ?? "—"
                                row("PCIe リンク", "\(cur) (最大 \(max))")
                            }
                            if let usb = d.usbLink {
                                let ssp = usb.superSpeedPlus == true ? "USB 3.2 SuperSpeedPlus" : usb.speed.uppercased()
                                let rate = usb.laneMbps.map { " \($0 * UInt32(usb.lanes ?? 1)) Mbps" } ?? ""
                                row("USB 接続", "\(ssp)\(rate)")
                            }
                            if let udev = d.usbDevice {
                                row("USB ブリッジ ID", String(format: "%04X:%04X", udev.vendorId, udev.productId))
                            }
                        }
                        .listRowBackground(ArgusTheme.cardBg)

                        if let nvme = d.nvmeHealth {
                            Section("NVMe ヘルスログ") {
                                if let c = nvme.temperature.celsius { row("温度", String(format: "%.1f °C", c)) }
                                row("残り寿命", "\(nvme.remainingLifePercent)% (消耗 \(nvme.percentageUsed)%)")
                                if let spare = nvme.availableSparePercent {
                                    row("予備領域", "\(spare)%")
                                }
                                if let r = nvme.hostReadBytes.flatMap(UInt64.init) {
                                    row("累計読み込み", ArgusFormat.bytes(r))
                                }
                                if let w = nvme.hostWrittenBytes.flatMap(UInt64.init) {
                                    row("累計書き込み", ArgusFormat.bytes(w))
                                }
                                row("電源投入時間 / 回数", "\(nvme.powerOnHours) 時間 / \(nvme.powerCycles) 回")
                                if let unsafe = nvme.unsafeShutdowns { row("異常シャットダウン", unsafe) }
                                if let media = nvme.mediaErrors { row("メディアエラー", media) }
                            }
                            .listRowBackground(ArgusTheme.cardBg)
                        }

                        if let ata = d.ataHealth {
                            Section("ATA / SATA ヘルス") {
                                if let life = ata.remainingLifePercent { row("残り寿命", "\(life)%") }
                                if let temp = ata.temperatureCelsius { row("温度", String(format: "%.1f °C", temp)) }
                                if let h = ata.powerOnHours { row("電源投入時間", "\(h) 時間") }
                                if let c = ata.powerCycles { row("電源投入回数", "\(c) 回") }
                                if let r = ata.reallocatedSectors { row("代替処理済みセクタ", r) }
                                if let p = ata.pendingSectors { row("代替処理保留セクタ", p) }
                            }
                            .listRowBackground(ArgusTheme.cardBg)
                        }

                        if let smart = d.smartHealth, !smart.attributes.isEmpty {
                            Section("SMART 属性 (\(smart.attributes.count))") {
                                ForEach(smart.attributes) { attr in
                                    let rawHex = attr.raw.map { String(format: "%02X", $0) }.joined()
                                    HStack {
                                        Text(String(format: "0x%02X", attr.id))
                                            .font(.caption.monospaced().bold())
                                            .foregroundColor(attr.failing ? ArgusTheme.statusDanger : ArgusTheme.textPrimary)
                                        Spacer()
                                        Text("現在 \(attr.current) / 最悪 \(attr.worst) / 閾値 \(attr.threshold.map(String.init) ?? "-")  [\(rawHex)]")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(ArgusTheme.textMuted)
                                    }
                                }
                            }
                            .listRowBackground(ArgusTheme.cardBg)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                } else {
                    Text("詳細情報を取得できませんでした")
                        .font(.caption)
                        .foregroundColor(ArgusTheme.textMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { onRefresh() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundColor(ArgusTheme.textMuted)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundColor(ArgusTheme.textPrimary)
                .multilineTextAlignment(.trailing)
        }
    }
}

private extension View {
    func cardContainer() -> some View {
        self
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(ArgusTheme.cardBg)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ArgusTheme.border, lineWidth: 1))
            .cornerRadius(12)
    }
}
