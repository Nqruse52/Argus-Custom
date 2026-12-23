import Foundation

struct PairingPayload: Codable {
    let v: Int?
    let host: String
    let tsHost: String?
    let lanHost: String?
    let port: Int
    let token: String
    let name: String?
}

struct ServerProfile: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var host: String
    var port: String
    var token: String
}

struct TailscaleProfile: Codable, Identifiable, Equatable {
    let id: String
    let nickname: String
    let tailnet: String
    let account: String
    let selected: Bool
}

struct TailscaleProfilesResponse: Decodable {
    let available: Bool
    let currentIp: String?
    let profiles: [TailscaleProfile]
}

struct StreamEnvelope: Decodable {
    let type: String?
    let snapshot: SnapshotData?
    let point: HistoryPoint?
}

struct HistoryPoint: Codable, Identifiable {
    var id: Int64 { timestamp }
    let timestamp: Int64
    let cpu: Double
    let memUsedPct: Double
    let memUsedBytes: UInt64
    let memTotalBytes: UInt64
    let gpuUtil: Double
    let gpuTemp: Double?
    let cpuTemp: Double?
    let diskReadBps: UInt64
    let diskWriteBps: UInt64
    let netRxBps: UInt64
    let netTxBps: UInt64
}

struct SnapshotData: Decodable {
    let seq: UInt64
    let timestamp: Int64
    let system: SystemStatsData
    let hardware: HardwareData
    let processes: [ProcessRowData]
    let windows: [TaskbarWindowData]?
}

struct TaskbarWindowData: Decodable, Identifiable {
    var id: String { "\(pid)-\(handle)" }
    let pid: UInt32
    let handle: Int
    let title: String
}

struct SystemStatsData: Decodable {
    let cpu: Double
    let cpuKernel: Double?
    let cores: [Double?]?
    let logicalCpus: UInt32?
    let memTotal: UInt64
    let memUsed: UInt64
    let memAvailable: UInt64?
    let commitUsed: UInt64?
    let commitLimit: UInt64?
    let cached: UInt64?
    let processCount: UInt32?
    let threadCount: UInt32?
    let handleCount: UInt32?
    let uptimeMs: UInt64?
    let ioRead: UInt64?
    let ioWrite: UInt64?
}

struct HardwareData: Decodable {
    let cpu: CpuInfoData?
    let cpuMhz: UInt32?
    let coreMhz: [UInt32]?
    let power: CpuPowerData?
    let cpuSensors: CpuSensorsData?
    let memory: MemoryInfoData?
    let memorySensors: MemorySensorsData?
    let disks: [DiskStatsData]?
    let nics: [NicStatsData]?
    let gpus: [GpuStatsData]?
    let npus: [NpuStatsData]?
    let batteries: [BatteryStatsData]?
}

struct CpuInfoData: Decodable {
    let name: String?
    let physicalCores: UInt32?
    let logicalCores: UInt32?
    let baseMhz: UInt32?
}

struct CpuPowerData: Decodable {
    let package: Double?
    let cores: Double?
    let graphics: Double?
    let memory: Double?
}

struct CpuSensorsData: Decodable {
    let state: String?
    let packageCelsius: Double?
    let controlCelsius: Double?
    let packageWatts: Double?
    let coreVoltage: Double?
    let coreVid: Double?
    let thermalThrottling: Bool?
    let coreTemperatures: [CoreTemperatureData]?
    let ccdTemperatures: [CcdTemperatureData]?
    let boardSensor: String?
    let boardFans: [CpuFanReadingData]?
    let boardMetrics: [BoardMetricData]?
    let limits: [CpuLimitStatusData]?
}

struct CoreTemperatureData: Decodable, Identifiable {
    var id: String { "\(group ?? 0)-\(processor ?? 0)" }
    let group: UInt16?
    let processor: UInt8?
    let celsius: Double
}

struct CcdTemperatureData: Decodable, Identifiable {
    var id: UInt8 { index }
    let index: UInt8
    let celsius: Double
}

struct CpuFanReadingData: Decodable, Identifiable {
    var id: UInt8 { channel }
    let channel: UInt8
    let rpm: Double
}

struct BoardMetricData: Decodable, Identifiable {
    var id: String { kind }
    let kind: String
    let value: Double
}

struct CpuLimitStatusData: Decodable, Identifiable {
    var id: String { reason }
    let reason: String
    let active: Bool
    let occurred: Bool
}

struct MemoryInfoData: Decodable {
    let installed: UInt64?
    let speed: UInt32?
    let slotsUsed: UInt32?
    let slotsTotal: UInt32?
    let formFactor: String?
    let kind: String?
    let slots: [MemorySlotData]?
}

struct MemorySlotData: Decodable, Identifiable {
    var id: String { "\(locator ?? "slot")-\(capacity ?? 0)-\(speed ?? 0)-\(populated)" }
    let locator: String?
    let populated: Bool
    let capacity: UInt64?
    let speed: UInt32?
    let configuredSpeed: UInt32?
    let ranks: UInt8?
    let dataWidth: UInt16?
    let totalWidth: UInt16?
    let configuredMv: UInt16?
}

struct MemoryTimingData: Decodable, Identifiable {
    var id: String { "\(controller)-\(channel)" }
    let controller: UInt8
    let channel: UInt8
    let cl: UInt16
    let rcd: UInt16
    let rcdWr: UInt16?
    let rp: UInt16
    let ras: UInt16
    let cwl: UInt16?
    let rc: UInt16?
    let rfc: UInt16?
    let refi: UInt32?
    let faw: UInt16?
    let rrdS: UInt16?
    let rrdL: UInt16?
}

struct MemoryTemperatureData: Decodable, Identifiable {
    var id: UInt8 { address }
    let address: UInt8
    let celsius: Double
}

struct MemorySensorsData: Decodable {
    let timings: [MemoryTimingData]?
    let temperatures: [MemoryTemperatureData]?
    let timingState: String?
    let temperatureState: String?
}

struct DiskInfoData: Decodable {
    let index: UInt32?
    let model: String?
    let size: UInt64?
    let bus: String?
    let ssd: Bool?
    let removable: Bool?
    let volumes: [String]?
}

struct DiskStatsData: Decodable, Identifiable {
    var id: String { "\(info.index ?? 0)-\(info.model ?? "")" }
    let info: DiskInfoData
    let active: Double?
    let read: UInt64?
    let write: UInt64?
    let responseMs: Double?
    let temperature: Double?
}

struct NicInfoData: Decodable {
    let id: String
    let name: String
    let description: String?
    let kind: String?
    let linkSpeed: UInt64?
    let ipv4: [String]?
}

struct NicStatsData: Decodable, Identifiable {
    var id: String { info.id }
    let info: NicInfoData
    let rx: UInt64
    let tx: UInt64
}

struct DirectXInfoData: Decodable {
    let version: UInt8
    let featureLevel: String
}

struct GpuInfoData: Decodable {
    let id: String
    let name: String
    let dedicatedTotal: UInt64?
    let sharedTotal: UInt64?
    let engines: [String]?
    let driverVersion: String?
    let driverDate: String?
    let directX: DirectXInfoData?
}

struct GpuSlowdownData: Decodable {
    let powerCap: Double?
    let softwareThermal: Double?
    let hardwareThermal: Double?
    let powerBrake: Double?
}

struct GpuDetailsData: Decodable {
    let hotspotC: Double?
    let memoryC: Double?
    let coreVrC: Double?
    let memoryVrC: Double?
    let socVrC: Double?
    let fanPercent: Double?
    let memoryActivity: Double?
    let effectiveMhz: Double?
    let memoryMv: Double?
    let readGbps: Double?
    let writeGbps: Double?
    let generation: UInt32?
    let lanes: UInt32?
    let txKbps: UInt32?
    let rxKbps: UInt32?
    let replays: UInt32?
    let averageWatts: Double?
    let instantWatts: Double?
    let thermalMarginC: Double?
    let slowdown: GpuSlowdownData?
}

struct GpuStatsData: Decodable, Identifiable {
    var id: String { info.id }
    let info: GpuInfoData
    let details: GpuDetailsData?
    let util: Double
    let engines: [Double]?
    let dedicatedUsed: UInt64?
    let sharedUsed: UInt64?
    let temperature: Double?
    let fanRpm: UInt32?
    let power: Double?
    let boardPower: Double?
    let boardPowerLimit: Double?
    let clockMhz: Double?
    let memoryClockMhz: Double?
}

struct NpuStatsData: Decodable, Identifiable {
    let id: String
    let name: String
    let util: Double?
}

struct BatteryInfoData: Decodable {
    let id: String
    let name: String
    let manufacturer: String
    let chemistry: String
    let designedCapacity: UInt32?
    let fullCapacity: UInt32?
    let cycleCount: UInt32?
    let manufactured: String?
}

struct BatteryStatsData: Decodable, Identifiable {
    var id: String { info.id }
    let info: BatteryInfoData
    let percent: Double
    let capacity: UInt32?
    let rate: Int32?
    let voltage: UInt32?
    let state: String
    let pluggedIn: Bool
    let critical: Bool
    let remaining: UInt32?
    let temperature: Double?
}

struct WorkUnitData: Decodable, Identifiable {
    var id: String { "\(kind)-\(title)" }
    let kind: UInt32
    let title: String
}

struct SubprocessInfoData: Decodable {
    let workUnits: [WorkUnitData]?
    let role: String?
}

struct ProcessRowData: Decodable, Identifiable {
    var id: String { "\(pid)-\(createTime ?? 0)" }
    let pid: UInt32
    let ppid: UInt32?
    let createTime: Int64?
    let name: String
    let path: String?
    let description: String?
    let company: String?
    let version: String?
    let icon: UInt32?
    let subprocess: SubprocessInfoData?
    let cpu: Double
    let privateWs: UInt64
    let workingSet: UInt64?
    let commit: UInt64?
    let ioRead: UInt64?
    let ioWrite: UInt64?
    let ioOther: UInt64?
    let diskRead: UInt64?
    let diskWrite: UInt64?
    let gpu: Double
    let gpuEngine: String?
    let gpuDedicated: UInt64?
    let gpuShared: UInt64?
    let netSent: UInt64?
    let netReceived: UInt64?
    let threads: UInt32?
    let handles: UInt32?
    let basePriority: Int32?
    let suspended: Bool?
    let frozen: Bool?
    let efficiency: Bool?
    let ioPriority: String?
    let memoryPriority: String?
    let cpuSets: String?
    let appWindow: Bool?
    let windowsProcess: Bool?
}

struct ConnectionItem: Decodable, Identifiable {
    var id: String { "\(protocolName)-\(localAddress):\(localPort)-\(remoteAddress ?? ""):\(remotePort ?? 0)-\(pid)" }
    let protocolName: String
    let ipv6: Bool?
    let localAddress: String
    let localPort: UInt16
    let remoteAddress: String?
    let remotePort: UInt16?
    let state: String?
    let pid: UInt32
    let processName: String?

    enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
        case ipv6, localAddress, localPort, remoteAddress, remotePort, state, pid, processName
    }
}

struct ServiceItem: Decodable, Identifiable {
    var id: String { name }
    let name: String
    let displayName: String
    let description: String?
    let state: String
    let startType: String?
    let pid: UInt32
    let path: String?
    let canStop: Bool
}

struct StartupItem: Decodable, Identifiable {
    let id: String
    let name: String
    let entry: String
    let command: String
    let path: String?
    let location: String
    let machine: Bool
    let enabled: Bool
    let blocked: String?
    let exists: Bool
    let publisher: String?
    let description: String?
    let icon: UInt32?
}

struct LauncherItem: Codable, Identifiable {
    let id: String
    let name: String
    let category: String
    let source: String
}

struct LauncherFolder: Codable, Identifiable {
    let id: String
    var name: String
    var itemIds: [String]
}

struct VolumeItem: Decodable, Identifiable {
    var id: String { drive }
    let drive: String
    let label: String
    let fileSystem: String
    let totalBytes: UInt64
    let freeBytes: UInt64
    let usedBytes: UInt64
    let driveType: String
}

// MARK: - Process Inspector

struct ProcessInspectEntry: Decodable, Identifiable {
    var id: String {
        if let tid { return "t-\(tid)" }
        if let base { return "m-\(base)-\(path ?? "")" }
        if let value { return "\(kind)-\(value)-\(name ?? path ?? "")" }
        return "\(kind)-\(UUID().uuidString)"
    }
    let kind: String
    let value: UInt64?
    let path: String?
    let access: UInt32?
    let objectType: String?
    let name: String?
    let base: UInt64?
    let size: UInt32?
    let tid: UInt32?
    let start: UInt64?
    let priority: Int32?
    let state: UInt32?
    let waitReason: UInt32?
    let cpuMs: UInt64?
    let switches: UInt32?
}

struct ProcessInspectReport: Decodable {
    let entries: [ProcessInspectEntry]
    let totalEntries: Int
    let truncated: Bool
    let incomplete: Bool
}

// MARK: - Disk Details / SMART

struct DiskIdentityDetail: Decodable {
    let model: String?
    let serialNumber: String?
    let firmwareRevision: String?
    let bus: String
    let removable: Bool
}

struct PcieLinkRateDetail: Decodable {
    let generation: UInt32
    let lanes: UInt32
}

struct PcieLinkDetail: Decodable {
    let current: PcieLinkRateDetail?
    let maximum: PcieLinkRateDetail?
}

struct UsbLinkDetail: Decodable {
    let speed: String
    let superSpeedCapable: Bool?
    let superSpeedPlus: Bool?
    let superSpeedPlusCapable: Bool?
    let laneMbps: UInt32?
    let lanes: UInt8?
}

struct UsbDeviceDetail: Decodable {
    let vendorId: UInt16
    let productId: UInt16
    let revision: UInt16?
}

struct NvmeTemperatureDetail: Decodable {
    let kelvin: UInt16
    let celsius: Double?
}

struct NvmeVersionDetail: Decodable {
    let major: UInt16
    let minor: UInt8
    let tertiary: UInt8
}

struct NvmeIdentityDetail: Decodable {
    let firmwareRevision: String?
    let version: NvmeVersionDetail?
    let volatileWriteCache: Bool
    let datasetManagement: Bool
    let warningTemperatureCelsius: Double?
    let criticalTemperatureCelsius: Double?
}

struct NvmeHealthDetail: Decodable {
    let scope: String
    let criticalWarning: UInt8
    let temperature: NvmeTemperatureDetail
    let availableSparePercent: UInt8?
    let spareThresholdPercent: UInt8?
    let percentageUsed: UInt8
    let remainingLifePercent: UInt8
    let hostReadBytes: String?
    let hostWrittenBytes: String?
    let powerCycles: String
    let powerOnHours: String
    let unsafeShutdowns: String?
    let mediaErrors: String?
}

struct AtaIdentityDetail: Decodable {
    let firmwareRevision: String?
    let smartSupported: Bool?
    let smartEnabled: Bool?
    let rotationRpm: UInt16?
    let solidState: Bool?
    let sataCurrentGbps: Double?
    let sataMaximumGbps: Double?
}

struct AtaHealthDetail: Decodable {
    let rotational: Bool
    let remainingLifePercent: UInt8?
    let availableSparePercent: UInt8?
    let temperatureCelsius: Double?
    let hostReadBytes: String?
    let hostWrittenBytes: String?
    let powerOnHours: String?
    let powerCycles: String?
    let unsafeShutdowns: String?
    let reallocatedSectors: String?
    let pendingSectors: String?
    let uncorrectableErrors: String?
}

struct AtaAttributeDetail: Decodable, Identifiable {
    var id: UInt8 { attrId }
    let attrId: UInt8
    let current: UInt8
    let worst: UInt8
    let threshold: UInt8?
    let raw: [UInt8]
    let failing: Bool

    enum CodingKeys: String, CodingKey {
        case attrId = "id"
        case current, worst, threshold, raw, failing
    }
}

struct SmartHealthDetail: Decodable {
    let predictFailure: Bool?
    let temperatureCelsius: Double?
    let temperatureLimitCelsius: Double?
    let attributes: [AtaAttributeDetail]
}

struct DiskDetailsResponse: Decodable {
    let index: UInt32
    let queriedAt: UInt64
    let identity: DiskIdentityDetail?
    let capacityBytes: UInt64?
    let volumes: [String]
    let solidState: Bool?
    let logicalSectorBytes: UInt32?
    let physicalSectorBytes: UInt32?
    let trimEnabled: Bool?
    let pcieLink: PcieLinkDetail?
    let usbLink: UsbLinkDetail?
    let usbDevice: UsbDeviceDetail?
    let nvmeIdentity: NvmeIdentityDetail?
    let nvmeHealth: NvmeHealthDetail?
    let ataIdentity: AtaIdentityDetail?
    let ataHealth: AtaHealthDetail?
    let smartHealth: SmartHealthDetail?
    let viaService: Bool
}

// MARK: - Long-Term History

struct HistoryRangeResponse: Decodable {
    let available: Bool
    let first: Int64?
    let last: Int64?
}

struct HistoryColumnData: Decodable {
    let mean: [Double?]
    let low: [Double?]
    let high: [Double?]
}

struct HistorySeriesResponse: Decodable {
    let bucket: Int64
    let ts: [Int64]
    let series: [String: HistoryColumnData]
}

struct HistoryTableProcess: Decodable, Identifiable {
    var id: String { "\(name)-\(pid)-\(createTime ?? 0)" }
    let name: String
    let pid: UInt32
    let createTime: Int64?
    let cpu: Double
    let cpuMax: Double
    let mem: UInt64
    let io: UInt64
    let net: UInt64?
    let disk: UInt64?
    let gpu: Double
    let gpuMem: UInt64?
}

struct HistoryTableResponse: Decodable {
    let recorded: Int64
    let processes: [HistoryTableProcess]
}
