# hyprglaze

Wayland shader wallpaper daemon for Hyprland that reacts to your windows, cursor, and music.


https://github.com/user-attachments/assets/570305f9-8db9-4dda-9ad8-cbc2bcdca8b5


hyprglaze renders GLSL shaders and modular effects on the background layer. The wallpaper knows what is happening above it: window geometry, focus, cursor position, and system audio all feed the shaders in real time.

## Features

- Renders behind all windows via wlr-layer-shell, on a chosen monitor or one instance per monitor
- Draws at the monitor's native resolution on scaled displays, via fractional-scale and viewporter
- Shadertoy-compatible GLSL uniforms (iResolution, iTime, iMouse, iWindow)
- Tracks every visible window through Hyprland's own move and resize animations and follows interactive drags exactly
- Gets compositor state pushed from a small Lua watcher inside Hyprland, so geometry stays live even mid-drag
- Captures system audio through PipeWire/PulseAudio, auto-detecting the output monitor
- Ships 365 Gogh terminal color schemes as palette uniforms; sprites recolor to match the theme
- Loads pluggable effects, each with its own TOML config section, and reloads config live (including the effect)
- Runs real simulations where an effect calls for one: substepped XPBD ball physics with windows as moving colliders, 2D laser ray tracing, space-limited plant growth
- Includes an animated desktop buddy, optionally driven by Claude Haiku on AWS Bedrock

## Effects

| Effect | Description |
|--------|-------------|
| `particles` | Physics balls fall toward the focused window, settle against its frame, and pop when a window hits them |
| `windowglow` | A soft accent glow around the focused window and a faint surface tint on the rest, swelling with bass |
| `concentric` | Concentric rings radiate from every window's edges like contour lines, with a fainter set round the cursor |
| `fluid` | Metaball contour lines flow around your windows and the cursor, merging and pinching apart like liquid |
| `starfield` | A flight through stars and a palette nebula: the cursor steers, music sets the speed, and kicks surge it |
| `visualizer` | A smooth stereo waveform of whatever audio is playing, drawn in palette colors that follow its amplitude |
| `milkdrop` | MilkDrop-style feedback visuals: eleven presets of warp, zoom and waveforms that blend into one another |
| `buddy` | An animated sprite character that lives on your desktop with behaviors of its own, in palette colors |
| `ai-buddy` | The buddy driven by an AI model: it has moods, throws emotes, notices your windows, and climbs the walls |
| `glitch` | Circuit-bent video feedback lit only by your window frames: it stutters, tears and bends faster to music |
| `tide` | A water line that rises through the day with the clock, with teardrops falling in and jets splashing up |
| `fire` | Simulated flames and smoke rise from your window tops; drag a window and its flame streams out behind it |
| `voltaic` | Jagged electrical arcs strike between window borders and cool from white to violet; beats discharge them |
| `moire` | Fine ring gratings from bodies orbiting your windows cross into moiré fringes that pulse to the music |
| `swarm` | A murmuration of starlings pours around windows, flees the cursor's falcon, and roosts on them in quiet |
| `ivy` | Glowing vines climb window frames and screen edges until clad, and wilt when their window moves or closes |
| `weft` | Your windows shine through a grainy diffraction weave, and the audio waveform threads through its fringes |
| `whorl` | A cyclic cellular automaton on a phosphor CRT: spiral waves break around windows and music bends the rules |
| `fur` | A soft combed pile of fuzzy strands: the cursor parts it, windows crush it flat, and bass shivers the coat |
| `amorphous` | Flat liquid blobs in two layers drift, merge and pinch apart, slowing at windows and rippling to music |
| `laser` | Two lasers chase the cursor from opposite corners, bouncing off windows; one hears the lows, one the highs |
| `coral` | Brain coral grown by reaction-diffusion creeps out from window frames, dies back under them, and regrows |
| `cellbloom` | A culture of gel cells under a microscope grows, divides and starves in blooms, crowding round windows |
| `orbs` | Matte spheres half sunk in a plane, lit like a studio render by a low lamp behind the focused window |
| `memphis` | A Memphis print in two flat colors: shapes and halftone dots drift, and every overlap flips the color |
| `darkwave` | A strict grid of small square lamps, woken by slow swells and by real waves from cursor, windows and music |
| `skein` | Ribbons of thin lines strung between slow waves, plucked like strings by the cursor and dancing to music |
| `dither` | A one-bit halo of Bayer dither dots round the focused window, which lifts off and flies when focus moves |
| `snow` | Snow falls past your windows and piles up on them, and flies off again when you shake one |
| `flux` | Magnetic field lines: every window is a bar magnet, the cursor a compass needle, and pulses run with music |
| `crystal` | A ray-traced cluster of quartz shards with real dispersion, lit by your windows, the focused one as key |

## Install

### Requirements

hyprglaze talks to Hyprland through its Lua config manager, which means Hyprland 0.55 or newer configured with `hyprland.lua` rather than the classic `hyprland.conf`. At startup the daemon installs a watcher into the compositor's Lua state; if your Hyprland runs a classic config, hyprglaze will refuse to start.

Developed and tested against 0.56.2. The watcher reads the monitor list through `hl.get_monitors()`; where that is unavailable it degrades to emitting only a heartbeat, which leaves the wallpaper running but tracking nothing, so prefer a recent Hyprland.

### From the AUR

```
yay -S hyprglaze-git
```

### From source

```
sudo pacman -S zig wayland mesa libglvnd stb libpulse
zig build
zig build run
```

To install system-wide (binary, shaders, sprite sheet and the systemd user
units, the same layout as the package):

```
sudo zig build --release=safe --prefix /usr
```

## Usage

```
hyprglaze --effect fire --theme "Rosé Pine"
hyprglaze --output DP-1           # render on a specific monitor
hyprglaze --shader-dir /path/to/shaders
hyprglaze --sprite-dir /path/to/sprites
hyprglaze --list-effects          # list available effects
hyprglaze --list-themes           # list available themes
hyprglaze --set-theme "Nord"      # persist a theme to the config file (hot-reloads)
hyprglaze --help                  # full flag reference
```

From source: substitute `zig build run --` for `hyprglaze`.

To start it with Hyprland, launch one instance per monitor from `hyprland.lua`:

```lua
hl.on("hyprland.start", function()
    hl.exec_cmd("hyprglaze --output DP-1 &")
    hl.exec_cmd("hyprglaze --output HDMI-A-1 &")
end)
```

Without `--output` the wallpaper lands on the monitor that has focus at startup.

A templated systemd unit is packaged as well (`systemctl --user enable --now hyprglaze@DP-1`),
but it is `WantedBy=graphical-session.target`, which only something like uwsm
reaches. If Hyprland is started directly, from a display manager or a
`start-hyprland` script, that target is never activated, so the units run once
because of `--now` and are gone after the next login. Use the `exec_cmd` form
there.

[docs/configuration.md](docs/configuration.md#multiple-monitors) covers what
happens when a monitor goes away and comes back.

## Configuration

hyprglaze reads `~/.config/hypr/hyprglaze.toml` and reloads it live. A minimal config:

```toml
# effect = "fluid"   # omit for no effect (wallpaper/color only)
theme = "Rosé Pine"

[transition]
duration = 0.25

[particles]           # each effect reads its own section
count = 60
```

Wallpaper/effect options (global, per monitor, or per workspace):

```toml
theme = "Tokyo Night"
effect = "particles"
# effects = ["snow", "fluid", "none"]      # optional rotation list
# effect_order = "random"                  # default|random|random-shuffle|ascending|descending|newest|oldest
# effect_interval = 600                    # seconds, or [min, max]

wallpaper = "~/Pictures/wallpapers"        # file, directory, or list via wallpapers = [...]
# wallpapers = ["~/Pictures/a.jpg", "~/Pictures/wallpapers"]
wallpaper_fit = "cover"                    # fill|cover|contain|tile
wallpaper_recursive = false                # also scan subdirectories of wallpaper dirs
wallpaper_order = "random"                 # default|random|random-shuffle|ascending|descending|newest|oldest
wallpaper_interval = [300, 900]            # fixed seconds, or [min, max]
wallpaper_rotation_defer_while_visible = true
preload_wallpapers = true                  # default: true, per-workspace overrideable
# shader_dir = "/path/to/shaders"          # optional override
# sprite_dir = "/path/to/sprites"          # optional override
```

Wallpaper rotation works with a single file, a single directory (including one
image directory), or a mixed list of files and directories; directories are
expanded and all candidates are ordered together. `ascending`/`descending` sort
by path, `newest`/`oldest` by file modification time, `random` picks a random
sequence per session/workspace without immediate repeats, and `random-shuffle`
walks a deterministic shuffled full cycle. For effect lists, `newest`/`oldest`
have no meaning and behave like `ascending`. With
`wallpaper_rotation_defer_while_visible = true`, a rotation that comes due on
the visible workspace is preloaded and applied when that workspace is hidden.
`preload_wallpapers = false` disables both startup preloading and ahead-of-time
rotation decoding (globally or per monitor/workspace). Preloaded images are
decoded once into shared memory and reused across monitor instances. All
options are also available as CLI flags (CLI overrides config); when both
`--effect`/`--effects` or `--wallpaper`/`--wallpapers` are given, the last one
wins, and an empty list (`--wallpapers ""` / `--effects ""`) explicitly clears
the wallpaper / selects `none`. `tile` repeats the image at its native pixel
size. `default` is an alias for `random`.

Per-monitor blocks (`[monitor."NAME"]`, one config for multiple instances), wildcard defaults (`[monitor."*"]`), and per-workspace overrides (`[workspace.N]`) are supported. Precedence: `CLI > [workspace.N] > [monitor."NAME"] > [monitor."*"] > global`.

```toml
[monitor."DP-1"]
wallpaper = "~/Pictures/DP1"
wallpaper_order = "random-shuffle"
wallpaper_interval = [300, 900]

[workspace.1]
effect = "snow"
wallpaper = "~/Pictures/ws1.jpg"

[workspace.2]
effects = ["fire", "particles"]
effect_order = "random"
effect_interval = [120, 300]
```

Audio-reactive effects auto-detect the output monitor; set `sink` in an effect's
section to pick another, or `music = false` to skip capture. The `ai-buddy`
effect needs AWS Bedrock credentials.

[docs/configuration.md](docs/configuration.md) lists every effect's settings and
covers audio sinks and the AI buddy setup.

## How it works

Most Hyprland companions poll the IPC socket. hyprglaze installs a small Lua
watcher inside the compositor that pushes window and cursor changes over
socket2 only when something moves, and replays Hyprland's own animation curves
so the shaders see windows where they are drawn, not where they are going.
[docs/architecture.md](docs/architecture.md) has the details.

## Development

```
zig build          # build
zig build test     # unit tests
zig build ipc-test # watch the state the Lua watcher pushes, live
```

- [docs/effects.md](docs/effects.md): shader uniforms and adding an effect
- [docs/testing.md](docs/testing.md): the nested-Hyprland test harness and probes

## Credits

- Sprite: [Free Tiny Hero Sprites](https://free-game-assets.itch.io/free-tiny-hero-sprites-pixel-art) by Craftpix
- Color schemes: [Gogh](https://github.com/Gogh-Co/Gogh)
- Protocol: [wlr-layer-shell](https://gitlab.freedesktop.org/wlroots/wlr-protocols)

## License

MIT © 2026 Shaun Lastra. See [LICENSE](LICENSE).
