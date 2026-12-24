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
    cache.join("typst-preview/engines").join(format!("{}.sock", std::process::id()))
}

/// Tell the window which project this engine is for.
pub fn announce(roots: &[PathBuf]) {
    let path = socket_path().with_extension("json");
    let _ = std::fs::write(path, json!({"roots": roots}).to_string());
}

pub fn leave() {
    let path = socket_path();
    let _ = std::fs::remove_file(path.with_extension("json"));
    let _ = std::fs::remove_file(path);
}

fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only asks whether the process exists
    pid > 0 && unsafe { libc::kill(pid, 0) } == 0
}

/// Listen for the window. Each engine (one for each project in Zed) has its own socket, named
/// after its process, and the window picks the one for the Zed window in front.
pub fn listen(events: Sender<Event>) -> std::io::Result<()> {
    let path = socket_path();
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
        if std::env::var_os("TYPST_PREVIEW_SOCKET").is_none() {
            // left by engines that were killed
            for f in std::fs::read_dir(dir)?.flatten().map(|f| f.path()) {
                if f.file_stem().and_then(|s| s.to_str()?.parse().ok()).is_some_and(|pid| !alive(pid)) {
                    let _ = std::fs::remove_file(f);
                }
            }
        }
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
    let head = format!("{msg}\n");
    let done = [head.as_bytes(), pixels].into_iter().try_for_each(|mut left| {
        while !left.is_empty() {
            match out.write(left) {
                Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
                Ok(n) => left = &left[n..],
                // the system is short of buffers for a moment: not the window's fault
                Err(e) if e.raw_os_error() == Some(libc::ENOBUFS) || e.kind() == std::io::ErrorKind::Interrupted => {
                    std::thread::sleep(std::time::Duration::from_millis(1));
                }
                Err(e) => return Err(e),
            }
        }
        Ok(())
    });
    if done.is_err() {
        // half a message may have gone out: the window starts again with a new connection
        let _ = out.shutdown(std::net::Shutdown::Both);
    }
    done
}

/// Start the window closed, so opening it is instant. Not when it's running, isn't built, or in
/// tests (which use their own socket).
pub fn open_window() {
    let Some(dir) = socket_path().parent().and_then(|p| p.parent()).map(PathBuf::from) else { return };
    let app = dir.join("TypstPreview.app");
    if std::env::var_os("TYPST_PREVIEW_SOCKET").is_some() || !app.exists() {
        return;
    }
    std::thread::spawn(move || {
        let pid = std::fs::read_to_string(dir.join("pid")).ok().and_then(|p| p.trim().parse::<i32>().ok());
        let running = pid.filter(|pid| {
            let out = std::process::Command::new("ps").args(["-o", "comm=", "-p", &pid.to_string()]).output();
            out.is_ok_and(|o| String::from_utf8_lossy(&o.stdout).contains("TypstPreview"))
        });
        if let Some(pid) = running {
            // one from before the last build is replaced
            let time = |p: PathBuf| std::fs::metadata(p).and_then(|m| m.modified()).ok();
            if time(app.join("Contents/MacOS/TypstPreview")) <= time(dir.join("pid")) {
                return;
            }
            // SAFETY: our own window, checked just above
            unsafe { libc::kill(pid, libc::SIGTERM) };
            for _ in 0..100 {
                if !alive(pid) { break }
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
        }
        // its own output must not reach ours: that's the editor's
        let _ = std::process::Command::new("open").arg("-g").arg("-a").arg(app).args(["--args", "--hidden"])
            .stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status();
    });
}
