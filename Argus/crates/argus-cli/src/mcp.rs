// Modified version of Argus (https://github.com/Ray-lea/Argus), added 2026-12-24.
// SPDX-License-Identifier: AGPL-3.0-or-later
//! Minimal MCP server over stdio (newline-delimited JSON-RPC 2.0).
//!
//! Started by the agent on demand; exits when stdin closes. Read-only.

use std::io::{BufRead, Write};
use std::time::{Duration, Instant};

use argus_core::{Collector, MetaStore, Snapshot};
use argus_service::SensorClient;
use serde_json::{Value, json};

use super::{Opts, run};

const TOOLS: [(&str, &str, &str); 7] = [
    ("argus_summary", "summary", "Overall CPU usage, per-core load, RAM/timings/temperatures, CPU/motherboard sensors & fans, GPU details (hotspot/VRAM temps, power, PCIe), disks and aggregate I/O."),
    ("argus_processes", "processes", "Running processes with name, path, CPU, memory, handles, I/O, GPU, network and browser subprocess roles. Supports sort and filters."),
    ("argus_windows", "windows", "Open top-level windows (which apps are open) with title and owning process. Empty if the server cannot see the interactive desktop."),
    ("argus_handles", "handles", "Processes ranked by open handle count."),
    ("argus_io", "io", "Processes ranked by I/O or disk throughput."),
    ("argus_network", "network", "TCP/UDP connections joined with process names, plus per-process traffic when available."),
    ("argus_all", "all", "Summary, windows, top CPU/memory/handles/I/O processes and network in one call."),
];

struct Sampler {
    collector: Collector,
    sensors: SensorClient,
    last: Option<(Instant, Snapshot)>,
}

impl Sampler {
    fn snapshot(&mut self) -> &Snapshot {
        let stale = |t: &Instant| t.elapsed() > Duration::from_secs(2);
        if self.last.as_ref().is_none_or(|(t, _)| stale(t)) {
            let poll_interval = Duration::from_millis(1000);
            let stale_after = Duration::from_secs(5);
            // Trigger sensor polling alongside the first sample.
            let mut first = self.collector.sample();
            self.sensors.enrich(&mut first, true, poll_interval, stale_after);
            std::thread::sleep(poll_interval);
            let mut s = self.collector.sample();
            self.sensors.enrich(&mut s, true, poll_interval, stale_after);
            self.last = Some((Instant::now(), s));
        }
        &self.last.as_ref().unwrap().1
    }
}

fn schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "top": {"type": "integer", "description": "Max items (default 20, 0 = unlimited)"},
            "sort": {"type": "string", "enum": ["cpu","mem","handles","threads","io","disk","net","name"], "description": "Sort key (processes, io)"},
            "name": {"type": "string", "description": "Case-insensitive process name substring filter"},
            "pid": {"type": "integer", "description": "Process id filter"},
            "state": {"type": "string", "description": "network only: TCP state, e.g. established, listen"}
        }
    })
}

fn opts(args: &Value) -> Opts {
    Opts {
        command: String::new(),
        top: args["top"].as_u64().map_or(20, |v| v as usize),
        sort: args["sort"].as_str().unwrap_or("").to_lowercase(),
        name: args["name"].as_str().map(str::to_lowercase),
        pid: args["pid"].as_u64().map(|v| v as u32),
        state: args["state"].as_str().map(str::to_lowercase),
        interval: 1000,
        pretty: false,
    }
}

fn reply(id: &Value, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn error(id: &Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

fn handle(msg: &Value, sampler: &mut Sampler) -> Option<Value> {
    let id = msg.get("id")?; // notifications carry no id and get no reply
    let params = &msg["params"];
    Some(match msg["method"].as_str().unwrap_or("") {
        "initialize" => reply(
            id,
            json!({
                "protocolVersion": params["protocolVersion"].as_str().unwrap_or("2025-03-26"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "argus", "version": env!("CARGO_PKG_VERSION")},
            }),
        ),
        "ping" => reply(id, json!({})),
        "tools/list" => {
            let tools: Vec<Value> = TOOLS
                .iter()
                .map(|(n, _, d)| json!({
                    "name": n,
                    "description": d,
                    "inputSchema": schema(),
                    "annotations": {"readOnlyHint": true},
                }))
                .collect();
            reply(id, json!({ "tools": tools }))
        }
        "tools/call" => {
            let name = params["name"].as_str().unwrap_or("");
            let Some((_, cmd, _)) = TOOLS.iter().find(|(n, _, _)| *n == name) else {
                return Some(error(id, -32602, "unknown tool"));
            };
            let o = opts(&params["arguments"]);
            let snap = sampler.snapshot();
            let text = run(cmd, &o, snap).unwrap_or(Value::Null).to_string();
            reply(id, json!({"content": [{"type": "text", "text": text}], "isError": false}))
        }
        _ => error(id, -32601, "method not found"),
    })
}

pub fn serve() {
    let mut sampler = Sampler {
        collector: Collector::new(MetaStore::new()),
        sensors: SensorClient::spawn(),
        last: None,
    };
    let stdout = std::io::stdout();
    for line in std::io::stdin().lock().lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let Ok(msg) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if let Some(resp) = handle(&msg, &mut sampler) {
            let mut out = stdout.lock();
            let _ = writeln!(out, "{resp}");
            let _ = out.flush();
        }
    }
}
