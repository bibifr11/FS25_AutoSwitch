-- AutoSwitch : alerte rouge de patinage
-- Fichier chargé par AutoSwitch.lua (après Common.lua).

local vtpInfo, L, showTimedNotification, getVtpClass, isAutoDriveActive, isCourseplayActive, isVehicleInField, getVehicles, getEvClass, getMaxSlipPercent, getRearSlipPercent, asState, isLockedValue, shClamp, shSmootherstep, getMudClass, shGetControlledVehicle
    = AS.vtpInfo, AS.L, AS.showTimedNotification, AS.getVtpClass, AS.isAutoDriveActive, AS.isCourseplayActive, AS.isVehicleInField, AS.getVehicles, AS.getEvClass, AS.getMaxSlipPercent, AS.getRearSlipPercent, AS.asState, AS.isLockedValue, AS.shClamp, AS.shSmootherstep, AS.getMudClass, AS.shGetControlledVehicle

-------------------------------------------------------------------------------
-- v1.8 : alerte rouge quand un véhicule patine trop longtemps.
--   Patinage >= ALERT_PERCENT pendant ALERT_SECONDS -> message ROUGE.
--   Tant que le patinage continue, l'alerte est répétée toutes les REPEAT_MS.
--   ALERT_PERCENT = 0 désactive l'alerte. Réglable dans le menu Paramètres.
-------------------------------------------------------------------------------
AS_SlipAlert = {}
AS_SlipAlert.ENABLED       = true
AS_SlipAlert.ALERT_PERCENT = 80
AS_SlipAlert.ALERT_SECONDS = 5
AS_SlipAlert.REPEAT_MS     = 10000
AS_SlipAlert.CHECK_MS      = 200
AS_SlipAlert.state = setmetatable({}, { __mode = "k" })   -- (v1.0.0.83) véhicule vendu oublié

local function notifySlipAlert(vehicle, slip, seconds)
    if g_currentMission == nil then return end

    local name = vehicle:getName()
    if vehicle.getFullName ~= nil then
        name = vehicle:getFullName() or name
    end
    local text = string.format(L("vtpas_alert_slip"), name, slip, seconds)

    -- Notification de type "critique" (rouge) ; repli : avertissement clignotant (rouge aussi)
    showTimedNotification("alert", FSBaseMission ~= nil and FSBaseMission.INGAME_NOTIFICATION_CRITICAL or nil, text)
end

-- (1.0.9.5) détail de chaque roue quand l'alerte sonne (interrupteur AS_SlipAlert du menu Logs)
local function logSlipDetail(vehicle, slip)
    if AS_LOGS == nil or AS_LOGS["AS_SlipAlert"] ~= true then return end
    local ws = vehicle.spec_wheels
    local vehSpeed = math.abs(vehicle:getLastSpeed() or 0) / 3.6
    print(string.format("[AS_SlipAlert] %s : patinage %.0f%% | vitesse vehicule %.2f m/s | %d roues",
        vehicle:getName(), slip, vehSpeed, (ws ~= nil and ws.wheels ~= nil) and #ws.wheels or 0))
    if ws == nil or ws.wheels == nil then return end
    for i, wheel in ipairs(ws.wheels) do
        local p = wheel.physics or wheel
        local node   = wheel.node or p.node
        local shape  = p.wheelShape or wheel.wheelShape
        local radius = p.radius or wheel.radius
        local contact = p.hasGroundContact
        if contact == nil then contact = wheel.hasGroundContact end
        local axle = nil
        if node ~= nil and shape ~= nil then
            local ok, a = ASCall(getWheelShapeAxleSpeed, node, shape)
            if ok then axle = a end
        end
        local wheelSpeed = (axle ~= nil and radius ~= nil) and math.abs(axle) * radius or nil
        local ground = nil
        if AS.wheelGroundSpeed ~= nil then
            local okg, g = ASCall(AS.wheelGroundSpeed, wheel, vehSpeed)
            if okg then ground = g end
        end
        local ref = wheel.repr or wheel.driveNode or node
        local dirTxt = "?"
        if ref ~= nil and ref ~= 0 then
            local okd, dx, dy, dz = ASCall(localDirectionToWorld, ref, 0, 0, 1)
            local okv, vdx, vdy, vdz = ASCall(localDirectionToWorld, vehicle.rootNode, 0, 0, 1)
            if okd and okv and dx ~= nil and vdx ~= nil then
                dirTxt = string.format("%.2f", dx * vdx + dy * vdy + dz * vdz)
            end
        end
        local wslip = (wheelSpeed ~= nil and ground ~= nil and wheelSpeed > 0) and (wheelSpeed - ground) / wheelSpeed * 100 or nil
        print(string.format("[AS_SlipAlert]   roue %d : roue %s m/s | sol %s m/s | rayon %s | contact %s | axe/vehicule %s | patinage %s%% | repr %s",
            i,
            wheelSpeed ~= nil and string.format("%.2f", wheelSpeed) or "nil",
            ground ~= nil and string.format("%.2f", ground) or "nil",
            radius ~= nil and string.format("%.3f", radius) or "nil",
            tostring(contact), dirTxt,
            wslip ~= nil and string.format("%.0f", wslip) or "nil",
            tostring(wheel.repr ~= nil)))
    end
end

function AS_SlipAlert:update(dt)
    if not self.ENABLED or self.ALERT_PERCENT <= 0
       or g_currentMission == nil or g_server == nil then
        return
    end
    -- (27/10) tous les véhicules parcourus toutes les 100 ms (plus à chaque image)
    self.loopTimer = (self.loopTimer or 0) + (dt or 0)
    if self.loopTimer < 100 then return end
    self.loopTimer = 0

    for _, vehicle in pairs(getVehicles()) do
        if vehicle.spec_wheels ~= nil
           and vehicle.getIsMotorStarted ~= nil and vehicle:getIsMotorStarted() then

            local st = self.state[vehicle]
            if st == nil then
                st = { since = nil, lastAlert = nil, lastCheck = -10000 }
                self.state[vehicle] = st
            end

            if (g_time - st.lastCheck) >= self.CHECK_MS then
                st.lastCheck = g_time
                local slip = getMaxSlipPercent(vehicle)

                if slip ~= nil and slip >= self.ALERT_PERCENT then
                    st.since = st.since or g_time
                    if (g_time - st.since) >= self.ALERT_SECONDS * 1000
                       and (st.lastAlert == nil or (g_time - st.lastAlert) >= self.REPEAT_MS) then
                        st.lastAlert = g_time
                        ASCall(logSlipDetail, vehicle, slip)
                        notifySlipAlert(vehicle, slip, self.ALERT_SECONDS)
                    end
                else
                    st.since, st.lastAlert = nil, nil
                end
            end
        end
    end
end

function AS_SlipAlert:delete()
    self.state = setmetatable({}, { __mode = "k" })
end

addModEventListener(AS_SlipAlert)
