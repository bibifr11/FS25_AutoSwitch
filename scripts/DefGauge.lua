-- [AS DEF DEBUT]
-- AutoSwitch : jauge AdBlue (mod DEF) intégrée au compteur du jeu
-- Fichier chargé par AutoSwitch.lua (après Common.lua).
-------------------------------------------------------------------------------
-- v1.0.8.1 : seulement si FS25_DefModPack est chargé.
--   * Une colonne de plus dans le compteur, à droite du carburant : icône AdBlue
--     et barre verticale bleue, même taille que la barre de carburant du jeu.
--   * Sous 20 % la barre clignote.
--   * L'affichage du mod DEF (tous ses designs, son bandeau « AdBlue vide »,
--     sa zone de déplacement à la souris) est masqué : sa fonction de lecture
--     du niveau rend « pas d'AdBlue » à son propre affichage. La consommation et
--     la limite de puissance du mod DEF ne changent pas.
--   Aucun fichier du mod DEF n'est modifié.
-------------------------------------------------------------------------------
AS_DefGauge = {}
AS_DefGauge.MOD_NAME = "FS25_DefModPack"
AS_DefGauge.BLINK_RATIO = 0.20                   -- clignote sous 20 %
AS_DefGauge.COLOR = { 0.012, 0.10, 1.0, 1 }      -- bleu (linéaire), comme la maquette
AS_DefGauge.SECTION_PX = 30                      -- largeur d'une colonne du compteur (fuelOffsetX du jeu)
AS_DefGauge.SCALE_PX = 21                        -- largeur de fond d'une colonne (fuelBarScaleWidth du jeu)
AS_DefGauge.ICON_SLICE = "adblue.adm_icon"       -- icône blanche de l'atlas du mod DEF
AS_DefGauge.readLevel = nil                      -- fonction de lecture d'origine du mod DEF
AS_DefGauge.patched = false
AS_DefGauge.icon = nil
AS_DefGauge.iconTried = false
AS_DefGauge.logged = false

local function defLoaded()
    return g_modIsLoaded ~= nil and g_modIsLoaded[AS_DefGauge.MOD_NAME] == true
end

-- Lecture du niveau par la fonction du mod DEF ; son propre affichage reçoit nil.
local function patchDef()
    if AS_DefGauge.patched then return true end
    if not defLoaded() then return false end
    local ext = AS.modGlobal(AS_DefGauge.MOD_NAME, "SpeedMeterDisplayExt")
    if type(ext) ~= "table" or type(ext.getVehicleAdBlueLevelAndCapacity) ~= "function" then return false end
    local orig = ext.getVehicleAdBlueLevelAndCapacity
    AS_DefGauge.readLevel = orig
    ext.getVehicleAdBlueLevelAndCapacity = function(vehicle)
        if AS_DefGauge.patched then return nil, nil end
        return orig(vehicle)
    end
    AS_DefGauge.patched = true
    if not AS_DefGauge.logged then
        AS_DefGauge.logged = true
        print("[AutoSwitch] jauge AdBlue intégrée au compteur, affichage du mod DEF masqué")
    end
    return true
end

local function getLevel(vehicle)
    if vehicle == nil or AS_DefGauge.readLevel == nil then return nil, nil end
    local ok, lvl, cap = ASCall(AS_DefGauge.readLevel, vehicle)
    if not ok or lvl == nil or cap == nil or cap <= 0 then return nil, nil end
    return lvl, cap
end

local function getIcon(display)
    if AS_DefGauge.icon == nil and not AS_DefGauge.iconTried then
        AS_DefGauge.iconTried = true
        if g_overlayManager ~= nil then
            local ok, ov = ASCall(g_overlayManager.createOverlay, g_overlayManager, AS_DefGauge.ICON_SLICE, 0, 0, 0, 0)
            if ok and ov ~= nil then AS_DefGauge.icon = ov end
        end
    end
    local icon = AS_DefGauge.icon
    if icon ~= nil then
        local w, h = display:scalePixelValuesToScreenVector(26, 26)
        icon:setDimension(w, h)
    end
    return icon
end

local function drawGauge(display, x, y, lvl, cap)
    local bar = display.bar
    if bar == nil or display.barMaxScaleWidth == nil then return end

    local icon = getIcon(display)
    if icon ~= nil then
        icon:setColor(1, 1, 1, 1)
        icon:setPosition(x + (display.fuelIconOffsetX or 0) + display:scalePixelToScreenWidth(2),
            y + (display.fuelIconOffsetY or 0) + display:scalePixelToScreenHeight(2))
        icon:render()
    end

    -- fond noir de la barre (comme le carburant)
    local bx, by = x + (display.fuelBarOffsetX or 0), y + (display.fuelBarOffsetY or 0)
    bar:setColor(0, 0, 0, 1)
    bar:setMiddlePart(nil, display.barMaxScaleWidth, nil)
    bar:setPosition(bx, by)
    bar:render()

    local ratio = math.max(0, math.min(1, lvl / cap))
    if ratio > 0 then
        local c = AS_DefGauge.COLOR
        local a = c[4]
        if ratio < AS_DefGauge.BLINK_RATIO then
            a = math.abs(math.cos((g_time or 0) / 300))
        end
        bar:setColor(c[1], c[2], c[3], a)
        bar:setMiddlePart(nil, math.max(0, math.min(display.barMaxScaleWidth, display.barMaxScaleWidth * ratio)), nil)
        bar:setPosition(bx, by)
        bar:render()
    end
    -- barre remise comme le jeu la laisse (pleine largeur)
    bar:setMiddlePart(nil, display.barMaxScaleWidth, nil)
end

-- Compteur : une colonne ajoutée à droite, le reste décalé d'une colonne à gauche.
if SpeedMeterDisplay ~= nil and type(SpeedMeterDisplay.draw) == "function" then
    local origDraw = SpeedMeterDisplay.draw
    SpeedMeterDisplay.draw = function(self, ...)
        local vehicle = self.vehicle
        if vehicle == nil or not self.isVehicleDrawSafe or vehicle.spec_motorized == nil
            or self.sectionOffsetX == nil or self.fuelBarScaleWidth == nil or not patchDef() then
            return origDraw(self, ...)
        end
        local lvl, cap = getLevel(vehicle)
        if lvl == nil then
            return origDraw(self, ...)
        end

        local secW = self:scalePixelToScreenWidth(AS_DefGauge.SECTION_PX)
        local scaleW = self:scalePixelToScreenWidth(AS_DefGauge.SCALE_PX)
        local oldSection, oldScale = self.sectionOffsetX, self.fuelBarScaleWidth
        self.sectionOffsetX = oldSection - secW
        self.fuelBarScaleWidth = oldScale + scaleW
        local ok, r1, r2 = ASCall(origDraw, self, ...)
        self.sectionOffsetX, self.fuelBarScaleWidth = oldSection, oldScale
        if not ok then error(r1) end

        local posX, posY = self:getPosition()
        local x = posX + oldSection + (self.fuelOffsetX or -secW)
        local y = posY + (self.sectionOffsetY or 0) + (self.fuelOffsetY or 0)
        ASCall(drawGauge, self, x, y, lvl, cap)
        return r1, r2
    end
end

function AS_DefGauge:deleteMap()
    if self.icon ~= nil then
        self.icon:delete()
        self.icon = nil
    end
    self.iconTried = false
end

addModEventListener(AS_DefGauge)
-- [AS DEF FIN]
