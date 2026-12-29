# Noctalia Qalculate

A Noctalia plugin that provides a quick calculator panel powered by qalculate.

<p align="center">
  <img src="/assets/preview.png" alt="Screenshot of the calculator panel with an input text box and history entries visible" />
</p>

## Features

- Uses amazing [libqalculate](https://github.com/qalculate/libqalculate)
- Persistent expression history
- Copy results to clipboard (via a dedicated button or Ctrl+C shortcut)

## Requirements

- [noctalia v5](https://github.com/noctalia-dev/noctalia)
- [qalc](https://github.com/qalculate/libqalculate)
- (Optional, for expression rendering) TeX Live — see below

## Expression rendering

The current result is rendered as a typeset SVG (fractions, roots, integrals, units), replacing the plain-text result. The panel drives TeX Live directly from Lua: it writes a standalone `.tex` document, runs `latex` then `dvisvgm --no-fonts --bbox=3`, and base64-encodes the SVG into a `data:image/svg+xml;base64,...` URI for `ui.image` (verified to work — no Python, no helper scripts). `qalc -latex`'s [siunitx](https://tex.stackexchange.com/questions/37298/what-is-the-siunitx-package) commands (`\qty`, `\num`, `\unit`, …) are handled natively. Intermediate `.tex`/`.dvi`/`.svg` files live in a single fixed temp directory (`/dev/shm/noctalia-qalculate`, falling back to `/tmp/noctalia-qalculate`), overwritten on each render and removed after the SVG is read.

Results are cached per expression + theme color (capped at 30 entries, oldest evicted first); the plain-text result shows first and is swapped for the SVG once rendering finishes. The result is shown in its own card in a fixed-height slot that is always present (SVG capped to it, text vertically centered, copy button always present but only enabled with an answer), so the swap happens in place and the input stays at a constant offset. Placement is a setting (**Result Position**, a dropdown, default Above): above the input, or below it. Any failure (missing `latex`/`dvisvgm`, unrenderable LaTeX) leaves the text result in place. History entries stay plain text.

Toggle: Noctalia Settings → Plugins → Quick Qalculate → **Render Expressions as SVG**.

## Installation

1. Clone this repository into your Noctalia plugins directory:

```sh
mkdir -p ~/.local/share/noctalia/plugins
cd ~/.local/share/noctalia/plugins
git clone https://github.com/shadr/noctalia-qalculate
```

3. (Optional) If Noctalia doesn't see the plugin, then add that `plugins` directory as a plugins source for Noctalia

   `Noctalia Settings > Plugins > Add source > Path`

4. Enable the plugin in Noctalia settings

5. Bind a key to open the calculator panel

## Usage

### IPC Command

The plugin uses built-in Noctalia messages to trigger the calculator panel

```sh
noctalia msg panel-toggle shadr/noctalia-qalculate:panel
```

### Keyboard Shortcuts

Once the panel is open:

- **Enter** - Save current calculation to history
- **Up / Down** - Select previous/next history entry
- **Ctrl+C** - Copy result to the clipboard
- **Esc** - Close panel

## Key Binding Examples

#### Niri

```
binds {
    Mod+A { spawn "noctalia" "msg" "panel-toggle" "shadr/noctalia-qalculate:panel"; }
}
```

#### Hyprland

```
bind = Mod+A, exec, noctalia msg panel-toggle shadr/noctalia-qalculate:panel
```

## Legacy Noctalia v4
You can find quickshell based version of this plugin in [another](https://github.com/shadr/noctalia-qalculate/tree/noctalia-v4) branch.


## License

MIT License - See [LICENSE](LICENSE) for details.
