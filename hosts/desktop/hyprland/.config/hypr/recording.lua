-- Recording mode, toggled with SUPER + SHIFT + R.
--
-- Splits the monitor of the current workspace into two zones that behave like
-- separate monitors: a 16:9 main zone at full height (2560x1440 on the
-- ultrawide) for the game, and a strip with what is left for OBS. The game is
-- recorded with an OBS window capture, so nothing drawn over it ends up in the
-- video.
--
-- * Tiled windows stay inside their zone. Windows in the main zone are stacked
--   on top of each other at exactly the zone's size, windows in the strip are
--   stacked top to bottom.
-- * A window that appears on the workspace (opened, dragged, made tiled again)
--   goes to the zone under the cursor. OBS always goes to the strip.
-- * SUPER + F fills the zone instead of the monitor ("fake" fullscreen: the app
--   believes it is fullscreen). Fullscreen requests from apps do the same. In
--   the strip that window gets all of it, without gaps, border or rounding.
-- * SUPER + arrows move focus between the zones and through the strip.
-- * SUPER + SHIFT + left/right moves a window to the other zone.
-- * SUPER + ALT + R swaps the sides of the zones.
-- * Only the workspace that was active when the mode was switched on is split;
--   every other workspace stays as it is.
-- * Windows in the main zone get no border, rounding, shadow, blur or dim, keep
--   rendering while unfocused, and inhibit idle while focused.
-- * No window on the recording workspace turns see-through when unfocused.
-- * The main zone alternates sides each time the mode is switched on, to spread
--   OLED wear.
-- * The bar hides on the recording workspace (quickshell RecordingService reads
--   the runtime file below) and dunst is paused.
--
-- The state lives in $XDG_RUNTIME_DIR/recording-mode, so it survives a config
-- reload or a quickshell restart.

local keybinds = require("conf.keybinds")
local mainMod = require("conf.variables").mainMod

local OBS_CLASS = "com.obsproject.Studio"
local GAP = 6 -- around and between windows in the strip, same as gaps_out

-- Window props per kind of window, "unset" again when it stops being one:
-- main for windows in the main zone, full for a window filling the strip
local PROPS = {}
PROPS.main = {
    border_size = "0",
    rounding = "0",
    no_shadow = "1",
    no_blur = "1",
    no_dim = "1",
    render_unfocused = "1",
    idle_inhibit = "2", -- while focused
    no_anim = "1",
}
PROPS.full = {
    border_size = "0",
    rounding = "0",
}

local runtimeFile = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/recording-mode"
local dunstFile = runtimeFile .. ".dunst" -- whether dunst was paused before
local sideFile = (os.getenv("XDG_STATE_HOME") or (os.getenv("HOME") .. "/.local/state")) .. "/recording-mode-side"
-- the runtime file only counts for the Hyprland instance that wrote it
local instance = os.getenv("HYPRLAND_INSTANCE_SIGNATURE") or ""

local state = {
    workspace = nil, -- id of the recording workspace, nil while off
    side = "left", -- side of the main zone
    zones = {}, -- window address -> "main" | "strip"
}
local rules = {} -- workspace id -> its rule handles, reused across toggles
local decorated = {} -- address -> the PROPS kind it has

-- State files --------------------------------------------------------------

local function readFile(path)
    local f = io.open(path)
    if not f then
        return nil
    end
    local text = f:read("*a")
    f:close()
    return text
end

local function writeFile(path, text)
    local f = io.open(path, "w")
    if f then
        f:write(text)
        f:close()
    end
end

-- Read by quickshell's RecordingService, which only looks at workspace=
local function save()
    local lines = {
        "workspace=" .. (state.workspace or -1),
        "side=" .. state.side,
        "instance=" .. instance,
    }
    for address, zone in pairs(state.zones) do
        lines[#lines + 1] = "zone=" .. address .. " " .. zone
    end
    writeFile(runtimeFile, table.concat(lines, "\n") .. "\n")
end

local function load()
    local text = readFile(runtimeFile)
    if not text or not text:find("instance=" .. instance .. "\n", 1, true) then
        return
    end
    for key, value in text:gmatch("(%w+)=([^\n]*)") do
        if key == "workspace" then
            local id = tonumber(value)
            state.workspace = id and id > 0 and id or nil
        elseif key == "side" then
            state.side = value == "right" and "right" or "left"
        elseif key == "zone" then
            local address, zone = value:match("^(%S+) (%a+)$")
            if address then
                state.zones[address] = zone
            end
        end
    end
end

-- before the layout is registered, which can run it right away
load()

-- Windows ------------------------------------------------------------------

local function onRecording(window)
    return state.workspace ~= nil and window ~= nil and window.workspace ~= nil
        and window.workspace.id == state.workspace
end

-- Filling its zone: the app is told it is fullscreen, the compositor is not
local function zoneFull(window)
    return (window.fullscreen or 0) == 0 and (window.fullscreen_client or 0) == 2
end

-- The PROPS kind a window should have, nil for none
local function kindOf(window, zone)
    if zone == "main" then
        return "main"
    elseif zone == "strip" and zoneFull(window) then
        return "full"
    end
    return nil
end

local function setProps(address, kind, on)
    local window = hl.get_window("address:" .. address)
    if not window then
        return
    end
    for prop, value in pairs(PROPS[kind]) do
        hl.dispatch(hl.dsp.window.set_prop({ prop = prop, value = on and value or "unset", window = window }))
    end
end

-- Give every window the props of its kind, take them from the ones that
-- changed kind or left the workspace
local function syncProps()
    for address, zone in pairs(state.zones) do
        local window = hl.get_window("address:" .. address)
        local want = window and kindOf(window, zone)
        if want ~= decorated[address] then
            if decorated[address] then
                setProps(address, decorated[address], false)
            end
            if want then
                setProps(address, want, true)
            end
            decorated[address] = want
        end
    end
    for address, kind in pairs(decorated) do
        if not state.zones[address] then
            setProps(address, kind, false)
            decorated[address] = nil
        end
    end
end

-- Changing window props from inside a layout pass is asking for trouble, so
-- that (and saving) happens right after it
local pending = nil
local function scheduleSync()
    if pending then
        return
    end
    pending = hl.timer(function()
        pending = nil
        syncProps()
        save()
    end, { timeout = 1, type = "oneshot" })
end

-- Layout -------------------------------------------------------------------

local function zoneBoxes(monitor)
    local scale = monitor.scale or 1
    local x, y = monitor.x, monitor.y
    local w, h = monitor.width / scale, monitor.height / scale
    local mainW = math.min(w, math.floor(h * 16 / 9 + 0.5))
    if state.side == "left" then
        return { x = x, y = y, w = mainW, h = h }, { x = x + mainW, y = y, w = w - mainW, h = h }
    end
    return { x = x + w - mainW, y = y, w = mainW, h = h }, { x = x, y = y, w = w - mainW, h = h }
end

-- When the workspace switches layouts (toggling, config reload), Hyprland adds
-- its windows to the layout one at a time, so a window can be missing from a
-- pass and back in the next one. Its zone is kept until the end of the current
-- event loop iteration; a window that comes back later (dragged with the mouse,
-- made tiled again, moved back to the workspace) is new again.
local parked = {}
local parkTimer = nil
local function park(address, zone)
    parked[address] = zone
    state.zones[address] = nil
    parkTimer = parkTimer or hl.timer(function()
        parkTimer = nil
        parked = {}
    end, { timeout = 1, type = "oneshot" })
end

local function inside(box, pos)
    return pos ~= nil and pos.x >= box.x and pos.x < box.x + box.w and pos.y >= box.y and pos.y < box.y + box.h
end

-- Boxes are in absolute layout coordinates and ignore the reserved area, so
-- nothing moves when the bar shows up (scratchpad) or goes away.
local function arrange(ctx)
    -- still called while the workspace leaves this layout after switching off
    if not state.workspace then
        return
    end
    local monitor
    for _, target in ipairs(ctx.targets) do
        monitor = monitor or (target.window and target.window.monitor)
    end
    local workspace = state.workspace and hl.get_workspace(state.workspace)
    monitor = monitor or (workspace and workspace.monitor) or hl.get_active_monitor()
    if not monitor then
        return
    end
    local main, strip = zoneBoxes(monitor)

    local groups = { main = {}, strip = {} }
    local present = {}
    local changed = false
    for _, target in ipairs(ctx.targets) do
        local window = target.window
        local zone = "strip"
        if window then
            zone = state.zones[window.address] or parked[window.address]
            if zone then
                state.zones[window.address] = zone
                parked[window.address] = nil
            else
                -- new here: the zone it is dropped or opened in
                zone = (window.class ~= OBS_CLASS and inside(main, hl.get_cursor_pos())) and "main" or "strip"
                state.zones[window.address] = zone
                changed = true
            end
            present[window.address] = true
            changed = changed or kindOf(window, zone) ~= decorated[window.address]
        end
        table.insert(groups[zone], target)
    end
    for address, zone in pairs(state.zones) do
        if not present[address] then
            park(address, zone)
            changed = true
        end
    end

    -- main zone: every window exactly the zone, stacked on top of each other
    for _, target in ipairs(groups.main) do
        target:place(main)
    end

    -- strip: top to bottom. When one is zone fullscreen it takes all of it, no
    -- gaps or border, with the others behind it.
    local inner = { x = strip.x + GAP, y = strip.y + GAP, w = strip.w - 2 * GAP, h = strip.h - 2 * GAP }
    local full = false
    for _, target in ipairs(groups.strip) do
        full = full or (target.window ~= nil and zoneFull(target.window))
    end
    local n = #groups.strip
    local rowH = math.floor((inner.h - (n - 1) * GAP) / math.max(n, 1))
    for i, target in ipairs(groups.strip) do
        if target.window and zoneFull(target.window) then
            target:place(strip)
        elseif full then
            target:place(inner)
        else
            target:place({ x = inner.x, y = inner.y + (i - 1) * (rowH + GAP), w = inner.w, h = rowH })
        end
    end

    if changed then
        scheduleSync()
    end
end

hl.layout.register("recording", {
    recalculate = arrange,
    -- hl.dsp.layout("refresh") after changing a zone by hand
    layout_msg = function(ctx, msg)
        if msg == "refresh" then
            arrange(ctx)
            return true
        end
        return false
    end,
})

local function refresh()
    hl.dispatch(hl.dsp.layout("refresh"))
end

-- Toggle -------------------------------------------------------------------

-- The layout for the workspace, and no transparency (inactive_opacity) for
-- any window on it, floating ones included
local function setRule(id, enabled)
    if rules[id] then
        for _, rule in ipairs(rules[id]) do
            rule:set_enabled(enabled)
        end
    elseif enabled then
        rules[id] = {
            hl.workspace_rule({
                workspace = tostring(id),
                layout = "lua:recording",
                gaps_in = 0,
                gaps_out = 0,
            }),
            hl.window_rule({
                name = "recording-opaque-" .. id,
                match = { workspace = tostring(id) },
                opaque = true,
            }),
        }
    end
end

local function notify(text)
    hl.notification.create({ text = text, duration = 2500 })
end

-- game: the window for the main zone, the focused one by default
local function enable(game)
    game = game or hl.get_active_window()
    local workspace = game and game.workspace or hl.get_active_workspace()
    if not workspace or workspace.special or not workspace.id or workspace.id < 1 then
        notify("Recording mode: switch to a normal workspace first")
        return
    end

    -- alternate sides, remembered across restarts
    local last = (readFile(sideFile) or ""):match("%a+")
    state.side = last == "left" and "right" or "left"
    writeFile(sideFile, state.side .. "\n")

    state.workspace = workspace.id
    state.zones = {}

    -- the game goes to the main zone, the rest to the strip
    if game then
        state.zones[game.address] = "main"
        if game.floating then
            hl.dispatch(hl.dsp.window.float({ action = "unset", window = game }))
        end
    end
    for _, window in ipairs(hl.get_windows()) do
        local here = window.workspace and window.workspace.id == workspace.id
        if here and not window.floating then
            state.zones[window.address] = state.zones[window.address] or "strip"
        end
        -- a tiled OBS elsewhere comes along
        if window.class == OBS_CLASS and not window.floating and not here then
            hl.dispatch(hl.dsp.window.move({ workspace = workspace.id, window = window }))
            state.zones[window.address] = "strip"
        end
        -- real fullscreen would cover both zones
        if (here or window.class == OBS_CLASS) and (window.fullscreen or 0) ~= 0 then
            hl.dispatch(hl.dsp.window.fullscreen_state({ internal = 0, client = 2, window = window }))
        end
    end

    setRule(workspace.id, true)
    syncProps()
    save()
    hl.exec_cmd("sh -c 'dunstctl is-paused > \"" .. dunstFile .. "\"; dunstctl set-paused true'")
    notify("Recording mode on, game on the " .. state.side)
end

local function disable()
    setRule(state.workspace, false)
    for address, zone in pairs(state.zones) do
        local window = hl.get_window("address:" .. address)
        if window then
            -- what it has, also when decorated was lost in a reload
            decorated[address] = decorated[address] or kindOf(window, zone)
            if zoneFull(window) then
                hl.dispatch(hl.dsp.window.fullscreen_state({ internal = 0, client = 0, window = window }))
            end
        end
    end
    state.workspace = nil
    state.zones = {}
    syncProps()
    save()
    -- resume dunst unless it was paused before
    hl.exec_cmd("sh -c '[ \"$(cat \"" .. dunstFile .. "\" 2>/dev/null)\" = true ] || dunstctl set-paused false; rm -f \"" .. dunstFile .. "\"'")
    notify("Recording mode off")
end

local function toggle(game)
    if state.workspace then
        disable()
    else
        enable(game)
    end
end
hl.bind(mainMod .. " + SHIFT + R", function()
    toggle()
end)

-- Binds and events -----------------------------------------------------------

-- SUPER + F: fill the zone
keybinds.hooks.fullscreen = function()
    local window = hl.get_active_window()
    if not onRecording(window) then
        return false
    end
    local client = zoneFull(window) and 0 or 2
    hl.dispatch(hl.dsp.window.fullscreen_state({ internal = 0, client = client, window = window }))
    if client == 2 then
        hl.dispatch(hl.dsp.window.bring_to_top())
    end
    refresh()
    return true
end

-- Zone next to zone in direction dir, nil at the edge of the monitor
local function zoneTowards(zone, dir)
    if dir ~= "left" and dir ~= "right" then
        return nil
    end
    local towardsMain = dir == state.side
    if zone == "main" and not towardsMain then
        return "strip"
    elseif zone == "strip" and towardsMain then
        return "main"
    end
    return nil
end

local function zoneWindows(zone)
    local list = {}
    for address, z in pairs(state.zones) do
        local window = z == zone and hl.get_window("address:" .. address)
        if window then
            list[#list + 1] = window
        end
    end
    return list
end

-- Zone of a window: its own, or where it is for a floating one; the cursor's
-- without a window
local function zoneOf(window)
    if window and state.zones[window.address] then
        return state.zones[window.address]
    end
    local workspace = hl.get_workspace(state.workspace)
    if not workspace or not workspace.monitor then
        return nil
    end
    local main = zoneBoxes(workspace.monitor)
    local pos = hl.get_cursor_pos()
    if window then
        pos = { x = window.at.x + window.size.x / 2, y = window.at.y + window.size.y / 2 }
    end
    return inside(main, pos) and "main" or "strip"
end

-- On the recording workspace, and not in a special workspace on top of it
local function onRecordingWorkspace()
    local workspace = hl.get_active_workspace()
    local window = hl.get_active_window()
    return state.workspace ~= nil and workspace ~= nil and workspace.id == state.workspace
        and not (window and window.workspace and window.workspace.special)
end

-- SUPER + arrows: Hyprland finds no neighbours in a Lua layout, so do it here.
-- Left/right go to the window used last in the other zone, up/down through
-- the strip.
keybinds.hooks.focus = function(dir)
    if not onRecordingWorkspace() then
        return false
    end
    local window = hl.get_active_window()
    local zone = zoneOf(window)
    local other = zone and zoneTowards(zone, dir)
    local target = nil
    if other then
        for _, w in ipairs(zoneWindows(other)) do
            if not target or w.focus_history_id < target.focus_history_id then
                target = w
            end
        end
    elseif zone == "strip" and window and (dir == "up" or dir == "down") then
        local strip = zoneWindows("strip")
        table.sort(strip, function(a, b)
            return a.at.y < b.at.y
        end)
        for i, w in ipairs(strip) do
            if w.address == window.address then
                target = strip[dir == "up" and i - 1 or i + 1]
            end
        end
    end
    if target then
        hl.dispatch(hl.dsp.focus({ window = target }))
    end
    return true
end

-- SUPER + SHIFT + left/right: to the other zone. Up/down keep the default,
-- which reorders the strip.
keybinds.hooks.move = function(dir)
    local window = hl.get_active_window()
    if not onRecording(window) or window.floating or (dir ~= "left" and dir ~= "right") then
        return false
    end
    local zone = state.zones[window.address]
    local target = zone and zoneTowards(zone, dir)
    if target then
        state.zones[window.address] = target
        refresh()
        if target == "main" then
            hl.dispatch(hl.dsp.window.bring_to_top())
        end
        -- the cursor comes along
        hl.dispatch(hl.dsp.focus({ window = window }))
        scheduleSync()
    end
    return zone ~= nil
end

-- SUPER + ALT + R: swap the sides of the zones
hl.bind(mainMod .. " + ALT + R", function()
    if not onRecordingWorkspace() then
        return
    end
    state.side = state.side == "left" and "right" or "left"
    writeFile(sideFile, state.side .. "\n")
    save()
    refresh()
    notify("Recording mode: game on the " .. state.side)
end)

-- Fullscreen requests from apps (a game's own toggle, F11, ...) fill the zone
hl.on("window.fullscreen", function(window)
    if not onRecording(window) or (window.fullscreen or 0) == 0 then
        return
    end
    hl.dispatch(hl.dsp.window.fullscreen_state({ internal = 0, client = 2, window = window }))
    hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top", window = window }))
end)

-- Back to where we were after a config reload (state loaded at the top)
if state.workspace then
    setRule(state.workspace, true)
    for address, zone in pairs(state.zones) do
        decorated[address] = zone == "main" and "main" or nil
    end
end
save()

-- hyprctl repl 'require("recording").toggle()', optionally with the game
-- window (on any workspace) instead of the focused one
return { toggle = toggle }
