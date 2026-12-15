-- AutoSwitch : synchronisation multijoueur du patinage des roues
-- The server owns wheel physics; clients consume the synchronized result.

local getVehicles = AS.getVehicles
local calculateMaxSlip = AS.getMaxSlipPercent
local calculateWheelSlips = AS.getWheelSlips

AS_SlipSync = {}
AS_SlipSync.UPDATE_MS = 250
AS_SlipSync.STALE_MS = 1500
AS_SlipSync.cache = setmetatable({}, { __mode = "k" })
AS_SlipSync.timer = 0
AS_SlipSync.lastDiag = setmetatable({}, { __mode = "k" })

AS_SlipSyncEvent = {}
local AS_SlipSyncEvent_mt = Class(AS_SlipSyncEvent, Event)
InitEventClass(AS_SlipSyncEvent, "AS_SlipSyncEvent")

local CORNERS = { "fl", "fr", "rl", "rr" }

function AS_SlipSyncEvent.emptyNew()
    return Event.new(AS_SlipSyncEvent_mt)
end

function AS_SlipSyncEvent.new(vehicle, maxSlip, wheelSlips)
    local self = AS_SlipSyncEvent.emptyNew()
    self.vehicle = vehicle
    self.maxSlip = maxSlip
    self.wheelSlips = wheelSlips or {}
    return self
end

function AS_SlipSyncEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.vehicle)
    streamWriteFloat32(streamId, self.maxSlip or -1)
    for _, corner in ipairs(CORNERS) do
        local value = self.wheelSlips[corner]
        streamWriteFloat32(streamId, type(value) == "number" and value or -1)
    end
end

function AS_SlipSyncEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.readNodeObject(streamId)
    self.maxSlip = streamReadFloat32(streamId)
    self.wheelSlips = {}
    for _, corner in ipairs(CORNERS) do
        local value = streamReadFloat32(streamId)
        if value >= 0 then self.wheelSlips[corner] = value end
    end
    self:run(connection)
end

function AS_SlipSyncEvent:run(connection)
    if connection == nil or not connection:getIsServer() then return end
    if self.vehicle == nil then return end
    AS_SlipSync.cache[self.vehicle] = {
        maxSlip = self.maxSlip >= 0 and self.maxSlip or nil,
        wheelSlips = self.wheelSlips,
        receivedAt = g_time or 0
    }
    local now = g_time or 0
    if now - (AS_SlipSync.lastDiag[self.vehicle] or -10000) >= 2000 then
        AS_SlipSync.lastDiag[self.vehicle] = now
        print(string.format("[AS_SlipSync] CLIENT received vehicle=%s maxSlip=%s fl=%s fr=%s rl=%s rr=%s",
            tostring(self.vehicle.getName ~= nil and self.vehicle:getName() or self.vehicle.typeName or "?"),
            tostring(self.maxSlip), tostring(self.wheelSlips.fl), tostring(self.wheelSlips.fr),
            tostring(self.wheelSlips.rl), tostring(self.wheelSlips.rr)))
    end
end

function AS_SlipSync:update(dt)
    if g_server == nil or g_currentMission == nil then return end
    -- partie solo : rien à envoyer, pas de calcul en plus
    local mdi = g_currentMission.missionDynamicInfo
    if mdi ~= nil and mdi.isMultiplayer == false then return end
    self.timer = self.timer + (dt or 0)
    if self.timer < self.UPDATE_MS then return end
    self.timer = 0

    for _, vehicle in pairs(getVehicles()) do
        if vehicle ~= nil and vehicle.spec_wheels ~= nil
           and vehicle.getIsMotorStarted ~= nil and vehicle:getIsMotorStarted() then
            local maxSlip = calculateMaxSlip(vehicle)
            local wheelSlips = calculateWheelSlips(vehicle)
            g_server:broadcastEvent(AS_SlipSyncEvent.new(vehicle, maxSlip, wheelSlips), false)
            local now = g_time or 0
            if now - (self.lastDiag[vehicle] or -10000) >= 2000 then
                self.lastDiag[vehicle] = now
                print(string.format("[AS_SlipSync] SERVER sent vehicle=%s maxSlip=%s fl=%s fr=%s rl=%s rr=%s",
                    tostring(vehicle.getName ~= nil and vehicle:getName() or vehicle.typeName or "?"),
                    tostring(maxSlip), tostring(wheelSlips and wheelSlips.fl), tostring(wheelSlips and wheelSlips.fr),
                    tostring(wheelSlips and wheelSlips.rl), tostring(wheelSlips and wheelSlips.rr)))
            end
        end
    end
end

function AS_SlipSync:getMaxSlipPercent(vehicle)
    if g_server ~= nil then return calculateMaxSlip(vehicle) end
    local entry = self.cache[vehicle]
    if entry ~= nil and ((g_time or 0) - entry.receivedAt) <= self.STALE_MS then
        return entry.maxSlip
    end
    return nil
end

function AS_SlipSync:getWheelSlips(vehicle)
    if g_server ~= nil then return calculateWheelSlips(vehicle) end
    local entry = self.cache[vehicle]
    if entry ~= nil and ((g_time or 0) - entry.receivedAt) <= self.STALE_MS then
        return entry.wheelSlips
    end
    return nil
end

-- These wrappers are installed before SlipAlert.lua and SpeedHint.lua capture the functions.
AS.getMaxSlipPercent = function(vehicle) return AS_SlipSync:getMaxSlipPercent(vehicle) end
AS.getWheelSlips = function(vehicle) return AS_SlipSync:getWheelSlips(vehicle) end

addModEventListener(AS_SlipSync)
