-- rex-mouse-follow-focus: menu and actions for the pointer-follows-focus daemon.
--
-- In ~/.config/rex/init.lua, with Amber:
--
--   { "leovoon/rex-mouse-follow-focus", path = "/Users/leovoon/personal/rex-mouse-follow-focus",
--     main = "rex-mouse-follow-focus", opts = { keys = { menu = "ctrl+alt+m" } } }
--
-- setup options:
--   anchor   "right" (default), "center" or "left"
--   margin   points from the pane edge for left/right (default 24)
--   binary   daemon path (default <repo>/rex-mouse-follow-focus)
--   enabled  start from the menu as enabled (default false)
--   keys     bindings by short name: menu, toggle
--
-- The daemon is detached: it keeps running across Rex restarts. setup never
-- starts it, because setup also runs on `rex config check`.

local M = {}

local DEFAULTS = { anchor = "right", margin = 24, binary = false, rex_bin = false, enabled = false, keys = {} }
M.options = {}
for k, v in pairs(DEFAULTS) do M.options[k] = v end

-- This file is <repo>/lua/rex-mouse-follow-focus/init.lua.
local ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/lua/[^/]+/[^/]+$") or "."

local state_dir
local pid_path

local ANCHORS = { right = "Right edge", center = "Center", left = "Left edge" }

local function fail(message)
    error("rex-mouse-follow-focus: " .. message, 0)
end

local function binary()
    return M.options.binary or (ROOT .. "/rex-mouse-follow-focus")
end

-- The Rex server runs with a minimal PATH, so a detached daemon cannot rely on
-- finding `rex` there. Resolve it from the option, PATH, or the usual places.
local function rex_bin()
    local candidates = { M.options.rex_bin }
    local home = os.getenv("HOME") or ""
    for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
        candidates[#candidates + 1] = dir .. "/rex"
    end
    candidates[#candidates + 1] = home .. "/.local/bin/rex"
    candidates[#candidates + 1] = "/opt/homebrew/bin/rex"
    candidates[#candidates + 1] = "/usr/local/bin/rex"
    for _, candidate in ipairs(candidates) do
        if candidate and candidate ~= "" then
            local f = io.open(candidate, "r")
            if f then
                f:close()
                return candidate
            end
        end
    end
    return nil
end

local function pid()
    local f = pid_path and io.open(pid_path, "r")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return tonumber((text or ""):match("%d+"))
end

local function running()
    local p = pid()
    if not p then return false end
    local res = rex.exec{ "kill", "-0", tostring(p) }
    return res ~= nil and res.ok
end

local function start()
    if running() then return { running = true } end
    local argv = {
        binary(),
        "--anchor", M.options.anchor,
        "--margin", tostring(M.options.margin),
        "--pid-file", pid_path,
    }
    local rb = rex_bin()
    if rb then
        argv[#argv + 1] = "--rex"
        argv[#argv + 1] = rb
    end
    local ok, err = pcall(rex.exec.start, argv, { detach = true, stdout = false, stderr = false })
    if not ok then fail("cannot start the daemon: " .. tostring(err)) end
    return { running = true }
end

local function stop()
    local p = pid()
    if p then rex.exec{ "kill", tostring(p) } end
    if pid_path then pcall(os.remove, pid_path) end
    return { running = false }
end

local function save()
    if not state_dir then return end
    local f = io.open(state_dir .. "/state.json", "w")
    if not f then return end
    f:write(rex.json.encode{
        enabled = M.options.enabled, anchor = M.options.anchor, margin = M.options.margin,
    })
    f:close()
end

local function load()
    if not state_dir then return end
    local f = io.open(state_dir .. "/state.json", "r")
    if not f then return end
    local text = f:read("*a")
    f:close()
    local ok, doc = pcall(rex.json.decode, text)
    if not ok or type(doc) ~= "table" then return end
    if type(doc.anchor) == "string" then M.options.anchor = doc.anchor end
    if tonumber(doc.margin) then M.options.margin = tonumber(doc.margin) end
    M.options.enabled = doc.enabled == true
end

function M.choose_anchor(_ctx)
    if not rex.ui then return {} end
    local items = {}
    for _, id in ipairs{ "right", "center", "left" } do
        items[#items + 1] = { id = id, title = ANCHORS[id] }
    end
    local id = rex.ui.pick{ title = "Position", confirm = "Set", items = items }
    if id == nil then return { cancelled = true } end
    M.options.anchor = id
    save()
    if running() then stop(); start() end
    return { anchor = id }
end

function M.choose_margin(_ctx)
    if not rex.ui then return {} end
    local text = rex.ui.input{
        title = "Offset from the pane edge (points)", placeholder = "24",
        value = tostring(M.options.margin), confirm = "Set",
    }
    if text == nil then return { cancelled = true } end
    local n = tonumber(text)
    if not n or n < 0 then fail("type a number of points, such as 24") end
    M.options.margin = n
    save()
    if running() then stop(); start() end
    return { margin = n }
end

function M.menu(ctx)
    if not rex.ui then return M.toggle(ctx) end
    local items = {}
    local function add(id, title, icon, detail)
        items[#items + 1] = { id = id, title = title, icon = icon, detail = detail }
    end
    local is_running = running()
    if is_running then
        add("disable", "Disable", "stop", "pointer follows focus")
        add("restart", "Restart", "refresh", "apply position and offset")
    else
        add("enable", "Enable", "play", "pointer follows focus")
    end
    add("anchor", "Position: " .. (ANCHORS[M.options.anchor] or M.options.anchor), "cursor")
    add("margin", "Offset: " .. tostring(M.options.margin) .. " pt", "arrow")

    local id = rex.ui.pick{
        title = "Mouse follow focus", placeholder = "Mouse follow focus", confirm = "Run", items = items,
    }
    if id == nil then return { cancelled = true } end
    if id == "enable" then
        M.options.enabled = true
        save()
        return start()
    elseif id == "disable" then
        M.options.enabled = false
        save()
        return stop()
    elseif id == "restart" then
        stop()
        return start()
    elseif id == "anchor" then
        return M.choose_anchor(ctx)
    elseif id == "margin" then
        return M.choose_margin(ctx)
    end
    return {}
end

function M.toggle(ctx)
    local result
    if running() then result = stop() else result = start() end
    M.options.enabled = result.running == true
    save()
    return result
end

function M.setup(opts, ctx)
    for k, v in pairs(opts or {}) do
        if DEFAULTS[k] == nil then
            rex.log("warn", "rex-mouse-follow-focus: ignoring unknown option " .. tostring(k))
        else
            M.options[k] = v
        end
    end

    if ctx and ctx.data_dir then
        state_dir = ctx.data_dir
        rex.exec{ "mkdir", "-p", state_dir }
    end
    pid_path = (state_dir or "/tmp") .. "/daemon.pid"
    load()

    -- Explicit options win over persisted state for this load.
    if opts then
        if opts.anchor then M.options.anchor = opts.anchor end
        if opts.margin then M.options.margin = opts.margin end
        if opts.enabled ~= nil then M.options.enabled = opts.enabled end
    end

    rex.action{
        name = "mff_menu", title = "Mouse follow focus: Menu", category = "Mouse Follow Focus",
        description = "Enable, disable, or configure the pointer that follows pane focus.",
        keywords = "mouse pointer focus scroll warp",
        run = function(action_ctx) return M.menu(action_ctx) end,
    }
    rex.action{
        name = "mff_toggle", title = "Mouse follow focus: Toggle", category = "Mouse Follow Focus",
        description = "Start or stop the pointer-follows-focus daemon.",
        keywords = "mouse pointer focus scroll warp",
        run = function(action_ctx) return M.toggle(action_ctx) end,
    }
    for short, key in pairs(M.options.keys or {}) do
        rex.bind(key, "mff_" .. short)
    end
    return M
end

return M
