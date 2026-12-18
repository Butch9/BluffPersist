--[[
    Application des données d'un véhicule persistant qui vient d'apparaître.
    Le serveur n'envoie ces données qu'au propriétaire réseau de l'entité.
]]
local config = require 'config.shared'
local U = require 'shared.utils'
local Bridge = require 'bridge.client'
local Deform = require 'client.deformation'

local cfg = config.Streaming

local Apply = {
    -- entité -> GetGameTimer() jusqu'auquel ses événements de dégâts sont ignorés
    -- (SetVehicleDamage pendant la réapplication déclenche des événements de dégâts)
    suppressDamage = {},
}

--- Rallume le moteur d'un véhicule sans conducteur, et le maintient allumé : GTA peut le couper
--- juste après l'apparition (entité encore gelée, réglages appliqués ensuite). Quelques essais
--- espacés, arrêtés dès qu'un conducteur est au volant (c'est alors lui qui décide).
function Apply.restoreEngine(vehicle)
    SetVehicleKeepEngineOnWhenAbandoned(vehicle, true)
    SetVehicleEngineOn(vehicle, true, true, false)
    CreateThread(function()
        for _ = 1, 10 do
            Wait(500)
            if not DoesEntityExist(vehicle) or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
            if GetPedInVehicleSeat(vehicle, -1) ~= 0 then return end
            if not GetIsVehicleEngineRunning(vehicle) then SetVehicleEngineOn(vehicle, true, true, false) end
        end
    end)
end

--- Attend que la collision du sol soit chargée autour du véhicule
--- (sinon il tomberait sous la map une fois dégelé).
local function waitCollision(vehicle)
    local c = GetEntityCoords(vehicle)
    local deadline = GetGameTimer() + cfg.collisionTimeout
    while not HasCollisionLoadedAroundEntity(vehicle) and GetGameTimer() < deadline do
        RequestCollisionAtCoord(c.x, c.y, c.z)
        Wait(100)
    end
end

--- Cherche une position sûre (nœud routier le plus proche).
local function safeNode(x, y, z)
    local found, pos, heading = GetClosestVehicleNodeWithHeading(x, y, z, 1, 3.0, 0)
    if found and pos then return pos, heading end
    return nil
end

--- Vérifie la position (sol, eau, sous la map) et renvoie une correction
--- { x, y, z, h } si le véhicule a dû être déplacé, sinon nil.
function Apply.validatePosition(vehicle)
    waitCollision(vehicle)
    local c = GetEntityCoords(vehicle)

    -- Sous la map : un sol existe au-dessus du véhicule
    local underMap = false
    local foundHere, groundHere = GetGroundZFor_3dCoord(c.x, c.y, c.z + 2.0, false)
    if not foundHere then
        local foundAbove, groundAbove = GetGroundZFor_3dCoord(c.x, c.y, c.z + 100.0, false)
        underMap = foundAbove and groundAbove > c.z + 2.0
    elseif groundHere < c.z - 50.0 then
        underMap = false -- pont / étage : on fait confiance à la position sauvegardée
    end

    -- Dans l'eau : surface d'eau au-dessus du véhicule
    local hasWater, waterZ = GetWaterHeight(c.x, c.y, c.z)
    local inWater = hasWater and waterZ > c.z + 0.5

    if underMap or inWater then
        local pos, heading = safeNode(c.x, c.y, c.z)
        if pos then
            SetEntityCoords(vehicle, pos.x, pos.y, pos.z + 0.5, false, false, false, false)
            SetEntityHeading(vehicle, heading)
            SetVehicleOnGroundProperly(vehicle)
            local n = GetEntityCoords(vehicle)
            U.debug('position corrigée (%s) -> %.1f %.1f %.1f', underMap and 'sous la map' or 'eau', n.x, n.y, n.z)
            return { x = n.x, y = n.y, z = n.z, h = GetEntityHeading(vehicle) }
        end
    elseif foundHere and math.abs(c.z - groundHere) < 3.0 then
        SetVehicleOnGroundProperly(vehicle)
    end
    return nil
end

-- Réglages identiques à ceux d'un véhicule neuf : inutiles à réappliquer. L'entité vient d'être
-- créée par le serveur (CreateVehicleServerSetter), donc avec les pièces d'origine : chaque mod
-- à -1 (origine) ou option à false coûtait un natif à ox_lib pour rien (≈ 50 des 86 clés stockées).
-- Le livery de toit n'est pas dans la liste (sa valeur d'origine dépend du modèle).
local STOCK_KEYS <const> = {
    'modSpoilers', 'modFrontBumper', 'modRearBumper', 'modSideSkirt', 'modExhaust', 'modFrame', 'modGrille',
    'modHood', 'modFender', 'modRightFender', 'modRoof', 'modEngine', 'modBrakes', 'modTransmission',
    'modHorns', 'modSuspension', 'modArmor', 'modNitrous', 'modTurbo', 'modSubwoofer', 'modSmokeEnabled',
    'modHydraulics', 'modXenon', 'modFrontWheels', 'modBackWheels', 'modCustomTiresF', 'modCustomTiresR',
    'modPlateHolder', 'modVanityPlate', 'modTrimA', 'modOrnaments', 'modDashboard', 'modDial',
    'modDoorSpeaker', 'modSeats', 'modSteeringWheel', 'modShifterLeavers', 'modAPlate', 'modSpeakers',
    'modTrunk', 'modHydrolic', 'modEngineBlock', 'modAirFilter', 'modStruts', 'modArchCover', 'modAerials',
    'modTrimB', 'modTank', 'modWindows', 'modDoorR', 'modLivery', 'modLightbar',
}

--- Retire, en place, les mods restés d'origine (-1 / false) des props décodées pour cette
--- application (table propre à l'appel : les props stockées ne changent pas). Aucune allocation.
function Apply.dropStock(props)
    for i = 1, #STOCK_KEYS do
        local k = STOCK_KEYS[i]
        local v = props[k]
        if v == -1 or v == false then props[k] = nil end
    end
    return props
end

-- Profilage [DIAG] (Debug seulement) : coût Lua de chaque étape d'une application, et bilan
-- quand la file se vide (durée de l'arrivée d'un groupe, pire application). Horloge haute
-- résolution de CfxLua (os.nanotime) ; os.clock (temps CPU du processus) seulement à défaut
-- (le runtime client peut ne pas exposer os : repli sur GetGameTimer)
local clock = (os and os.nanotime) and function() return os.nanotime() / 1e9 end
    or (os and os.clock) or function() return GetGameTimer() / 1000 end
local prof = { n = 0, worst = 0.0, props = 0.0, deform = 0, pos = 0.0, t0 = 0, last = 0, timer = false }

--- Applique les données d'un véhicule dont on est propriétaire réseau (thread propre :
--- la déformation et la collision peuvent attendre).
local function applyVehicle(vehicle, netId, token, propsJson, deform, flags)
    local c0 = clock()
    if not DoesEntityExist(vehicle) or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
    local data
    if type(propsJson) == 'string' and propsJson ~= '' then
        local ok, decoded = pcall(json.decode, propsJson)
        data = ok and decoded or nil
    end

    if data and type(data.p) == 'table' then
        lib.setVehicleProperties(vehicle, Apply.dropStock(data.p))
        Bridge.fuel.set(vehicle, data.p.fuelLevel)
        if type(data.x) == 'table' and data.x.mileage then Bridge.mileage.set(vehicle, data.x.mileage) end
    end
    local cpu = clock() - c0
    prof.props = prof.props + cpu

    if not DoesEntityExist(vehicle) or NetworkGetEntityOwner(vehicle) ~= cache.playerId then return end
    local p0 = clock()
    local correction = Apply.validatePosition(vehicle)
    prof.pos = prof.pos + (clock() - p0)

    -- Dégel local dès la position validée (le serveur dégèle aussi à l'acquittement) : un véhicule
    -- resté gelé ne roule plus et son moteur ne démarre pas. Sauf gel voulu par le staff.
    if not Entity(vehicle).state['qbxp:frozen'] then FreezeEntityPosition(vehicle, false) end
    if config.Save.restoreEngineState and type(flags) == 'number' and U.hasFlag(flags, U.FLAGS.ENGINE) then
        Apply.restoreEngine(vehicle)
    end

    -- Déformation APRÈS l'acquittement, dans la file commune (une à la fois) : le véhicule n'attend
    -- plus gelé son tour, et le serveur ne renvoie plus l'application faute d'acquittement.
    if type(deform) == 'string' and deform ~= '' then
        -- SetVehicleDamage déclenche des événements de dégâts : ignorés jusqu'à 3 s après la fin
        Apply.suppressDamage[vehicle] = GetGameTimer() + 120000
        local p = data and type(data.p) == 'table' and data.p or nil
        local queuedAt = GetGameTimer()
        Deform.enqueue(vehicle, deform, function(ok)
            prof.deform = prof.deform + (GetGameTimer() - queuedAt) -- attente + chocs
            -- SetVehicleDamage modifie aussi les santés et peut casser des éléments :
            -- on ré-applique l'état d'usure enregistré.
            if ok and p and DoesEntityExist(vehicle) then
                lib.setVehicleProperties(vehicle, {
                    bodyHealth = p.bodyHealth, engineHealth = p.engineHealth, tankHealth = p.tankHealth,
                    windows = p.windows, doors = p.doors, tyres = p.tyres,
                })
            end
            Apply.suppressDamage[vehicle] = GetGameTimer() + 3000
            -- nettoyage même si aucun dégât n'arrive ensuite (pas de fuite)
            SetTimeout(3500, function()
                local untilMs = Apply.suppressDamage[vehicle]
                if untilMs and untilMs <= GetGameTimer() then Apply.suppressDamage[vehicle] = nil end
            end)
        end)
    end
    U.debug('apply netId=%s ok', netId)
    TriggerServerEvent('bluff-persist:server:applied', netId, token, correction)
    if config.Debug then
        prof.n, prof.last = prof.n + 1, GetGameTimer()
        if cpu > prof.worst then prof.worst = cpu end
    end
end

-- File d'application UNIQUE (3.1.4) : un seul thread attend les entités et démarre au plus une
-- application par image, puis s'arrête dès que la file est vide. En 3.1.3, chaque véhicule avait
-- son thread qui scrutait l'entité (Wait 50) puis tournait à Wait(0) en attendant son tour :
-- coût d'ordonnanceur proportionnel au nombre de véhicules, à chaque image, pendant toute l'arrivée.
-- ms max pour que l'entité existe chez nous ET que nous en soyons propriétaire, sous l'applyTimeout
-- serveur (6 s) : au-delà, le serveur renvoie l'application au propriétaire du moment
local ENTITY_TIMEOUT <const> = 5000
local POLL_MS <const> = 50          -- scrutation des entités pas encore là (une seule pour toute la file)
local queue = {}                    -- { netId, token, props, deform, flags, deadline }
local worker = false
local lastStart = -1                -- GetGameTimer() de la dernière application démarrée (= image)

--- Entité du netId si elle existe chez nous, sinon nil.
local function entityNow(netId)
    if not NetworkDoesNetworkIdExist(netId) then return nil end
    local vehicle = NetToVeh(netId)
    if vehicle ~= 0 and DoesEntityExist(vehicle) then return vehicle end
    return nil
end

local function runQueue()
    while #queue > 0 do
        local now, started, i = GetGameTimer(), false, 1
        while i <= #queue do
            local job = queue[i]
            local vehicle = now ~= lastStart and entityNow(job[1])
            -- propriété pas encore connue de notre client (le serveur nous a désignés, la
            -- synchronisation suit) : le travail reste en file jusqu'au délai (3.1.4 l'abandonnait,
            -- le véhicule restait gelé jusqu'au renvoi serveur, 6 s plus tard)
            if vehicle and NetworkGetEntityOwner(vehicle) == cache.playerId then
                table.remove(queue, i)
                lastStart = now
                CreateThread(function() applyVehicle(vehicle, job[1], job[2], job[3], job[4], job[5]) end)
                started = true
                break -- au plus une application démarrée par image (lissage du pic)
            elseif now > job[6] then
                table.remove(queue, i) -- entité jamais arrivée : le serveur réessaie après son délai
            else
                i = i + 1
            end
        end
        -- une application démarrée et d'autres prêtes : image suivante ; sinon scrutation lente
        Wait((started and #queue > 0) and 0 or POLL_MS)
    end
    worker = false
end

--- [DIAG] Bilan d'une arrivée : une ligne quand plus rien n'a été appliqué depuis 1 s.
local function noteProfile()
    if not config.Debug then return end
    prof.last = GetGameTimer()
    if prof.timer then return end
    prof.timer, prof.t0 = true, prof.last
    CreateThread(function()
        repeat Wait(1000) until not worker and GetGameTimer() - prof.last >= 1000
        prof.timer = false
        if prof.n == 0 then return end
        U.debug('[DIAG] arrivée terminée : %d véhicule(s) appliqué(s) en %d ms ; props %.2f ms (pire %.2f ms), position %.2f ms, déformation (durée) %.0f ms',
            prof.n, prof.last - prof.t0, prof.props * 1000, prof.worst * 1000, prof.pos * 1000, prof.deform)
        prof.n, prof.worst, prof.props, prof.deform, prof.pos = 0, 0.0, 0.0, 0, 0.0
    end)
end

RegisterNetEvent('bluff-persist:client:apply', function(netId, token, propsJson, deform, flags)
    if type(netId) ~= 'number' then return end
    -- cas courant : entité déjà là, file vide, rien démarré dans cette image -> tout de suite,
    -- dans le thread de l'événement (aucun thread ni table en plus)
    local now = GetGameTimer()
    if not worker and now ~= lastStart then
        local vehicle = entityNow(netId)
        if vehicle and NetworkGetEntityOwner(vehicle) == cache.playerId then
            lastStart = now
            noteProfile()
            applyVehicle(vehicle, netId, token, propsJson, deform, flags)
            return
        end
    end
    queue[#queue + 1] = { netId, token, propsJson, deform, flags, GetGameTimer() + ENTITY_TIMEOUT }
    noteProfile()
    if not worker then
        worker = true
        CreateThread(runQueue)
    end
end)

-- State bags d'entité : l'entité existe presque toujours déjà chez nous quand la state bag arrive
-- (elle est rejouée à l'arrivée de l'entité) : action immédiate, dans le handler, sans thread.
-- Sinon (rare), une liste d'attente commune, scrutée par UN thread qui s'arrête quand elle est
-- vide. En 3.1.3, chaque changement créait un thread par véhicule.
local pendingBags = {} -- bagName -> { fn, deadline }
local bagWorker = false

local function bagLoop()
    while next(pendingBags) do
        Wait(100)
        local now = GetGameTimer()
        for bagName, w in pairs(pendingBags) do
            local entity = GetEntityFromStateBagName(bagName)
            if entity ~= 0 then
                pendingBags[bagName] = nil
                if DoesEntityExist(entity) then w[1](entity) end
            elseif now > w[2] then
                pendingBags[bagName] = nil
            end
        end
    end
    bagWorker = false
end

local function withEntity(bagName, fn)
    local entity = GetEntityFromStateBagName(bagName)
    if entity ~= 0 then
        pendingBags[bagName] = nil
        if DoesEntityExist(entity) then fn(entity) end
        return
    end
    pendingBags[bagName] = { fn, GetGameTimer() + 2000 } -- la dernière valeur l'emporte
    if not bagWorker then
        bagWorker = true
        CreateThread(bagLoop)
    end
end

-- Dégel sur CHAQUE client qui a l'entité, pas seulement le propriétaire au moment de l'application :
-- le gel de spawn posé par le serveur pouvait rester chez un autre client, et le véhicule restait
-- impossible à pousser ou à conduire après une migration de propriétaire. Les state bags sont
-- rejouées à l'arrivée de l'entité chez un client : un véhicule qui entre dans sa zone est dégelé.
local function degeler(entity)
    local state = Entity(entity).state
    if state['qbxp:ready'] and not state['qbxp:frozen'] and IsEntityPositionFrozen(entity) then
        FreezeEntityPosition(entity, false)
    end
end
AddStateBagChangeHandler('qbxp:ready', nil, function(bagName, _, value)
    if value == true then withEntity(bagName, degeler) end
end)
AddStateBagChangeHandler('qbxp:frozen', nil, function(bagName, _, value)
    if not value then withEntity(bagName, degeler) end -- gel staff levé
end)

-- Invincibilité : appliquée localement par chaque client qui a l'entité.
-- À VÉRIFIER : comportement lors d'une migration de propriétaire.
AddStateBagChangeHandler('qbxp:inv', nil, function(bagName, _, value)
    local on = value == true
    withEntity(bagName, function(entity)
        SetEntityInvincible(entity, on)
        SetVehicleCanBeVisiblyDamaged(entity, not on)
    end)
end)

return Apply
