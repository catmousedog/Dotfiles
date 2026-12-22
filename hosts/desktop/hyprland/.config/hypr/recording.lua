-- Recording mode, toggled with SUPER + SHIFT + R.
--
-- Splits the monitor of the current workspace into two zones that behave like
-- separate monitors: a 16:9 main zone at full height (2560x1440 on the
-- ultrawide) for the game, and a strip with what is left for OBS. The game is
-- recorded with an OBS window capture, so nothing drawn over it ends up in the
-- video.
--
-- * The main zone holds one window, always at exactly the zone's size. It is
--   the focused one when the mode is switched on.
-- * All other tiled windows are stacked in the strip, in equal rows. A new
--   window only goes to the main zone when that is empty, and OBS never does.
-- * SUPER + SHIFT + left/right moves a window to the other zone. The window in
--   the main zone makes place for it and goes to the strip.
-- * SUPER + arrows move focus between the zones and through the strip.
-- * SUPER + F fills the strip instead of the monitor ("fake" fullscreen: the app
--   believes it is fullscreen). Fullscreen requests from apps do the same.
-- * SUPER + V centers a window that becomes floating in its zone. Popups open
--   over the strip when they fit there.
-- * SUPER + ALT + R swaps the sides of the zones.
-- * Only the workspace that was active when the mode was switched on is split;
--   every other workspace stays as it is.
-- * The window in the main zone gets no border, rounding, shadow, blur or dim,
--   keeps rendering while unfocused, and inhibits idle while focused.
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

-- Window props per kind of window, "unset" again when it stops being one:
-- main for the window in the main zone, full for a window filling the strip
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
    main = nil, -- address of the window in the main zone, see mainWindow()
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
    writeFile(runtimeFile, table.concat({
        "workspace=" .. (state.workspace or -1),
        "side=" .. state.side,
        "main=" .. (state.main or ""),
        "instance=" .. instance,
    }, "\n") .. "\n")
end

local function load()
    local text = readFile(runtimeFile)
    if not text or not text:find("instance=" .. instance .. "\n", 1, true) then
        return
    end
    local id = tonumber(text:match("workspace=(%d+)"))
    state.workspace = id and id > 0 and id or nil
    state.side = text:match("side=(%a+)") == "right" and "right" or "left"
    state.main = text:match("main=(0x%x+)")
end

-- before the layout is registered, which can run it right away
load()

-- Windows ------------------------------------------------------------------

local function onRecording(window)
    return state.workspace ~= nil and window ~= nil and window.workspace ~= nil
        and window.workspace.id == state.workspace
end

local function isTiled(window)
    return onRecording(window) and not window.floating
end

-- The window in the main zone, nil when it was closed, moved away or floats
local function mainWindow()
    local window = state.main and hl.get_window("address:" .. state.main)
    return isTiled(window) and window or nil
end

local function isMain(window)
    return window.address == state.main and isTiled(window)
end

local function setMain(address)
    state.main = address
    save()
end

local function stripWindows()
    local list = {}
    for _, window in ipairs(hl.get_windows()) do
        if isTiled(window) and not isMain(window) then
            list[#list + 1] = window
        end
    end
    return list
end

-- Tiled windows the layout has placed. One that is not in here is new.
local known = {}
local function forgetGone()
    for address in pairs(known) do
        if not isTiled(hl.get_window("address:" .. address)) then
            known[address] = nil
        end
    end
end
local function knowAll()
    for _, window in ipairs(hl.get_windows()) do
        known[window.address] = isTiled(window) or nil
    end
end

-- Told it is fullscreen, while the compositor does not treat it as such
local function fakeFull(window)
    return (window.fullscreen or 0) == 0 and (window.fullscreen_client or 0) == 2
end

local function setFakeFull(window, on)
    hl.dispatch(hl.dsp.window.fullscreen_state({ internal = 0, client = on and 2 or 0, window = window }))
end

-- The PROPS kind a window should have, nil for none
local function kindOf(window)
    if isMain(window) then
        return "main"
    elseif isTiled(window) and fakeFull(window) then
        return "full"
    end
    return nil
end

local function setProps(window, kind, on)
    for prop, value in pairs(PROPS[kind]) do
        hl.dispatch(hl.dsp.window.set_prop({ prop = prop, value = on and value or "unset", window = window }))
    end
end

-- Give every window the props of its kind, take them from the ones that
-- changed kind or left the workspace
local function syncProps()
    local before = decorated
    decorated = {}
    for _, window in ipairs(hl.get_windows()) do
        local had, want = before[window.address], kindOf(window)
        if had and had ~= want then
            setProps(window, had, false)
        end
        if want and had ~= want then
            setProps(window, want, true)
        end
        decorated[window.address] = want
    end
end

-- Changing window props from inside a layout pass is asking for trouble, so
-- that happens right after it
local pending = nil
local function scheduleSync()
    pending = pending or hl.timer(function()
        pending = nil
        syncProps()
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

-- Boxes are in absolute layout coordinates and ignore the reserved area, so
-- nothing moves when the bar shows up (scratchpad) or goes away.
local function arrange(ctx)
    -- still called while the workspace leaves this layout after switching off
    local workspace = state.workspace and hl.get_workspace(state.workspace)
    local monitor = workspace and workspace.monitor
    if not monitor then
        return
    end
    local main, strip = zoneBoxes(monitor)

    forgetGone()
    local rows = {}
    for _, target in ipairs(ctx.targets) do
        local window = target.window
        if window and not known[window.address] then
            known[window.address] = true
            if not mainWindow() and window.class ~= OBS_CLASS then
                setMain(window.address)
            end
        end
        if window and window.address == state.main then
            target:place(main)
        else
            rows[#rows + 1] = target
        end
    end

    -- strip: equal rows with the usual gaps. A window filling it takes all of
    -- it, with the others behind it.
    local out = hl.get_config("general.gaps_out")
    local between = hl.get_config("general.gaps_in")
    between = between.top + between.bottom
    local x, y = strip.x + out.left, strip.y + out.top
    local w, h = strip.w - out.left - out.right, strip.h - out.top - out.bottom
    local rowH = math.floor((h - (#rows - 1) * between) / math.max(#rows, 1))
    for i, target in ipairs(rows) do
        if target.window and fakeFull(target.window) then
            target:place(strip)
        else
            target:place({ x = x, y = y + (i - 1) * (rowH + between), w = w, h = rowH })
        end
    end

    scheduleSync()
end

hl.layout.register("recording", {
    recalculate = arrange,
    -- hl.dsp.layout("refresh") after changing the zones by hand
    -- Others are for dwindle (SUPER + J), false would show an error for those.
    layout_msg = function(ctx, msg)
        if msg == "refresh" then
            arrange(ctx)
        end
        return true
    end,
})

-- On the recording workspace, and not in a special workspace on top of it
local function onRecordingWorkspace()
    local workspace = hl.get_active_workspace()
    local window = hl.get_active_window()
    return state.workspace ~= nil and workspace ~= nil and workspace.id == state.workspace
        and not (window and window.workspace and window.workspace.special)
end

-- The message goes to the focused workspace, whatever its layout
local function refresh()
    if onRecordingWorkspace() then
        hl.dispatch(hl.dsp.layout("refresh"))
    end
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
    state.main = game and game.class ~= OBS_CLASS and game.address or nil
    if state.main and game.floating then
        hl.dispatch(hl.dsp.window.float({ action = "toggle", window = game }))
    end
    for _, window in ipairs(hl.get_windows()) do
        -- a tiled OBS elsewhere comes along
        if window.class == OBS_CLASS and not window.floating and not onRecording(window) then
            hl.dispatch(hl.dsp.window.move({ workspace = workspace.id, window = window }))
        end
        -- real fullscreen would cover both zones
        if onRecording(window) and (window.fullscreen or 0) ~= 0 then
            setFakeFull(window, true)
        end
    end

    known = {}
    knowAll()
    setRule(workspace.id, true)
    save()
    hl.exec_cmd("sh -c 'dunstctl is-paused > \"" .. dunstFile .. "\"; dunstctl set-paused true'")
    notify("Recording mode on, game on the " .. state.side)
end

local function disable()
    setRule(state.workspace, false)
    for _, window in ipairs(hl.get_windows()) do
        if onRecording(window) and fakeFull(window) then
            setFakeFull(window, false)
        end
    end
    state.workspace = nil
    state.main = nil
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

-- SUPER + F: fill the strip. The window in the main zone already fills it.
keybinds.hooks.fullscreen = function()
    local window = hl.get_active_window()
    if not onRecording(window) then
        return false
    end
    if isTiled(window) and not isMain(window) then
        setFakeFull(window, not fakeFull(window))
        hl.dispatch(hl.dsp.window.bring_to_top())
        refresh()
    end
    return true
end

-- SUPER + V: a tiled window becomes floating at half its zone, centered in it
keybinds.hooks.float = function()
    local window = hl.get_active_window()
    if not window or not isTiled(window) then
        return false
    end
    local main, strip = zoneBoxes(window.monitor)
    local box = isMain(window) and main or strip
    if fakeFull(window) then
        setFakeFull(window, false)
    end
    hl.dispatch(hl.dsp.window.float({ action = "toggle", window = window }))
    hl.dispatch(hl.dsp.window.resize({ x = math.floor(box.w / 2), y = math.floor(box.h / 2), window = window }))
    hl.dispatch(hl.dsp.window.move({
        x = math.floor(box.x + box.w / 4),
        y = math.floor(box.y + box.h / 4),
        window = window,
    }))
    scheduleSync()
    return true
end

-- Whether direction dir goes from the zone the window is in to the other one.
-- A floating window is in the zone its center is in, no window in the cursor's.
local function towardsOther(window, dir)
    if dir ~= "left" and dir ~= "right" then
        return false
    end
    local inMain
    if window and isTiled(window) then
        inMain = isMain(window)
    else
        local main = zoneBoxes(hl.get_active_monitor())
        local x = window and window.at.x + window.size.x / 2 or hl.get_cursor_pos().x
        inMain = x >= main.x and x < main.x + main.w
    end
    return (dir == state.side) ~= inMain
end

-- SUPER + arrows: Hyprland finds no neighbours in a Lua layout, so do it here.
-- Left/right go to the other zone, to the window used last in the strip,
-- up/down through the strip.
keybinds.hooks.focus = function(dir)
    if not onRecordingWorkspace() then
        return false
    end
    local window = hl.get_active_window()
    local target = nil
    if towardsOther(window, dir) then
        if dir == state.side then
            target = mainWindow()
        else
            for _, w in ipairs(stripWindows()) do
                if not target or w.focus_history_id < target.focus_history_id then
                    target = w
                end
            end
        end
    elseif window and isTiled(window) and not isMain(window) and (dir == "up" or dir == "down") then
        for _, w in ipairs(stripWindows()) do
            local step = w.at.y - window.at.y
            local best = target and target.at.y - window.at.y
            if dir == "up" and step < 0 and (not best or step > best)
                or dir == "down" and step > 0 and (not best or step < best) then
                target = w
            end
        end
    end
    if target then
        hl.dispatch(hl.dsp.focus({ window = target }))
        -- it can be behind a window that fills the strip
        hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top", window = target }))
    end
    return true
end

-- SUPER + SHIFT + left/right: to the other zone. Up/down keep the default,
-- which reorders the strip.
keybinds.hooks.move = function(dir)
    local window = hl.get_active_window()
    if not window or not isTiled(window) then
        return false
    end
    if not towardsOther(window, dir) then
        return isMain(window) or dir == "left" or dir == "right"
    end
    setMain(not isMain(window) and window.address or nil)
    refresh()
    -- the cursor comes along
    hl.dispatch(hl.dsp.focus({ window = window }))
    return true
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

-- Fullscreen requests from apps (a game's own toggle, F11, ...) stay in the zone
hl.on("window.fullscreen", function(window)
    if not onRecording(window) or (window.fullscreen or 0) == 0 then
        return
    end
    setFakeFull(window, true)
    hl.dispatch(hl.dsp.window.alter_zorder({ mode = "top", window = window }))
end)

-- Popups open over the strip, or in the middle of the main zone when they are
-- too wide for it. X11 windows (games, their menus) place themselves.
hl.on("window.open", function(window)
    if not onRecording(window) or not window.floating or window.xwayland then
        return
    end
    local main, strip = zoneBoxes(window.monitor)
    local box = window.size.x <= strip.w and strip or main
    hl.dispatch(hl.dsp.window.move({
        x = math.floor(box.x + (box.w - window.size.x) / 2),
        y = window.at.y,
        window = window,
    }))
end)

-- Back to where we were after a config reload (state loaded at the top)
if state.workspace then
    knowAll()
    setRule(state.workspace, true)
end
-- windows kept their props, but which ones had them is not known anymore
hl.on("config.reloaded", function()
    for _, window in ipairs(hl.get_windows()) do
        if isTiled(window) then
            setProps(window, "main", false)
        end
    end
    decorated = {}
    syncProps()
end)
save()

-- hyprctl repl 'require("recording").toggle()', optionally with the game
-- window (on any workspace) instead of the focused one
return { toggle = toggle }
