--- HyprZone: Simple mouse-tiling for Hyprland, entirely in lua.

---@class HyprZone.Keybinds
---@field move_to_zone? string
---@field drag? string
---@field drag_to_zone? string
---@field drag_swap? string

---@class HyprZone.Zone
---@field monitor? HL.MonitorSelector Optional monitor selector; if omitted, resolved from workspace or cursor monitor.
---@field workspace? HL.WorkspaceSelector Optional workspace selector (e.g. `1`, `"1"`, `"T"`, `"name:T"`, `"special:magic"`).
---@field x integer Monitor-local X offset (pixels, before border/gap adjustment).
---@field y integer Monitor-local Y offset (pixels, before border/gap adjustment).
---@field w integer Zone width (pixels, before border/gap adjustment).
---@field h integer Zone height (pixels, before border/gap adjustment).
---@field rules? table<string, any> Optional window rule overrides; defaults are injected during setup().

---@class HyprZone.Config
---@field zones? HyprZone.Zone[]
---@field keybinds? HyprZone.Keybinds
---@field follow_gaps? boolean Follow Hyprland's general.gaps_in and general.gaps_out settings.
---@field rounding? integer|HL.Corners|nil Default rounding for all zones (nil infers decoration.rounding).
---@field border_size? integer|nil Default border size for all zones (nil infers general.border_size).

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
}

---@type HyprZone.Config
local config = nil
local drag_origin = nil

local function normalize_workspace(ws)
	if type(ws) == "number" then
		return tostring(ws)
	end
	if type(ws) == "string" then
		if tonumber(ws) or ws:match("^name:") or ws:match("^special:") then
			return ws
		end
		return "name:" .. ws
	end
	if type(ws) == "table" or type(ws) == "userdata" then
		if ws.id == nil and ws.addressable_name and not ws.addressable_name:match("^special:") then
			return "name:" .. ws.addressable_name
		end
		return ws.addressable_name or ws.name
	end
	return ws
end

local function get_workspace(sel)
	local ws = hl.get_workspace(sel)
	if ws then
		return ws
	end
	if type(sel) == "string" then
		local bare = sel:match("^name:(.+)$")
		if bare then
			return hl.get_workspace(bare)
		end
	end
	return nil
end

local function workspace_matches(selector, ws)
	if not ws then
		return false
	end
	if type(selector) == "table" or type(selector) == "userdata" then
		return ws.addressable_name == selector.addressable_name
	end
	local s = tostring(selector)
	local bare = s:match("^name:(.+)$") or s
	return ws.name == bare or ws.addressable_name == s or ws.addressable_name == bare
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

-- Returns monitor-local (x, y, w, h) adjusted for window border size and gaps.
local function inset_zone(zone, mon)
	local border = (zone.rules and zone.rules.border_size)
		or config.border_size
		or hl.get_config("general.border_size")
		or 0
	local left, top, right, bottom = border, border, border, border

	if config.follow_gaps then
		local in_t, in_r, in_b, in_l = unpack_gap(hl.get_config("general.gaps_in"))
		local out_t, out_r, out_b, out_l = unpack_gap(hl.get_config("general.gaps_out"))
		local mon_w, mon_h
		if mon then
			mon_w, mon_h = monitor_size(mon)
		end

		left = left + (zone.x <= 0 and out_l or in_l)
		top = top + (zone.y <= 0 and out_t or in_t)
		right = right + ((mon_w and zone.x + zone.w >= mon_w) and out_r or in_r)
		bottom = bottom + ((mon_h and zone.y + zone.h >= mon_h) and out_b or in_b)
	end

	return zone.x + left, zone.y + top, zone.w - left - right, zone.h - top - bottom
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
		if
			cursor.x >= w.at.x
			and cursor.x <= w.at.x + w.size.x
			and cursor.y >= w.at.y
			and cursor.y <= w.at.y + w.size.y
		then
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

---@param swap? boolean When true, move all windows currently in the target zone to the dragged window's original zone.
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
		local gx, gy = mon.x + zone.x, mon.y + zone.y
		if cursor.x >= gx and cursor.y >= gy and cursor.x <= gx + zone.w and cursor.y <= gy + zone.h then
			local active = hl.get_active_window()
			if not active or active.content_type == "game" or not active.floating then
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
							and win.content_type ~= "game"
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

function M.drag()
	drag_origin = nil
	focus_hovered_window()

	local active = hl.get_active_window()
	if not active or active.content_type == "game" or not active.floating then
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
			local ws = get_workspace(zone.workspace)
			mon = ws and ws.monitor
		end
		local lx, ly, w, h = inset_zone(zone, mon)

		zone.rules.float = true
		if zone.monitor ~= nil and zone.rules.monitor == nil then
			zone.rules.monitor = zone.monitor
		end
		if zone.workspace ~= nil and zone.rules.workspace == nil then
			zone.rules.workspace = normalize_workspace(zone.workspace)
		end
		if zone.rules.size == nil then
			zone.rules.size = w .. " " .. h
		end
		if zone.rules.move == nil then
			zone.rules.move = lx .. " " .. ly
		end
	end
end

local function scope_key(zone)
	if zone.workspace ~= nil then
		return "ws:" .. normalize_workspace(zone.workspace)
	elseif zone.monitor ~= nil then
		local mon = hl.get_monitor(zone.monitor)
		return "mon:" .. ((mon and mon.name) or tostring(zone.monitor))
	end
	return "global"
end

local function aspect_diff(z1, z2)
	local r1 = z1.w / z1.h
	local r2 = z2.w / z2.h
	return math.max(r1 / r2, r2 / r1)
end

-- Map windows between to zones in a new layout.
-- Attempts to map windows to zone by by aspect ratio.
local function map_zones(old_zones, new_zones, occupied)
	local mapping = {}
	local claimed = {}
	local candidates = {}

	for oi, oz in ipairs(old_zones) do
		if occupied[oi] then
			for ni, nz in ipairs(new_zones) do
				local diff = aspect_diff(oz, nz)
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

	-- Fallback in relative index order for any occupied zones without a suitable aspect match.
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

	local tag, orig_w, orig_h = find_size_tag(win)
	if tag then
		hl.dispatch(hl.dsp.window.tag({ tag = "-" .. tag, window = win_sel }))
		target_w, target_h = orig_w, orig_h
	elseif old_zone.w >= mon_w or old_zone.h >= mon_h then
		target_w = math.floor(target_w * POPOUT_SCALE)
		target_h = math.floor(target_h * POPOUT_SCALE)
	end
	hl.dispatch(hl.dsp.window.resize({ x = target_w, y = target_h, relative = false, window = win_sel }))

	local cx = math.floor(mon.x + (mon_w - target_w) / 2)
	local cy = math.floor(mon.y + (mon_h - target_h) / 2)
	hl.dispatch(hl.dsp.window.move({ x = cx, y = cy, relative = false, window = win_sel }))
	hl.dispatch(
		hl.dsp.window.set_prop({ prop = "rounding", value = hl.get_config("decoration.rounding"), window = win_sel })
	)
	hl.dispatch(
		hl.dsp.window.set_prop({ prop = "border_size", value = hl.get_config("general.border_size"), window = win_sel })
	)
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
		if win.content_type ~= "game" and (win.fullscreen or 0) == 0 and not win.pinned then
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

	local mapping = #old_zones > 0 and map_zones(old_zones, incoming, occupied) or {}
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
--- By default, replaces only zones matching scopes present in `new_zones`.
--- Pass `replace = true` to replace the entire active zone list outright
--- (scopes whose zones are dropped leave their existing windows untouched).
---@param new_zones HyprZone.Zone[]
---@param replace? boolean When true, replace all active zones instead of merging by scope.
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
			local ws = get_workspace(sample.workspace)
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
					local ws_scope = win.workspace and ("ws:" .. normalize_workspace(win.workspace))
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
						local ws_scope = win.workspace and ("ws:" .. normalize_workspace(win.workspace))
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
	}

	if opts.follow_gaps ~= nil then
		config.follow_gaps = opts.follow_gaps
	end

	init_zones(config.zones)

	if config.keybinds then
		if config.keybinds.drag then
			hl.bind(config.keybinds.drag, M.drag)
			hl.bind(config.keybinds.drag, hl.dsp.window.drag(), { mouse = true })
		end
		if config.keybinds.drag_to_zone then
			hl.bind(config.keybinds.drag_to_zone, M.drag)
			hl.bind(config.keybinds.drag_to_zone, hl.dsp.window.drag(), { mouse = true })
			hl.bind(config.keybinds.drag_to_zone, M.move_to_zone, { release = true })
		end
		if config.keybinds.drag_swap then
			hl.bind(config.keybinds.drag_swap, M.drag)
			hl.bind(config.keybinds.drag_swap, hl.dsp.window.drag(), { mouse = true })
			hl.bind(config.keybinds.drag_swap, function()
				M.move_to_zone(true)
			end, { release = true })
		end
		if config.keybinds.move_to_zone then
			hl.bind(config.keybinds.move_to_zone, M.move_to_zone)
		end
	end

	return M
end

return M
