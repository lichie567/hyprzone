--- HyprZone: Simple mouse-tiling for Hyprland, entirely in lua.

---@class HyprZone.Keybinds
---@field move_to_zone? string|false
---@field drag? string|false
---@field drag_to_zone? string|false

---@class HyprZone.Zone
---@field monitor HL.MonitorSelector
---@field x integer Monitor-local X offset (pixels, before border/gap adjustment).
---@field y integer Monitor-local Y offset (pixels, before border/gap adjustment).
---@field w integer Zone width (pixels, before border/gap adjustment).
---@field h integer Zone height (pixels, before border/gap adjustment).
---@field rules? table<string, any> Optional window rule overrides; defaults are injected during setup().

---@class HyprZone.Config
---@field zones? HyprZone.Zone[]
---@field keybinds? HyprZone.Keybinds|false
---@field follow_gaps? boolean Follow Hyprland's general.gaps_in and general.gaps_out settings.
---@field rounding? integer|HL.Corners|nil Default rounding for all zones (nil infers decoration.rounding).
---@field border_size? integer|nil Default border size for all zones (nil infers general.border_size).

local M = {}

local TAG_PREFIX = "hz:"

---@type HyprZone.Config
local defaults = {
	zones = {},
	follow_gaps = false,
	rounding = nil,
	border_size = nil,
	keybinds = {
		move_to_zone = "SUPER + Z",
		drag = "SUPER + mouse:272",
		drag_to_zone = "SUPER + SHIFT + mouse:272",
	},
}

---@type HyprZone.Config
local config = nil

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
	local border = (zone.rules and zone.rules.border_size) or config.border_size or hl.get_config("general.border_size") or 0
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
	if not cursor then return end

	local mon = hl.get_monitor_at_cursor()
	local ws = (mon and mon.active_workspace) or hl.get_active_workspace()
	if not ws then return end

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

function M.move_to_zone()
	local cursor = hl.get_cursor_pos()
	if not cursor then return end

	for _, zone in ipairs(config.zones) do
		local mon = hl.get_monitor(zone.monitor)
		if mon then
			local gx, gy = mon.x + zone.x, mon.y + zone.y
			if
				cursor.x >= gx
				and cursor.y >= gy
				and cursor.x <= gx + zone.w
				and cursor.y <= gy + zone.h
			then
				local active = hl.get_active_window()
				if not active or active.content_type == "game" or not active.floating then
					return
				end

				if not find_size_tag(active) then
					local size_tag = TAG_PREFIX .. active.size.x .. "x" .. active.size.y
					hl.dispatch(hl.dsp.window.tag({ tag = "+" .. size_tag }))
				end

				local lx, ly, w, h = inset_zone(zone, mon)
				hl.dispatch(hl.dsp.window.move({ monitor = zone.monitor }))
				hl.dispatch(hl.dsp.window.resize({ x = w, y = h, relative = false }))
				hl.dispatch(hl.dsp.window.move({ x = mon.x + lx, y = mon.y + ly, relative = false }))
				hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = zone.rules.rounding }))
				hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = zone.rules.border_size }))
				return
			end
		end
	end
end

function M.drag()
	focus_hovered_window()

	local active = hl.get_active_window()
	if not active or active.content_type == "game" or not active.floating then
		return
	end

	local tag, w, h = find_size_tag(active)
	if tag then
		hl.dispatch(hl.dsp.window.tag({ tag = "-" .. tag }))
		hl.dispatch(hl.dsp.window.resize({ x = w, y = h, relative = false }))
	end

	hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = hl.get_config("decoration.rounding") }))
	hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = hl.get_config("general.border_size") }))
end

---@param opts? HyprZone.Config
function M.setup(opts)
	opts = opts or {}

	config = {
		zones = opts.zones or defaults.zones,
		follow_gaps = defaults.follow_gaps,
		rounding = opts.rounding,
		border_size = opts.border_size,
		keybinds = false,
	}

	if opts.follow_gaps ~= nil then
		config.follow_gaps = opts.follow_gaps
	end

	if opts.keybinds ~= false then
		config.keybinds = {}
		local user_kb = opts.keybinds or {}
		for k, v in pairs(defaults.keybinds) do
			if user_kb[k] == nil then
				config.keybinds[k] = v
			else
				config.keybinds[k] = user_kb[k]
			end
		end
	end

	local default_rounding = config.rounding
	if default_rounding == nil then
		default_rounding = hl.get_config("decoration.rounding")
	end

	local default_border_size = config.border_size
	if default_border_size == nil then
		default_border_size = hl.get_config("general.border_size") or 0
	end

	for _, zone in ipairs(config.zones) do
		zone.rules = zone.rules or {}
		if zone.rules.border_size == nil then
			zone.rules.border_size = default_border_size
		end
		if zone.rules.rounding == nil then
			zone.rules.rounding = default_rounding
		end

		local mon = hl.get_monitor(zone.monitor)
		local lx, ly, w, h = inset_zone(zone, mon)

		zone.rules.float = true
		zone.rules.monitor = zone.monitor
		if zone.rules.size == nil then
			zone.rules.size = w .. " " .. h
		end
		if zone.rules.move == nil then
			zone.rules.move = lx .. " " .. ly
		end
	end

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
		if config.keybinds.move_to_zone then
			hl.bind(config.keybinds.move_to_zone, M.move_to_zone)
		end
	end

	return M
end

return M
