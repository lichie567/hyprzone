# hyprzone

Simple mouse-tiling for [Hyprland](https://hypr.land), entirely in lua.

## Install

### With [hyprplug](https://github.com/lichie567/hyprplug)

Add this to your `hyprland.lua`:
```lua
require("hyprplug").add("https://github.com/lichie567/hyprzone")
```

### Manual installation

Copy `lua/hyprzone.lua` to `~/.config/hypr/hyprzone.lua`.

## Usage

In `hyprland.lua`, **after** your `hl.config()` call:

```lua
local zones = {
  -- With no workspace/monitor specified its treated as a global zone.
  { x = 1/4, y = 1/4, w = 1/2, h = 1/2 },  -- Single zone covering the center 50% of the screen.

  -- When a more specific scope (monitor/workspace) is given, pre-existing
  -- global zones are replaced with whatever zones you define for that scope.
  { monitor   = "DP-1", x = 0,   y = 0,   w = 0.5, h = 1   }, -- Monitor DP-1 has two zones, a vertical split.
  { monitor   = "DP-1", x = 0.5, y = 0,   w = 0.5, h = 1   },
  { workspace = "1",    x = 0,   y = 0,   w = 0.5, h = 1   }, -- Workspace "1" has three zones: a column on
  { workspace = "1",    x = 0.5, y = 0,   w = 0.5, h = 0.5 }, -- the left and a two window stack on the right.
  { workspace = "1",    x = 0.5, y = 0.5, w = 0.5, h = 0.5 },
}

require("hyprzone").setup({
  zones = zones,
  rounding = 0,
  follow_gaps = false,
  keybinds = {
    move_to_zone = "SUPER + Z",
    drag         = "SUPER + mouse:272",
    drag_to_zone = "SUPER + SHIFT + mouse:272",
    drag_swap    = "SUPER + ALT + mouse:272",
  },
})
```

**Note**: It is recommended to call hyprzone's `setup()` *after* `hl.config()` and setting your binds, but before defining your window rules.

## Zones

| Field | Description |
| --- | --- |
| `x`, `y` | Position of zone's top left corner. Can be values in pixels or decimal `0.0 - 1.0`. |
| `w`, `h` | Size. Can be values in pixels or decimal `0.0 - 1.0`. |
| `monitor` | Only use this zone on this monitor, accepts any Hyprland monitor selector, e.g. `"DP-1"`. |
| `workspace` | Only use this zone on this workspace, e.g. `1` or `"special:magic"`. |
| `layout` | Name of the layout this zone belongs to, e.g. `"columns"`. Zones without one belong to the default layout. Zones in any other layout stay inactive until you switch to it. See [Switching layouts](#switching-layouts). |
| `rules` | Window rule overrides, e.g. `{ rounding = 0 }`. See [Launching windows in zones](#launching-windows-in-zones). |

The most specific matching scope wins. If a workspace has any zones assigned to it, only those assigned zones exist on that workspace. Otherwise any matching monitor's zones apply, and then any global zones.

## Options

| Option | Default | Description |
| --- | --- | --- |
| `zones` | `{}` | List of zones. |
| `default_layout` | none | Name of layout to enable at startup. Zones without a `layout` are always included. |
| `keybinds` | `{}` | See below. |
| `follow_gaps` | `false` | Apply `general.gaps_in` and `general.gaps_out` around windows in zones. |
| `follow_reserved` | `false` | Lay out zones around bars and other reserved space, instead of the whole monitor. |
| `fill_empty_zones` | `true` | When switching to a layout with more zones, fill the empty ones with other floating windows on the same workspace, most recently focused first. Use `ignore_window` to exclude dialogs or scratchpads. |
| `rounding` | `decoration.rounding` | Global rounding of windows in zones. Can be overwritten in zone `rules`. |
| `border_size` | `general.border_size` | Global border size of windows in zones. Can be overwritten in zone `rules`. |
| `ignore_window` | none | Function that returns `true` for windows HyprZone should leave alone. |


For example, to ignore windows with `content_type` "game":
```lua
ignore_window = function(window)
  return window.content_type == "game"
end
```

### Keybinds

| Keybind | Description |
| --- | --- |
| `drag` | Drag a window without dropping it into a zone. Restores its original size if it was in one. |
| `drag_to_zone` | Drag a window and drop it into the zone under the cursor. |
| `drag_swap` | Like `drag_to_zone`, but windows already in that zone move to the one you dragged from. |
| `move_to_zone` | Move the active window to the zone under the cursor. |


## Launching windows in zones

`setup()` injects window rules into supplied zones' `rules` table: `float`, `move`, `size`, `rounding`, `border_size`, and `monitor` or `workspace` if the zone has them. This lets you easily create window rules that launch specific applications in a specified zone:

```lua
local function window_rule(t1, t2)
  if t2 then
    for k, v in pairs(t2) do
      t1[k] = v
    end
  end
  hl.window_rule(t1)
end

window_rule({
  name = "browser",
  match = { class = "^(librewolf)|(helium)$" },
}, zones[1].rules)
```

**Note**: The zone `rules` are only injected during a call to `setup()` with a `zones` table supplied in options, or when calling `switch_layout()` to a new zone layout. If you define window rules like in the example above, make sure the zones you reference have had their `rules` initialized. Zones with a `layout` are initialized by `setup()` too, so their `rules` are ready before you switch to that layout.

## Switching layouts

`switch_layout(layout, replace)` changes zones on the fly and moves windows from the old zones to the new ones, matching them by shape. Windows left without a zone pop out to the center of the screen.

`layout` can be the name of a layout. Give zones a `layout` name in `setup()`, and they stay inactive until you switch to it. Call `switch_layout()` with no name to switch back to the default layout.

The default layout is the zones without a `layout`. Set the `default_layout` option to give it a name, or to start in one of your named layouts.

```lua
local zones = {
  { x = 0,   y = 0, w = 0.5, h = 1 },
  { x = 0.5, y = 0, w = 0.5, h = 1 },
  { layout = "columns", x = 0,   y = 0, w = 1/3, h = 1 },
  { layout = "columns", x = 1/3, y = 0, w = 1/3, h = 1 },
  { layout = "columns", x = 2/3, y = 0, w = 1/3, h = 1 },
}

local hyprzone = require("hyprzone").setup({ zones = zones })

hl.bind("SUPER + F1", function() hyprzone.switch_layout() end)  -- No args means default layout
hl.bind("SUPER + F2", function() hyprzone.switch_layout("columns") end)
```

`layout` can also be a list of zones:

```lua
hl.bind("SUPER + F3", function()
  hyprzone.switch_layout({
    { x = 0,    y = 0, w = 0.25, h = 1 },
    { x = 0.25, y = 0, w = 0.5,  h = 1 },
    { x = 0.75, y = 0, w = 0.25, h = 1 },
  })
end)
```

By default `switch_layout` does a "partial" layout swap. When swapping to a new layout, if the new layout does not define any zones for a certain scope (monitor/workspace), then those existing layouts are merged with the incoming layout. When `replace` is true, every known zone is dropped and only the zones explicitly in the supplied new layout will be activated.
