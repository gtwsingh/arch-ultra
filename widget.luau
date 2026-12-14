--!nonstrict

local core = require("./lib/core.luau")

local snapshot = noctalia.state.get("snapshot")
local lastScrollAt = 0
local renderWidget

local function buildTooltip(s)
    local lines = {}
    if not s then
        return "Apdatifier Pro\nInitializing..."
    end

    if s.paused then
        table.insert(lines, "Apdatifier Pro — Auto check paused")
    elseif s.upgrading then
        table.insert(lines, "Apdatifier Pro — Upgrade in progress...")
    elseif s.busy then
        table.insert(lines, "Apdatifier Pro — " .. tostring(s.statusMsg or "Checking..."))
    elseif type(s.errors) == "table" and #s.errors > 0 then
        table.insert(lines, string.format("Apdatifier Pro — %d %s occurred", #s.errors, #s.errors == 1 and "error" or "errors"))
    elseif (s.count or 0) > 0 then
        table.insert(lines, string.format("Apdatifier Pro — %d %s pending", s.count, s.count == 1 and "update" or "updates"))
    else
        table.insert(lines, "Apdatifier Pro — System updated")
    end

    if (s.count or 0) > 0 and type(s.updates) == "table" then
        local c = core.countBySource(s.updates)
        local parts = {}
        if c.arch > 0 then
            table.insert(parts, "Arch: " .. tostring(c.arch))
        end
        if c.aur > 0 then
            table.insert(parts, "AUR: " .. tostring(c.aur))
        end
        if c.flatpak > 0 then
            table.insert(parts, "Flatpak: " .. tostring(c.flatpak))
        end
        if c.plugin > 0 then
            table.insert(parts, "Plugins: " .. tostring(c.plugin))
        end
        if c.fwupd > 0 then
            table.insert(parts, "Firmware: " .. tostring(c.fwupd))
        end
        if c.dnf > 0 then
            table.insert(parts, "DNF: " .. tostring(c.dnf))
        end
        if #parts > 0 then
            table.insert(lines, table.concat(parts, "  •  "))
        end
    end

    if (s.unreadNews or 0) > 0 then
        table.insert(lines, string.format("Unread news: %d", s.unreadNews))
    end

    local now = os.time()
    if s.lastCheck and s.lastCheck > 0 then
        table.insert(lines, "Last check: " .. core.formatDelta(now - s.lastCheck) .. " ago")
    end
    if not s.paused and s.nextCheck and s.nextCheck > now then
        table.insert(lines, "Next check in: " .. core.formatDelta(s.nextCheck - now))
    end

    return table.concat(lines, "\n")
end

renderWidget = function()
    local s = snapshot or {
        count = 0,
        unreadNews = 0,
        busy = false,
        upgrading = false,
        paused = false,
        errors = {},
        online = true,
    }

    local useArchEmblem = core.getBool("use_arch_emblem", true)
    local barIcon = core.getString("bar_icon", "package")
    local counterMode = core.getString("counter_mode", "side")
    local sidePos = core.getString("counter_side_position", "right")
    local hidePolicy = core.getInt("hide_icon_policy", 0, 0, 100)
    local showUpdatedBadge = core.getBool("show_updated_badge", true)
    local showPauseBadge = core.getBool("show_pause_badge", true)

    local count = tonumber(s.count) or 0
    local hasError = (not s.busy) and type(s.errors) == "table" and (#s.errors > 0)
    local isBusy = s.busy == true
    local isUpgrading = s.upgrading == true
    local isPaused = s.paused == true
    local isOffline = s.online == false

    local vertical = barWidget.isVertical()
    local tooltip = buildTooltip(s)

    local glyphName = barIcon
    local glyphColor = "on_surface"
    local showEmblemImage = useArchEmblem
    if isUpgrading then
        glyphName = "terminal-2"
        glyphColor = "tertiary"
        showEmblemImage = false
    elseif isBusy then
        glyphName = "refresh"
        glyphColor = "primary"
        showEmblemImage = false
    elseif hasError then
        glyphName = "alert-triangle"
        glyphColor = "error"
        showEmblemImage = false
    elseif isOffline then
        glyphName = "wifi-off"
        glyphColor = "on_surface_variant"
        showEmblemImage = false
    elseif count > 0 then
        glyphColor = "primary"
    end

    local dimmed = (hidePolicy > 0) and (count < hidePolicy) and (not isBusy) and (not hasError) and (not isUpgrading)
    local rootOpacity = dimmed and 0.45 or 1.0

    local iconNode
    if showEmblemImage then
        iconNode = ui.image({
            path = core.ARCH_ICON_PATH,
            width = vertical and 18 or 18,
            height = vertical and 18 or 18,
            fit = "contain",
        })
    else
        iconNode = ui.glyph({
            name = glyphName,
            size = vertical and 16 or 15,
            color = glyphColor,
        })
    end

    local badgeNode = nil
    if isBusy then
        badgeNode = ui.label({
            text = isUpgrading and "↑" or "…",
            fontSize = 10,
            fontWeight = "bold",
            color = isUpgrading and "tertiary" or "primary",
        })
    elseif hasError then
        badgeNode = ui.row({
            paddingH = 4,
            paddingV = 1,
            radius = 8,
            fill = "error",
            align = "center",
            justify = "center",
        }, {
            ui.label({
                text = "!",
                fontSize = 9,
                fontWeight = "bold",
                color = "on_error",
            }),
        })
    elseif count > 0 and counterMode ~= "disabled" then
        if counterMode == "badge" then
            badgeNode = ui.row({
                paddingH = 5,
                paddingV = 1,
                radius = 8,
                fill = "primary",
                align = "center",
                justify = "center",
            }, {
                ui.label({
                    text = tostring(count),
                    fontSize = 10,
                    fontWeight = "bold",
                    color = "on_primary",
                }),
            })
        else
            badgeNode = ui.label({
                text = tostring(count),
                fontSize = 11,
                fontWeight = "semibold",
                color = "on_surface",
            })
        end
    elseif count == 0 and showUpdatedBadge and not isOffline then
        badgeNode = ui.glyph({
            name = "circle-check",
            size = 11,
            color = "primary",
        })
    end

    local pauseNode = nil
    if isPaused and showPauseBadge and not isBusy then
        pauseNode = ui.glyph({
            name = "player-pause",
            size = 11,
            color = "tertiary",
        })
    end

    local children = {}
    if not vertical and counterMode == "side" and sidePos == "left" and badgeNode then
        table.insert(children, badgeNode)
        table.insert(children, iconNode)
    else
        table.insert(children, iconNode)
        if badgeNode then
            table.insert(children, badgeNode)
        end
    end

    if pauseNode then
        table.insert(children, pauseNode)
    end

    if vertical then
        barWidget.render(
            ui.column({
                gap = 2,
                paddingV = 2,
                paddingH = 2,
                align = "center",
                justify = "center",
                opacity = rootOpacity,
                tooltip = tooltip,
            }, children)
        )
    else
        barWidget.render(
            ui.row({
                gap = 4,
                paddingH = 4,
                paddingV = 2,
                align = "center",
                justify = "center",
                opacity = rootOpacity,
                tooltip = tooltip,
            }, children)
        )
    end
end

noctalia.state.watch("snapshot", function(val)
    snapshot = val
    renderWidget()
end)

function update()
    noctalia.setUpdateInterval(30000)
    renderWidget()
end

function onConfigChanged()
    renderWidget()
end

function onClick()
    noctalia.togglePanel(core.PANEL_ID)
end

function onMiddleClick()
    core.dispatchNamedAction(core.getString("middle_action", "upgradeSystem"))
end

function onRightClick()
    core.dispatchNamedAction(core.getString("right_action", "checkUpdates"))
end

function onScroll(axis, steps)
    if axis and axis ~= "vertical" then
        return
    end
    local now = os.clock()
    if (now - lastScrollAt) < 0.45 then
        return
    end
    lastScrollAt = now

    local s = tonumber(steps) or 0
    if s > 0 then
        core.dispatchNamedAction(core.getString("scroll_up_action", "switchScheduler"))
    elseif s < 0 then
        core.dispatchNamedAction(core.getString("scroll_down_action", "management"))
    end
end
