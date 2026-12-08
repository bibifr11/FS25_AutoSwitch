-- [AS TasSol DEBUT]
-- AutoSwitch : tas de culture laissés au sol
-- Fichier chargé par AutoSwitch.lua (après CoopPay.lua).

-------------------------------------------------------------------------------
-- (tas au sol) au changement de mois, les tas de culture posés au sol disparaissent
--   (céréales, maïs, colza, pommes de terre, herbe, foin, paille, menue paille,
--   ensilage...), SAUF la betterave (tout type dont le nom contient « BEET »).
--   Jamais touché : l'intérieur des silos couchés (bâchés ou non, 1 m de marge),
--   les zones des générateurs de tas, le fumier, la chaux, les engrais, etc.
--   MODE « previous » : un tas disparaît s'il était déjà là au changement de mois
--     précédent (au moins un mois au sol) ; un tas posé dans le mois reste.
--   MODE « all »      : tout tas de culture disparaît au prochain changement de mois.
--   Recherche étalée sur plusieurs images (2 ms par image au plus), serveur seulement.
--   Les cases vues au dernier changement de mois sont gardées avec la partie
--   (AutoSwitch_heaps.xml dans la sauvegarde).
--   (1.0.8.3) commande console « asClearHeaps » : efface tout de suite tous les tas de
--   culture (mêmes règles), sans changer le décompte des mois.
--   (1.0.8.4) silo couché bâché (fermentation ou fermenté) : seul son contenu (bâche /
--   ensilage) est protégé ; la menue paille ou l'herbe restée à côté de la bâche, entre
--   les murs, est effacée. Silo ouvert (en remplissage ou en vidage) : tout protégé.
--   (1.0.8.5) un silo chargé fermenté depuis la sauvegarde reste inscrit en « remplissage »
--   chez le gestionnaire des tas : ses zones ne sont plus relues là, seul l'état du silo compte.
-------------------------------------------------------------------------------
AS_GroundHeaps = {}
AS_GroundHeaps.ENABLED   = true
AS_GroundHeaps.MODE      = "all"   -- "all" (choix de Fabien 29/11) ou "previous"
AS_GroundHeaps.FILE_NAME = "AutoSwitch_heaps.xml"
AS_GroundHeaps.ROOT      = 128     -- m : taille des blocs de départ
AS_GroundHeaps.CELL      = 8       -- m : taille d'une case retenue
AS_GroundHeaps.MIN_CELL  = 1       -- m : plus petite case au bord d'un silo
AS_GroundHeaps.MARGIN    = 1.0     -- m : marge autour des silos couchés
AS_GroundHeaps.BUDGET    = 0.002   -- s : temps de recherche par image
AS_GroundHeaps.EXTRA_NAMES = { "STRAW", "CHAFF", "SILAGE", "GRASS_WINDROW", "DRYGRASS_WINDROW",
    "ALFALFA_WINDROW", "DRYALFALFA_WINDROW", "CLOVER_WINDROW", "DRYCLOVER_WINDROW" }

AS_GroundHeaps.lastKey = nil   -- année * 100 + mois du dernier passage terminé
AS_GroundHeaps.prev    = {}    -- cases avec un tas au dernier passage : clé -> true
AS_GroundHeaps.scan    = nil   -- passage en cours

local TAG = "[AS_GroundHeaps]"

local function monthKey()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if env == nil or env.currentPeriod == nil then return nil end
    return (env.currentYear or 0) * 100 + env.currentPeriod
end

local function now()
    if getTimeSec ~= nil then return getTimeSec() end
    return nil
end

-------------------------------------------------------------------------------
-- Types de culture (betterave exclue)
-------------------------------------------------------------------------------
local function cropFillTypes()
    local set, list = {}, {}
    local fm, ftm = g_fruitTypeManager, g_fillTypeManager
    local function add(ft)
        if ft == nil or set[ft] then return end
        local name = ftm ~= nil and ftm:getFillTypeNameByIndex(ft) or nil
        if name == nil then return end
        if string.find(string.upper(name), "BEET", 1, true) then return end
        if g_densityMapHeightManager ~= nil and g_densityMapHeightManager.getDensityMapHeightTypeByFillTypeIndex ~= nil then
            local ok, ht = ASCall(g_densityMapHeightManager.getDensityMapHeightTypeByFillTypeIndex, g_densityMapHeightManager, ft)
            if ok and ht == nil then return end
        end
        set[ft] = true
        list[#list + 1] = { index = ft, name = name }
    end
    if fm ~= nil and fm.getFruitTypes ~= nil then
        for _, fruit in ipairs(fm:getFruitTypes()) do
            if fm.getFillTypeIndexByFruitTypeIndex ~= nil then
                local ok, ft = ASCall(fm.getFillTypeIndexByFruitTypeIndex, fm, fruit.index)
                if ok then add(ft) end
            end
            if fm.getWindrowFillTypeIndexByFruitTypeIndex ~= nil then
                local ok, ft = ASCall(fm.getWindrowFillTypeIndexByFruitTypeIndex, fm, fruit.index)
                if ok then add(ft) end
            end
        end
    end
    if ftm ~= nil then
        for _, n in ipairs(AS_GroundHeaps.EXTRA_NAMES) do add(ftm:getFillTypeIndexByName(n)) end
        -- types d'ensilage ajoutés par d'autres mods (Advanced Silage Types...)
        if ftm.getFillTypes ~= nil then
            for _, d in ipairs(ftm:getFillTypes()) do
                if d.name ~= nil and string.find(string.upper(d.name), "SILAGE", 1, true) then add(d.index) end
            end
        end
    end
    return list
end

-------------------------------------------------------------------------------
-- Zones protégées : silos couchés, générateurs de tas
-------------------------------------------------------------------------------
local function addArea(out, a, skip)
    if type(a) ~= "table" or (skip ~= nil and skip[a]) then return end
    if type(a.sx) == "number" and type(a.wx) == "number" and type(a.hx) == "number" then
        out[#out + 1] = { sx = a.sx, sz = a.sz, wx = a.wx, wz = a.wz, hx = a.hx, hz = a.hz }
    elseif type(a.area) == "table" then
        addArea(out, a.area, skip)
    end
end

local function addNodes(out, s, w, h)
    if s == nil or w == nil or h == nil then return end
    local sx, _, sz = getWorldTranslation(s)
    local wx, _, wz = getWorldTranslation(w)
    local hx, _, hz = getWorldTranslation(h)
    out[#out + 1] = { sx = sx, sz = sz, wx = wx, wz = wz, hx = hx, hz = hz }
end

-- (1.0.8.4) silo bâché : seuls la bâche (fermentation) et l'ensilage restent protégés
local function addSilo(out, silo, done)
    if silo == nil then return end
    if done ~= nil and silo.bunkerSiloArea ~= nil then done[silo.bunkerSiloArea] = true end
    local n = #out
    addArea(out, silo.bunkerSiloArea)
    if #out > n and BunkerSilo ~= nil
        and (silo.state == BunkerSilo.STATE_CLOSED or silo.state == BunkerSilo.STATE_FERMENTED) then
        local only = {}
        if silo.fermentingFillType ~= nil then only[silo.fermentingFillType] = true end
        if silo.outputFillType ~= nil then only[silo.outputFillType] = true end
        out[#out].onlyTypes = only
    end
end

local function protectedAreas()
    local out, done = {}, {}
    local ps = g_currentMission ~= nil and g_currentMission.placeableSystem or nil
    if ps ~= nil and type(ps.placeables) == "table" then
        for _, p in ipairs(ps.placeables) do
            local b = p.spec_bunkerSilo
            if b ~= nil and b.bunkerSilo ~= nil then addSilo(out, b.bunkerSilo, done) end
            local mb = p.spec_multiBunkerSilo
            if mb ~= nil and type(mb.bunkerSilos) == "table" then
                for _, silo in ipairs(mb.bunkerSilos) do addSilo(out, silo, done) end
            end
            local hs = p.spec_heapSpawner
            if hs ~= nil and type(hs.spawnAreas) == "table" then
                for _, a in ipairs(hs.spawnAreas) do ASCall(addNodes, out, a.start, a.width, a.height) end
            end
        end
    end
    -- zones de silo inscrites auprès du gestionnaire des tas (silos d'autres mods)
    local dm = g_densityMapHeightManager
    if dm ~= nil then
        for name, t in pairs(dm) do
            if type(t) == "table" and type(name) == "string" and string.find(string.lower(name), "area", 1, true) then
                for k, v in pairs(t) do
                    addArea(out, k, done)
                    addArea(out, v, done)
                end
            end
        end
    end
    return out
end

-- la case [x0,x1] x [z0,z1] touche-t-elle le parallélogramme a (marge comprise) ?
local function project(ax, az, pts)
    local lo, hi = math.huge, -math.huge
    for i = 1, #pts, 2 do
        local d = pts[i] * ax + pts[i + 1] * az
        if d < lo then lo = d end
        if d > hi then hi = d end
    end
    return lo, hi
end

local function touches(a, x0, z0, x1, z1)
    local m = AS_GroundHeaps.MARGIN
    x0, z0, x1, z1 = x0 - m, z0 - m, x1 + m, z1 + m
    local qx, qz = a.wx + a.hx - a.sx, a.wz + a.hz - a.sz
    local P = { a.sx, a.sz, a.wx, a.wz, a.hx, a.hz, qx, qz }
    local C = { x0, z0, x1, z0, x0, z1, x1, z1 }
    local axes = { 1, 0, 0, 1, -(a.wz - a.sz), a.wx - a.sx, -(a.hz - a.sz), a.hx - a.sx }
    for i = 1, #axes, 2 do
        local ax, az = axes[i], axes[i + 1]
        if ax ~= 0 or az ~= 0 then
            local plo, phi = project(ax, az, P)
            local clo, chi = project(ax, az, C)
            if phi < clo or chi < plo then return false end
        end
    end
    return true
end

local function touchesAny(areas, x0, z0, x1, z1, ft)
    for _, a in ipairs(areas) do
        if (a.onlyTypes == nil or a.onlyTypes[ft]) and touches(a, x0, z0, x1, z1) then return true end
    end
    return false
end

local function cellKey(ft, x, z, s)
    return string.format("%s:%d:%d:%d", ft, math.floor(x * 10 + 0.5), math.floor(z * 10 + 0.5), math.floor(s * 10 + 0.5))
end

local function parseKey(k)
    local name, x, z, s = string.match(k, "^([^:]+):(%-?%d+):(%-?%d+):(%d+)$")
    if name == nil then return nil end
    return name, tonumber(x) / 10, tonumber(z) / 10, tonumber(s) / 10
end

-------------------------------------------------------------------------------
-- Passage : recherche des tas, puis effacement
-------------------------------------------------------------------------------
function AS_GroundHeaps:startScan(key, removeNow, manual)
    local types = cropFillTypes()
    local areas = protectedAreas()
    local size = (g_currentMission ~= nil and g_currentMission.terrainSize) or 2048
    local half = size / 2
    local stack = {}
    local root = self.ROOT
    for _, t in ipairs(types) do
        local x = -half
        while x < half do
            local z = -half
            while z < half do
                stack[#stack + 1] = { t.index, t.name, x, z, root }
                z = z + root
            end
            x = x + root
        end
    end
    self.scan = { key = key, removeNow = removeNow, manual = manual, stack = stack, areas = areas, found = {}, toRemove = nil, removed = 0 }
    print(string.format("%s recherche des tas (%d types de culture, %d zones de silo protégées)", TAG, #types, #areas))
end

-- un élément de la pile : vrai si fini
function AS_GroundHeaps:scanStep(sc)
    local item = table.remove(sc.stack)
    if item == nil then return true end
    local ft, name, x, z, s = item[1], item[2], item[3], item[4], item[5]
    local ok, lvl = ASCall(DensityMapHeightUtil.getFillLevelAtArea, ft, x, z, x + s, z, x, z + s)
    if not ok or lvl == nil or lvl <= 0 then return false end
    local near = touchesAny(sc.areas, x, z, x + s, z + s, ft)
    if s > self.CELL or (near and s > self.MIN_CELL) then
        local h = s / 2
        sc.stack[#sc.stack + 1] = { ft, name, x, z, h }
        sc.stack[#sc.stack + 1] = { ft, name, x + h, z, h }
        sc.stack[#sc.stack + 1] = { ft, name, x, z + h, h }
        sc.stack[#sc.stack + 1] = { ft, name, x + h, z + h, h }
    elseif not near then
        sc.found[cellKey(name, x, z, s)] = { ft = ft, x = x, z = z, s = s, lvl = lvl }
    end
    return false
end

function AS_GroundHeaps:finishScan(sc)
    local remove, keep = {}, {}
    for k, c in pairs(sc.found) do
        if sc.removeNow and (sc.manual or self.MODE == "all" or self.prev[k] == true) then
            remove[#remove + 1] = c
        else
            keep[k] = true
        end
    end
    local liters = 0
    for _, c in ipairs(remove) do
        liters = liters + (c.lvl or 0)
        ASCall(DensityMapHeightUtil.removeFromGroundByArea, c.x, c.z, c.x + c.s, c.z, c.x, c.z + c.s, c.ft)
    end
    self.prev = keep
    self.lastKey = sc.key
    self.scan = nil
    local nKeep = 0
    for _ in pairs(keep) do nKeep = nKeep + 1 end
    local msg = string.format("%s %s : %d cases effacées (%d l), %d cases gardées jusqu'au mois prochain",
        TAG, sc.manual and "asClearHeaps" or "changement de mois", #remove, math.floor(liters), nKeep)
    if sc.manual and AS ~= nil and AS.rawPrint ~= nil then AS.rawPrint(msg) else print(msg) end
end

-------------------------------------------------------------------------------
-- Sauvegarde / chargement
-------------------------------------------------------------------------------
local function savegamePath()
    local mi = g_currentMission ~= nil and g_currentMission.missionInfo or nil
    local dir = mi ~= nil and mi.savegameDirectory or nil
    if dir == nil or dir == "" then return nil end
    return dir .. "/" .. AS_GroundHeaps.FILE_NAME
end

function AS_GroundHeaps:save()
    if self.lastKey == nil then return end
    local path = savegamePath()
    if path == nil then return end
    local xml = createXMLFile("asHeaps", path, "heaps")
    if xml == nil or xml == 0 then return end
    setXMLInt(xml, "heaps#month", self.lastKey)
    local i = 0
    for k in pairs(self.prev) do
        setXMLString(xml, string.format("heaps.cell(%d)#k", i), k)
        i = i + 1
    end
    saveXMLFile(xml)
    delete(xml)
end

function AS_GroundHeaps:load()
    self.lastKey, self.prev, self.scan = nil, {}, nil
    local path = savegamePath()
    if path == nil or not fileExists(path) then return end
    local xml = loadXMLFile("asHeaps", path)
    if xml == nil or xml == 0 then return end
    self.lastKey = getXMLInt(xml, "heaps#month")
    local i = 0
    while true do
        local k = getXMLString(xml, string.format("heaps.cell(%d)#k", i))
        if k == nil then break end
        if parseKey(k) ~= nil then self.prev[k] = true end
        i = i + 1
    end
    delete(xml)
    print(string.format("%s %d cases de tas en mémoire (mois %s)", TAG, i, tostring(self.lastKey)))
end

if FSCareerMissionInfo ~= nil and FSCareerMissionInfo.saveToXMLFile ~= nil then
    FSCareerMissionInfo.saveToXMLFile = Utils.appendedFunction(FSCareerMissionInfo.saveToXMLFile, function()
        local ok, err = ASCall(AS_GroundHeaps.save, AS_GroundHeaps)
        if not ok then print(TAG .. " ERREUR sauvegarde : " .. tostring(err)) end
    end)
end

function AS_GroundHeaps:loadMap()
    local ok, err = ASCall(self.load, self)
    if not ok then print(TAG .. " ERREUR chargement : " .. tostring(err)) end
    if addConsoleCommand ~= nil then
        addConsoleCommand("asClearHeaps", "AutoSwitch : efface tout de suite les tas de culture au sol (sauf betterave)", "consoleClear", self)
    end
end

-- (1.0.8.3) commande console : passage immédiat, tout est effacé
function AS_GroundHeaps:consoleClear()
    local mission = g_currentMission
    if mission == nil or not mission:getIsServer() then return "asClearHeaps : seulement sur le serveur / en solo" end
    if self.scan ~= nil then return "asClearHeaps : recherche déjà en cours, patienter quelques secondes" end
    local key = self.lastKey or monthKey()
    if key == nil then return "asClearHeaps : date du jeu introuvable" end
    self:startScan(key, true, true)
    return "asClearHeaps : recherche lancée, résultat dans la console dans quelques secondes"
end

function AS_GroundHeaps:update(dt)
    if not self.ENABLED then return end
    local mission = g_currentMission
    if mission == nil or not mission:getIsServer() or DensityMapHeightUtil == nil then return end
    local sc = self.scan
    if sc == nil then
        local key = monthKey()
        if key == nil then return end
        if self.lastKey == nil then
            -- première fois : mois noté, rien n'est effacé
            if self.MODE == "all" then self.lastKey = key else self:startScan(key, false) end
        elseif key > self.lastKey then
            self:startScan(key, true)
        end
        return
    end
    local ok, err = ASCall(function()
        local t0 = now()
        local n = 0
        while true do
            if self:scanStep(sc) then
                self:finishScan(sc)
                return
            end
            n = n + 1
            if t0 ~= nil then
                if now() - t0 > self.BUDGET then return end
            elseif n >= 50 then
                return
            end
        end
    end)
    if not ok then
        print(TAG .. " ERREUR passage : " .. tostring(err))
        self.scan = nil
        self.lastKey = monthKey()
    end
end

function AS_GroundHeaps:deleteMap()
    if removeConsoleCommand ~= nil then removeConsoleCommand("asClearHeaps") end
    self.lastKey, self.prev, self.scan = nil, {}, nil
end

addModEventListener(AS_GroundHeaps)
-- [AS TasSol FIN]
