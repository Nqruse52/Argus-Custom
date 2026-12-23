// Modified version of Argus (https://github.com/Ray-lea/Argus), added 2026-12-24.
// SPDX-License-Identifier: AGPL-3.0-or-later
//! Read-only JSON inspector built on argus-core.
//!
//! Prints machine state (CPU, memory, processes, windows, handles, I/O,
//! network) as JSON on stdout so scripts and AI agents can query it.

mod mcp;

use std::collections::HashMap;
use std::time::Duration;

use argus_core::{Collector, MetaStore, ProcessRow, Snapshot, connections};
use argus_service::SensorClient;
use serde_json::{Value, json};
use windows::Win32::Foundation::{HWND, LPARAM};
use windows::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GW_OWNER, GetWindow, GetWindowTextLengthW, GetWindowTextW,
    GetWindowThreadProcessId, IsIconic, IsWindowVisible, IsZoomed,
};
use windows::core::BOOL;

const HELP: &str = "argus-cli: read-only system inspector (JSON output)

USAGE: argus-cli <command> [options]

COMMANDS:
  summary      CPU, memory, commit, handles, threads, uptime, aggregate I/O
  processes    Process list (pid, name, path, cpu, memory, handles, io, net)
  windows      Open top-level windows with owning process (what apps are open)
  handles      Processes ranked by handle count
  io           Processes ranked by disk / I/O throughput
  network      TCP/UDP connections joined with process names
  mcp          Run as an MCP server over stdio (for AI agents)
  all          summary + windows + top processes + handles + io + network

OPTIONS:
  --top N        Limit list length (default 20, 0 = unlimited)
  --sort KEY     processes only: cpu | mem | handles | threads | io | disk | net | name
  --name TEXT    Filter processes/connections by process name (substring)
  --pid N        Filter by process id
  --state TEXT   network only: filter TCP state (established, listen, ...)
  --interval MS  Sampling interval for rates (default 1000)
  --pretty       Indented JSON
  -h, --help     Show this help";

struct Opts {
    command: String,
    top: usize,
    sort: String,
    name: Option<String>,
    pid: Option<u32>,
    state: Option<String>,
    interval: u64,
    pretty: bool,
}

fn parse() -> Result<Opts, String> {
    let mut args = std::env::args().skip(1);
    let mut o = Opts {
        command: String::new(),
        top: 20,
        sort: String::new(),
        name: None,
        pid: None,
        state: None,
        interval: 1000,
        pretty: false,
    };
    while let Some(a) = args.next() {
        let mut value = |flag: &str| args.next().ok_or(format!("{flag} needs a value"));
        match a.as_str() {
            "-h" | "--help" => {
                println!("{HELP}");
                std::process::exit(0);
            }
            "--pretty" => o.pretty = true,
            "--top" => o.top = value("--top")?.parse().map_err(|_| "bad --top")?,
            "--sort" => o.sort = value("--sort")?.to_lowercase(),
            "--name" => o.name = Some(value("--name")?.to_lowercase()),
            "--pid" => o.pid = Some(value("--pid")?.parse().map_err(|_| "bad --pid")?),
            "--state" => o.state = Some(value("--state")?.to_lowercase()),
            "--interval" => {
                o.interval = value("--interval")?.parse().map_err(|_| "bad --interval")?
            }
            s if !s.starts_with('-') && o.command.is_empty() => o.command = s.to_string(),
            s => return Err(format!("unknown argument: {s}")),
        }
    }
    if o.command.is_empty() {
        o.command = "summary".into();
    }
    Ok(o)
}

fn sample(interval: u64) -> Snapshot {
    let mut collector = Collector::new(MetaStore::new());
    let mut sensors = SensorClient::spawn();
    let poll_interval = Duration::from_millis(interval.max(200));
    let stale_after = Duration::from_secs(5);
    // Trigger sensor polling on the first sample so a fresh frame is ready after sleep.
    let mut first = collector.sample();
    sensors.enrich(&mut first, true, poll_interval, stale_after);
    std::thread::sleep(poll_interval);
    let mut snap = collector.sample();
    sensors.enrich(&mut snap, true, poll_interval, stale_after);
    snap
}

fn take<T>(mut v: Vec<T>, top: usize) -> Vec<T> {
    if top > 0 {
        v.truncate(top);
    }
    v
}

fn matches(p: &ProcessRow, o: &Opts) -> bool {
    o.pid.is_none_or(|x| x == p.pid)
        && o.name
            .as_ref()
            .is_none_or(|n| p.name.to_lowercase().contains(n))
}

fn process_json(p: &ProcessRow) -> Value {
    json!({
        "pid": p.pid,
        "ppid": p.ppid,
        "name": &*p.name,
        "path": p.path.as_deref(),
        "description": p.description.as_deref(),
        "company": p.company.as_deref(),
        "cpuPercent": p.cpu,
        "privateWorkingSetBytes": p.private_ws,
        "workingSetBytes": p.working_set,
        "commitBytes": p.commit,
        "threads": p.threads,
        "handles": p.handles,
        "ioReadBytesPerSec": p.io_read,
        "ioWriteBytesPerSec": p.io_write,
        "ioOtherBytesPerSec": p.io_other,
        "diskReadBytesPerSec": p.disk_read,
        "diskWriteBytesPerSec": p.disk_write,
        "gpuPercent": p.gpu,
        "netSentBytesPerSec": p.net_sent,
        "netReceivedBytesPerSec": p.net_received,
        "sessionId": p.session_id,
        "suspended": p.suspended,
        "hasAppWindow": p.app_window,
        "createTimeUnixMs": p.create_time,
        "subprocess": p.subprocess.as_deref(),
    })
}

fn sorted<'a>(snap: &'a Snapshot, o: &Opts, key: &str) -> Vec<&'a ProcessRow> {
    let mut rows: Vec<&ProcessRow> = snap.processes.iter().filter(|p| matches(p, o)).collect();
    let disk = |p: &ProcessRow| p.disk_read.unwrap_or(0) + p.disk_write.unwrap_or(0);
    match key {
        "mem" => rows.sort_by_key(|p| std::cmp::Reverse(p.private_ws)),
        "handles" => rows.sort_by_key(|p| std::cmp::Reverse(p.handles)),
        "threads" => rows.sort_by_key(|p| std::cmp::Reverse(p.threads)),
        "io" => rows.sort_by_key(|p| std::cmp::Reverse(p.io_read + p.io_write + p.io_other)),
        "disk" => rows.sort_by_key(|p| std::cmp::Reverse(disk(p))),
        "net" => rows.sort_by_key(|p| std::cmp::Reverse(p.net_sent + p.net_received)),
        "name" => rows.sort_by_key(|p| p.name.to_lowercase()),
        _ => rows.sort_by(|a, b| b.cpu.total_cmp(&a.cpu)),
    }
    rows
}

fn list(snap: &Snapshot, o: &Opts, key: &str) -> Value {
    let rows = sorted(snap, o, key);
    let total = rows.len();
    let items: Vec<Value> = take(rows, o.top).into_iter().map(process_json).collect();
    json!({ "total": total, "sortedBy": if key.is_empty() { "cpu" } else { key }, "items": items })
}

struct Win {
    pid: u32,
    title: String,
    minimized: bool,
    maximized: bool,
}

fn windows_list() -> Vec<Win> {
    unsafe extern "system" fn visit(hwnd: HWND, lparam: LPARAM) -> BOOL {
        // SAFETY: `windows_list` passes its vector and outlives the call.
        let out = unsafe { &mut *(lparam.0 as *mut Vec<Win>) };
        unsafe {
            let owned = GetWindow(hwnd, GW_OWNER).is_ok_and(|w| !w.is_invalid());
            let len = GetWindowTextLengthW(hwnd);
            if !owned && len > 0 && IsWindowVisible(hwnd).as_bool() {
                let mut buf = vec![0u16; len as usize + 1];
                let n = GetWindowTextW(hwnd, &mut buf) as usize;
                let mut pid = 0;
                GetWindowThreadProcessId(hwnd, Some(&mut pid));
                out.push(Win {
                    pid,
                    title: String::from_utf16_lossy(&buf[..n]),
                    minimized: IsIconic(hwnd).as_bool(),
                    maximized: IsZoomed(hwnd).as_bool(),
                });
            }
        }
        true.into()
    }
    let mut out = Vec::new();
    unsafe {
        let _ = EnumWindows(Some(visit), LPARAM(&raw mut out as isize));
    }
    out
}

fn windows_json(snap: &Snapshot, o: &Opts) -> Value {
    let by_pid: HashMap<u32, &ProcessRow> = snap.processes.iter().map(|p| (p.pid, p)).collect();
    let items: Vec<Value> = windows_list()
        .into_iter()
        .filter(|w| o.pid.is_none_or(|x| x == w.pid))
        .filter_map(|w| {
            let p = by_pid.get(&w.pid);
            let name = p.map(|p| p.name.to_string()).unwrap_or_default();
            if o.name.as_ref().is_some_and(|n| !name.to_lowercase().contains(n)) {
                return None;
            }
            Some(json!({
                "pid": w.pid,
                "process": name,
                "path": p.and_then(|p| p.path.as_deref()),
                "description": p.and_then(|p| p.description.as_deref()),
                "title": w.title,
                "minimized": w.minimized,
                "maximized": w.maximized,
                "memoryBytes": p.map(|p| p.private_ws),
                "cpuPercent": p.map(|p| p.cpu),
            }))
        })
        .collect();
    json!({ "total": items.len(), "items": take(items, o.top) })
}

fn network_json(snap: &Snapshot, o: &Opts) -> Value {
    let names: HashMap<u32, &str> = snap.processes.iter().map(|p| (p.pid, &*p.name)).collect();
    let all = connections::list();
    let mut by_state: HashMap<String, u32> = HashMap::new();
    for c in &all {
        *by_state
            .entry(format!("{}:{}", c.protocol, c.state.unwrap_or("-")))
            .or_default() += 1;
    }
    let mut items: Vec<Value> = all
        .iter()
        .filter(|c| o.pid.is_none_or(|x| x == c.pid))
        .filter(|c| {
            o.state
                .as_ref()
                .is_none_or(|s| c.state.is_some_and(|x| x.to_lowercase() == *s))
        })
        .filter(|c| {
            o.name.as_ref().is_none_or(|n| {
                names.get(&c.pid).is_some_and(|x| x.to_lowercase().contains(n))
            })
        })
        .map(|c| {
            json!({
                "protocol": c.protocol,
                "local": format!("{}:{}", c.local_address, c.local_port),
                "remote": c.remote_address.as_ref().map(|a| format!("{a}:{}", c.remote_port.unwrap_or(0))),
                "state": c.state,
                "pid": c.pid,
                "process": names.get(&c.pid),
            })
        })
        .collect();
    let total = items.len();
    items = take(items, o.top);
    let traffic: Vec<Value> = take(sorted(snap, o, "net"), 10)
        .into_iter()
        .filter(|p| p.net_sent + p.net_received > 0)
        .map(|p| json!({"pid": p.pid, "name": &*p.name, "sent": p.net_sent, "received": p.net_received}))
        .collect();
    json!({
        "connectionCountByProtocolState": by_state,
        "perProcessTrafficAvailable": snap.process_network,
        "perProcessTrafficNote": "Per-process bytes/sec needs ETW (admin); empty when unavailable",
        "topTraffic": traffic,
        "total": total,
        "connections": items,
    })
}

fn memory_json(snap: &Snapshot) -> Value {
    let mem = &snap.hardware.memory;
    let mut obj = serde_json::Map::new();
    obj.insert("installedBytes".into(), json!(mem.installed));
    obj.insert("kind".into(), json!(mem.kind));
    obj.insert("speedMt".into(), json!(mem.speed));
    obj.insert("slotsUsed".into(), json!(mem.slots_used));
    obj.insert("slotsTotal".into(), json!(mem.slots_total));
    if let Some(ms) = snap.hardware.memory_sensors.as_deref() {
        obj.insert("hottestCelsius".into(), json!(ms.hottest_celsius()));
        obj.insert("temperatures".into(), json!(ms.temperatures));
        obj.insert("timings".into(), json!(ms.timings));
        obj.insert("temperatureState".into(), json!(ms.temperature_state.as_str()));
        obj.insert("timingState".into(), json!(ms.timing_state.as_str()));
    }
    Value::Object(obj)
}

fn gpu_json(g: &argus_core::hardware::GpuStats) -> Value {
    let mut obj = serde_json::Map::new();
    obj.insert("name".into(), json!(g.info.name));
    obj.insert("usagePercent".into(), json!(g.util));
    obj.insert("temperatureCelsius".into(), json!(g.temperature));
    obj.insert("watts".into(), json!(g.board_power.or(g.power)));
    obj.insert("clockMhz".into(), json!(g.clock_mhz));
    obj.insert("memoryClockMhz".into(), json!(g.memory_clock_mhz));
    obj.insert("fanRpm".into(), json!(g.fan_rpm));
    obj.insert("dedicatedUsedBytes".into(), json!(g.dedicated_used));
    obj.insert("dedicatedTotalBytes".into(), json!(g.info.dedicated_total));
    if let Some(d) = g.details.as_deref() {
        obj.insert("hotspotCelsius".into(), json!(d.hotspot_c));
        obj.insert("memoryCelsius".into(), json!(d.memory_c));
        obj.insert("fanPercent".into(), json!(d.fan_percent));
        obj.insert("memoryActivityPercent".into(), json!(d.memory_activity));
        obj.insert("effectiveMhz".into(), json!(d.effective_mhz));
        obj.insert("averageWatts".into(), json!(d.average_watts));
        obj.insert("instantWatts".into(), json!(d.instant_watts));
        obj.insert("thermalMarginCelsius".into(), json!(d.thermal_margin_c));
        obj.insert("pcieGeneration".into(), json!(d.generation));
        obj.insert("pcieLanes".into(), json!(d.lanes));
        obj.insert("pcieTxKbps".into(), json!(d.tx_kbps));
        obj.insert("pcieRxKbps".into(), json!(d.rx_kbps));
        obj.insert("pcieReplays".into(), json!(d.replays));
        if let Some(slowdown) = d.slowdown {
            obj.insert("slowdown".into(), json!(slowdown));
        }
    }
    Value::Object(obj)
}

fn summary_json(snap: &Snapshot) -> Value {
    let mut v = serde_json::to_value(&snap.system).unwrap_or(Value::Null);
    if let Some(m) = v.as_object_mut() {
        // Per-core detail is noisy for a summary; keep the count and the loads.
        m.insert("timestampUnixMs".into(), json!(snap.timestamp));
        if let Some(s) = snap.hardware.cpu_sensors.as_ref() {
            m.insert("cpuTemperature".into(), json!(s.package_celsius));
            m.insert("cpuPackageWatts".into(), json!(s.package_watts));
            m.insert("cpuThermalThrottling".into(), json!(s.thermal_throttling));
            m.insert("cpuSensorState".into(), json!(format!("{:?}", s.state)));
            let limits: Vec<Value> = s
                .limits
                .iter()
                .filter(|l| l.active || l.occurred)
                .map(|l| {
                    json!({
                        "reason": l.reason.as_str(),
                        "active": l.active,
                        "occurred": l.occurred,
                    })
                })
                .collect();
            if !limits.is_empty() {
                m.insert("cpuLimits".into(), Value::Array(limits));
            }
            if let Some(board) = &s.board_sensor {
                m.insert("boardSensor".into(), json!(board));
            }
            if !s.board_fans.is_empty() {
                let fans: Vec<Value> = s
                    .board_fans
                    .iter()
                    .map(|f| json!({ "channel": f.channel, "rpm": f.rpm }))
                    .collect();
                m.insert("boardFans".into(), Value::Array(fans));
            }
            if !s.board_metrics.is_empty() {
                let metrics: Vec<Value> = s
                    .board_metrics
                    .iter()
                    .map(|bm| json!({ "kind": bm.kind.as_str(), "value": bm.value }))
                    .collect();
                m.insert("boardMetrics".into(), Value::Array(metrics));
            }
        } else {
            m.insert("cpuTemperature".into(), Value::Null);
        }
        m.insert("memory".into(), memory_json(snap));
        let gpus: Vec<Value> = snap.hardware.gpus.iter().map(gpu_json).collect();
        let disks: Vec<Value> = snap
            .hardware
            .disks
            .iter()
            .map(|d| {
                json!({
                    "model": d.info.model,
                    "bus": d.info.bus,
                    "ssd": d.info.ssd,
                    "sizeBytes": d.info.size,
                    "volumes": d.info.volumes,
                    "temperatureCelsius": d.temperature,
                })
            })
            .collect();
        m.insert("gpus".into(), Value::Array(gpus));
        m.insert("disks".into(), Value::Array(disks));
    }
    v
}

fn run(command: &str, o: &Opts, snap: &Snapshot) -> Option<Value> {
    Some(match command {
        "summary" => summary_json(snap),
        "processes" => list(snap, o, &o.sort),
        "windows" => windows_json(snap, o),
        "handles" => list(snap, o, "handles"),
        "io" => list(snap, o, if o.sort.is_empty() { "io" } else { &o.sort }),
        "network" => network_json(snap, o),
        "all" => json!({
            "summary": summary_json(snap),
            "windows": windows_json(snap, o),
            "topCpu": list(snap, o, "cpu"),
            "topMemory": list(snap, o, "mem"),
            "topHandles": list(snap, o, "handles"),
            "topIo": list(snap, o, "io"),
            "network": network_json(snap, o),
        }),
        _ => return None,
    })
}
fn main() {
    let o = match parse() {
        Ok(o) => o,
        Err(e) => {
            eprintln!("error: {e}\n\n{HELP}");
            std::process::exit(2);
        }
    };
    if o.command == "mcp" {
        mcp::serve();
        return;
    }
    let snap = sample(o.interval);
    let out = match run(&o.command, &o, &snap) {
        Some(v) => v,
        None => {
            eprintln!("error: unknown command: {}\n\n{HELP}", o.command);
            std::process::exit(2);
        }
    };
    let text = if o.pretty {
        serde_json::to_string_pretty(&out)
    } else {
        serde_json::to_string(&out)
    };
    println!("{}", text.unwrap_or_default());
}

