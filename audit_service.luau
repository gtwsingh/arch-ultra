--!nonstrict
-- Arch Audit background service for Apdatifier Pro.
-- Runs `arch-audit --json`, enriches advisories with installed versions from
-- pacman, caches the last good snapshot in pluginDataDir, notifies on new
-- advisories at or above the configured severity threshold, and publishes
-- state to "arch_audit_state" for the panel's Audit tab.

local audit = require("./lib/audit.luau")
local core = require("./lib/core.luau")

local STATE_KEY = core.AUDIT_STATE_KEY
local REQUEST_KEY = core.AUDIT_REQUEST_KEY

local SNAPSHOT_FILE = "audit_snapshot.json"
local SNAPSHOT_VERSION = 1

local CHECK_TIMEOUT_MS = 60000
local PACMAN_TIMEOUT_MS = 15000
local RETRY_SECONDS = 15 * 60
local BINARY_RECHECK_SECONDS = 10 * 60
local STARTUP_DELAY_SECONDS = 10
local DUE_TICKS = 2
local MAX_QUERY_PACKAGES = 250
local MAX_ERROR_CHARS = 180
local DEFAULT_HOURS = 6

local phase = "idle"
local items = {}
local counts = audit.severity_counts()
local total = 0
local checked_at_ms = nil
local new_count = 0
local ignored_count = 0
local binary_missing = false
local err_msg = nil
local checking = false

local cached_raw = nil
local cached_installed = {}

local initialized = false
local seen = {}

local loaded_at = os.time()
local binary_recheck_at = loaded_at + BINARY_RECHECK_SECONDS
local retry_after = nil
local due_ticks = 0
local last_request_nonce = 0

local function tr(key, subst)
    return noctalia.tr(key, subst)
end

local function cfg(key)
    return noctalia.getConfig(key)
end

local function is_enabled()
    local v = cfg("audit_enabled")
    if v == nil then
        return true
    end
    return v == true
end

local function trim(value)
    return noctalia.string.trim(tostring(value or ""))
end

local function snapshot_path()
    local dir = noctalia.pluginDataDir()
    if dir == nil then
        return nil
    end
    return dir .. "/" .. SNAPSHOT_FILE
end

local function scriptPath(name)
    return noctalia.pluginDir() .. "/scripts/" .. name
end

local function publish()
    local pkgset = {}
    for i = 1, #items do
        local pkgs = items[i].packages
        if type(pkgs) == "table" then
            for j = 1, #pkgs do
                local nm = pkgs[j]
                if type(nm) == "string" and nm ~= "" then
                    pkgset[nm] = true
                end
            end
        end
    end
    local pkgcount = 0
    for _ in pairs(pkgset) do
        pkgcount = pkgcount + 1
    end
    noctalia.state.set(STATE_KEY, {
        enabled = is_enabled(),
        phase = phase,
        total = is_enabled() and total or 0,
        packageCount = is_enabled() and pkgcount or 0,
        counts = is_enabled() and counts or audit.severity_counts(),
        items = is_enabled() and items or {},
        severity = is_enabled() and audit.max_severity(counts) or nil,
        checkedAtMs = checked_at_ms,
        newCount = new_count,
        ignoredCount = ignored_count,
        binaryMissing = binary_missing,
        err = err_msg,
    })
end

local function resolve_phase()
    if not is_enabled() then
        phase = "disabled"
    elseif checking then
        phase = "checking"
    elseif binary_missing and total == 0 then
        phase = "missing"
    elseif err_msg ~= nil and total == 0 then
        phase = "error"
    elseif total > 0 then
        phase = "ready"
    elseif checked_at_ms ~= nil then
        phase = "clean"
    else
        phase = "idle"
    end
end

local function rebuild(publish_state)
    local normalized = audit.normalize(cached_raw or {}, cached_installed or {})
    local ignored = audit.ignore_set(cfg("audit_ignore_packages"))
    local filtered = audit.apply_ignore(normalized.items, ignored)

    items = filtered.items
    counts = filtered.counts
    total = filtered.total
    ignored_count = filtered.dropped

    resolve_phase()
    if publish_state ~= false then
        publish()
    end
end

local function save_snapshot()
    local path = snapshot_path()
    if path == nil then
        return
    end

    local encoded = noctalia.json.encode({
        version = SNAPSHOT_VERSION,
        checkedAtMs = checked_at_ms,
        raw = cached_raw,
        installed = cached_installed,
        seen = seen,
        initialized = initialized,
    })
    if encoded == nil then
        return
    end

    noctalia.writeFile(path, encoded)
end

local function load_snapshot()
    local path = snapshot_path()
    if path == nil then
        return
    end

    local raw = noctalia.readFile(path)
    if raw == nil or raw == "" then
        return
    end

    local ok, data = pcall(noctalia.json.decode, raw)
    if not ok or type(data) ~= "table" or data.version ~= SNAPSHOT_VERSION then
        return
    end
    if type(data.raw) ~= "table" or type(data.installed) ~= "table" then
        return
    end

    cached_raw = data.raw
    cached_installed = data.installed
    checked_at_ms = tonumber(data.checkedAtMs)
    initialized = data.initialized == true

    seen = {}
    if type(data.seen) == "table" then
        for id, value in pairs(data.seen) do
            if type(id) == "string" and value == true then
                seen[id] = true
            end
        end
    end

    rebuild(false)
end

local function fail(message)
    checking = false
    err_msg = message
    retry_after = os.time() + RETRY_SECONDS
    resolve_phase()
    publish()
    noctalia.log("apdatifier-pro audit: " .. message)
end

local function notify_new_advisories(fresh)
    if #fresh == 0 or cfg("audit_notify_new") == false then
        return
    end

    local threshold = audit.rank(cfg("audit_notify_min_severity") or "high")
    local notifiable = {}
    for _, item in ipairs(fresh) do
        if audit.rank(item.severity) >= threshold then
            table.insert(notifiable, item)
        end
    end
    if #notifiable == 0 then
        return
    end

    local packages = {}
    local package_seen = {}
    for _, item in ipairs(notifiable) do
        for _, name in ipairs(item.packages) do
            if not package_seen[name] then
                package_seen[name] = true
                table.insert(packages, name)
            end
        end
    end
    table.sort(packages)

    local shown = {}
    for index = 1, math.min(#packages, 3) do
        shown[index] = packages[index]
    end
    local packages_text = tr("audit.notify.some_packages")
    if #shown > 0 then
        packages_text = table.concat(shown, ", ")
        if #packages > #shown then
            packages_text = packages_text .. " +" .. (#packages - #shown)
        end
    end

    noctalia.notify(
        tr("audit.notify.title"),
        noctalia.trp("audit.notify.body", #notifiable, { packages = packages_text })
    )
end

local function complete_check(raw, installed)
    local normalized = audit.normalize(raw, installed)
    local fresh = {}
    if initialized then
        fresh = audit.new_items(normalized.items, seen)
    end

    seen = audit.ids(normalized.items)
    initialized = true
    cached_raw = raw
    cached_installed = installed
    checked_at_ms = os.time() * 1000
    binary_missing = false
    checking = false
    err_msg = nil
    retry_after = nil
    new_count = #fresh

    rebuild(false)
    notify_new_advisories(fresh)
    save_snapshot()
    publish()
end

local function load_installed(names, on_done)
    if #names == 0 then
        on_done({})
        return
    end

    local argv = { "pacman", "-Q" }
    for index = 1, math.min(#names, MAX_QUERY_PACKAGES) do
        argv[#argv + 1] = names[index]
    end

    local started = noctalia.runAsync(argv, function(result)
        local installed = {}
        if type(result) == "table" and not result.timedOut then
            installed = audit.parse_installed(result.stdout)
        end
        on_done(installed)
    end, PACMAN_TIMEOUT_MS)

    if not started then
        on_done({})
    end
end

local function finish_check(result)
    if type(result) ~= "table" then
        fail(tr("audit.service.error.launch"))
        return
    end

    if result.timedOut then
        fail(tr("audit.service.error.timeout"))
        return
    end

    if result.exitCode ~= 0 then
        local detail = trim(result.stderr)
        if detail == "" then
            detail = trim(result.stdout)
        end
        if #detail > MAX_ERROR_CHARS then
            detail = detail:sub(1, MAX_ERROR_CHARS - 3) .. "..."
        end
        if detail == "" then
            fail(tr("audit.service.error.exit", { detail = tr("audit.service.error.no_detail") }))
        else
            fail(tr("audit.service.error.exit", { detail = detail }))
        end
        return
    end

    local ok, raw = pcall(noctalia.json.decode, tostring(result.stdout or ""))
    if not ok or type(raw) ~= "table" then
        fail(tr("audit.service.error.json"))
        return
    end

    local wanted = {}
    local wanted_seen = {}
    for _, entry in ipairs(raw) do
        if type(entry) == "table" and type(entry.packages) == "table" then
            for _, name in ipairs(entry.packages) do
                if type(name) == "string" and name ~= "" and not wanted_seen[name] then
                    wanted_seen[name] = true
                    table.insert(wanted, name)
                end
            end
        end
    end

    load_installed(wanted, function(installed)
        complete_check(raw, installed)
    end)
end

local function run_audit_command()
    local started = noctalia.runAsync({ "arch-audit", "--json" }, function(result)
        finish_check(result)
    end, CHECK_TIMEOUT_MS)

    if not started then
        checking = false
        err_msg = tr("audit.service.error.launch")
        retry_after = os.time() + RETRY_SECONDS
        resolve_phase()
        publish()
    end
end

local function start_check(manual)
    if not is_enabled() or checking then
        return
    end

    new_count = 0
    err_msg = nil
    retry_after = nil
    checking = true
    binary_missing = not noctalia.commandExists("arch-audit")
    resolve_phase()
    publish()

    if binary_missing then
        checking = false
        err_msg = tr("audit.service.error.missing")
        binary_recheck_at = os.time() + BINARY_RECHECK_SECONDS
        resolve_phase()
        publish()
        return
    end

    if not manual then
        -- Avoid spurious offline errors right after waking from sleep
        noctalia.runAsync({ scriptPath("utils"), "checkConn" }, function(res)
            if not checking then
                return
            end
            local isOnline = true
            if res and res.exitCode == 0 and type(res.stdout) == "string" then
                local ok, net = pcall(noctalia.json.decode, core.trim(res.stdout))
                if ok and type(net) == "table" then
                    isOnline = net.online == true
                end
            end
            if not isOnline then
                checking = false
                retry_after = os.time() + 60
                resolve_phase()
                publish()
                return
            end
            run_audit_command()
        end, 10000)
    else
        run_audit_command()
    end
end

function update()
    if not is_enabled() or checking then
        return
    end

    local now = os.time()

    if binary_missing then
        if now >= binary_recheck_at then
            binary_recheck_at = now + BINARY_RECHECK_SECONDS
            if noctalia.commandExists("arch-audit") then
                binary_missing = false
                err_msg = nil
                resolve_phase()
                publish()
                start_check(false)
            end
        end
        return
    end

    if retry_after ~= nil and now < retry_after then
        return
    end

    local hours = tonumber(cfg("audit_check_hours")) or DEFAULT_HOURS
    if hours <= 0 then
        return
    end

    local due
    if checked_at_ms ~= nil then
        due = math.floor(checked_at_ms / 1000) + hours * 3600
    else
        due = loaded_at + STARTUP_DELAY_SECONDS
    end

    if now >= due then
        due_ticks = due_ticks + 1
        if due_ticks >= DUE_TICKS then
            due_ticks = 0
            start_check(false)
        end
    else
        due_ticks = 0
    end
end

function onConfigChanged()
    rebuild(true)
end

function onResume()
    -- Delay automatic audit checks briefly after wake so Wi-Fi/DNS can settle
    retry_after = os.time() + 20
end

function onIpc(event)
    local action = tostring(event or "")
    if action == "check" or action == "refresh" then
        start_check(true)
    end
end

noctalia.state.watch(REQUEST_KEY, function(value)
    if type(value) ~= "table" then
        return
    end
    local nonce = tonumber(value.nonce) or 0
    if nonce <= last_request_nonce then
        return
    end
    last_request_nonce = nonce
    if value.action == "check" then
        start_check(true)
    end
end)

load_snapshot()

if not noctalia.commandExists("arch-audit") then
    binary_missing = true
    if err_msg == nil then
        err_msg = tr("audit.service.error.missing")
    end
end

resolve_phase()
publish()

noctalia.setUpdateInterval(5000)
