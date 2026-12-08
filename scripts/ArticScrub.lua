-- AutoSwitch : ripage des véhicules qui tournent différentiels bloqués (articulés, et tous en mode MANUEL)
-- Fichier chargé par AutoSwitch.lua (après Common.lua, Diff.lua et SteerLimit.lua).

local isLockedValue, shClamp, isVehicleInField = AS.isLockedValue, AS.shClamp, AS.isVehicleInField

-------------------------------------------------------------------------------
-- (1.0.8.7) Sur un articulé (chargeuse, Oxbo, Ropa...), les blocages restent libres en
--   virage (1.0.8.6). Mais un essieu bloqué ne peut pas laisser tourner sa roue extérieure
--   plus vite que l'intérieure : les pneus ripent. AutoSwitch le simule, plus fort à
--   mesure que l'articulation est cassée (rien sous ARTIC_MIN) :
--   - la machine force : un léger freinage sur les roues de l'essieu bloqué (part du
--     frein du véhicule), donc le moteur est plus chargé ;
--   - à-coups : le freinage monte par instants, quand la gomme accroche puis glisse
--     (moins fort au champ, le sol meuble glisse déjà) ;
--   - les pneus de l'essieu bloqué s'usent plus vite (TireLife).
--   Rien en marche très lente, ni quand le joueur freine.
--   Mode MANUEL (Ctrl droit + Flèche haut) : vaut pour TOUS les véhicules. Les blocages restent
--   posés en virage et, comme avant, la physique ne reçoit que l'angle du seuil du blocage
--   (SteerLimit physScale) : les roues braquent à l'écran mais la machine va presque tout droit ;
--   ici elle force, donne des à-coups et use ses pneus en plus. Mode AUTO : AutoSwitch coupe
--   les blocages en virage, sauf sur les articulés (1.0.8.6), qui ripent donc aussi en AUTO.
--   Aucun fichier des autres mods n'est modifié.
-------------------------------------------------------------------------------
AS_ArticScrub = {}
AS_ArticScrub.ENABLED      = true
AS_ArticScrub.DEBUG        = false   -- (privé) lignes [AS_Ripage] dans log.txt ; false en public
AS_ArticScrub.ARTIC_MIN    = 0.10    -- part du braquage maximal sous laquelle rien ne ripe
AS_ArticScrub.MIN_KPH      = 1.0     -- en dessous : pas de ripage
AS_ArticScrub.BRAKE_SHARE  = 0.30    -- articulation à fond, essieu bloqué : 30 % du frein du véhicule (1.0.9.0 : 12 % pas senti)
AS_ArticScrub.JERK_MUL     = 1.5     -- à-coup : le freinage passe à x(1 + 1,5)
AS_ArticScrub.JERK_FIELD   = 0.5     -- au champ : à-coups moitié moins forts
AS_ArticScrub.JERK_MS      = { 250, 700, 1300 }   -- durée d'un à-coup, intervalle mini, maxi
AS_ArticScrub.WEAR_MUL     = 3.0     -- articulation à fond : usure des pneus x(1 + 3)
AS_ArticScrub.CHECK_MS     = 100
AS_ArticScrub.state = setmetatable({}, { __mode = "k" })
AS_ArticScrub.installed = false
AS_ArticScrub.timer = 0

local function dlog(fmt, ...)
    -- (1.0.8.9) écrit sans le filtre des logs AutoSwitch (Common.lua), sinon rien n'apparaît dans log.txt
    if AS_ArticScrub.DEBUG then (AS.rawPrint or print)("[AS_Ripage] " .. string.format(fmt, ...)) end
end

-- (1.0.9.1) vraie articulation seulement (même règle que SteerLimit)
local function isArtic(vehicle)
    if AS_Steer ~= nil and AS_Steer.isArticulated ~= nil then return AS_Steer.isArticulated(vehicle) end
    local spec = vehicle.spec_articulatedAxis
    return spec ~= nil and spec.componentJoint ~= nil
end

local function nameOf(vehicle)
    if vehicle.getFullName ~= nil then
        local ok, n = ASCall(vehicle.getFullName, vehicle)
        if ok and n ~= nil then return tostring(n) end
    end
    return tostring(vehicle.configFileName or "?")
end

-- part du braquage maximal (0 à 1)
function AS_ArticScrub.articFrac(vehicle)
    local rt = vehicle.rotatedTime or 0
    local maxR, minR = vehicle.maxRotTime, vehicle.minRotTime
    local st = AS_Steer ~= nil and AS_Steer.state ~= nil and AS_Steer.state[vehicle] or nil
    if st ~= nil and st.baseMax ~= nil then maxR = st.baseMax end
    if st ~= nil and st.baseMin ~= nil then minR = st.baseMin end
    if rt > 0 and type(maxR) == "number" and maxR > 0 then return shClamp(rt / maxR, 0, 1) end
    if rt < 0 and type(minR) == "number" and minR < 0 then return shClamp(rt / minR, 0, 1) end
    return 0
end

-- force de ripage (0 à 1) d'après l'articulation
function AS_ArticScrub.scrubFromFrac(frac)
    local m = AS_ArticScrub.ARTIC_MIN
    if frac <= m then return 0 end
    return shClamp((frac - m) / (1 - m), 0, 1)
end

-- roues motrices rangées par essieu (1 = avant, 2 = arrière), selon leur place sur la machine
local function wheelsByAxle(vehicle)
    local spec = vehicle.spec_wheels
    if spec == nil or type(spec.wheels) ~= "table" or #spec.wheels == 0 then return nil end
    local root = vehicle.rootNode
    if root == nil then return nil end
    local list, sum = {}, 0
    for _, wheel in ipairs(spec.wheels) do
        local node = wheel.node or (wheel.physics ~= nil and wheel.physics.node) or nil
        local repr = wheel.repr or (wheel.physics ~= nil and wheel.physics.repr) or node
        if repr ~= nil and repr ~= 0 then
            local ok, x, y, z = ASCall(getWorldTranslation, repr)
            if ok and x ~= nil then
                local okl, _, _, lz = ASCall(worldToLocal, root, x, y, z)
                if okl and lz ~= nil then
                    list[#list + 1] = { wheel = wheel, z = lz }
                    sum = sum + lz
                end
            end
        end
    end
    if #list < 2 then return nil end
    local mid = sum / #list
    local axles = { {}, {} }
    for _, e in ipairs(list) do
        local t = e.z >= mid and axles[1] or axles[2]   -- z local vers l'avant de la machine
        t[#t + 1] = e.wheel
    end
    return axles
end

local function clearVehicle(vehicle, st)
    if st.wheels ~= nil then
        for _, t in ipairs(st.wheels) do
            for _, wheel in ipairs(t) do
                wheel.__asScrub = nil
                if wheel.physics ~= nil then wheel.physics.__asScrubBrake = nil end
            end
        end
    end
    st.wheels = nil
end

function AS_ArticScrub:updateVehicle(vehicle, now)
    local st = self.state[vehicle]
    if st == nil then
        st = { nextJerk = 0, jerkEnd = 0, logged = 0 }
        self.state[vehicle] = st
    end
    local vd = vehicle.vData
    local is = vd ~= nil and vd.is or nil
    local locked = { is ~= nil and isLockedValue(is[1]) or false, is ~= nil and isLockedValue(is[2]) or false }
    -- sans 4x4, le seul blocage d'Enhanced Vehicle est celui du pont moteur (arrière), comme SteerLimit
    if not isArtic(vehicle) and AS.is4wd ~= nil and not AS.is4wd(vehicle) then
        locked = { false, locked[1] or locked[2] }
    end
    local kph = vehicle.getLastSpeed ~= nil and vehicle:getLastSpeed() or 0
    local braking = false
    if vehicle.getBrakePedal ~= nil then
        local ok, b = ASCall(vehicle.getBrakePedal, vehicle)
        braking = ok and type(b) == "number" and b > 0.05
    end
    local frac = AS_ArticScrub.articFrac(vehicle)
    local k = AS_ArticScrub.scrubFromFrac(frac)
    if k <= 0 or kph < self.MIN_KPH or braking or not (locked[1] or locked[2]) then
        if st.wheels ~= nil then clearVehicle(vehicle, st) end
        st.active = false
        return
    end
    if st.wheels == nil then st.wheels = wheelsByAxle(vehicle) end
    if st.wheels == nil then return end

    -- à-coups : la gomme accroche puis glisse
    if now >= st.nextJerk then
        local d, lo, hi = self.JERK_MS[1], self.JERK_MS[2], self.JERK_MS[3]
        st.jerkEnd = now + d
        st.nextJerk = now + d + lo + math.random() * (hi - lo)
        st.inField = isVehicleInField(vehicle) == true
    end
    local jerk = 1
    if now < st.jerkEnd then
        jerk = 1 + self.JERK_MUL * (st.inField and self.JERK_FIELD or 1) * k
    end

    local brakeForce = 0
    if vehicle.getBrakeForce ~= nil then
        local ok, b = ASCall(vehicle.getBrakeForce, vehicle)
        if ok and type(b) == "number" then brakeForce = b end
    end
    for idx = 1, 2 do
        local kk = locked[idx] and k or 0
        for _, wheel in ipairs(st.wheels[idx]) do
            wheel.__asScrub = kk > 0 and kk or nil
            if wheel.physics ~= nil then
                wheel.physics.__asScrubBrake = kk > 0 and (brakeForce * self.BRAKE_SHARE * kk * jerk) or nil
            end
        end
    end
    -- (1.0.8.9 bis) toutes les 2 s pendant le ripage : rayon réel du virage (vitesse / rotation de la
    --   machine) et bridage du braquage physique de SteerLimit (part de l'angle gardée, crochet posé)
    if not st.active or now - st.logged > 2000 then
        st.active = true
        st.logged = now
        local radius = -1
        if vehicle.rootNode ~= nil and getAngularVelocity ~= nil then
            local ok, _, wy = ASCall(getAngularVelocity, vehicle.rootNode)
            if ok and type(wy) == "number" and math.abs(wy) > 0.001 then radius = (kph / 3.6) / math.abs(wy) end
        end
        local scale = AS_Steer ~= nil and AS_Steer.phys ~= nil and AS_Steer.phys[vehicle] or nil
        local hooked = AS_Steer ~= nil and AS_Steer.physOrig ~= nil
        local calls = AS_Steer ~= nil and AS_Steer.scaledCalls or 0
        if AS_Steer ~= nil then AS_Steer.scaledCalls = 0 end
        dlog("%s : ripage %.0f %% (articulation %.0f %%, %.1f km/h, blocage %s%s, frein %.1f x %.2f) ; rayon réel %.1f m ; braquage physique gardé %s, crochet %s, %d appels réduits",
            nameOf(vehicle), k * 100, frac * 100, kph,
            locked[1] and "AV" or "", locked[2] and (locked[1] and "+AR" or "AR") or "", brakeForce,
            self.BRAKE_SHARE * k * jerk, radius, scale ~= nil and string.format("%.0f %%", scale * 100) or "tout", tostring(hooked), calls)
    end
end

-- freinage de ripage ajouté à la roue pendant l'appel physique
local function updatePhysics(self, superFunc, brakeForce, torque)
    local extra = self.__asScrubBrake
    if extra ~= nil and extra > 0 and AS_ArticScrub.ENABLED then
        return superFunc(self, (brakeForce or 0) + extra, torque)
    end
    return superFunc(self, brakeForce, torque)
end

function AS_ArticScrub:update(dt)
    if not self.ENABLED or g_currentMission == nil or g_server == nil then return end
    if not self.installed then
        self.installed = true
        if WheelPhysics ~= nil and WheelPhysics.updatePhysics ~= nil then
            WheelPhysics.updatePhysics = Utils.overwrittenFunction(WheelPhysics.updatePhysics, updatePhysics)
            dlog("ripage en virage différentiels bloqués actif (articulés, et tous en MANUEL)")
        end
    end
    self.timer = self.timer + (dt or 0)
    if self.timer < self.CHECK_MS then return end
    self.timer = 0
    local now = g_time or 0
    local vs = g_currentMission.vehicleSystem ~= nil and g_currentMission.vehicleSystem.vehicles or nil
    if type(vs) ~= "table" then return end
    for _, vehicle in pairs(vs) do
        if type(vehicle) == "table" and vehicle.vData ~= nil and (isArtic(vehicle)
            or (AS_Diff ~= nil and AS_Diff.isManual ~= nil and AS_Diff.isManual(vehicle))) then
            local ok, err = ASCall(self.updateVehicle, self, vehicle, now)
            if not ok then
                dlog("ERREUR %s : %s", nameOf(vehicle), tostring(err))
                self.state[vehicle] = { nextJerk = 0, jerkEnd = 0, logged = now }
            end
        elseif type(vehicle) == "table" then
            local st = self.state[vehicle]
            if st ~= nil and st.wheels ~= nil then clearVehicle(vehicle, st); st.active = false end
        end
    end
end

function AS_ArticScrub:deleteMap()
    self.state = setmetatable({}, { __mode = "k" })
    self.timer = 0
end

addModEventListener(AS_ArticScrub)
