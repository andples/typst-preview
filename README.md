# typst-preview

A native live preview for [Typst](https://typst.app) beside Zed on macOS. Pages are drawn by Typst's
own renderer and shown as pictures, with no web page involved.

    ./switch on      # Zed uses it: updates as you type
    ./switch off     # back to tinymist and LocalView
    ./preview FILE.typ    # without switching: shows a file, updating on each save

The first time, macOS asks to give Typst Preview Accessibility access, which it needs to place itself
beside Zed's window. While it's on, `space p` opens and closes the preview and `space v` gives it the
keyboard (through `typview`, in the owner's dotfiles).

In Zed it also gives errors and warnings, formatting (typstyle), go to definition, find references,
rename, hover, suggestions for labels and citations after `@`, and a PDF on save, from the same compile.
A rename is tried in memory first, and refused if it would change what the pages say. There's no other
autocomplete.

Photos and screenshots keep their own colours. The rest, plots on white included, takes the theme's.

## In the preview

It follows Zed: the top of Zed's view is at the top here, and the cursor is always on view. `f` turns that
off and on (it's remembered), and `s` goes there once. Zed doesn't tell language servers when a view
scrolls, so this reads the place from Zed's own database, without changing it. If a new version of Zed
stores it differently, the preview follows the cursor only.

Click text to go to it in Zed, pinch or double-tap to zoom, drag or double-click to select. The keys are
vim's, and `?` lists them:

- `j` `k` `h` `l`, `d` `u`, `Ctrl-F` `Ctrl-B`, `Ctrl-E` `Ctrl-Y`, `gg` `G`, `0` `$` scroll. A number first repeats.
- `5G` page 5, `J` `K` next and previous page, `H` `M` `L` top, middle and bottom of this page
- `}` `{` next and previous heading, `]]` `[[` chapter, `o` the contents
- `/` searches (a capital makes it case-sensitive), `n` `N` go through the matches
- `ma` marks a place, `'a` goes to it, `Ctrl-O` `Ctrl-I` go back and forward, `''` to the last place
- `Enter` goes to the match, or the middle of the view, in Zed. `Esc`, `q` or `space v` go back to Zed.
- `+` `-` `=` zoom (or `Cmd` with scroll, or the menu bar icon), `y` copies, `Cmd W` closes, `Cmd Q` quits

With several projects open, the preview goes with the Zed window in front.

## Updating

    ./update            # the newest Typst: built and tested in a copy, used only if the tests pass
    ./update --check    # is there one?
    ./update --rebuild  # the same after changing the code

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
    python3 tests/names.py                    # rename, references, suggestions, the map, photos
    python3 tests/two.py ENGINE WINDOW        # two projects at once
    python3 tests/chain.py ROOT MAIN.typ [lsp]  # keystroke to pixels on a real document
    python3 tests/start.py ENGINE WINDOW ROOT MAIN.typ  # cold starts
    target/release/bench ROOT MAIN.typ 1278   # compile, draw and typing times

`tests/view/main.swift` tests the window's page view, keys, zoom and following in a transparent window. Build
it with everything in `window/` but `main.swift`, and run it against `typst-preview watch`.
