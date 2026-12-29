// Modified version of Argus (https://github.com/Ray-lea/Argus), added 2026-12-24.
// SPDX-License-Identifier: AGPL-3.0-or-later
//! Lightweight Tailscale-bound HTTP + WebSocket remote server for iOS client.
//!
//! Shares the live `Snapshot` and a compact 300-point ring buffer without
//! running a duplicate collector, keeping memory overhead minimal.

use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::Duration;

use argus_app::commands as app_commands;
use argus_core::Snapshot;
use argus_core::actions::{CoreChange, IoPriority, MemoryPriority, Priority, Processors};
use argus_core::services::ServiceAction;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, watch};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::http::StatusCode;

use crate::commands::ServicePrivilegeRouter;
use crate::native_runtime::Host;

const REMOTE_DIR_NAME: &str = "remote";
const CONFIG_FILE_NAME: &str = "config.json";
const DEFAULT_PORT: u16 = 19420;
const MAX_HISTORY_POINTS: usize = 300;
const MAX_HTTP_HEADER_BYTES: usize = 16 * 1024;
const MAX_HTTP_BODY_BYTES: usize = 64 * 1024;

fn default_true() -> bool {
    true
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct RemoteConfig {
    pub enabled: bool,
    pub port: u16,
    pub token: String,
    #[serde(default = "default_true")]
    pub bind_all: bool,
}

impl Default for RemoteConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            port: DEFAULT_PORT,
            token: String::new(),
            bind_all: true,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryPoint {
    pub timestamp: i64,
    pub cpu: f32,
    pub mem_used_pct: f32,
    pub mem_used_bytes: u64,
    pub mem_total_bytes: u64,
    pub gpu_util: f32,
    pub gpu_temp: Option<f32>,
    pub cpu_temp: Option<f32>,
    pub disk_read_bps: u64,
    pub disk_write_bps: u64,
    pub net_rx_bps: u64,
    pub net_tx_bps: u64,
}

#[derive(Clone, Debug, Default)]
pub struct RemoteStatus {
    pub enabled: bool,
    pub bind_all: bool,
    pub running: bool,
    pub tailscale_ip: Option<String>,
    pub lan_ip: Option<String>,
    pub port: u16,
    pub token: String,
    pub connected_clients: usize,
    pub error: Option<String>,
}

impl RemoteStatus {
    pub fn pairing_payload(&self) -> Option<String> {
        let ip = self
            .tailscale_ip
            .as_deref()
            .or_else(|| if self.bind_all { self.lan_ip.as_deref() } else { None })?;
        if self.token.is_empty() {
            return None;
        }
        Some(
            serde_json::json!({
                "v": 1,
                "host": ip,
                "tsHost": self.tailscale_ip,
                "lanHost": self.lan_ip,
                "port": self.port,
                "token": self.token,
                "name": "Argus"
            })
            .to_string(),
        )
    }
}

struct Hub {
    config: RwLock<RemoteConfig>,
    tailscale_ip: RwLock<Option<String>>,
    lan_ip: RwLock<Option<String>>,
    error: RwLock<Option<String>>,
    running: std::sync::atomic::AtomicBool,
    clients: AtomicUsize,
    history: RwLock<VecDeque<HistoryPoint>>,
    broadcast_tx: broadcast::Sender<Arc<String>>,
    host: RwLock<Option<Host>>,
    stop_tx: Mutex<Option<watch::Sender<bool>>>,
    config_path: RwLock<Option<PathBuf>>,
}

static HUB: OnceLock<Hub> = OnceLock::new();

fn hub() -> &'static Hub {
    HUB.get_or_init(|| {
        let (broadcast_tx, _) = broadcast::channel(8);
        Hub {
            config: RwLock::new(RemoteConfig::default()),
            tailscale_ip: RwLock::new(None),
            lan_ip: RwLock::new(None),
            error: RwLock::new(None),
            running: std::sync::atomic::AtomicBool::new(false),
            clients: AtomicUsize::new(0),
            history: RwLock::new(VecDeque::with_capacity(MAX_HISTORY_POINTS)),
            broadcast_tx,
            host: RwLock::new(None),
            stop_tx: Mutex::new(None),
            config_path: RwLock::new(None),
        }
    })
}

fn generate_token() -> String {
    let mut bytes = [0u8; 16];
    #[cfg(windows)]
    {
        use windows::Win32::Security::Cryptography::{
            BCRYPT_USE_SYSTEM_PREFERRED_RNG, BCryptGenRandom,
        };
        let status = unsafe {
            BCryptGenRandom(None, &mut bytes, BCRYPT_USE_SYSTEM_PREFERRED_RNG)
        };
        if status.is_err() {
            fallback_random(&mut bytes);
        }
    }
    #[cfg(not(windows))]
    {
        fallback_random(&mut bytes);
    }
    let mut out = String::with_capacity(32);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn fallback_random(bytes: &mut [u8]) {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut state = (nanos as u64) ^ (std::process::id() as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15);
    for b in bytes.iter_mut() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        *b = (state & 0xff) as u8;
    }
}

fn resolve_config_path(identifier: &str) -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let base_dir = if let Some(source) = argus_service::admin::source(identifier) {
        source.parent().map(Path::to_path_buf)?
    } else {
        exe.parent().map(Path::to_path_buf)?
    };
    Some(base_dir.join(REMOTE_DIR_NAME).join(CONFIG_FILE_NAME))
}

fn load_or_init_config(path: &Path) -> RemoteConfig {
    let mut cfg = std::fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<RemoteConfig>(&raw).ok())
        .unwrap_or_default();
    let mut changed = false;
    if cfg.port == 0 {
        cfg.port = DEFAULT_PORT;
        changed = true;
    }
    if cfg.token.trim().is_empty() {
        cfg.token = generate_token();
        changed = true;
    }
    if changed || !path.exists() {
        let _ = save_config(path, &cfg);
    }
    cfg
}

fn save_config(path: &Path, cfg: &RemoteConfig) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let json = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    std::fs::write(path, json).map_err(|e| e.to_string())
}

#[cfg(windows)]
pub fn detect_tailscale_ip() -> Option<String> {
    use windows::Win32::Foundation::ERROR_BUFFER_OVERFLOW;
    use windows::Win32::NetworkManagement::IpHelper::{
        GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST,
        GetAdaptersAddresses, IP_ADAPTER_ADDRESSES_LH,
    };
    use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    let mut size: u32 = 16 * 1024;
    let mut buf = vec![0u8; size as usize];

    for _ in 0..3 {
        let ret = unsafe {
            GetAdaptersAddresses(
                AF_INET.0 as u32,
                flags,
                None,
                Some(buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH),
                &mut size,
            )
        };
        if ret == ERROR_BUFFER_OVERFLOW.0 {
            buf.resize(size as usize, 0);
            continue;
        }
        if ret != 0 {
            return None;
        }
        break;
    }

    let mut preferred: Option<Ipv4Addr> = None;
    let mut fallback: Option<Ipv4Addr> = None;
    let mut ptr = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;

    while !ptr.is_null() {
        let adapter = unsafe { &*ptr };
        if adapter.OperStatus == IfOperStatusUp {
            let friendly = unsafe { wide_ptr_to_string(adapter.FriendlyName.0) };
            let desc = unsafe { wide_ptr_to_string(adapter.Description.0) };
            let is_tailscale = friendly.to_ascii_lowercase().contains("tailscale")
                || desc.to_ascii_lowercase().contains("tailscale");

            let mut unicast = adapter.FirstUnicastAddress;
            while !unicast.is_null() {
                let addr_entry = unsafe { &*unicast };
                let sa = addr_entry.Address.lpSockaddr;
                if !sa.is_null() && unsafe { (*sa).sa_family } == AF_INET {
                    let sin = unsafe { &*(sa as *const SOCKADDR_IN) };
                    let bytes = unsafe { sin.sin_addr.S_un.S_un_b };
                    let ip = Ipv4Addr::new(bytes.s_b1, bytes.s_b2, bytes.s_b3, bytes.s_b4);
                    if is_cgnat_ip(ip) {
                        if is_tailscale {
                            preferred = Some(ip);
                        } else if fallback.is_none() {
                            fallback = Some(ip);
                        }
                    }
                }
                unicast = addr_entry.Next;
            }
        }
        ptr = adapter.Next;
    }

    preferred.or(fallback).map(|ip| ip.to_string())
}

#[cfg(not(windows))]
pub fn detect_tailscale_ip() -> Option<String> {
    None
}

unsafe fn wide_ptr_to_string(ptr: *const u16) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let mut len = 0usize;
    unsafe {
        while *ptr.add(len) != 0 {
            len += 1;
        }
        String::from_utf16_lossy(std::slice::from_raw_parts(ptr, len))
    }
}

fn is_cgnat_ip(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    o[0] == 100 && (o[1] & 0xC0) == 64
}

fn detect_local_lan_ip() -> Option<String> {
    let socket = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("8.8.8.8:80").ok()?;
    let ip = socket.local_addr().ok()?.ip().to_string();
    if ip.starts_with("127.") { None } else { Some(ip) }
}

pub fn init(host: &Host) {
    let h = hub();
    *h.host.write().unwrap() = Some(host.clone());
    if let Some(path) = resolve_config_path(&host.config().identifier) {
        let cfg = load_or_init_config(&path);
        *h.config.write().unwrap() = cfg;
        *h.config_path.write().unwrap() = Some(path);
    }
    restart_server();
}

pub fn shutdown() {
    let h = hub();
    if let Some(tx) = h.stop_tx.lock().unwrap().take() {
        let _ = tx.send(true);
    }
    h.running.store(false, Ordering::Release);
}

pub fn status() -> RemoteStatus {
    let h = hub();
    let cfg = h.config.read().unwrap().clone();
    let ip = h.tailscale_ip.read().unwrap().clone();
    let lan_ip = h.lan_ip.read().unwrap().clone();
    let err = h.error.read().unwrap().clone();
    RemoteStatus {
        enabled: cfg.enabled,
        bind_all: cfg.bind_all,
        running: h.running.load(Ordering::Acquire),
        tailscale_ip: ip,
        lan_ip,
        port: cfg.port,
        token: cfg.token,
        connected_clients: h.clients.load(Ordering::Acquire),
        error: err,
    }
}

pub fn set_enabled(enabled: bool) {
    let h = hub();
    {
        let mut cfg = h.config.write().unwrap();
        cfg.enabled = enabled;
        if let Some(path) = h.config_path.read().unwrap().as_ref() {
            let _ = save_config(path, &cfg);
        }
    }
    restart_server();
}

pub fn set_bind_all(bind_all: bool) {
    let h = hub();
    {
        let mut cfg = h.config.write().unwrap();
        cfg.bind_all = bind_all;
        if let Some(path) = h.config_path.read().unwrap().as_ref() {
            let _ = save_config(path, &cfg);
        }
    }
    restart_server();
}

pub fn set_port(port: u16) {
    if port == 0 {
        return;
    }
    let h = hub();
    {
        let mut cfg = h.config.write().unwrap();
        cfg.port = port;
        if let Some(path) = h.config_path.read().unwrap().as_ref() {
            let _ = save_config(path, &cfg);
        }
    }
    restart_server();
}

pub fn regenerate_token() {
    let h = hub();
    {
        let mut cfg = h.config.write().unwrap();
        cfg.token = generate_token();
        if let Some(path) = h.config_path.read().unwrap().as_ref() {
            let _ = save_config(path, &cfg);
        }
    }
    restart_server();
}

pub fn refresh() {
    restart_server();
}

pub fn on_snapshot(snapshot: &Arc<Snapshot>) {
    let h = hub();
    let point = extract_history_point(snapshot);
    {
        let mut hist = h.history.write().unwrap();
        if hist.len() >= MAX_HISTORY_POINTS {
            hist.pop_front();
        }
        hist.push_back(point.clone());
    }

    if h.broadcast_tx.receiver_count() > 0 {
        let payload = serde_json::json!({
            "type": "snapshot",
            "snapshot": snapshot.as_ref(),
            "point": point,
        });
        if let Ok(json) = serde_json::to_string(&payload) {
            let _ = h.broadcast_tx.send(Arc::new(json));
        }
    }
}

fn extract_history_point(s: &Snapshot) -> HistoryPoint {
    let mem_pct = if s.system.mem_total > 0 {
        (s.system.mem_used as f64 / s.system.mem_total as f64 * 100.0) as f32
    } else {
        0.0
    };
    let gpu_util = s
        .hardware
        .gpus
        .iter()
        .map(|g| g.util)
        .fold(0.0f32, f32::max);
    let gpu_temp = s.hardware.gpus.iter().find_map(|g| g.temperature);
    let cpu_temp = s
        .hardware
        .cpu_sensors
        .as_ref()
        .and_then(|cs| cs.package_celsius);
    let disk_read_bps: u64 = s.hardware.disks.iter().filter_map(|d| d.read).sum();
    let disk_write_bps: u64 = s.hardware.disks.iter().filter_map(|d| d.write).sum();
    let net_rx_bps: u64 = s.hardware.nics.iter().map(|n| n.rx).sum();
    let net_tx_bps: u64 = s.hardware.nics.iter().map(|n| n.tx).sum();

    HistoryPoint {
        timestamp: s.timestamp,
        cpu: s.system.cpu,
        mem_used_pct: mem_pct,
        mem_used_bytes: s.system.mem_used,
        mem_total_bytes: s.system.mem_total,
        gpu_util,
        gpu_temp,
        cpu_temp,
        disk_read_bps,
        disk_write_bps,
        net_rx_bps,
        net_tx_bps,
    }
}

fn restart_server() {
    let h = hub();
    if let Some(prev) = h.stop_tx.lock().unwrap().take() {
        let _ = prev.send(true);
    }
    h.running.store(false, Ordering::Release);

    let cfg = h.config.read().unwrap().clone();
    let ts_ip = detect_tailscale_ip();
    let lan_ip = detect_local_lan_ip();
    *h.tailscale_ip.write().unwrap() = ts_ip.clone();
    *h.lan_ip.write().unwrap() = lan_ip;

    if !cfg.enabled {
        *h.error.write().unwrap() = None;
        return;
    }

    let ip: IpAddr = if cfg.bind_all {
        IpAddr::V4(Ipv4Addr::UNSPECIFIED)
    } else {
        let Some(ip_str) = ts_ip else {
            *h.error.write().unwrap() = Some("Tailscale IP (100.64.0.0/10) not found".to_owned());
            return;
        };
        let Ok(parsed) = ip_str.parse::<IpAddr>() else {
            *h.error.write().unwrap() = Some(format!("Invalid Tailscale IP: {ip_str}"));
            return;
        };
        parsed
    };

    let addr = SocketAddr::new(ip, cfg.port);
    let (stop_tx, mut stop_rx) = watch::channel(false);
    *h.stop_tx.lock().unwrap() = Some(stop_tx);
    *h.error.write().unwrap() = None;

    let token = cfg.token;
    crate::async_runtime::spawn(async move {
        let listener = match TcpListener::bind(addr).await {
            Ok(l) => l,
            Err(e) => {
                *hub().error.write().unwrap() = Some(format!("Bind failed ({addr}): {e}"));
                hub().running.store(false, Ordering::Release);
                return;
            }
        };

        hub().running.store(true, Ordering::Release);
        *hub().error.write().unwrap() = None;
        log::info!("remote server listening on {addr}");

        loop {
            tokio::select! {
                _ = stop_rx.changed() => {
                    if *stop_rx.borrow() {
                        break;
                    }
                }
                accept = listener.accept() => {
                    match accept {
                        Ok((stream, _peer)) => {
                            let token = token.clone();
                            let mut conn_stop = stop_rx.clone();
                            crate::async_runtime::spawn(async move {
                                handle_connection(stream, token, &mut conn_stop).await;
                            });
                        }
                        Err(e) => {
                            log::warn!("remote accept error: {e}");
                            tokio::time::sleep(Duration::from_millis(100)).await;
                        }
                    }
                }
            }
        }

        hub().running.store(false, Ordering::Release);
        log::info!("remote server stopped");
    });
}

async fn handle_connection(
    stream: TcpStream,
    expected_token: String,
    stop_rx: &mut watch::Receiver<bool>,
) {
    let mut peek_buf = [0u8; 4096];
    let n = match tokio::time::timeout(Duration::from_secs(5), stream.peek(&mut peek_buf)).await {
        Ok(Ok(n)) if n > 0 => n,
        _ => return,
    };

    let head = String::from_utf8_lossy(&peek_buf[..n]);
    let is_ws = head
        .lines()
        .any(|line| {
            let lower = line.to_ascii_lowercase();
            lower.starts_with("upgrade:") && lower.contains("websocket")
        });

    if is_ws {
        handle_websocket(stream, expected_token, stop_rx).await;
    } else {
        handle_http(stream, expected_token).await;
    }
}

async fn handle_websocket(
    stream: TcpStream,
    expected_token: String,
    stop_rx: &mut watch::Receiver<bool>,
) {
    let callback = |req: &Request, response: Response| -> Result<Response, ErrorResponse> {
        let query = req.uri().query().unwrap_or("");
        let auth_header = req
            .headers()
            .get("authorization")
            .and_then(|v| v.to_str().ok());
        let custom_header = req
            .headers()
            .get("x-argus-token")
            .and_then(|v| v.to_str().ok());

        if !verify_token(&expected_token, query, auth_header, custom_header) {
            let err = tokio_tungstenite::tungstenite::http::Response::builder()
                .status(StatusCode::UNAUTHORIZED)
                .body(Some("Unauthorized".to_owned()))
                .unwrap();
            return Err(err);
        }
        Ok(response)
    };

    let Ok(mut ws) = tokio_tungstenite::accept_hdr_async(stream, callback).await else {
        return;
    };

    hub().clients.fetch_add(1, Ordering::AcqRel);
    let mut rx = hub().broadcast_tx.subscribe();

    if let Some(initial) = latest_stream_json() {
        if ws.send(Message::Text(initial.as_str().into())).await.is_err() {
            hub().clients.fetch_sub(1, Ordering::AcqRel);
            return;
        }
    }

    loop {
        tokio::select! {
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() {
                    let _ = ws.close(None).await;
                    break;
                }
            }
            msg = rx.recv() => {
                match msg {
                    Ok(json) => {
                        if ws.send(Message::Text(json.as_str().into())).await.is_err() {
                            break;
                        }
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
            incoming = ws.next() => {
                match incoming {
                    Some(Ok(Message::Ping(data))) => {
                        if ws.send(Message::Pong(data)).await.is_err() {
                            break;
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Err(_)) => break,
                    _ => {}
                }
            }
        }
    }

    hub().clients.fetch_sub(1, Ordering::AcqRel);
}

fn latest_stream_json() -> Option<Arc<String>> {
    let host = hub().host.read().unwrap().clone()?;
    let snap = host.latest().0.read().unwrap().clone()?;
    let point = extract_history_point(&snap);
    let payload = serde_json::json!({
        "type": "snapshot",
        "snapshot": snap.as_ref(),
        "point": point,
    });
    serde_json::to_string(&payload).ok().map(Arc::new)
}

async fn handle_http(stream: TcpStream, expected_token: String) {
    let mut reader = BufReader::new(stream);
    let mut header_bytes = Vec::with_capacity(1024);

    loop {
        let mut line = String::new();
        match tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut line)).await {
            Ok(Ok(0)) | Err(_) | Ok(Err(_)) => return,
            Ok(Ok(_)) => {
                header_bytes.extend_from_slice(line.as_bytes());
                if header_bytes.len() > MAX_HTTP_HEADER_BYTES {
                    let _ = write_json_response(
                        reader.into_inner(),
                        431,
                        "Request Header Fields Too Large",
                        r#"{"error":"headers too large"}"#,
                    )
                    .await;
                    return;
                }
                if line == "\r\n" || line == "\n" {
                    break;
                }
            }
        }
    }

    let header_str = String::from_utf8_lossy(&header_bytes);
    let mut lines = header_str.lines();
    let Some(request_line) = lines.next() else {
        return;
    };
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let target = parts.next().unwrap_or("/");
    let (path, query) = target.split_once('?').unwrap_or((target, ""));

    let mut content_length: usize = 0;
    let mut auth_header: Option<String> = None;
    let mut custom_header: Option<String> = None;

    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_ascii_lowercase();
            let val = v.trim();
            match key.as_str() {
                "content-length" => content_length = val.parse().unwrap_or(0),
                "authorization" => auth_header = Some(val.to_owned()),
                "x-argus-token" => custom_header = Some(val.to_owned()),
                _ => {}
            }
        }
    }

    if content_length > MAX_HTTP_BODY_BYTES {
        let _ = write_json_response(
            reader.into_inner(),
            413,
            "Payload Too Large",
            r#"{"error":"body too large"}"#,
        )
        .await;
        return;
    }

    let mut body = vec![0u8; content_length];
    if content_length > 0
        && tokio::time::timeout(Duration::from_secs(5), reader.read_exact(&mut body))
            .await
            .is_err()
    {
        return;
    }

    let stream = reader.into_inner();

    if method == "GET" && path == "/api/health" {
        let resp = serde_json::json!({
            "ok": true,
            "app": "Argus",
            "version": "21.0"
        })
        .to_string();
        let _ = write_json_response(stream, 200, "OK", &resp).await;
        return;
    }

    if !verify_token(
        &expected_token,
        query,
        auth_header.as_deref(),
        custom_header.as_deref(),
    ) {
        let _ = write_json_response(stream, 401, "Unauthorized", r#"{"error":"unauthorized"}"#).await;
        return;
    }

    if method == "GET"
        && let Some(id_str) = path.strip_prefix("/api/launcher/icon/")
    {
        let id = id_str.to_owned();
        let png = load_launcher_icon(id).await;
        if let Some(png) = png {
            let _ = write_png_response(stream, &png).await;
        } else {
            let _ = write_json_response(stream, 404, "Not Found", r#"{"error":"icon not found"}"#).await;
        }
        return;
    }

    if method == "GET"
        && let Some(id_str) = path.strip_prefix("/api/icon/")
    {
        let png = id_str.parse::<u32>().ok().and_then(|icon_id| {
            let host = hub().host.read().unwrap().clone()?;
            host.app().meta.icon_png(icon_id)
        });
        if let Some(png) = png {
            let _ = write_png_response(stream, &png).await;
        } else {
            let _ = write_json_response(stream, 404, "Not Found", r#"{"error":"icon not found"}"#).await;
        }
        return;
    }

    let (status, reason, json) = dispatch_http(method, path, query, &body).await;
    let _ = write_json_response(stream, status, reason, &json).await;
}

fn query_param(query: &str, key: &str) -> Option<String> {
    url::form_urlencoded::parse(query.as_bytes())
        .find(|(k, _)| k == key)
        .map(|(_, v)| v.into_owned())
}

async fn dispatch_http(
    method: &str,
    path: &str,
    query: &str,
    body: &[u8],
) -> (u16, &'static str, String) {
    match (method, path) {
        ("GET", "/api/auth-check") => (200, "OK", r#"{"ok":true}"#.to_owned()),
        ("GET", "/api/snapshot") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let Some(snap) = host.latest().0.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"no snapshot yet"}"#.to_owned());
            };
            match serde_json::to_string(snap.as_ref()) {
                Ok(j) => (200, "OK", j),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/history") => {
            let points: Vec<HistoryPoint> = hub().history.read().unwrap().iter().cloned().collect();
            match serde_json::to_string(&points) {
                Ok(j) => (200, "OK", j),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/connections") => {
            let host = hub().host.read().unwrap().clone();
            let pid_names: HashMap<u32, String> = host
                .and_then(|h| h.latest().0.read().unwrap().clone())
                .map(|s| {
                    s.processes
                        .iter()
                        .map(|p| (p.pid, p.name.to_string()))
                        .collect()
                })
                .unwrap_or_default();

            let conns = tokio::task::spawn_blocking(crate::commands::list_connections)
                .await
                .unwrap_or_default();

            #[derive(Serialize)]
            #[serde(rename_all = "camelCase")]
            struct ConnectionWithName {
                #[serde(flatten)]
                conn: argus_core::connections::Connection,
                process_name: String,
            }

            let out: Vec<ConnectionWithName> = conns
                .into_iter()
                .map(|conn| {
                    let process_name = pid_names
                        .get(&conn.pid)
                        .cloned()
                        .unwrap_or_else(|| format!("PID {}", conn.pid));
                    ConnectionWithName { conn, process_name }
                })
                .collect();

            match serde_json::to_string(&out) {
                Ok(j) => (200, "OK", j),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/services") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let res = tokio::task::spawn_blocking(move || {
                crate::commands::list_services(&host.app())
            })
            .await;
            match res {
                Ok(Ok(services)) => match serde_json::to_string(&services) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Ok(Err(e)) => (500, "Internal Server Error", json_error(&format!("{e:?}"))),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("POST", "/api/process/action") => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct ProcessActionReq {
                pid: u32,
                birth_ms: i64,
                action: String,
                value: Option<String>,
            }
            let req: ProcessActionReq = match serde_json::from_slice(body) {
                Ok(r) => r,
                Err(e) => return (400, "Bad Request", json_error(&e.to_string())),
            };
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let res = tokio::task::spawn_blocking(move || {
                let app = host.app();
                let router = ServicePrivilegeRouter;
                match req.action.as_str() {
                    "kill" => app_commands::kill_process(
                        app.elevated,
                        &app.sampler,
                        &router,
                        req.pid,
                        req.birth_ms,
                        false,
                    )
                    .map_err(|e| format!("{e:?}")),
                    "force_kill" => app_commands::kill_process(
                        app.elevated,
                        &app.sampler,
                        &router,
                        req.pid,
                        req.birth_ms,
                        true,
                    )
                    .map_err(|e| format!("{e:?}")),
                    "kill_tree" => app_commands::kill_process_tree(
                        app.elevated,
                        &app.sampler,
                        &router,
                        req.pid,
                        req.birth_ms,
                    )
                    .map(|_| ())
                    .map_err(|e| format!("{e:?}")),
                    "suspend" => app_commands::set_suspended(
                        app.elevated,
                        &app.sampler,
                        &router,
                        req.pid,
                        req.birth_ms,
                        true,
                    )
                    .map_err(|e| format!("{e:?}")),
                    "resume" => app_commands::set_suspended(
                        app.elevated,
                        &app.sampler,
                        &router,
                        req.pid,
                        req.birth_ms,
                        false,
                    )
                    .map_err(|e| format!("{e:?}")),
                    "priority" => {
                        let prio = match req.value.as_deref().unwrap_or("") {
                            "idle" => Priority::Idle,
                            "belowNormal" => Priority::BelowNormal,
                            "normal" => Priority::Normal,
                            "aboveNormal" => Priority::AboveNormal,
                            "high" => Priority::High,
                            "realtime" => Priority::Realtime,
                            other => return Err(format!("unknown priority: {other}")),
                        };
                        app_commands::set_priority(
                            app.elevated,
                            &app.sampler,
                            &router,
                            req.pid,
                            req.birth_ms,
                            prio,
                        )
                        .map(|_| ())
                        .map_err(|e| format!("{e:?}"))
                    }
                    "efficiency" => {
                        let on = match req.value.as_deref().unwrap_or("") {
                            "true" | "1" | "on" => true,
                            "false" | "0" | "off" => false,
                            other => return Err(format!("invalid boolean value: {other}")),
                        };
                        app_commands::set_efficiency_mode(
                            app.elevated,
                            &app.sampler,
                            &router,
                            req.pid,
                            req.birth_ms,
                            on,
                        )
                        .map_err(|e| format!("{e:?}"))
                    }
                    "io_priority" => {
                        let prio = match req.value.as_deref().unwrap_or("") {
                            "veryLow" => IoPriority::VeryLow,
                            "low" => IoPriority::Low,
                            "normal" => IoPriority::Normal,
                            other => return Err(format!("unknown io_priority: {other}")),
                        };
                        app_commands::set_io_priority(
                            app.elevated,
                            &app.sampler,
                            &router,
                            req.pid,
                            req.birth_ms,
                            prio,
                        )
                        .map_err(|e| format!("{e:?}"))
                    }
                    "memory_priority" => {
                        let prio = match req.value.as_deref().unwrap_or("") {
                            "veryLow" => MemoryPriority::VeryLow,
                            "low" => MemoryPriority::Low,
                            "medium" => MemoryPriority::Medium,
                            "belowNormal" => MemoryPriority::BelowNormal,
                            "normal" => MemoryPriority::Normal,
                            other => return Err(format!("unknown memory_priority: {other}")),
                        };
                        app_commands::set_memory_priority(
                            app.elevated,
                            &app.sampler,
                            &router,
                            req.pid,
                            req.birth_ms,
                            prio,
                        )
                        .map_err(|e| format!("{e:?}"))
                    }
                    "cpu_sets" => {
                        let sets = match req.value.as_deref().unwrap_or("") {
                            "all" => Processors::default(),
                            "performance" => {
                                let picked: Processors = argus_core::hardware::cpu_info()
                                    .threads
                                    .iter()
                                    .filter(|t| !t.efficient)
                                    .map(|t| (t.group, t.processor))
                                    .collect();
                                if picked.is_empty() {
                                    return Err("no performance cores available".to_owned());
                                }
                                picked
                            }
                            "efficient" => {
                                let picked: Processors = argus_core::hardware::cpu_info()
                                    .threads
                                    .iter()
                                    .filter(|t| t.efficient)
                                    .map(|t| (t.group, t.processor))
                                    .collect();
                                if picked.is_empty() {
                                    return Err("no efficiency cores available".to_owned());
                                }
                                picked
                            }
                            other => return Err(format!("unknown cpu_sets: {other}")),
                        };
                        let change = CoreChange {
                            sets: Some(sets),
                            affinity: None,
                        };
                        app_commands::set_cores(
                            app.elevated,
                            &app.sampler,
                            &router,
                            req.pid,
                            req.birth_ms,
                            &change,
                        )
                        .map(|_| ())
                        .map_err(|e| format!("{e:?}"))
                    }
                    other => Err(format!("unknown action: {other}")),
                }
            })
            .await;

            match res {
                Ok(Ok(())) => (200, "OK", r#"{"ok":true}"#.to_owned()),
                Ok(Err(e)) => (400, "Bad Request", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("POST", "/api/service/action") => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct ServiceActionReq {
                name: String,
                action: String,
            }
            let req: ServiceActionReq = match serde_json::from_slice(body) {
                Ok(r) => r,
                Err(e) => return (400, "Bad Request", json_error(&e.to_string())),
            };
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let res = tokio::task::spawn_blocking(move || {
                let action = match req.action.as_str() {
                    "start" => ServiceAction::Start,
                    "stop" => ServiceAction::Stop,
                    "restart" => ServiceAction::Restart,
                    other => return Err(format!("unknown service action: {other}")),
                };
                crate::commands::control_service(&host.app(), req.name, action)
                    .map_err(|e| format!("{e:?}"))
            })
            .await;

            match res {
                Ok(Ok(())) => (200, "OK", r#"{"ok":true}"#.to_owned()),
                Ok(Err(e)) => (400, "Bad Request", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/volumes") => {
            let vols = tokio::task::spawn_blocking(list_volumes)
                .await
                .unwrap_or_default();
            match serde_json::to_string(&vols) {
                Ok(j) => (200, "OK", j),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/launcher") => {
            let items = tokio::task::spawn_blocking(scan_launcher_items)
                .await
                .unwrap_or_default();
            match serde_json::to_string(&items) {
                Ok(j) => (200, "OK", j),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("POST", "/api/launcher/launch") => {
            #[derive(Deserialize)]
            struct LaunchReq {
                id: String,
            }
            let req: LaunchReq = match serde_json::from_slice(body) {
                Ok(r) => r,
                Err(e) => return (400, "Bad Request", json_error(&e.to_string())),
            };
            let res = tokio::task::spawn_blocking(move || launch_by_id(&req.id)).await;
            match res {
                Ok(Ok(())) => (200, "OK", r#"{"ok":true}"#.to_owned()),
                Ok(Err(e)) => (400, "Bad Request", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/tailscale/profiles") => {
            let res = tokio::task::spawn_blocking(list_tailscale_profiles).await;
            match res {
                Ok(Ok(resp)) => match serde_json::to_string(&resp) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Ok(Err(e)) => (500, "Internal Server Error", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("POST", "/api/tailscale/switch") => {
            #[derive(Deserialize)]
            struct SwitchReq {
                id: String,
            }
            let req: SwitchReq = match serde_json::from_slice(body) {
                Ok(r) => r,
                Err(e) => return (400, "Bad Request", json_error(&e.to_string())),
            };
            let target_id = req.id.trim().to_owned();
            if target_id.is_empty()
                || !target_id
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
            {
                return (400, "Bad Request", json_error("invalid profile id"));
            }

            let validate = tokio::task::spawn_blocking({
                let id_check = target_id.clone();
                move || -> Result<Option<TailscaleProfile>, String> {
                    let list = list_tailscale_profiles()?;
                    Ok(list.profiles.into_iter().find(|p| p.id == id_check))
                }
            })
            .await;

            let matched = match validate {
                Ok(Ok(Some(p))) => p,
                Ok(Ok(None)) => {
                    return (404, "Not Found", json_error("tailscale profile not found"));
                }
                Ok(Err(e)) => return (500, "Internal Server Error", json_error(&e)),
                Err(e) => return (500, "Internal Server Error", json_error(&e.to_string())),
            };

            let switch_id = target_id.clone();
            crate::async_runtime::spawn(async move {
                tokio::time::sleep(Duration::from_millis(250)).await;
                let _ = tokio::task::spawn_blocking(move || switch_tailscale_profile(&switch_id))
                    .await;
                tokio::time::sleep(Duration::from_millis(1200)).await;
                refresh();
            });

            let resp = serde_json::json!({
                "ok": true,
                "switchingTo": target_id,
                "tailnet": matched.tailnet,
            })
            .to_string();
            (200, "OK", resp)
        }
        ("GET", "/api/process/inspect") => {
            let Some(pid) = query_param(query, "pid").and_then(|s| s.parse::<u32>().ok()) else {
                return (400, "Bad Request", json_error("missing or invalid pid"));
            };
            let create_time = query_param(query, "createTime")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(0);
            let kind = match query_param(query, "kind").as_deref() {
                None | Some("handles") => argus_core::inspector::Kind::Handles,
                Some("files") => argus_core::inspector::Kind::Files,
                Some("modules") => argus_core::inspector::Kind::Modules,
                Some("threads") => argus_core::inspector::Kind::Threads,
                Some(other) => {
                    return (400, "Bad Request", json_error(&format!("unknown kind: {other}")));
                }
            };
            let limit = query_param(query, "limit")
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(800)
                .clamp(1, 5000);
            let req = argus_core::inspector::Request {
                pid,
                create_time: argus_core::ProcessBirthMs::from_raw(create_time),
                kind,
            };
            let res = tokio::task::spawn_blocking(move || argus_service::inspector::query(req)).await;
            match res {
                Ok(mut report) => {
                    let total_entries = report.entries.len();
                    let truncated = total_entries > limit;
                    if truncated {
                        report.entries.truncate(limit);
                    }
                    let out = serde_json::json!({
                        "request": report.request,
                        "entries": report.entries,
                        "totalEntries": total_entries,
                        "truncated": truncated,
                        "error": report.error,
                        "incomplete": report.incomplete,
                    });
                    (200, "OK", out.to_string())
                }
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("POST", "/api/connection/close") => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct CloseConnReq {
                local_address: String,
                local_port: u16,
                remote_address: String,
                remote_port: u16,
            }
            let req: CloseConnReq = match serde_json::from_slice(body) {
                Ok(r) => r,
                Err(e) => return (400, "Bad Request", json_error(&e.to_string())),
            };
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let res = tokio::task::spawn_blocking(move || {
                crate::commands::close_connection(
                    &host.app(),
                    req.local_address,
                    req.local_port,
                    req.remote_address,
                    req.remote_port,
                )
                .map_err(|e| format!("{e:?}"))
            })
            .await;
            match res {
                Ok(Ok(())) => (200, "OK", r#"{"ok":true}"#.to_owned()),
                Ok(Err(e)) => (400, "Bad Request", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/disk/details") => {
            let Some(index) = query_param(query, "index").and_then(|s| s.parse::<u32>().ok()) else {
                return (400, "Bad Request", json_error("missing or invalid index"));
            };
            let res = tokio::task::spawn_blocking(move || crate::commands::disk_details(index)).await;
            match res {
                Ok(details) => match serde_json::to_string(&details) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/startup") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let res = tokio::task::spawn_blocking(move || crate::commands::list_startup(&host.app())).await;
            match res {
                Ok(items) => match serde_json::to_string(&items) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("POST", "/api/startup/action") => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct StartupActionReq {
                id: String,
                action: String,
                enabled: Option<bool>,
            }
            let req: StartupActionReq = match serde_json::from_slice(body) {
                Ok(r) => r,
                Err(e) => return (400, "Bad Request", json_error(&e.to_string())),
            };
            let res = tokio::task::spawn_blocking(move || match req.action.as_str() {
                "toggle" | "enable" | "disable" => {
                    let enabled = match req.action.as_str() {
                        "enable" => true,
                        "disable" => false,
                        _ => req.enabled.unwrap_or(true),
                    };
                    crate::commands::set_startup_enabled(req.id, enabled)
                        .map_err(|e| format!("{e:?}"))
                }
                "delete" => crate::commands::delete_startup_item(req.id)
                    .map_err(|e| format!("{e:?}")),
                other => Err(format!("unknown startup action: {other}")),
            })
            .await;
            match res {
                Ok(Ok(())) => (200, "OK", r#"{"ok":true}"#.to_owned()),
                Ok(Err(e)) => (400, "Bad Request", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/history/range") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let res = tokio::task::spawn_blocking(move || {
                crate::commands::history_range(host.history_dir())
            })
            .await;
            match res {
                Ok(Some((first, last))) => (
                    200,
                    "OK",
                    serde_json::json!({ "available": true, "first": first, "last": last }).to_string(),
                ),
                Ok(None) => (200, "OK", r#"{"available":false}"#.to_owned()),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/history/channels") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            let to = query_param(query, "to")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(now_ms);
            let from = query_param(query, "from")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(to - 3_600_000);
            let res = tokio::task::spawn_blocking(move || {
                crate::commands::history_channels(host.history_dir(), from, to)
            })
            .await;
            match res {
                Ok(channels) => match serde_json::to_string(&channels) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/history/points") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            let to = query_param(query, "to")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(now_ms);
            let from = query_param(query, "from")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(to - 3_600_000);
            let req_bucket = query_param(query, "bucket")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(((to - from).max(60_000) / 120).max(1_000));
            let bucket = argus_core::history::SERIES_BUCKETS_MS
                .iter()
                .copied()
                .min_by_key(|b| (*b - req_bucket).abs())
                .unwrap_or(60_000);
            let keys: Vec<String> = query_param(query, "keys")
                .map(|s| {
                    s.split(',')
                        .map(str::trim)
                        .filter(|k| !k.is_empty())
                        .map(str::to_owned)
                        .collect()
                })
                .filter(|v: &Vec<String>| !v.is_empty())
                .unwrap_or_else(|| {
                    vec![
                        "cpu".into(),
                        "memUsed".into(),
                        "memTotal".into(),
                        "gpu".into(),
                        "diskRead".into(),
                        "diskWrite".into(),
                        "netReceive".into(),
                        "netSend".into(),
                    ]
                });
            let res = tokio::task::spawn_blocking(move || {
                crate::commands::history_points(host.history_dir(), from, to, bucket, from, keys)
            })
            .await;
            match res {
                Ok(series) => match serde_json::to_string(&series) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        ("GET", "/api/history/table") => {
            let Some(host) = hub().host.read().unwrap().clone() else {
                return (503, "Service Unavailable", r#"{"error":"host unavailable"}"#.to_owned());
            };
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            let to = query_param(query, "to")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(now_ms);
            let from = query_param(query, "from")
                .and_then(|s| s.parse::<i64>().ok())
                .unwrap_or(to - 3_600_000);
            let trend = query_param(query, "trend").unwrap_or_else(|| "cpu".to_owned());
            let res = tokio::task::spawn_blocking(move || {
                crate::commands::history_table(host.history_dir(), from, to, trend, 60)
            })
            .await;
            match res {
                Ok(Ok(table)) => match serde_json::to_string(&table) {
                    Ok(j) => (200, "OK", j),
                    Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
                },
                Ok(Err(e)) => (400, "Bad Request", json_error(&e)),
                Err(e) => (500, "Internal Server Error", json_error(&e.to_string())),
            }
        }
        _ => (404, "Not Found", r#"{"error":"not found"}"#.to_owned()),
    }
}

fn json_error(msg: &str) -> String {
    serde_json::json!({ "error": msg }).to_string()
}

fn verify_token(
    expected: &str,
    query: &str,
    auth_header: Option<&str>,
    custom_header: Option<&str>,
) -> bool {
    if expected.is_empty() {
        return false;
    }
    if let Some(h) = custom_header {
        if constant_time_eq(h.as_bytes(), expected.as_bytes()) {
            return true;
        }
    }
    if let Some(h) = auth_header {
        if let Some(bearer) = h.strip_prefix("Bearer ").or_else(|| h.strip_prefix("bearer ")) {
            if constant_time_eq(bearer.trim().as_bytes(), expected.as_bytes()) {
                return true;
            }
        }
    }
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == "token" && constant_time_eq(v.as_bytes(), expected.as_bytes()) {
                return true;
            }
        }
    }
    false
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

async fn write_json_response(
    mut stream: TcpStream,
    status: u16,
    reason: &str,
    body: &str,
) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body.as_bytes()).await?;
    stream.flush().await
}

async fn write_png_response(mut stream: TcpStream, body: &[u8]) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct LauncherItem {
    id: String,
    name: String,
    category: String,
    source: &'static str,
}

#[derive(Clone, Debug)]
struct LauncherTarget {
    path: String,
    args: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CustomLauncherEntry {
    name: String,
    path: String,
    args: Option<String>,
}

static LAUNCHER_CACHE: OnceLock<RwLock<HashMap<String, LauncherTarget>>> = OnceLock::new();
static LAUNCHER_ICONS: OnceLock<RwLock<HashMap<String, Arc<[u8]>>>> = OnceLock::new();

fn launcher_cache() -> &'static RwLock<HashMap<String, LauncherTarget>> {
    LAUNCHER_CACHE.get_or_init(|| RwLock::new(HashMap::new()))
}

fn launcher_icons() -> &'static RwLock<HashMap<String, Arc<[u8]>>> {
    LAUNCHER_ICONS.get_or_init(|| RwLock::new(HashMap::new()))
}

fn stable_id(input: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for b in input.as_bytes() {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{hash:016x}")
}

fn scan_launcher_items() -> Vec<LauncherItem> {
    let mut items = Vec::new();
    let mut targets = HashMap::new();
    let mut seen_names = std::collections::HashSet::new();

    // Custom entries from <remote>/launcher.json if present.
    if let Some(cfg_path) = hub().config_path.read().unwrap().as_ref()
        && let Some(dir) = cfg_path.parent()
    {
        let custom_path = dir.join("launcher.json");
        if let Ok(raw) = std::fs::read_to_string(&custom_path)
            && let Ok(entries) = serde_json::from_str::<Vec<CustomLauncherEntry>>(&raw)
        {
            for e in entries {
                if e.name.trim().is_empty() || e.path.trim().is_empty() {
                    continue;
                }
                let id = stable_id(&format!("custom:{}", e.path));
                targets.insert(
                    id.clone(),
                    LauncherTarget {
                        path: e.path,
                        args: e.args,
                    },
                );
                seen_names.insert(e.name.to_ascii_lowercase());
                items.push(LauncherItem {
                    id,
                    name: e.name,
                    category: "カスタム".to_owned(),
                    source: "custom",
                });
            }
        }
    }

    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(pd) = std::env::var("ProgramData") {
        roots.push(PathBuf::from(pd).join("Microsoft\\Windows\\Start Menu\\Programs"));
    }
    if let Ok(ad) = std::env::var("APPDATA") {
        roots.push(PathBuf::from(ad).join("Microsoft\\Windows\\Start Menu\\Programs"));
    }

    for root in roots {
        collect_shortcuts(&root, &root, 0, &mut items, &mut targets, &mut seen_names);
    }

    items.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
    *launcher_cache().write().unwrap() = targets;
    items
}

fn collect_shortcuts(
    root: &Path,
    dir: &Path,
    depth: usize,
    items: &mut Vec<LauncherItem>,
    targets: &mut HashMap<String, LauncherTarget>,
    seen_names: &mut std::collections::HashSet<String>,
) {
    if depth > 4 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_shortcuts(root, &path, depth + 1, items, targets, seen_names);
            continue;
        }
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_default();
        if ext != "lnk" && ext != "url" {
            continue;
        }
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        let lower = stem.to_ascii_lowercase();
        if lower.contains("uninstall") || stem.contains("アンインストール") {
            continue;
        }
        if !seen_names.insert(lower) {
            continue;
        }
        let category = path
            .parent()
            .and_then(|p| p.strip_prefix(root).ok())
            .and_then(|rel| rel.components().next())
            .and_then(|c| c.as_os_str().to_str())
            .unwrap_or("アプリ")
            .to_owned();
        let path_str = path.to_string_lossy().into_owned();
        let id = stable_id(&path_str);
        targets.insert(
            id.clone(),
            LauncherTarget {
                path: path_str,
                args: None,
            },
        );
        items.push(LauncherItem {
            id,
            name: stem.to_owned(),
            category,
            source: "startMenu",
        });
    }
}

async fn load_launcher_icon(id: String) -> Option<Arc<[u8]>> {
    if let Some(cached) = launcher_icons().read().unwrap().get(&id).cloned() {
        return Some(cached);
    }
    let target = {
        let cache = launcher_cache().read().unwrap();
        cache.get(&id).cloned()
    };
    let target = match target {
        Some(t) => t,
        None => {
            let _ = tokio::task::spawn_blocking(scan_launcher_items).await;
            launcher_cache().read().unwrap().get(&id).cloned()?
        }
    };

    let png = tokio::task::spawn_blocking(move || {
        #[cfg(windows)]
        {
            use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
            let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
            let out = argus_core::meta::extract_icon_png(&target.path);
            if hr.is_ok() {
                unsafe { CoUninitialize() };
            }
            out
        }
        #[cfg(not(windows))]
        {
            let _ = target;
            None
        }
    })
    .await
    .ok()
    .flatten()?;

    let arc: Arc<[u8]> = png.into();
    let mut icons = launcher_icons().write().unwrap();
    if icons.len() > 256 {
        icons.clear();
    }
    icons.insert(id, arc.clone());
    Some(arc)
}

fn launch_by_id(id: &str) -> Result<(), String> {
    let target = launcher_cache()
        .read()
        .unwrap()
        .get(id)
        .cloned()
        .or_else(|| {
            scan_launcher_items();
            launcher_cache().read().unwrap().get(id).cloned()
        })
        .ok_or_else(|| "launcher item not found".to_owned())?;

    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        use windows::Win32::UI::Shell::ShellExecuteW;
        use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
        use windows::core::PCWSTR;

        let op: Vec<u16> = std::ffi::OsStr::new("open\0").encode_wide().collect();
        let file: Vec<u16> = std::ffi::OsStr::new(&target.path)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let args_wide: Option<Vec<u16>> = target.args.as_deref().map(|a| {
            std::ffi::OsStr::new(a)
                .encode_wide()
                .chain(std::iter::once(0))
                .collect()
        });
        let args_ptr = args_wide
            .as_ref()
            .map_or(PCWSTR::null(), |v| PCWSTR(v.as_ptr()));

        let res = unsafe {
            ShellExecuteW(
                None,
                PCWSTR(op.as_ptr()),
                PCWSTR(file.as_ptr()),
                args_ptr,
                PCWSTR::null(),
                SW_SHOWNORMAL,
            )
        };
        if (res.0 as isize) <= 32 {
            return Err(format!("ShellExecuteW failed (code {})", res.0 as isize));
        }
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let _ = target;
        Err("unsupported platform".to_owned())
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct VolumeInfo {
    drive: String,
    label: String,
    file_system: String,
    total_bytes: u64,
    free_bytes: u64,
    used_bytes: u64,
    drive_type: &'static str,
}

fn list_volumes() -> Vec<VolumeInfo> {
    #[cfg(windows)]
    {
        use windows::Win32::Storage::FileSystem::{
            GetDiskFreeSpaceExW, GetDriveTypeW, GetLogicalDriveStringsW, GetVolumeInformationW,
        };
        use windows::core::PCWSTR;

        let needed = unsafe { GetLogicalDriveStringsW(None) };
        if needed == 0 {
            return Vec::new();
        }
        let mut buf = vec![0u16; needed as usize + 1];
        let written = unsafe { GetLogicalDriveStringsW(Some(&mut buf)) };
        if written == 0 {
            return Vec::new();
        }

        let mut out = Vec::new();
        for slice in buf[..written as usize].split(|&c| c == 0) {
            if slice.is_empty() {
                continue;
            }
            let mut root_wide = slice.to_vec();
            root_wide.push(0);
            let dtype = unsafe { GetDriveTypeW(PCWSTR(root_wide.as_ptr())) };
            let drive_type = match dtype {
                3 => "fixed",
                2 => "removable",
                _ => continue,
            };

            let mut free_avail: u64 = 0;
            let mut total: u64 = 0;
            let mut total_free: u64 = 0;
            let ok_space = unsafe {
                GetDiskFreeSpaceExW(
                    PCWSTR(root_wide.as_ptr()),
                    Some(&mut free_avail),
                    Some(&mut total),
                    Some(&mut total_free),
                )
            }
            .is_ok();
            if !ok_space || total == 0 {
                continue;
            }

            let mut label_buf = [0u16; 260];
            let mut fs_buf = [0u16; 64];
            let _ = unsafe {
                GetVolumeInformationW(
                    PCWSTR(root_wide.as_ptr()),
                    Some(&mut label_buf),
                    None,
                    None,
                    None,
                    Some(&mut fs_buf),
                )
            };

            let label_len = label_buf.iter().position(|&c| c == 0).unwrap_or(0);
            let fs_len = fs_buf.iter().position(|&c| c == 0).unwrap_or(0);
            let drive_raw = String::from_utf16_lossy(slice);
            let drive = drive_raw.trim_end_matches('\\').to_owned();

            out.push(VolumeInfo {
                drive,
                label: String::from_utf16_lossy(&label_buf[..label_len]),
                file_system: String::from_utf16_lossy(&fs_buf[..fs_len]),
                total_bytes: total,
                free_bytes: free_avail,
                used_bytes: total.saturating_sub(free_avail),
                drive_type,
            });
        }
        out
    }
    #[cfg(not(windows))]
    {
        Vec::new()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct TailscaleProfile {
    id: String,
    #[serde(default)]
    nickname: String,
    #[serde(default)]
    tailnet: String,
    #[serde(default)]
    account: String,
    #[serde(default)]
    selected: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct TailscaleProfilesResponse {
    available: bool,
    current_ip: Option<String>,
    profiles: Vec<TailscaleProfile>,
}

fn resolve_tailscale_exe() -> PathBuf {
    #[cfg(windows)]
    {
        if let Some(pf) = std::env::var_os("ProgramFiles") {
            let p = PathBuf::from(pf).join("Tailscale").join("tailscale.exe");
            if p.is_file() {
                return p;
            }
        }
        if let Some(pf86) = std::env::var_os("ProgramFiles(x86)") {
            let p = PathBuf::from(pf86).join("Tailscale").join("tailscale.exe");
            if p.is_file() {
                return p;
            }
        }
        if let Some(local) = std::env::var_os("LocalAppData") {
            let p = PathBuf::from(local).join("Tailscale").join("tailscale.exe");
            if p.is_file() {
                return p;
            }
        }
    }
    PathBuf::from("tailscale")
}

fn tailscale_command() -> std::process::Command {
    let exe = resolve_tailscale_exe();
    let mut cmd = std::process::Command::new(exe);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

fn list_tailscale_profiles() -> Result<TailscaleProfilesResponse, String> {
    let mut cmd = tailscale_command();
    cmd.args(["switch", "--list", "--json"]);
    let output = cmd
        .output()
        .map_err(|e| format!("failed to run tailscale CLI: {e}"))?;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_owned();
        return Err(if err.is_empty() {
            "tailscale switch --list failed".to_owned()
        } else {
            err
        });
    }
    let profiles: Vec<TailscaleProfile> = serde_json::from_slice(&output.stdout)
        .map_err(|e| format!("failed to parse tailscale profiles: {e}"))?;
    let current_ip = detect_tailscale_ip();
    *hub().tailscale_ip.write().unwrap() = current_ip.clone();
    Ok(TailscaleProfilesResponse {
        available: true,
        current_ip,
        profiles,
    })
}

fn switch_tailscale_profile(id: &str) -> Result<(), String> {
    let mut cmd = tailscale_command();
    cmd.args(["switch", id]);
    let output = cmd
        .output()
        .map_err(|e| format!("failed to run tailscale switch: {e}"))?;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_owned();
        return Err(if err.is_empty() {
            format!("tailscale switch {id} failed")
        } else {
            err
        });
    }
    Ok(())
}
