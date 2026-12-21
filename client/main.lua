local emotes = {}
local active = { name = nil, props = {}, controls = nil, syncPartner = nil }
local menuOpen = false
local lastEmote = nil
local activeWalkClip = nil
local activeWalkName = 'default'
local cancelHintId = nil
local cancelMonitorRunning = false
local MENU_APP_ID = 'kora_emotemenu:menu'
local appSelection

local function notify(message, kind)
    Kora.bridge.sendNotify({ title = Kora.lang('title.emotes'), message = message, type = kind or 'info' })
end

for name, emote in pairs(KoraEEmotes) do
    emotes[name] = Kora.util.deepClone(emote)
end

local function setState(key, value)
    LocalPlayer.state:set(('kora_emotemenu:%s'):format(key), value, true)
end

-- `koraCuffed` is the replicated bag kora_police's server writes; the other two are
-- the keys third-party cuff scripts use. A cuffed player can neither start an emote
-- nor keep one: the cancel monitor below stops a running emote on the next frame.
local function canUse()
    local state = LocalPlayer.state
    if state.isDead or state.dead then
        return false
    end
    if Config.blockWhenCuffed ~= false and (state.koraCuffed or state.isCuffed or state.handcuffed) then
        return false
    end
    return true
end

local function clearProps(props)
    for _, prop in ipairs(props or active.props) do
        if DoesEntityExist(prop) then
            DetachEntity(prop, true, false)
            DeleteEntity(prop)
        end
    end
end

-- Config.propOverrides[emoteName].prop / .proptwo is merged over the shared prop data.
local function getPropConfig(name, slot)
    local config = emotes[name][slot]
    local override = Config.propOverrides and Config.propOverrides[name] and Config.propOverrides[name][slot]
    if not config or not override then
        return config
    end
    local merged = {}
    for key, value in pairs(config) do
        merged[key] = value
    end
    for key, value in pairs(override) do
        merged[key] = value
    end
    return merged
end

-- Props use ped bone ids (GetPedBoneIndex), which is also what the emote maker saves.
-- Known bone names are mapped to ids because MP peds do not expose PH_* names to
-- GetEntityBoneIndexByName.
local function attachProp(ped, config)
    local bone = config.bone
    if type(bone) == 'string' and KoraEBoneNames[bone] then
        bone = KoraEBoneNames[bone]
    end
    local boneIndex = type(bone) == 'number' and GetPedBoneIndex(ped, bone) or GetEntityBoneIndexByName(ped, bone)
    if boneIndex == -1 then
        return false, Kora.lang('error.bone_missing', tostring(bone))
    end

    local offset, rotation, options = config.offset or {}, config.rotation or {}, config.options or {}
    local prop
    local loaded, err = Kora.stream.loadModel(config.model, function(hash)
        local created = CreateObjectNoOffset(hash, 0.0, 0.0, 0.0, false, false, false)
        if created == 0 or not DoesEntityExist(created) then
            return
        end
        AttachEntityToEntity(
            created,
            ped,
            boneIndex,
            offset.x or 0.0,
            offset.y or 0.0,
            offset.z or 0.0,
            rotation.x or 0.0,
            rotation.y or 0.0,
            rotation.z or 0.0,
            true,
            options.softPin ~= false,
            options.collision == true,
            true,
            options.vertexIndex or 1,
            options.fixedRot ~= false
        )
        prop = created
    end)
    if not loaded then
        return false, err
    end
    if not prop then
        return false, Kora.lang('error.prop_create_failed')
    end
    return prop
end

local function inVehicle(ped)
    return IsPedInAnyVehicle(ped, true)
end

-- Never ClearPedTasksImmediately in a vehicle: it removes the ped from its seat.
local function clearPedAnim(ped)
    if inVehicle(ped) then
        Kora.anim.stop(ped)
        ClearPedSecondaryTask(ped)
    else
        Kora.anim.clear(ped, true)
    end
end

-- Returns an error message when this emote cannot be used from a vehicle seat.
local function vehicleRefusal(name, emote)
    if not inVehicle(PlayerPedId()) then
        return nil
    end
    local vehicle = Config.vehicle or {}
    if vehicle.allowEmotes == false then
        return Kora.lang('error.emotes_disabled_in_vehicle')
    end
    if emote.type == 'scenario' or emote.standing then
        return Kora.lang('error.emote_unavailable_in_vehicle')
    end
    for _, blocked in ipairs(vehicle.blockedInVehicle or {}) do
        if blocked == name then
            return Kora.lang('error.emote_unavailable_in_vehicle')
        end
    end
    return nil
end

local function hideCancelHint()
    if not cancelHintId then
        return
    end
    local id = cancelHintId
    cancelHintId = nil
    if Kora.textui then
        Kora.bridge.hideText(id)
    end
end

-- Only emotes that do not stop by themselves need a reminder.
local function needsCancelHint(emote)
    if emote.type == 'scenario' or emote.prop or emote.proptwo then
        return true
    end
    return (emote.flag or 49) & 1 == 1 and not emote.duration
end

local function cancelKeyLabel()
    local ok, value = pcall(GetControlInstructionalButton, 0, Config.cancelControl, true)
    if ok and type(value) == 'string' and value ~= '' then
        return (value:gsub('^[bt]_', '', 1))
    end
    return tostring(Config.cancelControl)
end

local function showCancelHint(name, emote)
    hideCancelHint()
    local hint = Config.cancelHint
    if not hint or hint.enabled == false or not Kora.textui or not needsCancelHint(emote) then
        return
    end
    local ok, id = pcall(
        Kora.bridge.drawText,
        hint.text or Kora.lang('ui.cancel_emote'),
        { key = cancelKeyLabel(), position = hint.position }
    )
    if ok then
        cancelHintId = id
    end
end

local function cancelEmote(silent, skipSyncNotice)
    local wasActive = active.name ~= nil
    hideCancelHint()
    local previous = active
    if previous.controls then
        Kora.controls.release(previous.controls)
    end
    clearProps(previous.props)
    active = { name = nil, props = {}, controls = nil, syncPartner = nil }
    local ped = PlayerPedId()
    if DoesEntityExist(ped) then
        clearPedAnim(ped)
    end
    setState('active', false)
    if previous.syncPartner and not skipSyncNotice then
        TriggerServerEvent('kora_emotemenu:server:cancelSync')
    end
    if wasActive and not silent then
        notify(Kora.lang('success.emote_cancelled'))
    end
    return wasActive
end

local function startCancelMonitor()
    if cancelMonitorRunning then
        return
    end
    cancelMonitorRunning = true
    CreateThread(function()
        -- `managed` emotes (playProgressEmote) are stopped by their caller, so a monitor
        -- left over from a replaced menu emote must not keep watching them.
        while active.name and not active.managed do
            if not canUse() or IsControlJustPressed(0, Config.cancelControl) or IsPedRagdoll(PlayerPedId()) then
                cancelEmote(true)
            end
            Wait(0)
        end
        cancelMonitorRunning = false
    end)
end

-- Walking, strafing and sprint/jump are the movement controls hands up may leave enabled.
local MOVEMENT_CONTROLS =
    { [21] = true, [22] = true, [30] = true, [31] = true, [32] = true, [33] = true, [34] = true, [35] = true }

local function blockedControlsFor(emote)
    if not (emote.handsUp and Config.handsUpAllowMovement ~= false) then
        return Config.blockedControls
    end
    local controls = {}
    for _, control in ipairs(Config.blockedControls) do
        if not MOVEMENT_CONTROLS[control] then
            controls[#controls + 1] = control
        end
    end
    return controls
end

-- opts.noCancelUi skips the cancel hint and the cancel monitor; the caller owns the
-- emote's lifetime and stops it itself (see playProgressEmote below).
local function playLocal(name, opts)
    local emote = emotes[name]
    if not emote then
        return false, Kora.lang('error.emote_not_registered')
    end
    if not canUse() then
        return false, Kora.lang('error.cannot_use_emotes')
    end

    local refusal = vehicleRefusal(name, emote)
    if refusal then
        return false, refusal
    end

    cancelEmote(true)
    local ped = PlayerPedId()
    local played, err
    if emote.type == 'scenario' then
        Kora.anim.playScenario(ped, emote.scenario, emote.enterVehicle)
        played = true
    elseif emote.type == 'anim' then
        local handle
        local flag = emote.flag or 49
        if inVehicle(ped) and (Config.vehicle or {}).upperBodyOnly ~= false then
            -- 48 = upper body + secondary task, 49 adds loop; keeps the legs seated.
            flag = (flag & 1 == 1) and 49 or 48
        end
        handle, err = Kora.anim.play(ped, emote.dict, emote.clip, { flag = flag, duration = emote.duration })
        played = handle ~= false
    else
        return false, Kora.lang('error.unknown_emote_type')
    end
    if not played then
        return false, err or Kora.lang('error.animation_load_failed')
    end

    active.name = name
    active.managed = opts and opts.noCancelUi == true or nil
    if emote.blockMovement then
        active.controls = Kora.controls.acquire(blockedControlsFor(emote), { disablePlayerFiring = true })
    end
    for _, slot in ipairs({ 'prop', 'proptwo' }) do
        local config = getPropConfig(name, slot)
        if config then
            local prop, propErr = attachProp(ped, config)
            if not prop then
                cancelEmote(true)
                return false, propErr or Kora.lang('error.prop_create_failed')
            end
            active.props[#active.props + 1] = prop
        end
    end
    setState('active', name)
    setState('last', name)
    lastEmote = name
    if not (opts and opts.noCancelUi) then
        showCancelHint(name, emote)
        startCancelMonitor()
    end
    return true
end

local function findClosestPlayer()
    local player, distance
    local localCoords = GetEntityCoords(PlayerPedId())
    for _, candidate in ipairs(GetActivePlayers()) do
        if candidate ~= PlayerId() then
            local targetPed = GetPlayerPed(candidate)
            if DoesEntityExist(targetPed) then
                local candidateDistance = #(GetEntityCoords(targetPed) - localCoords)
                if candidateDistance <= Config.syncDistance and (not distance or candidateDistance < distance) then
                    player, distance = candidate, candidateDistance
                end
            end
        end
    end
    return player
end

local function playEmote(name)
    local emote = emotes[name]
    if not emote then
        return false, Kora.lang('error.emote_not_registered')
    end
    if not emote.sync then
        return playLocal(name)
    end
    if not canUse() then
        return false, Kora.lang('error.cannot_use_emotes')
    end
    local refusal = vehicleRefusal(name, emote)
    if refusal then
        return false, refusal
    end
    local target = findClosestPlayer()
    if not target then
        return false, Kora.lang('error.sync_too_far', Config.syncDistance)
    end
    TriggerServerEvent('kora_emotemenu:server:sync', GetPlayerServerId(target), name)
    return true
end

local function setWalk(name, quiet)
    local walk = Config.walks[name]
    if not walk then
        return false, Kora.lang('error.walk_not_configured')
    end
    local ped = PlayerPedId()
    if not quiet and inVehicle(ped) and (Config.vehicle or {}).upperBodyOnly ~= false then
        return false, Kora.lang('error.walk_in_vehicle')
    end
    if walk.clipset then
        local loaded, err = Kora.stream.loadClipSet(walk.clipset)
        if not loaded then
            return false, err or Kora.lang('error.walk_load_failed')
        end
        if activeWalkClip and activeWalkClip ~= walk.clipset then
            RemoveClipSet(activeWalkClip)
        end
        SetPedMovementClipset(ped, walk.clipset, 0.25)
        activeWalkClip = walk.clipset
    else
        ResetPedMovementClipset(ped, 0.25)
        if activeWalkClip then
            RemoveClipSet(activeWalkClip)
        end
        activeWalkClip = nil
    end
    activeWalkName = name
    setState('walk', name)
    if Config.persistAppearance then
        SetResourceKvp('walk', name)
    end
    if not quiet then
        notify(Kora.lang('success.walk_style', walk.label))
    end
    return true
end

local EXPRESSION_DICTS = { male = 'facials@gen_male@base', female = 'facials@gen_female@base' }
local EXPRESSION_STATE = 'kora_emotemenu:expression'
local activeExpression = nil -- nil means no override
local activeExpressionName = 'default' -- the menu entry last chosen, including entries without an anim
local remoteExpressions = {} -- [serverId] = { ped = handle, name = expression }
local noticeTimes = {} -- ['serverId:name'] = game timer of the last notice
local expressionLoopRunning = false

local function expressionAnim(name)
    local expression = name and Config.expressions[name]
    return expression and expression.anim
end

-- Facial moods are clips in the facials@gen_* dictionaries, which must be loaded for the
-- override to show. The override itself takes the clip name and no dictionary.
local function applyExpression(ped, name)
    local anim = expressionAnim(name)
    if not anim then
        ClearFacialIdleAnimOverride(ped)
        return
    end
    local dict = IsPedMale(ped) and EXPRESSION_DICTS.male or EXPRESSION_DICTS.female
    Kora.stream.loadAnimDict(dict, nil, { timeout = 2000 })
    SetFacialIdleAnimOverride(ped, anim, 0)
end

local function expressionNoticeName(serverId)
    local name
    if Kora.player and Kora.player.getCharacterName then
        local ok, value = pcall(Kora.player.getCharacterName, serverId)
        if ok then
            name = value
        end
    end
    if not name or name == '' then
        name = Player(serverId).state.characterName
    end
    if type(name) ~= 'string' or name == '' then
        return Kora.lang('ui.someone')
    end
    return name
end

local function noticeRemoteExpression(serverId, ped, name)
    local settings = Config.expressionNotify
    local expression = Config.expressions[name]
    if not settings or not settings.enabled or not expression or not expression.anim then
        return
    end
    if #(GetEntityCoords(ped) - GetEntityCoords(PlayerPedId())) > settings.distance then
        return
    end
    local key = ('%d:%s'):format(serverId, name)
    local now = GetGameTimer()
    if noticeTimes[key] and now - noticeTimes[key] < settings.cooldown * 1000 then
        return
    end
    noticeTimes[key] = now
    local word = expression.notice or (expression.label or name):lower()
    notify(Kora.lang('ui.expression_notice', expressionNoticeName(serverId), word))
end

-- Re-applies the local expression (other emotes, death and respawn reset facial overrides) and
-- mirrors other players' state bag expression onto their peds once they are in scope.
local function startExpressionLoop()
    if expressionLoopRunning then
        return
    end
    expressionLoopRunning = true
    CreateThread(function()
        while true do
            Wait(1000)
            if activeExpression then
                applyExpression(PlayerPedId(), activeExpression)
            end
            local seen = {}
            for _, player in ipairs(GetActivePlayers()) do
                if player ~= PlayerId() then
                    local ped = GetPlayerPed(player)
                    local serverId = GetPlayerServerId(player)
                    local name = DoesEntityExist(ped) and Player(serverId).state[EXPRESSION_STATE] or nil
                    if name and not expressionAnim(name) then
                        name = nil
                    end
                    local applied = remoteExpressions[serverId]
                    seen[serverId] = true
                    if name then
                        if not applied or applied.ped ~= ped or applied.name ~= name then
                            applyExpression(ped, name)
                            remoteExpressions[serverId] = { ped = ped, name = name }
                        end
                        noticeRemoteExpression(serverId, ped, name)
                    elseif applied then
                        if DoesEntityExist(applied.ped) then
                            ClearFacialIdleAnimOverride(applied.ped)
                        end
                        remoteExpressions[serverId] = nil
                    end
                end
            end
            for serverId in pairs(remoteExpressions) do
                if not seen[serverId] then
                    remoteExpressions[serverId] = nil
                end
            end
        end
    end)
end

local function setExpression(name, quiet)
    local expression = Config.expressions[name]
    if not expression then
        return false, Kora.lang('error.expression_not_configured')
    end
    activeExpression = expression.anim and name or nil
    activeExpressionName = name
    applyExpression(PlayerPedId(), activeExpression)
    setState('expression', activeExpression)
    if Config.persistAppearance then
        SetResourceKvp('expression', name)
    end
    if not quiet then
        notify(Kora.lang('success.expression', expression.label))
    end
    return true
end

local function visibleEmotes(category)
    local items = {}
    for name, emote in pairs(emotes) do
        if emote.category == category and not emote.hidden then
            items[#items + 1] = { id = 'emote:' .. name, label = emote.label or name, icon = emote.icon or 'Smile' }
        end
    end
    table.sort(items, function(a, b)
        return a.label < b.label
    end)
    return items
end

local function themeColor()
    local ok, color = pcall(function()
        return exports.kora_theme:getPlayerTheme() or exports.kora_theme:getPrimaryColor()
    end)
    if ok and type(color) == 'string' and color ~= '' then
        return color
    end
    return nil
end

-- The radial menu has no checkmark or initial highlight, so the current choice gets a check icon in the
-- theme colour plus a description that says it is active; the context menu shows the same.
local function optionItems(values, prefix, current)
    local items = {}
    local color = themeColor()
    for name, entry in pairs(values or {}) do
        local item = { id = prefix .. name, label = entry.label or name, icon = 'Circle' }
        if name == current then
            item.icon, item.iconColor, item.description = 'CircleCheck', color, Kora.lang('ui.currently_active')
        end
        items[#items + 1] = item
    end
    table.sort(items, function(a, b)
        return a.label < b.label
    end)
    return items
end

local function menuItems()
    local items = {}
    for category, details in pairs(Config.categories) do
        local categoryItems = visibleEmotes(category)
        if #categoryItems > 0 then
            items[#items + 1] = {
                id = 'category:' .. category,
                label = details.label or category,
                icon = details.icon,
                submenu = { title = details.label or category, items = categoryItems },
            }
        end
    end
    table.sort(items, function(a, b)
        return a.label < b.label
    end)
    -- An option group with nothing in it would open as an empty page, so leave it out.
    local walks, expressions =
        optionItems(Config.walks, 'walk:', activeWalkName),
        optionItems(Config.expressions, 'expression:', activeExpressionName)
    if #walks > 0 then
        items[#items + 1] = {
            id = 'walk',
            label = Kora.lang('ui.walk_style'),
            icon = 'Footprints',
            submenu = { title = Kora.lang('ui.walk_style'), items = walks },
        }
    end
    if #expressions > 0 then
        items[#items + 1] = {
            id = 'expression',
            label = Kora.lang('ui.expression'),
            icon = 'ScanFace',
            submenu = { title = Kora.lang('ui.expression'), items = expressions },
        }
    end
    items[#items + 1] = {
        id = 'cancel',
        label = Kora.lang('ui.cancel_emote'),
        icon = 'CircleX',
        disabled = active.name == nil,
        description = active.name and Kora.lang('ui.stop_current_emote') or Kora.lang('ui.no_emote_playing'),
    }
    return items
end

-- A context menu is one level, so each submenu is shown as its own page with a Back row.
local function openContextPages(items)
    local page, trail = items, {}
    while true do
        local rows = {}
        if #trail > 0 then
            rows[1] = { id = 'menu:back', label = Kora.lang('ui.back'), icon = 'ChevronLeft' }
        end
        for _, item in ipairs(page) do
            rows[#rows + 1] = item
        end
        local result = Kora.nui.openContextMenu(rows)
        if not result or result.cancelled then
            return result
        end
        if result.selectedId == 'menu:back' then
            page = table.remove(trail)
        else
            local chosen
            for _, item in ipairs(page) do
                if item.id == result.selectedId then
                    chosen = item
                    break
                end
            end
            if not (chosen and chosen.submenu) then
                return result
            end
            trail[#trail + 1] = page
            page = chosen.submenu.items
        end
    end
end

local function appNavigation(items)
    local navigation = {}
    for _, item in ipairs(items) do
        local rows = {}
        if item.submenu then
            for _, entry in ipairs(item.submenu.items) do
                rows[#rows + 1] = {
                    id = entry.id,
                    label = entry.label,
                    description = entry.description,
                    icon = entry.icon,
                    action = { id = entry.id, label = Kora.lang('ui.select') },
                }
            end
        else
            rows[1] = {
                id = item.id,
                label = item.label,
                description = item.description,
                icon = item.icon,
                action = { id = item.id, label = Kora.lang('ui.select'), disabled = item.disabled },
            }
        end
        local title = item.submenu and item.submenu.title or item.label
        local block = { type = 'list', id = item.id .. ':list', searchable = item.submenu ~= nil, items = rows }
        -- kora_lib wants a title on every empty block.
        if #rows == 0 then
            block = {
                type = 'empty',
                id = item.id .. ':empty',
                title = title,
                description = Kora.lang('ui.nothing_to_show'),
            }
        end
        navigation[#navigation + 1] = {
            id = item.id,
            label = item.label,
            icon = item.icon,
            content = { title = title, blocks = { block } },
        }
    end
    return navigation
end

local appRegistered = false
local appWarned = false

-- Registration is validated by kora_lib and can throw, so it never runs unprotected.
local function registerMenuApp()
    if appRegistered then
        return true
    end
    local ok, err = pcall(Kora.nui.registerApp, {
        id = MENU_APP_ID,
        title = Kora.lang('title.emotes'),
        icon = 'Smile',
        layout = 'compact',
        navigation = {
            {
                id = 'empty',
                label = Kora.lang('title.emotes'),
                content = {
                    blocks = {
                        {
                            type = 'empty',
                            title = Kora.lang('title.emotes'),
                            description = Kora.lang('ui.open_emote_menu'),
                        },
                    },
                },
            },
        },
        onAction = function(actionId)
            appSelection = actionId
            return { close = true }
        end,
    })
    if ok then
        appRegistered = true
        return true
    end
    if not appWarned then
        appWarned = true
        Kora.logging.warn(
            'menu.app_style_unavailable',
            'The App Shell menu style is unavailable; falling back to the radial style',
            { error = tostring(err) }
        )
    end
    return false
end

-- Returns nil when the app could not be used so the caller can fall back.
local function openAppPages(items)
    if not registerMenuApp() then
        return nil
    end
    appSelection = nil
    local ok, err = pcall(Kora.nui.updateApp, MENU_APP_ID, { navigation = appNavigation(items) })
    if not ok then
        appRegistered = false
        if not appWarned then
            appWarned = true
            Kora.logging.warn(
                'menu.app_update_failed',
                'The App Shell menu could not be updated; falling back to the radial style',
                { error = tostring(err) }
            )
        end
        return nil
    end
    Kora.nui.openApp(MENU_APP_ID)
    if not appSelection then
        return { cancelled = true }
    end
    return { selectedId = appSelection }
end

registerMenuApp()

-- Same items for every style; Config.menuStyle is read here so it can change live.
local function openStyledMenu(items)
    local style = Config.menuStyle
    if style == 'context' then
        return openContextPages(items)
    end
    if style == 'app' then
        local result = openAppPages(items)
        if result then
            return result
        end
    end
    return Kora.nui.openRadialMenu(items, { radius = 165 })
end

local function openMenu()
    if menuOpen then
        return
    end
    if not canUse() then
        return notify(Kora.lang('error.cannot_use_emotes'), 'error')
    end
    menuOpen = true
    local result = openStyledMenu(menuItems())
    menuOpen = false
    if not result or result.cancelled then
        return
    end
    local id = result.selectedId
    if id == 'cancel' then
        return cancelEmote()
    end
    local action, name = id:match('^(%a+):(.+)$')
    if action == 'emote' then
        local ok, err = playEmote(name)
        if not ok then
            notify(err, 'error')
        end
    elseif action == 'walk' then
        local ok, err = setWalk(name)
        if not ok then
            notify(err, 'error')
        end
    elseif action == 'expression' then
        local ok, err = setExpression(name)
        if not ok then
            notify(err, 'error')
        end
    end
end

Kora.keybind.add({
    name = Config.keybind.name,
    description = Config.keybind.label,
    defaultKey = Config.keybind.defaultKey,
    onPressed = openMenu,
})

RegisterCommand(Config.command, openMenu, false)
RegisterCommand('e', function(_, args)
    local name = args[1] and args[1]:lower()
    if not name then
        return openMenu()
    end
    local ok, err = playEmote(name)
    if not ok then
        notify(err, 'error')
    end
end, false)
RegisterCommand('cancel', function()
    cancelEmote()
end, false)
RegisterCommand('walk', function(_, args)
    local ok, err = setWalk((args[1] or 'default'):lower())
    if not ok then
        notify(err, 'error')
    end
end, false)
RegisterCommand('expression', function(_, args)
    local ok, err = setExpression((args[1] or 'default'):lower())
    if not ok then
        notify(err, 'error')
    end
end, false)

RegisterNetEvent('kora_emotemenu:client:syncInvite', function(inviteId, playerName, emoteLabel)
    CreateThread(function()
        if not canUse() then
            TriggerServerEvent('kora_emotemenu:server:respondSync', inviteId, false)
            return
        end
        local result = Kora.nui.openAlert({
            title = Kora.lang('title.shared_emote_request'),
            message = Kora.lang('ui.shared_emote_invite', playerName, emoteLabel),
            confirmLabel = Kora.lang('ui.accept'),
            cancelLabel = Kora.lang('ui.decline'),
        })
        TriggerServerEvent(
            'kora_emotemenu:server:respondSync',
            inviteId,
            result ~= nil and result.confirmed == true and canUse()
        )
    end)
end)

RegisterNetEvent('kora_emotemenu:client:playSynced', function(name, partner)
    local ok, err = playLocal(name)
    if not ok then
        TriggerServerEvent('kora_emotemenu:server:cancelSync')
        notify(err, 'error')
        return
    end
    active.syncPartner = partner
end)

RegisterNetEvent('kora_emotemenu:client:cancelSynced', function(partner)
    if active.syncPartner == partner then
        cancelEmote(true, true)
    end
end)

-- Local-only (not a net event): lets another client resource, e.g. kora_lib's
-- progress bar, start an emote without the cancel hint or cancel monitor. The caller
-- stops it with exports.kora_emotemenu:cancelEmote(true). Shared (sync) emotes are
-- refused because they need a partner invite.
AddEventHandler('kora_emotemenu:client:playProgressEmote', function(name)
    if type(name) ~= 'string' or name == '' then
        return Kora.logging.warn(
            'progress_emote.invalid_name',
            'playProgressEmote needs an emote name',
            { name = tostring(name) }
        )
    end
    name = name:lower()
    local emote = emotes[name]
    if not emote then
        return Kora.logging.warn(
            'progress_emote.not_registered',
            'playProgressEmote: emote is not registered',
            { name = name }
        )
    end
    if emote.sync then
        return Kora.logging.warn(
            'progress_emote.sync_refused',
            'playProgressEmote: shared emotes cannot be played from a progress bar',
            { name = name }
        )
    end
    local ok, err = playLocal(name, { noCancelUi = true })
    if not ok then
        Kora.logging.warn(
            'progress_emote.failed',
            'playProgressEmote: emote did not start',
            { name = name, error = tostring(err) }
        )
    end
end)

-- Emotes saved through the emote maker (server/emote_creator.lua).
RegisterNetEvent('kora_emotemenu:client:addEmotes', function(created)
    if source ~= 65535 or type(created) ~= 'table' then
        return
    end
    for name, emote in pairs(created) do
        emotes[name] = Kora.util.deepClone(emote)
    end
end)

RegisterNetEvent('kora_emotemenu:client:removeEmotes', function(names)
    if source ~= 65535 or type(names) ~= 'table' then
        return
    end
    for _, name in ipairs(names) do
        if type(name) == 'string' then
            emotes[name] = nil
        end
    end
end)
TriggerServerEvent('kora_emotemenu:server:requestCreated')

exports('toggleMenu', openMenu)
exports('playEmote', playEmote)
exports('cancelEmote', cancelEmote)
exports('isInEmote', function()
    return active.name ~= nil
end)
exports('getLastEmote', function()
    return lastEmote
end)
exports('registerEmote', function(name, definition)
    assert(type(name) == 'string' and name:match('^[%w_%-]+$'), 'Emote name must contain only letters, digits, _ or -.')
    assert(type(definition) == 'table' and type(definition.label) == 'string', 'Emote definition requires a label.')
    assert(definition.type == 'anim' or definition.type == 'scenario', 'Emote type must be anim or scenario.')
    assert(
        definition.hidden == true or Config.categories[definition.category],
        'Visible emotes require a configured category.'
    )
    if definition.type == 'anim' then
        assert(
            type(definition.dict) == 'string' and type(definition.clip) == 'string',
            'Animation emotes require dict and clip.'
        )
    end
    if definition.type == 'scenario' then
        assert(type(definition.scenario) == 'string', 'Scenario emotes require scenario.')
    end
    emotes[name:lower()] = Kora.util.deepClone(definition)
end)
exports('setWalk', setWalk)
exports('resetWalk', function()
    return setWalk('default')
end)
exports('setExpression', setExpression)
exports('resetExpression', function()
    return setExpression('default')
end)

startExpressionLoop()

CreateThread(function()
    Wait(1000)
    if Config.persistAppearance then
        local walk, expression = GetResourceKvpString('walk'), GetResourceKvpString('expression')
        if walk and Config.walks[walk] then
            setWalk(walk, true)
        end
        if expression and Config.expressions[expression] then
            setExpression(expression, true)
        end
    end
end)

AddEventHandler('onClientResourceStop', function(resource)
    if resource ~= GetCurrentResourceName() then
        return
    end
    cancelEmote(true)
    if activeWalkClip then
        RemoveClipSet(activeWalkClip)
    end
    if activeExpression then
        activeExpression = nil
        activeExpressionName = 'default'
        ClearFacialIdleAnimOverride(PlayerPedId())
        setState('expression', nil)
    end
    for _, applied in pairs(remoteExpressions) do
        if DoesEntityExist(applied.ped) then
            ClearFacialIdleAnimOverride(applied.ped)
        end
    end
end)
