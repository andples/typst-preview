//! typst-preview lsp               the language server for Zed, with the preview
//! typst-preview open              open or close the window beside Zed (for a key in Zed)
//! typst-preview focus             give the window the keyboard, opening it if needed
//! typst-preview proxy [ARGS]      the preview, with tinymist (run with ARGS) as the language server
//! typst-preview watch FILE.typ    preview a file as it's saved, without an editor
use std::path::{Path, PathBuf};
use typst_preview::{engine::{Editor, Engine, Event}, link, lsp, server, world};

/// $TINYMIST, else the newest one Zed's Typst extension downloaded, else the one on PATH.
fn tinymist() -> PathBuf {
    if let Some(p) = std::env::var_os("TINYMIST") {
        return p.into();
    }
    let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
    let dirs = ["Library/Application Support/Zed/extensions/work/typst", ".local/share/zed/extensions/work/typst"];
    dirs.iter().filter_map(|d| std::fs::read_dir(home.join(d)).ok()).flatten().flatten()
        .map(|e| e.path().join("tinymist")).filter(|p| p.is_file())
        .max_by_key(|p| p.metadata().and_then(|m| m.modified()).ok())
        .unwrap_or_else(|| "tinymist".into())
}

struct ZedCommand;
impl Editor for ZedCommand {
    fn jump(&self, p: &Path, line: usize, column: usize) {
        let _ = std::process::Command::new("zed").arg(format!("{}:{}:{}", p.display(), line + 1, column + 1)).spawn();
    }
}

fn watch(file: &str) -> Result<(), String> {
    let path = std::fs::canonicalize(file).map_err(|e| format!("{file}: {e}"))?;
    let text = std::fs::read_to_string(&path).map_err(|e| format!("{file}: {e}"))?;
    // the project: the nearest folder above with a .git, else the file's own
    let root = path.ancestors().skip(1).find(|d| d.join(".git").exists()).or(path.parent()).unwrap().to_path_buf();
    let (events, inbox) = std::sync::mpsc::channel();
    link::listen(events.clone()).map_err(|e| format!("socket: {e}"))?;
    // opened, then closed: the document, read from disk
    link::announce(std::slice::from_ref(&root));
    let _ = events.send(Event::Text { path: path.clone(), text, cursor: None });
    let _ = events.send(Event::Closed(path));
    let run = std::thread::Builder::new().stack_size(64 << 20).spawn(move || Engine::new(vec![root], Box::new(ZedCommand)).run(inbox)).unwrap();
    run.join().map_err(|_| "the preview engine crashed".to_owned())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if matches!(args.first().map(String::as_str), Some("lsp" | "proxy" | "watch")) {
        world::warm_up();
    }
    let code = match args.first().map(String::as_str) {
        Some("lsp") => server::serve().map_err(|e| e.to_string()),
        Some("open") => link::show_window(false).map(|_| 0),
        Some("focus") => link::show_window(true).map(|_| 0),
        Some("--version") => { println!("typst-preview {}", env!("CARGO_PKG_VERSION")); Ok(0) }
        Some("proxy") => lsp::proxy(&tinymist(), &args[1..]).map_err(|e| format!("can't run tinymist: {e}")),
        Some("watch") if args.len() == 2 => watch(&args[1]).map(|_| 0),
        _ => Err("usage: typst-preview lsp | open | focus | proxy [ARGS] | watch FILE.typ".into()),
    };
    link::leave();
    std::process::exit(code.unwrap_or_else(|e| { eprintln!("typst-preview: {e}"); 1 }));
}
