--!nonstrict

local M = {}

M.PLUGIN_ID = "local/apdatifier-pro-limine"
M.PANEL_ID = "local/apdatifier-pro-limine:panel"
M.AUDIT_STATE_KEY = "arch_audit_state"
M.AUDIT_REQUEST_KEY = "arch_audit_request"
M.ARCH_ICON_PATH = "assets/arch-emblem.png"
M.ARCH_GLYPH = "arch_emblem"

M.RECOMMENDED_FEEDS = {
    { name = "Arch Linux News", url = "https://archlinux.org/feeds/news/" },
    { name = "CachyOS Blog", url = "https://cachyos.org/rss.xml" },
    { name = "Hyprland Releases", url = "https://github.com/hyprwm/Hyprland/releases.atom" },
    { name = "Noctalia Releases", url = "https://github.com/noctalia-dev/noctalia-shell/releases.atom" },
}

function M.trim(s)
    if type(s) ~= "string" then
        return ""
    end
    local len = #s
    if len == 0 then
        return ""
    end
    local i = 1
    while i <= len do
        local b = string.byte(s, i)
        if b ~= 32 and b ~= 9 and b ~= 10 and b ~= 13 and b ~= 11 and b ~= 12 then
            break
        end
        i += 1
    end
    if i > len then
        return ""
    end
    local j = len
    while j >= i do
        local b = string.byte(s, j)
        if b ~= 32 and b ~= 9 and b ~= 10 and b ~= 13 and b ~= 11 and b ~= 12 then
            break
        end
        j -= 1
    end
    if i == 1 and j == len then
        return s
    end
    return string.sub(s, i, j)
end

function M.splitLines(str)
    local out = {}
    if type(str) ~= "string" or str == "" then
        return out
    end
    for line in string.gmatch(str, "[^\r\n]+") do
        table.insert(out, line)
    end
    return out
end

function M.getBool(key, default)
    local v = noctalia.getConfig(key)
    if v == nil then
        return default
    end
    if type(v) == "boolean" then
        return v
    end
    if type(v) == "string" then
        return v == "true" or v == "1"
    end
    return default
end

function M.getInt(key, default, minVal, maxVal)
    local v = tonumber(noctalia.getConfig(key))
    if not v then
        v = default
    end
    v = math.floor(v)
    if minVal and v < minVal then
        v = minVal
    end
    if maxVal and v > maxVal then
        v = maxVal
    end
    return v
end

function M.getString(key, default)
    local v = noctalia.getConfig(key)
    if type(v) == "string" and v ~= "" then
        return v
    end
    return default
end

function M.getStringAllowEmpty(key, default)
    local v = noctalia.getConfig(key)
    if type(v) == "string" then
        return v
    end
    return default
end

function M.getFeeds()
    local raw = noctalia.getConfig("feeds")
    local feeds = {}
    local seen = {}
    local function addUrl(u)
        u = M.trim(u)
        if u ~= "" and string.match(u, "^https?://%S+$") and not seen[u] then
            seen[u] = true
            table.insert(feeds, u)
        end
    end
    if type(raw) == "table" then
        for _, item in ipairs(raw) do
            addUrl(tostring(item or ""))
        end
    elseif type(raw) == "string" then
        for token in string.gmatch(raw, "[^|\n]+") do
            addUrl(token)
        end
    end
    return feeds
end

function M.buildDynamicMirrorUrl()
    local countriesStr = M.getString("mirror_countries", "US")
    local params = { "protocol=https", "ip_version=4", "use_mirror_status=on" }
    for code in string.gmatch(countriesStr, "[A-Za-z]+") do
        table.insert(params, "country=" .. string.upper(code))
    end
    return "https://archlinux.org/mirrorlist/?" .. table.concat(params, "&")
end

-- Convert simple regex (including alternation (a|b) and optional groups (a|b)?) to Lua patterns
local function regexAtomToLua(expr)
    -- Escape Lua magic characters that aren't regex operators
    local out = {}
    local i = 1
    local len = #expr
    while i <= len do
        local ch = string.sub(expr, i, i)
        if ch == "\\" and i < len then
            local nxt = string.sub(expr, i + 1, i + 1)
            table.insert(out, "%" .. nxt)
            i += 2
        elseif ch == "%" or ch == "-" then
            table.insert(out, "%" .. ch)
            i += 1
        elseif ch == "+" and i == 1 then
            table.insert(out, "%+")
            i += 1
        else
            table.insert(out, ch)
            i += 1
        end
    end
    return table.concat(out)
end

-- Expand simple parenthesized alternations (a|b|c) and optional groups (a|b)?
local function expandRegexVariants(pattern, depth)
    depth = depth or 0
    if depth > 4 then
        return { pattern }
    end
    local s, e, inner, opt = string.find(pattern, "%(([^%(%)]+)%)(%??)")
    if not s then
        return { pattern }
    end
    local prefix = string.sub(pattern, 1, s - 1)
    local suffix = string.sub(pattern, e + 1)
    local branches = {}
    for part in string.gmatch(inner .. "|", "(.-)|") do
        table.insert(branches, part)
    end
    if opt == "?" then
        table.insert(branches, "")
    end
    local results = {}
    for _, b in ipairs(branches) do
        local sub = expandRegexVariants(prefix .. b .. suffix, depth + 1)
        for _, v in ipairs(sub) do
            if #results < 32 then
                table.insert(results, v)
            end
        end
    end
    return results
end

function M.regexMatches(text, pattern)
    if type(text) ~= "string" or type(pattern) ~= "string" or pattern == "" then
        return false
    end
    local variants = expandRegexVariants(pattern, 0)
    for _, v in ipairs(variants) do
        local luaPat = regexAtomToLua(v)
        local ok, matched = pcall(string.find, text, luaPat)
        if ok and matched ~= nil then
            return true
        end
    end
    return false
end

function M.globMatches(text, glob)
    if type(text) ~= "string" or type(glob) ~= "string" or glob == "" then
        return false
    end
    local escaped = string.gsub(glob, "([%(%)%.%%%+%-%[%]%^%$])", "%%%1")
    escaped = string.gsub(escaped, "%*", ".*")
    escaped = string.gsub(escaped, "%?", ".")
    local ok, matched = pcall(string.match, text, "^" .. escaped .. "$")
    return ok and matched ~= nil
end

function M.defaultGlyphForPkg(pkg)
    local re = tostring(pkg.RE or "")
    if re == "flatpak" or (pkg.ID and pkg.ID ~= "") then
        return "apps"
    elseif re == "plugin" or (pkg.CN and pkg.CN ~= "") then
        return "puzzle"
    elseif re == "fwupd" then
        return "cpu"
    elseif re == "aur" or re == "devel" then
        return "box"
    end
    return M.ARCH_GLYPH
end

function M.applyRules(rawList, rules)
    local out = {}
    if type(rawList) ~= "table" then
        return out
    end
    rules = type(rules) == "table" and rules or {}

    for _, orig in ipairs(rawList) do
        if type(orig) == "table" and orig.NM then
            local el = {}
            for k, v in pairs(orig) do
                el[k] = v
            end
            el.IC = M.defaultGlyphForPkg(el)
            el.EX = false
            el.IM = false
            el.IG = false

            for _, rule in ipairs(rules) do
                if type(rule) == "table" and type(rule.value) == "string" and rule.value ~= "" then
                    local matched = false
                    if rule.type == "name" then
                        matched = (el.NM == rule.value)
                    elseif rule.type == "regex" then
                        matched = M.regexMatches(el.NM, rule.value)
                    end
                    if matched then
                        if type(rule.icon) == "string" and rule.icon ~= "" then
                            el.IC = rule.icon
                        end
                        el.EX = rule.excluded == true
                        el.IM = rule.important == true
                        el.IG = rule.ignore == true
                    end
                end
            end

            if not el.EX then
                table.insert(out, el)
            end
        end
    end

    return out
end

function M.buildIgnoreList(rules)
    if type(rules) ~= "table" then
        return ""
    end
    local items = {}
    local seen = {}
    for _, rule in ipairs(rules) do
        if type(rule) == "table" and rule.type == "name" and rule.ignore == true and type(rule.value) == "string" and rule.value ~= "" then
            if not seen[rule.value] then
                seen[rule.value] = true
                table.insert(items, rule.value)
            end
        end
    end
    return table.concat(items, ",")
end

function M.sortUpdates(list, byRepo)
    if type(list) ~= "table" then
        return {}
    end
    local copy = {}
    for i, item in ipairs(list) do
        copy[i] = item
    end

    table.sort(copy, function(a, b)
        local nmA = string.lower(tostring(a.NM or ""))
        local nmB = string.lower(tostring(b.NM or ""))
        if not byRepo then
            return nmA < nmB
        end

        local imA = a.IM == true
        local imB = b.IM == true
        if imA ~= imB then
            return imA
        end

        local reA = string.lower(tostring(a.RE or ""))
        local reB = string.lower(tostring(b.RE or ""))

        local develA = string.find(reA, "devel", 1, true) ~= nil
        local develB = string.find(reB, "devel", 1, true) ~= nil
        if develA ~= develB then
            return develA
        end

        local aurA = string.find(reA, "aur", 1, true) ~= nil
        local aurB = string.find(reB, "aur", 1, true) ~= nil
        if aurA ~= aurB then
            return aurA
        end

        if reA ~= reB then
            return reA < reB
        end
        return nmA < nmB
    end)

    return copy
end

function M.splitVersionDiff(oldVer, newVer)
    oldVer = tostring(oldVer or "")
    newVer = tostring(newVer or "")
    if oldVer == "" or newVer == "" or oldVer == newVer then
        return oldVer, "", newVer
    end
    local i = 1
    local maxLen = math.min(#oldVer, #newVer)
    while i <= maxLen and string.sub(oldVer, i, i) == string.sub(newVer, i, i) do
        i += 1
    end
    local prefix = string.sub(oldVer, 1, i - 1)
    local oldDiff = string.sub(oldVer, i)
    local newDiff = string.sub(newVer, i)
    return prefix, oldDiff, newDiff
end

function M.formatDelta(seconds)
    local diff = math.max(0, math.floor(tonumber(seconds) or 0))
    local days = math.floor(diff / 86400)
    local hours = math.floor((diff % 86400) / 3600)
    local minutes = math.floor((diff % 3600) / 60)
    local secs = diff % 60

    local parts = {}
    if days > 0 then
        table.insert(parts, string.format("%d %s", days, days == 1 and "day" or "days"))
    end
    if hours > 0 then
        table.insert(parts, string.format("%d %s", hours, hours == 1 and "hour" or "hours"))
    end
    if minutes > 0 then
        table.insert(parts, string.format("%d %s", minutes, minutes == 1 and "minute" or "minutes"))
    end
    if #parts == 0 then
        if secs > 0 then
            return "less than a minute"
        end
        return "just now"
    end
    if #parts > 2 then
        return parts[1] .. " " .. parts[2]
    end
    return table.concat(parts, " ")
end

function M.computeNextCheckEpoch(lastCheck, startTime, checkMode)
    local now = os.time()
    if checkMode == "manual" then
        return nil
    elseif checkMode == "interval" then
        local intervalSec = M.getInt("interval_minutes", 120, 15, 43200) * 60
        local base = (lastCheck and lastCheck > 0) and lastCheck or (startTime or now)
        return base + intervalSec
    elseif checkMode == "daily" then
        local h = M.getInt("daily_hour", 20, 0, 23)
        local m = M.getInt("daily_minute", 30, 0, 59)
        local t = os.date("*t", now)
        t.hour = h
        t.min = m
        t.sec = 0
        local target = os.time(t)
        if target <= now then
            target = target + 86400
        end
        return target
    elseif checkMode == "weekly" then
        local targetDay = tonumber(M.getString("weekly_day", "0")) or 0 -- 0=Sunday..6=Saturday
        local h = M.getInt("weekly_hour", 20, 0, 23)
        local m = M.getInt("weekly_minute", 30, 0, 59)
        local t = os.date("*t", now)
        local currentDay = (t.wday or 1) - 1 -- Lua wday: 1=Sun..7=Sat -> 0..6
        local daysAhead = (targetDay - currentDay + 7) % 7
        t.day = t.day + daysAhead
        t.hour = h
        t.min = m
        t.sec = 0
        local target = os.time(t)
        if target <= now then
            target = target + (7 * 86400)
        end
        return target
    end
    return nil
end

function M.countBySource(list)
    local counts = {
        arch = 0,
        aur = 0,
        flatpak = 0,
        plugin = 0,
        fwupd = 0,
        dnf = 0,
    }
    if type(list) ~= "table" then
        return counts
    end
    for _, pkg in ipairs(list) do
        local re = tostring(pkg.RE or "")
        if pkg.PV == "dnf" then
            counts.dnf += 1
        elseif re == "flatpak" or (pkg.ID and pkg.ID ~= "") then
            counts.flatpak += 1
        elseif re == "plugin" or (pkg.CN and pkg.CN ~= "") then
            counts.plugin += 1
        elseif re == "fwupd" then
            counts.fwupd += 1
        elseif re == "aur" or re == "devel" then
            counts.aur += 1
        else
            counts.arch += 1
        end
    end
    return counts
end

function M.countUnreadNews(newsList)
    local count = 0
    if type(newsList) ~= "table" then
        return 0
    end
    for _, item in ipairs(newsList) do
        if type(item) == "table" and item.removed ~= true then
            count += 1
        end
    end
    return count
end

function M.openUrl(url)
    if type(url) == "string" and url ~= "" then
        noctalia.runAsync({ "xdg-open", url })
    end
end

function M.openPluginSettings()
    noctalia.runAsync({ "noctalia", "msg", "settings-open-plugin", M.PLUGIN_ID })
end

function M.requestAction(cmd, payload)
    local prev = noctalia.state.get("action_req")
    local nonce = (type(prev) == "table" and tonumber(prev.nonce) or 0) + 1
    noctalia.state.set("action_req", {
        nonce = nonce,
        cmd = cmd,
        payload = payload,
    })
end

function M.requestAuditCheck()
    local prev = noctalia.state.get(M.AUDIT_REQUEST_KEY)
    local nonce = (type(prev) == "table" and tonumber(prev.nonce) or 0) + 1
    noctalia.state.set(M.AUDIT_REQUEST_KEY, {
        nonce = nonce,
        action = "check",
    })
end

function M.dispatchNamedAction(actionName)
    if not actionName or actionName == "" or actionName == "none" then
        return
    end
    if actionName == "checkUpdates" then
        M.requestAction("checkUpdates")
    elseif actionName == "upgradeSystem" then
        M.requestAction("upgradeSystem")
    elseif actionName == "management" then
        M.requestAction("management")
    elseif actionName == "switchScheduler" then
        M.requestAction("switchScheduler")
    end
end

return M
