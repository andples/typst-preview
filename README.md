# typst-preview

A native live preview for [Typst](https://typst.app) beside Zed on macOS. Pages are drawn by Typst's
own renderer and shown as pictures, with no web page involved.

    ./switch on      # Zed uses it: updates as you type
    ./switch off     # back to tinymist and LocalView
    ./preview FILE.typ    # without switching: shows a file, updating on each save

The first time, macOS asks to give Typst Preview Accessibility access, which it needs to place itself
beside Zed's window. While it's on, `space p` opens and closes the preview and `space v` gives it the
keyboard (through `typview`, in the owner's dotfiles).

In Zed it also gives errors and warnings, formatting (typstyle), go to definition, hover, and a PDF on
save, from the same compile. It has no autocomplete, renaming or find-references.

Click text to go to it in Zed. With the keyboard in the preview: `j` `k` `h` `l` scroll, `d` `u` half a
page, `Ctrl-F` `Ctrl-B` a page, `gg` `G` top and bottom, `Enter` goes to the middle of the view in Zed,
`Esc` or `q` goes back to Zed. `/` searches (a capital makes it case-sensitive), `n` `N` go through the
matches, and `Enter` goes to the match in Zed. Drag or double-click to select, `Cmd C` or `y` to copy. `Cmd +` `Cmd -` `Cmd 0` zoom, `Cmd W` closes, `Cmd Q` quits.

## How it works

- `typst-preview lsp` is the language server Zed runs (`src/server.rs`). `typst-preview proxy` runs
  tinymist instead, for its other features, and reads the edits passing through (`src/lsp.rs`).
- The engine (`src/engine.rs`) compiles, compares pages, and draws the ones that changed, starting with
  those on view. It uses Typst 0.15.1.
- The window (`window/`) is a Swift app connected by a Unix socket (`src/link.rs`).
  It keeps the last pages of each document in `~/.cache/typst-preview/pages` (`window/Kept.swift`), to
  show while the first compile runs.

## Tests

    cargo test --release --lib
    python3 tests/server.py                   # the language server, in a scratch project
    python3 tests/chain.py ROOT MAIN.typ [lsp]  # keystroke to pixels on a real document
    python3 tests/start.py ENGINE WINDOW ROOT MAIN.typ  # cold starts
    target/release/bench ROOT MAIN.typ 1278   # compile, draw and typing times

`tests/view/main.swift` tests the window's page view in a transparent window. Build it with `window/Link.swift`,
`window/Kept.swift` and `window/Pages.swift`, and run it against `typst-preview watch`.
