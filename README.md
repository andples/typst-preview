# typst-preview

A fast, native live preview for [Typst](https://typst.app) documents, for the
[Zed](https://zed.dev) editor on macOS.

- Opens beside your Zed window and updates as you type
- Follows your scrolling and cursor in Zed
- Click any text in the preview to go to its source
- Smooth zoom, search, text selection and a table of contents
- Vim keys
- Uses the colours of your Zed theme, and leaves photos as they are

It also replaces tinymist as Zed's Typst language server. It has errors and warnings, formatting,
hover, go to definition, find references, rename, suggestions for labels and citations, and can write
a PDF on each save. It doesn't have tinymist's general autocomplete.

## Install

Requires macOS 14 or later and Zed's Typst extension. It builds from source, which takes a few
minutes.

```sh
brew tap andples/tap
brew trust andples/tap   # needed on Homebrew 6 and later
brew install andples/tap/typst-preview
```

Then tell Zed to use it, in `~/.config/zed/settings.json`. On an Intel Mac the path starts with
`/usr/local` instead of `/opt/homebrew`.

```json
"lsp": {
  "tinymist": {
    "binary": { "path": "/opt/homebrew/bin/typst-preview", "arguments": ["lsp"] },
    "settings": { "exportPdf": "onSave" }
  }
}
```

To open it with a key, add these to `~/.config/zed/tasks.json`:

```json
{ "label": "Typst preview", "command": "typst-preview open", "reveal": "never", "hide": "always" },
{ "label": "Typst preview: focus", "command": "typst-preview focus", "reveal": "never", "hide": "always" }
```

and these to `~/.config/zed/keymap.json`. They are for Zed's vim mode, so choose other keys if you
don't use it:

```json
{
  "context": "Editor && vim_mode == normal && extension == typ",
  "bindings": {
    "space p": ["task::Spawn", { "task_name": "Typst preview" }],
    "space v": ["task::Spawn", { "task_name": "Typst preview: focus" }]
  }
}
```

Restart Zed and open a `.typ` file. macOS will ask you to give Typst Preview Accessibility access,
which it needs to place itself beside Zed.

To go back to tinymist, remove the `binary` line.

### From a clone

This needs Rust 1.92 or later and Swift (`xcode-select --install`).

```sh
git clone https://github.com/andples/typst-preview
cd typst-preview
./switch on
```

It installs `typst-preview` into `~/.local/bin`, so use `~/.local/bin/typst-preview` in the Zed settings
and tasks above.

To preview a file without setting up Zed, run `./preview FILE.typ` in the clone. It updates when the
file is saved.

## Keys

`space p` opens and closes the preview, and `space v` moves the keyboard to it. In the preview:

| Key | Action |
|---|---|
| `j` `k` `h` `l` | scroll |
| `d` / `u` | half a page down / up |
| `gg` / `G` / `5G` | first page / last page / page 5 |
| `J` / `K` | next / previous page |
| `}` / `{` | next / previous heading |
| `o` | table of contents |
| `/`, `n` / `N` | search, next / previous match |
| `ma` / `'a` | set a mark / go to it |
| `Ctrl-O` / `Ctrl-I` | go back / forward |
| `+` / `-` / `=`, or pinch | zoom in / out / fit the width |
| `f` | turn following Zed on or off |
| `y` | copy the selection |
| `Enter` | go to this place in Zed |
| `Esc` or `q` | return to Zed |
| `?` | show all the keys |

## Updating

`brew upgrade typst-preview` installs the newest release. In a clone, `./update` checks for a new version
of Typst, and installs it only if it builds and passes the tests.

## Limitations

Zed has no way for a language server to know where you have scrolled to, so typst-preview reads this
from Zed's local database, without changing it. If a new version of Zed stores it differently, the
preview will follow only your cursor.

## Development

The language server and renderer are in `src` (Rust, using Typst's own crates), and the preview window
is in `window` (Swift). To run the tests:

```sh
cargo build --release
cargo test --release --lib
python3 tests/server.py
python3 tests/names.py
```

*The colours follow your Zed theme, which can be customised with [utheme](https://github.com/andples/utheme).*
