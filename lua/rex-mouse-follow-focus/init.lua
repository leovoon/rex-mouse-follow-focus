-- rex-mouse-follow-focus: menu and actions for the pointer-follows-focus daemon.
--
-- In ~/.config/rex/init.lua, with Amber:
--
--   { "leovoon/rex-mouse-follow-focus", path = "/path/to/rex-mouse-follow-focus",
--     main = "rex-mouse-follow-focus", opts = { keys = { menu = "ctrl+alt+m" } } }
--
-- setup options:
--   anchor   "right" (default), "center" or "left"
--   margin   points from the pane edge for left/right (default 24)
--   binary   daemon path (default <repo>/rex-mouse-follow-focus)
--   rex_bin  path to the rex CLI (default: found on PATH or in the usual places)
--   enabled  start from the menu as enabled (default false)
--   keys     bindings by short name: menu, toggle
--
-- The daemon is detached: it keeps running across Rex restarts. setup never
-- starts it, because setup also runs on `rex config check`.

local M = {}

local DEFAULTS = { anchor = "right", margin = 24, binary = false, rex_bin = false, enabled = false, keys = {} }
local VALID_KEYS = { menu = true, toggle = true }
local ANCHORS = { right = "Right edge", center = "Center", left = "Left edge" }
local POLL_DELAYS = { "0.01", "0.01", "0.02", "0.03", "0.05", "0.05", "0.08", "0.1", "0.1" }

-- This file is <repo>/lua/rex-mouse-follow-focus/init.lua.
local ROOT = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/lua/[^/]+/[^/]+$") or "."

local state_dir
local pid_path
local state_path
local log_path
local state_dir_ready = false
local cached_rex_opt
local cached_rex_path

M.options = {}
for k, v in pairs(DEFAULTS) do M.options[k] = v end

local function fail(message)
    error("rex-mouse-follow-focus: " .. message, 0)
end

local function warn(message)
    rex.log("warn", "rex-mouse-follow-focus: " .. message)
end

-- io.open succeeds on a directory on macOS, so probe with a read.
local function file_readable(path)
    if not path then return false end
    local f = io.open(path, "r")
    if not f then return false end
    local _, err = f:read(0)
    f:close()
    return err == nil
end

local function ensure_state_dir()
    if not state_dir or state_dir_ready then return end
    rex.exec{ "mkdir", "-p", state_dir }
    state_dir_ready = true
end

local function valid_anchor(value)
    return type(value) == "string" and ANCHORS[value] ~= nil
end

local function valid_margin(value)
    local n = tonumber(value)
    return n ~= nil and n >= 0 and n == n and n ~= math.huge
end

local function binary()
    return M.options.binary or (ROOT .. "/rex-mouse-follow-focus")
end

-- The Rex server runs with a minimal PATH, so a detached daemon cannot rely on
-- finding `rex` there. Resolve it from the option, PATH, or the usual places.
local function rex_bin()
    if cached_rex_path and cached_rex_opt == M.options.rex_bin and file_readable(cached_rex_path) then
        return cached_rex_path
    end
    local candidates = { M.options.rex_bin }
    local home = os.getenv("HOME") or ""
    for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
        candidates[#candidates + 1] = dir .. "/rex"
    end
    candidates[#candidates + 1] = home .. "/.local/bin/rex"
    candidates[#candidates + 1] = "/opt/homebrew/bin/rex"
    candidates[#candidates + 1] = "/usr/local/bin/rex"
    for _, candidate in ipairs(candidates) do
        if file_readable(candidate) then
            cached_rex_opt = M.options.rex_bin
            cached_rex_path = candidate
            return candidate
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

-- A pid alone proves nothing after a reboot: check the process is our daemon
-- before reporting it as running or sending it a signal.
local function is_daemon_pid(p)
    if not p then return false end
    local name = binary():match("([^/]+)$") or "rex-mouse-follow-focus"
    local res = rex.exec{ "ps", "-p", tostring(p), "-o", "comm=" }
    if res == nil or not res.ok then return false end
    return (res.stdout or ""):find(name, 1, true) ~= nil
end

local function running()
    return is_daemon_pid(pid())
end

-- Stepped polling: fast when the daemon settles quickly, bounded otherwise.
local function wait_running(want)
    if running() == want then return true end
    for _, delay in ipairs(POLL_DELAYS) do
        rex.exec{ "sleep", delay }
        if running() == want then return true end
    end
    return running() == want
end

local function last_log_line()
    if not log_path then return nil end
    local f = io.open(log_path, "r")
    if not f then return nil end
    local last
    for line in f:lines() do
        if line:match("%S") then last = line end
    end
    f:close()
    return last
end

local function start()
    if running() then return { running = true } end
    local bin = binary()
    if not file_readable(bin) then
        fail("daemon binary not found at " .. bin .. "; build it first")
    end
    ensure_state_dir()
    -- A dead pid would confuse the wait below.
    if pid_path then pcall(os.remove, pid_path) end

    local argv = { bin, "--anchor", M.options.anchor, "--margin", tostring(M.options.margin) }
    if pid_path then
        argv[#argv + 1] = "--pid-file"
        argv[#argv + 1] = pid_path
    end
    if state_path then
        argv[#argv + 1] = "--config-file"
        argv[#argv + 1] = state_path
    end
    if log_path then
        argv[#argv + 1] = "--log-file"
        argv[#argv + 1] = log_path
    end
    local rb = rex_bin()
    if rb then
        argv[#argv + 1] = "--rex"
        argv[#argv + 1] = rb
    end

    local ok, err = pcall(rex.exec.start, argv, { detach = true, stdout = false, stderr = false })
    if not ok then fail("cannot start the daemon: " .. tostring(err)) end
    if not wait_running(true) then
        local reason = last_log_line()
        fail("the daemon exited right after starting" ..
            (reason and (": " .. reason) or "; run it in a terminal to see why"))
    end
    return { running = true }
end

local function stop()
    local p = pid()
    if not p then return { running = false } end
    if not is_daemon_pid(p) then
        if pid_path then pcall(os.remove, pid_path) end
        return { running = false }
    end
    rex.exec{ "kill", "-TERM", tostring(p) }
    if wait_running(false) then
        if pid_path then pcall(os.remove, pid_path) end
        return { running = false }
    end
    if is_daemon_pid(p) then
        warn("daemon " .. p .. " ignored SIGTERM, sending SIGKILL")
        rex.exec{ "kill", "-KILL", tostring(p) }
        for _, delay in ipairs{ "0.02", "0.05", "0.1" } do
            if not running() then break end
            rex.exec{ "sleep", delay }
        end
    end
    if running() then return { running = true, error = "did not exit" } end
    if pid_path then pcall(os.remove, pid_path) end
    return { running = false }
end

local function save()
    if not state_path then return end
    ensure_state_dir()
    local tmp = state_path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write(rex.json.encode{
        enabled = M.options.enabled, anchor = M.options.anchor, margin = M.options.margin,
    })
    f:close()
    local ok = os.rename(tmp, state_path)
    if not ok then pcall(os.remove, tmp) end
end

local function load()
    if not state_path then return end
    local f = io.open(state_path, "r")
    if not f then return end
    local text = f:read("*a")
    f:close()
    local ok, doc = pcall(rex.json.decode, text)
    if not ok or type(doc) ~= "table" then return end
    if valid_anchor(doc.anchor) then M.options.anchor = doc.anchor end
    if valid_margin(doc.margin) then M.options.margin = tonumber(doc.margin) end
    M.options.enabled = doc.enabled == true
end

-- Ask the running daemon to reload state.json in place; restart only when it
-- cannot (older build, dead pid).
local function reload_or_restart()
    local p = pid()
    if not is_daemon_pid(p) then return end
    local res = rex.exec{ "kill", "-USR1", tostring(p) }
    if res == nil or not res.ok then
        stop()
        start()
    end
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
    reload_or_restart()
    return { anchor = id }
end

function M.choose_margin(_ctx)
    if not rex.ui then return {} end
    local text = rex.ui.input{
        title = "Offset from the pane edge (points)", placeholder = "24",
        value = tostring(M.options.margin), confirm = "Set",
    }
    if text == nil then return { cancelled = true } end
    if not valid_margin(text) then fail("type a number of points, such as 24") end
    M.options.margin = tonumber(text)
    save()
    reload_or_restart()
    return { margin = M.options.margin }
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
        add("restart", "Restart", "refresh", "restart daemon process")
    else
        add("enable", "Enable", "play", "pointer follows focus")
    end
    add("anchor", "Position: " .. (ANCHORS[M.options.anchor] or M.options.anchor), "cursor")
    add("margin", "Offset: " .. tostring(M.options.margin) .. " pt", "arrow")

    local id = rex.ui.pick{
        title = "Mouse follow focus · " .. (is_running and "running" or "stopped"),
        placeholder = "Mouse follow focus", confirm = "Run", items = items,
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
    -- A reload must not keep values from the previous load.
    M.options = {}
    for k, v in pairs(DEFAULTS) do M.options[k] = v end

    state_dir = ctx and ctx.data_dir or nil
    state_dir_ready = false
    pid_path = (state_dir or "/tmp") .. "/daemon.pid"
    state_path = state_dir and (state_dir .. "/state.json") or nil
    log_path = state_dir and (state_dir .. "/daemon.log") or nil

    load()

    opts = opts or {}
    for k, v in pairs(opts) do
        if DEFAULTS[k] == nil then
            warn("ignoring unknown option " .. tostring(k))
        else
            M.options[k] = v
        end
    end
    if not valid_anchor(M.options.anchor) then
        warn("bad anchor " .. tostring(M.options.anchor) .. "; using right")
        M.options.anchor = DEFAULTS.anchor
    end
    if not valid_margin(M.options.margin) then
        warn("bad margin " .. tostring(M.options.margin) .. "; using 24")
        M.options.margin = DEFAULTS.margin
    end
    M.options.margin = tonumber(M.options.margin)
    if type(M.options.keys) ~= "table" then M.options.keys = {} end
    for short in pairs(M.options.keys) do
        if not VALID_KEYS[short] then warn("ignoring unknown key binding " .. tostring(short)) end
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
    for short, key in pairs(M.options.keys) do
        if VALID_KEYS[short] then rex.bind(key, "mff_" .. short) end
    end
    return M
end

return M
