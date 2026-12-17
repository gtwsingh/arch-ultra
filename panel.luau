--!nonstrict

local core = require("./lib/core.luau")
local audit = require("./lib/audit.luau")

local AUDIT_FILTERS = { "all", "critical", "high", "medium", "low", "unknown" }

local snapshot = noctalia.state.get("snapshot")
local auditSnapshot = noctalia.state.get(core.AUDIT_STATE_KEY)
local panelOpen = false

-- Panel-local UI state
local activeTab = "updates" -- "updates" | "audit" | "news" | "rules"
local searchOpen = false
local searchQuery = ""
local searchInputKey = 1
local sourceFilter = "all" -- "all" | "arch" | "aur" | "flatpak" | "plugin" | "fwupd"
local compactMode = nil -- nil = follow setting default_view
local sortByRepoOverride = nil -- nil = follow setting sorting
local expandedPkgs = {} -- [pkgName] = true

-- Arch Audit tab local state
local auditFilter = "all"
local auditFixOnly = false
local auditFlash = nil
local auditFlashAt = 0

-- Rules editor local state
local newRuleType = "name" -- "name" | "regex"
local newRuleValue = ""
local newRuleInputKey = 1
local showRulesHelp = false

local renderPanel

local function tr(key, subst)
    return noctalia.tr(key, subst)
end

local function copyAuditText(text)
    noctalia.copyToClipboard(text, "text/plain")
    auditFlash = tr("audit.toast.copied")
    auditFlashAt = os.time()
    if panelOpen then
        renderPanel()
    end
end

local function auditCheckedAge(a)
    if a == nil or a.checkedAtMs == nil then
        return tr("time.never")
    end
    return audit.age_text(a.checkedAtMs, tr, noctalia.trp)
end

local function auditCountsText(countsTbl)
    local parts = {}
    for _, severity in ipairs(audit.SEVERITIES) do
        local c = tonumber(countsTbl[severity]) or 0
        if c > 0 then
            table.insert(parts, c .. " " .. tr("audit.severity." .. severity):lower())
        end
    end
    return table.concat(parts, " · ")
end

local function auditSubtitle(a)
    if a == nil then
        return tr("audit.panel.waiting")
    end
    if a.enabled == false then
        return tr("audit.disabled.title")
    end
    if a.phase == "checking" and (a.total or 0) == 0 then
        return tr("audit.panel.checking")
    end
    if (a.total or 0) > 0 then
        local pkgCount = tonumber(a.packageCount) or 0
        local base = noctalia.trp("audit.panel.advisory_count", a.total)
        if pkgCount > 0 then
            base = base .. " " .. noctalia.trp("audit.panel.affecting_packages", pkgCount)
        end
        return base .. " · " .. auditCountsText(a.counts or {})
    end
    if a.checkedAtMs ~= nil then
        return tr("audit.panel.clean") .. " · " .. tr("audit.panel.checked", { age = auditCheckedAge(a) })
    end
    return tr("audit.panel.never_checked")
end

local function auditHeaderColor(a)
    if a == nil or a.enabled == false then
        return "on_surface_variant"
    end
    if a.binaryMissing or a.err then
        return "error"
    end
    if a.phase == "checking" then
        return "secondary"
    end
    if (a.total or 0) > 0 then
        return audit.severity_color(a.severity)
    end
    if a.phase == "clean" then
        return "primary"
    end
    return "on_surface_variant"
end

local function auditHeaderGlyph(a)
    if a == nil or a.enabled == false then
        return "shield"
    end
    if a.binaryMissing or a.err then
        return "shield-x"
    end
    if a.phase == "clean" then
        return "shield-check"
    end
    if (a.total or 0) > 0 then
        return "shield-exclamation"
    end
    return "shield"
end

local function auditStatusLabel(status)
    local key = tostring(status or ""):lower():gsub("%s+", "_")
    local tkey = "audit.status." .. key
    local text = tr(tkey)
    if text == tkey then
        return tostring(status or "")
    end
    return text
end

local function auditInstalledText(item)
    local parts = {}
    for _, entry in ipairs(item.installed or {}) do
        if entry.version ~= nil then
            table.insert(parts, entry.name .. " " .. entry.version)
        else
            table.insert(parts, entry.name)
        end
    end
    if #parts == 0 then
        for _, name in ipairs(item.packages or {}) do
            table.insert(parts, name)
        end
    end
    return table.concat(parts, ", ")
end

local function auditCveText(item)
    if type(item.issues) ~= "table" or #item.issues == 0 then
        return tr("audit.row.no_cves")
    end
    local shown = {}
    for idx = 1, math.min(#item.issues, 4) do
        shown[idx] = item.issues[idx]
    end
    local text = table.concat(shown, ", ")
    if #item.issues > #shown then
        text = text .. " +" .. (#item.issues - #shown)
    end
    return text
end

local function auditFilterOptions(a)
    local options = {}
    for _, key in ipairs(AUDIT_FILTERS) do
        local cnt
        if key == "all" then
            cnt = a ~= nil and (a.total or 0) or 0
        else
            cnt = (a ~= nil and type(a.counts) == "table") and (a.counts[key] or 0) or 0
        end
        local label = key == "all" and tr("audit.severity.all") or tr("audit.severity." .. key)
        table.insert(options, label .. " (" .. tostring(cnt) .. ")")
    end
    return options
end

local function auditFilterIndex()
    for idx, key in ipairs(AUDIT_FILTERS) do
        if key == auditFilter then
            return idx - 1
        end
    end
    return 0
end

local function buildAuditEmpty(glyph, color, title, body, actionLabel, actionFn)
    local children = {
        ui.glyph({ name = glyph, size = 34, color = color }),
        ui.label({
            text = title,
            fontSize = 14,
            fontWeight = "bold",
            color = "on_surface",
            textAlign = "center",
        }),
        ui.label({
            text = body,
            fontSize = 11,
            color = "on_surface_variant",
            textAlign = "center",
            maxLines = 4,
        }),
    }
    if actionLabel ~= nil and actionFn ~= nil then
        table.insert(
            children,
            ui.button({
                text = actionLabel,
                variant = "primary",
                controlSize = "sm",
                onClick = actionFn,
            })
        )
    end
    return ui.column({
        flexGrow = 1,
        align = "center",
        justify = "center",
        gap = 8,
        padding = 20,
    }, children)
end

local function buildAuditAdvisoryCard(item, isUpgrading)
    local fixed = item.fixed
    local actions = {
        ui.label({ text = item.id, fontSize = 10, color = "on_surface_variant" }),
        ui.spacer({ flexGrow = 1 }),
    }
    if item.url ~= nil then
        table.insert(
            actions,
            ui.button({
                text = tr("audit.row.open"),
                glyph = "external-link",
                controlSize = "sm",
                variant = "ghost",
                onClick = function()
                    core.openUrl(item.url)
                end,
            })
        )
    end
    table.insert(
        actions,
        ui.button({
            text = tr("audit.row.copy_upgrade"),
            glyph = "copy",
            controlSize = "sm",
            variant = "ghost",
            tooltip = tr("audit.row.copy_upgrade_tip"),
            onClick = function()
                copyAuditText(audit.upgrade_command())
            end,
        })
    )
    if fixed ~= nil and not isUpgrading then
        table.insert(
            actions,
            ui.button({
                text = tr("audit.row.upgrade_now"),
                glyph = "download",
                controlSize = "sm",
                variant = "primary",
                tooltip = "Run full system upgrade in terminal",
                onClick = function()
                    core.requestAction("upgradeSystem")
                    panel.close()
                end,
            })
        )
    end

    return ui.column({
        key = "audit_adv_" .. tostring(item.id),
        gap = 5,
        paddingH = 10,
        paddingV = 8,
        fill = "surface_container",
        border = "outline_variant/0.35",
        borderWidth = 1,
        radius = 8,
    }, {
        ui.row({ gap = 7, align = "center" }, {
            ui.box({
                width = 8,
                height = 8,
                radius = 4,
                fill = audit.severity_color(item.severity),
            }),
            ui.label({
                text = auditInstalledText(item),
                fontSize = 12,
                fontWeight = "bold",
                color = "on_surface",
                flexGrow = 1,
                maxLines = 1,
            }),
            ui.label({
                text = tr("audit.severity." .. item.severity),
                fontSize = 10,
                fontWeight = "bold",
                color = audit.severity_color(item.severity),
            }),
        }),
        ui.row({ gap = 6, align = "center" }, {
            ui.label({
                text = auditStatusLabel(item.status),
                fontSize = 11,
                color = "on_surface_variant",
            }),
            ui.label({ text = "·", fontSize = 11, color = "on_surface_variant" }),
            ui.label({
                text = tostring(item.type or "unknown"),
                fontSize = 11,
                color = "on_surface_variant",
                flexGrow = 1,
                maxLines = 1,
            }),
        }),
        ui.label({
            text = fixed ~= nil and tr("audit.row.fixed", { version = fixed }) or tr("audit.row.no_fix"),
            fontSize = 11,
            fontWeight = fixed ~= nil and "bold" or "regular",
            color = fixed ~= nil and "primary" or "tertiary",
        }),
        ui.label({
            text = tr("audit.row.cves") .. ": " .. auditCveText(item),
            fontSize = 10,
            color = "on_surface_variant",
            maxLines = 2,
        }),
        ui.row({ gap = 6, align = "center" }, actions),
    })
end

local function buildAuditTab(a, isUpgrading)
    local checking = a ~= nil and a.phase == "checking"
    local total = (a ~= nil and a.enabled ~= false) and (tonumber(a.total) or 0) or 0
    local parts = {}

    -- Audit summary subheader
    table.insert(
        parts,
        ui.row({
            gap = 8,
            align = "center",
            paddingH = 8,
            paddingV = 6,
            radius = 8,
            fill = "surface_container",
            border = "outline_variant/0.25",
            borderWidth = 1,
        }, {
            ui.glyph({
                name = auditHeaderGlyph(a),
                size = 20,
                color = auditHeaderColor(a),
            }),
            ui.column({ gap = 1, flexGrow = 1 }, {
                ui.label({
                    text = tr("audit.panel.title"),
                    fontSize = 12,
                    fontWeight = "bold",
                    color = "on_surface",
                }),
                ui.label({
                    text = auditSubtitle(a),
                    fontSize = 10,
                    color = "on_surface_variant",
                    maxLines = 2,
                }),
            }),
            ui.button({
                glyph = "refresh",
                variant = "secondary",
                controlSize = "sm",
                tooltip = tr("audit.panel.recheck"),
                enabled = (not checking) and (a == nil or a.enabled ~= false),
                onClick = function()
                    core.requestAuditCheck()
                end,
            }),
        })
    )

    -- Warning/Error banners when cached results are still visible
    if a ~= nil and a.enabled ~= false then
        if a.binaryMissing and total > 0 then
            table.insert(
                parts,
                ui.row({
                    gap = 8,
                    align = "center",
                    paddingH = 10,
                    paddingV = 7,
                    fill = "error/0.12",
                    radius = 8,
                }, {
                    ui.glyph({ name = "alert-triangle", size = 16, color = "error" }),
                    ui.column({ gap = 1, flexGrow = 1 }, {
                        ui.label({ text = tr("audit.missing.title"), fontSize = 11, fontWeight = "bold", color = "error" }),
                        ui.label({ text = tr("audit.missing.short"), fontSize = 10, color = "on_surface_variant", maxLines = 2 }),
                    }),
                    ui.button({
                        text = tr("audit.missing.action"),
                        controlSize = "sm",
                        variant = "outline",
                        onClick = function()
                            copyAuditText("sudo pacman -S arch-audit")
                        end,
                    }),
                })
            )
        elseif a.err ~= nil and a.phase ~= "checking" and total > 0 then
            table.insert(
                parts,
                ui.row({
                    gap = 8,
                    align = "center",
                    paddingH = 10,
                    paddingV = 7,
                    fill = "tertiary/0.12",
                    radius = 8,
                }, {
                    ui.glyph({ name = "alert-triangle", size = 16, color = "tertiary" }),
                    ui.column({ gap = 1, flexGrow = 1 }, {
                        ui.label({ text = tr("audit.error.banner"), fontSize = 11, fontWeight = "bold", color = "tertiary" }),
                        ui.label({ text = tostring(a.err), fontSize = 10, color = "on_surface_variant", maxLines = 2 }),
                    }),
                    ui.button({
                        text = tr("audit.error.action"),
                        controlSize = "sm",
                        variant = "outline",
                        onClick = function()
                            core.requestAuditCheck()
                        end,
                    }),
                })
            )
        end
    end

    if a == nil then
        table.insert(
            parts,
            buildAuditEmpty("shield", "secondary", tr("audit.panel.waiting"), tr("audit.idle.body"))
        )
    elseif a.enabled == false then
        table.insert(
            parts,
            buildAuditEmpty("shield", "on_surface_variant", tr("audit.disabled.title"), tr("audit.disabled.body"), "Open Settings", function()
                core.openPluginSettings()
                panel.close()
            end)
        )
    elseif checking and total == 0 then
        table.insert(
            parts,
            buildAuditEmpty("shield", "secondary", tr("audit.panel.checking"), tr("audit.panel.checking_body"))
        )
    elseif total == 0 and a.binaryMissing then
        table.insert(
            parts,
            buildAuditEmpty(
                "shield-x",
                "error",
                tr("audit.missing.title"),
                tr("audit.missing.body"),
                tr("audit.missing.action"),
                function()
                    copyAuditText("sudo pacman -S arch-audit")
                end
            )
        )
    elseif total == 0 and a.err ~= nil then
        table.insert(
            parts,
            buildAuditEmpty(
                "alert-triangle",
                "error",
                tr("audit.error.title"),
                tostring(a.err),
                tr("audit.error.action"),
                function()
                    core.requestAuditCheck()
                end
            )
        )
    elseif total == 0 and a.phase == "clean" then
        table.insert(
            parts,
            buildAuditEmpty("shield-check", "primary", tr("audit.empty.title"), tr("audit.empty.body"))
        )
    elseif total == 0 then
        table.insert(
            parts,
            buildAuditEmpty(
                "shield",
                "secondary",
                tr("audit.idle.title"),
                tr("audit.idle.body"),
                tr("audit.panel.recheck"),
                function()
                    core.requestAuditCheck()
                end
            )
        )
    else
        table.insert(
            parts,
            ui.row({ gap = 8, align = "center" }, {
                ui.select({
                    key = "audit_severity_filter",
                    options = auditFilterOptions(a),
                    selectedIndex = auditFilterIndex(),
                    controlSize = "sm",
                    flexGrow = 1,
                    onChange = function(value)
                        local idx = (tonumber(value) or 0) + 1
                        auditFilter = AUDIT_FILTERS[idx] or "all"
                        renderPanel()
                    end,
                }),
                ui.button({
                    key = "audit_fix_only",
                    text = tr("audit.panel.fix_only"),
                    glyph = "download",
                    controlSize = "sm",
                    selected = auditFixOnly,
                    variant = auditFixOnly and "primary" or "secondary",
                    tooltip = tr("audit.panel.fix_only_tip"),
                    onClick = function()
                        auditFixOnly = not auditFixOnly
                        renderPanel()
                    end,
                }),
            })
        )

        local filtered = audit.filter(a.items or {}, auditFilter, auditFixOnly)
        if #filtered == 0 then
            table.insert(
                parts,
                ui.column({
                    flexGrow = 1,
                    align = "center",
                    justify = "center",
                    padding = 20,
                }, {
                    ui.label({
                        text = tr("audit.panel.filter_empty"),
                        fontSize = 12,
                        color = "on_surface_variant",
                        textAlign = "center",
                    }),
                })
            )
        else
            local cards = {}
            for _, item in ipairs(filtered) do
                table.insert(cards, buildAuditAdvisoryCard(item, isUpgrading))
            end
            table.insert(parts, ui.scroll({ flexGrow = 1, gap = 6, paddingH = 2, paddingV = 2 }, cards))
        end
    end

    -- Audit footer
    local footerChildren = {
        ui.label({
            text = tr("audit.panel.checked", { age = auditCheckedAge(a) }),
            fontSize = 10,
            color = "on_surface_variant",
            flexGrow = 1,
        }),
    }
    if a ~= nil and (tonumber(a.ignoredCount) or 0) > 0 then
        table.insert(
            footerChildren,
            ui.label({
                text = noctalia.trp("audit.panel.ignored", a.ignoredCount),
                fontSize = 10,
                color = "on_surface_variant",
            })
        )
    end
    if auditFlash ~= nil then
        table.insert(footerChildren, ui.label({ text = auditFlash, fontSize = 10, color = "primary" }))
    end
    table.insert(parts, ui.row({ gap = 8, align = "center", paddingH = 2 }, footerChildren))

    return ui.column({ gap = 8, flexGrow = 1 }, parts)
end

local function isCompact()
    if compactMode ~= nil then
        return compactMode
    end
    return core.getString("default_view", "extended") == "compact"
end

local function isSortByRepo()
    if sortByRepoOverride ~= nil then
        return sortByRepoOverride
    end
    return core.getBool("sorting", true)
end

local function sourceCategory(pkg)
    local re = tostring(pkg.RE or "")
    if pkg.PV == "dnf" then
        return "dnf"
    elseif re == "flatpak" or (pkg.ID and pkg.ID ~= "") then
        return "flatpak"
    elseif re == "plugin" or (pkg.CN and pkg.CN ~= "") then
        return "plugin"
    elseif re == "fwupd" then
        return "fwupd"
    elseif re == "aur" or re == "devel" then
        return "aur"
    end
    return "arch"
end

local function buildChip(text, fillRole, textRole)
    return ui.row({
        paddingH = 6,
        paddingV = 1,
        radius = 8,
        fill = fillRole,
        align = "center",
        justify = "center",
    }, {
        ui.label({
            text = text,
            fontSize = 10,
            fontWeight = "medium",
            color = textRole,
        }),
    })
end

local function reasonChipColors(reason, colorize)
    if not colorize then
        return "on_surface/0.10", "on_surface_variant"
    end
    if reason == "explicit" then
        return "primary/0.18", "primary"
    elseif reason == "orphan" then
        return "error/0.20", "error"
    end
    return "tertiary/0.18", "tertiary"
end

local function repoChipColors(repo)
    local r = string.lower(tostring(repo or ""))
    if r == "devel" then
        return "error/0.18", "error"
    elseif r == "aur" then
        return "tertiary/0.20", "tertiary"
    elseif r == "flatpak" or r == "flathub" then
        return "secondary/0.22", "on_surface"
    elseif r == "plugin" or r == "fwupd" then
        return "primary/0.20", "primary"
    end
    return "primary/0.14", "primary"
end

local function buildVersionDiffNode(oldVer, newVer, highlight)
    oldVer = tostring(oldVer or "")
    newVer = tostring(newVer or "")
    if not highlight or oldVer == "" or newVer == "" or oldVer == newVer then
        return ui.label({
            text = oldVer ~= "" and (oldVer .. " → " .. newVer) or newVer,
            fontSize = 11,
            color = "on_surface_variant",
            maxLines = 1,
        })
    end

    local prefix, oldDiff, newDiff = core.splitVersionDiff(oldVer, newVer)
    local parts = {}
    if prefix ~= "" then
        table.insert(parts, ui.label({ text = prefix, fontSize = 11, color = "on_surface_variant" }))
    end
    if oldDiff ~= "" then
        table.insert(parts, ui.label({ text = oldDiff, fontSize = 11, fontWeight = "medium", color = "error" }))
    end
    table.insert(parts, ui.label({ text = " → ", fontSize = 11, color = "on_surface_variant" }))
    if prefix ~= "" then
        table.insert(parts, ui.label({ text = prefix, fontSize = 11, color = "on_surface_variant" }))
    end
    if newDiff ~= "" then
        table.insert(parts, ui.label({ text = newDiff, fontSize = 11, fontWeight = "semibold", color = "primary" }))
    end

    return ui.row({ gap = 0, align = "center" }, parts)
end

local function buildUpgradeContextMenu(s)
    local caps = (type(s) == "table" and type(s.capabilities) == "table") and s.capabilities or {}
    local items = {
        { id = "full", text = "Full system upgrade", icon = "download" },
    }
    if (core.getBool("arch", true) or core.getBool("aur", true)) and caps.pacman ~= false then
        table.insert(items, { id = "pacman", text = "Arch / AUR (pacman)", icon = "package" })
    end
    if core.getBool("dnf", false) and caps.dnf5 then
        table.insert(items, { id = "dnf", text = "DNF packages", icon = "package" })
    end
    if core.getBool("flatpak", true) and caps.flatpak then
        table.insert(items, { id = "flatpak", text = "Flatpak applications", icon = "apps" })
    end
    if core.getBool("plugins", true) then
        table.insert(items, { id = "plugins", text = "Noctalia plugins", icon = "puzzle" })
    end
    if core.getBool("fwupd", false) and caps.fwupdmgr then
        table.insert(items, { id = "fwupd", text = "Firmware (fwupdmgr)", icon = "cpu" })
    end
    table.insert(items, { id = "mirrors", text = "Refresh mirrors", icon = "server" })

    panel.openContextMenu({
        items = items,
        onSelect = function(id)
            if id == "full" then
                core.requestAction("upgradeSystem")
            else
                core.requestAction("upgradePart", id)
            end
        end,
    })
end

local function buildPackageDetails(pkg)
    local fields = {
        { "RE", "Repository" },
        { "DE", "Description" },
        { "LN", "URL" },
        { "ID", "App ID" },
        { "BR", "Branch" },
        { "CM", "Commit" },
        { "RT", "Runtime" },
        { "GR", "Groups" },
        { "PR", "Provides" },
        { "DP", "Depends on" },
        { "RQ", "Required by" },
        { "CF", "Conflicts with" },
        { "RP", "Replaces" },
        { "IS", "Installed size" },
        { "DS", "Download size" },
        { "DT", "Install date" },
        { "RN", "Install reason" },
    }

    local detailRows = {
        ui.row({ gap = 8, align = "center" }, {
            ui.label({
                text = "Version:",
                fontSize = 11,
                fontWeight = "semibold",
                color = "on_surface_variant",
                width = 92,
            }),
            buildVersionDiffNode(pkg.VO, pkg.VN, core.getBool("highlight_version_diff", true)),
        }),
    }

    for _, f in ipairs(fields) do
        local key, label = f[1], f[2]
        local val = pkg[key]
        if type(val) == "string" and val ~= "" then
            if key == "RN" then
                if val == "explicit" then
                    val = "Explicitly installed"
                elseif val == "dependency" then
                    val = "Installed as a dependency"
                elseif val == "orphan" then
                    val = "Orphaned dependency"
                end
            end
            table.insert(
                detailRows,
                ui.row({ gap = 8, align = "start" }, {
                    ui.label({
                        text = label .. ":",
                        fontSize = 11,
                        fontWeight = "semibold",
                        color = "on_surface_variant",
                        width = 92,
                    }),
                    ui.label({
                        text = val,
                        fontSize = 11,
                        color = (key == "LN") and "primary" or "on_surface",
                        flexGrow = 1,
                        maxLines = 4,
                    }),
                })
            )
        end
    end

    local actionBtns = {}
    if (pkg.ID and pkg.ID ~= "") or (pkg.CN and pkg.CN ~= "") then
        table.insert(
            actionBtns,
            ui.button({
                text = "Upgrade",
                glyph = "download",
                variant = "primary",
                controlSize = "sm",
                tooltip = "Upgrade this package in terminal",
                onClick = function()
                    core.requestAction("upgradePackage", { NM = pkg.NM, ID = pkg.ID, CN = pkg.CN })
                end,
            })
        )
    end
    if type(pkg.LN) == "string" and pkg.LN ~= "" then
        table.insert(
            actionBtns,
            ui.button({
                text = "URL",
                glyph = "external-link",
                variant = "secondary",
                controlSize = "sm",
                tooltip = pkg.LN,
                onClick = function()
                    core.openUrl(pkg.LN)
                end,
            })
        )
    end
    table.insert(
        actionBtns,
        ui.button({
            glyph = pkg.IM and "flag-filled" or "flag",
            variant = pkg.IM and "destructive" or "ghost",
            controlSize = "sm",
            tooltip = pkg.IM and "Unmark important" or "Mark as important",
            onClick = function()
                core.requestAction("toggleQuickRule", { name = pkg.NM, flag = "important" })
            end,
        })
    )
    table.insert(
        actionBtns,
        ui.button({
            glyph = "ban",
            variant = pkg.IG and "destructive" or "ghost",
            controlSize = "sm",
            tooltip = pkg.IG and "Stop ignoring during upgrade" or "Ignore during upgrade (--ignore)",
            onClick = function()
                core.requestAction("toggleQuickRule", { name = pkg.NM, flag = "ignore" })
            end,
        })
    )
    table.insert(
        actionBtns,
        ui.button({
            glyph = "eye-off",
            variant = "ghost",
            controlSize = "sm",
            tooltip = "Exclude package from updates list",
            onClick = function()
                expandedPkgs[pkg.NM] = nil
                core.requestAction("toggleQuickRule", { name = pkg.NM, flag = "excluded" })
            end,
        })
    )

    table.insert(
        detailRows,
        ui.row({
            gap = 6,
            align = "center",
            justify = "end",
            paddingV = 2,
        }, actionBtns)
    )

    return ui.column({
        gap = 5,
        padding = 8,
        radius = 8,
        fill = "surface_container_high",
        border = "outline_variant/0.25",
        borderWidth = 1,
    }, detailRows)
end

local function buildPackageItem(pkg, compact)
    local isExpanded = expandedPkgs[pkg.NM] == true
    local highlightDiff = core.getBool("highlight_version_diff", true)
    local colorizeReason = core.getBool("colorize_install_reason", true)
    local extShowRepo = core.getBool("extended_show_repository", true)
    local extShowReason = core.getBool("extended_show_install_reason", true)
    local compactInfo = core.getString("compact_info", "repository")

    local nameColor = pkg.IM and "error" or "on_surface"
    local repoFill, repoText = repoChipColors(pkg.RE)
    local headerChildren

    if compact then
        local trailing = nil
        if compactInfo == "repository" and pkg.RE and pkg.RE ~= "" then
            trailing = buildChip(pkg.RE, repoFill, repoText)
        elseif compactInfo == "installReason" and pkg.RN and pkg.RN ~= "" then
            local rf, rt = reasonChipColors(pkg.RN, colorizeReason)
            trailing = buildChip(pkg.RN, rf, rt)
        elseif compactInfo == "versionDiff" then
            trailing = buildVersionDiffNode(pkg.VO, pkg.VN, highlightDiff)
        end

        local pkgIconName = pkg.IC or core.defaultGlyphForPkg(pkg)
        local pkgIconNode = (pkgIconName == core.ARCH_GLYPH and not pkg.IM)
            and ui.image({
                path = core.ARCH_ICON_PATH,
                width = 16,
                height = 16,
                fit = "contain",
            })
            or ui.glyph({
                name = (pkgIconName == core.ARCH_GLYPH) and "package" or pkgIconName,
                size = 15,
                color = pkg.IM and "error" or "primary",
            })

        headerChildren = {
            pkgIconNode,
            ui.label({
                text = pkg.NM,
                fontSize = 12,
                fontWeight = "semibold",
                color = nameColor,
                flexGrow = 1,
                maxLines = 1,
            }),
        }
        if pkg.IG then
            table.insert(headerChildren, buildChip("ignored", "error/0.18", "error"))
        end
        if trailing then
            table.insert(headerChildren, trailing)
        end
        table.insert(
            headerChildren,
            ui.glyph({
                name = isExpanded and "chevron-up" or "chevron-down",
                size = 13,
                color = "on_surface_variant",
            })
        )
    else
        local rightChips = {}
        if extShowRepo and pkg.RE and pkg.RE ~= "" then
            table.insert(rightChips, buildChip(pkg.RE, repoFill, repoText))
        end
        if extShowReason and pkg.RN and pkg.RN ~= "" then
            local rf, rt = reasonChipColors(pkg.RN, colorizeReason)
            table.insert(rightChips, buildChip(pkg.RN, rf, rt))
        end
        if pkg.IG then
            table.insert(rightChips, buildChip("ignored", "error/0.18", "error"))
        end

        local pkgIconName = pkg.IC or core.defaultGlyphForPkg(pkg)
        local pkgIconNode = (pkgIconName == core.ARCH_GLYPH and not pkg.IM)
            and ui.image({
                path = core.ARCH_ICON_PATH,
                width = 19,
                height = 19,
                fit = "contain",
            })
            or ui.glyph({
                name = (pkgIconName == core.ARCH_GLYPH) and "package" or pkgIconName,
                size = 18,
                color = pkg.IM and "error" or "primary",
            })

        headerChildren = {
            pkgIconNode,
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.row({ gap = 5, align = "center" }, {
                    ui.label({
                        text = pkg.NM,
                        fontSize = 12,
                        fontWeight = "semibold",
                        color = nameColor,
                        maxLines = 1,
                    }),
                    pkg.IM and ui.glyph({ name = "flag-filled", size = 11, color = "error" }) or nil,
                }),
                buildVersionDiffNode(pkg.VO, pkg.VN, highlightDiff),
            }),
            ui.column({ gap = 3, align = "end" }, rightChips),
        }
    end

    local cardChildren = {
        ui.row({
            gap = 8,
            align = "center",
            paddingH = 8,
            paddingV = compact and 5 or 7,
            radius = 8,
            fill = isExpanded and "primary/0.12" or "surface_container",
            border = isExpanded and "primary/0.40" or "outline_variant/0.22",
            borderWidth = 1,
            onClick = function()
                expandedPkgs[pkg.NM] = not isExpanded
                renderPanel()
            end,
        }, headerChildren),
    }

    if isExpanded then
        table.insert(cardChildren, buildPackageDetails(pkg))
    end

    return ui.column({
        key = "pkg_" .. tostring(pkg.NM),
        gap = 4,
    }, cardChildren)
end

local function buildUpdatesTab(s)
    local allUpdates = (type(s.updates) == "table") and s.updates or {}
    local sorted = core.sortUpdates(allUpdates, isSortByRepo())
    local counts = core.countBySource(sorted)
    local compact = isCompact()

    local children = {}

    if searchOpen and #sorted > 0 then
        table.insert(
            children,
            ui.row({ gap = 6, align = "center" }, {
                ui.input({
                    key = "search_input_" .. tostring(searchInputKey),
                    value = searchQuery,
                    placeholder = "Filter by package name, repo, or description...",
                    focus = true,
                    controlSize = "sm",
                    flexGrow = 1,
                    onChange = function(val)
                        searchQuery = tostring(val or "")
                        renderPanel()
                    end,
                }),
                searchQuery ~= "" and ui.button({
                    glyph = "x",
                    variant = "ghost",
                    controlSize = "sm",
                    tooltip = "Clear filter",
                    onClick = function()
                        searchQuery = ""
                        searchInputKey += 1
                        renderPanel()
                    end,
                }) or nil,
            })
        )
    end

    -- Source filter pills when updates span sources
    if #sorted > 0 then
        local pills = {}
        local function addFilterPill(id, label, cnt)
            if id ~= "all" and cnt == 0 then
                return
            end
            local active = (sourceFilter == id)
            table.insert(
                pills,
                ui.button({
                    text = string.format("%s (%d)", label, cnt),
                    variant = active and "primary" or "secondary",
                    controlSize = "sm",
                    onClick = function()
                        sourceFilter = id
                        renderPanel()
                    end,
                })
            )
        end

        local activeSourceTypes = 0
        for _, n in pairs(counts) do
            if n > 0 then
                activeSourceTypes += 1
            end
        end
        if activeSourceTypes > 1 then
            addFilterPill("all", "All", #sorted)
            addFilterPill("arch", "Arch", counts.arch)
            addFilterPill("aur", "AUR", counts.aur)
            addFilterPill("flatpak", "Flatpak", counts.flatpak)
            addFilterPill("plugin", "Plugins", counts.plugin)
            addFilterPill("fwupd", "Firmware", counts.fwupd)
            addFilterPill("dnf", "DNF", counts.dnf)
            table.insert(children, ui.row({ gap = 4, align = "center" }, pills))
        else
            sourceFilter = "all"
        end
    end

    -- Filter updates by source + searchQuery
    local q = string.lower(core.trim(searchQuery))
    local visible = {}
    for _, pkg in ipairs(sorted) do
        local catOk = (sourceFilter == "all") or (sourceCategory(pkg) == sourceFilter)
        local qOk = true
        if q ~= "" then
            local nm = string.lower(tostring(pkg.NM or ""))
            local re = string.lower(tostring(pkg.RE or ""))
            local de = string.lower(tostring(pkg.DE or ""))
            qOk = (string.find(nm, q, 1, true) ~= nil)
                or (string.find(re, q, 1, true) ~= nil)
                or (string.find(de, q, 1, true) ~= nil)
        end
        if catOk and qOk then
            table.insert(visible, pkg)
        end
    end

    if #visible == 0 then
        local now = os.time()
        local sub = (#sorted > 0) and "No packages match your filter"
            or (
                (s.lastCheck and s.lastCheck > 0)
                and ("Last checked " .. core.formatDelta(now - s.lastCheck) .. " ago")
                or "Press Check to scan for updates"
            )
        table.insert(
            children,
            ui.column({
                gap = 8,
                padding = 28,
                align = "center",
                justify = "center",
                flexGrow = 1,
            }, {
                ui.glyph({
                    name = (#sorted > 0) and "search" or "circle-check",
                    size = 38,
                    color = "primary",
                }),
                ui.label({
                    text = (#sorted > 0) and "No matches" or "System updated",
                    fontSize = 15,
                    fontWeight = "bold",
                    color = "on_surface",
                }),
                ui.label({
                    text = sub,
                    fontSize = 11,
                    color = "on_surface_variant",
                }),
                (#sorted == 0 and not s.busy) and ui.button({
                    text = "Check for updates",
                    glyph = "refresh",
                    variant = "secondary",
                    controlSize = "sm",
                    onClick = function()
                        core.requestAction("checkUpdates")
                    end,
                }) or nil,
            })
        )
    else
        local listItems = {}
        for _, pkg in ipairs(visible) do
            table.insert(listItems, buildPackageItem(pkg, compact))
        end
        table.insert(
            children,
            ui.scroll({
                gap = compact and 3 or 6,
                flexGrow = 1,
                paddingH = 2,
                paddingV = 2,
            }, listItems)
        )
    end

    return ui.column({ gap = 8, flexGrow = 1 }, children)
end

local function buildNewsTab(s)
    local news = (type(s.news) == "table") and s.news or {}
    local unread = tonumber(s.unreadNews) or 0
    local children = {}

    table.insert(
        children,
        ui.row({ align = "center", justify = "space_between", paddingH = 2 }, {
            ui.label({
                text = unread > 0 and string.format("%d unread %s", unread, unread == 1 and "article" or "articles")
                    or "All caught up",
                fontSize = 11,
                fontWeight = "medium",
                color = unread > 0 and "primary" or "on_surface_variant",
            }),
            unread > 0 and ui.button({
                text = "Mark all read",
                glyph = "checks",
                variant = "ghost",
                controlSize = "sm",
                onClick = function()
                    core.requestAction("markAllNewsRead")
                end,
            }) or nil,
        })
    )

    if #news == 0 then
        table.insert(
            children,
            ui.column({
                gap = 8,
                padding = 28,
                align = "center",
                justify = "center",
                flexGrow = 1,
            }, {
                ui.glyph({ name = "rss", size = 36, color = "on_surface_variant" }),
                ui.label({
                    text = core.getBool("feeds_enabled", true) and "No news articles cached" or "RSS feeds are disabled",
                    fontSize = 14,
                    fontWeight = "semibold",
                    color = "on_surface",
                }),
                ui.label({
                    text = "Configure Arch, CachyOS, or custom RSS/Atom feeds in Settings.",
                    fontSize = 11,
                    color = "on_surface_variant",
                }),
                core.getBool("feeds_enabled", true) and ui.button({
                    text = "Fetch news now",
                    glyph = "refresh",
                    variant = "secondary",
                    controlSize = "sm",
                    onClick = function()
                        core.requestAction("checkUpdates")
                    end,
                }) or nil,
            })
        )
    else
        local cards = {}
        for idx, item in ipairs(news) do
            local isRead = item.removed == true
            local dateStr = (tonumber(item.timestamp) and tonumber(item.timestamp) > 0)
                    and os.date("%Y-%m-%d %H:%M", tonumber(item.timestamp))
                or ""
            local feedTitle = tostring(item.title or "News")
            local iconName = string.find(feedTitle, "Arch", 1, true) and "news"
                or string.find(feedTitle, "Cachy", 1, true) and "rss"
                or "world"

            table.insert(
                cards,
                ui.column({
                    key = "news_" .. tostring(idx) .. "_" .. tostring(item.link or ""),
                    gap = 6,
                    padding = 10,
                    radius = 10,
                    fill = "surface_container",
                    border = isRead and "outline_variant/0.20" or "primary/0.40",
                    borderWidth = 1,
                    opacity = isRead and 0.55 or 1.0,
                }, {
                    ui.row({ align = "center", justify = "space_between", gap = 8 }, {
                        ui.row({ gap = 6, align = "center", flexGrow = 1 }, {
                            ui.glyph({
                                name = iconName,
                                size = 15,
                                color = isRead and "on_surface_variant" or "primary",
                            }),
                            ui.label({
                                text = feedTitle,
                                fontSize = 11,
                                fontWeight = "bold",
                                color = isRead and "on_surface_variant" or "primary",
                                maxLines = 1,
                            }),
                        }),
                        ui.label({
                            text = dateStr,
                            fontSize = 10,
                            color = "on_surface_variant",
                        }),
                    }),
                    ui.label({
                        text = tostring(item.article or ""),
                        fontSize = 12,
                        fontWeight = isRead and "regular" or "semibold",
                        color = "on_surface",
                        maxLines = 3,
                    }),
                    ui.row({ gap = 6, align = "center", justify = "end" }, {
                        ui.button({
                            text = "Read article",
                            glyph = "external-link",
                            variant = "secondary",
                            controlSize = "sm",
                            onClick = function()
                                core.openUrl(item.link)
                                if not isRead then
                                    core.requestAction("markNewsRead", item.link)
                                end
                            end,
                        }),
                        (not isRead) and ui.button({
                            glyph = "check",
                            variant = "ghost",
                            controlSize = "sm",
                            tooltip = "Mark as read",
                            onClick = function()
                                core.requestAction("markNewsRead", item.link)
                            end,
                        }) or nil,
                    }),
                })
            )
        end

        table.insert(
            children,
            ui.scroll({
                gap = 8,
                flexGrow = 1,
                paddingH = 2,
                paddingV = 2,
            }, cards)
        )
    end

    return ui.column({ gap = 8, flexGrow = 1 }, children)
end

local function cloneRules(list)
    local copy = {}
    if type(list) ~= "table" then
        return copy
    end
    for i, r in ipairs(list) do
        copy[i] = {
            type = r.type or "name",
            value = r.value or "",
            icon = r.icon or "",
            excluded = r.excluded == true,
            important = r.important == true,
            ignore = r.ignore == true,
        }
    end
    return copy
end

local function buildRulesTab(s)
    local rules = (type(s.rules) == "table") and s.rules or {}
    local children = {}

    -- Add rule bar
    table.insert(
        children,
        ui.column({
            gap = 6,
            padding = 8,
            radius = 10,
            fill = "surface_container",
            border = "outline_variant/0.25",
            borderWidth = 1,
        }, {
            ui.row({ gap = 6, align = "center", justify = "space_between" }, {
                ui.label({
                    text = "Package Rules",
                    fontSize = 12,
                    fontWeight = "bold",
                    color = "on_surface",
                }),
                ui.button({
                    glyph = "help-circle",
                    text = "Regex Help",
                    variant = showRulesHelp and "secondary" or "ghost",
                    controlSize = "sm",
                    onClick = function()
                        showRulesHelp = not showRulesHelp
                        renderPanel()
                    end,
                }),
            }),
            ui.row({ gap = 6, align = "center" }, {
                ui.button({
                    text = newRuleType == "name" and "Name" or "Regex",
                    variant = "secondary",
                    controlSize = "sm",
                    tooltip = "Click to toggle Exact Name vs Regex match",
                    onClick = function()
                        newRuleType = (newRuleType == "name") and "regex" or "name"
                        renderPanel()
                    end,
                }),
                ui.input({
                    key = "new_rule_input_" .. tostring(newRuleInputKey),
                    value = newRuleValue,
                    placeholder = newRuleType == "name" and "Exact package name..." or "Regex (e.g. ^linux-cachyos)",
                    controlSize = "sm",
                    flexGrow = 1,
                    onChange = function(v)
                        newRuleValue = tostring(v or "")
                    end,
                    onSubmit = function(v)
                        local val = core.trim(tostring(v or newRuleValue))
                        if val ~= "" then
                            local updated = cloneRules(rules)
                            table.insert(updated, {
                                type = newRuleType,
                                value = val,
                                icon = "",
                                excluded = false,
                                important = true,
                                ignore = false,
                            })
                            newRuleValue = ""
                            newRuleInputKey += 1
                            core.requestAction("saveRules", updated)
                            renderPanel()
                        end
                    end,
                }),
                ui.button({
                    glyph = "plus",
                    variant = "primary",
                    controlSize = "sm",
                    tooltip = "Add rule",
                    onClick = function()
                        local val = core.trim(newRuleValue)
                        if val ~= "" then
                            local updated = cloneRules(rules)
                            table.insert(updated, {
                                type = newRuleType,
                                value = val,
                                icon = "",
                                excluded = false,
                                important = true,
                                ignore = false,
                            })
                            newRuleValue = ""
                            newRuleInputKey += 1
                            core.requestAction("saveRules", updated)
                            renderPanel()
                        end
                    end,
                }),
            }),
        })
    )

    if showRulesHelp then
        table.insert(
            children,
            ui.column({
                gap = 3,
                padding = 8,
                radius = 8,
                fill = "primary/0.10",
                border = "primary/0.30",
                borderWidth = 1,
            }, {
                ui.label({
                    text = "Rules apply top-to-bottom (later rules override earlier ones).",
                    fontSize = 11,
                    fontWeight = "semibold",
                    color = "on_surface",
                }),
                ui.label({
                    text = "^nvidia — starts with nvidia  •  wayland$ — ends with wayland",
                    fontSize = 10,
                    color = "on_surface_variant",
                }),
                ui.label({
                    text = ".*qt.* — contains qt  •  (ttf|font|otf) — any of ttf, font, otf",
                    fontSize = 10,
                    color = "on_surface_variant",
                }),
                ui.label({
                    text = "linux(-cachyos|-zen|-lts)?$ — kernel variants",
                    fontSize = 10,
                    color = "on_surface_variant",
                }),
                ui.label({
                    text = "Warning: Ignoring upgrades (--ignore) can cause partial upgrades.",
                    fontSize = 10,
                    color = "error",
                }),
            })
        )
    end

    if #rules == 0 then
        table.insert(
            children,
            ui.column({
                gap = 6,
                padding = 24,
                align = "center",
                justify = "center",
                flexGrow = 1,
            }, {
                ui.glyph({ name = "adjustments", size = 34, color = "on_surface_variant" }),
                ui.label({
                    text = "No rules configured",
                    fontSize = 13,
                    fontWeight = "semibold",
                    color = "on_surface",
                }),
                ui.label({
                    text = "Add a rule above or click any package in Updates to flag, ignore, or exclude it.",
                    fontSize = 11,
                    color = "on_surface_variant",
                }),
            })
        )
    else
        local ruleRows = {}
        for idx, r in ipairs(rules) do
            table.insert(
                ruleRows,
                ui.row({
                    key = "rule_" .. tostring(idx) .. "_" .. tostring(r.value),
                    gap = 6,
                    padding = 7,
                    radius = 8,
                    fill = "surface_container",
                    border = "outline_variant/0.22",
                    borderWidth = 1,
                    align = "center",
                }, {
                    ui.column({ gap = 1 }, {
                        ui.button({
                            glyph = "arrow-up",
                            variant = "ghost",
                            controlSize = "sm",
                            enabled = idx > 1,
                            tooltip = "Move up",
                            onClick = function()
                                local updated = cloneRules(rules)
                                updated[idx], updated[idx - 1] = updated[idx - 1], updated[idx]
                                core.requestAction("saveRules", updated)
                            end,
                        }),
                        ui.button({
                            glyph = "arrow-down",
                            variant = "ghost",
                            controlSize = "sm",
                            enabled = idx < #rules,
                            tooltip = "Move down",
                            onClick = function()
                                local updated = cloneRules(rules)
                                updated[idx], updated[idx + 1] = updated[idx + 1], updated[idx]
                                core.requestAction("saveRules", updated)
                            end,
                        }),
                    }),
                    ui.column({ gap = 2, flexGrow = 1 }, {
                        ui.row({ gap = 5, align = "center" }, {
                            buildChip(
                                r.type == "regex" and "REGEX" or "NAME",
                                r.type == "regex" and "tertiary/0.20" or "primary/0.16",
                                r.type == "regex" and "tertiary" or "primary"
                            ),
                            ui.label({
                                text = tostring(r.value or ""),
                                fontSize = 12,
                                fontWeight = "semibold",
                                color = "on_surface",
                                maxLines = 1,
                            }),
                        }),
                    }),
                    ui.button({
                        glyph = r.important and "flag-filled" or "flag",
                        variant = r.important and "destructive" or "ghost",
                        controlSize = "sm",
                        tooltip = "Important (pin to top & highlight)",
                        onClick = function()
                            local updated = cloneRules(rules)
                            updated[idx].important = not updated[idx].important
                            core.requestAction("saveRules", updated)
                        end,
                    }),
                    ui.button({
                        glyph = r.excluded and "eye-off" or "eye",
                        variant = r.excluded and "secondary" or "ghost",
                        controlSize = "sm",
                        tooltip = r.excluded and "Excluded from list" or "Visible in list",
                        onClick = function()
                            local updated = cloneRules(rules)
                            updated[idx].excluded = not updated[idx].excluded
                            core.requestAction("saveRules", updated)
                        end,
                    }),
                    ui.button({
                        glyph = "ban",
                        variant = r.ignore and "destructive" or "ghost",
                        controlSize = "sm",
                        enabled = (r.type ~= "regex"),
                        tooltip = "Ignore during upgrade (--ignore, exact name only)",
                        onClick = function()
                            local updated = cloneRules(rules)
                            updated[idx].ignore = not updated[idx].ignore
                            core.requestAction("saveRules", updated)
                        end,
                    }),
                    ui.button({
                        glyph = "trash",
                        variant = "ghost",
                        controlSize = "sm",
                        tooltip = "Remove rule",
                        onClick = function()
                            local updated = cloneRules(rules)
                            table.remove(updated, idx)
                            core.requestAction("saveRules", updated)
                        end,
                    }),
                })
            )
        end

        table.insert(
            children,
            ui.scroll({
                gap = 5,
                flexGrow = 1,
                paddingH = 2,
                paddingV = 2,
            }, ruleRows)
        )
    end

    return ui.column({ gap = 8, flexGrow = 1 }, children)
end

renderPanel = function()
    if not panelOpen then
        return
    end

    local s = snapshot or {
        updates = {},
        count = 0,
        news = {},
        unreadNews = 0,
        rules = {},
        errors = {},
        busy = false,
        upgrading = false,
        paused = false,
        online = true,
        statusMsg = "Initializing...",
        statusIcon = core.ARCH_GLYPH,
    }

    local count = tonumber(s.count) or 0
    local unreadNews = tonumber(s.unreadNews) or 0
    local rulesCount = type(s.rules) == "table" and #s.rules or 0
    local errors = type(s.errors) == "table" and s.errors or {}
    local isBusy = s.busy == true
    local isUpgrading = s.upgrading == true
    local isPaused = s.paused == true
    local hasErrors = (not isBusy) and (#errors > 0)
    local checkMode = core.getString("check_mode", "interval")

    -- Top toolbar buttons
    local toolbarButtons = {}
    if activeTab == "updates" and count > 0 then
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "search",
                variant = searchOpen and "primary" or "outline",
                controlSize = "sm",
                tooltip = "Filter by package name",
                onClick = function()
                    searchOpen = not searchOpen
                    if not searchOpen then
                        searchQuery = ""
                        searchInputKey += 1
                    end
                    renderPanel()
                end,
            })
        )
    end

    if checkMode ~= "manual" and not isBusy then
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = isPaused and "player-play" or "player-pause",
                variant = isPaused and "destructive" or "outline",
                controlSize = "sm",
                tooltip = isPaused and "Resume automatic checks" or "Pause automatic checks",
                onClick = function()
                    core.requestAction("switchScheduler")
                end,
            })
        )
    end

    if activeTab == "updates" and count > 0 and not isBusy then
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "arrows-sort",
                variant = isSortByRepo() and "secondary" or "outline",
                controlSize = "sm",
                tooltip = isSortByRepo() and "Sorted by repository (click for alphabetical)"
                    or "Sorted alphabetically (click for repository)",
                onClick = function()
                    sortByRepoOverride = not isSortByRepo()
                    renderPanel()
                end,
            })
        )
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = isCompact() and "layout-list" or "list",
                variant = "outline",
                controlSize = "sm",
                tooltip = isCompact() and "Switch to Extended view" or "Switch to Compact view",
                onClick = function()
                    compactMode = not isCompact()
                    renderPanel()
                end,
            })
        )
    end

    if not isBusy then
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "folder",
                variant = "outline",
                controlSize = "sm",
                tooltip = "Open Yazi",
                onClick = function()
                    core.requestAction("yazi")
                    panel.close()
                end,
            })
        )
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "packages",
                variant = "outline",
                controlSize = "sm",
                tooltip = "Open GlazePKG (gpk)",
                onClick = function()
                    core.requestAction("glazepkg")
                    panel.close()
                end,
            })
        )
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "building-store",
                variant = "outline",
                controlSize = "sm",
                tooltip = "Open Plaza",
                onClick = function()
                    core.requestAction("plaza")
                    panel.close()
                end,
            })
        )
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "tools",
                variant = "outline",
                controlSize = "sm",
                tooltip = "Open Package Management TUI",
                onClick = function()
                    core.requestAction("management")
                    panel.close()
                end,
            })
        )
    end

    if not isBusy and count > 0 then
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = "download",
                variant = "primary",
                controlSize = "sm",
                tooltip = "Full system upgrade (right-click to pick source)",
                onClick = function()
                    core.requestAction("upgradeSystem")
                    panel.close()
                end,
                onRightClick = function()
                    buildUpgradeContextMenu(s)
                end,
            })
        )
    end

    if not isUpgrading then
        table.insert(
            toolbarButtons,
            ui.button({
                glyph = isBusy and "player-stop" or "refresh",
                variant = isBusy and "destructive" or "secondary",
                controlSize = "sm",
                tooltip = isBusy and "Stop checking"
                    or (activeTab == "audit" and "Check security advisories now" or "Check updates now"),
                onClick = function()
                    if isBusy then
                        core.requestAction("stopCheck")
                    elseif activeTab == "audit" then
                        core.requestAuditCheck()
                    else
                        core.requestAction("checkUpdates")
                    end
                end,
            })
        )
    end

    table.insert(
        toolbarButtons,
        ui.button({
            glyph = "settings",
            variant = "outline",
            controlSize = "sm",
            tooltip = "Open Apdatifier Pro settings",
            onClick = function()
                core.openPluginSettings()
                panel.close()
            end,
        })
    )

    local headerIconName = s.statusIcon or core.ARCH_GLYPH
    local headerIconNode = (headerIconName == core.ARCH_GLYPH and not hasErrors)
        and ui.image({
            path = core.ARCH_ICON_PATH,
            width = 20,
            height = 20,
            fit = "contain",
        })
        or ui.glyph({
            name = (headerIconName == core.ARCH_GLYPH) and "package" or headerIconName,
            size = 18,
            color = hasErrors and "error" or (isUpgrading and "tertiary" or "primary"),
        })

    -- Header bar
    local headerNode = ui.row({
        align = "center",
        justify = "space_between",
        gap = 8,
    }, {
        ui.row({ gap = 7, align = "center", flexGrow = 1 }, {
            headerIconNode,
            ui.column({ gap = 0, flexGrow = 1 }, {
                ui.label({
                    text = tostring(s.statusMsg or "Apdatifier Pro"),
                    fontSize = 13,
                    fontWeight = "bold",
                    color = "on_surface",
                    maxLines = 1,
                }),
                (s.paused or s.metered) and ui.label({
                    text = s.paused and "Auto-check paused" or "Metered connection",
                    fontSize = 10,
                    color = "tertiary",
                }) or nil,
            }),
        }),
        ui.row({ gap = 3, align = "center" }, toolbarButtons),
    })

    -- Body content
    local bodyNodes = { headerNode }

    if isBusy then
        table.insert(
            bodyNodes,
            ui.progress({
                progress = isUpgrading and 0.65 or 0.4,
                fill = isUpgrading and "tertiary" or "primary",
                track = "on_surface/0.14",
                height = 3,
                radius = 2,
            })
        )
    else
        table.insert(
            bodyNodes,
            ui.separator({
                thickness = 1,
                color = "outline_variant/0.30",
                orientation = "horizontal",
            })
        )
    end

    if s.online == false then
        table.insert(
            bodyNodes,
            ui.row({
                gap = 8,
                padding = 8,
                radius = 8,
                fill = "error/0.15",
                border = "error/0.40",
                borderWidth = 1,
                align = "center",
            }, {
                ui.glyph({ name = "wifi-off", size = 15, color = "error" }),
                ui.label({
                    text = "No internet connection",
                    fontSize = 12,
                    fontWeight = "semibold",
                    color = "error",
                }),
            })
        )
    end

    if hasErrors then
        local errRows = {}
        local hasRepoMirrorError = false
        for idx, e in ipairs(errors) do
            local src = (e.type and e.type ~= "") and tostring(e.type) or "error"
            local msgStr = tostring(e.message or "Unknown error")
            if src == "repositories" and (string.find(string.lower(msgStr), "signature", 1, true) or string.find(string.lower(msgStr), "synchronize", 1, true) or string.find(string.lower(msgStr), "corrupted", 1, true)) then
                hasRepoMirrorError = true
            end
            table.insert(
                errRows,
                ui.column({
                    key = "err_" .. tostring(idx),
                    gap = 2,
                    padding = 6,
                    radius = 6,
                    fill = "surface_container",
                }, {
                    ui.row({ gap = 6, align = "center" }, {
                        buildChip(src, "error/0.20", "error"),
                        e.code and ui.label({
                            text = "exit " .. tostring(e.code),
                            fontSize = 10,
                            color = "on_surface_variant",
                        }) or nil,
                    }),
                    ui.label({
                        text = msgStr,
                        fontSize = 11,
                        color = "on_surface",
                    }),
                })
            )
        end
        local errActions = {}
        if hasRepoMirrorError then
            table.insert(
                errActions,
                ui.button({
                    text = "Refresh Mirrors",
                    glyph = "server",
                    variant = "primary",
                    controlSize = "sm",
                    tooltip = "Run mirrorlist refresh (cachyos-rate-mirrors) in terminal",
                    onClick = function()
                        core.requestAction("upgradePart", "mirrors")
                        panel.close()
                    end,
                })
            )
        end
        table.insert(
            errActions,
            ui.button({
                text = "Dismiss",
                glyph = "check",
                variant = "secondary",
                controlSize = "sm",
                onClick = function()
                    core.requestAction("dismissErrors")
                end,
            })
        )
        table.insert(
            bodyNodes,
            ui.column({
                gap = 8,
                padding = 10,
                radius = 10,
                fill = "error/0.12",
                border = "error/0.40",
                borderWidth = 1,
            }, {
                ui.row({ align = "center", justify = "space_between" }, {
                    ui.row({ gap = 6, align = "center" }, {
                        ui.glyph({ name = "alert-triangle", size = 16, color = "error" }),
                        ui.label({
                            text = string.format("%d %s occurred", #errors, #errors == 1 and "error" or "errors"),
                            fontSize = 12,
                            fontWeight = "bold",
                            color = "error",
                        }),
                    }),
                    ui.row({ gap = 4, align = "center" }, errActions),
                }),
                ui.scroll({
                    gap = 5,
                    height = 120,
                }, errRows),
            })
        )
    end

    if activeTab == "updates" then
        table.insert(bodyNodes, buildUpdatesTab(s))
    elseif activeTab == "audit" then
        table.insert(bodyNodes, buildAuditTab(auditSnapshot, isUpgrading))
    elseif activeTab == "news" then
        table.insert(bodyNodes, buildNewsTab(s))
    else
        table.insert(bodyNodes, buildRulesTab(s))
    end

    -- Bottom Tab Bar: Updates | Audit | News | Rules
    table.insert(
        bodyNodes,
        ui.separator({
            thickness = 1,
            color = "outline_variant/0.30",
            orientation = "horizontal",
        })
    )

    local auditEnabled = (auditSnapshot == nil) or (auditSnapshot.enabled ~= false)
    local auditCount = (auditEnabled and type(auditSnapshot) == "table") and (tonumber(auditSnapshot.total) or 0) or 0
    local auditSev = (auditEnabled and type(auditSnapshot) == "table") and auditSnapshot.severity or nil
    local auditTabVariant = "outline"
    if activeTab == "audit" then
        auditTabVariant = "primary"
    elseif auditCount > 0 then
        if auditSev == "critical" or auditSev == "high" then
            auditTabVariant = "destructive"
        else
            auditTabVariant = "secondary"
        end
    end

    local tabButtons = {
        -- Buttons take no fill, so a green row shades UPD; stronger when its tab is open.
        ui.row({
            fill = (activeTab == "updates") and "#22c55e99" or "#22c55e40",
            border = "#22c55e",
            borderWidth = 1,
            radius = 6,
            flexGrow = 1,
            align = "center",
        }, {
            ui.button({
                text = "UPD",
                glyph = "package",
                variant = "ghost",
                controlSize = "sm",
                flexGrow = 1,
                onClick = function()
                    activeTab = "updates"
                    renderPanel()
                end,
            }),
        }),
        ui.button({
            text = tostring(auditCount),
            glyph = auditHeaderGlyph(auditSnapshot),
            variant = auditTabVariant,
            controlSize = "sm",
            tooltip = "Open Arch Security Audit",
            flexGrow = 1,
            onClick = function()
                activeTab = "audit"
                searchOpen = false
                renderPanel()
            end,
        }),
        ui.button({
            text = "LSR",
            glyph = "history",
            variant = "primary",
            controlSize = "sm",
            tooltip = "Limine Snapper Restore: restore a system snapshot",
            flexGrow = 1,
            onClick = function()
                noctalia.runAsync({ "setsid", "-f", "limine-snapper-restore" })
                noctalia.togglePanel(core.PANEL_ID)
            end,
        }),
        ui.button({
            text = unreadNews > 0 and string.format("News (%d)", unreadNews) or "News",
            glyph = "rss",
            variant = (activeTab == "news") and "primary" or (unreadNews > 0 and "secondary" or "outline"),
            controlSize = "sm",
            flexGrow = 1,
            onClick = function()
                activeTab = "news"
                searchOpen = false
                renderPanel()
            end,
        }),
        ui.button({
            text = rulesCount > 0 and string.format("Rules (%d)", rulesCount) or "Rules",
            glyph = "adjustments",
            variant = (activeTab == "rules") and "primary" or "outline",
            controlSize = "sm",
            flexGrow = 1,
            onClick = function()
                activeTab = "rules"
                searchOpen = false
                renderPanel()
            end,
        }),
    }

    table.insert(bodyNodes, ui.row({ gap = 4, align = "center" }, tabButtons))

    panel.render(
        ui.column({
            gap = 8,
            padding = 4,
            height = 560,
        }, bodyNodes)
    )
end

noctalia.state.watch("snapshot", function(val)
    snapshot = val
    renderPanel()
end)

noctalia.state.watch(core.AUDIT_STATE_KEY, function(val)
    if type(val) == "table" then
        auditSnapshot = val
        renderPanel()
    end
end)

function onOpen()
    panelOpen = true
    auditSnapshot = noctalia.state.get(core.AUDIT_STATE_KEY) or auditSnapshot
    panel.setWantsSecondTicks(true)
    renderPanel()
end

function onClose()
    panelOpen = false
end

function update()
    if auditFlash ~= nil and (os.time() - auditFlashAt) >= 2 then
        auditFlash = nil
        if panelOpen then
            renderPanel()
        end
    end
end

function onConfigChanged()
    compactMode = nil
    sortByRepoOverride = nil
    renderPanel()
end
