local VEHICLES = exports.qbx_core:GetVehiclesByHash()
local MAX_PRICE = 2147483647
-- Not a qbx_vehicles state, so garages, depots and vehicle persistence skip listed vehicles
local LISTED_STATE = 100
local ADD_BANK_MONEY = "UPDATE players SET money = JSON_SET(money, '$.bank', JSON_VALUE(money, '$.bank') + ?) WHERE citizenid = ?"

-- Sold listings stay claimed, so a purchase that read the listing just before the sale cannot go through
local claimedListings = {}
local pendingSpawns = {}

MySQL.ready(function()
    if MySQL.single.await("SHOW COLUMNS FROM `occasion_vehicles` LIKE 'vehicleId'") then return end

    MySQL.query.await([[
        ALTER TABLE `occasion_vehicles`
        ADD COLUMN `vehicleId` int(11) DEFAULT NULL,
        ADD UNIQUE KEY `vehicleId` (`vehicleId`),
        ADD CONSTRAINT `occasion_vehicles_vehicleId` FOREIGN KEY (`vehicleId`) REFERENCES `player_vehicles` (`id`) ON DELETE CASCADE ON UPDATE CASCADE
    ]])
end)

local function generateOID()
    local num = math.random(1, 10) .. math.random(111, 999)
    return 'OC' .. num
end

---@param queries table[]
---@return boolean committed
local function commit(queries)
    local success, committed = pcall(MySQL.transaction.await, queries)
    return success and committed == true
end

---@param citizenid string
---@param amount integer
---@param reason string
local function addBankMoney(citizenid, amount, reason)
    local player = exports.qbx_core:GetPlayerByCitizenId(citizenid)
    if not player then
        -- They left during the sale, and core may still be saving the balance from before this payment
        Wait(1000)
        MySQL.update.await(ADD_BANK_MONEY, {amount, citizenid})
        return
    end

    player.Functions.AddMoney('bank', amount, reason)
    exports.qbx_core:Save(player.PlayerData.source)
end

---@param column 'id'|'plate'
---@param value number|string
---@param citizenid string
---@return {id: integer, vehicle: string, plate: string, balance: integer?}?
local function getOwnedVehicle(column, value, citizenid)
    return MySQL.single.await(('SELECT pv.id, pv.vehicle, pv.plate, vf.balance FROM player_vehicles pv LEFT JOIN vehicle_financing vf ON vf.vehicleId = pv.id WHERE pv.%s = ? AND pv.citizenid = ?'):format(column), {value, citizenid})
end

---Notifies the player if the vehicle they sit in is not theirs to sell.
---@param source number
---@param citizenid string
---@return number? vehicle
---@return {id: integer, vehicle: string, plate: string}? owned
local function getVehicleToSell(source, citizenid)
    local vehicle = GetVehiclePedIsIn(GetPlayerPed(source), false)
    if not DoesEntityExist(vehicle) then
        exports.qbx_core:Notify(source, locale('error.not_in_veh'), 'error', 4500)
        return
    end

    -- Clients can write this state too
    local vehicleId = math.tointeger(Entity(vehicle).state.vehicleid) or exports.qbx_vehicles:GetVehicleIdByPlate(qbx.getVehiclePlate(vehicle))
    local owned = vehicleId and getOwnedVehicle('id', vehicleId, citizenid)
    if not owned then
        exports.qbx_core:Notify(source, locale('error.not_your_vehicle'), 'error', 3500)
        return
    end

    if owned.balance and owned.balance > 0 then
        exports.qbx_core:Notify(source, locale('error.finish_payments'), 'error', 3500)
        return
    end

    return vehicle, owned
end

---@param vehicleData any
---@return table? listing
local function getListing(vehicleData)
    if type(vehicleData) ~= 'table' or type(vehicleData.plate) ~= 'string' or type(vehicleData.oid) ~= 'string' then return end

    local listing = MySQL.single.await('SELECT ov.*, pv.citizenid AS owner, (SELECT COALESCE(vehicle, \'\') FROM player_vehicles WHERE plate = ? LIMIT 1) AS plateModel FROM occasion_vehicles ov LEFT JOIN player_vehicles pv ON pv.id = ov.vehicleId WHERE ov.plate = ? AND ov.occasionid = ?', {vehicleData.plate, vehicleData.plate, vehicleData.oid})
    if not listing or claimedListings[listing.id] then return end
    if not listing.owner then return listing end

    -- Another resource gave the listed vehicle an owner, so it is no longer for sale
    commit({
        {
            query = 'UPDATE player_vehicles SET state = 0 WHERE id = ? AND state = ?',
            values = {listing.vehicleId, LISTED_STATE}
        },
        {
            query = 'DELETE FROM occasion_vehicles WHERE id = ?',
            values = {listing.id}
        }
    })
    TriggerClientEvent('qb-occasion:client:refreshVehicles', -1)
end

---@param listing table
---@param player table
---@param payment table? query that pays an offline seller
---@return boolean success
local function transferListing(listing, player, payment)
    local queries = {}
    if listing.vehicleId then
        queries[1] = {
            query = 'UPDATE player_vehicles SET citizenid = ?, license = ?, state = 0 WHERE id = ?',
            values = {player.PlayerData.citizenid, player.PlayerData.license, listing.vehicleId}
        }
    else
        -- Listings made before vehicleId existed have no player_vehicles row
        queries[1] = {
            query = 'INSERT INTO player_vehicles (license, citizenid, vehicle, hash, mods, plate, state) VALUES (?, ?, ?, ?, ?, ?, 0)',
            values = {player.PlayerData.license, player.PlayerData.citizenid, listing.model, joaat(listing.model), listing.mods, listing.plate}
        }
    end

    queries[2] = {
        query = 'DELETE FROM occasion_vehicles WHERE id = ?',
        values = {listing.id}
    }

    queries[3] = payment

    return commit(queries)
end

---@param source number
---@param listing table
local function allowSpawn(source, listing)
    pendingSpawns[source] = pendingSpawns[source] or {}
    pendingSpawns[source][listing.plate] = listing.vehicleId or MySQL.scalar.await('SELECT id FROM player_vehicles WHERE plate = ?', {listing.plate})
end

lib.callback.register('qb-occasions:server:getVehicles', function()
    local result = MySQL.query.await('SELECT * FROM occasion_vehicles')
    if result[1] then
        return result
    end
end)

lib.callback.register('qb-occasions:server:getSellerInformation', function(_, citizenId)
    if type(citizenId) ~= 'string' then return end

    local result = MySQL.scalar.await('SELECT charinfo FROM players WHERE citizenid = ? AND EXISTS (SELECT 1 FROM occasion_vehicles WHERE seller = ?)', {citizenId, citizenId})
    local charinfo = result and json.decode(result)
    if not charinfo then return end

    return {
        charinfo = json.encode({
            firstname = charinfo.firstname,
            lastname = charinfo.lastname,
            account = charinfo.account,
            phone = charinfo.phone
        })
    }
end)

lib.callback.register('qb-vehiclesales:server:CheckModelName', function(_, plate)
    if type(plate) == 'string' then
        return MySQL.scalar.await('SELECT vehicle FROM player_vehicles WHERE plate = ?', {plate})
    end
end)

lib.callback.register('qbx_vehiclesales:server:spawnVehicle', function(source, vehicle, coords)
    if type(vehicle) ~= 'table' or type(coords) ~= 'vector3' and type(coords) ~= 'vector4' then return end

    local spawns = pendingSpawns[source]
    local vehicleId = spawns and spawns[vehicle.plate]
    if not vehicleId then return end
    spawns[vehicle.plate] = nil

    local player = exports.qbx_core:GetPlayer(source)
    local playerVehicle = exports.qbx_vehicles:GetPlayerVehicle(vehicleId)
    if not player or not playerVehicle or playerVehicle.citizenid ~= player.PlayerData.citizenid or playerVehicle.state ~= 0 then return end

    local netId, veh = qbx.spawnVehicle({model = playerVehicle.modelName, spawnSource = coords, props = playerVehicle.props})
    if not veh or veh == 0 then return end

    SetVehicleNumberPlateText(veh, vehicle.plate)
    Entity(veh).state:set('vehicleid', vehicleId, false)
    TriggerClientEvent('vehiclekeys:client:SetOwner', source, vehicle.plate)
    return netId
end)

AddEventHandler('playerDropped', function()
    pendingSpawns[source] = nil
end)

lib.callback.register('qbx_vehiclesales:server:checkVehicleOwner', function(source, plate)
    if type(plate) ~= 'string' then return false end

    local player = exports.qbx_core:GetPlayer(source)
    local owned = getOwnedVehicle('plate', plate, player.PlayerData.citizenid)
    if not owned then return false end

    return true, owned.balance or 0
end)

RegisterNetEvent('qb-occasions:server:ReturnVehicle', function(vehicleData)
    local src = source
    local listing = getListing(vehicleData)
    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end

    if not listing then
        exports.qbx_core:Notify(src, locale('error.vehicle_does_not_exist'), 'error', 3500)
        return
    end

    if listing.seller ~= player.PlayerData.citizenid then
        exports.qbx_core:Notify(src, locale('error.not_your_vehicle'), 'error', 3500)
        return
    end

    -- Listings made before vehicleId existed do not reserve their plate, so a vehicle may be using it by now
    local isPlateTaken = not listing.vehicleId and listing.plateModel ~= nil
    local isRecreated = isPlateTaken and joaat(listing.plateModel) == joaat(listing.model)
    if isPlateTaken and not isRecreated then
        local props = json.decode(listing.mods)
        props.plate = qbx.generateRandomPlate()
        listing.plate = props.plate
        listing.mods = json.encode(props)
    end

    claimedListings[listing.id] = true
    local success
    if isRecreated then
        success = commit({{query = 'DELETE FROM occasion_vehicles WHERE id = ?', values = {listing.id}}})
    else
        success = transferListing(listing, player)
    end

    if not success then
        claimedListings[listing.id] = nil
        exports.qbx_core:Notify(src, locale('error.sale_failed'), 'error', 3500)
        return
    end

    if isRecreated then
        exports.qbx_core:Notify(src, locale('success.listing_removed'), 'success', 5500)
        TriggerClientEvent('qb-occasion:client:refreshVehicles', -1)
        return
    end

    allowSpawn(src, listing)
    TriggerClientEvent('qb-occasions:client:ReturnOwnedVehicle', src, listing)
    TriggerClientEvent('qb-occasion:client:refreshVehicles', -1)
end)

RegisterNetEvent('qb-occasions:server:sellVehicle', function(vehiclePrice, vehicleData)
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    if not player or type(vehicleData) ~= 'table' then return end

    local price = tonumber(vehiclePrice)
    price = price and math.floor(price + 0.5)
    if not price or not (price >= 0 and price <= MAX_PRICE) then
        exports.qbx_core:Notify(src, locale('error.invalid_price'), 'error', 3500)
        return
    end

    local citizenid = player.PlayerData.citizenid
    local vehicle, owned = getVehicleToSell(src, citizenid)
    if not vehicle or not owned then return end

    local props = vehicleData.mods
    if type(props) == 'table' and DoesEntityExist(vehicle) then
        props.plate = owned.plate
        props.model = joaat(owned.vehicle)
        exports.qbx_vehicles:SaveVehicle(vehicle, {vehicleId = owned.id, props = props})
    end

    local listed = commit({
        {
            query = 'UPDATE player_vehicles SET citizenid = NULL, license = NULL, state = ? WHERE id = ? AND citizenid = ?',
            values = {LISTED_STATE, owned.id, citizenid}
        },
        {
            query = 'INSERT INTO occasion_vehicles (seller, price, description, plate, model, mods, occasionid, vehicleId) SELECT ?, ?, LEFT(?, 500), plate, vehicle, mods, ?, id FROM player_vehicles WHERE id = ? AND citizenid IS NULL AND state = ?',
            values = {citizenid, price, tostring(vehicleData.desc or ''), generateOID(), owned.id, LISTED_STATE}
        }
    }) and MySQL.scalar.await('SELECT 1 FROM occasion_vehicles WHERE vehicleId = ?', {owned.id})

    if not listed then
        exports.qbx_core:Notify(src, locale('error.sale_failed'), 'error', 3500)
        return
    end

    exports.qbx_core:DeleteVehicle(vehicle)
    TriggerClientEvent('qbx_vehiclesales:client:vehicleListed', src, price)
    TriggerClientEvent('qb-occasion:client:refreshVehicles', -1)
    TriggerEvent('qb-log:server:CreateLog', 'vehicleshop', 'Vehicle for Sale', 'red', ('**%s** has a %s priced at %s'):format(GetPlayerName(src), owned.vehicle, price))
end)

RegisterNetEvent('qb-occasions:server:sellVehicleBack', function()
    local src = source
    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end

    local citizenid = player.PlayerData.citizenid
    local vehicle, owned = getVehicleToSell(src, citizenid)
    if not vehicle or not owned then return end

    local price = tonumber(VEHICLES[joaat(owned.vehicle)]?.price) or 0
    local payout = math.floor(price * 0.5) -- This will give you half of the cars value
    local success, deleted = pcall(MySQL.update.await, 'DELETE FROM player_vehicles WHERE id = ? AND citizenid = ?', {owned.id, citizenid})
    if not success or deleted == 0 then
        exports.qbx_core:Notify(src, locale('error.sale_failed'), 'error', 3500)
        return
    end

    exports.qbx_core:DeleteVehicle(vehicle)
    addBankMoney(citizenid, payout, 'used-vehicle-sold-back')
    exports.qbx_core:Notify(src, (locale('success.sold_car_for_price'):format(payout)), 'success', 5500)
end)

RegisterNetEvent('qb-occasions:server:buyVehicle', function(vehicleData)
    local src = source
    local listing = getListing(vehicleData)
    local player = exports.qbx_core:GetPlayer(src)
    if not player then return end

    if not listing then
        exports.qbx_core:Notify(src, locale('error.vehicle_does_not_exist'), 'error', 3500)
        return
    end

    if player.PlayerData.money.bank < listing.price then
        exports.qbx_core:Notify(src, locale('error.not_enough_money'), 'error', 3500)
        return
    end

    claimedListings[listing.id] = true
    if not player.Functions.RemoveMoney('bank', listing.price, 'used-vehicle-bought') then
        claimedListings[listing.id] = nil
        exports.qbx_core:Notify(src, locale('error.sale_failed'), 'error', 3500)
        return
    end

    local citizenid = player.PlayerData.citizenid
    local payout = math.ceil((listing.price / 100) * 77)
    local isSellerOnline = exports.qbx_core:GetPlayerByCitizenId(listing.seller) ~= nil
    local payment = not isSellerOnline and {
        query = ADD_BANK_MONEY,
        values = {payout, listing.seller}
    } or nil

    if not transferListing(listing, player, payment) then
        claimedListings[listing.id] = nil
        addBankMoney(citizenid, listing.price, 'used-vehicle-refund')
        exports.qbx_core:Notify(src, locale('error.sale_failed'), 'error', 3500)
        return
    end

    -- Not part of the transaction, which could overwrite a newer balance if the buyer leaves
    if exports.qbx_core:GetPlayer(src) then
        exports.qbx_core:Save(src)
    end

    if isSellerOnline then
        addBankMoney(listing.seller, payout, 'used-vehicle-sold')
    end

    allowSpawn(src, listing)
    TriggerClientEvent('qb-occasions:client:BuyFinished', src, listing)
    TriggerClientEvent('qb-occasion:client:refreshVehicles', -1)
    TriggerEvent('qb-log:server:CreateLog', 'vehicleshop', 'bought', 'green', ('**%s** has bought for %s (%s) from **%s**'):format(GetPlayerName(src), listing.price, listing.plate, listing.seller))
    TriggerEvent('qb-phone:server:sendNewMailToOffline', listing.seller, {
        sender = locale('mail.sender'),
        subject = locale('mail.subject'),
        message = (locale('mail.message'):format(payout, VEHICLES[joaat(listing.model)]?.name or listing.model))
    })
end)
