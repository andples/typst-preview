//! The connection to the window: a Unix socket carrying one JSON object per line. A `page`
//! message is followed by that many `bytes` of BGRA pixels.
use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::mpsc::Sender;

use parking_lot::Mutex;
use serde_json::{Value, json};

use crate::engine::Event;

/// The document being compiled for the first time. The engine can't answer the window during that,
/// so the window is told here, and shows the pages it kept from last time.
static OPENING: Mutex<Option<String>> = Mutex::new(None);

pub fn set_opening(file: Option<String>) {
    *OPENING.lock() = file;
}

/// Unix sockets start with 8 KB buffers: a page is 9 MB, and took 13 ms to get through.
fn widen(s: &UnixStream) {
    let size: libc::c_int = 4 << 20;
    // SAFETY: a valid descriptor, and a pointer to an int with its size
    unsafe {
        libc::setsockopt(s.as_raw_fd(), libc::SOL_SOCKET, libc::SO_SNDBUF, (&raw const size).cast(), size_of_val(&size) as _);
    }
}

pub fn socket_path() -> PathBuf {
    if let Some(p) = std::env::var_os("TYPST_PREVIEW_SOCKET") {
        return p.into();
    }
    let cache = std::env::var_os("XDG_CACHE_HOME").map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".cache"));
    cache.join("typst-preview").join("socket")
}

/// Listen for the window. A newer engine (another Zed project) takes over from an older one:
/// it asks it to let go, and the window reconnects to whoever listens.
pub fn listen(events: Sender<Event>) -> std::io::Result<()> {
    let path = socket_path();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    if let Ok(mut old) = UnixStream::connect(&path) {
        let _ = writeln!(old, "{}", json!({"type": "takeover"}));
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path)?;
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let events = events.clone();
            std::thread::spawn(move || {
                let Ok(out) = stream.try_clone() else { return };
                let mut out = Some(out);
                for line in BufReader::new(stream).lines().map_while(Result::ok) {
                    let Ok(msg) = serde_json::from_str::<Value>(&line) else { continue };
                    if msg["type"] == "hello" {
                        if let Some(mut out) = out.take() {
                            widen(&out);
                            if let Some(file) = OPENING.lock().clone() {
                                let _ = send(&mut out, &json!({"type": "opening", "file": file}), &[]);
                            }
                            let _ = events.send(Event::Window(out));
                        }
                    }
                    if events.send(Event::FromWindow(msg)).is_err() {
                        return;
                    }
                }
            });
        }
    });
    Ok(())
}

pub fn send(out: &mut UnixStream, msg: &Value, pixels: &[u8]) -> std::io::Result<()> {
    out.write_all(format!("{msg}\n").as_bytes())?;
    out.write_all(pixels)
}

/// Start the window closed, so opening it is instant. Not when it's running, isn't built, or in
/// tests (which use their own socket).
pub fn open_window() {
    let Some(dir) = socket_path().parent().map(PathBuf::from) else { return };
    let app = dir.join("TypstPreview.app");
    if std::env::var_os("TYPST_PREVIEW_SOCKET").is_some() || !app.exists() {
        return;
    }
    let running = std::fs::read_to_string(dir.join("pid")).ok().and_then(|pid| {
        let out = std::process::Command::new("ps").args(["-o", "comm=", "-p", pid.trim()]).output().ok()?;
        Some(String::from_utf8_lossy(&out.stdout).contains("TypstPreview"))
    });
    if running != Some(true) {
        // its own output must not reach ours: that's the editor's
        let _ = std::process::Command::new("open").arg("-g").arg("-a").arg(app).args(["--args", "--hidden"])
            .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).spawn();
    }
}
