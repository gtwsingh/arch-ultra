--!nonstrict

local core = require("./lib/core.luau")

local CONFIG_DIR = "~/.config/apdatifier-pro-limine"
local CACHE_DIR = "~/.cache/apdatifier-pro-limine"
local CONFIG_FILE = CONFIG_DIR .. "/config.conf"
local RULES_FILE = CONFIG_DIR .. "/rules.json"
local CACHE_FILE = CACHE_DIR .. "/updates.json"
local NEWS_FILE = CACHE_DIR .. "/news.json"
local TIMESTAMP_FILE = CACHE_DIR .. "/lastCheck"

local TIMEOUT_FAST_MS = 10000
local TIMEOUT_LOCAL_MS = 30000
local TIMEOUT_NETWORK_MS = 60000
local TIMEOUT_SYNC_MS = 90000

local startTime = os.time()
local initialized = false
local busy = false
local upgrading = false
local upgradePollInFlight = false
local upgradeLaunchGraceUntil = 0
local pendingResumeCheck = false
local resumeEarliestAt = 0
local resumeDeadlineAt = 0
local resumeProbeInFlight = false
local paused = false
local online = true
local metered = false
local lastCheck = 0
local scheduledCheck = 0
local runToken = 0
local lastHandledNonce = 0
local lastTickAt = os.time()

local rawCache = {}
local visibleList = {}
local newsList = {}
local rulesList = {}
local errorsList = {}
local statusMsg = ""
local statusIcon = core.ARCH_GLYPH
local capabilities = {
    pacman = true,
    paru = false,
    yay = false,
    pikaur = false,
    flatpak = false,
    fwupdmgr = false,
    jq = false,
    xmllint = false,
    tmux = false,
    dnf5 = false,
    fzf = false,
    ["cachyos-rate-mirrors"] = false,
    ["notify-send"] = false,
    terminals = {},
}

local function scriptPath(name)
    return noctalia.pluginDir() .. "/scripts/" .. name
end

local function resolvedDbPath()
    local custom = core.trim(core.getStringAllowEmpty("db_path", ""))
    if custom ~= "" and not string.find(custom, " ", 1, true) then
        return custom
    end
    return "/tmp/checkup-db-apdatifier-pro-limine"
end

local function resolvedWrapper()
    local w = core.getString("wrapper", "auto")
    if w ~= "auto" and w ~= "" then
        return w
    end
    if capabilities.paru then
        return "paru"
    elseif capabilities.yay then
        return "yay"
    elseif capabilities.pikaur then
        return "pikaur"
    end
    return ""
end

local function escapeBashDoubleQuoted(val)
    local s = tostring(val or "")
    s = string.gsub(s, "\\", "\\\\")
    s = string.gsub(s, '"', '\\"')
    s = string.gsub(s, "%$", "\\$")
    s = string.gsub(s, "`", "\\`")
    return s
end

local function writeBashConfig()
    local lines = {
        string.format('arch="%s"', tostring(core.getBool("arch", true))),
        string.format('aur="%s"', tostring(core.getBool("aur", true))),
        string.format('flatpak="%s"', tostring(core.getBool("flatpak", true))),
        string.format('plugins="%s"', tostring(core.getBool("plugins", true))),
        string.format('fwupd="%s"', tostring(core.getBool("fwupd", false))),
        string.format('dnf="%s"', tostring(core.getBool("dnf", false))),
        string.format('feedsFetchCount="%d"', core.getInt("feeds_fetch_count", 3, 1, 10)),
        string.format('wrapper="%s"', escapeBashDoubleQuoted(resolvedWrapper())),
        string.format('archFlags="%s"', escapeBashDoubleQuoted(core.getStringAllowEmpty("arch_flags", ""))),
        string.format('sudoBin="%s"', escapeBashDoubleQuoted(core.getString("sudo_bin", "sudo"))),
        string.format('rebootSystem="%s"', tostring(core.getBool("reboot_system", true))),
        string.format('idleInhibit="%s"', tostring(core.getBool("idle_inhibit", true))),
        string.format('tmuxSession="%s"', tostring(core.getBool("tmux_session", false))),
        string.format('termFont="%s"', tostring(core.getBool("term_font", true))),
        string.format('preExec="%s"', escapeBashDoubleQuoted(core.getStringAllowEmpty("pre_exec", ""))),
        string.format('postExec="%s"', escapeBashDoubleQuoted(core.getStringAllowEmpty("post_exec", ""))),
        string.format('mirrors="%s"', escapeBashDoubleQuoted(core.getString("mirrors", "false"))),
        string.format('mirrorBackend="%s"', escapeBashDoubleQuoted(core.getString("mirror_backend", "cachyos"))),
        string.format('mirrorsAge="%d"', core.getInt("mirrors_age", 7, 1, 365)),
        string.format('mirrorCount="%d"', core.getInt("mirror_count", 5, 0, 20)),
        string.format('mirrorProgress="%s"', tostring(core.getBool("mirror_progress", true))),
        string.format('dynamicUrl="%s"', escapeBashDoubleQuoted(core.buildDynamicMirrorUrl())),
        string.format('flatpakRemoveUnused="%s"', tostring(core.getBool("flatpak_remove_unused", false))),
        string.format(
            'flatpakFlags="%s"',
            escapeBashDoubleQuoted((function()
                local ff = core.getStringAllowEmpty("flatpak_flags", "normal")
                return ff == "normal" and "" or ff
            end)())
        ),
        string.format('mngHideFlatpak="%s"', tostring(core.getBool("mng_hide_flatpak", false))),
        string.format('mngHideHeaders="%s"', tostring(core.getBool("mng_hide_headers", false))),
        string.format('mngHideHelp="%s"', tostring(core.getBool("mng_hide_help", false))),
        string.format('mngHideNums="%s"', tostring(core.getBool("mng_hide_nums", false))),
        string.format('fzfOptions="%s"', escapeBashDoubleQuoted(core.getStringAllowEmpty("fzf_options", ""))),
        string.format('terminal="%s"', escapeBashDoubleQuoted(core.getString("terminal", "auto"))),
        string.format('terminalCommand="%s"', escapeBashDoubleQuoted(core.getStringAllowEmpty("terminal_command", ""))),
        string.format('dbPath="%s"', escapeBashDoubleQuoted(resolvedDbPath())),
    }
    noctalia.writeFile(CONFIG_FILE, table.concat(lines, "\n") .. "\n")
end

local function persistJson(path, tbl)
    local ok, encoded = pcall(noctalia.json.encode, tbl)
    if ok and type(encoded) == "string" then
        noctalia.writeFile(path, encoded)
    end
end

local function loadJsonFile(path)
    local content = noctalia.readFile(path)
    if type(content) ~= "string" or core.trim(content) == "" then
        return nil
    end
    local ok, decoded = pcall(noctalia.json.decode, content)
    if ok and type(decoded) == "table" then
        return decoded
    end
    return nil
end

local function sendDesktopNotify(kind, title, body)
    local persistent = core.getBool("notify_persistent", false)
    local withSound = core.getBool("notify_sound", false)

    if withSound then
        noctalia.runAsync({
            "sh",
            "-c",
            "command -v canberra-gtk-play >/dev/null && canberra-gtk-play -i message-new-instant >/dev/null 2>&1 || true",
        })
    end

    if persistent and capabilities["notify-send"] then
        local icon = kind == "error" and "dialog-error" or (kind == "news" and "news-feed" or "system-software-update")
        noctalia.runAsync({
            "notify-send",
            "-a",
            "Apdatifier Pro",
            "-u",
            "critical",
            "-i",
            icon,
            title,
            body,
        })
        return
    end

    if kind == "error" then
        noctalia.notifyError(title, body)
    else
        noctalia.notify(title, body)
    end
end

local function setIdleStatus()
    statusIcon = core.ARCH_GLYPH
    if #visibleList > 0 then
        statusMsg = string.format("%d %s pending", #visibleList, #visibleList == 1 and "update" or "updates")
    else
        statusMsg = "System updated"
    end
end

local function publishState()
    local checkMode = core.getString("check_mode", "interval")
    local nextCheck = (not paused and checkMode ~= "manual")
            and core.computeNextCheckEpoch(lastCheck, startTime, checkMode)
        or nil

    noctalia.state.set("snapshot", {
        updates = visibleList,
        count = #visibleList,
        rawCount = #rawCache,
        news = newsList,
        unreadNews = core.countUnreadNews(newsList),
        rules = rulesList,
        errors = errorsList,
        busy = busy,
        upgrading = upgrading,
        paused = paused and (checkMode ~= "manual"),
        online = online,
        metered = metered,
        lastCheck = lastCheck,
        nextCheck = nextCheck,
        statusMsg = statusMsg,
        statusIcon = statusIcon,
        capabilities = capabilities,
        wrapper = resolvedWrapper(),
    })
end

local function rebuildVisibleList()
    local filtered = core.applyRules(rawCache, rulesList)
    local byRepo = core.getBool("sorting", true)
    visibleList = core.sortUpdates(filtered, byRepo)
    if not busy and not upgrading then
        setIdleStatus()
    end
    publishState()
end

local function sortNewsInPlace()
    table.sort(newsList, function(a, b)
        local remA = a.removed == true
        local remB = b.removed == true
        if remA ~= remB then
            return not remA
        end
        return (tonumber(a.timestamp) or 0) > (tonumber(b.timestamp) or 0)
    end)
end

local function addError(source, code, message)
    local msg = core.trim(tostring(message or ""))
    if msg == "" then
        msg = "Exited with code " .. tostring(code)
    end
    if source == "aur" then
        msg = string.gsub(msg, "(https?://[^%s%)%?]+)%?[^%s%)]+", "%1?...")
    end
    local errCode = tonumber(code) or 1
    table.insert(errorsList, {
        type = source,
        code = errCode,
        message = msg,
    })
    noctalia.log(string.format("apdatifier-pro [%s] (exit %d): %s", tostring(source or "error"), errCode, msg))
end

local function resErrorMessage(res, fallback)
    if type(res) == "table" and res.timedOut then
        return "Timed out waiting for response"
    end
    if type(res) == "table" then
        local err = core.trim(tostring(res.stderr or ""))
        if err ~= "" then
            return err
        end
        local out = core.trim(tostring(res.stdout or ""))
        if out ~= "" then
            return out
        end
    end
    return fallback
end

local function runInTerminal(task, extraArgs)
    writeBashConfig()
    local termSel = core.getString("terminal", "auto")
    local termCmd = core.trim(core.getStringAllowEmpty("terminal_command", ""))
    if termSel == "custom" and termCmd == "" then
        addError("terminal", 1, "Set a custom terminal command in plugin settings.")
        sendDesktopNotify("error", "Apdatifier Pro Error", "Set a custom terminal command in plugin settings.")
        publishState()
        return false
    end

    local argv = { scriptPath("terminal"), termSel }
    if termSel == "custom" then
        table.insert(argv, termCmd)
    end
    table.insert(argv, task)
    if type(extraArgs) == "table" then
        for _, a in ipairs(extraArgs) do
            table.insert(argv, tostring(a))
        end
    end

    noctalia.runAsync(argv, function(res)
        if res and (res.timedOut or res.exitCode ~= 0) then
            local msg = resErrorMessage(res, "Could not open terminal emulator.")
            addError("terminal", res.exitCode, msg)
            if core.getBool("notify_errors", true) then
                sendDesktopNotify("error", "Apdatifier Pro Terminal Error", core.trim(msg))
            end
            publishState()
        end
    end, TIMEOUT_FAST_MS)

    if task == "upgrade" then
        upgrading = true
        upgradePollInFlight = false
        busy = true
        upgradeLaunchGraceUntil = os.time() + 6
        statusIcon = "terminal-2"
        statusMsg = "Upgrade in progress..."
        noctalia.setUpdateInterval(2000)
        publishState()
    end

    return true
end

local function parseArchMetadata(updatesRaw, source, dbPath, token, callback)
    local parsed = {}
    local pkgNames = {}
    local versionsMap = {}

    for _, line in ipairs(updatesRaw) do
        local nm, oldV, newV = string.match(core.trim(line), "^([A-Za-z0-9@%._%+%-]+)%s+(%S+)%s+%->%s+(%S+)")
        if nm and oldV and newV and not versionsMap[nm] then
            versionsMap[nm] = { VO = oldV, VN = newV }
            table.insert(pkgNames, nm)
            table.insert(parsed, nm)
        end
    end

    if #pkgNames == 0 then
        callback({})
        return
    end

    local slCmd = {
        "sh",
        "-c",
        string.format('LC_ALL=C.UTF-8 pacman -Sl --dbpath "%s" 2>/dev/null | awk \'index($0,"[installed:")>0\'', dbPath),
    }

    noctalia.runAsync(slCmd, function(slRes)
        if token ~= runToken then
            return
        end
        local repoMap = {}
        if slRes and type(slRes.stdout) == "string" then
            for _, line in ipairs(core.splitLines(slRes.stdout)) do
                local repo, name = string.match(line, "^(%S+)%s+(%S+)")
                if repo and name and not repoMap[name] then
                    repoMap[name] = repo
                end
            end
        end

        local qiArgv = { "env", "LC_ALL=C.UTF-8", "pacman", "-Qi" }
        for _, nm in ipairs(pkgNames) do
            table.insert(qiArgv, nm)
        end

        noctalia.runAsync(qiArgv, function(qiRes)
            if token ~= runToken then
                return
            end
            if not qiRes or qiRes.timedOut or qiRes.exitCode ~= 0 then
                addError(source, qiRes and qiRes.exitCode or 1, resErrorMessage(qiRes, "pacman -Qi failed"))
                callback({})
                return
            end

            local keyMap = {
                ["Name"] = "NM",
                ["Description"] = "DE",
                ["URL"] = "LN",
                ["Groups"] = "GR",
                ["Provides"] = "PR",
                ["Depends On"] = "DP",
                ["Required By"] = "RQ",
                ["Optional For"] = "OF",
                ["Conflicts With"] = "CF",
                ["Replaces"] = "RP",
                ["Installed Size"] = "IS",
                ["Install Date"] = "DT",
                ["Install Reason"] = "RN",
            }

            local blocks = {}
            local current = {}
            for line in string.gmatch((qiRes.stdout or "") .. "\n", "(.-)\r?\n") do
                if core.trim(line) == "" then
                    if current.NM then
                        table.insert(blocks, current)
                        current = {}
                    end
                else
                    local k, v = string.match(line, "^([A-Za-z ]+)%s+:%s*(.*)$")
                    if k then
                        k = core.trim(k)
                        v = core.trim(v)
                        local mapped = keyMap[k]
                        if mapped and v ~= "None" and v ~= "" then
                            current[mapped] = v
                        end
                    end
                end
            end
            if current.NM then
                table.insert(blocks, current)
            end

            local results = {}
            local seen = {}
            for _, pkg in ipairs(blocks) do
                if pkg.NM and not seen[pkg.NM] then
                    seen[pkg.NM] = true
                    local vers = versionsMap[pkg.NM] or { VO = "", VN = "" }
                    pkg.VO = vers.VO
                    pkg.VN = (vers.VN == "latest-commit") and "latest commit" or vers.VN

                    local isGit = (string.sub(pkg.NM, -4) == "-git") or (pkg.VN == "latest commit")
                    pkg.RE = repoMap[pkg.NM] or (isGit and "devel" or "aur")

                    local rn = tostring(pkg.RN or "")
                    if string.find(rn, "Explicitly", 1, true) then
                        pkg.RN = "explicit"
                    elseif not pkg.RQ and not pkg.OF then
                        pkg.RN = "orphan"
                    else
                        pkg.RN = "dependency"
                    end
                    pkg.OF = nil
                    table.insert(results, pkg)
                end
            end

            callback(results)
        end, TIMEOUT_LOCAL_MS)
    end, TIMEOUT_LOCAL_MS)
end

local function parseFlatpakUpdates(updatesOut, token, callback)
    local trimmed = core.trim(updatesOut or "")
    if trimmed == "" then
        callback({})
        return
    end

    noctalia.runAsync({ "flatpak", "list", "--app", "--columns=application,version,active" }, function(listRes)
        if token ~= runToken then
            return
        end
        if not listRes or listRes.timedOut or listRes.exitCode ~= 0 then
            addError("flatpak", listRes and listRes.exitCode or 1, resErrorMessage(listRes, "flatpak list failed"))
            callback({})
            return
        end

        local installed = {}
        for _, line in ipairs(core.splitLines(listRes.stdout or "")) do
            local fields = {}
            for part in string.gmatch(line .. "\t", "(.-)\t") do
                table.insert(fields, core.trim(part))
            end
            if fields[1] and fields[1] ~= "" then
                installed[fields[1]] = { VO = fields[2] or "", AC = fields[3] or "" }
            end
        end

        local results = {}
        for _, line in ipairs(core.splitLines(trimmed)) do
            local f = {}
            for part in string.gmatch(line .. "\t", "(.-)\t") do
                table.insert(f, core.trim(part))
            end
            local rawName = f[1] or ""
            local desc = f[2] or ""
            local appId = f[3] or ""
            local newVer = f[4] or ""
            local branch = f[5] or ""
            local repo = f[7] or "flatpak"
            local commit = f[9] or ""
            local runtime = f[10] or ""
            local instSize = f[11] or ""
            local dlSize = f[12] or ""
            local cur = installed[appId] or { VO = "", AC = "" }
            if appId ~= "" then
                local normName = string.lower(string.gsub(rawName, " ", "-"))
                table.insert(results, {
                    NM = normName,
                    DE = desc,
                    LN = "https://flathub.org/apps/" .. appId,
                    ID = appId,
                    BR = branch,
                    RE = repo ~= "" and repo or "flatpak",
                    AC = cur.AC,
                    CM = commit,
                    RT = runtime,
                    IS = instSize,
                    DS = dlSize,
                    VO = cur.VO,
                    VN = (cur.VO == newVer or newVer == "") and "latest commit" or newVer,
                    RN = "explicit",
                })
            end
        end

        callback(results)
    end, TIMEOUT_LOCAL_MS)
end

local function finalizeCheck(mergedList, token)
    if token ~= runToken then
        return
    end

    local function finishWithFiltered(finalList)
        if token ~= runToken then
            return
        end
        busy = false
        lastCheck = os.time()
        noctalia.writeFile(TIMESTAMP_FILE, tostring(lastCheck))

        if #errorsList > 0 and core.getBool("notify_errors", true) then
            local parts = {}
            for _, e in ipairs(errorsList) do
                table.insert(parts, string.format("%s: %s (exit %d)", e.type ~= "" and e.type or "apdatifier", e.message, e.code))
            end
            sendDesktopNotify(
                "error",
                string.format("%d %s occurred", #errorsList, #errorsList == 1 and "error" or "errors"),
                table.concat(parts, "\n")
            )
        end

        -- Preserve cached packages for sources that errored
        if #errorsList > 0 and #rawCache > 0 then
            local errTypes = {}
            for _, e in ipairs(errorsList) do
                errTypes[e.type] = true
            end
            local currentNames = {}
            for _, p in ipairs(finalList) do
                currentNames[p.NM] = true
            end
            for _, cached in ipairs(rawCache) do
                if not currentNames[cached.NM] then
                    local keep = false
                    if cached.PV == "dnf" and errTypes["dnf"] then
                        keep = true
                    elseif errTypes["repositories"] and cached.RE and cached.RE ~= "aur" and cached.RE ~= "devel" and cached.RE ~= "flatpak" and cached.RE ~= "fwupd" and cached.RE ~= "plugin" and not cached.ID and not cached.CN then
                        keep = true
                    elseif errTypes["aur"] and (cached.RE == "aur" or cached.RE == "devel") then
                        keep = true
                    elseif errTypes["flatpak"] and cached.ID and cached.ID ~= "" then
                        keep = true
                    elseif errTypes["plugins"] and cached.CN and cached.CN ~= "" then
                        keep = true
                    elseif errTypes["fwupdmgr"] and cached.RE == "fwupd" then
                        keep = true
                    end
                    if keep then
                        table.insert(finalList, cached)
                    end
                end
            end
        end

        -- Compute notifications before overwriting rawCache
        if core.getBool("notify_updates", true) then
            local prevVersions = {}
            for _, el in ipairs(rawCache) do
                prevVersions[el.NM] = el.VN
            end
            local notifyEveryBump = core.getBool("notify_every_bump", true)
            local explicitOnly = core.getBool("notify_explicit_only", false)

            local applied = core.applyRules(finalList, rulesList)
            local fresh = {}
            for _, el in ipairs(applied) do
                local passReason = (not explicitOnly) or (not el.RN) or (el.RN == "explicit")
                local isNew = (prevVersions[el.NM] == nil) or (notifyEveryBump and prevVersions[el.NM] ~= el.VN)
                if passReason and isNew then
                    table.insert(fresh, el)
                end
            end

            if #fresh > 0 then
                local lines = {}
                local limit = math.min(#fresh, 12)
                for i = 1, limit do
                    table.insert(lines, string.format("%s → %s", fresh[i].NM, fresh[i].VN))
                end
                if #fresh > limit then
                    table.insert(lines, string.format("... and %d more", #fresh - limit))
                end
                local title = string.format("+%d new %s", #fresh, #fresh == 1 and "update" or "updates")
                sendDesktopNotify("updates", title, table.concat(lines, "\n"))
            end
        end

        rawCache = finalList
        persistJson(CACHE_FILE, rawCache)
        rebuildVisibleList()
    end

    -- Filter pacman IgnorePkg wildcards
    if capabilities.pacman then
        noctalia.runAsync({ "pacman-conf", "IgnorePkg" }, function(res)
            if token ~= runToken then
                return
            end
            if not res or res.exitCode ~= 0 or core.trim(res.stdout or "") == "" then
                finishWithFiltered(mergedList)
                return
            end
            local patterns = {}
            for tok in string.gmatch(res.stdout, "%S+") do
                local pat = string.match(tok, "^([^<>=]+)")
                if pat and pat ~= "" then
                    table.insert(patterns, pat)
                end
            end
            if #patterns == 0 then
                finishWithFiltered(mergedList)
                return
            end
            local kept = {}
            for _, pkg in ipairs(mergedList) do
                local ignored = false
                for _, pat in ipairs(patterns) do
                    if core.globMatches(pkg.NM, pat) then
                        ignored = true
                        break
                    end
                end
                if not ignored then
                    table.insert(kept, pkg)
                end
            end
            finishWithFiltered(kept)
        end, TIMEOUT_FAST_MS)
    else
        finishWithFiltered(mergedList)
    end
end

local function startCheckUpdates(manual)
    if upgrading then
        return
    end
    if busy then
        return
    end

    pendingResumeCheck = false
    writeBashConfig()
    runToken += 1
    local token = runToken
    errorsList = {}
    busy = true
    statusIcon = "refresh"
    statusMsg = "Checking updates..."
    publishState()

    local archRepos = {}
    local dnfPkgs = {}
    local archAur = {}
    local flatpakPkgs = {}
    local pluginPkgs = {}
    local fwupdPkgs = {}

    local function runPipeline()
        if token ~= runToken then
            return
        end

        local doNews = core.getBool("feeds_enabled", true) and capabilities.jq and capabilities.xmllint and (#core.getFeeds() > 0)
        local doArch = core.getBool("arch", true) and capabilities.pacman
        local doDnf = core.getBool("dnf", false) and capabilities.dnf5
        local doAur = core.getBool("aur", true) and capabilities.pacman and (resolvedWrapper() ~= "")
        local doFlatpak = core.getBool("flatpak", true) and capabilities.flatpak
        local doPlugins = core.getBool("plugins", true) and capabilities.jq
        local doFwupd = core.getBool("fwupd", false) and capabilities.fwupdmgr

        local stepMerge, stepFwupd, stepPlugins, stepFlatpak, stepAur, stepDnf, stepArch, stepNews

        stepMerge = function()
            if token ~= runToken then
                return
            end
            local merged = {}
            for _, bucket in ipairs({ archRepos, archAur, dnfPkgs, flatpakPkgs, pluginPkgs, fwupdPkgs }) do
                for _, item in ipairs(bucket) do
                    table.insert(merged, item)
                end
            end
            finalizeCheck(merged, token)
        end

        stepFwupd = function()
            if token ~= runToken then
                return
            end
            if not doFwupd then
                stepMerge()
                return
            end
            statusIcon = "cpu"
            statusMsg = "Checking firmware updates..."
            publishState()

            noctalia.runAsync({ "fwupdmgr", "refresh", "--force" }, function(refRes)
                if token ~= runToken then
                    return
                end
                if not refRes or refRes.timedOut or (refRes.exitCode ~= 0 and refRes.exitCode ~= 2) then
                    addError("fwupdmgr", refRes and refRes.exitCode or 1, resErrorMessage(refRes, "fwupdmgr refresh failed"))
                    stepMerge()
                    return
                end
                noctalia.runAsync({ "fwupdmgr", "get-updates", "--json" }, function(updRes)
                    if token ~= runToken then
                        return
                    end
                    if updRes and not updRes.timedOut and updRes.exitCode == 0 and type(updRes.stdout) == "string" then
                        local ok, decoded = pcall(noctalia.json.decode, updRes.stdout)
                        if ok and type(decoded) == "table" and type(decoded.Devices) == "table" then
                            for _, dev in ipairs(decoded.Devices) do
                                local rel = type(dev.Releases) == "table" and dev.Releases[1] or nil
                                if rel then
                                    local nm = string.lower(string.gsub(tostring(dev.Vendor or "device") .. "-" .. tostring(dev.Name or "firmware"), " ", "-"))
                                    table.insert(fwupdPkgs, {
                                        NM = nm,
                                        RE = "fwupd",
                                        DE = tostring(rel.Summary or ""),
                                        LN = tostring(rel.Homepage or ""),
                                        VO = tostring(dev.Version or ""),
                                        VN = tostring(rel.Version or ""),
                                        RN = "explicit",
                                    })
                                end
                            end
                        end
                    elseif not updRes or updRes.timedOut or updRes.exitCode ~= 2 then
                        addError("fwupdmgr", updRes and updRes.exitCode or 1, resErrorMessage(updRes, "fwupdmgr get-updates failed"))
                    end
                    stepMerge()
                end, TIMEOUT_NETWORK_MS)
            end, TIMEOUT_SYNC_MS)
        end

        stepPlugins = function()
            if token ~= runToken then
                return
            end
            if not doPlugins then
                stepFwupd()
                return
            end
            statusIcon = "puzzle"
            statusMsg = "Checking Noctalia plugins..."
            publishState()

            noctalia.runAsync({ scriptPath("utils"), "checkPlugins" }, function(res)
                if token ~= runToken then
                    return
                end
                if res and not res.timedOut and res.exitCode == 0 and type(res.stdout) == "string" then
                    local ok, decoded = pcall(noctalia.json.decode, core.trim(res.stdout))
                    if ok and type(decoded) == "table" then
                        pluginPkgs = decoded
                    end
                elseif not res or res.timedOut or res.exitCode ~= 0 then
                    addError("plugins", res and res.exitCode or 1, resErrorMessage(res, "Plugin update check failed"))
                end
                stepFwupd()
            end, TIMEOUT_NETWORK_MS)
        end

        stepFlatpak = function()
            if token ~= runToken then
                return
            end
            if not doFlatpak then
                stepPlugins()
                return
            end
            statusIcon = "apps"
            statusMsg = "Synchronizing Flatpak appstream..."
            publishState()

            noctalia.runAsync({ "flatpak", "update", "--appstream" }, function(appRes)
                if token ~= runToken then
                    return
                end
                if not appRes or appRes.timedOut or appRes.exitCode ~= 0 then
                    addError("flatpak", appRes and appRes.exitCode or 1, resErrorMessage(appRes, "Flatpak appstream sync failed"))
                    stepPlugins()
                    return
                end
                statusMsg = "Checking Flatpak updates..."
                publishState()

                noctalia.runAsync({ "flatpak", "remote-ls", "--app", "--updates", "--show-details" }, function(lsRes)
                    if token ~= runToken then
                        return
                    end
                    if not lsRes or lsRes.timedOut or lsRes.exitCode ~= 0 then
                        addError("flatpak", lsRes and lsRes.exitCode or 1, resErrorMessage(lsRes, "Flatpak update check failed"))
                        stepPlugins()
                        return
                    end
                    parseFlatpakUpdates(lsRes and lsRes.stdout or "", token, function(parsed)
                        flatpakPkgs = parsed
                        stepPlugins()
                    end)
                end, TIMEOUT_NETWORK_MS)
            end, TIMEOUT_SYNC_MS)
        end

        stepAur = function()
            if token ~= runToken then
                return
            end
            if not doAur then
                stepFlatpak()
                return
            end
            local w = resolvedWrapper()
            statusIcon = "box"
            statusMsg = "Checking AUR updates (" .. w .. ")..."
            publishState()

            noctalia.runAsync({ scriptPath("utils"), "checkAur", w }, function(res)
                if token ~= runToken then
                    return
                end
                if not res or res.timedOut or res.exitCode ~= 0 then
                    addError("aur", res and res.exitCode or 1, resErrorMessage(res, "AUR check failed"))
                    stepFlatpak()
                    return
                end
                if res and type(res.stdout) == "string" then
                    local trimmed = core.trim(res.stdout)
                    if trimmed ~= "" then
                        local ok, parsed = pcall(noctalia.json.decode, trimmed)
                        if ok and type(parsed) == "table" then
                            archAur = parsed
                        end
                    end
                end
                stepFlatpak()
            end, TIMEOUT_NETWORK_MS)
        end

        stepDnf = function()
            if token ~= runToken then
                return
            end
            if not doDnf then
                stepAur()
                return
            end
            statusIcon = "package"
            statusMsg = "Synchronizing DNF metadata..."
            publishState()

            noctalia.runAsync({ "dnf5", "-q", "makecache" }, function(_)
                if token ~= runToken then
                    return
                end
                statusMsg = "Checking DNF updates..."
                publishState()

                local qfUpd = "%{name}|%{arch}|%{evr}|%{repoid}|%{summary}|%{url}\n"
                local qfInst = "%{name}|%{arch}|%{evr}|%{reason}\n"

                noctalia.runAsync({ "dnf5", "-q", "repoquery", "--cacheonly", "--upgrades", "--latest-limit=1", "--qf", qfUpd }, function(uRes)
                    if token ~= runToken then
                        return
                    end
                    if not uRes or uRes.timedOut or uRes.exitCode ~= 0 then
                        addError("dnf", uRes and uRes.exitCode or 1, resErrorMessage(uRes, "dnf5 repoquery failed"))
                        stepAur()
                        return
                    end
                    local updLines = core.splitLines(uRes.stdout or "")
                    if #updLines == 0 then
                        stepAur()
                        return
                    end
                    noctalia.runAsync({ "dnf5", "-q", "repoquery", "--cacheonly", "--installed", "--qf", qfInst }, function(iRes)
                        if token ~= runToken then
                            return
                        end
                        local instMap = {}
                        for _, line in ipairs(core.splitLines(iRes and iRes.stdout or "")) do
                            local f = {}
                            for p in string.gmatch(line .. "|", "(.-)|") do
                                table.insert(f, p)
                            end
                            if f[1] and f[2] then
                                instMap[f[1] .. "." .. f[2]] = { VO = f[3] or "", reason = string.lower(f[4] or "") }
                            end
                        end
                        local seen = {}
                        for _, line in ipairs(updLines) do
                            local f = {}
                            for p in string.gmatch(line .. "|", "(.-)|") do
                                table.insert(f, p)
                            end
                            local nm = f[1]
                            if nm and nm ~= "" and not seen[nm] then
                                seen[nm] = true
                                local found = instMap[nm .. "." .. (f[2] or "")] or {}
                                table.insert(dnfPkgs, {
                                    NM = nm,
                                    DE = f[5] or "",
                                    LN = f[#f] or "",
                                    RE = f[4] or "dnf",
                                    VO = found.VO or "",
                                    VN = f[3] or "",
                                    RN = found.reason == "user" and "explicit" or "dependency",
                                    PV = "dnf",
                                })
                            end
                        end
                        stepAur()
                    end, TIMEOUT_LOCAL_MS)
                end, TIMEOUT_LOCAL_MS)
            end, TIMEOUT_SYNC_MS)
        end

        stepArch = function()
            if token ~= runToken then
                return
            end
            if not doArch then
                stepDnf()
                return
            end
            local dbPath = resolvedDbPath()
            statusIcon = core.ARCH_GLYPH
            statusMsg = "Synchronizing pacman databases..."
            publishState()

            noctalia.runAsync({ scriptPath("utils"), "syncdb" }, function(syncRes)
                if token ~= runToken then
                    return
                end
                if not syncRes or syncRes.timedOut or syncRes.exitCode ~= 0 then
                    addError("repositories", syncRes and syncRes.exitCode or 1, resErrorMessage(syncRes, "Failed to sync pacman databases"))
                    stepDnf()
                    return
                end
                statusMsg = "Checking system updates..."
                publishState()

                noctalia.runAsync({ scriptPath("utils"), "checkArch" }, function(quRes)
                    if token ~= runToken then
                        return
                    end
                    if not quRes or quRes.timedOut or quRes.exitCode ~= 0 then
                        addError("repositories", quRes and quRes.exitCode or 1, resErrorMessage(quRes, "pacman update check failed"))
                        stepDnf()
                        return
                    end
                    if quRes and type(quRes.stdout) == "string" then
                        local trimmed = core.trim(quRes.stdout)
                        if trimmed ~= "" then
                            local ok, parsed = pcall(noctalia.json.decode, trimmed)
                            if ok and type(parsed) == "table" then
                                archRepos = parsed
                            end
                        end
                    end
                    stepDnf()
                end, TIMEOUT_LOCAL_MS)
            end, TIMEOUT_SYNC_MS)
        end

        stepNews = function()
            if token ~= runToken then
                return
            end
            if not doNews then
                stepArch()
                return
            end
            statusIcon = "rss"
            statusMsg = "Checking latest news..."
            publishState()

            local argv = { scriptPath("utils"), "rss" }
            for _, feedUrl in ipairs(core.getFeeds()) do
                table.insert(argv, feedUrl)
            end

            noctalia.runAsync(argv, function(res)
                if token ~= runToken then
                    return
                end
                if res and type(res.stdout) == "string" then
                    local trimmed = core.trim(res.stdout)
                    if trimmed ~= "" then
                        local ok, fetched = pcall(noctalia.json.decode, trimmed)
                        if ok and type(fetched) == "table" then
                            local prevLinks = {}
                            for _, item in ipairs(newsList) do
                                prevLinks[item.link] = item.removed == true
                            end
                            local freshArticles = {}
                            local mergedNews = {}
                            for _, item in ipairs(fetched) do
                                if type(item) == "table" and item.link then
                                    if prevLinks[item.link] == nil then
                                        table.insert(freshArticles, item)
                                    else
                                        item.removed = prevLinks[item.link]
                                    end
                                    table.insert(mergedNews, item)
                                end
                            end

                            if #freshArticles > 0 and core.getBool("notify_news", true) and initialized then
                                local bodyLines = {}
                                for i = 1, math.min(#freshArticles, 5) do
                                    table.insert(bodyLines, string.format("%s: %s", freshArticles[i].title or "News", freshArticles[i].article or ""))
                                end
                                local nTitle = string.format("%d new %s", #freshArticles, #freshArticles == 1 and "article" or "articles")
                                sendDesktopNotify("news", nTitle, table.concat(bodyLines, "\n"))
                            end

                            newsList = mergedNews
                            sortNewsInPlace()
                            persistJson(NEWS_FILE, newsList)
                        end
                    end
                end
                if not res or res.timedOut or res.exitCode ~= 0 then
                    addError("news", res and res.exitCode or 1, resErrorMessage(res, "Failed to fetch one or more RSS feeds"))
                end
                stepArch()
            end, TIMEOUT_NETWORK_MS)
        end

        stepNews()
    end

    -- Optional connectivity & metered check
    if core.getBool("check_conn", false) or (not manual and core.getBool("respect_metered_conn", false)) then
        noctalia.runAsync({ scriptPath("utils"), "checkConn" }, function(res)
            if token ~= runToken then
                return
            end
            if res and res.exitCode == 0 and type(res.stdout) == "string" then
                local ok, net = pcall(noctalia.json.decode, core.trim(res.stdout))
                if ok and type(net) == "table" then
                    online = net.online ~= false
                    metered = net.metered == true
                end
            end
            if core.getBool("check_conn", false) and not online then
                busy = false
                statusIcon = "wifi-off"
                statusMsg = "No internet connection"
                publishState()
                return
            end
            if not manual and core.getBool("respect_metered_conn", false) and metered then
                busy = false
                setIdleStatus()
                publishState()
                return
            end
            runPipeline()
        end, TIMEOUT_FAST_MS)
    else
        online = true
        metered = false
        runPipeline()
    end
end

local function stopCheck()
    runToken += 1
    busy = false
    errorsList = {}
    if online then
        lastCheck = os.time()
        noctalia.writeFile(TIMESTAMP_FILE, tostring(lastCheck))
    end
    setIdleStatus()
    publishState()
end

local function pollUpgradeStatus()
    if not upgrading or upgradePollInFlight then
        return
    end
    if os.time() < upgradeLaunchGraceUntil then
        return
    end

    upgradePollInFlight = true
    noctalia.runAsync({ "pgrep", "-f", "apdatifier-pro.*upgrade" }, function(res)
        upgradePollInFlight = false
        if not upgrading then
            return
        end
        local running = res and res.exitCode == 0 and core.trim(res.stdout or "") ~= ""
        if running then
            return
        end

        upgrading = false
        noctalia.setUpdateInterval(10000)
        statusIcon = "refresh"
        statusMsg = "Refreshing package status..."
        publishState()

        -- Prune upgraded packages outside Luau so large installed sets never exceed CPU budget
        noctalia.runAsync({ scriptPath("utils"), "pruneUpgraded" }, function(cvRes)
            busy = false
            if cvRes and cvRes.exitCode == 0 and type(cvRes.stdout) == "string" then
                local trimmed = core.trim(cvRes.stdout)
                if trimmed ~= "" then
                    local ok, remaining = pcall(noctalia.json.decode, trimmed)
                    if ok and type(remaining) == "table" then
                        rawCache = remaining
                    end
                end
            end
            rebuildVisibleList()
            core.requestAuditCheck()
        end, TIMEOUT_LOCAL_MS)
    end, TIMEOUT_FAST_MS)
end

local function checkScheduler()
    if busy or upgrading or paused then
        return
    end
    local mode = core.getString("check_mode", "interval")
    if mode == "manual" then
        return
    end

    local now = os.time()
    local nextCheck = core.computeNextCheckEpoch(lastCheck, startTime, mode)
    if not nextCheck then
        return
    end

    if mode == "interval" then
        if nextCheck <= (now + 10) and nextCheck > lastCheck then
            startCheckUpdates(false)
        end
    else
        local prevScheduled = scheduledCheck
        scheduledCheck = nextCheck
        if prevScheduled > 0 and prevScheduled <= now then
            startCheckUpdates(false)
        end
    end
end

local function handleAction(req)
    if type(req) ~= "table" then
        return
    end
    local nonce = tonumber(req.nonce) or 0
    if nonce <= lastHandledNonce then
        return
    end
    lastHandledNonce = nonce

    local cmd = req.cmd
    local payload = req.payload

    if cmd == "checkUpdates" then
        startCheckUpdates(true)
    elseif cmd == "stopCheck" then
        stopCheck()
    elseif cmd == "upgradeSystem" then
        if upgrading and not core.getBool("tmux_session", false) then
            return
        end
        local ignorePkgs = core.buildIgnoreList(rulesList)
        runInTerminal("upgrade", { "full", ignorePkgs })
    elseif cmd == "upgradePart" then
        if upgrading and not core.getBool("tmux_session", false) then
            return
        end
        local src = tostring(payload or "")
        if src == "pacman" or src == "dnf" then
            runInTerminal("upgrade", { src, core.buildIgnoreList(rulesList) })
        elseif src ~= "" then
            runInTerminal("upgrade", { src })
        end
    elseif cmd == "upgradePackage" and type(payload) == "table" then
        if upgrading then
            return
        end
        if payload.ID and payload.ID ~= "" then
            runInTerminal("upgrade", { "flatpak-pkg", payload.ID, payload.NM or payload.ID })
        elseif payload.CN and payload.CN ~= "" then
            runInTerminal("upgrade", { "plugin-pkg", payload.CN, payload.NM or "plugin" })
        end
    elseif cmd == "management" then
        runInTerminal("management", {})
    elseif cmd == "glazepkg" then
        runInTerminal("glazepkg", {})
    elseif cmd == "plaza" then
        runInTerminal("plaza", {})
    elseif cmd == "yazi" then
        runInTerminal("yazi", {})
    elseif cmd == "switchScheduler" then
        if core.getString("check_mode", "interval") == "manual" or busy then
            return
        end
        paused = not paused
        publishState()
    elseif cmd == "dismissErrors" then
        errorsList = {}
        if not busy and not upgrading then
            setIdleStatus()
        end
        publishState()
    elseif cmd == "markNewsRead" and type(payload) == "string" then
        for _, item in ipairs(newsList) do
            if item.link == payload then
                item.removed = true
            end
        end
        sortNewsInPlace()
        persistJson(NEWS_FILE, newsList)
        publishState()
    elseif cmd == "markAllNewsRead" then
        for _, item in ipairs(newsList) do
            item.removed = true
        end
        sortNewsInPlace()
        persistJson(NEWS_FILE, newsList)
        publishState()
    elseif cmd == "saveRules" and type(payload) == "table" then
        local cleaned = {}
        for _, r in ipairs(payload) do
            if type(r) == "table" and type(r.value) == "string" and core.trim(r.value) ~= "" then
                table.insert(cleaned, {
                    type = (r.type == "regex") and "regex" or "name",
                    value = core.trim(r.value),
                    icon = type(r.icon) == "string" and r.icon or "",
                    excluded = r.excluded == true,
                    important = r.important == true,
                    ignore = (r.type ~= "regex") and (r.ignore == true) or false,
                })
            end
        end
        rulesList = cleaned
        persistJson(RULES_FILE, rulesList)
        rebuildVisibleList()
    elseif cmd == "toggleQuickRule" and type(payload) == "table" then
        local pkgName = tostring(payload.name or "")
        local flag = tostring(payload.flag or "")
        if pkgName ~= "" and (flag == "important" or flag == "excluded" or flag == "ignore") then
            local foundIdx = nil
            for idx, r in ipairs(rulesList) do
                if r.type == "name" and r.value == pkgName then
                    foundIdx = idx
                    break
                end
            end
            if foundIdx then
                rulesList[foundIdx][flag] = not (rulesList[foundIdx][flag] == true)
                local r = rulesList[foundIdx]
                if not r.important and not r.excluded and not r.ignore and (not r.icon or r.icon == "") then
                    table.remove(rulesList, foundIdx)
                end
            else
                local entry = {
                    type = "name",
                    value = pkgName,
                    icon = "",
                    excluded = false,
                    important = false,
                    ignore = false,
                }
                entry[flag] = true
                table.insert(rulesList, entry)
            end
            persistJson(RULES_FILE, rulesList)
            rebuildVisibleList()
        end
    end
end

local function initOnce()
    if initialized then
        return
    end
    initialized = true

    -- Ensure config and cache directories exist before reading/writing
    noctalia.runAsync({
        "sh",
        "-c",
        'mkdir -p "${APDATIFIER_PRO_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/apdatifier-pro-limine}" "${APDATIFIER_PRO_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/apdatifier-pro-limine}"',
    }, function(_)
        local tsRaw = noctalia.readFile(TIMESTAMP_FILE)
        if type(tsRaw) == "string" then
            lastCheck = tonumber(core.trim(tsRaw)) or 0
        end

        local cached = loadJsonFile(CACHE_FILE)
        if type(cached) == "table" then
            rawCache = cached
        end

        local rules = loadJsonFile(RULES_FILE)
        if type(rules) == "table" then
            rulesList = rules
        end

        local news = loadJsonFile(NEWS_FILE)
        if type(news) == "table" then
            newsList = news
            sortNewsInPlace()
        end

        rebuildVisibleList()

        -- Detect system tools and sync bash config
        noctalia.runAsync({ scriptPath("utils"), "checkPkgs" }, function(res)
            if res and res.exitCode == 0 and type(res.stdout) == "string" then
                local ok, caps = pcall(noctalia.json.decode, core.trim(res.stdout))
                if ok and type(caps) == "table" then
                    capabilities = caps
                end
            end
            writeBashConfig()
            publishState()

            -- Check if an upgrade is already running
            noctalia.runAsync({ "pgrep", "-f", "apdatifier-pro.*upgrade" }, function(pgRes)
                if pgRes and pgRes.exitCode == 0 and core.trim(pgRes.stdout or "") ~= "" then
                    upgrading = true
                    busy = true
                    statusIcon = "terminal-2"
                    statusMsg = "Upgrade in progress..."
                    noctalia.setUpdateInterval(2000)
                    publishState()
                elseif lastCheck == 0 and core.getString("check_mode", "interval") ~= "manual" then
                    startCheckUpdates(false)
                end
            end, TIMEOUT_FAST_MS)
        end, TIMEOUT_FAST_MS)
    end, TIMEOUT_FAST_MS)
end

local function pollResumeNetwork()
    if not pendingResumeCheck or resumeProbeInFlight or busy or upgrading or paused then
        return
    end
    local now = os.time()
    if now < resumeEarliestAt then
        return
    end
    if now > resumeDeadlineAt then
        pendingResumeCheck = false
        noctalia.setUpdateInterval(10000)
        return
    end

    resumeProbeInFlight = true
    noctalia.runAsync({ scriptPath("utils"), "checkConn" }, function(res)
        resumeProbeInFlight = false
        if not pendingResumeCheck or busy or upgrading or paused then
            return
        end
        local isOnline = false
        local isMetered = false
        if res and res.exitCode == 0 and type(res.stdout) == "string" then
            local ok, net = pcall(noctalia.json.decode, core.trim(res.stdout))
            if ok and type(net) == "table" then
                isOnline = net.online == true
                isMetered = net.metered == true
            end
        end
        online = isOnline
        metered = isMetered
        if isOnline then
            pendingResumeCheck = false
            noctalia.setUpdateInterval(10000)
            if core.getBool("respect_metered_conn", false) and isMetered then
                publishState()
                return
            end
            startCheckUpdates(false)
        end
    end, TIMEOUT_FAST_MS)
end

noctalia.state.watch("action_req", handleAction)

function update()
    local now = os.time()
    local wokeFromSleep = initialized and lastTickAt > 0 and (now - lastTickAt) > 30
    lastTickAt = now

    if wokeFromSleep and not paused and not busy and not upgrading and core.getString("check_mode", "interval") ~= "manual" then
        pendingResumeCheck = true
        resumeEarliestAt = math.max(resumeEarliestAt, now + 8)
        resumeDeadlineAt = math.max(resumeDeadlineAt, now + 90)
        noctalia.setUpdateInterval(5000)
        return
    end

    if upgrading then
        noctalia.setUpdateInterval(2000)
    elseif pendingResumeCheck then
        noctalia.setUpdateInterval(5000)
    else
        noctalia.setUpdateInterval(10000)
    end
    if not initialized then
        initOnce()
        return
    end
    if upgrading then
        pollUpgradeStatus()
    elseif pendingResumeCheck then
        pollResumeNetwork()
    else
        checkScheduler()
    end
end

function onConfigChanged()
    writeBashConfig()
    rebuildVisibleList()
end

function onResume()
    if paused or busy or upgrading or core.getString("check_mode", "interval") == "manual" then
        return
    end
    -- Wait for Wi-Fi and DNS to come back up after wake instead of failing at 0ms
    local now = os.time()
    if not pendingResumeCheck then
        pendingResumeCheck = true
        resumeProbeInFlight = false
    end
    resumeEarliestAt = math.max(resumeEarliestAt, now + 8)
    resumeDeadlineAt = math.max(resumeDeadlineAt, now + 90)
    noctalia.setUpdateInterval(5000)
end
