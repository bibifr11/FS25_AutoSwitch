-- AutoSwitch : fenêtre Champs (Ctrl droit + C, ou clic sur l'icône à gauche de la mini-météo)
-- Fichier chargé par AutoSwitch.lua (après Weather.lua).

-------------------------------------------------------------------------------
-- v1.0.1.4 (TEST) : une ligne par champ possédé :
--   Champ      numéro du jeu ; champs réunis (un seul contour de sol de champ)
--              affichés sur une seule ligne « Champ 12 (+13) »
--   Culture    culture et stade (FieldState du jeu, lu au point central du champ)
--   Semis      date notée par AutoSwitch quand un semoir travaille sur le champ
--   Engrais    date du dernier passage (engrais, engrais liquide, fumier, lisier, digestat)
--   Herbicide  date du dernier passage d'herbicide
--   Récolte    « Prêt », « Idéal » ou mois estimé (calendrier de récolte de la culture dans le jeu)
-- v1.0.9.7 (TEST) : avec Precision Farming seulement, colonnes en plus :
--   Échant.    part du champ échantillonnée (carte de couverture de PF)
--   Azote      azote moyen actuel (kg/ha) sur la partie échantillonnée
--   Adventices part du champ où poussent des mauvaises herbes vivantes
--   Chaux      date du dernier chaulage (notée comme l'engrais)
--   pH         pH moyen actuel sur la partie échantillonnée
-- Le jeu ne garde aucune date : elles sont notées à partir de l'installation et
-- sauvegardées avec la partie (AutoSwitch_fields.xml). Un passage n'est noté que
-- quand au moins 10 % du champ a été travaillé (passages de bordure ignorés).
-------------------------------------------------------------------------------
local renderOverlay = (AS ~= nil and AS.renderOverlay) or renderOverlay   -- (perf 07/11) voir Common.lua
AS_Fields = {}
AS_Fields.FILE_NAME     = "AutoSwitch_fields.xml"
AS_Fields.MIN_SHARE     = 0.10    -- part du champ à travailler pour noter une date
AS_Fields.GAP_DAYS      = 2       -- passages séparés de plus de 2 jours = nouveau passage
AS_Fields.REFRESH_MS    = 2000    -- liste recalculée toutes les 2 s, fenêtre ouverte
AS_Fields.ROWS          = 14
AS_Fields.PF_REFRESH_MS = 10000   -- (1.0.9.7) valeurs Precision Farming relues toutes les 10 s, fenêtre ouverte
AS_Fields.PF_MIN_SAMPLED = 0.40  -- (1.1.0.0) part échantillonnée minimale pour afficher azote et pH
AS_Fields.PF_GRID       = 12      -- (1.0.9.7) grille de 12 x 12 points autour du champ (gardés : ceux dans le champ)
AS_Fields.DEBUG         = false   -- true : logs [AS_Champs] dans log.txt (privé : false en public)

AS_Fields.records = {}            -- [fieldId] = { sow = {date, fruit}, fert = {date, n}, herb = {date} }
AS_Fields.acc = {}                -- cumuls en cours [fieldId .. kind] = { m2, day, done }
AS_Fields.isOpen = false
AS_Fields.scroll = 0
AS_Fields.rows = nil
AS_Fields.lastCompute = -100000
AS_Fields.overlays = {}
AS_Fields.actionEventId = nil

local function log(fmt, ...)
    -- (1.0.8.9) sans le filtre des logs AutoSwitch (Common.lua) quand DEBUG est allumé (version privée)
    if AS_Fields.DEBUG then (AS.rawPrint or print)("[AS_Champs] " .. string.format(fmt, ...)) end
end

-------------------------------------------------------------------------------
-- Textes (même méthode que le registre)
-------------------------------------------------------------------------------
local frenchCache = nil
local function isFrench()
    if frenchCache ~= nil then return frenchCache end
    local french, known = false, false
    if getLanguage ~= nil and getLanguageCode ~= nil then
        local ok, code = ASCall(function() return getLanguageCode(getLanguage()) end)
        if ok and type(code) == "string" then
            known = true
            french = code:lower():sub(1, 2) == "fr"
        end
    end
    if not french and g_languageShortName ~= nil then
        known = true
        french = g_languageShortName == "fr"
    end
    if known and g_currentMission ~= nil then frenchCache = french end
    return french
end
local function T(fr, en)
    if isFrench() then return fr end
    return en
end

local function periodName(period)
    if g_i18n ~= nil and g_i18n.formatPeriod ~= nil then
        local ok, s = ASCall(g_i18n.formatPeriod, g_i18n, period, false)
        if ok and type(s) == "string" and s ~= "" then return s end
    end
    return T("Mois ", "Month ") .. tostring(period)
end

-------------------------------------------------------------------------------
-- Date du jeu
-------------------------------------------------------------------------------
local function gameDate()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if env == nil then return { mday = 0, period = 0, year = 0, dayInPeriod = 0 } end
    return {
        mday = env.currentMonotonicDay or env.currentDay or 0,
        period = env.currentPeriod or 0,
        year = env.currentYear or 0,
        dayInPeriod = env.currentDayInPeriod or 0,
    }
end

-- (1.0.9.8) date courte « Avril 10 » : mois et année seulement (Semis, Engrais, Herbicide, Chaux)
local function fmtShort(d)
    if d == nil then return nil end
    return string.format("%s %d", periodName(d.period or 0), d.year or 0)
end

local function fmtDate(d)
    if d == nil then return nil end
    local s = string.format("%s%d %s", T("Jour ", "Day "), d.dayInPeriod or 0, periodName(d.period or 0))
    local now = gameDate()
    if (d.year or 0) ~= now.year then s = s .. string.format(" %s%d", T("an ", "y"), d.year or 0) end
    return s
end

-------------------------------------------------------------------------------
-- Champs du jeu
-------------------------------------------------------------------------------
local function fieldId(field)
    if field == nil then return nil end
    if field.getId ~= nil then
        local ok, id = ASCall(field.getId, field)
        if ok and type(id) == "number" then return id end
    end
    if field.farmland ~= nil and type(field.farmland.id) == "number" then return field.farmland.id end
    return field.fieldId
end

local function getFields()
    local fm = g_fieldManager
    if fm == nil then return {} end
    if fm.getFields ~= nil then
        local ok, list = ASCall(fm.getFields, fm)
        if ok and type(list) == "table" then return list end
    end
    return fm.fields or {}
end

local function fieldAt(x, z)
    if g_fieldManager ~= nil and g_fieldManager.getFieldAtWorldPosition ~= nil then
        local ok, f = ASCall(g_fieldManager.getFieldAtWorldPosition, g_fieldManager, x, z)
        if ok and f ~= nil then return f end
    end
    if g_farmlandManager ~= nil and g_farmlandManager.getFarmlandAtWorldPosition ~= nil then
        local ok, fl = ASCall(g_farmlandManager.getFarmlandAtWorldPosition, g_farmlandManager, x, z)
        if ok and fl ~= nil and fl.field ~= nil then return fl.field end
    end
    return nil
end

local function farmId()
    if g_currentMission ~= nil and g_currentMission.getFarmId ~= nil then
        local ok, id = ASCall(g_currentMission.getFarmId, g_currentMission)
        if ok and id ~= nil then return id end
    end
    return 1
end

local function isOwned(field)
    local fl = field.farmland
    if fl == nil then return false end
    if g_farmlandManager ~= nil and g_farmlandManager.getFarmlandOwner ~= nil and fl.id ~= nil then
        local ok, owner = ASCall(g_farmlandManager.getFarmlandOwner, g_farmlandManager, fl.id)
        if ok and owner ~= nil then return owner == farmId() end
    end
    return fl.isOwned == true
end

local function fieldArea(field)
    return math.max(0.01, tonumber(field.areaHa) or 1) * 10000
end

-- état du sol à un point (FieldState du jeu)
local probe = nil
local function stateAt(x, z)
    if FieldState == nil or FieldState.new == nil then return nil end
    if probe == nil then probe = FieldState.new() end
    local ok = ASCall(probe.update, probe, x, z)
    if not ok then return nil end
    return {
        isValid = probe.isValid, fruit = probe.fruitTypeIndex, growth = probe.growthState or 0,
        groundType = probe.groundType, spray = probe.sprayLevel or 0, weed = probe.weedState or 0,
    }
end

-------------------------------------------------------------------------------
-- Passages notés (semoir, épandeur, pulvérisateur)
-------------------------------------------------------------------------------
local FERT_NAMES = { FERTILIZER = true, LIQUIDFERTILIZER = true, MANURE = true,
    LIQUIDMANURE = true, DIGESTATE = true }

local function fillTypeName(index)
    if index == nil or g_fillTypeManager == nil then return nil end
    local ft = g_fillTypeManager:getFillTypeByIndex(index)
    return ft ~= nil and ft.name or nil
end

local function pixelsToM2(area)
    if area == nil or area <= 0 or g_currentMission == nil then return 0 end
    local ok, ha = ASCall(MathUtil.areaToHa, area, g_currentMission:getFruitPixelsToSqm())
    if ok and type(ha) == "number" then return ha * 10000 end
    return 0
end

-- ajoute m2 travaillés pour un type de passage ; note la date quand 10 % du champ est atteint
function AS_Fields:addWork(vehicle, kind, m2, extra)
    if m2 <= 0 or vehicle == nil or vehicle.rootNode == nil then return end
    local x, _, z = getWorldTranslation(vehicle.rootNode)
    local field = fieldAt(x, z)
    local id = fieldId(field)
    if id == nil then return end
    local now = gameDate()
    local key = id .. ":" .. kind
    local a = self.acc[key]
    if a == nil or now.mday - a.day > self.GAP_DAYS or (extra ~= nil and a.extra ~= extra) then
        a = { m2 = 0, day = now.mday, done = false, extra = extra }
        self.acc[key] = a
    end
    a.m2 = a.m2 + m2
    a.day = now.mday
    if a.done or a.m2 < fieldArea(field) * self.MIN_SHARE then return end
    a.done = true
    local rec = self.records[id]
    if rec == nil then rec = {}; self.records[id] = rec end
    if kind == "sow" then
        rec.sow = { date = now, fruit = extra }
        rec.fert, rec.herb = nil, nil    -- nouvelle culture : on repart de zéro
        self.groupsDirty = true          -- un semis peut avoir réuni des champs
    elseif kind == "fert" then
        local n = (rec.fert ~= nil and rec.fert.n or 0) + 1
        rec.fert = { date = now, n = n, fill = extra }
    elseif kind == "herb" then
        rec.herb = { date = now }
    elseif kind == "lime" then
        rec.lime = { date = now }       -- (1.0.9.7) chaux : gardée au semis (ne dépend pas de la culture)
    end
    self.rows = nil
    log("champ %s : %s noté (%s, %.0f m² sur %.0f)", tostring(id), kind, tostring(extra), a.m2, fieldArea(field))
end

if Sprayer ~= nil and Sprayer.onEndWorkAreaProcessing ~= nil then
    Sprayer.onEndWorkAreaProcessing = Utils.appendedFunction(Sprayer.onEndWorkAreaProcessing, function(self, dt)
        if not self.isServer then return end
        local spec = self.spec_sprayer
        local wap = spec ~= nil and spec.workAreaParameters or nil
        if wap == nil or not wap.isActive then return end
        local name = fillTypeName(wap.sprayFillType)
        if name == nil then return end
        local kind = nil
        if name == "HERBICIDE" then kind = "herb" elseif FERT_NAMES[name] then kind = "fert" elseif name == "LIME" then kind = "lime" end
        if kind == nil then return end
        local ok, err = ASCall(AS_Fields.addWork, AS_Fields, self, kind, pixelsToM2(wap.lastTotalArea), name)
        if not ok then log("ERREUR pulvérisateur : %s", tostring(err)) end
    end)
    log("crochet pulvérisateur / épandeur posé")
end

if SowingMachine ~= nil and SowingMachine.onEndWorkAreaProcessing ~= nil then
    SowingMachine.onEndWorkAreaProcessing = Utils.appendedFunction(SowingMachine.onEndWorkAreaProcessing, function(self, dt)
        if not self.isServer then return end
        local spec = self.spec_sowingMachine
        local wap = spec ~= nil and spec.workAreaParameters or nil
        if wap == nil or (wap.lastChangedArea or 0) <= 0 then return end
        local ok, err = ASCall(AS_Fields.addWork, AS_Fields, self, "sow", pixelsToM2(wap.lastChangedArea), wap.seedsFruitType)
        if not ok then log("ERREUR semoir : %s", tostring(err)) end
    end)
    log("crochet semoir posé")
end

-------------------------------------------------------------------------------
-- Sauvegarde
-------------------------------------------------------------------------------
local function savegamePath()
    local mi = g_currentMission ~= nil and g_currentMission.missionInfo or nil
    local dir = mi ~= nil and mi.savegameDirectory or nil
    if dir == nil or dir == "" then return nil end
    return dir .. "/" .. AS_Fields.FILE_NAME
end

local function writeDate(xml, key, d)
    setXMLInt(xml, key .. "#day", d.mday or 0)
    setXMLInt(xml, key .. "#period", d.period or 0)
    setXMLInt(xml, key .. "#dayInPeriod", d.dayInPeriod or 0)
    setXMLInt(xml, key .. "#year", d.year or 0)
end

local function readDate(xml, key)
    if not hasXMLProperty(xml, key .. "#period") then return nil end
    return { mday = getXMLInt(xml, key .. "#day") or 0, period = getXMLInt(xml, key .. "#period") or 0,
        dayInPeriod = getXMLInt(xml, key .. "#dayInPeriod") or 0, year = getXMLInt(xml, key .. "#year") or 0 }
end

local function fruitName(index)
    local f = index ~= nil and g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByIndex(index) or nil
    return f ~= nil and f.name or nil
end

function AS_Fields:save()
    local path = savegamePath()
    if path == nil then return end
    local xml = createXMLFile("asFields", path, "fields")
    if xml == nil or xml == 0 then return end
    local i = 0
    for id, rec in pairs(self.records) do
        local key = string.format("fields.field(%d)", i)
        setXMLInt(xml, key .. "#id", id)
        if rec.sow ~= nil then
            writeDate(xml, key .. ".sow", rec.sow.date)
            local fn = fruitName(rec.sow.fruit)
            if fn ~= nil then setXMLString(xml, key .. ".sow#fruit", fn) end
        end
        if rec.fert ~= nil then
            writeDate(xml, key .. ".fert", rec.fert.date)
            setXMLInt(xml, key .. ".fert#n", rec.fert.n or 1)
            if rec.fert.fill ~= nil then setXMLString(xml, key .. ".fert#fill", rec.fert.fill) end
        end
        if rec.herb ~= nil then writeDate(xml, key .. ".herb", rec.herb.date) end
        if rec.lime ~= nil then writeDate(xml, key .. ".lime", rec.lime.date) end
        i = i + 1
    end
    -- (v1.0.1.4) champs réunis, pour ne pas les recalculer à chaque chargement
    if self.groups ~= nil and self.groupsOwned ~= nil then
        setXMLString(xml, "fields.groups#owned", self.groupsOwned)
        setXMLBool(xml, "fields.groups#dirty", self.groupsDirty == true)
        setXMLInt(xml, "fields.groups#method", AS_Fields.GROUP_METHOD)
        local chosen = {}
        for id in pairs(self.chosenMain) do chosen[#chosen + 1] = tostring(id) end
        if #chosen > 0 then setXMLString(xml, "fields.groups#main", table.concat(chosen, " ")) end
        local k = 0
        for id, root in pairs(self.groups) do
            if id ~= root then
                setXMLString(xml, string.format("fields.groups.join(%d)#ids", k), id .. " " .. root)
                k = k + 1
            end
        end
    end
    saveXMLFile(xml)
    delete(xml)
end

function AS_Fields:load()
    self.records = {}
    local path = savegamePath()
    if path == nil or not fileExists(path) then return end
    local xml = loadXMLFile("asFields", path)
    if xml == nil or xml == 0 then return end
    local i = 0
    while true do
        local key = string.format("fields.field(%d)", i)
        if not hasXMLProperty(xml, key) then break end
        local id = getXMLInt(xml, key .. "#id")
        if id ~= nil then
            local rec = {}
            local d = readDate(xml, key .. ".sow")
            if d ~= nil then
                local fn = getXMLString(xml, key .. ".sow#fruit")
                local f = fn ~= nil and g_fruitTypeManager ~= nil and g_fruitTypeManager:getFruitTypeByName(fn) or nil
                rec.sow = { date = d, fruit = f ~= nil and f.index or nil }
            end
            d = readDate(xml, key .. ".fert")
            if d ~= nil then
                rec.fert = { date = d, n = getXMLInt(xml, key .. ".fert#n") or 1, fill = getXMLString(xml, key .. ".fert#fill") }
            end
            d = readDate(xml, key .. ".herb")
            if d ~= nil then rec.herb = { date = d } end
            d = readDate(xml, key .. ".lime")
            if d ~= nil then rec.lime = { date = d } end
            self.records[id] = rec
        end
        i = i + 1
    end
    self.groups, self.groupsOwned, self.groupsDirty = nil, nil, false
    local owned = getXMLString(xml, "fields.groups#owned")
    if owned ~= nil then
        local groups = {}
        for id in owned:gmatch("%d+") do groups[tonumber(id)] = tonumber(id) end
        local k = 0
        while true do
            local v = getXMLString(xml, string.format("fields.groups.join(%d)#ids", k))
            if v == nil then break end
            local a, b = v:match("(%d+)%s+(%d+)")
            if a ~= nil then groups[tonumber(a)] = tonumber(b) end
            k = k + 1
        end
        self.groups, self.groupsOwned = groups, owned
        self.groupsDirty = getXMLBool(xml, "fields.groups#dirty") == true
        -- (1.0.8.0) réunions faites avant la relecture des passages : refaites une fois
        if (getXMLInt(xml, "fields.groups#method") or 1) < AS_Fields.GROUP_METHOD then self.groupsDirty = true end
        self.chosenMain = {}
        for id in (getXMLString(xml, "fields.groups#main") or ""):gmatch("%d+") do self.chosenMain[tonumber(id)] = true end
    end
    delete(xml)
    log("dates chargées pour %d champ(s), champs réunis %s", i, owned ~= nil and "repris de la sauvegarde" or "à calculer")
end

if FSCareerMissionInfo ~= nil and FSCareerMissionInfo.saveToXMLFile ~= nil then
    FSCareerMissionInfo.saveToXMLFile = Utils.appendedFunction(FSCareerMissionInfo.saveToXMLFile, function()
        local ok, err = ASCall(AS_Fields.save, AS_Fields)
        if not ok then print("[AS_Champs] ERREUR sauvegarde : " .. tostring(err)) end
    end)
end

function AS_Fields:loadMap()
    local ok, err = ASCall(self.load, self)
    if not ok then print("[AS_Champs] ERREUR chargement : " .. tostring(err)) end
    -- (1.0.9.4) réunions refaites à chaque chargement : le sol a pu changer depuis la sauvegarde
    self.groupsDirty = true
    print("[AS_Champs] module Champs accroché (Ctrl droit + C)")
end

function AS_Fields:deleteMap()
    self.records, self.acc, self.rows = {}, {}, nil
    self.groups, self.groupsOwned, self.groupsDirty, self.job = nil, nil, false, nil
    self.chosenMain, self.expanded = {}, {}
    self.isOpen = false
end

-------------------------------------------------------------------------------
-- Calcul des lignes
-------------------------------------------------------------------------------

-- texte du sol sans culture, d'après le type de sol du jeu
local function groundText(gt)
    if gt == nil or FieldGroundType == nil then return T("Sans culture", "No crop") end
    for name, v in pairs(FieldGroundType) do
        if v == gt and type(name) == "string" then
            local n = name:upper()
            if n:find("PLOW") then return T("Labouré", "Plowed") end
            if n:find("CULTIVAT") then return T("Déchaumé", "Cultivated") end
            if n:find("STUBBLE") then return T("Chaume", "Stubble") end
            if n:find("SEEDBED") or n:find("ROLL") then return T("Prêt à semer", "Seedbed") end
            if n:find("GRASS") then return T("Herbe", "Grass") end
        end
    end
    return T("Sans culture", "No crop")
end

local function growthMode()
    local mi = g_currentMission ~= nil and g_currentMission.missionInfo or nil
    return mi ~= nil and mi.growthMode or nil
end

-- (v1.0.1.5) premier et dernier stade récoltable d'une culture, calculés une fois par culture
local harvestRanges = {}
local function harvestRange(fruit, q)
    local key = fruit.index or fruit.name
    local r = harvestRanges[key]
    if r == nil then
        r = {}
        local top = fruit.maxHarvestingGrowthState or 0
        if fruit.cutState ~= nil and fruit.cutState > 1 then top = math.max(top, fruit.cutState - 1) end
        for s = 1, math.min(top, 15) do
            if q("getIsHarvestable", s) and not q("getIsWithered", s) and not q("getIsCut", s) then
                if r.first == nil then r.first = s end
                r.last = s
            end
        end
        harvestRanges[key] = r
    end
    return r.first, r.last
end

-- récolte : texte, couleur (« ready », « dead », « wait », « none »)
local function harvestInfo(fruit, gs)
    if fruit == nil or gs == nil or gs <= 0 then return "-", "none" end
    local function q(name, ...)
        if fruit[name] == nil then return nil end
        local ok, v = ASCall(fruit[name], fruit, ...)
        if ok then return v end
        return nil
    end
    if q("getIsWithered", gs) then return T("Fanée", "Withered"), "dead" end
    if q("getIsCut", gs) then return T("Récolté", "Harvested"), "done" end
    if q("getIsHarvestable", gs) or (fruit.minHarvestingGrowthState ~= nil and gs >= fruit.minHarvestingGrowthState
        and gs <= (fruit.maxHarvestingGrowthState or gs)) then
        -- (v1.0.1.5) culture récoltable sur plusieurs stades (ex. maïs ensilage) : le dernier est l'idéal
        local first, last = harvestRange(fruit, q)
        if first ~= nil and last ~= nil and first < last then
            if gs >= last then return T("Idéal", "Best"), "ready" end
            return string.format(T("Prêt (idéal %d/%d)", "Ready (best %d/%d)"), last, last), "ready"
        end
        return T("Prêt", "Ready"), "ready"
    end
    -- (v1.0.1.4) au-delà des stades de récolte : chaume, broyé ou roulé après la récolte
    if fruit.maxHarvestingGrowthState ~= nil and fruit.maxHarvestingGrowthState > 0 and gs > fruit.maxHarvestingGrowthState then
        return T("Récolté", "Harvested"), "done"
    end
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local cur = env ~= nil and env.currentPeriod or nil
    local mode = growthMode()
    if cur ~= nil and fruit.getIsHarvestableInPeriod ~= nil then
        for k = 1, 12 do
            local p = ((cur - 1 + k) % 12) + 1
            if q("getIsHarvestableInPeriod", mode, p) then
                return T("vers ", "about ") .. periodName(p), "wait"
            end
        end
    end
    return "-", "none"
end

local function fruitTitle(fruit)
    if fruit == nil then return nil end
    if fruit.fillType ~= nil and fruit.fillType.title ~= nil then return fruit.fillType.title end
    return tostring(fruit.name)
end

-------------------------------------------------------------------------------
-- (v1.0.1.4) Champs réunis : contour du sol de champ suivi une fois par champ, comme
-- l'ancien scanner de Courseplay (sans regarder le numéro du champ, donc un champ
-- réuni donne un seul contour). Un champ dont le centre est dans le contour d'un
-- autre fait partie du même groupe. Calcul étalé sur plusieurs images (PROBES_PER_FRAME
-- tests de sol au plus), gardé avec la partie, refait seulement si les champs possédés
-- changent ou après un semis.
-------------------------------------------------------------------------------
AS_Fields.GRID             = 2      -- m : pas du suivi de bord
AS_Fields.GROUP_METHOD     = 2      -- (1.0.8.0) version du calcul, gardée avec la partie
AS_Fields.LINK_STEP        = 0.5    -- (1.0.8.0) m : passage entre deux cases voisines relu à ce pas
AS_Fields.PROBES_PER_FRAME = 200
AS_Fields.MAX_TRACE_STEPS  = 8000
AS_Fields.groups = nil              -- [fieldId] = numéro du champ principal du groupe
AS_Fields.groupsOwned = nil         -- liste des champs possédés au moment du calcul (texte)
AS_Fields.groupsDirty = false
AS_Fields.job = nil
AS_Fields.chosenMain = {}         -- [fieldId] = true : champ principal choisi par le joueur
AS_Fields.expanded = {}           -- [groupe] = true : liste des champs dépliée
AS_Fields.nextCheck = 0

local N8 = { { 0, -1 }, { 1, -1 }, { 1, 0 }, { 1, 1 }, { 0, 1 }, { -1, 1 }, { -1, 0 }, { -1, -1 } }
local DIRS = { { 0, -1 }, { 1, 0 }, { 0, 1 }, { -1, 0 } }

local function isFieldGround(x, z)
    if FSDensityMapUtil ~= nil and FSDensityMapUtil.getFieldDataAtWorldPosition ~= nil and g_currentMission ~= nil then
        local y = getTerrainHeightAtWorldPos(g_currentMission.terrainRootNode, x, 0, z)
        local ok, onField = ASCall(FSDensityMapUtil.getFieldDataAtWorldPosition, x, y, z)
        if ok then return onField == true end
    end
    local st = stateAt(x, z)
    return st ~= nil and st.isValid and st.groundType ~= nil and st.groundType ~= 0
end

local function ownedList()
    local list = {}
    for _, field in ipairs(getFields()) do
        local id = fieldId(field)
        if id ~= nil and isOwned(field) then list[#list + 1] = { id = id, field = field } end
    end
    table.sort(list, function(a, b) return a.id < b.id end)
    return list
end

local function ownedKey(list)
    local t = {}
    for i, o in ipairs(list) do t[i] = tostring(o.id) end
    return table.concat(t, " ")
end

local function pointInPolygon(x, z, poly)
    local inside, j = false, #poly
    for i = 1, #poly do
        local xi, zi, xj, zj = poly[i][1], poly[i][2], poly[j][1], poly[j][2]
        if ((zi > z) ~= (zj > z)) and (x < (xj - xi) * (z - zi) / (zj - zi) + xi) then inside = not inside end
        j = i
    end
    return inside
end

local function polygonArea(poly)
    local a, j = 0, #poly
    for i = 1, #poly do
        a = a + (poly[j][1] + poly[i][1]) * (poly[j][2] - poly[i][2])
        j = i
    end
    return math.abs(a) * 0.5
end

-- prépare le suivi d'un champ (départ au centre, direction d)
local function newTrace(o, d)
    return { o = o, d = d or 1, phase = "walk", i = 0, j = 0, steps = 0, cells = {}, pts = {},
        x0 = o.field.posX or 0, z0 = o.field.posZ or 0 }
end

-- avance le suivi ; renvoie true quand le champ est fini (contour ou échec), et le nombre de tests faits
local function stepTrace(tr, budget)
    local G = AS_Fields.GRID
    local used = 0
    local function isF(i, j)
        local k = i .. "," .. j
        local v = tr.cells[k]
        if v == nil then
            v = isFieldGround(tr.x0 + i * G, tr.z0 + j * G)
            tr.cells[k] = v
            used = used + 1
        end
        return v
    end
    -- (1.0.8.0) une bande d'herbe ou un chemin plus étroit que la grille tombait entre deux
    --   cases (champs 76 + 77 réunis à tort) : le passage entre deux cases voisines est relu
    --   tous les LINK_STEP m, un seul point hors sol de champ coupe le passage
    local function linked(i1, j1, i2, j2)
        local a, b = i1 .. "," .. j1, i2 .. "," .. j2
        local k = a < b and (a .. "|" .. b) or (b .. "|" .. a)
        tr.links = tr.links or {}
        local v = tr.links[k]
        if v == nil then
            v = true
            local x1, z1 = tr.x0 + i1 * G, tr.z0 + j1 * G
            local dx, dz = (i2 - i1) * G, (j2 - j1) * G
            local n = math.max(1, math.ceil(math.sqrt(dx * dx + dz * dz) / AS_Fields.LINK_STEP))
            for s = 1, n - 1 do
                used = used + 1
                if not isFieldGround(x1 + dx * s / n, z1 + dz * s / n) then v = false break end
            end
            tr.links[k] = v
        end
        return v
    end
    while used < budget do
        if tr.phase == "walk" then
            if tr.steps == 0 and not isF(0, 0) then return true, used end
            local di, dj = DIRS[tr.d][1], DIRS[tr.d][2]
            if isF(tr.i + di, tr.j + dj) and linked(tr.i, tr.j, tr.i + di, tr.j + dj) and tr.steps < 2000 then
                tr.i, tr.j, tr.steps = tr.i + di, tr.j + dj, tr.steps + 1
            else
                tr.pi, tr.pj = tr.i, tr.j
                tr.bi, tr.bj = tr.i + di, tr.j + dj
                tr.si, tr.sj, tr.sbi, tr.sbj = tr.pi, tr.pj, tr.bi, tr.bj
                tr.phase, tr.steps = "trace", 0
            end
        else
            -- voisin de p par lequel on est arrivé (b), puis tour des 8 voisins dans le sens horaire
            local k0 = 1
            for k = 1, 8 do
                if tr.pi + N8[k][1] == tr.bi and tr.pj + N8[k][2] == tr.bj then k0 = k break end
            end
            local found = false
            local prevI, prevJ = tr.bi, tr.bj
            for n = 1, 8 do
                local k = ((k0 - 1 + n) % 8) + 1
                local ci, cj = tr.pi + N8[k][1], tr.pj + N8[k][2]
                if isF(ci, cj) and linked(tr.pi, tr.pj, ci, cj) then
                    tr.bi, tr.bj = prevI, prevJ
                    tr.pi, tr.pj = ci, cj
                    found = true
                    break
                end
                prevI, prevJ = ci, cj
            end
            if not found then return true, used end   -- une seule case de champ
            tr.steps = tr.steps + 1
            if tr.steps % 2 == 0 then tr.pts[#tr.pts + 1] = { tr.x0 + tr.pi * G, tr.z0 + tr.pj * G } end
            if (tr.pi == tr.si and tr.pj == tr.sj and tr.bi == tr.sbi and tr.bj == tr.sbj) or tr.steps > AS_Fields.MAX_TRACE_STEPS then
                tr.done = true
                return true, used
            end
        end
    end
    return false, used
end

-- (1.0.8.0) d'abord le détecteur de champ du jeu (celui de l'ouvrier : FieldCourseField.generateAtPosition),
--   étalé sur plusieurs images : il suit le vrai bord du sol, une bande d'herbe entre deux champs le coupe
--   (champs 76 + 77 réunis à tort par la grille de 2 m). Quelques champs à la fois, une mise à jour chacun
--   par image. Échec, pas de véhicule pour ses réglages ou contour sans le centre du champ : suivi de bord ci-dessous.
AS_Fields.GAME_BUDGET      = 0.00025  -- part de temps donnée au détecteur à chaque mise à jour
AS_Fields.GAME_MAX_UPDATES = 600      -- au-delà : suivi de bord
AS_Fields.GAME_PARALLEL    = 4        -- détecteurs en même temps

local function gameSettings()
    if FieldCourseField == nil or FieldCourseField.generateAtPosition == nil or FieldCourseSettings == nil
        or FieldCourseSettings.generate == nil then return nil end
    local list = {}
    if g_localPlayer ~= nil and g_localPlayer.getCurrentVehicle ~= nil then
        local ok, v = ASCall(g_localPlayer.getCurrentVehicle, g_localPlayer)
        if ok and v ~= nil then list[1] = v end
    end
    local vs = g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil and g_currentMission.vehicleSystem.vehicles or nil
    if type(vs) == "table" then
        for _, v in pairs(vs) do
            if #list >= 6 then break end
            if v ~= list[1] and type(v) == "table" and v.getAIMarkers ~= nil then list[#list + 1] = v end
        end
    end
    for _, v in ipairs(list) do
        local ok, st = ASCall(FieldCourseSettings.generate, v)
        if ok and st ~= nil then return st end
    end
    return nil
end

local function lineToPts(line)
    local out = {}
    if type(line) ~= "table" then return out end
    for i = 1, #line do
        local p = line[i]
        if type(p) == "table" then
            local x, z = p[1] or p.x, p[2] or p.z
            if x ~= nil and z ~= nil then out[#out + 1] = { x, z } end
        end
    end
    return out
end

local function startGame(g, settings)
    local o = g.o
    local x, z = o.field.posX or 0, o.field.posZ or 0
    local ok, cf = ASCall(FieldCourseField.generateAtPosition, x, z, settings, function(courseField, success)
        g.done, g.ok, g.result = true, success == true, courseField
    end)
    if not ok or cf == nil then
        g.done, g.ok = true, false
        log("champ %s : détecteur du jeu pas lancé (%s)", tostring(o.id), tostring(cf))
        return
    end
    g.course, g.updates = cf, 0
end

-- une mise à jour ; renvoie le contour (ou false si refusé) quand le détecteur a fini, nil sinon
local function stepGame(g, dt)
    if not g.done then
        g.updates = g.updates + 1
        local ok, running = ASCall(g.course.update, g.course, dt or 16, AS_Fields.GAME_BUDGET)
        if not ok or (running == false and not g.done) then
            g.done, g.ok = true, false
        elseif g.updates >= AS_Fields.GAME_MAX_UPDATES then
            g.done, g.ok = true, false
            log("champ %s : détecteur du jeu sans réponse après %d mises à jour", tostring(g.o.id), g.updates)
        end
        if not g.done then return nil end
    end
    g.course = nil
    local pts = {}
    if g.ok and g.result ~= nil and g.result.fieldRootBoundary ~= nil then
        pts = lineToPts(g.result.fieldRootBoundary.boundaryLine)
    end
    g.result = nil
    local x, z = g.o.field.posX or 0, g.o.field.posZ or 0
    if #pts < 3 or not pointInPolygon(x, z, pts) or polygonArea(pts) < fieldArea(g.o.field) * 0.5 then
        log("champ %s : détecteur du jeu refusé (%s), suivi de bord", tostring(g.o.id), g.ok and "contour sans le centre ou trop petit" or "champ pas trouvé")
        return false
    end
    log("champ %s : contour du détecteur du jeu (%d points, %.1f ha, %d mises à jour)", tostring(g.o.id), #pts,
        polygonArea(pts) / 10000, g.updates or 0)
    return pts
end

-- détecteurs du jeu : true quand tous ont fini (ou pas de détecteur)
function AS_Fields:stepGameJob(job, dt)
    if job.game == nil then
        job.game = { settings = gameSettings(), next = 1, running = {} }
        if job.game.settings == nil then
            log("détecteur du jeu indisponible (aucun véhicule) : suivi de bord")
            job.game.finished = true
        end
    end
    local gm = job.game
    if gm.finished then return true end
    while #gm.running < self.GAME_PARALLEL and gm.next <= #job.list do
        local g = { o = job.list[gm.next] }
        gm.next = gm.next + 1
        startGame(g, gm.settings)
        gm.running[#gm.running + 1] = g
    end
    for i = #gm.running, 1, -1 do
        local g = gm.running[i]
        local pts = stepGame(g, dt)
        if pts ~= nil then
            if pts then job.contours[g.o.id] = pts end
            table.remove(gm.running, i)
        end
    end
    if #gm.running == 0 and gm.next > #job.list then gm.finished = true end
    return gm.finished == true
end

function AS_Fields:startGroupJob(list)
    self.job = { list = list, index = 1, trace = nil, contours = {}, probes = 0, started = g_time }
    log("calcul des champs réunis lancé (%d champs possédés)", #list)
end

function AS_Fields:finishGroupJob()
    local job = self.job
    local list = job.list
    local parent = {}
    for _, o in ipairs(list) do parent[o.id] = o.id end
    local function find(x)
        while parent[x] ~= x do x = parent[x] end
        return x
    end
    for _, a in ipairs(list) do
        local poly = job.contours[a.id]
        if poly ~= nil then
            for _, b in ipairs(list) do
                if b.id ~= a.id and pointInPolygon(b.field.posX or 0, b.field.posZ or 0, poly) then
                    local ra, rb = find(a.id), find(b.id)
                    if ra ~= rb then
                        if ra < rb then parent[rb] = ra else parent[ra] = rb end
                    end
                end
            end
        end
    end
    local groups = {}
    for _, o in ipairs(list) do groups[o.id] = find(o.id) end
    self.groups = groups
    self.groupsOwned = ownedKey(list)
    self.groupsDirty = false
    self.groupsAt = g_time
    self.job = nil
    self.rows = nil
    local txt = {}
    for _, o in ipairs(list) do
        if groups[o.id] ~= o.id then txt[#txt + 1] = o.id .. "->" .. groups[o.id] end
    end
    log("champs réunis : %s (%d tests de sol, %.1f s)", #txt > 0 and table.concat(txt, ", ") or "aucun",
        job.probes, (g_time - job.started) / 1000)
end

function AS_Fields:update(dt)
    if g_currentMission == nil or g_currentMission.environment == nil then return end
    local job = self.job
    if job == nil then
        if g_time < self.nextCheck then return end
        self.nextCheck = g_time + 5000
        local list = ownedList()
        if #list > 0 and (self.groups == nil or self.groupsDirty or self.groupsOwned ~= ownedKey(list)) then
            self:startGroupJob(list)
        end
        return
    end
    local okG, gameDone = ASCall(self.stepGameJob, self, job, dt)
    if not okG then
        log("ERREUR détecteur du jeu : %s", tostring(gameDone))
        job.game = { finished = true }
    elseif not gameDone then
        return
    end
    local budget = self.PROBES_PER_FRAME
    while budget > 0 and self.job ~= nil do
        local o = job.list[job.index]
        if o ~= nil and job.contours[o.id] ~= nil then
            -- contour déjà donné par le détecteur du jeu
            job.trace, job.index = nil, job.index + 1
        elseif o == nil then
            local ok, err = ASCall(self.finishGroupJob, self)
            if not ok then log("ERREUR réunion : %s", tostring(err)); self.job = nil end
            return
        else
            if job.trace == nil then job.trace = newTrace(o, 1) end
            local ok, done, used = ASCall(stepTrace, job.trace, budget)
            if not ok then
                log("ERREUR contour champ %s : %s", tostring(o.id), tostring(done))
                done, used = true, budget
            end
            used = used or budget
            budget = budget - used
            job.probes = job.probes + used
            if done then
                local tr = job.trace
                local area = (tr.done and #tr.pts >= 3) and polygonArea(tr.pts) or 0
                if area >= fieldArea(o.field) * 0.5 then
                    job.contours[o.id] = tr.pts
                    job.trace, job.index = nil, job.index + 1
                elseif tr.d < 4 and tr.steps > 0 then
                    -- contour trop petit (îlot ou arbre dans le champ) : autre direction
                    job.trace = newTrace(o, tr.d + 1)
                else
                    log("champ %s : contour introuvable", tostring(o.id))
                    job.trace, job.index = nil, job.index + 1
                end
            end
        end
    end
end

local function laterDate(a, b)
    if a == nil then return b end
    if b == nil then return a end
    if (b.date.mday or 0) > (a.date.mday or 0) then return b end
    return a
end

-------------------------------------------------------------------------------
-- (1.0.9.7) Precision Farming : échantillons, azote, pH, adventices
-- Cartes lues comme le fait FS25_RealisticCropRotation (bitVectorMap, firstChannel,
-- numChannels, getNitrogenValueFromInternalValue, getPhValueFromInternalValue) ;
-- mauvaises herbes mortes = états de remplacement de l'herbicide (getHerbicideReplacements).
-------------------------------------------------------------------------------
local function hasPF()
    return g_modIsLoaded ~= nil and g_modIsLoaded["FS25_precisionFarming"] == true
end

local function pfObject()
    if g_precisionFarming ~= nil then return g_precisionFarming end
    local env = FS25_precisionFarming
    if type(env) == "table" and type(env.g_precisionFarming) == "table" then return env.g_precisionFarming end
    return nil
end

local function mapLayer(m, defFirst, defNum)
    if type(m) ~= "table" then return nil end
    local id = tonumber(m.bitVectorMap)
    local first = tonumber(m.firstChannel) or defFirst
    local num = tonumber(m.numChannels) or defNum
    if id == nil or id == 0 or first == nil or num == nil or num <= 0 or getBitVectorMapSize == nil then return nil end
    local size = getBitVectorMapSize(id)
    if type(size) ~= "number" or size <= 0 then return nil end
    return { id = id, first = first, num = num, size = size }
end

local function layerAt(L, x, z, ts)
    local lx = math.floor(L.size * (x + ts * 0.5) / ts)
    local lz = math.floor(L.size * (z + ts * 0.5) / ts)
    return getBitVectorMapPoint(L.id, lx, lz, L.first, L.num) or 0
end

local pfPts, pfDumped = {}, false
-- points de la grille qui tombent dans le champ (calculés une fois par champ)
local function fieldPoints(o)
    local pts = pfPts[o.id]
    if pts ~= nil then return pts end
    pts = {}
    local cx, cz = o.field.posX or 0, o.field.posZ or 0
    local n = AS_Fields.PF_GRID
    local half = math.sqrt(fieldArea(o.field)) * 1.2
    local step = 2 * half / n
    for i = 0, n - 1 do
        for j = 0, n - 1 do
            local x, z = cx - half + (i + 0.5) * step, cz - half + (j + 0.5) * step
            if fieldId(fieldAt(x, z)) == o.id then pts[#pts + 1] = { x, z } end
        end
    end
    if #pts == 0 then pts[1] = { cx, cz } end
    pfPts[o.id] = pts
    return pts
end

local function dumpTable(name, t)
    if type(t) ~= "table" then log("PF %s : %s", name, tostring(t)); return end
    local keys = {}
    for k, v in pairs(t) do keys[#keys + 1] = tostring(k) .. "=" .. (type(v) == "table" and "table" or tostring(v)) end
    local mt = getmetatable(t)
    if mt ~= nil and type(mt.__index) == "table" then
        for k, v in pairs(mt.__index) do if type(v) == "function" then keys[#keys + 1] = tostring(k) .. "()" end end
    end
    table.sort(keys)
    log("PF %s : %s", name, table.concat(keys, " "))
end

-- valeurs PF d'un groupe de champs : part échantillonnée, azote, pH, adventices
function AS_Fields:pfValues(group)
    local pf = pfObject()
    if pf == nil or g_currentMission == nil then return nil end
    if not pfDumped and self.DEBUG then
        pfDumped = true
        dumpTable("objet", pf)
        dumpTable("coverMap", pf.coverMap)
        dumpTable("nitrogenMap", pf.nitrogenMap)
        dumpTable("pHMap", pf.pHMap)
    end
    local ts = g_currentMission.terrainSize or 2048
    -- couverture : canaux du fichier PrecisionFarming.xml de PF si l'objet ne les donne pas
    local cover = mapLayer(pf.coverMap, 1, 4)
    local nMap, phMap = pf.nitrogenMap, pf.pHMap
    local nL = nMap ~= nil and nMap.getNitrogenValueFromInternalValue ~= nil and mapLayer(nMap) or nil
    local phL = phMap ~= nil and phMap.getPhValueFromInternalValue ~= nil and mapLayer(phMap) or nil
    local ws = g_currentMission.weedSystem
    local hasWeed = ws ~= nil and ws.getMapHasWeed ~= nil and ws:getMapHasWeed()
    local dead = {}
    if hasWeed and ws.getHerbicideReplacements ~= nil then
        local rd = ws:getHerbicideReplacements()
        if rd ~= nil and rd.weed ~= nil and rd.weed.replacements ~= nil then
            for _, t in pairs(rd.weed.replacements) do if t > 0 then dead[t] = true end end
        end
    end
    local total, sampled, weedy, nSum, phSum = 0, 0, 0, 0, 0
    -- (1.0.9.9) besoins : azote de la culture (getTargetLevelAtWorldPos) et pH optimal du type de sol,
    -- lus comme FS25_RealisticCropRotation
    local canNT = nL ~= nil and nMap.getTargetLevelAtWorldPos ~= nil
    local soil = pf.soilMap
    local canPhT = phL ~= nil and phMap.getOptimalPHValueForSoilTypeIndex ~= nil and soil ~= nil and soil.getTypeIndexAtWorldPos ~= nil
    local ntSum, ntN, phtSum, phtN = 0, 0, 0, 0
    local covHist = {}
    for _, o in ipairs(group) do
        for _, p in ipairs(fieldPoints(o)) do
            local x, z = p[1], p[2]
            total = total + 1
            local c = cover ~= nil and layerAt(cover, x, z, ts) or 0
            covHist[c] = (covHist[c] or 0) + 1
            if c > 0 then
                sampled = sampled + 1
                if nL ~= nil then nSum = nSum + layerAt(nL, x, z, ts) end
                if phL ~= nil then phSum = phSum + layerAt(phL, x, z, ts) end
                if canNT then
                    local t = tonumber((nMap:getTargetLevelAtWorldPos(x, z)))
                    if t ~= nil then ntSum, ntN = ntSum + t, ntN + 1 end
                end
                if canPhT then
                    local idx = soil:getTypeIndexAtWorldPos(x, z)
                    local opt = idx ~= nil and tonumber((phMap:getOptimalPHValueForSoilTypeIndex(idx))) or nil
                    if opt ~= nil and opt > 9 then opt = tonumber((phMap:getPhValueFromInternalValue(opt))) end
                    if opt ~= nil and opt > 0 then phtSum, phtN = phtSum + opt, phtN + 1 end
                end
            end
            if hasWeed then
                local st = stateAt(x, z)
                local w = st ~= nil and st.weed or 0
                if w > 0 and not dead[w] then weedy = weedy + 1 end
            end
        end
    end
    local r = { cover = cover ~= nil, sampled = total > 0 and sampled / total or 0,
        weed = hasWeed and total > 0 and weedy / total or nil }
    -- (1.1.0.0) moins de 40 % du champ échantillonné : pas de valeur d'azote ni de pH
    if sampled > 0 and sampled / total >= AS_Fields.PF_MIN_SAMPLED then
        if nL ~= nil then r.n = tonumber((nMap:getNitrogenValueFromInternalValue(nSum / sampled))) end
        if phL ~= nil then r.ph = tonumber((phMap:getPhValueFromInternalValue(phSum / sampled))) end
        if ntN > 0 then r.nT = tonumber((nMap:getNitrogenValueFromInternalValue(ntSum / ntN))) end
        if phtN > 0 then r.phT = phtSum / phtN end
    end
    if self.DEBUG then
        local h = {}
        for v, k in pairs(covHist) do h[#h + 1] = v .. ":" .. k end
        table.sort(h)
        local key = string.format("%s|%s|%s|%s", table.concat(h, " "), tostring(r.n), tostring(r.ph), tostring(weedy))
        local id = group[1] ~= nil and group[1].id or 0
        if self.pfLogged == nil then self.pfLogged = {} end
        if self.pfLogged[id] ~= key then
            self.pfLogged[id] = key
            log("PF champ %d : %d points, couverture (valeur:points) %s, azote %s/%s, pH %s/%s, adventices %d", id, total,
                table.concat(h, " "), tostring(r.n), tostring(r.nT), tostring(r.ph), tostring(r.phT), weedy)
        end
    end
    return r
end

-------------------------------------------------------------------------------
-- (1.1.0.5) Realistic Crop Rotation : maladies visibles et traitements en cours
-- Lus comme le HUD de RCR (RealisticCropRotationHud.addDiseaseLine / addTreatmentLine) :
-- disease:getState(farmlandId), isOutbreakVisible, getDisplayName, getOrderedGroups ;
-- grid:getProtectionCoverage(manager:getFieldRegion(farmlandId), famille) ;
-- RealisticCropRotationTreatmentLifecycle.getNematicidePeriodsRemaining(farmlandId).
-------------------------------------------------------------------------------
local function hasRCR()
    return g_modIsLoaded ~= nil and g_modIsLoaded["FS25_RealisticCropRotation"] == true
end

local function rcrEnv()
    local env = FS25_RealisticCropRotation
    if type(env) ~= "table" or type(env.RealisticCropRotation) ~= "table" then return nil end
    return env
end

function AS_Fields:rcrValues(group)
    local env = rcrEnv()
    if env == nil then return nil end
    local rcr = env.RealisticCropRotation
    local disease, grid, manager = rcr.disease, rcr.grid, rcr.manager
    if disease == nil then return nil end
    local names, seen = {}, {}
    local fung, nema, nemaLeft, nArea = 0, 0, nil, 0
    local farmlands = {}
    for _, o in ipairs(group) do
        local fl = o.field.farmland
        local fid = fl ~= nil and fl.id or nil
        if fid ~= nil and not farmlands[fid] then
            farmlands[fid] = true
            local states = disease:getState(fid)
            if states ~= nil and env.RealisticCropRotationDisease ~= nil then
                for _, e in ipairs(env.RealisticCropRotationDisease.getOrderedGroups()) do
                    local st = states[e.group]
                    if disease:isOutbreakVisible(e.group, st) and not seen[e.group] then
                        seen[e.group] = true
                        names[#names + 1] = disease:getDisplayName(e.group)
                    end
                end
            end
            if grid ~= nil and manager ~= nil and grid.getProtectionCoverage ~= nil then
                local region = manager:getFieldRegion(fid)
                if region ~= nil then
                    fung = math.max(fung, tonumber((grid:getProtectionCoverage(region, "FUNGICIDE"))) or 0)
                    nema = math.max(nema, tonumber((grid:getProtectionCoverage(region, "NEMATICIDE"))) or 0)
                end
            end
            local tl = env.RealisticCropRotationTreatmentLifecycle
            if tl ~= nil and tl.getNematicidePeriodsRemaining ~= nil then
                local left = tonumber((tl.getNematicidePeriodsRemaining(fid)))
                if left ~= nil and (nemaLeft == nil or left > nemaLeft) then nemaLeft = left end
            end
        end
    end
    local r = { names = names, fung = fung, nema = nema, nemaLeft = nemaLeft }
    if self.DEBUG then
        local id = group[1] ~= nil and group[1].id or 0
        local key = string.format("%s|%.2f|%.2f|%s", table.concat(names, ","), fung, nema, tostring(nemaLeft))
        if self.rcrLogged == nil then self.rcrLogged = {} end
        if self.rcrLogged[id] ~= key then
            self.rcrLogged[id] = key
            log("RCR champ %d : maladies [%s], fongicide %.0f %%, nématicide %.0f %% (reste %s périodes)", id,
                table.concat(names, ", "), fung * 100, nema * 100, tostring(nemaLeft))
        end
    end
    return r
end

local loggedStates = {}
function AS_Fields:compute()
    local owned = {}
    for _, o in ipairs(ownedList()) do
        o.st = stateAt(o.field.posX or 0, o.field.posZ or 0) or {}
        owned[#owned + 1] = o
    end
    -- groupes calculés (champ principal = plus petit numéro du groupe)
    local byRoot, order = {}, {}
    for _, o in ipairs(owned) do
        local root = self.groups ~= nil and self.groups[o.id] or o.id
        if byRoot[root] == nil then
            byRoot[root] = {}
            order[#order + 1] = root
        end
        table.insert(byRoot[root], o)
    end

    local rows = {}
    for _, root in ipairs(order) do
        local g = byRoot[root]
        local main = g[1]
        for _, m in ipairs(g) do if m.id == root then main = m end end
        for _, m in ipairs(g) do if self.chosenMain[m.id] then main = m end end
        local others = {}
        local sow, fert, herb, lime = nil, nil, nil, nil
        local area = 0
        for _, m in ipairs(g) do
            if m ~= main then others[#others + 1] = tostring(m.id) end
            local rec = self.records[m.id] or {}
            sow, fert, herb = laterDate(sow, rec.sow), laterDate(fert, rec.fert), laterDate(herb, rec.herb)
            lime = laterDate(lime, rec.lime)
            area = area + fieldArea(m.field)
        end
        local st = main.st
        local fruit = nil
        if st.fruit ~= nil and st.fruit ~= 0 and g_fruitTypeManager ~= nil then
            fruit = g_fruitTypeManager:getFruitTypeByIndex(st.fruit)
        end
        local name = string.format("%s %d", T("Champ", "Field"), main.id)
        if #g > 1 then name = name .. string.format(T(" (%d champs)", " (%d fields)"), #g) end
        local members = {}
        for _, m in ipairs(g) do members[#members + 1] = { id = m.id, area = fieldArea(m.field), main = m == main } end
        local hText, hKind = harvestInfo(fruit, st.growth)
        local crop, stage = nil, "-"
        if fruit ~= nil then
            if hKind == "done" then
                crop, stage = fruitTitle(fruit), T("chaume", "stubble")
            else
                local maxG = (fruit.minHarvestingGrowthState or 1)
                crop, stage = fruitTitle(fruit), string.format("%d/%d", math.min(st.growth, maxG), maxG)
            end
            local key = main.id .. ":" .. tostring(fruit.name) .. ":" .. tostring(st.growth)
            if not loggedStates[key] then
                loggedStates[key] = true
                log("champ %d : %s stade %s (récolte %s-%s, coupé %s, fané %s) -> %s", main.id, tostring(fruit.name),
                    tostring(st.growth), tostring(fruit.minHarvestingGrowthState), tostring(fruit.maxHarvestingGrowthState),
                    tostring(fruit.cutState), tostring(fruit.witheredState), hText)
            end
        else
            crop = groundText(st.groundType)
        end
        rows[#rows + 1] = { name = name, area = area, key = root, members = members, isGroup = #g > 1, crop = crop, stage = stage, hasFruit = fruit ~= nil and hKind ~= "done",
            sow = sow, fert = fert, herb = herb, lime = lime, spray = st.spray, harvest = hText, hKind = hKind }
        -- (1.0.9.7) valeurs Precision Farming, relues toutes les 10 s
        if hasPF() then
            self.pfCache = self.pfCache or {}
            local c = self.pfCache[root]
            if c == nil or g_time - c.t >= self.PF_REFRESH_MS or c.n ~= #g then
                local ok, v = ASCall(self.pfValues, self, g)
                if not ok then log("ERREUR Precision Farming : %s", tostring(v)); v = nil end
                c = { t = g_time, n = #g, v = v }
                self.pfCache[root] = c
            end
            rows[#rows].pf = c.v
        end
        -- (1.1.0.5) maladies et traitements Realistic Crop Rotation, relus toutes les 10 s
        if hasRCR() then
            self.rcrCache = self.rcrCache or {}
            local c = self.rcrCache[root]
            if c == nil or g_time - c.t >= self.PF_REFRESH_MS or c.n ~= #g then
                local ok, v = ASCall(self.rcrValues, self, g)
                if not ok then log("ERREUR Realistic Crop Rotation : %s", tostring(v)); v = nil end
                c = { t = g_time, n = #g, v = v }
                self.rcrCache[root] = c
            end
            rows[#rows].rcr = c.v
        end
    end
    return rows
end

-------------------------------------------------------------------------------
-- Dessin
-------------------------------------------------------------------------------
local C = {
    white = { 1, 1, 1, 1 },
    gray  = { 0.70, 0.73, 0.78, 1 },
    title = { 1.00, 0.80, 0.30, 1 },
    green = { 0.55, 0.90, 0.45, 1 },
    red   = { 1.00, 0.45, 0.40, 1 },
    blue  = { 0.45, 0.72, 1.00, 1 },
    orange = { 1.00, 0.65, 0.25, 1 },   -- (1.1.0.6)
}

local function uiScale()
    local s = 1
    if g_gameSettings ~= nil and g_gameSettings.getValue ~= nil then
        local ok, v = ASCall(g_gameSettings.getValue, g_gameSettings, "uiScale")
        if ok and type(v) == "number" and v > 0 then s = v end
    end
    return s
end

function AS_Fields:getIcon()
    local ov = self.overlays.icon
    if ov == nil then
        local path = Utils.getFilename("hud/as_fields.dds", AS_MOD_DIR)
        local ok, o = ASCall(createImageOverlay, path)
        if ok and o ~= nil and o ~= 0 then ov = o else
            ov = false
            print("[AS_Champs] icône introuvable : " .. tostring(path))
        end
        self.overlays.icon = ov
    end
    return ov or nil
end

function AS_Fields:draw()
    self.iconBox = nil
    if g_currentMission == nil then return end
    if g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible() then return end
    if self.isOpen then
        if self.rows == nil or g_time - self.lastCompute >= self.REFRESH_MS then
            self.lastCompute = g_time
            local ok, r = ASCall(self.compute, self)
            if ok then self.rows = r elseif not self.loggedError then
                self.loggedError = true
                print("[AS_Champs] erreur : " .. tostring(r))
            end
        end
        local ok, err = ASCall(self.drawPanel, self)
        if not ok and not self.loggedDrawError then
            self.loggedDrawError = true
            print("[AS_Champs] erreur d'affichage : " .. tostring(err))
        end
        return
    end
    local hud = g_currentMission.hud
    if hud ~= nil and hud.getIsVisible ~= nil and not hud:getIsVisible() then return end
    if (AS_Weather ~= nil and AS_Weather.isOpen) or (AS_Register ~= nil and AS_Register.isOpen) then return end
    ASCall(self.drawIcon, self)
end

-- icône à gauche de la mini-météo (ou en haut à droite si la mini-météo est coupée)
function AS_Fields:drawIcon()
    local ov = self:getIcon()
    if ov == nil then return end
    local sc = uiScale()
    local aspect = (g_screenWidth or 1920) / math.max(1, g_screenHeight or 1080)
    local function py(px) return px * sc / 1080 end
    local function pxw(px) return py(px) / aspect end
    local row3H = py(22)
    local h = py(48)
    local wb = AS_Weather ~= nil and AS_Weather.widgetBox or nil
    local x, ytop
    if wb ~= nil then
        h = math.min(py(64), math.max(py(36), wb.h - row3H))
        ytop = wb.y + wb.h
        x = wb.x - pxw(8)
    else
        ytop = 1 - py(20)
        x = 1 - pxw(560)
    end
    -- (v1.0.1.7) sous l'icône : flèche vers le haut et « Clique-moi », comme la mini-météo
    local hint = AS.L ~= nil and AS.L("vtpas_wx_clickMe") or "Click me"
    setTextBold(true)
    local tw = getTextWidth(py(12), hint)
    setTextBold(false)
    local iconW = h / aspect
    local w = math.max(iconW, pxw(6) + pxw(14) + pxw(4) + tw + pxw(6))
    x = math.max(0, x - w)
    local y = ytop - h
    self.iconBox = { x = x, y = y - row3H, w = w, h = h + row3H }
    setOverlayColor(ov, 1, 1, 1, self.iconHover and 1 or 0.92)
    renderOverlay(ov, x + (w - iconW) * 0.5, y, iconW, h)
    drawFilledRect(x, y - row3H, w, row3H, 0, 0, 0, 0.45)
    local arrow = AS_Weather ~= nil and AS_Weather.getOverlay ~= nil and AS_Weather:getOverlay("arrow") or nil
    local ax = x + pxw(6)
    if arrow ~= nil then
        setOverlayColor(arrow, 1, 1, 1, 1)
        if setOverlayRotation ~= nil then setOverlayRotation(arrow, 0, pxw(14) * 0.5, py(14) * 0.5) end
        renderOverlay(arrow, ax, y - row3H + py(4), pxw(14), py(14))
    end
    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextBold(true)
    setTextColor(1.00, 0.80, 0.30, 1)
    renderText(ax + pxw(18), y - row3H + py(6), py(12), hint)
    setTextBold(false)
    setTextColor(1, 1, 1, 1)
end

function AS_Fields:drawPanel()
    local sc = uiScale()
    local aspect = (g_screenWidth or 1920) / math.max(1, g_screenHeight or 1080)
    local function py(px) return px * sc / 1080 end
    local function pxw(px) return py(px) / aspect end
    local function text(x, y, size, s, col, align, bold)
        setTextAlignment(align or RenderText.ALIGN_LEFT)
        setTextBold(bold == true)
        local c = col or C.white
        setTextColor(c[1], c[2], c[3], c[4])
        renderText(x, y, py(size), tostring(s))
    end

    -- lignes affichées : un groupe déplié montre ses champs dessous (v1.0.1.6)
    local rows = {}
    for _, r in ipairs(self.rows or {}) do
        rows[#rows + 1] = r
        if r.isGroup and self.expanded[r.key] then
            for _, m in ipairs(r.members) do rows[#rows + 1] = { sub = true, parent = r, m = m } end
        end
    end
    local nShow = math.min(self.ROWS, #rows)
    local maxScroll = math.max(0, #rows - self.ROWS)
    self.scroll = math.max(0, math.min(self.scroll, maxScroll))
    local rowH, headH = 30, 30
    local Hpx = 44 + 14 + headH + math.max(1, nShow) * rowH + 40
    local pfOn = hasPF()   -- (1.0.9.7) colonnes Precision Farming
    local rcrOn = hasRCR() -- (1.1.0.5) colonnes Maladie et Traitement après Récolte
    local W, H = pxw((pfOn and 1590 or 1300) + (rcrOn and 300 or 0)), py(Hpx)
    local pad = pxw(18)
    local x0, y0 = 0.5 - W * 0.5, 0.5 - H * 0.5
    local top = y0 + H

    AS_drawPanelBg(x0, y0, W, H, py(44), py, pxw, 0.88)
    local ov = self:getIcon()
    if ov ~= nil then
        setOverlayColor(ov, 1, 1, 1, 1)
        renderOverlay(ov, x0 + pad, top - py(39), pxw(34), py(34))
    end
    text(x0 + pad + pxw(44), top - py(31), 20, T("Champs", "Fields"), C.title, nil, true)
    local now = gameDate()
    -- total des hectares possédés, en haut entre le titre et la date (v1.0.3.0)
    local total = 0
    for _, r in ipairs(self.rows or {}) do total = total + (r.area or 0) end
    text(x0 + W * 0.5, top - py(30), 15, string.format(T("%.1f ha possédés", "%.1f ha owned"), total / 10000), C.title, RenderText.ALIGN_CENTER, true)
    -- bouton X
    local bs, bw = py(30), pxw(30)
    local bx, by = x0 + W - pxw(8) - bw, top - py(7) - bs
    self.closeBox = { x = bx, y = by, w = bw, h = bs }
    drawFilledRect(bx, by, bw, bs, 0.75, 0.18, 0.15, self.closeHover and 1 or 0.85)
    text(bx + bw * 0.5, by + py(7), 18, "X", C.white, RenderText.ALIGN_CENTER, true)
    text(bx - pxw(12), top - py(30), 15, string.format("%s%d %s %s%d", T("Jour ", "Day "), now.dayInPeriod, periodName(now.period),
        T("an ", "y"), now.year), C.gray, RenderText.ALIGN_RIGHT)

    -- colonnes
    local cols = { 0, 290, 530, 630, 810, 1020, 1170 }
    local heads = { T("Champ", "Field"), T("Culture", "Crop"), T("Stade", "Stage"), T("Semis", "Sown"), T("Engrais", "Fertilizer"),
        T("Herbicide", "Herbicide"), T("Récolte", "Harvest") }
    -- (1.1.0.2) avec Precision Farming : Échant. après Culture, Azote avant Engrais,
    -- Adventices avant Herbicide, pH puis Chaux avant Récolte
    local pc = nil
    if pfOn then
        cols = { 0, 290, 580, 650, 880, 1110, 1420 }
        pc = { samp = 500, n = 770, weed = 1010, ph = 1220, lime = 1310 }
        heads[#heads + 1] = T("Échant.", "Samples")
        heads[#heads + 1] = T("Azote", "Nitrogen")
        heads[#heads + 1] = T("Adventices", "Weeds")
        heads[#heads + 1] = T("Chaux", "Lime")
        heads[#heads + 1] = T("pH", "pH")
    end
    local hx = { cols[1], cols[2], cols[3], cols[4], cols[5], cols[6], cols[7] }
    if pc ~= nil then
        hx[#hx + 1], hx[#hx + 2], hx[#hx + 3], hx[#hx + 4], hx[#hx + 5] = pc.samp, pc.n, pc.weed, pc.lime, pc.ph
    end
    local rc = nil
    if rcrOn then
        rc = { dis = cols[7] + 140, trt = cols[7] + 290 }
        heads[#heads + 1] = T("Maladie", "Disease")
        heads[#heads + 1] = T("Traitement", "Treatment")
        hx[#hx + 1], hx[#hx + 2] = rc.dis, rc.trt
    end
    local y = top - py(44) - py(14) - py(headH)
    for i, h in ipairs(heads) do text(x0 + pad + pxw(hx[i]), y + py(8), 15, h, C.title, nil, true) end
    drawFilledRect(x0 + pad, y + py(3), W - 2 * pad, py(1), 1, 1, 1, 0.15)

    if #rows == 0 then
        y = y - py(rowH)
        text(x0 + pad, y + py(8), 15, T("Aucun champ possédé.", "No owned field."), C.gray)
    end
    local before = T("avant suivi", "before tracking")
    local haX = x0 + pad + pxw(cols[2] - 20)
    local nameX = x0 + pad + pxw(26)
    self.toggleBoxes, self.pickBoxes = {}, {}
    for i = 1, nShow do
        local r = rows[i + self.scroll]
        y = y - py(rowH)
        if i % 2 == 0 then drawFilledRect(x0 + pad, y, W - 2 * pad, py(rowH), 1, 1, 1, 0.04) end
        local ty = y + py(9)
        if r.sub then
            -- champ d'un groupe : clic = champ principal
            local box = { x = x0 + pad, y = y, w = pxw(cols[2] - 10), h = py(rowH) }
            self.pickBoxes[#self.pickBoxes + 1] = { box = box, id = r.m.id, parent = r.parent }
            if self.pickHover == r.m.id then drawFilledRect(box.x, box.y, box.w, box.h, 0.45, 0.72, 1.00, 0.15) end
            local label = string.format("%s %d", T("Champ", "Field"), r.m.id) .. (r.m.main and "  *" or "")
            text(nameX + pxw(18), ty, 14, label, r.m.main and C.title or C.gray, nil, r.m.main)
            text(haX, ty, 13, string.format("%.1f ha", r.m.area / 10000), C.gray, RenderText.ALIGN_RIGHT)
            if i == 1 or rows[i + self.scroll - 1].sub ~= true then
                text(x0 + pad + pxw(cols[2]), ty, 13, T("clic sur un champ = champ principal", "click a field = main field"), C.gray)
            end
        else
        if r.isGroup then
            -- croix bleue : déplier / replier la liste des champs du groupe
            local s = py(20)
            local box = { x = x0 + pad, y = y + py(5), w = pxw(20), h = s }
            self.toggleBoxes[#self.toggleBoxes + 1] = { box = box, key = r.key }
            drawFilledRect(box.x, box.y, box.w, box.h, 0.20, 0.45, 0.85, self.toggleHover == r.key and 1 or 0.85)
            text(box.x + box.w * 0.5, box.y + py(3), 16, self.expanded[r.key] and "-" or "+", C.white, RenderText.ALIGN_CENTER, true)
        end
        text(nameX, ty, 15, r.name, C.white, nil, true)
        text(haX, ty, 13, string.format("%.1f ha", r.area / 10000), C.gray, RenderText.ALIGN_RIGHT)
        text(x0 + pad + pxw(cols[2]), ty, 15, r.crop, r.hasFruit and C.white or C.gray)
        text(x0 + pad + pxw(cols[3]), ty, 15, r.stage or "-", r.hasFruit and C.white or C.gray)
        -- semis
        text(x0 + pad + pxw(cols[4]), ty, 15, r.sow ~= nil and fmtShort(r.sow.date) or (r.hasFruit and before or "-"), r.sow ~= nil and C.white or C.gray)
        -- engrais
        local ft, fc
        if r.fert ~= nil then
            ft, fc = fmtShort(r.fert.date), C.white
            if (r.fert.n or 1) > 1 then ft = ft .. string.format(" (x%d)", r.fert.n) end
        elseif not hasPF() and (r.spray or 0) > 0 then
            ft, fc = before, C.gray
        else
            ft, fc = "-", C.gray
        end
        if not hasPF() and r.hasFruit then ft = ft .. string.format("  %d/2", r.spray or 0) end
        text(x0 + pad + pxw(cols[5]), ty, 15, ft, fc)
        -- herbicide
        text(x0 + pad + pxw(cols[6]), ty, 15, r.herb ~= nil and fmtShort(r.herb.date) or "-", r.herb ~= nil and C.white or C.gray)
        -- récolte
        local hc = C.gray
        if r.hKind == "ready" then hc = C.green elseif r.hKind == "dead" then hc = C.red elseif r.hKind == "wait" then hc = C.white end
        text(x0 + pad + pxw(cols[7]), ty, 15, r.harvest, hc, nil, r.hKind == "ready")
        -- (1.0.9.7) Precision Farming
        if pc ~= nil then
            local v = r.pf
            local st, sc_ = "-", C.gray
            if v ~= nil and v.cover then
                if v.sampled >= 0.95 then st, sc_ = T("ok", "ok"), C.green
                elseif v.sampled >= AS_Fields.PF_MIN_SAMPLED then st, sc_ = string.format("%d %%", math.floor(v.sampled * 100 + 0.5)), C.orange
                else st, sc_ = T("Obsolète", "Outdated"), C.red end
            end
            text(x0 + pad + pxw(pc.samp), ty, 15, st, sc_)
            -- (1.0.9.9) azote présent / besoin de la culture en kg/ha (« 60/150 »), pH actuel / optimal du sol
            -- (1.1.0.1) champ pas entièrement échantillonné : valeur actuelle arrondie, « ~ » devant
            -- (70-99 % : azote à 10 kg, pH à 0,5 ; 40-69 % : azote à 25 kg, pH à 1) ; le besoin reste exact
            local share = v ~= nil and v.sampled or 0
            local nStep, phStep, pre = 1, 0.1, ""
            if share < 0.995 then
                pre = "~"
                if share >= 0.70 then nStep, phStep = 10, 0.5 else nStep, phStep = 25, 1 end
            end
            local function rnd(x, st) return math.floor(x / st + 0.5) * st end
            local nt = "-"
            if v ~= nil and v.n ~= nil then
                nt = pre .. string.format("%d", rnd(v.n, nStep))
                if v.nT ~= nil then nt = nt .. string.format("/%d", math.floor(v.nT + 0.5)) end
            end
            -- (1.1.0.4) moins de 40 % échantillonné : « Obsolète » en rouge pour Azote, Adventices et pH
            local obs = v ~= nil and v.cover and v.sampled < AS_Fields.PF_MIN_SAMPLED
            local obsT = T("Obsolète", "Outdated")
            if obs then
                text(x0 + pad + pxw(pc.n), ty, 15, obsT, C.red)
                text(x0 + pad + pxw(pc.weed), ty, 15, obsT, C.red)
            else
            -- (1.1.0.6) couleurs : azote vert >= 100 % du besoin, orange 70-99 %, rouge < 70 % ;
            -- adventices vert <= 5 %, orange <= 20 %, rouge au-delà ; pH vert à 0,2 de l'idéal, orange à 0,5, rouge au-delà
            local nc = C.gray
            if v ~= nil and v.n ~= nil then
                nc = C.white
                if v.nT ~= nil then
                    local ratio = v.nT > 0 and v.n / v.nT or 1
                    nc = ratio >= 1 and C.green or (ratio >= 0.70 and C.orange or C.red)
                end
            end
            text(x0 + pad + pxw(pc.n), ty, 15, nt, nc)
            local wc = C.gray
            if v ~= nil and v.weed ~= nil then
                wc = v.weed <= 0.05 and C.green or (v.weed <= 0.20 and C.orange or C.red)
            end
            text(x0 + pad + pxw(pc.weed), ty, 15, v ~= nil and v.weed ~= nil and string.format("%d %%", math.floor(v.weed * 100 + 0.5)) or "-", wc)
            end
            text(x0 + pad + pxw(pc.lime), ty, 15, r.lime ~= nil and fmtShort(r.lime.date) or "-", r.lime ~= nil and C.white or C.gray)
            local pt = "-"
            if v ~= nil and v.ph ~= nil then
                pt = pre .. (phStep >= 1 and string.format("%d", rnd(v.ph, 1)) or string.format("%.1f", rnd(v.ph, phStep)))
                if v.phT ~= nil then pt = pt .. string.format("/%.1f", v.phT) end
            end
            if obs then pt = obsT end
            text(x0 + pad + pxw(pc.ph), ty, 15, pt,
                obs and C.red or (v ~= nil and v.ph ~= nil and (v.phT ~= nil and (math.abs(v.ph - v.phT) <= 0.2 and C.green
                    or (math.abs(v.ph - v.phT) <= 0.5 and C.orange or C.red)) or C.white) or C.gray))
        end
        -- (1.1.0.5) Realistic Crop Rotation
        if rc ~= nil then
            local v = r.rcr
            local dt, dc = "-", C.gray
            if v ~= nil and #v.names > 0 then
                dt, dc = v.names[1], C.red
                if #v.names > 1 then dt = dt .. string.format(" +%d", #v.names - 1) end
            end
            text(x0 + pad + pxw(rc.dis), ty, 15, dt, dc)
            local tt = {}
            -- (1.1.0.6) couverture sous 0,5 % ignorée (affichait « 0 % »)
            if v ~= nil and v.fung >= 0.005 then tt[#tt + 1] = string.format(T("Fongi. %d %%", "Fungi. %d %%"), math.floor(v.fung * 100 + 0.5)) end
            if v ~= nil and v.nema >= 0.005 then
                local s_ = string.format(T("Némat. %d %%", "Nemat. %d %%"), math.floor(v.nema * 100 + 0.5))
                if v.nemaLeft ~= nil then s_ = s_ .. string.format(" (%d)", v.nemaLeft) end
                tt[#tt + 1] = s_
            end
            text(x0 + pad + pxw(rc.trt), ty, 15, #tt > 0 and table.concat(tt, " ") or "-", #tt > 0 and C.white or C.gray)
        end
        end
    end
    local foot = T("Dates notées par AutoSwitch quand 10 % du champ est travaillé", "Dates recorded by AutoSwitch once 10 % of the field is worked")
    text(x0 + pad, y0 + py(12), 13, foot, C.gray)
    -- (1.1.0.1) légende Precision Farming
    if pfOn then
        text(x0 + pad + pxw(560), y0 + py(12), 13, T("Azote : présent/besoin   pH : actuel/idéal   ~ = approché (champ pas entièrement échantillonné)   Obsolète = moins de 40 % échantillonné",
            "Nitrogen: current/need   pH: current/ideal   ~ = approximate (field not fully sampled)   Outdated = less than 40 % sampled"), C.gray)
    end
    if maxScroll > 0 then
        text(x0 + W - pad, y0 + py(12), 13, T("molette pour défiler", "scroll with the mouse wheel"), C.gray, RenderText.ALIGN_RIGHT)
    end
    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextBold(false)
    setTextColor(1, 1, 1, 1)
end

-------------------------------------------------------------------------------
-- Ouverture, souris, touche
-------------------------------------------------------------------------------
function AS_Fields:setOpen(open)
    if open == self.isOpen then return end
    self.isOpen = open
    self.scroll = 0
    self.rows = nil
    self.expanded = {}
    self.closeBox, self.closeHover = nil, false
    if open then
        -- (1.0.9.4) champs réunis ou séparés en jeu : réunions refaites à l'ouverture (au plus une fois par minute)
        if self.job == nil and (self.groupsAt == nil or g_time - self.groupsAt > 60000) then
            self.groupsDirty = true
            self.nextCheck = 0
        end
        if AS_Weather ~= nil and AS_Weather.isOpen then AS_Weather:setOpen(false) end
        if AS_Register ~= nil and AS_Register.isOpen then AS_Register:setOpen(false) end
    end
    if g_inputBinding == nil or g_inputBinding.setShowMouseCursor == nil then return end
    if open then
        self.cursorBefore = g_inputBinding.getShowMouseCursor ~= nil and g_inputBinding:getShowMouseCursor() == true
        if not self.cursorBefore then ASCall(g_inputBinding.setShowMouseCursor, g_inputBinding, true) end
    elseif self.cursorBefore == false then
        ASCall(g_inputBinding.setShowMouseCursor, g_inputBinding, false)
    end
end

function AS_Fields.onToggle()
    AS_Fields:setOpen(not AS_Fields.isOpen)
end

local function inBox(b, px, py_)
    return b ~= nil and px >= b.x and px <= b.x + b.w and py_ >= b.y and py_ <= b.y + b.h
end

function AS_Fields:mouseEvent(posX, posY, isDown, isUp, button)
    if self.isOpen then
        self.closeHover = inBox(self.closeBox, posX, posY)
        self.toggleHover, self.pickHover = nil, nil
        local pick = nil
        for _, t in ipairs(self.toggleBoxes or {}) do
            if inBox(t.box, posX, posY) then self.toggleHover = t.key end
        end
        for _, p in ipairs(self.pickBoxes or {}) do
            if inBox(p.box, posX, posY) then self.pickHover, pick = p.id, p end
        end
        if isDown and button == Input.MOUSE_BUTTON_LEFT and self.closeHover then
            self:setOpen(false)
        elseif isDown and button == Input.MOUSE_BUTTON_LEFT and self.toggleHover ~= nil then
            self.expanded[self.toggleHover] = not self.expanded[self.toggleHover] or nil
        elseif isDown and button == Input.MOUSE_BUTTON_LEFT and pick ~= nil then
            -- (v1.0.1.6) champ principal choisi par le joueur, gardé avec la partie
            for _, m in ipairs(pick.parent.members) do self.chosenMain[m.id] = nil end
            self.chosenMain[pick.id] = true
            self.rows, self.lastCompute = nil, -100000
            log("champ principal du groupe : %d", pick.id)
        elseif isDown and button == Input.MOUSE_BUTTON_WHEEL_UP then
            self.scroll = math.max(0, self.scroll - 3)
        elseif isDown and button == Input.MOUSE_BUTTON_WHEEL_DOWN then
            self.scroll = self.scroll + 3
        end
        return
    end
    -- icône : un clic ouvre la fenêtre (curseur de la souris affiché)
    if g_inputBinding == nil or g_inputBinding.getShowMouseCursor == nil or g_inputBinding:getShowMouseCursor() ~= true then
        self.iconHover = false
        return
    end
    self.iconHover = inBox(self.iconBox, posX, posY)
    if self.iconHover and isUp and button == Input.MOUSE_BUTTON_LEFT then
        self:setOpen(true)
    end
end

local function registerToggle()
    if InputAction == nil or InputAction.AS_FIELDS == nil then return nil end
    local _, id = g_inputBinding:registerActionEvent(InputAction.AS_FIELDS, AS_Fields, AS_Fields.onToggle, false, true, false, true)
    if id ~= nil then
        g_inputBinding:setActionEventText(id, AS.L("input_AS_FIELDS"))
        g_inputBinding:setActionEventTextVisibility(id, false)
    end
    return id
end

if PlayerInputComponent ~= nil and PlayerInputComponent.registerActionEvents ~= nil then
    PlayerInputComponent.registerActionEvents = Utils.appendedFunction(PlayerInputComponent.registerActionEvents, function(self)
        if self.player == nil or not self.player.isOwner then return end
        g_inputBinding:beginActionEventsModification(PlayerInputComponent.INPUT_CONTEXT_NAME)
        if AS_Fields.actionEventId ~= nil then
            g_inputBinding:removeActionEvent(AS_Fields.actionEventId)
            AS_Fields.actionEventId = nil
        end
        AS_Fields.actionEventId = registerToggle()
        g_inputBinding:endActionEventsModification()
    end)
end

if Drivable ~= nil and Drivable.onRegisterActionEvents ~= nil then
    Drivable.onRegisterActionEvents = Utils.appendedFunction(Drivable.onRegisterActionEvents, function(self, isActiveForInput, isActiveForInputIgnoreSelection)
        if not self.isClient or not isActiveForInputIgnoreSelection then return end
        registerToggle()
    end)
end

function AS_Fields:delete()
    self.isOpen = false
    self.actionEventId = nil
    for _, ov in pairs(self.overlays) do
        if ov then delete(ov) end
    end
    self.overlays = {}
end

addModEventListener(AS_Fields)
