--- HyprZone: Simple mouse-tiling for Hyprland, entirely in lua.

---@class HyprZone.Keybinds
---@field move_to_zone? string Move the active window to the zone under the cursor.
---@field drag? string Drag a window, restoring its original size if it was in a zone.
---@field drag_to_zone? string Drag a window and drop it into the zone under the cursor.
---@field drag_swap? string Like drag_to_zone, but swaps places with windows already in that zone.

---@class HyprZone.Zone
---@field monitor? HL.MonitorSelector Optional monitor selector
---@field workspace? HL.WorkspaceSelector Optional workspace selector
---@field layout? string Layout this zone belongs to. Zones without one belong to the default layout.
---@field x number Monitor-local X offset (pixels, or 0-1 fraction of monitor width).
---@field y number Monitor-local Y offset (pixels, or 0-1 fraction of monitor height).
---@field w number Zone width (pixels, or 0-1 fraction of monitor width).
---@field h number Zone height (pixels, or 0-1 fraction of monitor height).
---@field rules? table<string, any> Window rule overrides. setup() fills in the rest, ready to merge into hl.window_rule().

---@class HyprZone.Config
---@field zones? HyprZone.Zone[]
---@field default_layout? string Name of the layout that is active from the start.
---@field keybinds? HyprZone.Keybinds
---@field follow_gaps? boolean Follow Hyprland's general.gaps_in and general.gaps_out settings.
---@field follow_reserved? boolean Lay zones out around bars and other reserved screen space.
---@field fill_empty_zones? boolean Let switch_layout() pull other floating windows into newly added zones.
---@field rounding? integer|HL.Corners Default rounding for all zones (nil infers decoration.rounding).
---@field border_size? integer Default border size for all zones (nil infers general.border_size).
---@field ignore_window? fun(w: HL.Window): boolean Predicate for windows to leave untouched.

local M = {}

local TAG_PREFIX = "hz:"
local ASPECT_THRESHOLD = 1.5
local POPOUT_SCALE = 0.80
local NO_GAPS = { top = 0, right = 0, bottom = 0, left = 0 }

local AXES = {
  { pos = "x", size = "w", near = "left", far = "right" },
  { pos = "y", size = "h", near = "top", far = "bottom" },
}

-- Defaults, overridden by the options given to setup().
---@type HyprZone.Config
local config = {
  zones = {},
  keybinds = {},
  follow_gaps = false,
  follow_reserved = false,
  fill_empty_zones = true,
  ignore_window = function(_)
    return false
  end,
}

local all_zones = {}
local drag_origin = nil

local function notify(text)
  hl.notification.create({ text = "HyprZone: " .. text, timeout = 10000, icon = "warning" })
end

local function dispatch(action, win, args)
  args.window = "address:" .. win.address
  hl.dispatch(hl.dsp.window[action](args))
end

local function round(n)
  return math.floor(n + 0.5)
end

local function contains(point, x, y, w, h)
  return point.x >= x and point.x <= x + w and point.y >= y and point.y <= y + h
end

local function visible_workspace(mon)
  return mon.active_special_workspace or mon.active_workspace
end

local function workspace_matches(selector, ws)
  local target = hl.get_workspace(selector)
  return target ~= nil and ws ~= nil and target.addressable_name == ws.addressable_name
end

local function monitor_matches(selector, mon)
  local target = hl.get_monitor(selector)
  return target ~= nil and target.name == mon.name
end

-- Returns the zones applicable to (mon, ws) by precedence:
-- workspace-scoped > monitor-scoped > global (unscoped).
local function zones_for(zones, mon, ws)
  local ws_zones, mon_zones, global_zones = {}, {}, {}
  for _, zone in ipairs(zones) do
    local on_monitor = zone.monitor == nil or monitor_matches(zone.monitor, mon)
    if zone.workspace ~= nil then
      if on_monitor and workspace_matches(zone.workspace, ws) then
        table.insert(ws_zones, zone)
      end
    elseif zone.monitor == nil then
      table.insert(global_zones, zone)
    elseif on_monitor then
      table.insert(mon_zones, zone)
    end
  end

  if #ws_zones > 0 then
    return ws_zones
  elseif #mon_zones > 0 then
    return mon_zones
  end
  return global_zones
end

local function is_fraction(pos)
  return pos >= 0 and pos < 1
end

local function reserved_space(mon)
  return config.follow_reserved and mon and mon.reserved or NO_GAPS
end

-- Returns the inner and outer gaps to leave around windows.
local function zone_gaps()
  if config.follow_gaps then
    return hl.get_config("general.gaps_in"), hl.get_config("general.gaps_out")
  end
  return NO_GAPS, NO_GAPS
end

-- Global rectangle that zones on this monitor are laid out in.
local function zone_area(mon)
  local w, h = mon.width, mon.height
  if mon.transform % 2 == 1 then
    w, h = h, w
  end
  local reserved = reserved_space(mon)
  return {
    x = mon.x + reserved.left,
    y = mon.y + reserved.top,
    w = w / mon.scale - reserved.left - reserved.right,
    h = h / mon.scale - reserved.top - reserved.bottom,
  }
end

-- Global rectangle of a zone, in pixels.
local function zone_rect(zone, mon)
  local area, rect = zone_area(mon), {}
  for _, axis in ipairs(AXES) do
    local pos, size, total = zone[axis.pos], zone[axis.size], area[axis.size]
    local first = is_fraction(pos) and pos * total or pos
    local last = first + (size <= 1 and size * total or size)
    rect[axis.pos] = area[axis.pos] + round(first)
    rect[axis.size] = round(last) - round(first)
  end
  return rect
end

-- Global rectangle of a window placed in a zone: the zone minus its border and gaps.
local function window_rect(zone, mon)
  local area, rect = zone_area(mon), zone_rect(zone, mon)
  local gaps_in, gaps_out = zone_gaps()
  for _, axis in ipairs(AXES) do
    local first, last = rect[axis.pos], rect[axis.pos] + rect[axis.size]
    local near = first <= area[axis.pos] and gaps_out or gaps_in
    local far = last >= area[axis.pos] + area[axis.size] and gaps_out or gaps_in
    first = first + near[axis.near] + zone.rules.border_size
    last = last - far[axis.far] - zone.rules.border_size
    rect[axis.pos], rect[axis.size] = first, last - first
  end
  return rect
end

-- Returns rules describing zone rect as move and size window rules.
local function rule_geometry(zone)
  local mon = config.follow_reserved and zone.monitor and hl.get_monitor(zone.monitor) or nil
  local reserved = reserved_space(mon)
  local gaps_in, gaps_out = zone_gaps()
  local move, size = {}, {}
  for i, axis in ipairs(AXES) do
    local total = ("(monitor_%s-%s)"):format(axis.size, reserved[axis.near] + reserved[axis.far])
    local pos, length = zone[axis.pos], zone[axis.size]
    local first = is_fraction(pos) and pos .. "*" .. total or pos
    local last = ("rint(%s+%s)"):format(first, length <= 1 and length .. "*" .. total or length)
    first = ("rint(%s)"):format(first)

    local near = (pos <= 0 and gaps_out or gaps_in)[axis.near] + zone.rules.border_size
    local far = ("(%s>=%s?%s:%s)"):format(last, total, gaps_out[axis.far], gaps_in[axis.far])
    move[i] = ("%s+%s"):format(first, reserved[axis.near] + near)
    size[i] = ("%s-%s-%s-%s"):format(last, first, far, near + zone.rules.border_size)
  end
  return table.concat(move, " "), table.concat(size, " ")
end

local function is_managed(win)
  return win.floating and win.fullscreen == 0 and not config.ignore_window(win)
end

-- Returns the zone a window is in, and its index.
local function find_zone(win, zones, mon)
  for i, zone in ipairs(zones) do
    local rect = window_rect(zone, mon)
    local offset = math.max(
      math.abs(win.at.x - rect.x),
      math.abs(win.at.y - rect.y),
      math.abs(win.size.x - rect.w),
      math.abs(win.size.y - rect.h)
    )
    -- Window geometry is truncated to whole pixels, so allow being off by one.
    if offset <= 1 then
      return zone, i
    end
  end
  return nil
end

-- Topmost floating window under the cursor
local function hovered_window()
  local cursor, mon = hl.get_cursor_pos(), hl.get_monitor_at_cursor()
  if not cursor or not mon then
    return nil
  end

  -- Hyprland lists windows from bottom to top, so the last match is the topmost.
  local hovered = nil
  local border = hl.get_config("general.border_size")
  for _, win in ipairs(hl.get_workspace_windows(visible_workspace(mon))) do
    local x, y, w, h = win.at.x - border, win.at.y - border, win.size.x + 2 * border, win.size.y + 2 * border
    if win.floating and win.visible and contains(cursor, x, y, w, h) then
      hovered = win
    end
  end
  return hovered
end

local function find_size_tag(win)
  for _, tag in ipairs(win.tags) do
    local w, h = tag:match("^" .. TAG_PREFIX .. "(%d+)x(%d+)$")
    if w then
      return tag, tonumber(w), tonumber(h)
    end
  end
  return nil
end

local function remember_size(win)
  if not find_size_tag(win) then
    dispatch("tag", win, { tag = "+" .. TAG_PREFIX .. win.size.x .. "x" .. win.size.y })
  end
end

local function rounding_prop(rounding)
  if type(rounding) ~= "table" then
    return rounding
  end
  local r = rounding
  return ("%d %d %d %d"):format(r.top_left or 0, r.top_right or 0, r.bottom_right or 0, r.bottom_left or 0)
end

local function set_style(win, rounding, border_size)
  dispatch("set_prop", win, { prop = "rounding", value = rounding_prop(rounding) })
  dispatch("set_prop", win, { prop = "border_size", value = border_size })
end

local function enter_zone(win, zone, mon)
  local rect = window_rect(zone, mon)
  dispatch("resize", win, { x = rect.w, y = rect.h })
  dispatch("move", win, { x = rect.x, y = rect.y })
  set_style(win, zone.rules.rounding, zone.rules.border_size)
end

local function leave_zone(win)
  local tag, w, h = find_size_tag(win)
  if tag then
    dispatch("tag", win, { tag = "-" .. tag })
    dispatch("resize", win, { x = w, y = h })
  end
  set_style(win, hl.get_config("decoration.rounding"), hl.get_config("general.border_size"))
  return w, h
end

-- Moves a window whose zone is gone to the center of the monitor.
local function pop_out(win, old_zone, mon)
  local area, rect = zone_area(mon), zone_rect(old_zone, mon)
  local w, h = leave_zone(win)
  if not w then
    w, h = win.size.x, win.size.y
    if rect.w >= area.w or rect.h >= area.h then
      w, h = math.floor(w * POPOUT_SCALE), math.floor(h * POPOUT_SCALE)
      dispatch("resize", win, { x = w, y = h })
    end
  end
  dispatch("move", win, { x = math.floor(area.x + (area.w - w) / 2), y = math.floor(area.y + (area.h - h) / 2) })
  dispatch("alter_zorder", win, { mode = "top" })
end

-- Sends the windows in zone to the zone the dragged window came from.
local function swap_out(origin, zone, mon, ws)
  for _, win in ipairs(hl.get_workspace_windows(ws)) do
    if win.address ~= origin.address and not win.pinned and is_managed(win) and find_zone(win, { zone }, mon) then
      dispatch("move", win, { workspace = origin.workspace, follow = false })
      enter_zone(win, origin.zone, origin.monitor)
    end
  end
end

local function begin_drag()
  drag_origin = nil
  local win = hovered_window()
  if not win or config.ignore_window(win) then
    return
  end

  local mon, ws = win.monitor, win.workspace
  drag_origin = { address = win.address, monitor = mon, workspace = ws }
  if is_managed(win) then
    drag_origin.zone = find_zone(win, zones_for(config.zones, mon, ws), mon)
    if drag_origin.zone or find_size_tag(win) then
      leave_zone(win)
    end
  end
end

-- Without the drag_origin check, dragging the empty desktop would move the last focused window.
local function drop(swap)
  local win = hl.get_active_window()
  if drag_origin and win and win.address == drag_origin.address then
    M.move_to_zone(swap)
  end
end

local function bind_drag(key, on_release)
  if not key then
    return
  end
  hl.bind(key, begin_drag)
  hl.bind(key, hl.dsp.window.drag(), { mouse = true })
  if on_release then
    hl.bind(key, on_release, { release = true })
  end
end

-- Returns the rounding and border size of zones that don't set their own.
local function default_style()
  return config.rounding or hl.get_config("decoration.rounding"), config.border_size or hl.get_config("general.border_size")
end

local function is_valid_zone(zone)
  for _, axis in ipairs(AXES) do
    local pos, size = zone[axis.pos], zone[axis.size]
    if type(pos) ~= "number" or type(size) ~= "number" or size <= 0 then
      return false
    end
  end
  return true
end

-- Fills in each zone's window rules, and returns the valid zones.
local function init_zones(zones)
  local rounding, border_size = default_style()
  local valid = {}
  for i, zone in ipairs(zones) do
    if is_valid_zone(zone) then
      local rules = {
        float = true,
        monitor = zone.monitor,
        workspace = zone.workspace,
        rounding = rounding,
        border_size = border_size,
      }

      for key, value in pairs(zone.rules or {}) do
        rules[key] = value
      end
      zone.rules = rules

      local move, size = rule_geometry(zone)
      rules.move = rules.move or move
      rules.size = rules.size or size
      table.insert(valid, zone)
    else
      notify(("ignoring zone %d: x, y, w and h must be numbers, and w and h above 0"):format(i))
    end
  end
  return valid
end

-- Returns the zones in a layout, or in the default layout when name is nil.
local function zones_in_layout(name)
  name = name or config.default_layout
  local zones = {}
  for _, zone in ipairs(all_zones) do
    if (zone.layout or config.default_layout) == name then
      table.insert(zones, zone)
    end
  end
  if name ~= nil and #zones == 0 then
    notify(("no known layout '%s'"):format(tostring(name)))
  end
  return zones
end

local function scope_key(zone)
  if zone.workspace ~= nil then
    local ws = hl.get_workspace(zone.workspace)
    return "ws:" .. (ws and ws.addressable_name or tostring(zone.workspace))
  elseif zone.monitor ~= nil then
    local mon = hl.get_monitor(zone.monitor)
    return "mon:" .. (mon and mon.name or tostring(zone.monitor))
  end
  return "global"
end

local function aspect_diff(z1, z2, mon)
  local r1, r2 = zone_rect(z1, mon), zone_rect(z2, mon)
  local a1, a2 = r1.w / r1.h, r2.w / r2.h
  return math.max(a1 / a2, a2 / a1)
end

-- Maps the index of each occupied old zone to a new zone, preferring similar aspect ratios.
local function map_zones(old_zones, new_zones, occupied, mon)
  local mapping = {}
  local claimed = {}
  local candidates = {}

  for oi, oz in ipairs(old_zones) do
    if occupied[oi] then
      for ni, nz in ipairs(new_zones) do
        local diff = aspect_diff(oz, nz, mon)
        if diff <= ASPECT_THRESHOLD then
          table.insert(candidates, { oi = oi, ni = ni, diff = diff, distance = math.abs(oi - ni) })
        end
      end
    end
  end

  table.sort(candidates, function(a, b)
    if a.diff ~= b.diff then
      return a.diff < b.diff
    end
    if a.distance ~= b.distance then
      return a.distance < b.distance
    end
    return a.oi < b.oi
  end)

  for _, c in ipairs(candidates) do
    if not mapping[c.oi] and not claimed[c.ni] then
      mapping[c.oi] = c.ni
      claimed[c.ni] = true
    end
  end

  -- Fall back to relative-index mapping
  local ni = 1
  for oi = 1, #old_zones do
    if occupied[oi] and not mapping[oi] then
      while claimed[ni] do
        ni = ni + 1
      end
      if ni <= #new_zones then
        mapping[oi] = ni
        claimed[ni] = true
      end
    end
  end

  return mapping
end

-- Moves the windows of one workspace from their old zones to the new ones.
local function reflow(windows, old_zones, new_zones, mon)
  local zoned, unzoned, occupied = {}, {}, {}
  for _, win in ipairs(windows) do
    local _, oi = find_zone(win, old_zones, mon)
    if oi then
      table.insert(zoned, { win = win, oi = oi })
      occupied[oi] = true
    else
      table.insert(unzoned, win)
    end
  end

  local mapping = map_zones(old_zones, new_zones, occupied, mon)
  local filled = {}
  for _, entry in ipairs(zoned) do
    local ni = mapping[entry.oi]
    if ni then
      enter_zone(entry.win, new_zones[ni], mon)
      filled[ni] = true
    else
      pop_out(entry.win, old_zones[entry.oi], mon)
    end
  end

  if config.fill_empty_zones and #new_zones > #old_zones then
    table.sort(unzoned, function(a, b)
      return a.focus_history_id < b.focus_history_id
    end)
    for ni, zone in ipairs(new_zones) do
      if not filled[ni] and #unzoned > 0 then
        local win = table.remove(unzoned, 1)
        remember_size(win)
        enter_zone(win, zone, mon)
      end
    end
  end
end

---@param swap? boolean When true, move windows in the target zone to the dragged window's original zone.
function M.move_to_zone(swap)
  local origin = drag_origin
  drag_origin = nil

  local win, cursor, mon = hl.get_active_window(), hl.get_cursor_pos(), hl.get_monitor_at_cursor()
  if not win or not cursor or not mon or not is_managed(win) then
    return
  end

  local ws = visible_workspace(mon)
  for _, zone in ipairs(zones_for(config.zones, mon, ws)) do
    local rect = zone_rect(zone, mon)
    if contains(cursor, rect.x, rect.y, rect.w, rect.h) then
      if swap and origin and origin.zone and origin.address == win.address then
        local same_place = origin.zone == zone and origin.monitor.name == mon.name
        if not same_place then
          swap_out(origin, zone, mon, ws)
        end
      end
      remember_size(win)
      dispatch("move", win, { workspace = ws })
      enter_zone(win, zone, mon)
      return
    end
  end
end

--- Switch active zones, moving windows from their old zones to the new ones.
---@param layout? HyprZone.Zone[]|string Zones, or the name of a layout given to setup(). Nil means the default layout.
---@param replace? boolean When true, replace all active zones instead of only those with the same scope.
function M.switch_layout(layout, replace)
  local old_zones = config.zones or {}
  local new_zones
  if type(layout) == "table" then
    new_zones = init_zones(layout)
  else
    new_zones = zones_in_layout(layout)
    if #new_zones == 0 then
      return
    end
  end

  local replaced = {}
  for _, zone in ipairs(new_zones) do
    replaced[scope_key(zone)] = true
  end

  config.zones = {}
  for _, zone in ipairs(old_zones) do
    if not replace and not replaced[scope_key(zone)] then
      table.insert(config.zones, zone)
    end
  end
  for _, zone in ipairs(new_zones) do
    table.insert(config.zones, zone)
  end

  local workspaces = {}
  for _, win in ipairs(hl.get_windows({ floating = true })) do
    local mon, ws = win.monitor, win.workspace
    if mon and ws and not win.pinned and is_managed(win) then
      local name = ws.addressable_name
      workspaces[name] = workspaces[name] or { mon = mon, ws = ws, windows = {} }
      table.insert(workspaces[name].windows, win)
    end
  end

  for _, entry in pairs(workspaces) do
    local mon, ws = entry.mon, entry.ws
    reflow(entry.windows, zones_for(old_zones, mon, ws), zones_for(config.zones, mon, ws), mon)
  end
end

---@param opts? HyprZone.Config
function M.setup(opts)
  for key, value in pairs(opts or {}) do
    config[key] = value
  end

  all_zones = init_zones(config.zones)
  config.zones = zones_in_layout()

  local keys = config.keybinds or {}
  bind_drag(keys.drag)
  bind_drag(keys.drag_to_zone, function()
    drop(false)
  end)
  bind_drag(keys.drag_swap, function()
    drop(true)
  end)
  if keys.move_to_zone then
    hl.bind(keys.move_to_zone, function()
      M.move_to_zone()
    end)
  end

  return M
end

return M
