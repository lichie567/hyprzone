# HyprZone

Mouse-driven window zones for [Hyprland](https://hypr.land), written entirely in Lua.

Define zones on your screen, then drag floating windows into them. Windows snap to the zone, and get their original size back when you drag them out.

## Requirements

Hyprland with Lua configuration. Developed against 0.57.

## Install

Copy `lua/hyprzone.lua` to `~/.config/hypr/hyprzone.lua`.

## Usage

In `hyprland.lua`, **after** your `hl.config()` call:

```lua
local hyprzone = require("hyprzone")

local zones = {
  { x = 0,   y = 0, w = 0.5, h = 1 },
  { x = 0.5, y = 0, w = 0.5, h = 1 },
}

hyprzone.setup({
  zones = zones,
  follow_gaps = true,
  keybinds = {
    drag_to_zone = "SUPER + mouse:272",
    drag_swap = "SUPER + SHIFT + mouse:272",
  },
})
```

Remove any existing binds on the same keys, such as the default `SUPER + mouse:272`. HyprZone only moves floating windows. Tiled windows drag as usual.

## Zones

| Field | Description |
| --- | --- |
| `x`, `y` | Position on the monitor. Values from 0 up to (not including) 1 are fractions, anything else is pixels. |
| `w`, `h` | Size. Values up to and including 1 are fractions, anything else is pixels. |
| `monitor` | Only use this zone on this monitor, e.g. `"DP-1"`. |
| `workspace` | Only use this zone on this workspace, e.g. `1` or `"special:magic"`. |
| `rules` | Window rule overrides, e.g. `{ rounding = 0 }`. See [Launching windows in zones](#launching-windows-in-zones). |

The most specific zones win: if a workspace has its own zones, only those apply there. Otherwise its monitor's zones apply, and then zones with neither.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `zones` | `{}` | List of zones. |
| `keybinds` | `{}` | See below. |
| `follow_gaps` | `false` | Apply `general.gaps_in` and `general.gaps_out` around windows in zones. |
| `follow_reserved` | `false` | Lay zones out around bars and other reserved space, instead of the whole monitor. |
| `fill_empty_zones` | `true` | When switching to a layout with more zones, fill the empty ones with other floating windows on the same workspace, most recently focused first. Use `ignore_window` to exclude dialogs or scratchpads. |
| `rounding` | `decoration.rounding` | Rounding of windows in zones. |
| `border_size` | `general.border_size` | Border size of windows in zones. |
| `ignore_window` | none | Function that returns `true` for windows HyprZone should leave alone. |

For example, to ignore picture-in-picture windows:

```lua
ignore_window = function(window)
  return window.title == "Picture-in-Picture"
end
```

### Keybinds

| Keybind | Description |
| --- | --- |
| `drag` | Drag a window without dropping it into a zone. Restores its original size if it was in one. |
| `drag_to_zone` | Drag a window and drop it into the zone under the cursor. |
| `drag_swap` | Like `drag_to_zone`, but windows already in that zone move to the one you dragged from. |
| `move_to_zone` | Move the active window to the zone under the cursor. |

The drag keybinds need a mouse button, such as `mouse:272` (left click). Include a modifier, or normal clicks stop working.

## Launching windows in zones

`setup()` fills in each zone's `rules` with the window rules that place a window there: `float`, `move`, `size`, `rounding`, `border_size`, and `monitor` or `workspace` if the zone has them. Merge them into a window rule to open an app in a zone:

```lua
local function open_in_zone(zone, match)
  local rule = { match = match }
  for key, value in pairs(zone.rules) do
    rule[key] = value
  end
  hl.window_rule(rule)
end

open_in_zone(zones[1], { class = "firefox" })
```

With `follow_reserved`, these rules only account for bars if the zone has a `monitor`, and only bars that were running when the config was loaded. After logging in, run `hyprctl reload` once your bar has started.

## Switching layouts

`switch_layout(zones, replace)` changes zones on the fly and moves windows from the old zones to the new ones, matching them by shape. Windows left without a zone get their original size back and move to the middle of the screen.

```lua
hl.bind("SUPER + F1", function()
  hyprzone.switch_layout({
    { x = 0, y = 0, w = 0.25, h = 1 },
    { x = 0.25, y = 0, w = 0.5, h = 1 },
    { x = 0.75, y = 0, w = 0.25, h = 1 },
  })
end)
```

New zones replace those with the same monitor or workspace, and other zones stay. Pass `true` as the second argument to replace everything. Reloading the config goes back to the zones given to `setup()`.

## Troubleshooting

- **"ignoring zone N"**: a zone has a missing or invalid `x`, `y`, `w` or `h`. Use `0.5`, not `"50%"`.
- **"border or rounding changed after setup()"**: move `setup()` below `hl.config()`.
- **A window keeps the global border or rounding after leaving a zone**: HyprZone resets windows to `general.border_size` and `decoration.rounding` when they leave a zone, which overrides your own window rules for that window. List it in `ignore_window` to avoid this.
