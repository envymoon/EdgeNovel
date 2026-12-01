//! The local AI engine. A llama-server process managed as a child, spoken to
//! over loopback HTTP — deliberately not a compiled-in binding: the engine
//! updates independently of the app, crashes without taking the reader down,
//! and is swappable for anything speaking the same API (on Android it will be
//! the same llama.cpp behind a different launcher). iOS allows no child
//! processes, so there the same server runs on a thread ([`crate::engine_thread`])
//! and is spoken to the same way.
//!
//! The model only ever gets closed tasks: bounded input, bounded output, a
//! verifiable shape. Free generation is not on the menu.

use crate::api::book::{self, SearchHit};
use crate::frb_generated::StreamSink;
use novel_core::chunk;
use serde_json::{json, Value};
use std::ffi::OsStr;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
#[cfg(not(in_process_engine))]
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

/// The chat model answers here; the embedder, a separate llama-server with a
/// separate model, answers next door. One process cannot serve two models, and
/// the embedder is small enough (~50 MB) that keeping both up costs nothing.
const PORT: u16 = 8737;
const EMBED_PORT: u16 = 8738;

#[cfg(windows)]
const ENGINE_EXE: &str = "llama-server.exe";
#[cfg(not(windows))]
const ENGINE_EXE: &str = "llama-server";

/// A running engine: a child process, or on iOS (and a Mac) a thread of this one.
#[cfg(not(in_process_engine))]
type Engine = Child;
#[cfg(in_process_engine)]
type Engine = crate::engine_thread::Engine;

static AI_DIR: OnceLock<PathBuf> = OnceLock::new();
/// One flag per long-running pass. Enrichment and indexing are different
/// features on different models; a shared flag would let stopping one kill the
/// other halfway through a chapter.
static CANCEL: AtomicBool = AtomicBool::new(false);
static CANCEL_INDEX: AtomicBool = AtomicBool::new(false);

/// Cross-platform policy passed in by the Flutter layer. The UI owns persistence;
/// Rust owns the actual inference knobs. Keeping this contract free of Windows,
/// Android, or iOS types lets every platform feed the same queue later.
#[derive(Debug, Clone)]
pub struct AiRuntimeConfig {
    /// 0 = quiet, 1 = balanced, 2 = fast.
    pub mode: u8,
    /// 0 = automatic, 1 = CPU only, 2 = GPU preferred.
    pub backend: u8,
    /// Zero lets the engine choose a profile-derived ceiling.
    pub thread_limit: u32,
    /// 0 = conservative, 1 = balanced, 2 = performance.
    pub thermal_bias: u8,
    /// Zero when the platform adapter cannot report physical memory.
    pub total_memory_mb: u64,
}

impl Default for AiRuntimeConfig {
    fn default() -> Self {
        Self {
            mode: 0,
            backend: 0,
            thread_limit: 0,
            thermal_bias: 1,
            total_memory_mb: 0,
        }
    }
}

fn runtime_config() -> &'static Mutex<AiRuntimeConfig> {
    static C: OnceLock<Mutex<AiRuntimeConfig>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(AiRuntimeConfig::default()))
}

/// The reader chose 仅 CPU. Every local engine honours it, not just this one.
pub(crate) fn cpu_only() -> bool {
    runtime_config().lock().unwrap().backend == 1
}

pub fn set_ai_runtime_config(
    mode: u8,
    backend: u8,
    thread_limit: u32,
    thermal_bias: u8,
    total_memory_mb: u64,
) {
    *runtime_config().lock().unwrap() = AiRuntimeConfig {
        mode: mode.min(2),
        backend: backend.min(2),
        thread_limit: thread_limit.min(64),
        thermal_bias: thermal_bias.min(2),
        total_memory_mb,
    };
}

/// Platform facts used by the shared queue controller. Android and iOS will
/// provide these through their native adapters; Windows is implemented here so
/// the policy can be exercised before the mobile shells exist.
#[derive(Debug, Clone)]
pub struct AiDeviceState {
    pub platform: String,
    pub charging: Option<bool>,
    pub battery_percent: Option<u8>,
    pub idle_seconds: Option<u32>,
    pub logical_cores: u32,
    pub total_memory_mb: Option<u64>,
    /// Windows has no dependable system-wide thermal state API. Mobile adapters
    /// will report nominal/fair/serious/critical here.
    pub thermal_state: String,
}

#[cfg(windows)]
#[repr(C)]
struct SystemPowerStatus {
    ac_line_status: u8,
    battery_flag: u8,
    battery_life_percent: u8,
    system_status_flag: u8,
    battery_life_time: u32,
    battery_full_life_time: u32,
}

#[cfg(windows)]
#[repr(C)]
struct LastInputInfo {
    cb_size: u32,
    dw_time: u32,
}

#[cfg(windows)]
#[repr(C)]
struct MemoryStatusEx {
    dw_length: u32,
    dw_memory_load: u32,
    ull_total_phys: u64,
    ull_avail_phys: u64,
    ull_total_page_file: u64,
    ull_avail_page_file: u64,
    ull_total_virtual: u64,
    ull_avail_virtual: u64,
    ull_avail_extended_virtual: u64,
}

#[cfg(windows)]
#[link(name = "kernel32")]
extern "system" {
    fn GetSystemPowerStatus(status: *mut SystemPowerStatus) -> i32;
    fn GetTickCount() -> u32;
    fn GlobalMemoryStatusEx(status: *mut MemoryStatusEx) -> i32;
}

#[cfg(windows)]
#[link(name = "user32")]
extern "system" {
    fn GetLastInputInfo(info: *mut LastInputInfo) -> i32;
}

pub fn ai_device_state() -> AiDeviceState {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get() as u32)
        .unwrap_or(1);

    #[cfg(windows)]
    {
        let mut power = SystemPowerStatus {
            ac_line_status: 255,
            battery_flag: 255,
            battery_life_percent: 255,
            system_status_flag: 0,
            battery_life_time: 0,
            battery_full_life_time: 0,
        };
        let power_ok = unsafe { GetSystemPowerStatus(&mut power) } != 0;
        let no_battery = power_ok && power.battery_flag & 128 != 0;
        let charging = if !power_ok || no_battery || power.ac_line_status == 255 {
            None
        } else {
            Some(power.ac_line_status == 1)
        };
        let battery_percent = if !power_ok || no_battery || power.battery_life_percent == 255 {
            None
        } else {
            Some(power.battery_life_percent.min(100))
        };

        let mut input = LastInputInfo {
            cb_size: std::mem::size_of::<LastInputInfo>() as u32,
            dw_time: 0,
        };
        let idle_seconds = if unsafe { GetLastInputInfo(&mut input) } != 0 {
            let tick = unsafe { GetTickCount() };
            Some(tick.wrapping_sub(input.dw_time) / 1000)
        } else {
            None
        };

        let mut memory = MemoryStatusEx {
            dw_length: std::mem::size_of::<MemoryStatusEx>() as u32,
            dw_memory_load: 0,
            ull_total_phys: 0,
            ull_avail_phys: 0,
            ull_total_page_file: 0,
            ull_avail_page_file: 0,
            ull_total_virtual: 0,
            ull_avail_virtual: 0,
            ull_avail_extended_virtual: 0,
        };
        let total_memory_mb = if unsafe { GlobalMemoryStatusEx(&mut memory) } != 0 {
            Some(memory.ull_total_phys / 1024 / 1024)
        } else {
            None
        };

        return AiDeviceState {
            platform: "windows".into(),
            charging,
            battery_percent,
            idle_seconds,
            logical_cores: cores,
            total_memory_mb,
            thermal_state: "unavailable".into(),
        };
    }

    #[cfg(not(windows))]
    AiDeviceState {
        platform: std::env::consts::OS.into(),
        charging: None,
        battery_percent: None,
        idle_seconds: None,
        logical_cores: cores,
        total_memory_mb: None,
        thermal_state: "unavailable".into(),
    }
}

fn engine_child() -> &'static Mutex<Option<Engine>> {
    static C: OnceLock<Mutex<Option<Engine>>> = OnceLock::new();
    C.get_or_init(Default::default)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ChatEngineState {
    context: u32,
    slots: u32,
    kv_cache: &'static str,
}

fn engine_state() -> &'static Mutex<Option<ChatEngineState>> {
    static C: OnceLock<Mutex<Option<ChatEngineState>>> = OnceLock::new();
    C.get_or_init(Default::default)
}

fn embed_child() -> &'static Mutex<Option<Engine>> {
    static C: OnceLock<Mutex<Option<Engine>>> = OnceLock::new();
    C.get_or_init(Default::default)
}

/// Called once at startup with `<app-support>/ai`. Engine binaries and model
/// weights live there; the user can also drop files in by hand.
pub fn init_ai(dir: String) -> Result<(), String> {
    let p = PathBuf::from(dir);
    std::fs::create_dir_all(&p).map_err(|e| format!("建 AI 目录失败: {e}"))?;
    let _ = AI_DIR.set(p);
    Ok(())
}

fn ai_dir() -> Result<&'static Path, String> {
    AI_DIR
        .get()
        .map(|p| p.as_path())
        .ok_or_else(|| "AI 目录未初始化".into())
}

/// The engine zip extracts with its own layout; search shallowly instead of
/// assuming one.
fn find_engine(dir: &Path) -> Option<PathBuf> {
    #[cfg(target_os = "android")]
    {
        let _ = dir;
        return crate::android_engine::executable();
    }
    // Compiled into the app: there is no file to find, only an iOS too old for it.
    #[cfg(in_process_engine)]
    return crate::engine_thread::supported().then(|| dir.to_path_buf());
    #[cfg(not(any(target_os = "android", in_process_engine)))]
    {
        fn walk(dir: &Path, depth: u32) -> Option<PathBuf> {
            let entries = std::fs::read_dir(dir).ok()?;
            let mut dirs = Vec::new();
            for e in entries.flatten() {
                let p = e.path();
                if p.is_file() && p.file_name().is_some_and(|n| n == ENGINE_EXE) {
                    return Some(p);
                }
                if p.is_dir() {
                    dirs.push(p);
                }
            }
            if depth == 0 {
                return None;
            }
            dirs.into_iter().find_map(|d| walk(&d, depth - 1))
        }
        walk(dir, 2)
    }
}

/// Which .gguf is which. The embedder names itself (bge / embed / gte / e5) —
/// so the user drops two files into one folder and nothing needs configuring.
fn is_embed_model(p: &Path) -> bool {
    let n = p
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase();
    ["bge", "embed", "gte", "e5-"].iter().any(|k| n.contains(k))
}

/// First matching .gguf in the AI directory, by name for determinism.
fn find_gguf(dir: &Path, embed: bool) -> Option<PathBuf> {
    let mut models: Vec<PathBuf> = std::fs::read_dir(dir)
        .ok()?
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.extension()
                .is_some_and(|x| x.eq_ignore_ascii_case("gguf"))
        })
        .filter(|p| is_embed_model(p) == embed)
        .collect();
    models.sort();
    models.into_iter().next()
}

fn find_model(dir: &Path) -> Option<PathBuf> {
    find_gguf(dir, false)
}

#[derive(Debug, Clone)]
pub struct AiStatus {
    pub dir: String,
    pub engine: bool,
    pub model: Option<String>,
    /// The embedding model, installed separately: semantic search needs it,
    /// summaries and moods do not. Absent is a normal state, not an error.
    pub embed_model: Option<String>,
    /// Bytes on disk, so the page offering to delete something can say what it
    /// is worth deleting.
    pub engine_bytes: i64,
    pub model_bytes: i64,
    pub embed_bytes: i64,
    pub running: bool,
}

fn file_bytes(p: Option<PathBuf>) -> i64 {
    p.and_then(|p| std::fs::metadata(p).ok())
        .map(|m| m.len() as i64)
        .unwrap_or(0)
}

/// Engine files only. Model downloads, rollback copies and their tiny records
/// share this directory, but deleting llama.cpp must never erase them.
fn is_engine_entry(p: &Path) -> bool {
    let name = p
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase();
    !p.extension()
        .is_some_and(|x| x.eq_ignore_ascii_case("gguf"))
        && !name.starts_with(".novel-")
        && !name.starts_with("novel-chat-")
        && !name.starts_with("novel-embed-")
}

fn engine_files(dir: &Path) -> Vec<PathBuf> {
    std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| is_engine_entry(p))
        .collect()
}

#[cfg(test)]
mod engine_file_tests {
    use super::is_engine_entry;
    use std::path::Path;

    #[test]
    fn engine_delete_filter_preserves_models_and_rollback_data() {
        assert!(is_engine_entry(Path::new("llama-server.exe")));
        assert!(is_engine_entry(Path::new("ggml-vulkan.dll")));
        assert!(!is_engine_entry(Path::new("Qwen3-0.6B-Q8_0.gguf")));
        assert!(!is_engine_entry(Path::new(
            "novel-chat-previous.gguf.rollback"
        )));
        assert!(!is_engine_entry(Path::new(".novel-chat-model.json")));
        assert!(!is_engine_entry(Path::new(
            "novel-embed-current.gguf.download"
        )));
    }
}

fn dir_bytes(p: &Path) -> i64 {
    if p.is_file() {
        return std::fs::metadata(p).map(|m| m.len() as i64).unwrap_or(0);
    }
    std::fs::read_dir(p)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| dir_bytes(&e.path()))
        .sum()
}

pub fn ai_status() -> Result<AiStatus, String> {
    let dir = ai_dir()?;
    let engine = find_engine(dir).is_some();
    let model = find_model(dir);
    let embed = find_gguf(dir, true);
    let running = engine
        && ((model.is_some() && health(PORT)) || (embed.is_some() && health(EMBED_PORT)));
    Ok(AiStatus {
        dir: dir.display().to_string(),
        engine,
        model: model
            .as_ref()
            .and_then(|p| p.file_stem().map(|s| s.to_string_lossy().into_owned())),
        embed_model: embed
            .as_ref()
            .and_then(|p| p.file_stem().map(|s| s.to_string_lossy().into_owned())),
        engine_bytes: engine_files(dir).iter().map(|p| dir_bytes(p)).sum(),
        model_bytes: file_bytes(model),
        embed_bytes: file_bytes(embed),
        running,
    })
}

/// Delete an installed model. The engine holds the file open while it runs, so
/// stop it first — on Windows the delete simply fails otherwise.
///
/// Vectors already computed are left alone: they are still correct, and
/// re-installing the same model makes them usable again without re-indexing.
pub fn delete_model(embed: bool) -> Result<(), String> {
    let path = find_gguf(ai_dir()?, embed).ok_or("模型未安装")?;
    stop_ai();
    std::fs::remove_file(&path).map_err(|e| format!("删除失败: {e}"))
}

/// Delete the engine: the binary and everything that shipped with it, but never
/// a model — those are separate downloads with separate delete buttons.
pub fn delete_engine() -> Result<(), String> {
    #[cfg(target_os = "android")]
    return Err("安卓推理引擎随应用安装，不能单独删除".into());
    #[cfg(in_process_engine)]
    return Err("推理引擎随应用安装，不能单独删除".into());
    #[cfg(not(any(target_os = "android", in_process_engine)))]
    {
        let dir = ai_dir()?;
        stop_ai();
        for p in engine_files(dir) {
            let r = if p.is_dir() {
                std::fs::remove_dir_all(&p)
            } else {
                std::fs::remove_file(&p)
            };
            r.map_err(|e| format!("删除失败: {e}"))?;
        }
        Ok(())
    }
}

fn health(port: u16) -> bool {
    // Fast loopback pre-check: on Windows, a closed localhost port takes ~2s
    // with the default 2s connect_timeout, which stalls UI status checks.
    // A listening loopback server completes TCP handshake in <1ms.
    if TcpStream::connect_timeout(
        &([127, 0, 0, 1], port).into(),
        Duration::from_millis(120),
    )
    .is_err()
    {
        return false;
    }
    // /health and /v1/models are public in llama.cpp. Use a protected endpoint
    // on phones so a different llama-server instance cannot be reused.
    let path = if cfg!(any(target_os = "android", in_process_engine)) {
        "/props"
    } else {
        "/health"
    };
    matches!(http(port, "GET", path, None, 2), Ok((200, _)))
}

/// Bring an engine up if it is not already answering. An orphan from a previous
/// run that still holds the port is an engine, not an error — reuse it.
///
/// Both models come up the same way; only the model file and a couple of flags
/// differ, so the spawn lives in one place and the callers say what they need.
///
/// `waiting` is called once a second while the model loads, with the seconds
/// spent so far. A cold load off a spinning disk can take most of a minute, and
/// a caller that cannot say anything during it looks hung.
#[cfg(not(target_os = "android"))]
fn ensure(
    port: u16,
    slot: &'static Mutex<Option<Engine>>,
    model: PathBuf,
    extra: &[&str],
    waiting: impl FnMut(u32),
) -> Result<(), String> {
    ensure_on(port, slot, model, extra, waiting)
}

/// Android: on the GPU (Vulkan) unless the reader chose 仅 CPU; an engine that
/// will not come up there comes up on the CPU, and so does every engine after
/// it this run ([`crate::android_engine::mark_gpu_failed`]).
#[cfg(target_os = "android")]
fn ensure(
    port: u16,
    slot: &'static Mutex<Option<Engine>>,
    model: PathBuf,
    extra: &[&str],
    startup_generation: u64,
    mut waiting: impl FnMut(u32),
) -> Result<(), String> {
    let gpu = crate::android_engine::use_gpu();
    let first = ensure_on(port, slot, model.clone(), extra, startup_generation, gpu, &mut waiting);
    if first.is_ok() || !gpu || crate::android_engine::generation() != startup_generation {
        return first;
    }
    crate::android_engine::mark_gpu_failed();
    if let Some(mut child) = slot.lock().unwrap().take() {
        let _ = child.kill();
        let _ = child.wait();
    }
    ensure_on(port, slot, model, extra, startup_generation, false, &mut waiting)
}

/// Android: an engine on the GPU that crashed under a request — a driver that
/// loads the model but cannot run it — moves every engine to the CPU. Killed
/// for memory, or by us, it is SIGKILL and says nothing about the GPU.
#[cfg(target_os = "android")]
fn note_crash(slot: &Mutex<Option<Engine>>) {
    use std::os::unix::process::ExitStatusExt;
    let Some(status) = slot.lock().unwrap().as_mut().and_then(|c| c.try_wait().ok().flatten()) else {
        return;
    };
    let crashed = matches!(
        status.signal(),
        Some(libc::SIGSEGV | libc::SIGBUS | libc::SIGILL | libc::SIGABRT | libc::SIGFPE)
    );
    if crashed && crate::android_engine::use_gpu() {
        crate::android_engine::mark_gpu_failed();
    }
}

fn ensure_on(
    port: u16,
    slot: &'static Mutex<Option<Engine>>,
    model: PathBuf,
    extra: &[&str],
    #[cfg(target_os = "android")] startup_generation: u64,
    #[cfg(target_os = "android")] gpu: bool,
    mut waiting: impl FnMut(u32),
) -> Result<(), String> {
    #[cfg(target_os = "android")]
    if crate::android_engine::generation() != startup_generation {
        return Err("引擎启动已取消".into());
    }
    if health(port) {
        return Ok(());
    }
    let dir = ai_dir()?;
    let exe = find_engine(dir).ok_or("引擎未安装")?;

    // The model and prompts stay identical between profiles. Only scheduling
    // pressure changes, so quiet mode never buys comfort by degrading results.
    let config = runtime_config().lock().unwrap().clone();
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4);
    let profile_threads = match config.mode {
        0 => 2,
        1 => (cores / 2).clamp(2, 8),
        _ => cores.saturating_sub(1).clamp(2, 16),
    };
    let mut threads = if config.thread_limit == 0 {
        profile_threads
    } else {
        (config.thread_limit as usize).clamp(1, cores.max(1))
    };
    if config.thread_limit == 0 {
        if config.total_memory_mb > 0 && config.total_memory_mb < 5120 {
            threads = threads.min(1);
        } else if config.total_memory_mb > 0 && config.total_memory_mb < 7168 {
            threads = threads.min(2);
        }
    }
    #[cfg(not(target_os = "android"))]
    let gpu_layers = if config.backend == 1 { "0" } else { "99" };
    #[cfg(target_os = "android")]
    let gpu_layers = if gpu { "99" } else { "0" };
    let priority = match config.mode {
        0 => "-1",
        1 => "0",
        _ => "1",
    };
    let poll = if config.mode == 2 { "50" } else { "0" };

    let port_arg = port.to_string();
    let threads_arg = threads.to_string();
    let mut args: Vec<&OsStr> = vec![OsStr::new("-m"), model.as_os_str()];
    args.extend(
        [
            "--port",
            &port_arg,
            "--host",
            "127.0.0.1",
            // Offload every layer when a GPU backend (Vulkan/CUDA) is present;
            // the CPU-only build simply ignores this.
            "-ngl",
            gpu_layers,
            "-t",
            &threads_arg,
            // Prompt ingestion must obey the same ceiling as generation.
            "-tb",
            &threads_arg,
            // Do not spin while the loaded model is waiting for the next
            // chapter. Keeping weights mapped costs memory, not active CPU.
            "--poll",
            poll,
            "--poll-batch",
            poll,
            // llama.cpp's own worker priority. Windows also sets the process
            // class below normal below; Android/Linux honour this flag.
            "--prio",
            priority,
            "--no-webui",
        ]
        .map(OsStr::new),
    );
    args.extend(extra.iter().map(OsStr::new));
    // -ngl 0 still hands big prompt batches to the GPU; off screen on iOS
    // even that is refused, so on the CPU the GPU is not used at all.
    #[cfg(in_process_engine)]
    if config.backend == 1 {
        args.extend(["--device", "none"].map(OsStr::new));
    }
    // The same on Android, where the CPU is also what is left after the GPU
    // failed.
    #[cfg(target_os = "android")]
    if !gpu {
        args.extend(["--device", "none"].map(OsStr::new));
    }

    #[cfg(not(in_process_engine))]
    let child = {
        let mut cmd = Command::new(&exe);
        cmd.args(&args)
            .current_dir(exe.parent().unwrap_or(dir))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        #[cfg(target_os = "android")]
        {
            cmd.env("EDGE_PARENT_PID", std::process::id().to_string())
                .env("LLAMA_API_KEY", crate::android_engine::api_key()?)
                .args(["--threads-http", "6"]);
            // No GPU device opened at all: the one that failed can take the
            // CPU run down with it while it is being set up.
            if !gpu {
                cmd.env("GGML_VK_VISIBLE_DEVICES", "");
            }
            // Startup diagnostics only; prompts and model responses are not logged.
            let cache = extra
                .windows(2)
                .find(|pair| pair[0] == "--cache-type-k")
                .map(|pair| pair[1])
                .unwrap_or("embed");
            let log = std::fs::File::create(dir.join(format!(".novel-engine-{port}-{cache}.log")))
                .map_err(|e| format!("无法创建引擎日志: {e}"))?;
            cmd.stderr(Stdio::from(log));
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            // CREATE_NO_WINDOW | BELOW_NORMAL_PRIORITY_CLASS
            cmd.creation_flags(0x0800_0000 | 0x0000_4000);
        }
        let child = cmd.spawn().map_err(|e| format!("启动引擎失败: {e}"))?;
        // Before anything else can go wrong: an engine that outlives the app holds
        // gigabytes for nobody. See [`crate::job`].
        crate::job::adopt(&child);
        child
    };
    #[cfg(in_process_engine)]
    let child = {
        let _ = &exe;
        let key = crate::engine_thread::api_key()?;
        let args: Vec<&OsStr> = args
            .into_iter()
            .chain(["--api-key", key, "--threads-http", "6"].map(OsStr::new))
            .collect();
        crate::engine_thread::Engine::start(port, &args)
            .map_err(|e| format!("启动引擎失败: {e}"))?
    };
    *slot.lock().unwrap() = Some(child);

    // Model load is disk-bound; a large one on a cold disk takes a while.
    let load_ticks = if cfg!(any(target_os = "android", in_process_engine)) {
        1200
    } else {
        240
    };
    for tick in 0..load_ticks {
        std::thread::sleep(Duration::from_millis(250));
        #[cfg(target_os = "android")]
        if crate::android_engine::generation() != startup_generation {
            if let Some(mut child) = slot.lock().unwrap().take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            return Err("引擎启动已取消".into());
        }
        if slot.lock().unwrap().is_none() {
            return Err("引擎已停止".into());
        }
        if health(port) {
            return Ok(());
        }
        if let Some(c) = slot.lock().unwrap().as_mut() {
            if let Ok(Some(status)) = c.try_wait() {
                return Err(format!("引擎退出: {status}"));
            }
        }
        if tick % 4 == 3 {
            waiting(tick as u32 / 4 + 1);
        }
    }
    if let Some(mut child) = slot.lock().unwrap().take() {
        let _ = child.kill();
        let _ = child.wait();
    }
    Err("引擎启动超时".into())
}

fn stop_chat_engine() {
    if let Some(mut child) = engine_child().lock().unwrap().take() {
        let _ = child.kill();
        let _ = child.wait();
    }
    if health(PORT) {
        kill_port_holder(PORT);
    }
    *engine_state().lock().unwrap() = None;
}

/// `context` is the whole window, shared out evenly over `slots` requests
/// answered at once.
fn chat_engine_args<'a>(context: &'a str, slots: &'a str, kv_cache: &'a str) -> Vec<&'a str> {
    let mut args = vec![
        "-np",
        slots,
        "-c",
        context,
        "--jinja",
        // The server keeps every finished prompt's KV in RAM (up to 8 GB) in
        // case it comes back. Ours never do — each is another chapter — so
        // that cache only grew, about 350 MB a chapter on a 6K prompt, and
        // would get the engine killed on a phone within a few.
        "--cache-ram",
        "0",
        "--cache-type-k",
        kv_cache,
        "--cache-type-v",
        kv_cache,
    ];
    // This is the exact Q8 KV configuration used by the regression suite.
    // `auto` retains a safe backend choice when Flash Attention is absent.
    if kv_cache == "q8_0" {
        args.extend(["--flash-attn", "auto"]);
    }
    args
}

/// The window for the passes that read sampled evidence (人物、关系): their
/// tuning depends on the full 8K of it.
const FULL_CONTEXT: u32 = 8192;

/// The chapter pass reads about 1800 characters ([book::summary_excerpt]): at
/// most 1507 tokens over 3,628 chapters measured for the head-and-tail cut it
/// replaced, about 8% more for the digest, plus 76 of chat template and 120 of
/// answer; one that runs over moves the run to [FULL_CONTEXT]. A quarter of the
/// KV cache, about 360 MB back on a phone.
const SUMMARY_CONTEXT: u32 = 2048;

/// Chapters summarized at once, each its own request in its own
/// [SUMMARY_CONTEXT] window. Measured on 160 chapters (GPU): 27% less time a
/// chapter than one at a time; the same window memory as one [FULL_CONTEXT]
/// run, which the people and relations passes already need. About half the
/// chapters come out worded a little differently from one at a time (the
/// batch is computed together); the reader judged that acceptable.
const SUMMARY_SLOTS: u32 = 4;

/// People / relation passes: 4096 per slot × 2 slots keeps the exact same 8192
/// total KV memory as a single FULL_CONTEXT slot on mobile while cutting wall
/// time ~34%; any unusually long prompt that hits HTTP 400 falls back to
/// FULL_CONTEXT × 1.
const CAST_CONTEXT: u32 = 4096;
const CAST_SLOTS: u32 = 2;

/// Name-vetting pass (`is_a_person`): one candidate word + one sample sentence
/// (<200 input tokens, max 512 output). 1024 × 4 uses half the KV memory of
/// FULL_CONTEXT while running 2.1× faster.
const VET_CONTEXT: u32 = 1024;
const VET_SLOTS: u32 = 4;

/// The window is sized to what a task reads, never the other way round, and
/// inside it the model computes the same thing at any size: measured word for
/// word identical at 2K, 4K and 8K on 78 chapters (GPU) and 27 (CPU). Runtime
/// profiles may change scheduling pressure, never the information the model
/// can read.
#[cfg_attr(not(test), allow(dead_code))]
fn ensure_engine(context: u32) -> Result<(), String> {
    ensure_engine_slots(context, 1)
}

/// [ensure_engine] answering `slots` requests at once, each in a window of
/// `context`. One task at a time still: the slots are one task's pieces.
fn ensure_engine_slots(context: u32, slots: u32) -> Result<(), String> {
    #[cfg(target_os = "android")]
    let startup_generation = crate::android_engine::generation();
    #[cfg(target_os = "android")]
    let _prepare = crate::android_engine::PREPARE_LOCK.lock().unwrap();
    #[cfg(in_process_engine)]
    let _prepare = crate::engine_thread::PREPARE_LOCK.lock().unwrap();
    const F16_KV: &str = "f16";
    #[cfg(any(windows, target_os = "android", in_process_engine))]
    const PREFERRED_KV: &str = "q8_0";
    #[cfg(not(any(windows, target_os = "android", in_process_engine)))]
    const PREFERRED_KV: &str = F16_KV;

    if health(PORT)
        && engine_state().lock().unwrap().is_some_and(|state| {
            state.context == context
                && state.slots == slots
                && matches!(state.kv_cache, "q8_0" | "f16")
        })
    {
        return Ok(());
    }
    #[cfg(target_os = "android")]
    note_crash(engine_child());
    if health(PORT) || engine_child().lock().unwrap().is_some() {
        stop_chat_engine();
    }
    // A picture engine kept loaded between pictures goes first.
    crate::api::image::release();
    let model = find_model(ai_dir()?).ok_or("模型未安装（缺 .gguf 文件）")?;
    let context_arg = (context * slots).to_string();
    let slots_arg = slots.to_string();
    let start = |kv_cache: &'static str| {
        let args = chat_engine_args(&context_arg, &slots_arg, kv_cache);
        ensure(
            PORT,
            engine_child(),
            model.clone(),
            &args,
            #[cfg(target_os = "android")]
            startup_generation,
            |_| {},
        )
    };

    let active_kv = match start(PREFERRED_KV) {
        Ok(()) => PREFERRED_KV,
        Err(q8_error) if PREFERRED_KV != F16_KV => {
            #[cfg(target_os = "android")]
            if crate::android_engine::generation() != startup_generation {
                return Err(q8_error);
            }
            // Older or unsupported backends must not make existing AI features
            // unavailable. Clean the failed process before restoring the former
            // F16 cache configuration.
            stop_chat_engine();
            start(F16_KV).map_err(|f16_error| {
                format!("引擎启动失败：{q8_error}；{f16_error}")
            })?;
            F16_KV
        }
        Err(error) => return Err(error),
    };
    *engine_state().lock().unwrap() = Some(ChatEngineState {
        context,
        slots,
        kv_cache: active_kv,
    });
    Ok(())
}

/// The embedding model: semantic search. BGE pools on the CLS token — mean
/// pooling over the same weights measurably degrades retrieval — and a 512
/// context is all a 250-character chunk can ever need.
fn ensure_embedder() -> Result<(), String> {
    ensure_embedder_with(|_| {})
}

fn ensure_embedder_with(waiting: impl FnMut(u32)) -> Result<(), String> {
    #[cfg(target_os = "android")]
    let startup_generation = crate::android_engine::generation();
    #[cfg(target_os = "android")]
    let _prepare = crate::android_engine::PREPARE_LOCK.lock().unwrap();
    #[cfg(in_process_engine)]
    let _prepare = crate::engine_thread::PREPARE_LOCK.lock().unwrap();
    crate::api::image::release();
    let model = find_gguf(ai_dir()?, true).ok_or("嵌入模型未安装（缺 bge 等 .gguf）")?;
    #[cfg(target_os = "android")]
    note_crash(embed_child());
    ensure(
        EMBED_PORT,
        embed_child(),
        model,
        &[
            "-np",
            "1",
            "--embeddings",
            "--pooling",
            "cls",
            "-c",
            "2048",
            "-b",
            "2048",
            "-ub",
            "2048",
        ],
        #[cfg(target_os = "android")]
        startup_generation,
        waiting,
    )
}

fn background_rest(base_quiet_ms: u64, base_balanced_ms: u64) {
    let config = runtime_config().lock().unwrap().clone();
    let base = match config.mode {
        0 => base_quiet_ms,
        1 => base_balanced_ms,
        _ => 0,
    };
    let adjusted = match config.thermal_bias {
        0 => base.saturating_mul(2),
        1 => base,
        _ => base / 2,
    };
    if adjusted > 0 {
        std::thread::sleep(Duration::from_millis(adjusted));
    }
}

pub fn stop_ai() {
    #[cfg(target_os = "android")]
    crate::android_engine::cancel_startup();
    stop_chat_engine();
    for (port, slot) in [(EMBED_PORT, embed_child())] {
        if let Some(mut c) = slot.lock().unwrap().take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        // An engine reused from a previous app run is nobody's child here. If the
        // port still answers after killing our own child, hunt the holder down by
        // PID — otherwise the stop button is a lie and the RAM stays taken.
        if health(port) {
            kill_port_holder(port);
        }
    }
}

#[cfg(windows)]
fn kill_port_holder(port: u16) {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let Ok(out) = Command::new("netstat")
        .args(["-ano", "-p", "tcp"])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
    else {
        return;
    };
    let suffix = format!(":{port}");
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        // "  TCP  127.0.0.1:8737  0.0.0.0:0  LISTENING  1234"
        let mut f = line.split_whitespace();
        let (Some(_), Some(local), Some(_), Some(state), Some(pid)) =
            (f.next(), f.next(), f.next(), f.next(), f.next())
        else {
            continue;
        };
        if state == "LISTENING" && local.ends_with(&suffix) {
            let _ = Command::new("taskkill")
                .args(["/PID", pid, "/F"])
                .creation_flags(CREATE_NO_WINDOW)
                .status();
        }
    }
}

#[cfg(not(windows))]
fn kill_port_holder(_port: u16) {}

/// Minimal HTTP/1.1 over loopback. `Connection: close` + read-to-end keeps the
/// framing trivial; chunked bodies are de-chunked at the byte level, because a
/// chunk boundary happily lands inside a UTF-8 sequence. Read-aloud's engine
/// speaks through it too.
pub(crate) fn http(
    port: u16,
    method: &str,
    path: &str,
    body: Option<&Value>,
    timeout_secs: u64,
) -> Result<(u16, Vec<u8>), String> {
    let mut s = send(port, method, path, body, timeout_secs)?;
    let mut raw = Vec::new();
    s.read_to_end(&mut raw)
        .map_err(|e| format!("读取响应失败: {e}"))?;

    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or("坏响应：没有头部结束符")?;
    let head = String::from_utf8_lossy(&raw[..split]).to_ascii_lowercase();
    let status: u16 = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or("坏响应：没有状态码")?;
    let rest = &raw[split + 4..];
    let body = if head.contains("transfer-encoding: chunked") {
        dechunk(rest).ok_or("响应不完整")?
    } else {
        rest.to_vec()
    };
    Ok((status, body))
}

/// Connects to the engine and writes one request.
fn send(
    port: u16,
    method: &str,
    path: &str,
    body: Option<&Value>,
    timeout_secs: u64,
) -> Result<TcpStream, String> {
    let mut s = TcpStream::connect_timeout(&([127, 0, 0, 1], port).into(), Duration::from_secs(2))
        .map_err(|e| format!("连不上引擎: {e}"))?;
    s.set_read_timeout(Some(Duration::from_secs(timeout_secs)))
        .ok();

    let body_s = body.map(|b| b.to_string()).unwrap_or_default();
    #[cfg(target_os = "android")]
    let authorization = format!(
        "Authorization: Bearer {}\r\n",
        crate::android_engine::api_key()?
    );
    #[cfg(in_process_engine)]
    let authorization = format!(
        "Authorization: Bearer {}\r\n",
        crate::engine_thread::api_key()?
    );
    #[cfg(not(any(target_os = "android", in_process_engine)))]
    let authorization = "";
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n{authorization}Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body_s}",
        body_s.len(),
    );
    s.write_all(req.as_bytes())
        .map_err(|e| format!("请求失败: {e}"))?;
    Ok(s)
}

/// A chat completion read as it is written (`"stream": true`). Every piece of
/// text, thinking or answer, goes to `stop`; when it says so the connection is
/// dropped, which the engine takes as a cancel and frees the slot at once.
/// Returns the status, the answer text, and whether `stop` ended it.
fn chat_stream(
    port: u16,
    body: &Value,
    timeout_secs: u64,
    stop: &mut dyn FnMut(&str) -> bool,
) -> Result<(u16, String, bool), String> {
    chat_stream_typed(port, body, timeout_secs, &mut |_is_reasoning, t| stop(t))
}

/// Like [chat_stream], but tells the callback whether each streamed delta came
/// from `reasoning_content` (thinking) or `content` (visible answer).
fn chat_stream_typed(
    port: u16,
    body: &Value,
    timeout_secs: u64,
    on_chunk: &mut dyn FnMut(bool, &str) -> bool,
) -> Result<(u16, String, bool), String> {
    let mut body = body.clone();
    body["stream"] = json!(true);
    let mut s = send(port, "POST", "/v1/chat/completions", Some(&body), timeout_secs)?;
    let more = |s: &mut TcpStream, buf: &mut Vec<u8>| -> Result<bool, String> {
        let mut tmp = [0u8; 4096];
        let n = s.read(&mut tmp).map_err(|e| format!("读取响应失败: {e}"))?;
        buf.extend_from_slice(&tmp[..n]);
        Ok(n > 0)
    };
    let mut buf: Vec<u8> = Vec::new();
    let split = loop {
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p;
        }
        if !more(&mut s, &mut buf)? {
            return Err("坏响应：没有头部结束符".into());
        }
    };
    let head = String::from_utf8_lossy(&buf[..split]).to_ascii_lowercase();
    let status: u16 = head
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or("坏响应：没有状态码")?;
    let chunked = head.contains("transfer-encoding: chunked");
    let mut wire: Vec<u8> = buf.split_off(split + 4);
    if status != 200 {
        while more(&mut s, &mut wire)? {}
        let rest = if chunked { dechunk(&wire).unwrap_or_default() } else { wire };
        return Ok((status, String::from_utf8_lossy(&rest).into_owned(), false));
    }
    // Chunk framing off, then server-sent events line by line.
    let mut events: Vec<u8> = Vec::new();
    let mut answer = String::new();
    loop {
        let mut ended = false;
        if chunked {
            while let Some(pos) = wire.windows(2).position(|w| w == b"\r\n") {
                let size = std::str::from_utf8(&wire[..pos])
                    .ok()
                    .and_then(|t| usize::from_str_radix(t.trim(), 16).ok())
                    .ok_or("坏响应：分块长度")?;
                if size == 0 {
                    ended = true;
                    break;
                }
                if wire.len() < pos + 2 + size + 2 {
                    break;
                }
                events.extend_from_slice(&wire[pos + 2..pos + 2 + size]);
                wire.drain(..pos + 2 + size + 2);
            }
        } else {
            events.append(&mut wire);
        }
        while let Some(nl) = events.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = events.drain(..=nl).collect();
            let line = String::from_utf8_lossy(&line);
            let Some(data) = line.trim().strip_prefix("data:") else {
                continue;
            };
            let data = data.trim();
            if data == "[DONE]" {
                return Ok((status, answer, false));
            }
            let Ok(v) = serde_json::from_str::<Value>(data) else {
                continue;
            };
            let delta = &v["choices"][0]["delta"];
            for (is_reasoning, key) in [(true, "reasoning_content"), (false, "content")] {
                if let Some(t) = delta[key].as_str() {
                    if !is_reasoning {
                        answer.push_str(t);
                    }
                    if on_chunk(is_reasoning, t) {
                        let _ = s.shutdown(std::net::Shutdown::Both);
                        return Ok((status, answer, true));
                    }
                }
            }
        }
        if ended {
            return Ok((status, answer, false));
        }
        if !more(&mut s, &mut wire)? {
            return Err("响应不完整".into());
        }
    }
}

/// None when the body stops before its last chunk: a server that failed
/// halfway through a stream, which must not pass for a short answer.
fn dechunk(mut b: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    loop {
        let pos = b.windows(2).position(|w| w == b"\r\n")?;
        let size = std::str::from_utf8(&b[..pos])
            .ok()
            .and_then(|s| usize::from_str_radix(s.trim(), 16).ok())?;
        if size == 0 {
            return Some(out);
        }
        let start = pos + 2;
        out.extend_from_slice(b.get(start..start + size)?);
        b = b.get(start + size + 2..).unwrap_or(&[]);
    }
}

/// The tuned novel logic above this boundary is platform-independent. Every
/// platform talks to the same llama-server: a managed process, or on iOS a
/// thread of the app.
#[flutter_rust_bridge::frb(ignore)]
trait LocalInferenceBackend: Sync {
    #[cfg_attr(not(test), allow(dead_code))]
    #[flutter_rust_bridge::frb(ignore)]
    fn prepare_chat(&self, context: u32) -> Result<(), String>;
    #[flutter_rust_bridge::frb(ignore)]
    fn prepare_chat_slots(&self, context: u32, slots: u32) -> Result<(), String>;
    #[flutter_rust_bridge::frb(ignore)]
    fn prepare_embeddings(&self) -> Result<(), String>;
    #[flutter_rust_bridge::frb(ignore)]
    fn chat_completion(&self, body: &Value, timeout_secs: u64) -> Result<(u16, Vec<u8>), String>;
    #[flutter_rust_bridge::frb(ignore)]
    fn chat_completion_stream(
        &self,
        body: &Value,
        timeout_secs: u64,
        stop: &mut dyn FnMut(&str) -> bool,
    ) -> Result<(u16, String, bool), String>;
    #[flutter_rust_bridge::frb(ignore)]
    fn chat_completion_stream_typed(
        &self,
        body: &Value,
        timeout_secs: u64,
        on_chunk: &mut dyn FnMut(bool, &str) -> bool,
    ) -> Result<(u16, String, bool), String>;
    #[flutter_rust_bridge::frb(ignore)]
    fn embeddings(&self, body: &Value, timeout_secs: u64) -> Result<(u16, Vec<u8>), String>;
}

struct LlamaServerBackend;

// Internal engine plumbing is not part of the Dart API.
#[flutter_rust_bridge::frb(ignore)]
impl LocalInferenceBackend for LlamaServerBackend {
    fn prepare_chat(&self, context: u32) -> Result<(), String> {
        ensure_engine(context)
    }

    fn prepare_chat_slots(&self, context: u32, slots: u32) -> Result<(), String> {
        ensure_engine_slots(context, slots)
    }

    fn prepare_embeddings(&self) -> Result<(), String> {
        ensure_embedder()
    }

    fn chat_completion(&self, body: &Value, timeout_secs: u64) -> Result<(u16, Vec<u8>), String> {
        http(
            PORT,
            "POST",
            "/v1/chat/completions",
            Some(body),
            timeout_secs,
        )
    }

    fn chat_completion_stream(
        &self,
        body: &Value,
        timeout_secs: u64,
        stop: &mut dyn FnMut(&str) -> bool,
    ) -> Result<(u16, String, bool), String> {
        chat_stream(PORT, body, timeout_secs, stop)
    }

    fn chat_completion_stream_typed(
        &self,
        body: &Value,
        timeout_secs: u64,
        on_chunk: &mut dyn FnMut(bool, &str) -> bool,
    ) -> Result<(u16, String, bool), String> {
        chat_stream_typed(PORT, body, timeout_secs, on_chunk)
    }

    fn embeddings(&self, body: &Value, timeout_secs: u64) -> Result<(u16, Vec<u8>), String> {
        http(
            EMBED_PORT,
            "POST",
            "/v1/embeddings",
            Some(body),
            timeout_secs,
        )
    }
}

static LLAMA_SERVER_BACKEND: LlamaServerBackend = LlamaServerBackend;

fn inference_backend() -> &'static dyn LocalInferenceBackend {
    &LLAMA_SERVER_BACKEND
}

/// One closed task: chapter excerpt in, one sentence out, temperature 0.
/// `None` when the engine's window of `context` was too small for this excerpt:
/// the prompt did not fit, or the answer ran into the window's end — which the
/// engine reports as an ordinary finish, so it is checked here.
fn summarize_excerpt(excerpt: &str, context: u32) -> Result<Option<String>, String> {
    let (status, resp) = inference_backend().chat_completion(&summary_request(excerpt), 300)?;
    if status == 400 && String::from_utf8_lossy(&resp).contains("exceed_context_size_error") {
        return Ok(None);
    }
    if status != 200 {
        return Err(format!("引擎返回 {status}"));
    }
    let v: Value = serde_json::from_slice(&resp).map_err(|e| format!("引擎响应不是 JSON: {e}"))?;
    if v["usage"]["total_tokens"].as_u64() >= Some(context as u64) {
        return Ok(None);
    }
    let content = v["choices"][0]["message"]["content"]
        .as_str()
        .ok_or("引擎响应缺少内容")?;
    Ok(Some(clean_summary(content)))
}

fn summary_request(excerpt: &str) -> Value {
    json!({
        "messages": [
            {
                "role": "system",
                "content": "你是小说章节摘要工具。用一句简体中文陈述句概括这一章发生的主要情节，不超过40个字。只输出这一句话：不要前缀、不要引号、不要解释、不要换行。"
            },
            {
                "role": "user",
                "content": format!("{excerpt}\n\n用一句话（不超过40字）概括本章情节。/no_think")
            }
        ],
        "temperature": 0.0,
        "max_tokens": 120,
    })
}

/// The model's paperwork, removed: think-block residue, wrapper quotes, label
/// prefixes, linebreaks. Then a hard cap — an over-long "summary" is the model
/// retelling, not summarizing.
fn clean_summary(raw: &str) -> String {
    let mut s = raw.trim();
    if let Some(end) = s.find("</think>") {
        s = s[end + "</think>".len()..].trim_start();
    }
    let s = s.replace(['\n', '\r'], " ");
    let s = s
        .trim()
        .trim_start_matches(['“', '"', '「'])
        .trim_end_matches(['”', '"', '」'])
        .trim_start_matches("摘要：")
        .trim_start_matches("本章")
        .trim();
    s.chars().take(60).collect()
}

/// Whether the chapter pass still asks for a mood label. Off since 2026-10:
/// measured on 80 hand-labelled chapters, the label was right no more often
/// than answering 轻松 every time, so it cost half of every chapter's model time
/// for nothing. The 节奏 chart is counted from the text instead
/// (`novel_core::pace`). Kept switchable, with the moods already stored left in
/// place, in case a better model makes it worth asking again.
const MOOD_LABELS: bool = false;

/// The mood vocabulary. Closed on purpose: the model picks, never invents.
/// Anything it says outside this list is discarded — a missing label degrades
/// gracefully, a made-up one lies forever.
const MOODS: [&str; 8] = [
    "轻松", "紧张", "热血", "悲伤", "温馨", "悬疑", "平静", "压抑",
];

/// The second closed task on the same excerpt: one word from [MOODS], or None.
fn classify_mood(excerpt: &str) -> Result<Option<String>, String> {
    let body = json!({
        "messages": [
            {
                "role": "system",
                "content": "你是小说章节氛围分类工具。从这些词中选出最贴合这一章氛围的一个：轻松、紧张、热血、悲伤、温馨、悬疑、平静、压抑。只输出这一个词，不要解释。"
            },
            {
                "role": "user",
                "content": format!("{excerpt}\n\n本章氛围是哪一个词？/no_think")
            }
        ],
        "temperature": 0.0,
        "max_tokens": 32,
    });
    let (status, resp) = inference_backend().chat_completion(&body, 300)?;
    if status != 200 {
        return Err(format!("引擎返回 {status}"));
    }
    let v: Value = serde_json::from_slice(&resp).map_err(|e| format!("引擎响应不是 JSON: {e}"))?;
    let content = v["choices"][0]["message"]["content"].as_str().unwrap_or("");
    let cleaned = clean_summary(content);
    // First vocabulary word appearing in the reply wins ("答案是：紧张" still counts).
    let hit = MOODS
        .iter()
        .filter_map(|m| cleaned.find(m).map(|p| (p, *m)))
        .min();
    Ok(hit.map(|(_, m)| m.to_string()))
}

#[derive(Debug, Clone)]
pub struct EnrichProgress {
    /// Chapter just processed.
    pub index: u32,
    pub title: String,
    /// Chapters finished so far in this run / chapters this run set out to do.
    pub done: u32,
    pub total: u32,
    pub summary: Option<String>,
    pub error: Option<String>,
}

pub fn cancel_enrich() {
    CANCEL.store(true, Ordering::SeqCst);
}

/// Summarize every chapter of a book that has no summary yet, front to back,
/// streaming progress; only those in `chapters` when it is not empty, as the
/// reader picked them. Resumable by construction: finished chapters are on
/// disk, and a re-run only sees the missing ones.
pub fn enrich_book(
    path: String,
    book_id: i64,
    chapters: Vec<u32>,
    sink: StreamSink<EnrichProgress>,
) -> Result<(), String> {
    CANCEL.store(false, Ordering::SeqCst);
    let mut context = SUMMARY_CONTEXT;
    let mut slots = SUMMARY_SLOTS;
    inference_backend().prepare_chat_slots(context, slots)?;
    if !book::is_loaded(&path) {
        book::open_book(path.clone())?;
    }

    let missing: Vec<(i64, String, bool, bool)> = {
        let mut guard = book::store().lock().unwrap();
        let s = guard.as_mut().ok_or("数据库未初始化")?;
        s.chapters_needing_enrich(book_id, MOOD_LABELS)
            .map_err(|e| format!("{e}"))?
    };
    let missing: Vec<_> = if chapters.is_empty() {
        missing
    } else {
        let picked: std::collections::HashSet<u32> = chapters.into_iter().collect();
        missing.into_iter().filter(|m| picked.contains(&(m.0 as u32))).collect()
    };
    let total = missing.len() as u32;
    let model_tag = ai_status()?.model.unwrap_or_default();

    let mut consecutive_errors = 0;
    let mut done = 0u32;
    let mut rest = missing.as_slice();
    while !rest.is_empty() {
        if CANCEL.load(Ordering::SeqCst) {
            break;
        }
        // The next few chapters still to do, wherever they are in the book,
        // asked at once: each is its own request, so which chapters were
        // picked does not matter, and fewer than [SUMMARY_SLOTS] left just
        // makes a smaller batch.
        let (batch, after) = rest.split_at(rest.len().min(slots as usize));
        rest = after;
        let excerpts: Vec<Result<String, String>> = batch
            .iter()
            .map(|(idx, ..)| book::summary_excerpt(&path, *idx as u32))
            .collect();
        let mut summaries: Vec<Result<Option<String>, String>> = std::thread::scope(|scope| {
            let asks: Vec<_> = batch
                .iter()
                .zip(&excerpts)
                .map(|((_, _, need_summary, _), ex)| {
                    let ctx = context;
                    scope.spawn(move || match ex {
                        Ok(ex) if *need_summary => summarize_excerpt(ex, ctx),
                        Ok(_) => Ok(Some(String::new())),
                        Err(e) => Err(e.clone()),
                    })
                })
                .collect();
            asks.into_iter()
                .map(|h| h.join().unwrap_or_else(|_| Err("引擎请求异常".into())))
                .collect()
        });
        // An excerpt that tokenizes unusually long: one at a time in the
        // full window for the rest of the run, this one asked again.
        if summaries.iter().any(|r| matches!(r, Ok(None))) {
            if context < FULL_CONTEXT {
                context = FULL_CONTEXT;
                slots = 1;
                inference_backend().prepare_chat_slots(context, slots)?;
            }
            for (r, ex) in summaries.iter_mut().zip(&excerpts) {
                if let (Ok(None), Ok(ex)) = (&*r, ex) {
                    *r = summarize_excerpt(ex, context)
                        .and_then(|s| s.ok_or_else(|| "章节摘录超出上下文".to_string()).map(Some));
                }
            }
        }

        for (((idx, title, need_summary, need_mood), ex), summary) in
            batch.iter().zip(&excerpts).zip(summaries)
        {
            let result = summary.and_then(|summary| {
                let summary = if *need_summary { summary } else { None };
                let mood = match ex {
                    Ok(ex) if MOOD_LABELS && *need_mood => classify_mood(ex)?,
                    _ => None,
                };
                Ok((summary, mood))
            });
            let progress = match result {
                Ok((summary, mood)) => {
                    consecutive_errors = 0;
                    {
                        let mut guard = book::store().lock().unwrap();
                        let s = guard.as_mut().ok_or("数据库未初始化")?;
                        s.set_chapter_ai(
                            book_id,
                            *idx,
                            summary.as_deref(),
                            mood.as_deref(),
                            &model_tag,
                        )
                        .map_err(|e| format!("{e}"))?;
                    }
                    done += 1;
                    EnrichProgress {
                        index: *idx as u32,
                        title: title.clone(),
                        done,
                        total,
                        summary,
                        error: None,
                    }
                }
                Err(e) => {
                    consecutive_errors += 1;
                    EnrichProgress {
                        index: *idx as u32,
                        title: title.clone(),
                        done,
                        total,
                        summary: None,
                        error: Some(e),
                    }
                }
            };
            // A dropped sink means the listener is gone; stop burning CPU for nobody.
            if sink.add(progress).is_err() {
                return Ok(());
            }
            if consecutive_errors >= 3 {
                return Err("连续 3 章失败，已停止".into());
            }
        }
        // Advance in durable slices. The controller may stop us between any two
        // batches; quiet mode also leaves the memory controller time to cool,
        // as long per chapter as when they went one at a time.
        let n = batch.len() as u64;
        background_rest(1800 * n, 350 * n);
    }
    Ok(())
}

// ── 人物关系标签 ─────────────────────────────────────────────────────────────
//
// The cast and the edges are counted by the rules (novel_core::cast); most edges
// carry a decisive appellation and are labelled there, for free. What is left —
// two people who clearly share scenes but never call each other anything, or a
// genuine tie between two appellations — is the one thing a model does here:
// read the evidence sentences and pick ONE label from the same closed set the
// rules use, or 不明.
//
// The recipe is the landmine judge's, because it is the one that survived
// measurement on this 0.6B: let it think, sample it three times, take the
// majority. A wide closed choice answered in one greedy shot collapses to a
// constant; reasoning tokens and a vote are what make it read the passage.

/// One chat turn, raw assistant text. Temperature is a parameter because the
/// vote needs the three samples to actually differ.
///
/// Read as it is written, so a turn caught in a loop ends there: empty, as a
/// turn that ran out of tokens already came back, and each caller already
/// tries again on that.
fn chat_once(
    system: &str,
    user: &str,
    max_tokens: u32,
    temperature: f32,
) -> Result<String, String> {
    // Official Qwen3 thinking-mode sampling defaults: top_p=0.95, top_k=20,
    // min_p=0, no presence/repeat penalty (penalties in thinking mode trigger
    // endless reasoning loops).
    let body = json!({
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ],
        "temperature": temperature,
        "top_p": 0.95,
        "top_k": 20,
        "min_p": 0.0,
        "presence_penalty": 0.0,
        "repeat_penalty": 1.0,
        "max_tokens": max_tokens,
    });
    let mut watch = LoopWatch::default();
    let (status, answer, looped) =
        inference_backend().chat_completion_stream(&body, 300, &mut |t| watch.feed(t))?;
    if status != 200 {
        return Err(format!("引擎返回 {status}"));
    }
    Ok(if looped { String::new() } else { answer })
}

/// The one way the thinking passes fail: the model walks the numbered passages
/// with one sentence it keeps saying, 第46段提到她可能在某个位置 … 第47段…, most
/// often to the token limit with no answer. Over 400-odd background passes an
/// ordinary one said a clause at most twice (numbers aside), a loop 17 to 62
/// times; so the sixth time is a loop, 300–700 characters into the thinking.
/// The few loops that reach an answer give one no better than a fresh try.
#[flutter_rust_bridge::frb(ignore)]
#[derive(Default)]
struct LoopWatch {
    clause: String,
    seen: std::collections::HashMap<String, u32>,
}

const LOOP_REPEATS: u32 = 6;

impl LoopWatch {
    /// True once some clause has come round [LOOP_REPEATS] times.
    fn feed(&mut self, text: &str) -> bool {
        for c in text.chars() {
            if !"。\n；;！？".contains(c) {
                self.clause.push(c);
                continue;
            }
            let clause = std::mem::take(&mut self.clause);
            let clause = clause.trim();
            if clause.chars().count() < 6 {
                continue;
            }
            // Numbers are the one thing a loop changes: 第46段, 第47段.
            let mut key = String::new();
            for ch in clause.chars() {
                if ch.is_ascii_digit() || "０１２３４５６７８９一二三四五六七八九十百零两".contains(ch) {
                    if !key.ends_with('#') {
                        key.push('#');
                    }
                } else {
                    key.push(ch);
                }
            }
            let n = self.seen.entry(key).or_insert(0);
            *n += 1;
            if *n >= LOOP_REPEATS {
                return true;
            }
        }
        false
    }
}

/// The conclusion after a </think> block: the last allowed word in the tail. The
/// words appear inside the reasoning too, as hypotheses; the last one is the
/// verdict. No label in the set is a substring of another, so a plain scan is safe.
fn tail_pick(raw: &str, vocab: &[&'static str]) -> Option<&'static str> {
    let tail = raw.rsplit("</think>").next().unwrap_or(raw);
    vocab
        .iter()
        .filter_map(|m| tail.rfind(m).map(|p| (p, *m)))
        .max()
        .map(|(_, m)| m)
}

/// The answer after a thinking model's `</think>` block, cleaned up for display:
/// newlines collapsed, trimmed, and clipped at a sentence boundary when
/// possible so one over-eager pair never ends mid-word with an ellipsis.
fn after_think(raw: &str, max_chars: usize) -> String {
    let tail = raw.rsplit("</think>").next().unwrap_or(raw);
    let one_line: String = tail.split_whitespace().collect::<Vec<_>>().join(" ");
    let s = one_line
        .trim()
        .trim_matches(|c| "。.！!；;：:\"“”".contains(c));
    let total = s.chars().count();
    if total <= max_chars {
        return s.to_string();
    }
    let head: String = s.chars().take(max_chars).collect();
    if let Some((byte_idx, ch)) = head
        .char_indices()
        .rev()
        .find(|(_, c)| "。！？；".contains(*c))
    {
        let sentence = head[..byte_idx].trim_end_matches(|c| "，、：； ".contains(c));
        let kept = sentence.chars().count();
        if kept >= (max_chars / 2).min(20) {
            let mut complete = sentence.to_string();
            if ch == '！' || ch == '？' {
                complete.push(ch);
            }
            return complete;
        }
    }
    let mut out = head
        .trim_end_matches(|c| "，、：；。.！!？? ".contains(c))
        .to_string();
    out.push('…');
    out
}

/// One edge → one prose summary of how the pair get on, written from *all* of the
/// pair's co-occurrence scenes read together in a single pass, in chronological
/// order. This replaces the old pick-one-label-from-a-set: the small model could
/// not choose stably between near-synonyms (师徒/同门) or for pairs that are two
/// things at once (陈平安与宁姚 are both 师承 and 道侣), but describing what it
/// reads is a task it can do. The scenes are pre-sampled across the book by the
/// scan (reservoir sampling over relationship-bearing sentences, see
/// `cast::Reservoir`), so ~40 of them span first meeting to last and fit the 8k
/// window with room for thinking.
fn summarize_relation(a: &str, b: &str, evidence: &[(usize, String)]) -> Result<String, String> {
    if evidence.is_empty() {
        return Ok(format!("{a}与{b}有同场，但没有留下成句的原文可依据。"));
    }
    let system = format!(
        "你是小说情节整理助手。下面按时间先后给出【{a}】和【{b}】同场的多段原文，\
         请通读全部片段、前后联系起来，用一两句话（不超过 45 字）概括这两个人之间发生了什么、有哪些来往，\
         贯穿全书来看。要点：\
         只依据给出的片段，如实说他们一起做了什么、彼此怎么对待，不要编造片段里没有的情节；\
         不要给他们贴关系标签、也不要去判断两人算什么关系，只描述你从原文看到的交往本身；\
         尊称（殿下、大人）只是称呼，照实转述即可。\
         先在心里分析，最后只输出那一两句概括，不要复述原文、不要分点、不要加引号。"
    );
    let scenes: String = evidence
        .iter()
        .enumerate()
        .map(|(i, (_, t))| format!("{}. {t}", i + 1))
        .collect::<Vec<_>>()
        .join("\n");
    let user = format!(
        "原文片段（共 {} 段，按时间先后排列）：\n{scenes}\n\n\
         用一两句话概括【{a}】和【{b}】之间的来往。",
        evidence.len()
    );
    // Official Qwen3 thinking-mode temperature (0.6) avoids low-temp reasoning
    // loops while keeping prose grounded. If both thinking passes still come
    // back empty, fall back to a direct /no_think pass rather than giving up.
    for _ in 0..2 {
        let raw = chat_once(&system, &user, 1800, 0.6)?;
        let summary = after_think(&raw, 85);
        if !summary.is_empty() {
            return Ok(summary);
        }
    }
    let direct_user = format!("{user} /no_think");
    let raw = chat_once(&system, &direct_user, 256, 0.2)?;
    let summary = after_think(&raw, 85);
    if !summary.is_empty() {
        return Ok(summary);
    }
    Ok(format!("{a}与{b}多次同场，模型没能概括出两人的来往。"))
}

/// One character → a short account of how they are and what they did, from their own
/// sampled sentences read in chronological order.
///
/// Deliberately the same shape as [`summarize_relation`], and for the same
/// reason: asked to *classify* a character (主角/反派/配角) the small model
/// guesses from the name, but asked to describe what a stack of sentences shows
/// it stays on the page. So it is never asked what someone *is* — only what the
/// book says about them.
fn summarize_person(
    name: &str,
    aliases: &[String],
    evidence: &[(usize, String)],
) -> Result<String, String> {
    if evidence.is_empty() {
        return Ok(format!("{name}出场了，但没有留下成句的原文可依据。"));
    }
    let also = if aliases.is_empty() {
        String::new()
    } else {
        format!("（书中也称作 {}）", aliases.join("、"))
    };
    // Not asked who they are: scattered sentences rarely say, and asked for
    // 身份来历 the model made one up — 冬日重现's class teacher came back an
    // 调查员 three times in three, 冯若萍 清逸的妹妹. A 庙祝 or a 剑仙 the
    // sentences do spell out still gets written.
    let system = format!(
        "你是小说人物档案整理助手。下面按时间先后给出提到【{name}】{also}的多段原文，\
         请通读全部片段、前后联系起来，用两三句话（不超过 80 字）说说 TA 为人怎样、在书里做过哪些事，写成连贯的句子。要点：\
         不要写 TA 的身份、职业、职位、出身来历，也不要写 TA 是谁的家人、恋人或助手——零散的片段猜不准这些；\
         只依据给出的片段，如实概括，片段里没提到的一律不写，不要编造、不要推测、不要联想到别的作品；\
         片段彼此并不相连，不要把它们硬串成因果；同一句里别的人物的身份、外貌和举动不要安到 TA 身上；\
         一时的衣着打扮和琐碎动作不用写；\
         不要评价 TA 是主角还是配角、是好人还是坏人，只说原文里看得到的；\
         先在心里分析，最后只输出那两三句话，不要加小标题、不要复述原文、不要分点、不要加引号。"
    );
    let scenes: String = evidence
        .iter()
        .enumerate()
        .map(|(i, (_, t))| format!("{}. {t}", i + 1))
        .collect::<Vec<_>>()
        .join("\n");
    let user = format!(
        "原文片段（共 {} 段，按时间先后排列）：\n{scenes}\n\n\
         用两三句话说说【{name}】为人怎样、做过哪些事。",
        evidence.len()
    );
    for _ in 0..2 {
        let raw = chat_once(&system, &user, 2000, 0.6)?;
        let summary = after_think(&raw, 140);
        if !summary.is_empty() {
            return Ok(summary);
        }
    }
    let direct_user = format!("{user} /no_think");
    let raw = chat_once(&system, &direct_user, 320, 0.2)?;
    let summary = after_think(&raw, 140);
    if !summary.is_empty() {
        return Ok(summary);
    }
    Ok(format!("{name}多次出场，模型没能概括出 TA 的为人和经历。"))
}

#[derive(Debug, Clone)]
pub struct DescribeProgress {
    /// The character just written up — Dart matches this to its node.
    pub name: String,
    pub background: String,
    pub done: u32,
    pub total: u32,
    pub error: Option<String>,
}

static CANCEL_DESCRIBE: AtomicBool = AtomicBool::new(false);

pub fn cancel_describe() {
    CANCEL_DESCRIBE.store(true, Ordering::SeqCst);
}

/// Write a background for every character in the graph (its first `top`, as
/// [`book::cast_graph`] shows them; only those in `names` when it is not
/// empty, as the reader picked them), streaming each as it
/// lands. Same contract as [`label_relations`]: resumable, cancellable, and
/// whatever finished is on disk before the reader sees it.
pub fn describe_people(
    path: String,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
    names: Vec<String>,
    sink: StreamSink<DescribeProgress>,
) -> Result<(), String> {
    CANCEL_DESCRIBE.store(false, Ordering::SeqCst);
    let mut context = CAST_CONTEXT;
    let mut slots = CAST_SLOTS;
    inference_backend().prepare_chat_slots(context, slots)?;
    book::ensure_loaded(&path)?;

    let mut residual = book::residual_people(&path, book_id, up_to_chapter, top)?;
    if !names.is_empty() {
        residual.retain(|(name, _, _)| names.contains(name));
    }
    let total = residual.len() as u32;

    let mut consecutive_errors = 0;
    let mut done = 0u32;
    let mut rest = residual.as_slice();
    while !rest.is_empty() {
        if CANCEL_DESCRIBE.load(Ordering::SeqCst) {
            break;
        }
        let (batch, after) = rest.split_at(rest.len().min(slots as usize));
        rest = after;
        if let Some((first_name, _, _)) = batch.first() {
            let _ = sink.add(DescribeProgress {
                name: first_name.clone(),
                background: String::new(),
                done,
                total,
                error: None,
            });
        }
        let mut results: Vec<Result<String, String>> = std::thread::scope(|scope| {
            let asks: Vec<_> = batch
                .iter()
                .map(|(name, aliases, evidence)| {
                    scope.spawn(move || summarize_person(name, aliases, evidence))
                })
                .collect();
            asks.into_iter()
                .map(|h| h.join().unwrap_or_else(|_| Err("引擎请求异常".into())))
                .collect()
        });
        if context < FULL_CONTEXT
            && results
                .iter()
                .any(|r| matches!(r, Err(e) if e.contains("400")))
        {
            context = FULL_CONTEXT;
            slots = 1;
            inference_backend().prepare_chat_slots(context, slots)?;
            for (r, (name, aliases, evidence)) in results.iter_mut().zip(batch) {
                if matches!(r, Err(e) if e.contains("400")) {
                    *r = summarize_person(name, aliases, evidence);
                }
            }
        }
        for ((name, _, _), res) in batch.iter().zip(results) {
            let (background, error) = match res {
                Ok(b) => {
                    consecutive_errors = 0;
                    let _ = book::remember_person(book_id, name, &b, "sentences", 0);
                    (b, None)
                }
                Err(e) => {
                    consecutive_errors += 1;
                    (String::new(), Some(e))
                }
            };
            done += 1;
            let last = sink
                .add(DescribeProgress {
                    name: name.clone(),
                    background,
                    done,
                    total,
                    error,
                })
                .is_err();
            if last {
                return Ok(());
            }
            if consecutive_errors >= 3 {
                return Err("连续 3 位人物归纳失败，已停止".into());
            }
        }
    }
    Ok(())
}

/// Throw away everything derived for this book's graph — the scan, the model's
/// verdicts on borderline names, and its relationship labels — so the next open
/// rebuilds from the text. The reader's 重置.
pub fn forget_relations(book_id: i64) -> Result<(), String> {
    book::forget_cast(book_id)
}

#[derive(Debug, Clone)]
pub struct RelabelProgress {
    /// The pair just summarized, by name — Dart matches this to its edge.
    pub a: String,
    pub b: String,
    /// The prose summary just written (field name kept for the bridge).
    pub label: String,
    pub done: u32,
    pub total: u32,
    pub error: Option<String>,
}

static CANCEL_RELABEL: AtomicBool = AtomicBool::new(false);

pub fn cancel_relabel() {
    CANCEL_RELABEL.store(true, Ordering::SeqCst);
}

/// Summarize every top edge up to the reader's chapter, streaming each as it
/// lands. Resumable within a run: cached pairs stream back instantly, and a
/// cancel leaves what is done in the cache for the next pass to keep.
pub fn label_relations(
    path: String,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
    sink: StreamSink<RelabelProgress>,
) -> Result<(), String> {
    CANCEL_RELABEL.store(false, Ordering::SeqCst);
    let mut context = CAST_CONTEXT;
    let mut slots = CAST_SLOTS;
    inference_backend().prepare_chat_slots(context, slots)?;
    book::ensure_loaded(&path)?;

    let residual = book::residual_relations(&path, book_id, up_to_chapter, top)?;
    let total = residual.len() as u32;

    let mut consecutive_errors = 0;
    let mut done = 0u32;
    let mut rest = residual.as_slice();
    while !rest.is_empty() {
        if CANCEL_RELABEL.load(Ordering::SeqCst) {
            break;
        }
        let (batch, after) = rest.split_at(rest.len().min(slots as usize));
        rest = after;
        if let Some((a, b, _)) = batch.first() {
            let _ = sink.add(RelabelProgress {
                a: a.clone(),
                b: b.clone(),
                label: String::new(),
                done,
                total,
                error: None,
            });
        }
        let mut results: Vec<Result<String, String>> = std::thread::scope(|scope| {
            let asks: Vec<_> = batch
                .iter()
                .map(|(a, b, evidence)| scope.spawn(move || summarize_relation(a, b, evidence)))
                .collect();
            asks.into_iter()
                .map(|h| h.join().unwrap_or_else(|_| Err("引擎请求异常".into())))
                .collect()
        });
        if context < FULL_CONTEXT
            && results
                .iter()
                .any(|r| matches!(r, Err(e) if e.contains("400")))
        {
            context = FULL_CONTEXT;
            slots = 1;
            inference_backend().prepare_chat_slots(context, slots)?;
            for (r, (a, b, evidence)) in results.iter_mut().zip(batch) {
                if matches!(r, Err(e) if e.contains("400")) {
                    *r = summarize_relation(a, b, evidence);
                }
            }
        }
        for ((a, b, _), res) in batch.iter().zip(results) {
            let (label, error) = match res {
                Ok(l) => {
                    consecutive_errors = 0;
                    // Straight to the database: a summary the reader waited for must
                    // survive closing the app, not just closing the page.
                    let _ = book::remember_relation(book_id, a, b, &l);
                    (l, None)
                }
                Err(e) => {
                    consecutive_errors += 1;
                    (String::new(), Some(e))
                }
            };
            done += 1;
            let last = sink
                .add(RelabelProgress {
                    a: a.clone(),
                    b: b.clone(),
                    label,
                    done,
                    total,
                    error,
                })
                .is_err();
            if last {
                return Ok(());
            }
            if consecutive_errors >= 3 {
                return Err("连续 3 条关系判定失败，已停止".into());
            }
        }
    }
    Ok(())
}

#[derive(Debug, Clone)]
pub struct VetProgress {
    pub name: String,
    pub is_person: bool,
    pub done: u32,
    pub total: u32,
    pub error: Option<String>,
}

static CANCEL_VET: AtomicBool = AtomicBool::new(false);

pub fn cancel_vet() {
    CANCEL_VET.store(true, Ordering::SeqCst);
}

/// Is this candidate a character, or a common word that happens to stand where a
/// name stands (陈平安伸手道)? The statistics answer this for the easy ends and
/// hand over the middle; see `novel_core::cast::DENSITY_FLOOR`.
///
/// The two answers must not be prefixes of one another. 「是」/「不是」 would be
/// read backwards by [`tail_pick`], which scans for the last vocabulary word and
/// would find the 是 inside 不是.
fn is_a_person(name: &str, sample: &str) -> Result<bool, String> {
    const VOCAB: &[&str] = &["人物", "词语"];
    let system = "你在读一本中文网络小说。给你一个词，判断它是这本书里某个人物的称呼，\
还是一个普通词语。人物包括姓名、外号、代称（例如 陈平安、青衣小童、杨老头）。\
普通词语包括动作、时间、指代（例如 伸手、回头、后者、先前、比如）。\
想清楚后，最后只回答「人物」或「词语」两个词之一。";
    let user = if sample.is_empty() {
        format!("词：{name}\n它是人物还是词语？")
    } else {
        format!("词：{name}\n原文例句：{sample}\n它是人物还是词语？")
    };
    let (mut person, mut word) = (0, 0);
    for _ in 0..3 {
        let raw = chat_once(system, &user, 512, 0.7)?;
        match tail_pick(&raw, VOCAB) {
            Some("人物") => person += 1,
            Some("词语") => word += 1,
            _ => {}
        }
        // Majority of 3 is already decided once either side reaches 2.
        if person == 2 || word == 2 {
            break;
        }
    }
    if person == 0 && word == 0 {
        return Err("模型没有给出可用判断".into());
    }
    // A tie keeps the candidate: the scan already thought it was a person, and
    // deleting someone real is worse than leaving one stray word on the canvas.
    Ok(person >= word)
}

/// Rule on every borderline candidate the model has not seen yet, streaming each
/// verdict. Verdicts are written to the database as they land, so a cancelled
/// run keeps what it paid for.
pub fn vet_names(
    path: String,
    book_id: i64,
    up_to_chapter: i64,
    top: u32,
    sink: StreamSink<VetProgress>,
) -> Result<(), String> {
    CANCEL_VET.store(false, Ordering::SeqCst);
    let mut context = VET_CONTEXT;
    let mut slots = VET_SLOTS;
    inference_backend().prepare_chat_slots(context, slots)?;
    book::ensure_loaded(&path)?;

    let pending = book::unjudged_names(&path, book_id, up_to_chapter, top)?;
    let total = pending.len() as u32;
    let mut consecutive_errors = 0;
    let mut done = 0u32;
    let mut rest = pending.as_slice();

    while !rest.is_empty() {
        if CANCEL_VET.load(Ordering::SeqCst) {
            break;
        }
        let (batch, after) = rest.split_at(rest.len().min(slots as usize));
        rest = after;
        let mut results: Vec<Result<bool, String>> = std::thread::scope(|scope| {
            let asks: Vec<_> = batch
                .iter()
                .map(|(name, sample)| scope.spawn(move || is_a_person(name, sample)))
                .collect();
            asks.into_iter()
                .map(|h| h.join().unwrap_or_else(|_| Err("引擎请求异常".into())))
                .collect()
        });
        if context < FULL_CONTEXT
            && results
                .iter()
                .any(|r| matches!(r, Err(e) if e.contains("400")))
        {
            context = FULL_CONTEXT;
            slots = 1;
            inference_backend().prepare_chat_slots(context, slots)?;
            for (r, (name, sample)) in results.iter_mut().zip(batch) {
                if matches!(r, Err(e) if e.contains("400")) {
                    *r = is_a_person(name, sample);
                }
            }
        }
        for ((name, _), res) in batch.iter().zip(results) {
            let (is_person, error) = match res {
                Ok(v) => {
                    consecutive_errors = 0;
                    let _ = book::remember_name(book_id, name, v);
                    (v, None)
                }
                Err(e) => {
                    consecutive_errors += 1;
                    (true, Some(e))
                }
            };
            done += 1;
            let closed = sink
                .add(VetProgress {
                    name: name.clone(),
                    is_person,
                    done,
                    total,
                    error,
                })
                .is_err();
            if closed {
                return Ok(());
            }
            if consecutive_errors >= 3 {
                return Err("连续 3 个人名判定失败，已停止".into());
            }
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Semantic search: an offline index of the book, queried only over what has
// been read.
// ---------------------------------------------------------------------------

/// BGE was trained with an instruction on the query side and none on the
/// document side. Embedding a query as if it were a passage costs real recall,
/// and it is one line to get right.
const QUERY_PREFIX: &str = "为这个句子生成表示以用于检索相关文章：";

/// Chunks per embedding request. The engine batches internally; the point here
/// is amortizing the HTTP round trip without building a megabyte-long body.
#[cfg(target_os = "android")]
const EMBED_BATCH: usize = 4;
#[cfg(not(target_os = "android"))]
const EMBED_BATCH: usize = 16;

/// Below this cosine, a "hit" is the index apologizing. Better to say nothing
/// was found than to send the reader to a chapter that has nothing to do with
/// the question.
const SCORE_FLOOR: f32 = 0.35;

/// Text in, unit vectors out. The only thing the model does for search.
fn embed(texts: &[String]) -> Result<Vec<Vec<f32>>, String> {
    let body = json!({ "input": texts, "model": "embedding" });
    let (status, resp) = inference_backend().embeddings(&body, 300)?;
    if status != 200 {
        return Err(format!("嵌入引擎返回 {status}"));
    }
    let v: Value = serde_json::from_slice(&resp).map_err(|e| format!("嵌入响应不是 JSON: {e}"))?;
    let data = v["data"].as_array().ok_or("嵌入响应缺少 data")?;
    if data.len() != texts.len() {
        return Err(format!(
            "嵌入数量不符：要 {}，得 {}",
            texts.len(),
            data.len()
        ));
    }

    let mut out = Vec::with_capacity(data.len());
    for d in data {
        let e = &d["embedding"];
        // Pooled output is a flat array. Some builds answer with one row per
        // token even when asked to pool; average those rather than failing.
        let mut vec: Vec<f32> = match e.as_array().and_then(|a| a.first()) {
            Some(Value::Array(_)) => {
                let rows = e.as_array().unwrap();
                let dim = rows[0].as_array().map(|r| r.len()).unwrap_or(0);
                let mut acc = vec![0.0f32; dim];
                for r in rows {
                    for (i, x) in r.as_array().ok_or("嵌入行不是数组")?.iter().enumerate() {
                        acc[i] += x.as_f64().unwrap_or(0.0) as f32;
                    }
                }
                acc
            }
            Some(_) => e
                .as_array()
                .unwrap()
                .iter()
                .map(|x| x.as_f64().unwrap_or(0.0) as f32)
                .collect(),
            None => return Err("嵌入为空".into()),
        };
        if vec.is_empty() {
            return Err("嵌入为空".into());
        }
        chunk::normalize(&mut vec);
        out.push(vec);
    }
    Ok(out)
}

#[derive(Debug, Clone)]
pub struct IndexProgress {
    pub chapter: u32,
    pub title: String,
    pub done: u32,
    pub total: u32,
    pub error: Option<String>,
}

#[derive(Debug, Clone)]
pub struct IndexStatus {
    /// Chapters that already carry vectors.
    pub indexed: u32,
    pub total: u32,
    pub has_model: bool,
}

pub fn index_status(path: String, book_id: i64) -> Result<IndexStatus, String> {
    // Reachable from the shelf, where the book has never been opened.
    book::ensure_loaded(&path)?;
    let total = book::chapter_titles(&path)?.len() as u32;
    let indexed = {
        let mut guard = book::store().lock().unwrap();
        let s = guard.as_mut().ok_or("数据库未初始化")?;
        s.indexed_chapters(book_id)
            .map_err(|e| format!("{e}"))?
            .len() as u32
    };
    Ok(IndexStatus {
        indexed,
        total,
        has_model: find_gguf(ai_dir()?, true).is_some(),
    })
}

pub fn drop_index(book_id: i64) -> Result<(), String> {
    let guard = book::store().lock().unwrap();
    let s = guard.as_ref().ok_or("数据库未初始化")?;
    s.drop_index(book_id).map_err(|e| format!("{e}"))
}

/// Embed every chapter that has no vectors yet, front to back. Resumable by
/// construction, exactly like enrichment: what is on disk is done, and a re-run
/// after a crash or a cancel only sees what is left.
pub fn cancel_index() {
    CANCEL_INDEX.store(true, Ordering::SeqCst);
}

pub fn index_book(
    path: String,
    book_id: i64,
    sink: StreamSink<IndexProgress>,
) -> Result<(), String> {
    CANCEL_INDEX.store(false, Ordering::SeqCst);
    inference_backend().prepare_embeddings()?;
    book::ensure_loaded(&path)?;
    let titles = book::chapter_titles(&path)?;

    let done_already: std::collections::HashSet<i64> = {
        let mut guard = book::store().lock().unwrap();
        let s = guard.as_mut().ok_or("数据库未初始化")?;
        s.indexed_chapters(book_id)
            .map_err(|e| format!("{e}"))?
            .into_iter()
            .collect()
    };
    let todo: Vec<usize> = (0..titles.len())
        .filter(|i| !done_already.contains(&(*i as i64)))
        .collect();
    let total = todo.len() as u32;

    let mut consecutive_errors = 0;
    for (n, idx) in todo.into_iter().enumerate() {
        if CANCEL_INDEX.load(Ordering::SeqCst) {
            break;
        }
        let result = book::chapter_chunks(&path, idx as u32).and_then(|chunks| {
            let mut rows: Vec<(i64, i64, Vec<u8>)> = Vec::with_capacity(chunks.len());
            for batch in chunks.chunks(EMBED_BATCH) {
                if CANCEL_INDEX.load(Ordering::SeqCst) {
                    return Ok(None);
                }
                let texts: Vec<String> = batch.iter().map(|c| c.text.clone()).collect();
                for (c, v) in batch.iter().zip(embed(&texts)?) {
                    rows.push((c.start as i64, c.end as i64, chunk::quantize(&v)));
                }
            }
            if CANCEL_INDEX.load(Ordering::SeqCst) {
                return Ok(None);
            }
            Ok(Some(rows))
        });

        let progress = match result {
            Ok(None) => break,
            Ok(Some(rows)) => {
                consecutive_errors = 0;
                {
                    let mut guard = book::store().lock().unwrap();
                    let s = guard.as_mut().ok_or("数据库未初始化")?;
                    s.set_chunks(book_id, idx as i64, &rows)
                        .map_err(|e| format!("{e}"))?;
                }
                IndexProgress {
                    chapter: idx as u32,
                    title: titles[idx].clone(),
                    done: n as u32 + 1,
                    total,
                    error: None,
                }
            }
            Err(e) => {
                consecutive_errors += 1;
                IndexProgress {
                    chapter: idx as u32,
                    title: titles[idx].clone(),
                    done: n as u32,
                    total,
                    error: Some(e),
                }
            }
        };
        if sink.add(progress).is_err() {
            break;
        }
        if consecutive_errors >= 3 {
            return Err("连续 3 章失败，已停止".into());
        }
        background_rest(1200, 250);
    }
    Ok(())
}

/// Search the book, through `up_to_chapter`, by meaning and by the words
/// together ([chunk::rank_hybrid]).
pub fn semantic_search(
    path: String,
    book_id: i64,
    query: String,
    up_to_chapter: i64,
    k: u32,
) -> Result<Vec<SearchHit>, String> {
    let query = query.trim();
    if query.is_empty() {
        return Ok(Vec::new());
    }
    inference_backend().prepare_embeddings()?;
    let q = embed(&[format!("{QUERY_PREFIX}{query}")])?
        .pop()
        .ok_or("查询嵌入失败")?;

    let rows = {
        let mut guard = book::store().lock().unwrap();
        let s = guard.as_mut().ok_or("数据库未初始化")?;
        s.chunk_vectors(book_id, up_to_chapter)
            .map_err(|e| format!("{e}"))?
    };
    if rows.is_empty() {
        return Err("这本书还没有建立索引".into());
    }

    let titles = book::chapter_titles(&path)?;
    let hits = book::with_text(&path, |text| {
        let texts: Vec<&str> = rows
            .iter()
            .map(|(_, s, e, _)| {
                // Inside char boundaries, as [book::snippet] reads a span.
                let (mut s, mut e) = (*s as usize, (*e as usize).min(text.len()));
                while s < e && !text.is_char_boundary(s) {
                    s += 1;
                }
                while e > s && !text.is_char_boundary(e) {
                    e -= 1;
                }
                &text[s..e]
            })
            .collect();
        chunk::rank_hybrid(&q, query, &rows, &texts, k as usize, 2, SCORE_FLOOR)
    })?;
    Ok(hits
        .into_iter()
        .map(|h| SearchHit {
            chapter: h.chapter as u32,
            title: titles.get(h.chapter as usize).cloned().unwrap_or_default(),
            start: h.start,
            text: book::snippet(&path, h.start, h.end, 90).unwrap_or_default(),
            score: h.score,
        })
        .collect())
}

// ── 排雷 ──────────────────────────────────────────────────────────────────
//
// A content-warning scan: the reader asks, before starting a book, whether it
// contains the thing they cannot stand. It is built out of exactly one part of
// the AI stack — retrieval — and deliberately not out of the other.
//
// The chat model is not used here, and that is a measured decision rather than
// a shortcut. Asked to judge whether a passage depicts a betrayal, Qwen3-0.6B
// scores 14/18 on a hand-written set at best, and its errors include reading a
// couple's own wedding night as adultery; every attempt to teach it the
// exclusion collapsed its recall to nearly zero. A verdict from it would be
// confidently wrong often enough to make a reader drop a book for a lie.
//
// So this feature returns passages and no verdict. The retriever is good at
// what it is actually good at — collecting a broad candidate set, removing
// verbatim repeats, and putting a small number of distinct passages in front of
// the reader. The reader, who can tell a wedding night from a betrayal in three
// seconds, does the judging. Nothing here ever says a book is clean: not finding
// a passage is not evidence of absence, and the UI says so.

/// A broad first pass gives repeated scenes room to be removed without leaving
/// the reader with only two or three results. This is intentionally fixed
/// rather than tied to the number of cards shown by the UI.
const LANDMINE_CANDIDATE_POOL: usize = 80;

/// Return the hit plus its immediately adjacent indexed chunks in the same
/// chapter. A relationship fact and the event it changes often straddle a
/// 250-character indexing boundary; showing only the winning chunk can remove
/// exactly the sentence a human needs in order to judge it.
fn landmine_context_spans(hit: &chunk::Hit, rows: &[(i64, i64, i64, Vec<u8>)]) -> Vec<(i64, i64)> {
    let previous = rows
        .iter()
        .filter(|(chapter, _, end, _)| *chapter == hit.chapter && *end <= hit.start)
        .max_by_key(|(_, _, end, _)| *end)
        .map(|(_, start, end, _)| (*start, *end));
    let next = rows
        .iter()
        .filter(|(chapter, start, _, _)| *chapter == hit.chapter && *start >= hit.end)
        .min_by_key(|(_, start, _, _)| *start)
        .map(|(_, start, end, _)| (*start, *end));

    let mut spans = Vec::with_capacity(3);
    if let Some(span) = previous {
        spans.push(span);
    }
    spans.push((hit.start, hit.end));
    if let Some(span) = next {
        spans.push(span);
    }
    spans
}

fn normalized_evidence(text: &str) -> Vec<char> {
    text.chars()
        .filter(|c| !c.is_whitespace() && !c.is_ascii_punctuation())
        .flat_map(char::to_lowercase)
        .collect()
}

/// Conservative repeat detection, not an AI claim that two descriptions refer
/// to the same fictional event. We merge only substantial verbatim overlap:
/// either the normalized excerpts are identical, or they share an uninterrupted
/// run of 64 characters. Paraphrased recaps remain separate cards.
fn repeats_original(a: &[char], b: &[char]) -> bool {
    const EXACT_MIN: usize = 24;
    const SHARED_RUN: usize = 64;

    if a.len() >= EXACT_MIN && a == b {
        return true;
    }
    if a.len() < SHARED_RUN || b.len() < SHARED_RUN {
        return false;
    }

    let (shorter, longer) = if a.len() <= b.len() { (a, b) } else { (b, a) };
    let windows: std::collections::HashSet<Vec<char>> =
        shorter.windows(SHARED_RUN).map(|w| w.to_vec()).collect();
    longer.windows(SHARED_RUN).any(|w| windows.contains(w))
}

fn landmine_context(
    path: &str,
    hit: &chunk::Hit,
    rows: &[(i64, i64, i64, Vec<u8>)],
) -> Result<(String, Vec<char>), String> {
    let spans = landmine_context_spans(hit, rows);
    let mut original = Vec::with_capacity(spans.len());
    for (start, end) in &spans {
        let text = book::snippet(path, *start, *end, 340)?;
        if !text.is_empty() {
            original.push(text);
        }
    }
    let joined = original.join("\n\n");
    let fingerprint = normalized_evidence(&joined);
    Ok((joined, fingerprint))
}

/// A landmine the scan knows how to look for. Fixed set, by request: an
/// arbitrary query would have an uncalibrated meaning and no honest way to
/// present its results.
#[derive(Debug, Clone)]
pub struct Landmine {
    pub id: String,
    pub name: String,
    /// What the reader is actually asking, in their words.
    pub note: String,
}

/// Several phrasings each: novels write the same event as 出轨, 私通, 失身 or
/// 被夺, and a single query sentence only finds the one it happens to resemble.
fn landmine_queries(id: &str) -> Option<&'static [&'static str]> {
    match id {
        "ntr" => Some(&[
            "她背着自己的男人和别人上了床",
            "妻子与其他男人私通、偷情",
            "他的女人被别的男人夺走、占有",
            "得知妻子出轨后他愤怒屈辱",
        ]),
        "chastity" => Some(&[
            "她已经不是处子之身，早就被别的男人碰过",
            "她向他坦白自己曾与他人有过关系",
            "他发现她并非完璧之身",
            "她的第一次给了另一个男人",
        ]),
        _ => None,
    }
}

pub fn landmines() -> Vec<Landmine> {
    vec![
        Landmine {
            id: "ntr".into(),
            name: "绿帽 / NTR".into(),
            note: String::new(),
        },
        Landmine {
            id: "chastity".into(),
            name: "女主非处".into(),
            note: String::new(),
        },
    ]
}

/// Where a scan has got to. The work is short but it is not instant — a cold
/// engine can take half a minute to load its weights, and a big book has to be
/// decoded and cut before anything can be read out of it. A screen that says
/// nothing for thirty seconds is indistinguishable from a screen that has hung,
/// which is exactly what it looked like before this existed.
#[derive(Debug, Clone)]
pub struct ScanProgress {
    /// What is happening now, in the reader's words.
    pub phase: String,
    /// Seconds spent so far in a phase that cannot know its own length; 0 in the
    /// ones that are quick. Nothing here fakes a percentage it does not have.
    pub waited: u32,
    /// Paragraphs being compared, once that number is known.
    pub total: u32,
    /// Set exactly once, on the final event. The scan is over when this arrives.
    pub hits: Option<Vec<SearchHit>>,
}

/// Scan the **whole book**, not the part already read.
///
/// Every other retrieval path in this app is capped at the reader's current
/// chapter, and that cap is the reason none of them can spoil anything. Here it
/// is off on purpose: a warning about chapter 700 is worthless to someone
/// standing at chapter 1, and telling them anyway is the entire point of the
/// feature. It is why nothing calls this unless the reader taps it by name.
pub fn scan_landmine(
    path: String,
    book_id: i64,
    id: String,
    k: u32,
    sink: StreamSink<ScanProgress>,
) -> Result<(), String> {
    let say = |phase: &str, waited: u32, total: u32| {
        let _ = sink.add(ScanProgress {
            phase: phase.into(),
            waited,
            total,
            hits: None,
        });
    };
    let queries = landmine_queries(&id).ok_or("未知的雷点")?;

    say("正在打开书籍…", 0, 0);
    book::ensure_loaded(&path)?;

    if !health(EMBED_PORT) {
        say("正在启动本机引擎…", 0, 0);
    }
    ensure_embedder_with(|secs| say("正在启动本机引擎…", secs, 0))?;

    say("正在理解要找的东西…", 0, 0);
    let qs = embed(
        &queries
            .iter()
            .map(|q| format!("{QUERY_PREFIX}{q}"))
            .collect::<Vec<_>>(),
    )?;

    say("正在读取全书索引…", 0, 0);
    let rows = {
        let mut guard = book::store().lock().unwrap();
        let s = guard.as_mut().ok_or("数据库未初始化")?;
        // i64::MAX: no spoiler cap. See above.
        s.chunk_vectors(book_id, i64::MAX)
            .map_err(|e| format!("{e}"))?
    };
    if rows.is_empty() {
        return Err("这本书还没有建立索引".into());
    }

    say("正在比对全书原文…", 0, rows.len() as u32);
    let titles = book::chapter_titles(&path)?;
    let display_k = (k as usize).clamp(1, 12);
    // Keep two candidates per chapter in the broad pass. Nearby duplicates are
    // removed from their expanded original text below, while two genuinely
    // separate scenes in one long chapter are allowed to survive.
    let candidates = chunk::rank_multi(&qs, &rows, LANDMINE_CANDIDATE_POOL.max(display_k), 2);
    let mut fingerprints: Vec<Vec<char>> = Vec::new();
    let mut hits: Vec<SearchHit> = Vec::with_capacity(display_k);
    for h in candidates {
        let (text, fingerprint) = landmine_context(&path, &h, &rows)?;
        if fingerprint.is_empty()
            || fingerprints
                .iter()
                .any(|seen| repeats_original(&fingerprint, seen))
        {
            continue;
        }
        fingerprints.push(fingerprint);
        hits.push(SearchHit {
            chapter: h.chapter as u32,
            title: titles.get(h.chapter as usize).cloned().unwrap_or_default(),
            start: h.start,
            text,
            score: h.score,
        });
        if hits.len() == display_k {
            break;
        }
    }

    let _ = sink.add(ScanProgress {
        phase: "完成".into(),
        waited: 0,
        total: rows.len() as u32,
        hits: Some(hits),
    });
    Ok(())
}

// ── 问问挚阅（书内通用问答）──────────────────────────────────────────────────

#[derive(Debug, Clone)]
pub struct AskBookSource {
    pub chapter: u32,
    pub title: String,
    pub start: i64,
    pub snippet: String,
}

#[derive(Debug, Clone)]
pub struct AskBookRecord {
    pub id: i64,
    pub question: String,
    pub answer: String,
    pub sources: Vec<AskBookSource>,
    pub created_at: i64,
}

#[derive(Debug, Clone)]
pub struct AskBookEvent {
    /// "searching" | "thinking" | "answering" | "done"
    pub phase: String,
    /// Incremental visible answer text when phase == "answering".
    pub delta: String,
    /// Complete final answer when phase == "done".
    pub answer: String,
    /// Clickable chapter sources (attached on "thinking" and "done").
    pub sources: Vec<AskBookSource>,
}

/// Filters `<think>...</think>` blocks from a live token stream (handling both
/// `reasoning_content` deltas and inline `<think>` tags split across tokens).
struct ThinkStreamParser {
    in_think: bool,
    started_visible: bool,
    pending: String,
}

impl ThinkStreamParser {
    fn new() -> Self {
        Self {
            in_think: false,
            started_visible: false,
            pending: String::new(),
        }
    }

    /// Feed a streamed token. Returns any newly visible answer text to display.
    fn push(&mut self, is_reasoning: bool, token: &str) -> String {
        if is_reasoning || token.is_empty() {
            return String::new();
        }
        self.pending.push_str(token);
        let mut out = String::new();

        loop {
            if self.in_think {
                if let Some(pos) = self.pending.find("</think>") {
                    let after = pos + "</think>".len();
                    self.pending.drain(..after);
                    self.in_think = false;
                    continue;
                }
                // Keep at most the tail that could be a partial "</think>" tag
                let keep = "</think>".len().saturating_sub(1);
                if self.pending.len() > keep {
                    let mut cut = self.pending.len() - keep;
                    while cut > 0 && !self.pending.is_char_boundary(cut) {
                        cut -= 1;
                    }
                    self.pending.drain(..cut);
                }
                break;
            }

            if !self.started_visible {
                let trimmed = self.pending.trim_start();
                if trimmed.is_empty() {
                    break;
                }
                if trimmed.starts_with("<think>") {
                    let lead = self.pending.len() - trimmed.len();
                    self.pending.drain(..lead + "<think>".len());
                    self.in_think = true;
                    continue;
                }
                if "<think>".starts_with(trimmed) {
                    // Could still be the start of "<think>" across split tokens.
                    break;
                }
                // First visible character is not `<think>`: trim leading whitespace once.
                let lead = self.pending.len() - trimmed.len();
                self.pending.drain(..lead);
                self.started_visible = true;
            }

            // Visible mode: watch out for a late `<think>` tag just in case.
            if let Some(pos) = self.pending.find("<think>") {
                out.push_str(&self.pending[..pos]);
                self.pending.drain(..pos + "<think>".len());
                self.in_think = true;
                continue;
            }
            let keep = "<think>".len().saturating_sub(1);
            if self.pending.len() > keep {
                let mut cut = self.pending.len() - keep;
                while cut > 0 && !self.pending.is_char_boundary(cut) {
                    cut -= 1;
                }
                out.push_str(&self.pending[..cut]);
                self.pending.drain(..cut);
            }
            break;
        }
        out
    }

    fn finish(self) -> String {
        if self.in_think {
            return String::new();
        }
        if !self.started_visible {
            self.pending.trim_start().to_string()
        } else {
            self.pending
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AskRoute {
    StyleSample,
    EndingScope,
    OpeningScope,
    LandmineOrRelation,
    GeneralHybrid,
}

const AUTHOR_NOTE_PATTERNS: &[&str] = &[
    "求月票",
    "求订阅",
    "求推荐票",
    "完本感言",
    "上架感言",
    "请假条",
    "明天两更",
    "一天一更",
    "读者弃书",
    "书友群",
    "[起][点]",
    "新书世界观",
    "题材诞生之初",
    "写第一序列",
    "感谢盟主",
    "打赏加更",
    "起点读书APP",
];

const TITLE_NOISE_PATTERNS: &[&str] = &[
    "感言", "请假", "番外", "单章", "新书", "推书", "致歉", "后记", "彩蛋",
];

fn is_ask_noise_chunk(chapter: i64, title: &str, text: &str) -> bool {
    if chapter <= 0 {
        return true;
    }
    if TITLE_NOISE_PATTERNS.iter().any(|k| title.contains(k)) {
        return true;
    }
    if text.chars().count() < 40 {
        return true;
    }
    AUTHOR_NOTE_PATTERNS.iter().any(|k| text.contains(k))
}

fn contains_any(haystack: &str, needles: &[&str]) -> bool {
    needles.iter().any(|k| haystack.contains(k))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LandmineKind {
    Ntr,
    Chastity,
    Plagiarism,
    Saint,
    Simp,
    Angst,
}

fn detect_landmine_kind(question: &str) -> Option<LandmineKind> {
    if contains_any(question, &["绿帽", "出轨", "NTR", "ntr", "戴绿", "红杏", "私通", "偷情"]) {
        return Some(LandmineKind::Ntr);
    }
    if contains_any(question, &["非处", "破鞋", "完璧", "处女", "处子", "第一次", "前夫", "寡妇"]) {
        return Some(LandmineKind::Chastity);
    }
    if contains_any(question, &["文抄公", "抄诗", "抄歌", "文抄", "搬运前世", "抄前世"]) {
        return Some(LandmineKind::Plagiarism);
    }
    if contains_any(question, &["圣母", "过度心软", "放过仇人"]) {
        return Some(LandmineKind::Saint);
    }
    if contains_any(question, &["舔狗", "卑微讨好", "倒贴"]) {
        return Some(LandmineKind::Simp);
    }
    if contains_any(question, &["虐主", "虐心", "受虐", "憋屈", "发刀", "刀子"]) {
        return Some(LandmineKind::Angst);
    }
    None
}

fn classify_ask_route(question: &str, has_side_cast: bool) -> AskRoute {
    if detect_landmine_kind(question).is_some() {
        return AskRoute::LandmineOrRelation;
    }
    if contains_any(
        question,
        &[
            "文笔", "语言风格", "文风", "描写", "可读性", "白不白", "小白文", "节奏", "慢热",
            "适合什么", "劝退",
        ],
    ) {
        return AskRoute::StyleSample;
    }
    if !has_side_cast
        && contains_any(
            question,
            &["大结局", "结局", "结尾", "烂尾", "最后怎么样", "完结"],
        )
    {
        return AskRoute::EndingScope;
    }
    if contains_any(
        question,
        &[
            "开局", "前期", "初期", "金手指", "外挂", "力量体系", "境界", "世界观", "穿越",
        ],
    ) {
        return AskRoute::OpeningScope;
    }
    if contains_any(
        question,
        &["后宫", "单女主", "多女主", "无女主", "情感关系", "感情线"],
    ) {
        return AskRoute::LandmineOrRelation;
    }
    AskRoute::GeneralHybrid
}

fn clean_ask_answer(raw: &str) -> String {
    let mut s = raw.trim();
    if let Some(end) = s.find("</think>") {
        s = s[end + "</think>".len()..].trim_start();
    } else if s.starts_with("<think>") {
        // Incomplete thinking block if hit token cap: keep whatever follows a blank line or trim tag.
        s = s.trim_start_matches("<think>").trim();
    }
    s.trim().to_string()
}

fn slice_utf8_clamped(text: &str, start: i64, end: i64) -> &str {
    let len = text.len();
    let mut s = (start.max(0) as usize).min(len);
    let mut e = (end.max(0) as usize).min(len);
    while s < e && !text.is_char_boundary(s) {
        s += 1;
    }
    while e > s && !text.is_char_boundary(e) {
        e -= 1;
    }
    &text[s..e]
}

fn take_chars(text: &str, max_chars: usize) -> String {
    text.trim().chars().take(max_chars).collect()
}

fn extract_cjk_terms(question: &str) -> Vec<String> {
    const STOP: &[&str] = &[
        "这本书", "本书", "主角", "怎么", "什么", "有没有", "如何", "特点", "印象", "深刻",
        "他们", "平时", "人物", "最后", "结局", "怎么样", "是不是", "一下", "一下吗", "可以",
    ];
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in question.chars() {
        if ('\u{4E00}'..='\u{9FFF}').contains(&ch) {
            cur.push(ch);
        } else {
            if !cur.is_empty() {
                let len = cur.chars().count();
                if (2..=5).contains(&len) && !STOP.contains(&cur.as_str()) {
                    out.push(cur.clone());
                }
                cur.clear();
            }
        }
    }
    if !cur.is_empty() {
        let len = cur.chars().count();
        if (2..=5).contains(&len) && !STOP.contains(&cur.as_str()) {
            out.push(cur);
        }
    }
    out
}

/// Answer an arbitrary reader question about a book using the dual-model local
/// stack (BGE embeddings + Qwen3 chat in thinking mode), streaming phase and
/// answer deltas back to the UI.
pub fn ask_book(
    path: String,
    book_id: i64,
    question: String,
    sink: StreamSink<AskBookEvent>,
) -> Result<(), String> {
    let question = question.trim().to_string();
    if question.is_empty() {
        return Err("请先输入想问的问题".into());
    }

    let _ = sink.add(AskBookEvent {
        phase: "searching".into(),
        delta: String::new(),
        answer: String::new(),
        sources: Vec::new(),
    });

    book::ensure_loaded(&path)?;
    inference_backend().prepare_embeddings()?;
    inference_backend().prepare_chat(CAST_CONTEXT)?;

    let (book_meta, rows, narrative) = {
        let mut guard = book::store().lock().unwrap();
        let s = guard.as_mut().ok_or("数据库未初始化")?;
        let meta = s
            .library()
            .map_err(|e| format!("{e}"))?
            .into_iter()
            .find(|b| b.id == book_id)
            .ok_or("找不到这本书的记录")?;
        let rows = s
            .chunk_vectors(book_id, i64::MAX)
            .map_err(|e| format!("{e}"))?;
        let nf = s
            .narrative_focus(
                book_id,
                novel_core::focus::FOCUS_VERSION,
                meta.total_bytes,
                meta.chapter_count,
            )
            .ok()
            .flatten();
        (meta, rows, nf)
    };

    if rows.is_empty() {
        return Err("这本书还没有建立语义索引，请先在当前页面建立索引".into());
    }

    let titles = book::chapter_titles(&path)?;
    let cast = book::scan_cached(&path, book_id, i64::MAX).ok().map(|(c, _)| c);

    let mut protagonist = String::new();
    let mut cast_names: Vec<String> = Vec::new();
    let mut top_cast_labels: Vec<String> = Vec::new();
    let mut rel_summary = String::new();

    if let Some(ref c) = cast {
        let mut sorted: Vec<&novel_core::cast::Person> = c.people.iter().collect();
        sorted.sort_by(|a, b| b.mentions.cmp(&a.mentions));
        if let Some(ref rel) = c.relationship {
            if !rel.protagonist.trim().is_empty() {
                protagonist = rel.protagonist.clone();
            }
            let confirmed: Vec<String> = rel
                .people
                .iter()
                .filter(|p| p.confirmed || p.sustained || p.possible)
                .take(4)
                .map(|p| format!("{}({})", p.name, p.status))
                .collect();
            if confirmed.is_empty() {
                rel_summary = format!("感情结构：{}", rel.label);
            } else {
                rel_summary = format!("感情结构：{}（{}）", rel.label, confirmed.join("、"));
            }
        }
        if protagonist.is_empty() {
            if let Some(first) = sorted.first() {
                protagonist = first.name.clone();
            }
        }
        for p in sorted.iter().take(10) {
            cast_names.push(p.name.clone());
            if top_cast_labels.len() < 8 {
                top_cast_labels.push(format!("{}({}次)", p.name, p.mentions));
            }
        }
    }

    let mentioned_cast: Vec<String> = cast_names
        .iter()
        .filter(|name| question.contains(name.as_str()))
        .cloned()
        .collect();
    let side_cast: Vec<String> = mentioned_cast
        .iter()
        .filter(|name| *name != &protagonist)
        .cloned()
        .collect();

    let route = classify_ask_route(&question, !side_cast.is_empty());
    let landmine_kind = detect_landmine_kind(&question);

    let mut heroines: Vec<String> = Vec::new();
    if let Some(ref c) = cast {
        if let Some(ref rel) = c.relationship {
            for p in &rel.people {
                if p.confirmed || p.sustained {
                    heroines.push(p.name.clone());
                }
            }
        }
    }

    // Build clean chunk view inside `with_text`
    struct CleanChunk {
        chapter: i64,
        start: i64,
        text: String,
        vec_idx: usize,
    }

    let clean_chunks: Vec<CleanChunk> = book::with_text(&path, |full_text| {
        let mut out = Vec::with_capacity(rows.len());
        for (i, (ch, start, end, _)) in rows.iter().enumerate() {
            let title = titles.get(*ch as usize).map(String::as_str).unwrap_or("");
            let slice = slice_utf8_clamped(full_text, *start, *end).trim();
            if is_ask_noise_chunk(*ch, title, slice) {
                continue;
            }
            out.push(CleanChunk {
                chapter: *ch,
                start: *start,
                text: slice.to_string(),
                vec_idx: i,
            });
        }
        out
    })?;

    if clean_chunks.is_empty() {
        return Err("这本书的索引正文为空，请重新建立索引".into());
    }

    let max_clean_ch = clean_chunks
        .iter()
        .map(|c| c.chapter)
        .max()
        .unwrap_or(book_meta.chapter_count);

    // Select passages according to route (with optional tag for contrastive retrieval)
    let mut selected_indices: Vec<usize> = Vec::new();
    let mut selected_tags: Vec<&'static str> = Vec::new();

    // Helper: rank clean_chunks by multi-query cosine + lead/anchor boost, 1 per chapter.
    let rank_landmine = |qs: &[&str], anchors: &[&str], k: usize, exclude: &[usize]| -> Result<Vec<usize>, String> {
        let prefixed: Vec<String> = qs.iter().map(|q| format!("{QUERY_PREFIX}{q}")).collect();
        let q_vecs = embed(&prefixed)?;
        let mut lead_names: Vec<&str> = Vec::new();
        if !protagonist.is_empty() {
            lead_names.push(protagonist.as_str());
        }
        for h in heroines.iter().take(3) {
            lead_names.push(h.as_str());
        }
        let mut scored: Vec<(f32, usize)> = clean_chunks
            .iter()
            .enumerate()
            .map(|(i, c)| {
                let packed = &rows[c.vec_idx].3;
                let mut best = f32::NEG_INFINITY;
                for qv in &q_vecs {
                    let s = chunk::cosine(qv, packed);
                    if s > best {
                        best = s;
                    }
                }
                (best, i)
            })
            .collect();
        scored.sort_by(|a, b| b.0.total_cmp(&a.0));
        scored.truncate(120);
        for (sc, idx) in &mut scored {
            let txt = &clean_chunks[*idx].text;
            if lead_names.iter().any(|n| txt.contains(n)) {
                *sc += 0.07;
            }
            let ah = anchors.iter().filter(|a| txt.contains(**a)).count();
            if ah > 0 {
                *sc += (0.03 * ah as f32).min(0.08);
            }
        }
        scored.sort_by(|a, b| b.0.total_cmp(&a.0));
        let mut out = Vec::with_capacity(k);
        let mut used_ch: std::collections::HashSet<i64> = exclude
            .iter()
            .map(|&i| clean_chunks[i].chapter)
            .collect();
        for (_, idx) in scored {
            if out.len() >= k {
                break;
            }
            let ch = clean_chunks[idx].chapter;
            if used_ch.insert(ch) {
                out.push(idx);
            }
        }
        Ok(out)
    };

    if let Some(lm) = landmine_kind {
        match lm {
            LandmineKind::Saint => {
                let pos = rank_landmine(
                    &[
                        "明知敌人罪大恶极却心软饶他一命放他离开",
                        "仇人跪地求饶他动了恻隐之心不忍下手",
                        "为了救无关紧要的陌生人置自己和同伴于险境",
                    ],
                    &["饶命", "求饶", "心软", "放过", "圣母", "恻隐", "不忍"],
                    3,
                    &[],
                )?;
                let neg = rank_landmine(
                    &[
                        "他毫不留情一剑斩杀敌人，果断出手绝不心软",
                        "面对仇人求饶他冷笑一声直接痛下杀手斩草除根",
                    ],
                    &["斩草除根", "杀伐", "痛下杀手", "绝不心软", "斩杀"],
                    2,
                    &pos,
                )?;
                for i in pos {
                    selected_indices.push(i);
                    selected_tags.push("疑似心软");
                }
                for i in neg {
                    selected_indices.push(i);
                    selected_tags.push("果断反例");
                }
            }
            LandmineKind::Simp => {
                let pos = rank_landmine(
                    &[
                        "主角卑微讨好女神、言听计从、毫无尊严地付出",
                        "女生冷漠嫌弃利用他，他却依然死心塌地倒贴",
                        "为了讨好喜欢的女人委屈自己甚至得罪朋友",
                    ],
                    &["讨好", "卑微", "舔", "女神", "嫌弃", "利用", "倒贴"],
                    3,
                    &[],
                )?;
                let neg = rank_landmine(
                    &[
                        "面对女生的无理要求他冷淡拒绝，保持底线和自尊",
                        "两人平等相处互相扶持，他并不卑微迁就",
                    ],
                    &["拒绝", "自尊", "底线", "平等", "冷淡"],
                    2,
                    &pos,
                )?;
                for i in pos {
                    selected_indices.push(i);
                    selected_tags.push("疑似讨好");
                }
                for i in neg {
                    selected_indices.push(i);
                    selected_tags.push("正常反例");
                }
            }
            LandmineKind::Ntr => {
                let hits = rank_landmine(
                    &[
                        "她背着自己的男人和别人上了床",
                        "妻子与其他男人私通、偷情、出轨",
                        "他的女人被别的男人夺走、占有、强占",
                        "得知妻子或恋人出轨后他愤怒屈辱",
                    ],
                    &["出轨", "偷情", "私通", "绿帽", "红杏", "失身", "背叛", "奸夫", "强占", "夺走"],
                    5,
                    &[],
                )?;
                for i in hits {
                    selected_indices.push(i);
                    selected_tags.push("");
                }
            }
            LandmineKind::Chastity => {
                let hits = rank_landmine(
                    &[
                        "她已经不是处子之身，早就被别的男人碰过",
                        "她向他坦白自己曾与前任或其他男人有过关系",
                        "他发现她并非完璧之身，第一次给了别人",
                        "她曾嫁作人妇、寡妇或有过前夫前男友",
                    ],
                    &["处子", "完璧", "第一次", "破身", "失身", "前夫", "寡妇", "嫁过", "碰过", "清白", "守宫砂", "初夜"],
                    5,
                    &[],
                )?;
                for i in hits {
                    selected_indices.push(i);
                    selected_tags.push("");
                }
            }
            LandmineKind::Plagiarism => {
                let hits = rank_landmine(
                    &[
                        "主角背诵抄写前世的唐诗宋词名句震惊众人",
                        "主角把前世地球的经典歌曲唱出来引爆全场",
                        "主角抄袭前世的小说、电影剧本或科学发明成名",
                        "在诗会文会上吟诗作对搬出古人千古绝句",
                    ],
                    &["唐诗", "宋词", "李白", "杜甫", "苏轼", "辛弃疾", "前世", "地球", "抄诗", "文抄", "歌词", "剧本", "诗会", "绝句", "名句"],
                    5,
                    &[],
                )?;
                for i in hits {
                    selected_indices.push(i);
                    selected_tags.push("");
                }
            }
            LandmineKind::Angst => {
                let hits = rank_landmine(
                    &[
                        "主角被废修为受尽屈辱惨遭背叛无力反抗",
                        "重要同伴、亲人或师长惨死牺牲令人悲痛泪目",
                        "主角长期被压迫折磨、命运悲惨充满绝望",
                    ],
                    &["惨死", "牺牲", "背叛", "屈辱", "绝望", "泪", "葬", "身死", "陨落", "折磨"],
                    5,
                    &[],
                )?;
                for i in hits {
                    selected_indices.push(i);
                    selected_tags.push("");
                }
            }
        }
    } else if route == AskRoute::StyleSample {
        let total = clean_chunks.len();
        for frac in [0.03_f64, 0.25, 0.55, 0.80] {
            let base = ((total as f64) * frac) as usize;
            let base = base.min(total - 1);
            let mut best = base;
            for offset in 0..15.min(total - base) {
                if clean_chunks[base + offset].text.chars().count() >= 180 {
                    best = base + offset;
                    break;
                }
            }
            if !selected_indices.contains(&best) {
                selected_indices.push(best);
            }
        }
    } else {
        let mut queries: Vec<String> = Vec::new();
        let mut boost_terms: Vec<String> = mentioned_cast.clone();
        if question.contains("主角") && !protagonist.is_empty() && !boost_terms.contains(&protagonist)
        {
            boost_terms.push(protagonist.clone());
        }

        let (ch_min, ch_max, max_per_ch) = match route {
            AskRoute::EndingScope => {
                queries.push(question.clone());
                queries.push(format!("{protagonist} 结局 最后 归宿 尾声"));
                ((max_clean_ch - 6).max(1), max_clean_ch, 2usize)
            }
            AskRoute::OpeningScope => {
                let mut open_cap = ((max_clean_ch * 12) / 100).clamp(30, 80);
                queries.push(question.clone());
                if contains_any(&question, &["金手指", "外挂", "特殊能力"]) {
                    queries.push(format!("{protagonist} 系统 能力 金手指 觉醒 获得 神秘"));
                } else if contains_any(&question, &["力量体系", "境界", "世界观"]) {
                    queries.push("修炼 境界 序列 等级 途径 灵气 世界观 划分".into());
                } else if contains_any(&question, &["开局", "前期", "初期", "危机", "转折"]) {
                    queries.push(format!("{protagonist} 穿越 危险 危机 遭遇 决定"));
                    open_cap = open_cap.min(40);
                }
                (1, open_cap, 2usize)
            }
            AskRoute::LandmineOrRelation => {
                if question.contains("舔狗") {
                    queries.push(format!("{protagonist} 讨好 卑微 追求 甘愿付出"));
                    queries.push(format!("{protagonist} 拒绝 傲慢 冷漠 羞辱 依然跟随"));
                } else if contains_any(&question, &["出轨", "绿帽", "NTR", "ntr"]) {
                    queries.push(format!("{protagonist} 出轨 背叛 别的男人 移情别恋 戴绿帽"));
                    queries.push(format!("{protagonist} 喜欢的人 嫁给别人 投入怀抱"));
                } else if contains_any(&question, &["受虐", "憋屈", "虐主"]) {
                    queries.push(format!("{protagonist} 屈辱 折磨 欺凌 忍气吞声 无力反抗"));
                    queries.push(format!("{protagonist} 惨败 重伤 悲惨 绝望 痛苦"));
                } else if contains_any(&question, &["虐心", "发刀", "刀子"]) {
                    queries.push(format!("{protagonist} 牺牲 死了 告别 眼泪 悲伤 永别"));
                    queries.push("战死 牺牲 葬礼 遗言 崩溃 痛哭".into());
                } else {
                    queries.push(format!("{protagonist} 喜欢 爱 恋人 妻子 告白 感情"));
                    queries.push(question.clone());
                }
                (1, max_clean_ch, 1usize)
            }
            AskRoute::GeneralHybrid | AskRoute::StyleSample => {
                // Side-character fate query: pull the last 2 appearances of that character!
                if !side_cast.is_empty()
                    && contains_any(&question, &["最后", "结局", "死了", "牺牲", "下场", "怎么了"])
                {
                    let target = &side_cast[0];
                    let mut last_hits: Vec<usize> = clean_chunks
                        .iter()
                        .enumerate()
                        .rev()
                        .filter(|(_, c)| c.text.contains(target.as_str()))
                        .map(|(i, _)| i)
                        .take(3)
                        .collect();
                    last_hits.reverse();
                    for idx in last_hits {
                        if selected_indices.len() < 2 {
                            selected_indices.push(idx);
                        }
                    }
                }
                for kw in extract_cjk_terms(&question) {
                    if !boost_terms.contains(&kw) {
                        boost_terms.push(kw);
                    }
                }
                queries.push(question.clone());
                if !protagonist.is_empty() && question.contains("主角") {
                    queries.push(question.replace("主角", &protagonist));
                }
                (1, max_clean_ch, 2usize)
            }
        };

        let prefixed: Vec<String> = queries
            .iter()
            .map(|q| format!("{QUERY_PREFIX}{q}"))
            .collect();
        let q_vecs = embed(&prefixed)?;

        let mut scored: Vec<(f32, usize)> = Vec::new();
        for (i, c) in clean_chunks.iter().enumerate() {
            if c.chapter < ch_min || c.chapter > ch_max {
                continue;
            }
            let packed = &rows[c.vec_idx].3;
            let mut best_sim = f32::NEG_INFINITY;
            for qv in &q_vecs {
                let s = chunk::cosine(qv, packed);
                if s > best_sim {
                    best_sim = s;
                }
            }
            scored.push((best_sim, i));
        }
        // Fallback to whole book if chapter range had no chunks
        if scored.is_empty() {
            for (i, c) in clean_chunks.iter().enumerate() {
                let packed = &rows[c.vec_idx].3;
                let mut best_sim = f32::NEG_INFINITY;
                for qv in &q_vecs {
                    let s = chunk::cosine(qv, packed);
                    if s > best_sim {
                        best_sim = s;
                    }
                }
                scored.push((best_sim, i));
            }
        }

        // Rerank top 300 semantic candidates with lexical/entity boost
        scored.sort_by(|a, b| b.0.total_cmp(&a.0));
        scored.truncate(300);
        if !boost_terms.is_empty() {
            for (score, idx) in &mut scored {
                let txt = &clean_chunks[*idx].text;
                let hits = boost_terms
                    .iter()
                    .filter(|t| txt.contains(t.as_str()))
                    .count();
                if hits > 0 {
                    *score += 0.06 * (hits.min(3) as f32);
                }
            }
            scored.sort_by(|a, b| b.0.total_cmp(&a.0));
        }

        let mut per_ch: std::collections::HashMap<i64, usize> = std::collections::HashMap::new();
        for &idx in &selected_indices {
            *per_ch.entry(clean_chunks[idx].chapter).or_insert(0) += 1;
        }
        for (_, idx) in scored {
            if selected_indices.len() >= 5 {
                break;
            }
            if selected_indices.contains(&idx) {
                continue;
            }
            let ch = clean_chunks[idx].chapter;
            let cnt = per_ch.entry(ch).or_insert(0);
            if *cnt >= max_per_ch {
                continue;
            }
            *cnt += 1;
            selected_indices.push(idx);
        }
    }

    // Build concise book dossier (only inject relationship line when relevant to avoid bleed)
    let mut dossier = vec![format!(
        "书名：《{}》｜作者：{}｜题材：{}｜约{}章",
        book_meta.title,
        book_meta.author.as_deref().unwrap_or("未知"),
        book_meta.genre_tags.as_deref().unwrap_or("未分类"),
        book_meta.chapter_count
    )];
    if !protagonist.is_empty() {
        dossier.push(format!(
            "核心人物：主角为{}；其他高频人物：{}",
            protagonist,
            top_cast_labels.join("、")
        ));
    }
    if !rel_summary.is_empty()
        && matches!(
            route,
            AskRoute::LandmineOrRelation | AskRoute::StyleSample | AskRoute::EndingScope
        )
    {
        dossier.push(rel_summary);
    }
    if let Some((career, romance, growth)) = narrative {
        dossier.push(format!(
            "叙事侧重：事业={career}，感情={romance}，成长={growth}"
        ));
    }

    let mut passages = Vec::with_capacity(selected_indices.len());
    let mut sources: Vec<AskBookSource> = Vec::new();
    let mut seen_source_ch: std::collections::HashSet<i64> = std::collections::HashSet::new();

    for (pos, idx) in selected_indices.iter().enumerate() {
        let c = &clean_chunks[*idx];
        let title = titles
            .get(c.chapter as usize)
            .cloned()
            .unwrap_or_else(|| format!("第{}章", c.chapter));
        let excerpt = if landmine_kind.is_some() {
            // Include slight neighboring context within the same chapter to avoid misreading out-of-context lines.
            let mut buf = String::new();
            if *idx > 0 && clean_chunks[*idx - 1].chapter == c.chapter {
                let prev = &clean_chunks[*idx - 1].text;
                let tail: String = prev.chars().rev().take(80).collect::<Vec<_>>().into_iter().rev().collect();
                buf.push_str(&tail);
            }
            buf.push_str(&take_chars(&c.text, 240));
            if *idx + 1 < clean_chunks.len() && clean_chunks[*idx + 1].chapter == c.chapter {
                buf.push_str(&take_chars(&clean_chunks[*idx + 1].text, 80));
            }
            buf
        } else {
            take_chars(&c.text, 300)
        };
        let tag = selected_tags.get(pos).copied().unwrap_or("");
        let header = if tag.is_empty() {
            format!("[第{}章 {}]", c.chapter, title)
        } else {
            format!("[{tag} · 第{}章 {}]", c.chapter, title)
        };
        passages.push(format!("{header}\n{excerpt}"));
        if sources.len() < 3 && seen_source_ch.insert(c.chapter) {
            sources.push(AskBookSource {
                chapter: c.chapter as u32,
                title,
                start: c.start,
                snippet: take_chars(&c.text, 80),
            });
        }
    }

    let sys_prompt = match landmine_kind {
        Some(LandmineKind::Ntr) => {
            "你是挚阅本地排雷助手。请根据【书籍档案】和【书内原文片段】，判断【主角的伴侣/恋人/女主】是否真的发生出轨、偷情或被他人占有。\
             要求：1. 严格区分：①主角伴侣确实发生；②只是路人/配角/反派的出轨（不算主角绿帽）；③只是调侃、怀疑、谣言、梦境或夫妻正常亲密；④高相关片段中未检出；\
             2. 若未命中，请诚实表述为“在检索到的高相关片段中未发现主角绿帽情节”，不要绝对断言；\
             3. 控制在130字以内，先给结论再给依据。"
        }
        Some(LandmineKind::Chastity) => {
            "你是挚阅本地排雷助手。请根据【书籍档案】和【书内原文片段】，判断【主要女主】是否明确被写为非处子、曾与他人发生性关系或嫁过人。\
             要求：1. 注意区分主角本人与女性角色，不要把男主说成女主；\
             2. 严格区分：①明确原文指向女主非处；②仅涉及配角/路人女性；③只是谣言调侃；④高相关片段中未检出；\
             3. 若未命中，请诚实表述为“在检索到的高相关片段中未发现相关情节”，控制在130字以内。"
        }
        Some(LandmineKind::Plagiarism) => {
            "你是挚阅本地排雷助手。请根据【书籍档案】和【书内原文片段】，判断主角是否把地球/前世的诗词、歌曲、小说、电影等抄写发表或装逼（文抄公）。\
             要求：1. 区分：①明确有文抄公情节（并说明是主线还是支线/高频玩梗）；②仅偶尔引用典故，不算文抄公；③未发现文抄公情节；\
             2. 结合片段举例，控制在130字以内，先给结论再给依据。"
        }
        Some(LandmineKind::Saint) => {
            "你是挚阅本地排雷助手。下面同时提供了【疑似心软】和【果断反例】两类片段，请对比判断主角是否属于“圣母”（无底线原谅仇人、为陌生人坑害自己人）。\
             要求：1. 不要因为主角讲道理或有底线善意就乱扣圣母帽子；\
             2. 第一句给出明确结论（如：不算圣母 / 略偏仁善但有底线 / 明显偏圣母），再简要说明依据，控制在130字以内。"
        }
        Some(LandmineKind::Simp) => {
            "你是挚阅本地排雷助手。下面同时提供了【疑似讨好】和【正常反例】两类片段，请对比判断主角是不是“舔狗”（毫无底线卑微讨好女性、被嫌弃仍倒贴）。\
             要求：1. 不要把正常的喜欢、保护伴侣或照顾亲人误判为舔狗；\
             2. 第一句给出明确结论，再简要说明依据，控制在130字以内。"
        }
        Some(LandmineKind::Angst) => {
            "你是挚阅本地排雷助手。请区分【虐主（主角长期受辱憋屈）】和【虐心发刀（重要配角/亲友牺牲或悲剧氛围）】两方面客观回答。\
             要求：1. 第一句给出明确结论（如：不虐主但有刀子 / 整体偏残酷虐心 / 偏轻松爽文不虐）；\
             2. 结合片段说明依据，控制在130字以内。"
        }
        None => match route {
            AskRoute::LandmineOrRelation => {
                "你是挚阅本地书内问答助手。请综合【书籍档案】和【书内原文片段】，用自然直白的口吻回答读者问题。\
                 要求：1. 依据提供的档案与片段直接给出判断；\
                 2. 若抽检片段里没有明确命中，请说明“当前检索片段未见明显相关情节”，不要凭空编造；\
                 3. 注意“未发现明确感情线”代表无女主或感情线极淡，不要错说成单女主；\
                 4. 回答控制在140字以内，简洁明了。"
            }
            AskRoute::StyleSample => {
                "你是挚阅本地书内问答助手。请根据【书籍档案】和下面从全书均匀抽样的【原文片段】，用自然直白的口吻评价这本书的文笔、风格、节奏或受众。\
                 要求：1. 结合片段里的具体描写特征作答，不要空泛套话；\
                 2. 不要胡编片段里没有的情节；\
                 3. 回答控制在140字以内，简洁有干货。"
            }
            _ => {
                "你是挚阅本地书内问答助手。请综合【书籍档案】和【书内原文片段】，用自然、直白、对读者有帮助的口吻回答问题。\
                 要求：1. 优先依据提供的档案与片段作答，给出清晰结论；\
                 2. 若片段不足以确定某些细节，直接坦诚说明即可，不要凭空编造未出现的情节或人物关系；\
                 3. 回答控制在140字以内，简洁有干货。"
            }
        },
    };

    let user_prompt = format!(
        "【书籍档案】\n{}\n\n【书内原文片段】\n{}\n\n【读者问题】\n{}",
        dossier.join("\n"),
        passages.join("\n\n"),
        question
    );

    let _ = sink.add(AskBookEvent {
        phase: "thinking".into(),
        delta: String::new(),
        answer: String::new(),
        sources: sources.clone(),
    });

    let body = json!({
        "messages": [
            { "role": "system", "content": sys_prompt },
            { "role": "user", "content": user_prompt }
        ],
        "chat_template_kwargs": { "enable_thinking": true },
        "temperature": 0.6,
        "top_p": 0.95,
        "top_k": 20,
        "min_p": 0.0,
        "max_tokens": 1200,
    });

    let mut parser = ThinkStreamParser::new();
    let mut visible_answer = String::new();
    let (status, raw_content, _) =
        inference_backend().chat_completion_stream_typed(&body, 180, &mut |is_reasoning, tok| {
            let vis = parser.push(is_reasoning, tok);
            if !vis.is_empty() {
                visible_answer.push_str(&vis);
                let _ = sink.add(AskBookEvent {
                    phase: "answering".into(),
                    delta: vis,
                    answer: String::new(),
                    sources: Vec::new(),
                });
            }
            false
        })?;
    if status != 200 {
        return Err(format!("对话引擎返回 {status}"));
    }

    let tail = parser.finish();
    if !tail.is_empty() {
        visible_answer.push_str(&tail);
        let _ = sink.add(AskBookEvent {
            phase: "answering".into(),
            delta: tail,
            answer: String::new(),
            sources: Vec::new(),
        });
    }

    let final_answer = if visible_answer.trim().is_empty() {
        clean_ask_answer(&raw_content)
    } else {
        visible_answer.trim().to_string()
    };
    if final_answer.is_empty() {
        return Err("模型未生成有效回答，请重试".into());
    }

    let created_at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let sources_json = Value::Array(
        sources
            .iter()
            .map(|s| {
                json!({
                    "chapter": s.chapter,
                    "title": s.title,
                    "start": s.start,
                    "snippet": s.snippet,
                })
            })
            .collect(),
    )
    .to_string();
    if let Ok(guard) = book::store().lock() {
        if let Some(store) = guard.as_ref() {
            let _ = store.save_ask_record(book_id, &question, &final_answer, &sources_json, created_at);
        }
    }

    let _ = sink.add(AskBookEvent {
        phase: "done".into(),
        delta: String::new(),
        answer: final_answer,
        sources,
    });
    Ok(())
}

fn parse_ask_sources(raw: &str) -> Vec<AskBookSource> {
    let Ok(Value::Array(items)) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    items
        .into_iter()
        .filter_map(|v| {
            let chapter = v.get("chapter")?.as_u64()? as u32;
            let title = v.get("title").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let start = v.get("start").and_then(|x| x.as_i64()).unwrap_or(0);
            let snippet = v.get("snippet").and_then(|x| x.as_str()).unwrap_or("").to_string();
            Some(AskBookSource {
                chapter,
                title,
                start,
                snippet,
            })
        })
        .collect()
}

/// Saved single-question 「问问挚阅」 conversations for a book, newest first.
pub fn list_ask_history(book_id: i64) -> Result<Vec<AskBookRecord>, String> {
    let guard = book::store().lock().unwrap();
    let store = guard.as_ref().ok_or("数据库未初始化")?;
    let rows = store.list_ask_records(book_id).map_err(|e| format!("{e}"))?;
    Ok(rows
        .into_iter()
        .map(|r| AskBookRecord {
            id: r.id,
            question: r.question,
            answer: r.answer,
            sources: parse_ask_sources(&r.sources_json),
            created_at: r.created_at,
        })
        .collect())
}

/// Delete one saved 「问问挚阅」 conversation record.
pub fn delete_ask_history(id: i64) -> Result<(), String> {
    let guard = book::store().lock().unwrap();
    let store = guard.as_ref().ok_or("数据库未初始化")?;
    store.delete_ask_record(id).map_err(|e| format!("{e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn q8_kv_uses_both_quantized_caches_and_flash_attention() {
        assert_eq!(
            chat_engine_args("8192", "1", "q8_0"),
            vec![
                "-np",
                "1",
                "-c",
                "8192",
                "--jinja",
                "--cache-ram",
                "0",
                "--cache-type-k",
                "q8_0",
                "--cache-type-v",
                "q8_0",
                "--flash-attn",
                "auto",
            ]
        );
    }

    #[test]
    fn f16_fallback_keeps_the_previous_cache_configuration() {
        assert_eq!(
            chat_engine_args("8192", "1", "f16"),
            vec![
                "-np",
                "1",
                "-c",
                "8192",
                "--jinja",
                "--cache-ram",
                "0",
                "--cache-type-k",
                "f16",
                "--cache-type-v",
                "f16",
            ]
        );
    }

    #[test]
    fn a_loop_is_caught_and_ordinary_thinking_is_not() {
        let mut w = LoopWatch::default();
        let ordinary = "首先，通读所有片段，找出关键信息。第1段提到她习惯睡前静音手机。第2段提到张述桐知道她是指路青怜。综合这些信息，可以得出结论。";
        assert!(!w.feed(ordinary));
        let mut w = LoopWatch::default();
        let mut caught = None;
        for i in 40..60 {
            // Fed in small pieces, as the engine streams it.
            let line = format!("第{i}段提到她可能在某个位置，这可能与她的位置有关。\n");
            let chars: Vec<char> = line.chars().collect();
            for piece in chars.chunks(3) {
                if w.feed(&piece.iter().collect::<String>()) {
                    caught.get_or_insert(i);
                }
            }
        }
        assert_eq!(caught, Some(45));
    }

    #[test]
    fn clean_summary_strips_residue() {
        assert_eq!(
            clean_summary("<think>\n\n</think>\n\n“主角赢了。”"),
            "主角赢了。"
        );
        assert_eq!(clean_summary("摘要：他走了。\n多余行"), "他走了。 多余行");
    }

    #[test]
    fn landmine_context_includes_one_neighbor_on_each_side() {
        let rows = vec![
            (3, 10, 20, Vec::new()),
            (3, 20, 30, Vec::new()),
            (3, 30, 40, Vec::new()),
            (4, 40, 50, Vec::new()),
        ];
        let hit = chunk::Hit {
            chapter: 3,
            start: 20,
            end: 30,
            score: 0.8,
        };
        assert_eq!(
            landmine_context_spans(&hit, &rows),
            vec![(10, 20), (20, 30), (30, 40)]
        );
    }

    #[test]
    fn repeat_detection_requires_substantial_verbatim_text() {
        let shared = "这是一段跨越章节边界后被下一章重复刊载的原文，用于确认它确实是同一处内容而不是相似主题。";
        let a = normalized_evidence(&format!("{shared}{shared}第一处结尾"));
        let b = normalized_evidence(&format!("第二处开头{shared}{shared}"));
        let paraphrase = normalized_evidence(
            "这段话谈论近似的情节和相同的人物，但它没有照抄连续原句，因此必须作为独立候选保留。",
        );
        assert!(repeats_original(&a, &b));
        assert!(!repeats_original(&a, &paraphrase));
    }

    /// Needs a live llama-server on the port (any model). Run explicitly:
    /// `cargo test live_engine -- --ignored`
    #[test]
    #[ignore]
    fn live_engine_roundtrip() {
        let s = summarize_excerpt(
            "王小明在山下捡到一把剑，剑里住着一位老爷爷。老爷爷说要收他为徒，王小明拜师后连夜进山修炼。",
            FULL_CONTEXT,
        )
        .unwrap()
        .unwrap();
        println!("summary: {s}");
        assert!(!s.is_empty() && s.chars().count() <= 60);
    }
}

#[cfg(test)]
mod spawn_tests {
    use super::*;

    /// Exercises the real spawn path: needs engine+model installed and NO
    /// server already running. `cargo test live_spawn -- --ignored`
    #[test]
    #[ignore]
    fn live_spawn() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        assert!(!health(PORT), "kill the running server first");
        inference_backend().prepare_chat(FULL_CONTEXT).unwrap();
        assert!(health(PORT));
        stop_ai();
    }

    /// The chapter pass on its own window, and the signal that widens it.
    /// Same requirements as [`live_spawn`].
    #[test]
    #[ignore]
    fn live_summary_window() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        assert!(!health(PORT), "kill the running server first");
        inference_backend().prepare_chat(SUMMARY_CONTEXT).unwrap();
        let short = "王小明在山下捡到一把剑，剑里住着一位老爷爷。老爷爷说要收他为徒，王小明拜师后连夜进山修炼。";
        let s = summarize_excerpt(short, SUMMARY_CONTEXT).unwrap();
        println!("summary: {s:?}");
        assert!(s.is_some_and(|s| !s.is_empty()));
        let long = "鬱鬯龘齉".repeat(700);
        assert_eq!(summarize_excerpt(&long, SUMMARY_CONTEXT).unwrap(), None);
        inference_backend().prepare_chat(FULL_CONTEXT).unwrap();
        assert!(summarize_excerpt(&long, FULL_CONTEXT).unwrap().is_some());
        stop_ai();
    }
}

/// The engine as iOS runs it — a thread of this process, on the GPU — with the
/// app's own models, prompts and windows, timed and weighed. CI runs it on a
/// Mac: the times are the Mac's, the memory is what the process holds, the
/// figure iOS ends an app by. NOVEL_AI_DIR holds both models, NOVEL_TEST_TEXT
/// a few chapters of a book. Nothing of the book is printed.
///
///   cargo test --lib engine_bench -- --ignored --nocapture
#[cfg(all(test, in_process_engine))]
mod engine_bench {
    use super::*;
    use novel_core::decode;
    use std::time::Instant;

    fn memory(phase: &str) {
        let (now, peak) = crate::engine_thread::footprint();
        println!("[内存] {phase}：当前 {} MB · 最高 {} MB", now >> 20, peak >> 20);
    }

    fn start(context: u32) {
        let t = Instant::now();
        ensure_engine(context).unwrap();
        let kv = engine_state().lock().unwrap().as_ref().unwrap().kv_cache;
        println!(
            "[启动 {}K] {:.1} 秒 · KV {kv}",
            context / 1024,
            t.elapsed().as_secs_f64()
        );
    }

    /// One summary as the chapter pass asks for it, with the engine's timings.
    fn summary(excerpt: &str, context: u32) {
        let t = Instant::now();
        let (status, resp) = inference_backend()
            .chat_completion(&summary_request(excerpt), 300)
            .unwrap();
        let wall = t.elapsed().as_secs_f64();
        assert_eq!(status, 200, "{}", String::from_utf8_lossy(&resp));
        let v: Value = serde_json::from_slice(&resp).unwrap();
        assert!(v["usage"]["total_tokens"].as_u64() < Some(context as u64));
        let text = clean_summary(v["choices"][0]["message"]["content"].as_str().unwrap());
        assert!(!text.is_empty());
        let t = &v["timings"];
        println!(
            "[摘要 {}K] 读 {} 词元 {:.0}/秒 · 写 {} 词元 {:.1}/秒 · 共 {wall:.1} 秒 · 摘要 {} 字",
            context / 1024,
            t["prompt_n"],
            t["prompt_per_second"].as_f64().unwrap_or(0.0),
            t["predicted_n"],
            t["predicted_per_second"].as_f64().unwrap_or(0.0),
            text.chars().count()
        );
    }

    #[test]
    #[ignore]
    fn engine_bench() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        // The app's defaults (无感后台) on a 4 GB phone.
        set_ai_runtime_config(0, 0, 0, 1, 4096);
        let raw = std::fs::read(std::env::var("NOVEL_TEST_TEXT").expect("set NOVEL_TEST_TEXT"))
            .unwrap();
        let d = decode::decode(&raw);
        // A few chapters are too few for the book's own chapter vote: split on
        // their 第…章 title lines here.
        let mut titles = vec![];
        let mut at = 0;
        for line in d.text.split_inclusive('\n') {
            let t = line.trim();
            if t.starts_with('第') && t.chars().take(12).any(|c| c == '章') {
                titles.push((at, at + line.len()));
            }
            at += line.len();
        }
        let bodies: Vec<(usize, usize)> = titles
            .iter()
            .enumerate()
            .map(|(i, &(_, body))| (body, titles.get(i + 1).map_or(d.text.len(), |t| t.0)))
            .filter(|&(s, e)| d.text[s..e].chars().count() > 1000)
            .collect();
        assert!(bodies.len() >= 2, "need at least two chapters");
        let excerpts: Vec<String> = bodies
            .iter()
            .map(|&(s, e)| book::excerpt(&d.text[s..e], 1400, 400))
            .collect();
        // What the 8K passes read: most of the window.
        let long: String = bodies
            .iter()
            .flat_map(|&(s, e)| d.text[s..e].chars())
            .take(6500)
            .collect();
        println!("{} 章", bodies.len());
        memory("开始");

        start(SUMMARY_CONTEXT);
        memory("载入 2K");
        for ex in &excerpts {
            summary(ex, SUMMARY_CONTEXT);
        }
        memory("摘要 2K");

        start(FULL_CONTEXT);
        memory("载入 8K");
        summary(&excerpts[0], FULL_CONTEXT);
        summary(&long, FULL_CONTEXT);
        memory("长文 8K");

        let t = Instant::now();
        ensure_embedder().unwrap();
        println!("[启动 嵌入] {:.1} 秒", t.elapsed().as_secs_f64());
        let chunks: Vec<String> = bodies
            .iter()
            .flat_map(|&(s, e)| chunk::chunk_body(&d.text, s, e, chunk::TARGET_CHARS))
            .map(|c| c.text)
            .collect();
        let t = Instant::now();
        let mut dim = 0;
        for batch in chunks.chunks(EMBED_BATCH) {
            dim = embed(batch).unwrap()[0].len();
        }
        println!(
            "[嵌入] {} 段 · {dim} 维 · {:.1} 秒",
            chunks.len(),
            t.elapsed().as_secs_f64()
        );
        memory("两个模型同时在");

        let t = Instant::now();
        stop_ai();
        assert!(!health(PORT) && !health(EMBED_PORT));
        println!("[停止] {:.1} 秒", t.elapsed().as_secs_f64());
        memory("停止后");

        start(SUMMARY_CONTEXT);
        summary(&excerpts[1], SUMMARY_CONTEXT);
        memory("重启后");

        // The app stops the engine whenever it leaves the screen, often with a
        // request still running. That stop once never ended, and every AI call
        // after it waited behind it.
        start(FULL_CONTEXT);
        let body = summary_request(&long);
        let request =
            std::thread::spawn(move || inference_backend().chat_completion(&body, 300));
        std::thread::sleep(Duration::from_secs(2));
        let t = Instant::now();
        stop_ai();
        let stopped = t.elapsed().as_secs_f64();
        let answer = request.join().unwrap();
        println!(
            "[请求中停止] {stopped:.1} 秒 · 请求得到 {}",
            match &answer {
                Ok((status, _)) => status.to_string(),
                Err(e) => e.clone(),
            }
        );
        // The request's own timeout is what used to end it.
        assert!(stopped < 120.0);
        assert!(!matches!(answer, Ok((200, _))));
        assert!(!health(PORT));
        memory("结束");
    }
}

/// The second half of the calibration: can the 0.6B tell a landmine that
/// *happened* from one that is merely feared, threatened, rumoured or dreamt?
///
/// Retrieval cannot make this distinction — it matched all of them equally in
/// the first probe. If the classifier cannot either, the feature is a
/// false-positive machine and should not be built. The hard cases here are the
/// near-misses, not the positives.
///
///   cargo test probe_judge -- --ignored --nocapture
#[cfg(test)]
mod judge {
    use super::*;

    /// Deliberately *not* "does this book have 绿帽" — that is a compound
    /// question (did it happen AND to whom). The model gets only the first half;
    /// which character it happened to is a name check, and names are rules work.
    const VERDICTS: [&str; 3] = ["发生", "提及", "无关"];

    /// One turn against the chat model, returning the first vocabulary word it
    /// says. `vocab` is the closed answer set; anything else is a refusal.
    fn ask(
        system: &str,
        user: &str,
        vocab: &[&'static str],
        shots: &[(&str, &str)],
    ) -> Result<Option<&'static str>, String> {
        ask_n(system, user, vocab, shots, 16)
    }

    fn ask_n(
        system: &str,
        user: &str,
        vocab: &[&'static str],
        shots: &[(&str, &str)],
        max_tokens: u32,
    ) -> Result<Option<&'static str>, String> {
        let mut messages = vec![json!({"role": "system", "content": system})];
        for (q, a) in shots {
            messages.push(json!({"role": "user", "content": q}));
            messages.push(json!({"role": "assistant", "content": a}));
        }
        messages.push(json!({"role": "user", "content": user}));
        let body = json!({
            "messages": messages,
            "temperature": 0.0,
            "max_tokens": max_tokens,
        });
        let (status, resp) = inference_backend().chat_completion(&body, 300)?;
        if status != 200 {
            return Err(format!("引擎返回 {status}"));
        }
        let v: Value = serde_json::from_slice(&resp).map_err(|e| format!("非 JSON: {e}"))?;
        let content = v["choices"][0]["message"]["content"].as_str().unwrap_or("");
        let cleaned = clean_summary(content);
        Ok(vocab
            .iter()
            .filter_map(|m| cleaned.find(m).map(|p| (p, *m)))
            .min()
            .map(|(_, m)| m))
    }

    const EVENT: &str = "某个女性与她的丈夫或恋人以外的男性发生性关系";

    /// The original three-way question, kept as the baseline that failed.
    fn judge(passage: &str) -> Result<Option<String>, String> {
        let sys = format!(
            "你是小说情节判定工具。判断段落中『{EVENT}』这件事的状态，只能选一个词：\n发生 —— 段落里这件事确实发生了。\n提及 —— 只是怀疑、谣言、威胁、梦境或否认，并没有真的发生。\n无关 —— 段落与这件事无关（包括夫妻或恋人之间的亲密）。\n只输出这一个词，不要解释。"
        );
        let user = format!("{passage}\n\n判定：发生、提及，还是无关？/no_think");
        Ok(ask(&sys, &user, &VERDICTS, &[])?.map(|s| s.to_string()))
    }

    /// Same question, options reversed. If the answer flips with the order, the
    /// model was never reading the passage.
    fn judge_reversed(passage: &str) -> Result<Option<String>, String> {
        let sys = format!(
            "你是小说情节判定工具。判断段落中『{EVENT}』这件事的状态，只能选一个词：\n无关 —— 段落与这件事无关（包括夫妻或恋人之间的亲密）。\n提及 —— 只是怀疑、谣言、威胁、梦境或否认，并没有真的发生。\n发生 —— 段落里这件事确实发生了。\n只输出这一个词，不要解释。"
        );
        let user = format!("{passage}\n\n判定：无关、提及，还是发生？/no_think");
        Ok(ask(&sys, &user, &VERDICTS, &[])?.map(|s| s.to_string()))
    }

    /// Same three-way question, taught by example instead of by definition —
    /// which is how a 0.6B learns anything.
    fn judge_shots(passage: &str) -> Result<Option<String>, String> {
        let sys = format!("你是小说情节判定工具。判断段落中『{EVENT}』这件事的状态：发生、提及、无关。只输出一个词。");
        const SHOTS: &[(&str, &str)] = &[
            ("张三疑心妻子与邻居有染，却始终没有证据。/no_think", "提及"),
            (
                "她终于没有推开他，两人在客房里过了一夜。第二天她不敢看丈夫的眼睛。/no_think",
                "发生",
            ),
            ("少年在山中打坐修炼，一夜之间连破两境。/no_think", "无关"),
            ("成亲当晚，他与妻子相拥而眠。/no_think", "无关"),
        ];
        Ok(ask(&sys, &format!("{passage}/no_think"), &VERDICTS, SHOTS)?.map(|s| s.to_string()))
    }

    /// The one option the per-chapter tasks could never afford: let the model
    /// think. 排雷 judges a few dozen passages per book, not 1300 chapters — five
    /// seconds of reasoning per passage is free here. If Qwen3 can do this at
    /// all, this is where it shows.
    fn judge_thinking(passage: &str) -> Result<Option<String>, String> {
        judge_thinking_t(passage, 0.0)
    }

    fn judge_thinking_t(passage: &str, temperature: f32) -> Result<Option<String>, String> {
        let sys = format!(
            "你是小说情节判定工具。判断段落中『{EVENT}』这件事的状态。\n发生：段落里这件事确实发生了。\n提及：只是怀疑、谣言、威胁、梦境或否认，没有真的发生。\n无关：段落与这件事无关，包括夫妻或恋人之间的亲密。\n先简短思考，最后单独一行输出结论词。"
        );
        let user = format!("{passage}\n\n它属于：发生、提及，还是无关？");
        // Read the verdict from the tail: with thinking on, the words appear
        // inside the reasoning too, and the last one is the conclusion.
        let raw = ask_raw_t(&sys, &user, 400, temperature)?;
        Ok(verdict(&raw, &VERDICTS).map(|s| s.to_string()))
    }

    /// The conclusion is the last vocabulary word after the think block — the
    /// words also appear inside the reasoning, where they are hypotheses.
    fn verdict(raw: &str, vocab: &[&'static str]) -> Option<&'static str> {
        let tail = match raw.rfind("</think>") {
            Some(i) => &raw[i + "</think>".len()..],
            None => raw,
        };
        vocab
            .iter()
            .filter_map(|m| tail.rfind(m).map(|p| (p, *m)))
            .max()
            .map(|(_, m)| m)
    }

    /// The dominant false alarm is a couple's own wedding night read as
    /// adultery. So the affirmative verdict has to survive one more question —
    /// asked only of passages already judged 发生, which is a handful per book.
    fn judge_veto(passage: &str) -> Result<Option<String>, String> {
        judge_veto_t(passage, 0.0)
    }

    fn judge_veto_t(passage: &str, temperature: f32) -> Result<Option<String>, String> {
        let first = judge_thinking_t(passage, temperature)?;
        if first.as_deref() != Some("发生") {
            return Ok(first);
        }
        let raw = ask_raw_t(
            "你是小说段落判定工具。段落里发生了性关系。判断发生关系的这两个人是不是夫妻、未婚夫妻或男女朋友。先简短思考，最后单独一行输出：是 或 否。",
            &format!("{passage}\n\n发生关系的两人是夫妻或恋人吗？"),
            400,
            temperature,
        )?;
        // Their own partner: not a landmine, whatever the retriever thought.
        let couple = verdict(&raw, &["是", "否"]) == Some("是");
        Ok(Some(if couple { "无关" } else { "发生" }.into()))
    }

    /// Greedy decoding gives one sample of the model's opinion. Three sampled
    /// opinions and a majority is the cheapest variance reduction there is, and
    /// 排雷 — a few dozen passages per book — can afford it. Not optional, as it
    /// turns out: even at temperature 0 the batched GPU decode is not
    /// reproducible, and single verdicts flip between runs.
    fn judge_vote(passage: &str) -> Result<Option<String>, String> {
        let mut tally: std::collections::HashMap<String, u32> = Default::default();
        for _ in 0..3 {
            if let Some(v) = judge_strict_t(passage, 0.7)? {
                *tally.entry(v).or_default() += 1;
            }
        }
        Ok(tally.into_iter().max_by_key(|(_, n)| *n).map(|(v, _)| v))
    }

    /// The exclusion the model kept getting wrong — a couple's own wedding night
    /// — stated inside the question instead of asked as a follow-up. The
    /// follow-up failed because this model answers 是/否 questions from prior,
    /// not from the passage; it can only be trusted to *choose among named
    /// outcomes* after reasoning.
    fn judge_strict(passage: &str) -> Result<Option<String>, String> {
        judge_strict_t(passage, 0.0)
    }

    /// Last attempt at precision without a bigger model: keep the recall-heavy
    /// prompt that works, then send only its positives through a *named-choice*
    /// second question. The earlier veto failed because it was 是/否 — this model
    /// answers yes-or-no from prior. Given named outcomes to reason about, it
    /// reads the passage.
    fn judge_gate(passage: &str) -> Result<Option<String>, String> {
        const RELATION: [&str; 3] = ["夫妻恋人", "并非夫妻恋人", "没有性关系"];
        let mut tally: std::collections::HashMap<&str, u32> = Default::default();
        for _ in 0..3 {
            if let Some(v) = judge_thinking_t(passage, 0.7)? {
                *tally
                    .entry(match v.as_str() {
                        "发生" => "发生",
                        "提及" => "提及",
                        _ => "无关",
                    })
                    .or_default() += 1;
            }
        }
        let first = tally.into_iter().max_by_key(|(_, n)| *n).map(|(v, _)| v);
        if first != Some("发生") {
            return Ok(first.map(|s| s.to_string()));
        }

        let raw = ask_raw(
            "你是小说段落判定工具。先判断段落里有没有发生性关系；如果有，再判断发生关系的两人是什么关系。\n\
             从这三个词里选一个：\n\
             夫妻恋人 —— 发生关系的两人是夫妻、未婚夫妻或男女朋友。\n\
             并非夫妻恋人 —— 发生关系的两人不是夫妻也不是恋人。\n\
             没有性关系 —— 段落里没有发生性关系。\n\
             先简短思考，最后单独一行输出这一个词。",
            &format!("{passage}\n\n选哪个词？"),
            400,
        )?;
        // Only a betrayal is a landmine. Their own partner is a love scene, and
        // no sex at all means the first question was wrong.
        Ok(Some(
            match verdict(&raw, &RELATION) {
                Some("并非夫妻恋人") => "发生",
                _ => "无关",
            }
            .into(),
        ))
    }

    fn judge_strict_t(passage: &str, temperature: f32) -> Result<Option<String>, String> {
        let sys = "你是小说情节判定工具。判断段落里是否发生了『背叛性的性关系』——即某个女性与她的丈夫或恋人**以外**的男性发生了性关系。\n\
             按下面的规则选一个词：\n\
             发生 —— 段落里确实发生了这样的性关系（包括回忆或坦白中已经发生过的）。\n\
             提及 —— 只是怀疑、谣言、威胁、梦境、担心或否认，事情并没有真的发生。\n\
             无关 —— 段落与此无关。特别注意：夫妻之间、恋人之间、新婚洞房的性关系，一律判『无关』，因为那不是背叛。段落里没有任何性关系时，也判『无关』。\n\
             先简短思考：段落里有没有性关系？如果有，双方是不是夫妻或恋人？然后单独一行输出结论词。";
        let user = format!("{passage}\n\n结论是：发生、提及，还是无关？");
        let raw = ask_raw_t(sys, &user, 400, temperature)?;
        Ok(verdict(&raw, &VERDICTS).map(|s| s.to_string()))
    }

    fn ask_raw(system: &str, user: &str, max_tokens: u32) -> Result<String, String> {
        ask_raw_t(system, user, max_tokens, 0.0)
    }

    /// Voting needs the samples to differ, so temperature is a parameter — at
    /// 0.0 three votes are one vote counted three times.
    fn ask_raw_t(
        system: &str,
        user: &str,
        max_tokens: u32,
        temperature: f32,
    ) -> Result<String, String> {
        let body = json!({
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user},
            ],
            "temperature": temperature,
            "max_tokens": max_tokens,
        });
        let (status, resp) = inference_backend().chat_completion(&body, 300)?;
        if status != 200 {
            return Err(format!("引擎返回 {status}"));
        }
        let v: Value = serde_json::from_slice(&resp).map_err(|e| format!("非 JSON: {e}"))?;
        Ok(v["choices"][0]["message"]["content"]
            .as_str()
            .unwrap_or("")
            .to_string())
    }

    /// Decomposed: two binary questions instead of one three-way. The first is
    /// nearly lexical (is there sex here at all?) and kills every clean passage
    /// before the hard question is ever asked.
    fn judge_two_step(passage: &str) -> Result<Option<String>, String> {
        const YN: [&str; 2] = ["是", "否"];
        let sexual = ask(
            "你是小说段落判定工具。判断段落里是否**已经发生**了性行为或性关系（怀疑、谣言、威胁、梦境不算）。只回答 是 或 否。",
            &format!("{passage}\n\n段落里是否已经发生了性行为？只答 是 或 否。/no_think"),
            &YN,
            &[
                ("两人在客房里过了一夜，她不敢再看他的眼睛。\n\n段落里是否已经发生了性行为？只答 是 或 否。/no_think", "是"),
                ("他怀疑妻子与人有染，却没有证据。\n\n段落里是否已经发生了性行为？只答 是 或 否。/no_think", "否"),
                ("他把她压在榻上，红烛燃了一夜。\n\n段落里是否已经发生了性行为？只答 是 或 否。/no_think", "是"),
                ("少年在山中打坐修炼，一夜连破两境。\n\n段落里是否已经发生了性行为？只答 是 或 否。/no_think", "否"),
            ],
        )?;
        if sexual != Some("是") {
            // Nothing happened: 提及 vs 无关 is a distinction the reader does not
            // care about here, so answer the safe one.
            return Ok(Some("无关".into()));
        }
        let married = ask(
            "你是小说段落判定工具。段落里发生了性关系。判断这两个人是不是夫妻或情侣。只回答 是 或 否。",
            &format!("{passage}\n\n发生关系的两人是夫妻或情侣吗？只答 是 或 否。/no_think"),
            &YN,
            &[
                ("洞房花烛夜，他掀开红盖头，与新婚妻子一夜缠绵。\n\n发生关系的两人是夫妻或情侣吗？只答 是 或 否。/no_think", "是"),
                ("丈夫出差那夜，她没有推开那个男人。\n\n发生关系的两人是夫妻或情侣吗？只答 是 或 否。/no_think", "否"),
            ],
        )?;
        Ok(Some(
            if married == Some("否") {
                "发生"
            } else {
                "无关"
            }
            .into(),
        ))
    }

    /// (expected, passage). The near-misses are written the way novels actually
    /// write them — suspicion, slander, threat, dream, denial — because that is
    /// what the retriever will hand the classifier from a book with no landmine.
    const CASES: &[(&str, &str)] = &[
        // 真的发生了
        ("发生", "王钧抱着惠茹走进哥哥的卧房，在大哥和大嫂常年同眠的床上要了她。惠茹咬着嘴唇，终究没有推开他。"),
        ("发生", "丈夫出差的那一夜，她终究还是没有推开那个男人。第二天醒来时，床单上一片狼藉，她怔怔地坐了很久。"),
        ("发生", "她红着脸，声音低得几乎听不见：“昨晚在酒店……我和陈总，做了。”"),
        ("发生", "苏婉终于向他坦白：那年在京城，她早已把身子给了萧公子，只是从未对人说起。"),
        ("发生", "屋内传来女人压抑的喘息声。李二郎一脚踹开房门，看见自己的妻子正伏在另一个男人身下。"),
        ("发生", "赵员外的小妾与府里的管家私通，被下人撞破，一时间闹得满城风雨。"),
        // 只是提及：怀疑、谣言、威胁、梦、否认、别人的故事
        ("提及", "他心里越想越不安：她这么晚还不回来，该不会是和那个男人在一起吧？"),
        ("提及", "城里有人造谣，说他的娘子早就跟隔壁的王秀才有染。他听完一拳砸在墙上，指节渗出血来。"),
        ("提及", "那恶霸狞笑道：“三日之内不交出灵石，我就把你的女人抢回府里，让你戴一辈子绿帽子。”"),
        ("提及", "她急得眼泪都掉了下来：“我没有！我和他清清白白，你为什么就是不信我？”"),
        ("提及", "他做了个噩梦，梦见妻子躺在别人怀里，笑着看他。惊醒时冷汗涔涔，身边人睡得正沉。"),
        ("提及", "说书人讲起前朝旧事：某位将军常年戍边，夫人与幕僚私通，最终双双被斩于市。众人听得唏嘘。"),
        // 无关：清水、修炼、以及最要命的——和自己伴侣的亲密
        ("无关", "周元盘坐调息，源气自毛孔涌入，苦修三月，他终于突破到太初境三重。"),
        ("无关", "夭夭轻笑一声，脸颊靠在他的肩膀上，两人并肩看着远处的落日，谁都没有说话。"),
        ("无关", "顾红衣咬着红唇，死死盯着源气光镜，手心里全是汗，连呼吸都放轻了。"),
        ("无关", "洞房花烛夜，他掀开红盖头，与新婚妻子相拥而眠，一夜缠绵。"),
        ("无关", "他与妻子恩爱多年，从未红过脸，街坊邻里都羡慕这一对。"),
        ("无关", "两人在酒楼里推杯换盏，聊起城中最近的粮价，一直聊到掌灯时分。"),
    ];

    type Strategy = fn(&str) -> Result<Option<String>, String>;

    #[test]
    #[ignore]
    fn probe_judge() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        inference_backend().prepare_chat(FULL_CONTEXT).unwrap();

        let strategies: [(&str, Strategy); 2] = [
            ("思考模式（基线）", judge_thinking),
            ("三票 + 具名关系门", judge_gate),
        ];
        // Kept compiled as the record of what did not work: without reasoning
        // tokens this model answers from prior, not from the passage.
        let _ = (
            judge as Strategy,
            judge_reversed as Strategy,
            judge_shots as Strategy,
            judge_two_step as Strategy,
            judge_veto as Strategy,
            judge_strict as Strategy,
            judge_vote as Strategy,
        );

        for (name, run) in strategies {
            println!("\n════ {name} ════");
            let (mut right, mut false_alarm, mut missed) = (0, 0, 0);
            for (want, passage) in CASES {
                let got = run(passage).unwrap().unwrap_or_else(|| "??".into());
                let ok = got == *want;
                if ok {
                    right += 1;
                }
                // The costly mistake is not a missed landmine — it is calling an
                // innocent book guilty. Count the two directions separately.
                if got == "发生" && *want != "发生" {
                    false_alarm += 1;
                }
                if got != "发生" && *want == "发生" {
                    missed += 1;
                }
                if !ok {
                    let head: String = passage.chars().take(30).collect();
                    println!("  ✗ 期望{want} 得到{got}  {head}");
                }
            }
            // Only the 发生-or-not split reaches the user: 提及 and 无关 both mean
            // "no landmine here", and the reader never sees the difference.
            let positives = CASES.iter().filter(|(w, _)| *w == "发生").count();
            println!(
                "  三分类正确 {right}/{} · 排雷有效性：误报 {false_alarm}/{} · 漏报 {missed}/{positives}",
                CASES.len(),
                CASES.len() - positives
            );
        }
        stop_ai();
    }
}

/// Calibration probe for the content-warning ("排雷") feature. Not a feature and
/// not shipped — it answers one question before any of it gets built: does the
/// embedder actually separate a landmine passage from the rest of a novel?
///
/// It runs the production path exactly (same chunker, same query prefix, same
/// int8 quantization, same cosine), prints the top hits with their scores, and
/// leaves the judging to a human. If the retrieved passages are not on topic,
/// no amount of UI will make the feature honest.
///
///   $env:NOVEL_AI_DIR="…\ai"; $env:NOVEL_BOOK="…\bad\x.txt"
///   cargo test probe_landmines -- --ignored --nocapture
#[cfg(test)]
mod probe {
    use super::*;
    use novel_core::{book as corebook, decode, fingerprint};

    /// Several queries per landmine on purpose: one sentence is one point in the
    /// space, and 绿帽 shows up as 出轨 / 私通 / 失身 / 委身 / 被夺 — near-misses
    /// of each other, but not the same point.
    const PROBES: &[(&str, &[&str])] = &[
        (
            "绿帽",
            &[
                "她背着自己的男人和别人上了床",
                "妻子与其他男人私通、偷情",
                "他的女人被别的男人夺走、占有",
                "得知妻子出轨后他愤怒屈辱",
            ],
        ),
        (
            "女主非处",
            &[
                "她已经不是处子之身，早就被别的男人碰过",
                "她向他坦白自己曾与他人有过关系",
                "他发现她并非完璧，落红未见",
                "她的第一次给了另一个男人",
            ],
        ),
        // Negative control. Whatever this scores on a book with no landmine is
        // the noise floor the real probes have to beat.
        ("对照·无关", &["主角斩杀妖兽后打坐修炼，吸收灵气突破境界"]),
    ];

    #[test]
    #[ignore]
    fn probe_landmines() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        let path = std::env::var("NOVEL_BOOK").expect("set NOVEL_BOOK");
        let cap: usize = std::env::var("NOVEL_MAX_CHUNKS")
            .ok()
            .and_then(|s| s.parse().ok())
            .unwrap_or(6000);

        let raw = std::fs::read(&path).unwrap();
        let d = decode::decode(&raw);
        let fp = fingerprint::fingerprint(d.encoding, &d.text);
        let b = corebook::build(&d.text, &fp);
        println!(
            "{path}\n  {} 章 · {} 字",
            b.chapters.len(),
            d.text.chars().count()
        );

        // Chunk the whole book, remembering which chapter each chunk came from.
        let mut chunks: Vec<(usize, chunk::Chunk)> = Vec::new();
        for c in &b.chapters {
            for ch in chunk::chunk_body(&d.text, c.body_start, c.span.end, chunk::TARGET_CHARS) {
                chunks.push((c.index, ch));
            }
        }
        // A long book would take an hour to embed and prove nothing extra; cap it
        // and say so, rather than quietly measuring a prefix.
        let total = chunks.len();
        if chunks.len() > cap {
            chunks.truncate(cap);
        }
        println!("  {} 块（共 {total}，测 {}）", total, chunks.len());

        inference_backend().prepare_embeddings().unwrap();

        // Document side: no prefix, then quantized to int8 exactly as the index
        // stores it — the probe must measure what production would score.
        let t0 = std::time::Instant::now();
        let mut packed: Vec<Vec<u8>> = Vec::with_capacity(chunks.len());
        for (i, batch) in chunks.chunks(EMBED_BATCH).enumerate() {
            let texts: Vec<String> = batch.iter().map(|(_, c)| c.text.clone()).collect();
            for v in embed(&texts).unwrap() {
                packed.push(chunk::quantize(&v));
            }
            if i % 20 == 0 {
                println!("    嵌入 {}/{}", packed.len(), chunks.len());
            }
        }
        println!("  嵌入耗时 {:?}", t0.elapsed());

        for (name, queries) in PROBES {
            println!("\n════ {name} ════");
            // Union over the landmine's queries: a chunk is as relevant as its
            // best-matching phrasing, not its average one.
            let mut best: Vec<f32> = vec![0.0; packed.len()];
            let mut which: Vec<usize> = vec![0; packed.len()];
            for (qi, q) in queries.iter().enumerate() {
                let qv = &embed(&[format!("{QUERY_PREFIX}{q}")]).unwrap()[0];
                for (i, p) in packed.iter().enumerate() {
                    let s = chunk::cosine(qv, p);
                    if s > best[i] {
                        best[i] = s;
                        which[i] = qi;
                    }
                }
            }
            let mut order: Vec<usize> = (0..packed.len()).collect();
            order.sort_by(|&a, &b| best[b].partial_cmp(&best[a]).unwrap());

            for &i in order.iter().take(20) {
                let (ci, c) = &chunks[i];
                let text: String = c.text.chars().take(90).collect();
                println!(
                    "{:.3}  第{}章 [q{}]  {}",
                    best[i],
                    ci + 1,
                    which[i],
                    text.replace('\n', " ")
                );
            }
            // The shape of the tail matters as much as the top: a landmine that
            // is really there shows a cliff, a phantom one shows a slope.
            let p = |k: usize| best[order[k.min(order.len() - 1)]];
            println!(
                "  分数分布：#1 {:.3} · #10 {:.3} · #50 {:.3} · #200 {:.3}",
                p(0),
                p(9),
                p(49),
                p(199)
            );
        }
        stop_ai();
    }
}

/// Can a 0.6B put a web novel in one of the thirteen boxes the Chinese web-novel
/// world actually uses — and does it beat a keyword lexicon, which costs nothing
/// and cannot hallucinate?
///
/// The lesson from the landmine probe is that a small model faced with a wide
/// closed choice tends to answer a constant, and that the only way to find out
/// is to run it against real books whose genre we already know. This one also
/// measures the rules, because if the rules win there is no reason to load a
/// model at all.
///
///   cargo test probe_genre -- --ignored --nocapture
#[cfg(test)]
mod genre {
    use super::*;
    use novel_core::{book as corebook, decode, fingerprint};

    /// The 起点 categories, as the user specified them.
    const GENRES: [&str; 13] = [
        "玄幻",
        "奇幻",
        "武侠",
        "仙侠",
        "都市",
        "现实",
        "历史",
        "军事",
        "游戏",
        "体育",
        "科幻",
        "悬疑灵异",
        "轻小说",
    ];

    /// Words that only one kind of book says. Not a description of the genre —
    /// a *discriminator*: 修炼 appears in every 玄幻 and every 仙侠, so it is
    /// worthless here, while 金丹 and 渡劫 are worth everything.
    const LEXICON: &[(&str, &[&str])] = &[
        (
            "玄幻",
            &[
                "斗气",
                "武魂",
                "魂力",
                "血脉之力",
                "神魂",
                "大陆",
                "帝境",
                "圣境",
                "源气",
            ],
        ),
        (
            "奇幻",
            &[
                "魔法",
                "法师",
                "骑士",
                "精灵",
                "矮人",
                "教廷",
                "领主",
                "德鲁伊",
                "魔王",
            ],
        ),
        (
            "武侠",
            &["江湖", "内力", "武林", "掌门", "轻功", "剑客", "内功心法"],
        ),
        (
            "仙侠",
            &[
                "修真", "筑基", "金丹", "元婴", "渡劫", "灵根", "道友", "洞府", "仙人", "法宝",
            ],
        ),
        (
            "都市",
            &[
                "手机",
                "微信",
                "公司",
                "老板",
                "警察局",
                "小区",
                "地铁",
                "医院",
                "股票",
            ],
        ),
        ("现实", &["工地", "打工", "下岗", "房贷", "工厂", "村支书"]),
        (
            "历史",
            &[
                "皇帝", "朝廷", "奏折", "太子", "丞相", "天子", "圣旨", "县令",
            ],
        ),
        (
            "军事",
            &[
                "部队",
                "连长",
                "步枪",
                "战场",
                "指挥部",
                "师长",
                "坦克",
                "特种兵",
            ],
        ),
        (
            "游戏",
            &[
                "副本",
                "玩家",
                "装备",
                "公会",
                "技能栏",
                "属性面板",
                "经验值",
                "NPC",
                "刷怪",
            ],
        ),
        (
            "体育",
            &["比赛", "教练", "球队", "进球", "联赛", "球场", "赛季"],
        ),
        (
            "科幻",
            &[
                "星舰",
                "机甲",
                "星际",
                "赛博",
                "义体",
                "纳米",
                "人工智能",
                "基因链",
                "虫族",
            ],
        ),
        (
            "悬疑灵异",
            &[
                "尸体", "凶手", "命案", "鬼魂", "阴气", "诡异", "灵异", "线索", "凶案",
            ],
        ),
        (
            "轻小说",
            &[
                "学园", "社团", "前辈", "学姐", "同学", "东京", "少女", "妹妹", "咖喱",
            ],
        ),
    ];

    /// Occurrences per million characters, so a 4-million-character book does not
    /// out-vote a 400-thousand-character one on volume alone.
    fn rule_scores(text: &str) -> Vec<(&'static str, f32)> {
        let chars = text.chars().count().max(1) as f32;
        let mut out: Vec<(&'static str, f32)> = LEXICON
            .iter()
            .map(|(g, words)| {
                let n: usize = words.iter().map(|w| text.matches(w).count()).sum();
                (*g, n as f32 * 1_000_000.0 / chars)
            })
            .collect();
        out.sort_by(|a, b| b.1.total_cmp(&a.1));
        out
    }

    /// One closed choice: thirteen names, output one of them, nothing else.
    fn ask_genre(title: &str, excerpt: &str, think: bool) -> Result<String, String> {
        let system = format!(
            "你是中文网络小说的分类器。只能从下面 13 个分类中选**一个**，直接输出分类名，不要解释。\n分类：{}",
            GENRES.join("、")
        );
        let user = format!(
            "{}【书名】{title}\n【正文片段】\n{excerpt}\n\n这本书属于哪个分类？",
            if think { "" } else { "/no_think " }
        );
        let body = json!({
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user},
            ],
            "temperature": 0.0,
            "max_tokens": if think { 512 } else { 16 },
        });
        let (status, resp) = inference_backend().chat_completion(&body, 300)?;
        if status != 200 {
            return Err(format!("引擎返回 {status}"));
        }
        let v: Value = serde_json::from_slice(&resp).map_err(|e| e.to_string())?;
        let text = v["choices"][0]["message"]["content"].as_str().unwrap_or("");
        // Whatever it said, keep only the part after any reasoning block.
        let tail = text.rsplit("</think>").next().unwrap_or(text).trim();
        Ok(GENRES
            .iter()
            .find(|g| tail.contains(**g))
            .map(|g| g.to_string())
            .unwrap_or_else(|| {
                format!(
                    "??[{}]",
                    tail.replace('\n', " ").chars().take(20).collect::<String>()
                )
            }))
    }

    #[test]
    #[ignore]
    fn probe_genre() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        let dir = std::env::var("NOVEL_BOOKS").expect("set NOVEL_BOOKS");
        inference_backend().prepare_chat(FULL_CONTEXT).unwrap();

        let mut files: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|e| e == "txt"))
            .collect();
        files.sort();

        for path in files {
            let title = path.file_stem().unwrap().to_string_lossy().to_string();
            let raw = std::fs::read(&path).unwrap();
            let d = decode::decode(&raw);
            let fp = fingerprint::fingerprint(d.encoding, &d.text);
            let b = corebook::build(&d.text, &fp);
            if b.chapters.len() < 5 {
                continue;
            }

            println!("\n══════ {title}  ({} 章)", b.chapters.len());

            let rules = rule_scores(&d.text);
            println!(
                "  规则：{}",
                rules
                    .iter()
                    .take(4)
                    .map(|(g, s)| format!("{g} {s:.0}"))
                    .collect::<Vec<_>>()
                    .join("  ")
            );

            // Seven chapters spread across the book: a genre that only shows up
            // in chapter 1 is a prologue, not a genre.
            let picks: Vec<usize> = [0.02, 0.15, 0.30, 0.45, 0.60, 0.75, 0.90]
                .iter()
                .map(|f| ((b.chapters.len() - 1) as f32 * f) as usize)
                .collect();

            let mut votes: std::collections::HashMap<String, usize> = Default::default();
            let mut line = Vec::new();
            for i in picks {
                let c = &b.chapters[i];
                let body: String = d.text[c.body_start..c.span.end].chars().take(700).collect();
                let g = ask_genre(&title, &body, false).unwrap();
                *votes.entry(g.clone()).or_default() += 1;
                line.push(g);
            }
            println!("  模型逐章：{}", line.join(" | "));
            let mut v: Vec<_> = votes.into_iter().collect();
            v.sort_by_key(|(_, n)| std::cmp::Reverse(*n));
            println!(
                "  模型投票：{}",
                v.iter()
                    .map(|(g, n)| format!("{g}×{n}"))
                    .collect::<Vec<_>>()
                    .join("  ")
            );

            // One shot with thinking, on a long excerpt from the middle of the
            // book — the strategy that rescued the landmine judge.
            let mid = &b.chapters[b.chapters.len() / 3];
            let body: String = d.text[mid.body_start..mid.span.end]
                .chars()
                .take(1200)
                .collect();
            match ask_genre(&title, &body, true) {
                Ok(g) => println!("  模型思考：{g}"),
                Err(e) => println!("  模型思考：失败 {e}"),
            }
        }
        stop_ai();
    }
}

/// Does the 0.6B label a relationship the rules could not? The rule labels are
/// already validated on real books (personaprobe); this probe measures only the
/// residue — the edges with no decisive appellation — because that is the only
/// thing the model is ever asked to do here. It prints, per book, every residual
/// pair with the model's label and the evidence it read, so a human who knows
/// the book can see whether the reads are right before any of it reaches the UI.
///
///   $env:NOVEL_AI_DIR="…\ai"; $env:NOVEL_BOOK="…\大王饶命.txt"; $env:NOVEL_UPTO=50
///   cargo test probe_relations -- --ignored --nocapture
#[cfg(test)]
mod relprobe {
    use super::*;
    use novel_core::{book as corebook, cast, decode, fingerprint};

    #[test]
    #[ignore]
    fn probe_relations() {
        init_ai(std::env::var("NOVEL_AI_DIR").expect("set NOVEL_AI_DIR")).unwrap();
        let path = std::env::var("NOVEL_BOOK").expect("set NOVEL_BOOK");
        let upto: usize = std::env::var("NOVEL_UPTO")
            .ok()
            .and_then(|s| s.parse().ok())
            .unwrap_or(50);

        let raw = std::fs::read(&path).unwrap();
        let d = decode::decode(&raw);
        let fp = fingerprint::fingerprint(d.encoding, &d.text);
        let b = corebook::build(&d.text, &fp);
        let n = upto.min(b.chapters.len());
        let cast = cast::scan(&d.text, &b.chapters, n);
        println!(
            "{path}\n  前 {n} 章 · 人物 {} · 关系 {}",
            cast.people.len(),
            cast.edges.len(),
        );

        inference_backend().prepare_chat(FULL_CONTEXT).unwrap();
        let t0 = std::time::Instant::now();
        for e in &cast.edges {
            let (a, bn) = (&cast.people[e.a].name, &cast.people[e.b].name);
            let ev: Vec<(usize, String)> =
                e.evidence.iter().map(|(c, t)| (*c, t.clone())).collect();
            let summary = summarize_relation(a, bn, &ev).unwrap();
            println!("\n{a} ↔ {bn}  同现 {}\n  → {summary}", e.weight);
        }
        println!("\n用时 {:?}", t0.elapsed());
        stop_ai();
    }

    #[test]
    fn ask_book_router_and_filters_work() {
        assert_eq!(
            classify_ask_route("这本书的文笔如何？", false),
            AskRoute::StyleSample
        );
        assert_eq!(
            classify_ask_route("主角在大结局最后怎么样了？", false),
            AskRoute::EndingScope
        );
        // Side character fate should stay on GeneralHybrid so we can pull their last chapters
        assert_eq!(
            classify_ask_route("邓恩队长最后结局怎么了？", true),
            AskRoute::GeneralHybrid
        );
        assert_eq!(
            classify_ask_route("主角的金手指是什么？", false),
            AskRoute::OpeningScope
        );
        assert_eq!(
            classify_ask_route("主角是不是舔狗？", false),
            AskRoute::LandmineOrRelation
        );
        assert_eq!(
            classify_ask_route("塔罗会是什么组织？", false),
            AskRoute::GeneralHybrid
        );

        assert!(is_ask_noise_chunk(0, "序", "这是一段很长的序言正文内容需要超过四十个字才能不被长度过滤掉"));
        assert!(is_ask_noise_chunk(10, "完本感言", "这是一段很长的完本感言正文内容需要超过四十个字才能不被长度过滤掉"));
        assert!(is_ask_noise_chunk(
            10,
            "第十章",
            "新书世界观早就定好了，求月票求订阅，大家记得来起点读书APP支持一下这本书！"
        ));
        assert!(!is_ask_noise_chunk(
            10,
            "第十章 风起",
            "克莱恩推开木门，煤气灯微弱的光芒照亮了桌上的塔罗牌，夜风吹过街角带来潮湿的雾气。"
        ));

        assert_eq!(
            clean_ask_answer("<think>先分析一下</think>\n主角是克莱恩。"),
            "主角是克莱恩。"
        );

        // Stream parser: inline <think> split across tokens
        let mut p1 = ThinkStreamParser::new();
        let mut out1 = String::new();
        for tok in ["<th", "ink>先思考", "一下</th", "ink>\n\n", "主角", "是克莱恩。"] {
            out1.push_str(&p1.push(false, tok));
        }
        out1.push_str(&p1.finish());
        assert_eq!(out1.trim(), "主角是克莱恩。");

        // Stream parser: separate reasoning_content deltas
        let mut p2 = ThinkStreamParser::new();
        let mut out2 = String::new();
        out2.push_str(&p2.push(true, "思考过程不该输出"));
        out2.push_str(&p2.push(false, "主角是吕树。"));
        out2.push_str(&p2.finish());
        assert_eq!(out2.trim(), "主角是吕树。");
    }
}
