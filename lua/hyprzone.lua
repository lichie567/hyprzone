--- HyprZone: Simple mouse-tiling for Hyprland, entirely in lua.

---@class HyprZone.Keybinds
---@field move_to_zone? string
---@field drag? string
---@field drag_to_zone? string
---@field drag_swap? string

---@class HyprZone.Zone
---@field monitor? HL.MonitorSelector Optional monitor selector
---@field workspace? HL.WorkspaceSelector Optional workspace selector
---@field x number Monitor-local X offset (pixels, or 0-1 fraction of monitor width).
---@field y number Monitor-local Y offset (pixels, or 0-1 fraction of monitor height).
---@field w number Zone width (pixels, or 0-1 fraction of monitor width).
---@field h number Zone height (pixels, or 0-1 fraction of monitor height).
---@field rules? table<string, any> Optional window rule overrides; defaults are injected during setup().

---@class HyprZone.Config
---@field zones? HyprZone.Zone[]
---@field keybinds? HyprZone.Keybinds
---@field follow_gaps? boolean Follow Hyprland's general.gaps_in and general.gaps_out settings.
---@field rounding? integer|HL.Corners|nil Default rounding for all zones (nil infers decoration.rounding).
---@field border_size? integer|nil Default border size for all zones (nil infers general.border_size).
---@field ignore_window? fun(w: HL.Window): boolean Predicate for windows to leave untouched.

local M = {}

local TAG_PREFIX = "hz:"
local ASPECT_THRESHOLD = 1.5
local POPOUT_SCALE = 0.80

---@type HyprZone.Config
local defaults = {
  zones = {},
  follow_gaps = false,
  rounding = nil,
  border_size = nil,
  keybinds = {},
  ignore_window = function(_)
    return false
  end,
}

---@type HyprZone.Config
local config = nil
local drag_origin = nil

local function workspace_matches(selector, ws)
  if not ws then
    return false
  end
  local target = hl.get_workspace(selector)
  return target ~= nil and target.addressable_name == ws.addressable_name
end

local function monitor_matches(selector, mon)
  if not mon then
    return false
  end
  local target = hl.get_monitor(selector)
  return target ~= nil and target.name == mon.name
end

-- Returns the zones applicable to (mon, ws) by precedence:
-- workspace-scoped > monitor-scoped > global (unscoped).
local function zones_for(mon, ws)
  local ws_zones, mon_zones, global_zones = {}, {}, {}
  for _, zone in ipairs(config.zones) do
    if zone.workspace ~= nil then
      if workspace_matches(zone.workspace, ws) then
        if zone.monitor == nil or monitor_matches(zone.monitor, mon) then
          table.insert(ws_zones, zone)
        end
      end
    elseif zone.monitor ~= nil then
      if monitor_matches(zone.monitor, mon) then
        table.insert(mon_zones, zone)
      end
    else
      table.insert(global_zones, zone)
    end
  end

  if #ws_zones > 0 then
    return ws_zones
  elseif #mon_zones > 0 then
    return mon_zones
  end
  return global_zones
end

local function unpack_gap(g)
  if type(g) == "table" then
    return g.top or 0, g.right or 0, g.bottom or 0, g.left or 0
  end
  local n = g or 0
  return n, n, n, n
end

local function monitor_size(mon)
  local w, h = mon.width, mon.height
  if mon.transform % 2 == 1 then
    w, h = h, w
  end
  return w / mon.scale, h / mon.scale
end

local function resolve_axis(pos, size, total)
  local pos_frac = pos >= 0 and pos < 1
  local size_frac = size > 0 and size <= 1
  local p = pos_frac and math.floor(pos * total + 0.5) or pos
  if size_frac then
    local end_p = pos_frac and math.floor((pos + size) * total + 0.5) or (p + math.floor(size * total + 0.5))
    return p, end_p - p
  end
  return p, size
end

-- Resolves monitor-local (x, y, w, h) to integer pixels (supports 0-1 fractions of monitor dimensions).
local function zone_bounds(zone, mon)
  if not mon then
    return zone.x, zone.y, zone.w, zone.h
  end
  local mon_w, mon_h = monitor_size(mon)
  local x, w = resolve_axis(zone.x, zone.w, mon_w)
  local y, h = resolve_axis(zone.y, zone.h, mon_h)
  return x, y, w, h
end

-- Returns monitor-local (x, y, w, h) adjusted for window border size and gaps.
local function inset_zone(zone, mon)
  local zx, zy, zw, zh = zone_bounds(zone, mon)
  local border = (zone.rules and zone.rules.border_size) or config.border_size or hl.get_config("general.border_size") or 0
  local left, top, right, bottom = border, border, border, border

  if config.follow_gaps then
    local in_t, in_r, in_b, in_l = unpack_gap(hl.get_config("general.gaps_in"))
    local out_t, out_r, out_b, out_l = unpack_gap(hl.get_config("general.gaps_out"))
    local mon_w, mon_h
    if mon then
      mon_w, mon_h = monitor_size(mon)
    end

    left = left + (zx <= 0 and out_l or in_l)
    top = top + (zy <= 0 and out_t or in_t)
    right = right + ((mon_w and zx + zw >= mon_w) and out_r or in_r)
    bottom = bottom + ((mon_h and zy + zh >= mon_h) and out_b or in_b)
  end

  return zx + left, zy + top, zw - left - right, zh - top - bottom
end

local function find_size_tag(window)
  for _, tag in ipairs(window.tags or {}) do
    local w, h = tag:match("^" .. TAG_PREFIX .. "(%d+)x(%d+)$")
    if w and h then
      return tag, tonumber(w), tonumber(h)
    end
  end
  return nil
end

local function focus_hovered_window()
  local cursor = hl.get_cursor_pos()
  if not cursor then
    return
  end

  local mon = hl.get_monitor_at_cursor()
  local ws = (mon and mon.active_workspace) or hl.get_active_workspace()
  if not ws then
    return
  end

  local focus_id = nil
  local hovered = nil
  for _, w in pairs(hl.get_workspace_windows(ws)) do
    if cursor.x >= w.at.x and cursor.x <= w.at.x + w.size.x and cursor.y >= w.at.y and cursor.y <= w.at.y + w.size.y then
      if not focus_id or w.focus_history_id < focus_id then
        focus_id = w.focus_history_id
        hovered = w
      end
    end
  end

  if hovered then
    hl.dispatch(hl.dsp.focus({ window = "address:" .. hovered.address }))
    hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top" }))
  end
end

local function find_window_zone(win)
  if not win.monitor then
    return nil
  end
  local mon = win.monitor
  for _, zone in ipairs(zones_for(mon, win.workspace)) do
    local lx, ly, w, h = inset_zone(zone, mon)
    if win.at.x == mon.x + lx and win.at.y == mon.y + ly and win.size.x == w and win.size.y == h then
      return zone
    end
  end
  return nil
end

local function place_window_in_zone(win, zone, mon)
  local win_sel = "address:" .. win.address
  local lx, ly, w, h = inset_zone(zone, mon)
  local gx, gy = mon.x + lx, mon.y + ly

  hl.dispatch(hl.dsp.window.resize({ x = w, y = h, relative = false, window = win_sel }))
  hl.dispatch(hl.dsp.window.move({ x = gx, y = gy, relative = false, window = win_sel }))
  hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = zone.rules.rounding, window = win_sel }))
  hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = zone.rules.border_size, window = win_sel }))
end

---@param swap? boolean When true, move windows in the target zone to the dragged window's original zone.
function M.move_to_zone(swap)
  local origin = drag_origin
  drag_origin = nil

  local cursor = hl.get_cursor_pos()
  local mon = hl.get_monitor_at_cursor()
  if not cursor or not mon then
    return
  end

  local ws = mon.active_special_workspace or mon.active_workspace

  for _, zone in ipairs(zones_for(mon, ws)) do
    local zx, zy, zw, zh = zone_bounds(zone, mon)
    local gx, gy = mon.x + zx, mon.y + zy
    if cursor.x >= gx and cursor.y >= gy and cursor.x <= gx + zw and cursor.y <= gy + zh then
      local active = hl.get_active_window()
      if not active or config.ignore_window(active) or not active.floating then
        return
      end

      local lx, ly, w, h = inset_zone(zone, mon)

      local same_slot = origin and origin.zone == zone and origin.monitor and origin.monitor.name == mon.name
      if swap == true and origin and origin.address == active.address and not same_slot then
        local old_zone = origin.zone
        local old_mon = origin.monitor
        local old_ws = origin.workspace
        if old_mon and ws then
          local zone_gx, zone_gy = mon.x + lx, mon.y + ly
          local cross_ws = old_ws and old_ws.addressable_name ~= ws.addressable_name
          local displaced = {}

          for _, win in pairs(hl.get_workspace_windows(ws)) do
            if
              win.address ~= active.address
              and win.floating
              and win.mapped
              and not config.ignore_window(win)
              and (win.fullscreen or 0) == 0
              and not win.pinned
              and win.at.x == zone_gx
              and win.at.y == zone_gy
              and win.size.x == w
              and win.size.y == h
            then
              table.insert(displaced, win)
            end
          end

          for _, win in ipairs(displaced) do
            if cross_ws then
              hl.dispatch(hl.dsp.window.move({
                workspace = old_ws,
                follow = false,
                window = "address:" .. win.address,
              }))
            end
            place_window_in_zone(win, old_zone, old_mon)
          end
        end
      end

      if not find_size_tag(active) then
        local size_tag = TAG_PREFIX .. active.size.x .. "x" .. active.size.y
        hl.dispatch(hl.dsp.window.tag({ tag = "+" .. size_tag }))
      end

      if ws and ws.special then
        hl.dispatch(hl.dsp.window.move({ workspace = ws }))
      else
        hl.dispatch(hl.dsp.window.move({ monitor = mon.name }))
      end
      hl.dispatch(hl.dsp.window.resize({ x = w, y = h, relative = false }))
      hl.dispatch(hl.dsp.window.move({ x = mon.x + lx, y = mon.y + ly, relative = false }))
      hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = zone.rules.rounding }))
      hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = zone.rules.border_size }))
      return
    end
  end
end

local function drag()
  drag_origin = nil
  focus_hovered_window()

  local active = hl.get_active_window()
  if not active or config.ignore_window(active) or not active.floating then
    return
  end

  local origin_zone = find_window_zone(active)
  if origin_zone then
    drag_origin = {
      address = active.address,
      zone = origin_zone,
      monitor = active.monitor,
      workspace = active.workspace,
    }
  end

  local tag, w, h = find_size_tag(active)
  if tag then
    hl.dispatch(hl.dsp.window.tag({ tag = "-" .. tag }))
    hl.dispatch(hl.dsp.window.resize({ x = w, y = h, relative = false }))
  end

  hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = hl.get_config("decoration.rounding") }))
  hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = hl.get_config("general.border_size") }))
end

local function init_binds(keybinds)
  if keybinds then
    if keybinds.drag then
      hl.bind(keybinds.drag, drag)
      hl.bind(keybinds.drag, hl.dsp.window.drag(), { mouse = true })
    end
    if keybinds.drag_to_zone then
      hl.bind(keybinds.drag_to_zone, drag)
      hl.bind(keybinds.drag_to_zone, hl.dsp.window.drag(), { mouse = true })
      hl.bind(keybinds.drag_to_zone, M.move_to_zone, { release = true })
    end
    if keybinds.drag_swap then
      hl.bind(keybinds.drag_swap, drag)
      hl.bind(keybinds.drag_swap, hl.dsp.window.drag(), { mouse = true })
      hl.bind(keybinds.drag_swap, function()
        M.move_to_zone(true)
      end, { release = true })
    end
    if keybinds.move_to_zone then
      hl.bind(keybinds.move_to_zone, M.move_to_zone)
    end
  end
end

local function init_zones(zones)
  local default_rounding = config.rounding
  if default_rounding == nil then
    default_rounding = hl.get_config("decoration.rounding")
  end

  local default_border_size = config.border_size
  if default_border_size == nil then
    default_border_size = hl.get_config("general.border_size") or 0
  end

  for _, zone in ipairs(zones) do
    zone.rules = zone.rules or {}
    if zone.rules.border_size == nil then
      zone.rules.border_size = default_border_size
    end
    if zone.rules.rounding == nil then
      zone.rules.rounding = default_rounding
    end

    local mon = nil
    if zone.monitor ~= nil then
      mon = hl.get_monitor(zone.monitor)
    elseif zone.workspace ~= nil then
      local ws = hl.get_workspace(zone.workspace)
      mon = ws and ws.monitor
    end
    zone.rules.float = true
    if zone.monitor ~= nil and zone.rules.monitor == nil then
      zone.rules.monitor = zone.monitor
    end
    if zone.workspace ~= nil and zone.rules.workspace == nil then
      zone.rules.workspace = zone.workspace
    end
    if mon or (zone.w > 1 and zone.h > 1) then
      local lx, ly, w, h = inset_zone(zone, mon)
      if zone.rules.size == nil then
        zone.rules.size = w .. " " .. h
      end
      if zone.rules.move == nil then
        zone.rules.move = lx .. " " .. ly
      end
    end
  end
end

local function scope_key(zone)
  if zone.workspace ~= nil then
    local ws = hl.get_workspace(zone.workspace)
    return "ws:" .. ((ws and ws.addressable_name) or tostring(zone.workspace))
  elseif zone.monitor ~= nil then
    local mon = hl.get_monitor(zone.monitor)
    return "mon:" .. ((mon and mon.name) or tostring(zone.monitor))
  end
  return "global"
end

local function aspect_diff(z1, z2, mon)
  local _, _, w1, h1 = zone_bounds(z1, mon)
  local _, _, w2, h2 = zone_bounds(z2, mon)
  local r1 = w1 / h1
  local r2 = w2 / h2
  return math.max(r1 / r2, r2 / r1)
end

-- Map windows between zones in a new layout.
-- Attempts to map windows to zone by by aspect ratio.
local function map_zones(old_zones, new_zones, occupied, mon)
  local mapping = {}
  local claimed = {}
  local candidates = {}

  for oi, oz in ipairs(old_zones) do
    if occupied[oi] then
      for ni, nz in ipairs(new_zones) do
        local diff = aspect_diff(oz, nz, mon)
        if diff <= ASPECT_THRESHOLD then
          table.insert(candidates, { oi = oi, ni = ni, diff = diff })
        end
      end
    end
  end

  table.sort(candidates, function(a, b)
    if a.diff ~= b.diff then
      return a.diff < b.diff
    end
    if a.oi ~= b.oi then
      return a.oi < b.oi
    end
    return a.ni < b.ni
  end)

  for _, c in ipairs(candidates) do
    if not mapping[c.oi] and not claimed[c.ni] then
      mapping[c.oi] = c.ni
      claimed[c.ni] = true
    end
  end

  -- Fallback to relative index order
  local next_ni = 1
  for oi = 1, #old_zones do
    if occupied[oi] and not mapping[oi] then
      while next_ni <= #new_zones and claimed[next_ni] do
        next_ni = next_ni + 1
      end
      if next_ni <= #new_zones then
        mapping[oi] = next_ni
        claimed[next_ni] = true
        next_ni = next_ni + 1
      end
    end
  end

  return mapping
end

local function unzone_window(win, old_zone, mon)
  local win_sel = "address:" .. win.address
  local mon_w, mon_h = monitor_size(mon)
  local target_w, target_h = win.size.x, win.size.y

  local _, _, oz_w, oz_h = zone_bounds(old_zone, mon)
  local tag, orig_w, orig_h = find_size_tag(win)
  if tag then
    hl.dispatch(hl.dsp.window.tag({ tag = "-" .. tag, window = win_sel }))
    target_w, target_h = orig_w, orig_h
  elseif oz_w >= mon_w or oz_h >= mon_h then
    target_w = math.floor(target_w * POPOUT_SCALE)
    target_h = math.floor(target_h * POPOUT_SCALE)
  end
  hl.dispatch(hl.dsp.window.resize({ x = target_w, y = target_h, relative = false, window = win_sel }))

  local cx = math.floor(mon.x + (mon_w - target_w) / 2)
  local cy = math.floor(mon.y + (mon_h - target_h) / 2)
  hl.dispatch(hl.dsp.window.move({ x = cx, y = cy, relative = false, window = win_sel }))
  hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = hl.get_config("decoration.rounding"), window = win_sel }))
  hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = hl.get_config("general.border_size"), window = win_sel }))
  hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top", window = win_sel }))
end

local function reflow_windows(mon, windows, old_zones, incoming)
  local old_rects = {}
  for oi, oz in ipairs(old_zones) do
    local lx, ly, w, h = inset_zone(oz, mon)
    old_rects[oi] = { x = mon.x + lx, y = mon.y + ly, w = w, h = h }
  end

  local matches = {}
  local unzoned_by_ws = {}
  local occupied = {}

  for _, win in ipairs(windows) do
    if not config.ignore_window(win) and (win.fullscreen or 0) == 0 and not win.pinned then
      local matched_oi = nil
      for oi, r in ipairs(old_rects) do
        if win.at.x == r.x and win.at.y == r.y and win.size.x == r.w and win.size.y == r.h then
          matched_oi = oi
          break
        end
      end

      if matched_oi then
        table.insert(matches, { win = win, oi = matched_oi })
        occupied[matched_oi] = true
      else
        local ws_key = (win.workspace and win.workspace.addressable_name) or ""
        unzoned_by_ws[ws_key] = unzoned_by_ws[ws_key] or {}
        table.insert(unzoned_by_ws[ws_key], win)
      end
    end
  end

  local mapping = #old_zones > 0 and map_zones(old_zones, incoming, occupied, mon) or {}
  local filled_by_ws = {}

  for _, m in ipairs(matches) do
    local ni = mapping[m.oi]
    if ni and incoming[ni] then
      place_window_in_zone(m.win, incoming[ni], mon)
      local ws_key = (m.win.workspace and m.win.workspace.addressable_name) or ""
      filled_by_ws[ws_key] = filled_by_ws[ws_key] or {}
      filled_by_ws[ws_key][ni] = true
    else
      unzone_window(m.win, old_zones[m.oi], mon)
    end
  end

  -- When transitioning to a layout with more zones, fill open zones with
  -- unzoned floating windows on the same workspace (most recently focused first).
  if #incoming > #old_zones then
    for ws_key, unzoned in pairs(unzoned_by_ws) do
      table.sort(unzoned, function(a, b)
        return (a.focus_history_id or math.huge) < (b.focus_history_id or math.huge)
      end)

      local filled = filled_by_ws[ws_key] or {}
      local idx = 1
      for ni, zone in ipairs(incoming) do
        if not filled[ni] then
          local win = unzoned[idx]
          if not win then
            break
          end
          idx = idx + 1

          if not find_size_tag(win) then
            local size_tag = TAG_PREFIX .. win.size.x .. "x" .. win.size.y
            hl.dispatch(hl.dsp.window.tag({ tag = "+" .. size_tag, window = "address:" .. win.address }))
          end
          place_window_in_zone(win, zone, mon)
        end
      end
    end
  end
end

--- Switch active zones, reflowing floating windows on affected workspaces/monitors.
---@param new_zones HyprZone.Zone[]
---@param replace? boolean When true, replace all active zones instead of merging.
function M.switch_layout(new_zones, replace)
  init_zones(new_zones)

  -- Group incoming zones by scope (workspace, monitor, or global).
  local new_by_scope = {}
  local scope_order = {}
  for _, zone in ipairs(new_zones) do
    local key = scope_key(zone)
    if not new_by_scope[key] then
      new_by_scope[key] = {}
      table.insert(scope_order, key)
    end
    table.insert(new_by_scope[key], zone)
  end

  -- Split existing zones into replaced scopes vs untouched scopes.
  local old_by_scope = {}
  local kept_zones = {}
  for _, zone in ipairs(config.zones) do
    local key = scope_key(zone)
    if new_by_scope[key] then
      old_by_scope[key] = old_by_scope[key] or {}
      table.insert(old_by_scope[key], zone)
    elseif not replace then
      table.insert(kept_zones, zone)
    end
  end

  -- Track which scopes will exist after the switch so lower-precedence
  -- scopes don't reflow windows owned by a more specific scope.
  local next_scopes = {}
  for _, z in ipairs(kept_zones) do
    next_scopes[scope_key(z)] = true
  end
  for _, k in ipairs(scope_order) do
    next_scopes[k] = true
  end

  -- Reflow windows in each affected scope without disturbing focus.
  for _, key in ipairs(scope_order) do
    local old_zones = old_by_scope[key] or {}
    local incoming = new_by_scope[key]
    local sample = incoming[1]

    if sample.workspace ~= nil then
      local ws = hl.get_workspace(sample.workspace)
      local mon = (sample.monitor ~= nil and hl.get_monitor(sample.monitor)) or (ws and ws.monitor)
      if ws and mon then
        local windows = hl.get_windows({ workspace = ws, floating = true, mapped = true })
        reflow_windows(mon, windows, old_zones, incoming)
      end
    elseif sample.monitor ~= nil then
      local mon = hl.get_monitor(sample.monitor)
      if mon then
        local all_wins = hl.get_windows({ monitor = mon.name, floating = true, mapped = true })
        local windows = {}
        for _, win in ipairs(all_wins) do
          local ws_scope = win.workspace and ("ws:" .. win.workspace.addressable_name)
          if not ws_scope or not next_scopes[ws_scope] then
            table.insert(windows, win)
          end
        end
        reflow_windows(mon, windows, old_zones, incoming)
      end
    else
      for _, mon in ipairs(hl.get_monitors()) do
        if not next_scopes["mon:" .. mon.name] then
          local all_wins = hl.get_windows({ monitor = mon.name, floating = true, mapped = true })
          local windows = {}
          for _, win in ipairs(all_wins) do
            local ws_scope = win.workspace and ("ws:" .. win.workspace.addressable_name)
            if not ws_scope or not next_scopes[ws_scope] then
              table.insert(windows, win)
            end
          end
          reflow_windows(mon, windows, old_zones, incoming)
        end
      end
    end
  end

  for _, zone in ipairs(new_zones) do
    table.insert(kept_zones, zone)
  end
  config.zones = kept_zones
end

---@param opts? HyprZone.Config
function M.setup(opts)
  opts = opts or {}

  config = {
    zones = opts.zones or defaults.zones,
    follow_gaps = defaults.follow_gaps,
    rounding = opts.rounding,
    border_size = opts.border_size,
    keybinds = opts.keybinds or defaults.keybinds,
    ignore_window = opts.ignore_window or defaults.ignore_window,
  }

  if opts.follow_gaps ~= nil then
    config.follow_gaps = opts.follow_gaps
  end

  init_zones(config.zones)
  init_binds(config.keybinds)

  return M
end

return M
