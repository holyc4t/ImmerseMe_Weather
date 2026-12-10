-- ImmerseMe: Weather - minimap sky orb, compact minimap readout, slash commands.
local ADDON, ns = ...

local floor, sqrt, max, min = math.floor, math.sqrt, math.max, math.min
local MEDIA = ns.MEDIA
local db
local CycleStyle    -- defined with the settings, used by the click handlers

local DEFAULTS = {
	fahrenheit  = false,    -- temperature unit
	mph         = false,    -- wind unit
	localTime   = false,    -- false = realm time (matches the in-game sky), true = your PC clock
	style       = "text",   -- text: the readout beside the minimap | orb: just the temperature, beside the sky orb | off
	showOrb     = true,
	tempIcon    = true,     -- thermometer / snowflake next to the temperature
	useStock    = true,     -- draw the sky on the stock day/night icon instead of a separate orb
	fontSize    = 11,
	gap         = 10,       -- distance between the readout and the minimap edge
	arc         = "low",    -- where the readout sits off the minimap's left: low (8 o'clock) | middle | high
	yOffset     = 0,        -- extra vertical nudge in pixels (negative = lower)
	hide        = {},       -- names of stock frames to hide (see /imw hide)
	spots       = {},       -- fires and forges this player has discovered
}

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local function GetHour()
	local h, m
	if not db.localTime and GetGameTime then
		h, m = GetGameTime()
	end
	if not h then
		local d = date("*t")
		h, m = d.hour, d.min
	end
	return h + m / 60, h, m
end

-- A fire the player said they're standing by (/imw fire, /imw forge).
-- It lasts until they walk away from where they lit it, or FIRE_MINUTES pass.
local FIRE_RANGE, FIRE_MINUTES = 10, 30
local fire     -- { kind = "hearth" | "forge", x, y, map, expires }

local function PlayerPos()
	if not UnitPosition then return nil end
	local y, x, _, map = UnitPosition("player")
	return x, y, map
end

-- true when the player has walked away from the fire (or it burned out)
local function LeftFire()
	if not fire then return false end
	if GetTime() > fire.expires then return true end
	local x, y, map = PlayerPos()
	if not (x and fire.x) then return false end
	if map ~= fire.map then return true end
	return (x - fire.x) ^ 2 + (y - fire.y) ^ 2 > FIRE_RANGE * FIRE_RANGE
end

-- Fires the addon knows about: the shared list in Data.lua plus the ones this
-- player discovered (by cooking or smelting next to them, or with /imw fire | forge).
-- A spot is { x, y, continent, kind } in world yards.
local SPOT_RANGE, SPOT_MERGE = 8, 5
-- crafting that only works next to a heat source
-- (trade skill window names; the smelting window is "Mining" or "Smelting" depending on the client)
local LEARN_FROM = { Cooking = "hearth", Mining = "forge", Smelting = "forge" }

local function NearestSpot(maxDist)
	local x, y, map = PlayerPos()
	if not x then return nil end
	local best, bestD = nil, maxDist * maxDist
	local list = ns.FireSpots
	for pass = 1, 2 do
		if list then
			for i = 1, #list do
				local s = list[i]
				if s[3] == map then
					local dx, dy = x - s[1], y - s[2]
					local d = dx * dx + dy * dy
					if d <= bestD then best, bestD = s, d end
				end
			end
		end
		list = db and db.spots
	end
	return best
end

-- A campfire the player lit themself burns out in a few minutes: cooking on it must not
-- be remembered as a fire that is always there.
local CAMPFIRE_SPELL, CAMPFIRE_NAME, CAMPFIRE_SECONDS = 818, "Basic Campfire", 330
local ownCampfire     -- { x, y, map, at }

local function ByOwnCampfire()
	if not ownCampfire or GetTime() - ownCampfire.at > CAMPFIRE_SECONDS then return false end
	local x, y, map = PlayerPos()
	if not x or not ownCampfire.x then return true end     -- can't tell where we are: don't remember it
	if map ~= ownCampfire.map then return false end
	local dx, dy = x - ownCampfire.x, y - ownCampfire.y
	return dx * dx + dy * dy <= 15 * 15
end

local function SpellName(spellID)
	if not spellID then return nil end
	if GetSpellInfo then return (GetSpellInfo(spellID)) end
	if C_Spell and C_Spell.GetSpellInfo then
		local info = C_Spell.GetSpellInfo(spellID)
		return info and info.name
	end
end

-- true when the spell just cast is one of the recipes in the open trade skill window
-- (any other spell cast while the window happens to be open proves nothing).
local function IsOpenRecipe(name)
	if not (name and GetNumTradeSkills and GetTradeSkillInfo) then return false end
	for i = 1, GetNumTradeSkills() do
		if GetTradeSkillInfo(i) == name then return true end
	end
	return false
end

-- Remembers a heat source where the player stands. Returns true if it was new.
local function RememberSpot(kind)
	local x, y, map = PlayerPos()
	if not x or NearestSpot(SPOT_MERGE) then return false end
	table.insert(db.spots, { floor(x * 10 + 0.5) / 10, floor(y * 10 + 0.5) / 10, map, kind })
	return true
end

-- What the game is really doing, on clients that can tell (C_Weather):
-- { kind = "clear" | "rain" | "snow" | "sandstorm" | ..., intensity = number }, or nil.
local function GameWeather()
	if not (C_Weather and C_Weather.GetCurrentWeather and Enum and Enum.WeatherType) then return nil end
	local ok, info = pcall(C_Weather.GetCurrentWeather)
	if not ok or type(info) ~= "table" then return nil end
	local kind, intensity = info.type, info.intensity
	if issecretvalue and (issecretvalue(kind) or issecretvalue(intensity)) then return nil end
	if type(kind) ~= "number" then return nil end
	for name, id in pairs(Enum.WeatherType) do
		if id == kind then
			name = name:lower()
			if name == "none" then name = "clear" end     -- whichever the client calls a dry sky
			return { kind = name, intensity = type(intensity) == "number" and intensity or 0 }
		end
	end
end

-- Under a roof the client can name the building instead of the zone (an inn, a town hall), which
-- would give it the default climate. So the zone is looked for in turn among: the zone texts,
-- the map the player is on and the maps above it, and last (indoors only) the zone they walked
-- in from. The weather outside a tavern in Duskwood is Duskwood's.
local lastZone      -- the last zone the climate data knows that the player stood in

local function ZoneNames()
	local names = {}
	local function add(name)
		if type(name) == "string" and name ~= "" then names[#names + 1] = name end
	end
	add(GetRealZoneText and GetRealZoneText())
	add(GetZoneText and GetZoneText())
	if C_Map and C_Map.GetBestMapForUnit and C_Map.GetMapInfo then
		local id, depth = C_Map.GetBestMapForUnit("player"), 0
		while id and id ~= 0 and depth < 6 do
			local info = C_Map.GetMapInfo(id)
			if type(info) ~= "table" then break end
			add(info.name)
			id, depth = info.parentMapID, depth + 1
		end
	end
	return names
end

local function CurrentZone(inInstance, roofed)
	local names = ZoneNames()
	for _, name in ipairs(names) do
		if ns.Zones[name] then
			lastZone = name
			return name
		end
	end
	if roofed and not inInstance then
		if lastZone then return lastZone end
	else
		lastZone = nil      -- out in the open in a land the data doesn't know: nothing to carry indoors
	end
	return names[1] or ""
end

local function GetWorld()
	local hour, h, m = GetHour()
	local t = (GetServerTime and GetServerTime()) or time()
	local inInstance = IsInInstance and IsInInstance() or false
	local indoors = IsIndoors and IsIndoors() or false
	local zone = CurrentZone(inInstance, indoors or (IsResting and IsResting()) or false)
	local subzone = GetSubZoneText and GetSubZoneText() or ""
	local opts = {
		instance  = inInstance,
		sheltered = indoors,
		heated    = IsResting and IsResting() or false,   -- inns, taverns, city buildings
		heat      = (fire and fire.kind) or (NearestSpot(SPOT_RANGE) or {})[4]
			or (indoors and ns.WarmPlaces[subzone]) or nil,
		weather   = GameWeather(),
	}
	local w = ns.Simulate(zone, t, hour, opts)
	w.clock = ("%02d:%02d"):format(h, m)
	w.subzone = GetSubZoneText and GetSubZoneText() or ""
	w.outlook = ns.Outlook(zone, t, hour, opts, 3)
	-- where the temperature is heading over the next hour; a warmed room just holds steady
	if not (w.heated or w.heatLabel or w.indoor) then
		w.trend1h = ns.HourTrend(zone, t, hour, opts)
	end
	return w
end

local function FormatTemp(c)
	if db.fahrenheit then return ("%d°F"):format(floor(c * 9 / 5 + 32 + 0.5)) end
	return ("%d°C"):format(floor(c + 0.5))
end

local function FormatWind(kmh)
	if db.mph then return ("%d mph"):format(floor(kmh * 0.621371 + 0.5)) end
	return ("%d km/h"):format(floor(kmh + 0.5))
end

local function TempColor(c)
	if c <= -5 then return 0.55, 0.75, 1.0
	elseif c <= 8 then return 0.75, 0.9, 1.0
	elseif c <= 22 then return 1.0, 1.0, 1.0
	elseif c <= 30 then return 1.0, 0.85, 0.5
	else return 1.0, 0.55, 0.3 end
end

-- How it *feels* drives the badge, so a windy 5°C shows the cold thermometer.
local function TempBadge(feels)
	if feels <= 0 then return "freezing"
	elseif feels <= 10 then return "cold"
	elseif feels <= 21 then return "mild"
	elseif feels <= 28 then return "warm"
	else return "hot" end
end

local function WindText(w)
	if w.indoor then return "Still air" end
	if w.heated then return "By the hearth" end
	if w.sheltered then return "Sheltered" end
	if w.wind < 2 then return "Calm" end
	return ("%s %s"):format(w.windDir, FormatWind(w.wind))
end


---------------------------------------------------------------------------
-- Tooltip (shared by orb and readout)
---------------------------------------------------------------------------
local function ShowTooltip(owner, anchor)
	local w = GetWorld()
	GameTooltip:SetOwner(owner, anchor or "ANCHOR_LEFT")
	GameTooltip:AddLine(w.zone, 1, 0.82, 0)
	if w.subzone ~= "" and w.subzone ~= w.zone then GameTooltip:AddLine(w.subzone, 0.8, 0.8, 0.8) end
	GameTooltip:AddDoubleLine(w.phase, w.clock, 1, 1, 1, 1, 1, 1)
	GameTooltip:AddLine(w.sheltered and (w.label .. " outside") or w.label, 0.6, 0.85, 1)
	GameTooltip:AddLine(" ")
	local r, g, b = TempColor(w.temp)
	local turning = w.trend1h == "up" and ", rising" or w.trend1h == "down" and ", falling" or ""
	GameTooltip:AddDoubleLine("Temperature", ("%s (feels %s)%s"):format(FormatTemp(w.temp), FormatTemp(w.feels), turning),
		0.7, 0.7, 0.7, r, g, b)
	if w.heatLabel then
		GameTooltip:AddDoubleLine("Warmth", w.heatLabel, 0.7, 0.7, 0.7, 1, 0.7, 0.35)
	end
	if w.sheltered or w.heatLabel then
		GameTooltip:AddDoubleLine((w.heated or w.heatLabel) and "Outside the door" or "Outside", FormatTemp(w.outside),
			0.7, 0.7, 0.7, TempColor(w.outside))
	end
	GameTooltip:AddDoubleLine("Wind", (w.indoor or w.sheltered or w.wind < 2) and WindText(w)
		or ("%s from the %s, %s"):format(w.windName, w.windDir, FormatWind(w.wind)), 0.7, 0.7, 0.7, 1, 1, 1)
	GameTooltip:AddDoubleLine("Humidity", w.humidity .. "%", 0.7, 0.7, 0.7, 1, 1, 1)
	GameTooltip:AddDoubleLine("Barometer", ("%d hPa, %s"):format(w.pressure, w.trend), 0.7, 0.7, 0.7, 1, 1, 1)
	if not w.indoor then
		GameTooltip:AddDoubleLine("Moon", w.moon, 0.7, 0.7, 0.7, 1, 1, 1)
		GameTooltip:AddDoubleLine("Outlook", w.outlook, 0.7, 0.7, 0.7, 1, 1, 1)
	end
	GameTooltip:AddLine(" ")
	GameTooltip:AddLine(w.flavor, 0.85, 0.8, 0.65, true)
	local nextStyle = ns.NextStyle(db.style, db.showOrb)
	if nextStyle ~= db.style then
		GameTooltip:AddLine(nextStyle == "orb" and "Shift-click: just the temperature"
			or nextStyle == "off" and "Shift-click: hide the temperature"
			or "Shift-click: show the readout", 0.5, 0.5, 0.5)
	end
	GameTooltip:Show()
end

---------------------------------------------------------------------------
-- Minimap orb: a little window onto the sky.
-- Layers, back to front: sky gradient (tinted by hour and weather), horizon
-- glow (dawn / dusk), stars, the sun or moon on its arc, the weather.
---------------------------------------------------------------------------
local ORB_ICON = 20

local orb = CreateFrame("Button", "ImmerseMeWeatherOrb", Minimap)
orb:SetSize(31, 31)
orb:SetFrameStrata("MEDIUM")
orb:SetFrameLevel(Minimap:GetFrameLevel() + 10)
local skinned       -- the stock day/night frame the orb is drawn on, if any
local stockArt, stockRing   -- its sun/moon art and gold ring textures

orb.window = CreateFrame("Frame", nil, orb)   -- the round "window" onto the sky
orb.window:SetSize(ORB_ICON, ORB_ICON)
orb.window:SetPoint("CENTER")

orb.sky     = orb.window:CreateTexture(nil, "BACKGROUND", nil, 0)
orb.horizon = orb.window:CreateTexture(nil, "BACKGROUND", nil, 1)
orb.stars   = orb.window:CreateTexture(nil, "BACKGROUND", nil, 2)
orb.base    = orb.window:CreateTexture(nil, "ARTWORK", nil, 1)
orb.wx      = orb.window:CreateTexture(nil, "ARTWORK", nil, 2)
orb.wxOld   = orb.window:CreateTexture(nil, "ARTWORK", nil, 3)   -- the weather that is fading out
orb.wxOld:Hide()
for _, key in ipairs({ "sky", "horizon", "stars", "wx", "wxOld" }) do orb[key]:SetAllPoints() end
orb.sky:SetTexture(MEDIA .. "sky")
orb.horizon:SetTexture(MEDIA .. "horizon")
orb.stars:SetTexture(MEDIA .. "stars")

if orb.CreateMaskTexture then
	local mask = orb.window:CreateMaskTexture()
	mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask", "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
	mask:SetAllPoints(orb.window)
	orb.mask = mask
	for _, tex in ipairs({ orb.sky, orb.horizon, orb.stars, orb.base, orb.wx, orb.wxOld }) do tex:AddMaskTexture(mask) end
end

orb.border = orb:CreateTexture(nil, "OVERLAY")
orb.border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
orb.border:SetSize(50, 50)
orb.border:SetPoint("TOPLEFT")

-- The temperature, in the "orb" style: just right of the sky orb, outside the minimap, with a
-- rising / falling mark. Hover it for the tooltip, as with the orb.
local orbFont = CreateFont("ImmerseMeWeatherOrbFont")
orb.label = CreateFrame("Button", nil, orb)
orb.temp = orb.label:CreateFontString(nil, "OVERLAY")
orb.temp:SetFontObject(orbFont)
orb.trend = orb.label:CreateTexture(nil, "OVERLAY")    -- ▲ / ▼: where the temperature is heading
orb.trend:Hide()
orb.label:SetScript("OnEnter", function() ShowTooltip(orb, "ANCHOR_BOTTOMLEFT") end)
orb.label:SetScript("OnLeave", function() GameTooltip:Hide() end)

-- The mark's own colours, apart from the temperature's: muted amber rising, frost blue falling
-- (a touch greener than the cold temperature blues, so a falling mark beside a freezing number
-- still reads as a separate thing).
local TREND_COLOR = { up = { 0.86, 0.66, 0.38 }, down = { 0.56, 0.82, 0.86 } }
local TREND_FADE = 0.8      -- seconds for a mark to fade in or out

local trendGoal = {}        -- texture -> the alpha it is fading to
local trendFader = CreateFrame("Frame")
trendFader:Hide()
trendFader:SetScript("OnUpdate", function(self, elapsed)
	local step = elapsed / TREND_FADE
	for tex, goal in pairs(trendGoal) do
		local a = tex:GetAlpha()
		if math.abs(goal - a) <= step then
			tex:SetAlpha(goal)
			if goal == 0 then tex:Hide() end
			trendGoal[tex] = nil
		else
			tex:SetAlpha(a + (goal > a and step or -step))
		end
	end
	if not next(trendGoal) then self:Hide() end
end)

-- Shows the mark for a trend ("up" / "down" / nil). Only a change does anything, and it fades:
-- a new mark (or a turn from rising to falling) fades in, a steady temperature fades it out.
local function SetTrend(tex, trend)
	if tex.trend == trend then return end
	tex.trend = trend
	if trend then
		tex:SetTexture(MEDIA .. "trend_" .. trend)
		tex:SetVertexColor(unpack(TREND_COLOR[trend]))
		tex:SetAlpha(0)
		tex:Show()
		trendGoal[tex] = 1
	else
		trendGoal[tex] = 0
	end
	trendFader:Show()
end

-- Right of the orb, outside the minimap, level with the orb's centre and lifted a little (below
-- it the frame is busy with snow). Sized to the number and its mark.
local function PlaceOrbLabel()
	local trendW = orb.trend:IsShown() and (orb.trend:GetWidth() + 2) or 0
	orb.label:SetWidth(max(1, math.ceil(orb.temp:GetStringWidth() + trendW)))
end

local function AnchorOrbLabel()
	local W = orb.window:GetWidth() or ORB_ICON
	orb.label:SetHeight(db.fontSize + 4)
	orb.label:ClearAllPoints()
	-- clear of the gold ring, which reaches about a fifth of the sky's width past its edge
	orb.label:SetPoint("LEFT", orb.window, "RIGHT", floor(W * 0.3 + 0.5), 4)
	orb.temp:ClearAllPoints()
	orb.temp:SetPoint("LEFT")
	orb.trend:ClearAllPoints()
	orb.trend:SetPoint("LEFT", orb.temp, "RIGHT", 2, 0)
end

-- Snow settled on the orb's ring, in snow or frost. The art is drawn for a square 1.6x the
-- sky's width, centred on it (the gold ring's outer edge falls at about 0.9 of its radius).
orb.cap = orb:CreateTexture(nil, "OVERLAY", nil, 1)     -- above the ring (sublevel 0)
orb.cap:SetTexture(MEDIA .. "orb_snowcap")
orb.cap:SetAlpha(0)
local CAP_FADE = 1          -- seconds for the snow to settle or melt
local capGoal, capSet       -- target alpha; whether it has been set once (no fade at login)
local capFader = CreateFrame("Frame")
capFader:Hide()
capFader:SetScript("OnUpdate", function(self, elapsed)
	local a = orb.cap:GetAlpha()
	local step = elapsed / CAP_FADE
	if math.abs(capGoal - a) <= step then
		orb.cap:SetAlpha(capGoal)
		self:Hide()
	else
		orb.cap:SetAlpha(a + (capGoal > a and step or -step))
	end
end)

local function SetSnowCap(on)
	capGoal = on and 1 or 0
	if not capSet then
		capSet = true
		orb.cap:SetAlpha(capGoal)
	elseif orb.cap:GetAlpha() ~= capGoal then
		capFader:Show()
	end
end

local function LayoutOrbTemp()
	local capSize = (orb.window:GetWidth() or ORB_ICON) * 1.6
	orb.cap:ClearAllPoints()
	orb.cap:SetSize(capSize, capSize)
	orb.cap:SetPoint("CENTER", orb.window, "CENTER")
	orbFont:SetFont(STANDARD_TEXT_FONT, db.fontSize, "OUTLINE")
	orbFont:SetShadowOffset(1, -1)
	orbFont:SetShadowColor(0, 0, 0, 0.8)
	local a = floor(db.fontSize * 0.7 + 0.5)
	orb.trend:SetSize(a, a)
	AnchorOrbLabel()
	PlaceOrbLabel()
end

orb:SetScript("OnEnter", function(self) ShowTooltip(self, "ANCHOR_BOTTOMLEFT") end)
orb:SetScript("OnLeave", function() GameTooltip:Hide() end)
-- Shift-click on the orb or the temperature beside it switches the readout style.
local function ShiftClick() if IsShiftKeyDown() and CycleStyle then CycleStyle() end end
orb:RegisterForClicks("LeftButtonUp")
orb:SetScript("OnClick", ShiftClick)
orb.label:RegisterForClicks("LeftButtonUp")
orb.label:SetScript("OnClick", ShiftClick)

-- Places the sun / moon on its arc: f = 0 rising (low left), 0.5 highest, 1 setting (low right).
-- The drift is kept small so the body stays big and readable, like the stock icon.
local function PlaceBody(f, size, raise)
	local W = orb.window:GetWidth() or ORB_ICON
	local lift = math.sin(math.pi * f)
	orb.base:ClearAllPoints()
	orb.base:SetSize(size * W, size * W)
	orb.base:SetPoint("CENTER", orb.window, "CENTER", (-0.15 + 0.30 * f) * W, (-0.16 + 0.24 * lift + (raise or 0)) * W)
	return lift
end

-- Weather that falls from a cloud: the sun / moon sits smaller and higher, behind the cloud.
local FALLING = { drizzle = true, rain = true, storm = true, flurries = true, snow = true, blizzard = true, ashfall = true }

-- size (fraction of the orb) and how far to raise the body, per kind of sky
local function BodySize(key, isSun, lift)
	if FALLING[key] then return 0.62, 0.2 end
	if key == "clear" or key == "fair" or key == "haze" then
		return isSun and (0.9 + 0.1 * lift) or 0.88, 0
	end
	return isSun and 0.8 or 0.78, 0
end

-- The orb never jumps from one sky to the next: when the weather changes, the old
-- weather fades out while the new one fades in, and the sky colour, the horizon
-- glow, the stars and the sun / moon all glide to their new look over FADE seconds.
local FADE = 3
local anim = {}     -- cur / start / goal: tables of the numbers below; f: arc position; path: weather art; t: seconds in
local fader = CreateFrame("Frame")
fader:Hide()

local function ApplyOrb()
	local c = anim.cur
	orb.sky:SetVertexColor(c.skyR, c.skyG, c.skyB)
	orb.horizon:SetVertexColor(c.glowR, c.glowG, c.glowB)
	orb.horizon:SetAlpha(c.glow)
	orb.stars:SetAlpha(c.stars)
	orb.stars:SetShown(c.stars > 0.01)
	orb.wx:SetAlpha(c.wx)
	orb.wx:SetShown(c.wx > 0.01)
	orb.wxOld:SetAlpha(c.wxOld)
	orb.wxOld:SetShown(c.wxOld > 0.01)
	PlaceBody(anim.f, c.size, c.raise)
	orb.base:SetVertexColor(1, c.bodyG, c.bodyB)
end

fader:SetScript("OnUpdate", function(self, elapsed)
	anim.t = anim.t + elapsed
	local p = min(1, anim.t / FADE)
	p = p * p * (3 - 2 * p)
	for k, v in pairs(anim.goal) do
		anim.cur[k] = anim.start[k] + (v - anim.start[k]) * p
	end
	if anim.t >= FADE then self:Hide() end
	ApplyOrb()
end)

-- Rain and snow falling inside the orb (ns.OrbParticles). Drops and flakes fall from
-- under the cloud to the bottom of the orb. When the weather changes, the ones in
-- the air finish their fall and the new kind starts from the top, so it never pops.
local FALL_TOP, FALL_BOTTOM = 0.12, -0.5      -- in orb widths, from the orb's centre
local random = math.random
local particles, fallCfg, fallSnap = {}, nil, false
local faller = CreateFrame("Frame", nil, orb.window)
faller:Hide()

local function Particle(i)
	local p = particles[i]
	if not p then
		p = { tex = orb.window:CreateTexture(nil, "ARTWORK", nil, 4) }
		p.tex:SetTexture("Interface\\Buttons\\WHITE8X8")
		p.tex:Hide()
		if orb.mask then p.tex:AddMaskTexture(orb.mask) end
		particles[i] = p
	end
	return p
end

local function Spawn(p, cfg, W, anywhere)
	p.active, p.wait = true, nil
	p.rain = cfg.rain or false
	p.vy = cfg.speed * (0.8 + 0.4 * random())
	p.vx = (cfg.slant or 0) * p.vy
	p.y = anywhere and (FALL_BOTTOM + (FALL_TOP - FALL_BOTTOM) * random()) or FALL_TOP
	-- start far enough upwind that a slanted fall still crosses the orb
	p.x = (random() - 0.5) * 0.9 - (cfg.slant or 0) * (FALL_TOP - FALL_BOTTOM) * 0.5
	p.phase = random() * 6.28
	if p.rain then
		p.tex:SetSize(max(1, W * 0.045), W * 0.2)
		p.tex:SetVertexColor(0.72, 0.84, 1)
		p.base = 0.7
	else
		local s = max(1.2, W * (0.07 + 0.05 * random()))
		p.tex:SetSize(s, s)
		p.tex:SetVertexColor(1, 1, 1)
		p.base = 0.95
	end
	if p.tex.SetRotation then p.tex:SetRotation(p.rain and math.atan(cfg.slant or 0) or 0) end
	p.tex:Show()
end

local function StopFalling()
	fallCfg = nil
	for _, p in ipairs(particles) do
		p.active, p.wait = false, nil
		p.tex:Hide()
	end
	faller:Hide()
end

faller:SetScript("OnUpdate", function(self, elapsed)
	local W = orb.window:GetWidth() or ORB_ICON
	local cfg, busy = fallCfg, false
	for i = 1, max(#particles, cfg and cfg.n or 0) do
		local p = Particle(i)
		if p.active then
			p.y = p.y - p.vy * elapsed
			p.x = p.x + p.vx * elapsed
			if p.y <= FALL_BOTTOM then
				p.active = false
				p.tex:Hide()
			else
				local sway = p.rain and 0 or math.sin(p.phase + p.y * 9) * 0.035
				p.tex:SetPoint("CENTER", orb.window, "CENTER", (p.x + sway) * W, p.y * W)
				-- appear under the cloud, melt away at the bottom
				p.tex:SetAlpha(p.base * max(0, min(1, (FALL_TOP - p.y) / 0.1, (p.y - FALL_BOTTOM) / 0.12)))
			end
		end
		if not p.active and cfg and i <= cfg.n then
			if fallSnap then
				Spawn(p, cfg, W, true)
			else
				-- a short random wait so they don't fall in a row
				p.wait = (p.wait or random() * 0.9 / cfg.speed) - elapsed
				if p.wait <= 0 then Spawn(p, cfg, W) end
			end
		end
		busy = busy or p.active
	end
	fallSnap = false
	if not cfg and not busy then self:Hide() end
end)

local function UpdateOrb(w)
	SetSnowCap(ns.ShowSnowCap(w))
	fallCfg = not w.indoor and ns.OrbParticles[w.key] or nil
	if fallCfg then
		if not anim.cur then fallSnap = true end    -- first look: already falling
		faller:Show()
	end
	if w.indoor then
		StopFalling()
		fader:Hide()
		anim.cur = nil      -- stepping back outside shows the sky at once
		orb.sky:SetVertexColor(0.30, 0.20, 0.12)
		orb.horizon:SetVertexColor(1.0, 0.6, 0.25)
		orb.horizon:SetAlpha(0.5)
		orb.stars:Hide()
		orb.base:SetTexture(ns.Conditions.indoors.icon)
		orb.base:SetTexCoord(0.08, 0.92, 0.08, 0.92)
		orb.base:SetVertexColor(1, 1, 1)
		orb.base:ClearAllPoints()
		orb.base:SetAllPoints(orb.window)
		orb.wx:Hide()
		orb.wxOld:Hide()
		return
	end
	orb.base:SetTexCoord(0, 1, 0, 1)

	-- how the orb should look for this sky
	local mood = ns.SkyMood[w.key] or "clear"
	local sky, glowCol, glow = ns.SkyAt(w.hour, mood)
	local g = { skyR = sky[1], skyG = sky[2], skyB = sky[3],
	            glowR = glowCol[1], glowG = glowCol[2], glowB = glowCol[3], glow = glow, wxOld = 0 }

	local f, isSun = ns.ArcAt(w.hour)
	local lift = math.sin(math.pi * f)
	if isSun then
		orb.base:SetTexture(MEDIA .. "sun")
		g.size, g.raise = BodySize(w.key, true, lift)
		-- a low sun burns orange
		local low = 1 - math.min(1, lift * 2.2)
		g.bodyG, g.bodyB = 1 - 0.28 * low, 1 - 0.45 * low
		g.stars = 0
	else
		orb.base:SetTexture(MEDIA .. "moon_" .. (w.moonIndex or 4))
		g.size, g.raise = BodySize(w.key, false, 0)
		g.bodyG, g.bodyB = 1, 1
		g.stars = ns.StarrySky[w.key] and (0.45 + 0.55 * lift) or 0
	end

	local path = w.key ~= "clear" and (MEDIA .. "wx_" .. w.key .. (w.isNight and "_night" or "_day")) or nil
	g.wx = path and 1 or 0
	anim.f = f

	local c = anim.cur
	if not c then
		-- first look at the sky: no transition
		if path then orb.wx:SetTexture(path) end
		anim.cur, anim.goal, anim.path = g, g, path
		fader:Hide()
		ApplyOrb()
	elseif path ~= anim.path then
		-- the weather turned: hand the current art to the fading layer and bring the new one in
		if anim.path then orb.wxOld:SetTexture(anim.path) end
		c.wxOld, c.wx = c.wx, 0
		if path then orb.wx:SetTexture(path) end
		anim.path = path
		anim.start = {}
		for k, v in pairs(c) do anim.start[k] = v end
		anim.goal, anim.t = g, 0
		fader:Show()
		ApplyOrb()
	elseif fader:IsShown() then
		anim.goal = g       -- still turning: keep gliding, towards the latest reading
	else
		anim.cur, anim.goal = g, g
		ApplyOrb()
	end
end

local function DefaultOrbPosition(frame)
	local r = Minimap:GetWidth() / 2 + 6
	local a = math.rad(55)      -- upper right, where the stock sun/moon sits
	frame:SetPoint("CENTER", Minimap, "CENTER", r * math.cos(a), r * math.sin(a))
end

---------------------------------------------------------------------------
-- Compact readout off the minimap's lower left (about 8 o'clock)
---------------------------------------------------------------------------
-- Three lines, each quieter than the one above: the temperature (with its thermometer and trend
-- mark), the wind, then humidity and pressure. No backdrop: an outline and a soft shadow keep it
-- legible over any frame or world behind it.
local tempFont = CreateFont("ImmerseMeWeatherTempFont")      -- the temperature, a size up
local font = CreateFont("ImmerseMeWeatherFont")              -- the wind
local smallFont = CreateFont("ImmerseMeWeatherSmallFont")    -- humidity and pressure, a size down
local TEMP_UP = 3           -- how many points bigger the temperature is than the wind line
local SMALL_DOWN = 1        -- how many points smaller the last line is than the wind line
local LINE_GREY = { 0.80, 0.64 }    -- wind, then humidity and pressure: paler down the block
-- How far out the lines' right edges sit, x the minimap's radius (plus db.gap). Between 195 and
-- 235 degrees, Seasons' frame paintings reach 1.2-1.5 radii out (measured from its textures), and
-- its season arc starts at 240 degrees: 1.4 radii plus the default 10 px gap clears both. Weather
-- doesn't look for Seasons: it sits here whether Seasons is installed or not. Below this spot the
-- objectives tracker starts; to its left, buffs and debuffs, which win when they reach it (see
-- the aura watch below).
local CLEAR_R = 1.4
local LOW_ANGLE = math.rad(215)     -- "low": the block centred here, between 7 and 8 o'clock

local readout = CreateFrame("Frame", "ImmerseMeWeatherReadout", Minimap)
readout:SetAllPoints(Minimap)
readout:SetFrameStrata("MEDIUM")
readout:SetFrameLevel(Minimap:GetFrameLevel() + 9)
readout:EnableMouse(false)    -- the minimap underneath stays clickable

local rows = {}
local function NewRow(fontObject)
	local row = CreateFrame("Frame", nil, readout)
	row:EnableMouse(true)
	row.text = row:CreateFontString(nil, "OVERLAY")
	row.font = fontObject
	row.text:SetFontObject(fontObject)
	row.text:SetPoint("RIGHT")
	row.text:SetJustifyH("RIGHT")
	row:SetScript("OnEnter", function(self) ShowTooltip(self) end)
	row:SetScript("OnLeave", function() GameTooltip:Hide() end)
	row:SetScript("OnMouseUp", function(_, button)
		if button == "LeftButton" and IsShiftKeyDown() and CycleStyle then CycleStyle() end
	end)
	rows[#rows + 1] = row
	return row
end

local tempRow = NewRow(tempFont)
-- the trend mark has a slot of its own at the right end, kept even when the temperature holds,
-- so the number never shifts as the mark comes and goes
tempRow.trend = tempRow:CreateTexture(nil, "OVERLAY")   -- the same ▲ / ▼ as beside the orb
tempRow.trend:SetPoint("RIGHT")
tempRow.trend:Hide()
tempRow.text:ClearAllPoints()
tempRow.text:SetPoint("RIGHT", tempRow.trend, "LEFT", -2, 0)
tempRow.icon = tempRow:CreateTexture(nil, "OVERLAY")
tempRow.icon:SetPoint("RIGHT", tempRow.text, "LEFT", -1, 0)
local windRow = NewRow(font)
local airRow = NewRow(smallFont)      -- humidity and pressure
windRow.grey, airRow.grey = LINE_GREY[1], LINE_GREY[2]

local CheckAuras     -- defined with the aura watch, after the layout

local function FitRow(row)
	local w = row.text:GetStringWidth()
	if row.icon and row.icon:IsShown() then w = w + row.icon:GetWidth() + 1 end
	if row.trend then w = w + row.trend:GetWidth() + 2 end      -- the slot, shown or not
	row:SetWidth(max(1, w))
end

-- Places each line so its right edge follows a circle round the minimap, like an inscription
-- outside the ring: the temperature a size up on top, the quieter lines tighter under it.
local function LayoutReadout()
	local size = db.fontSize
	local sizes = { [tempFont] = size + TEMP_UP, [font] = size, [smallFont] = max(6, size - SMALL_DOWN) }
	for f, pt in pairs(sizes) do
		f:SetFont(STANDARD_TEXT_FONT, pt, "OUTLINE")
		f:SetShadowOffset(1, -1)
		f:SetShadowColor(0, 0, 0, 0.6)
	end
	tempRow.icon:SetSize(size + TEMP_UP + 4, size + TEMP_UP + 4)
	local a = floor((size + TEMP_UP) * 0.7 + 0.5)
	tempRow.trend:SetSize(a, a)

	local heights, total = {}, 0
	for i, row in ipairs(rows) do
		heights[i] = (row == tempRow) and (size + TEMP_UP + 3) or (sizes[row.font] + 1)
		total = total + heights[i]
	end
	local R = Minimap:GetWidth() / 2
	local Rc = R * CLEAR_R + db.gap      -- the circle the right edges follow
	local top     -- the top edge of the block
	if db.arc == "high" then
		top = R * 0.05 + total
	elseif db.arc == "middle" then
		top = total / 2
	else
		top = Rc * math.sin(LOW_ANGLE) + total / 2
	end
	top = top + db.yOffset
	for i, row in ipairs(rows) do
		local y = top - heights[i] / 2
		top = top - heights[i]
		local yy = min(Rc, math.abs(y))
		local x = sqrt(Rc * Rc - yy * yy)
		row:SetHeight(heights[i])
		row:ClearAllPoints()
		row:SetPoint("RIGHT", readout, "CENTER", -x, y)
		FitRow(row)
	end
	if CheckAuras then C_Timer.After(0, CheckAuras) end
end

-- Buffs and debuffs win: a full set of them reaches down the minimap's left side, over the
-- readout's spot. When any aura icon overlaps a line, the readout fades out and lets the mouse
-- through (right-click still cancels a buff); when they clear, it fades back. It never moves.
-- Checked on aura changes and layout, not every frame.
local AURA_BUTTONS = {}
for i = 1, 40 do AURA_BUTTONS[#AURA_BUTTONS + 1] = "BuffButton" .. i end
for i = 1, 16 do AURA_BUTTONS[#AURA_BUTTONS + 1] = "DebuffButton" .. i end
for i = 1, 3 do AURA_BUTTONS[#AURA_BUTTONS + 1] = "TempEnchant" .. i end
local AURA_MARGIN = 4       -- screen pixels kept between an aura icon and the text
local YIELD_FADE = 0.4      -- seconds to fade out of the way, or back

-- A region's box in screen pixels, so frames under different scales compare.
local function ScreenBox(f)
	local l, b, w, h = f:GetRect()
	if not l then return nil end
	local s = f:GetEffectiveScale()
	return l * s, b * s, (l + w) * s, (b + h) * s
end

local function AurasOverReadout()
	for _, row in ipairs(rows) do
		local l, b, r, t = ScreenBox(row)
		if l then
			-- the row is sized to its text; the thermometer hangs off its left edge
			if row.icon and row.icon:IsShown() then l = l - row.icon:GetWidth() * row:GetEffectiveScale() end
			for _, name in ipairs(AURA_BUTTONS) do
				local f = _G[name]
				if f and f:IsVisible() then
					local al, ab, ar, at = ScreenBox(f)
					if al and al < r + AURA_MARGIN and ar > l - AURA_MARGIN
						and ab < t + AURA_MARGIN and at > b - AURA_MARGIN then
						return true
					end
				end
			end
		end
	end
	return false
end

local yieldGoal = 1
local yieldFader = CreateFrame("Frame")
yieldFader:Hide()
yieldFader:SetScript("OnUpdate", function(self, elapsed)
	local a, step = readout:GetAlpha(), elapsed / YIELD_FADE
	if math.abs(yieldGoal - a) <= step then
		readout:SetAlpha(yieldGoal)
		self:Hide()
	else
		readout:SetAlpha(a + (yieldGoal > a and step or -step))
	end
end)

function CheckAuras()
	local yield = readout:IsShown() and AurasOverReadout()
	local goal = yield and 0 or 1
	for _, row in ipairs(rows) do row:EnableMouse(not yield) end
	if goal ~= yieldGoal then
		yieldGoal = goal
		yieldFader:Show()
	end
end

-- Blizzard lays the icons out on the same aura event: look once they've moved.
local auraWatch = CreateFrame("Frame")
if auraWatch.RegisterUnitEvent then
	auraWatch:RegisterUnitEvent("UNIT_AURA", "player")
else
	auraWatch:RegisterEvent("UNIT_AURA")
end
auraWatch:SetScript("OnEvent", function(_, _, unit)
	if unit == "player" then C_Timer.After(0, CheckAuras) end
end)

-- The readout counts toward new values instead of jumping: step into a
-- tavern and the temperature climbs degree by degree while the wind dies down.
-- A change takes about COUNT_TIME seconds; small changes tick at a minimum pace.
local COUNT_TIME = 3
local MIN_RATE = { temp = 3, wind = 6, hum = 8, pres = 4 }   -- units per second
local shown, goal, current = {}, {}, nil

-- The wind line: the wind, or how you're sheltered from it.
local function WindLine(w, v)
	if v < 2 then
		return w.heatLabel or (w.indoor and "Still air") or (w.heated and "By the hearth")
			or (w.sheltered and "Sheltered") or "Calm"
	end
	return ("%s %s"):format(w.windDir, FormatWind(v))
end

local function Render()
	local w = current
	if not w then return end
	local t = shown.temp

	-- the temperature beside the orb ("orb" style)
	orb.temp:SetText(ns.Degrees(t, db.fahrenheit))
	orb.temp:SetTextColor(TempColor(t))
	SetTrend(orb.trend, w.trend1h)
	PlaceOrbLabel()

	-- the readout off the minimap's edge ("text" style)
	tempRow.text:SetText(FormatTemp(t))
	tempRow.text:SetTextColor(TempColor(t))
	if db.tempIcon then
		-- the badge follows the counting value, keeping the wind-chill / humidity offset
		tempRow.icon:SetTexture(MEDIA .. "temp_" .. TempBadge(w.feels + (t - w.temp)))
		tempRow.icon:Show()
	else
		tempRow.icon:Hide()
	end
	SetTrend(tempRow.trend, w.trend1h)
	windRow.text:SetText(WindLine(w, shown.wind))
	airRow.text:SetText(("%d%% · %d hPa"):format(floor(shown.hum + 0.5), floor(shown.pres + 0.5)))
	for _, row in ipairs(rows) do
		if row.grey then row.text:SetTextColor(row.grey, row.grey, row.grey) end
		FitRow(row)
	end
end

local counter = CreateFrame("Frame")
counter:Hide()
counter:SetScript("OnUpdate", function(self, elapsed)
	local done = true
	for k, target in pairs(goal) do
		local diff = target - shown[k]
		if diff ~= 0 then
			local step = max(MIN_RATE[k], math.abs(diff) / COUNT_TIME) * elapsed
			if step >= math.abs(diff) then
				shown[k] = target
			else
				shown[k] = shown[k] + (diff > 0 and step or -step)
				done = false
			end
		end
	end
	Render()
	if done then self:Hide() end
end)

local function UpdateReadout(w)
	current = w
	goal.temp, goal.wind, goal.hum, goal.pres = w.temp, w.wind, w.humidity, w.pressure
	if shown.temp == nil then
		for k, v in pairs(goal) do shown[k] = v end     -- first reading: no count-up
	else
		counter:Show()
	end
	Render()
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------
local PlaceOrb      -- defined further down, used by Refresh
local stockMisses = 0     -- searches in a row that found no stock day/night icon
local STOCK_TRIES = 5     -- after this many, Refresh stops looking (entering the world looks again)

local function Refresh()
	if not db then return end
	local w = GetWorld()
	if db.showOrb and db.useStock and not skinned and stockMisses < STOCK_TRIES then PlaceOrb() end
	if stockArt then stockArt:SetAlpha(0) end
	if stockRing then stockRing:SetAlpha(0) end
	UpdateOrb(w)
	UpdateReadout(w)
	CheckAuras()     -- auras that run out don't always say so at once; the text's width changes too
	local owner = GameTooltip:GetOwner()
	if owner and (owner == orb or (skinned and owner == skinned) or owner:GetParent() == readout) and GameTooltip:IsShown() then
		ShowTooltip(owner, owner:GetParent() ~= readout and "ANCHOR_BOTTOMLEFT" or nil)
	end
end

local function ApplyHidden()
	for name in pairs(db.hide) do
		local f = _G[name]
		if type(f) == "table" and f.Hide then
			f:Hide()
			if f.HookScript and not f.__immerseMeHooked then
				f.__immerseMeHooked = true
				f:HookScript("OnShow", function(self) if db.hide[name] then self:Hide() end end)
			end
		end
	end
end

-- Take over the stock day/night indicator. On this client it is an unnamed
-- frame in MinimapCluster holding two atlas textures: the sun/moon art
-- (UI-HUD-Minimap-DayCycle / NightCycle) and its gold ring (...-Frame-Cycle).
-- We hide both and draw our sky inside a copy of the same ring, so the
-- result sits exactly where the stock icon was and looks native.
-- If the icon isn't found, the orb stands on its own next to the minimap.
local stockAlpha = {}   -- region -> original alpha, so we can give the art back

local function PathOf(f, depth)
	depth = depth or 0
	if type(f) ~= "table" or depth > 4 then return nil end
	local name = f.GetName and f:GetName()
	if name and not name:find("%.") and _G[name] == f then return name end
	local parent = f.GetParent and f:GetParent()
	local ppath = parent and PathOf(parent, depth + 1)
	if not ppath then return nil end
	for k, v in pairs(parent) do
		if v == f and type(k) == "string" and k:match("^[%a_][%w_]*$") then return ppath .. "." .. k end
	end
end

local function AtlasOf(region)
	return region.GetAtlas and region:GetAtlas() or nil
end

-- Returns the day/night frame, its art texture and its ring texture.
local function FindStock()
	local function search(frame, depth)
		if depth > 5 or frame == orb or frame == readout then return nil end
		local art, ring
		for _, region in ipairs({ frame:GetRegions() }) do
			local atlas = region:GetObjectType() == "Texture" and AtlasOf(region)
			if atlas and atlas:find("Cycle") then
				if atlas:find("Frame") then ring = region else art = region end
			end
		end
		if art then return frame, art, ring end
		for _, child in ipairs({ frame:GetChildren() }) do
			local f, a, r = search(child, depth + 1)
			if f then return f, a, r end
		end
	end
	if MinimapCluster then
		local f, a, r = search(MinimapCluster, 0)
		if f then return f, a, r end
	end
	return search(Minimap, 0)
end

local function Hide0(region)
	if not region then return end
	if stockAlpha[region] == nil then stockAlpha[region] = region:GetAlpha() end
	region:SetAlpha(0)
end

local function Unskin()
	if not skinned then return end
	for region, a in pairs(stockAlpha) do region:SetAlpha(a) end
	wipe(stockAlpha)
	skinned, stockArt, stockRing = nil, nil, nil
	orb:SetParent(Minimap)
	orb:SetSize(31, 31)
	orb:SetFrameStrata("MEDIUM")
	orb:SetFrameLevel(Minimap:GetFrameLevel() + 10)
	orb.window:ClearAllPoints()
	orb.window:SetSize(ORB_ICON, ORB_ICON)
	orb.window:SetPoint("CENTER")
	orb.border:SetTexCoord(0, 1, 0, 1)
	orb.border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
	orb.border:ClearAllPoints()
	orb.border:SetSize(50, 50)
	orb.border:SetPoint("TOPLEFT")
end

local function Skin(f, art, ring)
	if skinned ~= f then Unskin() end
	skinned, stockArt, stockRing = f, art, ring
	Hide0(art)
	Hide0(ring)
	orb:SetParent(f)
	orb:ClearAllPoints()
	orb:SetAllPoints(f)
	orb:SetFrameStrata(f:GetFrameStrata())
	orb:SetFrameLevel(f:GetFrameLevel() + 2)
	-- the sky fills the space the stock art used, slightly inset so the ring covers its edge
	local aw = art:GetWidth() or 21
	orb.window:ClearAllPoints()
	orb.window:SetSize(aw * 0.92, aw * 0.92)
	orb.window:SetPoint("CENTER", art, "CENTER")
	local ringAtlas = ring and AtlasOf(ring)
	orb.border:ClearAllPoints()
	if ringAtlas then
		orb.border:SetAtlas(ringAtlas)
		orb.border:SetSize(ring:GetWidth(), ring:GetHeight())
		orb.border:SetPoint("CENTER", ring, "CENTER")
	else
		orb.border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
		orb.border:SetTexCoord(0, 0.6, 0, 0.6)
		orb.border:SetSize(aw * 1.45, aw * 1.45)
		orb.border:SetPoint("CENTER", orb.window, "CENTER")
	end
end

function PlaceOrb()
	local f, art, ring
	if db.showOrb and db.useStock then
		f, art, ring = FindStock()
		stockMisses = f and 0 or stockMisses + 1
	end
	if f then
		Skin(f, art, ring)
	else
		Unskin()
		orb:ClearAllPoints()
		DefaultOrbPosition(orb)
	end
	LayoutOrbTemp()
	orb:SetShown(db.showOrb)
end

local lastError
local function SafeRefresh()
	local ok, err = pcall(Refresh)
	if not ok and err ~= lastError then
		lastError = err
		print("|cffd8b25aImmerseMe: Weather|r |cffff6060error:|r " .. tostring(err))
	end
end

local function ApplySettings()
	readout:SetShown(db.style == "text")
	orb.label:SetShown(db.style == "orb")
	PlaceOrb()
	LayoutReadout()
	ApplyHidden()
	SafeRefresh()
end

local function SetStyle(style)
	db.style = style
	ApplySettings()
	-- the tooltip's hint now names the next style; a tooltip on a text line that just hid goes away
	local owner = GameTooltip:IsShown() and GameTooltip:GetOwner()
	if owner and owner:GetParent() == readout then
		if db.style == "text" then ShowTooltip(owner) else GameTooltip:Hide() end
	elseif owner and (owner == orb or (skinned and owner == skinned)) then
		ShowTooltip(owner, "ANCHOR_BOTTOMLEFT")
	end
end

function CycleStyle()
	SetStyle(ns.NextStyle(db.style, db.showOrb))
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("ZONE_CHANGED")
events:RegisterEvent("ZONE_CHANGED_INDOORS")
events:RegisterEvent("ZONE_CHANGED_NEW_AREA")
events:RegisterEvent("PLAYER_UPDATE_RESTING")
if events.RegisterUnitEvent then
	events:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")   -- never woken by anyone else's casts
else
	events:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
end
pcall(events.RegisterEvent, events, "WEATHER_CHANGED")   -- only on clients that report the weather
events:SetScript("OnEvent", function(_, event, arg1, _, spellID)
	if event == "ADDON_LOADED" then
		if arg1 ~= ADDON then return end
		ImmerseMeWeatherDB = ImmerseMeWeatherDB or {}
		db = ImmerseMeWeatherDB
		for k, v in pairs(DEFAULTS) do
			if db[k] == nil then db[k] = v end
		end
		db.stockFrame = nil   -- test builds stored a frame picked by mouse
		if db.showReadout == false then db.style = "off" end      -- 1.0 hid the readout with this
		if db.style ~= "text" and db.style ~= "orb" and db.style ~= "off" then db.style = DEFAULTS.style end
		db.showReadout, db.locked, db.orbPos = nil, nil, nil       -- 1.0 settings that are gone
		Minimap:HookScript("OnSizeChanged", function() if db then LayoutReadout() end end)
		ApplySettings()
		C_Timer.NewTicker(5, SafeRefresh)
		-- walking through a door doesn't always fire an event: watch for it twice a second
		local wasIndoors, wasResting, wasNear
		C_Timer.NewTicker(0.5, function()
			local indoors = IsIndoors and IsIndoors() or false
			local resting = IsResting and IsResting() or false
			if indoors ~= wasIndoors or resting ~= wasResting then
				wasIndoors, wasResting = indoors, resting
				SafeRefresh()
			end
			local near = NearestSpot(SPOT_RANGE)
			local nearKind = near and near[4] or false
			if nearKind ~= wasNear then
				wasNear = nearKind
				SafeRefresh()
			end
			if LeftFire() then
				fire = nil
				print("|cffd8b25aImmerseMe: Weather|r You step away from the warmth.")
				SafeRefresh()
			end
		end)
	elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
		-- cooking needs a fire and smelting needs a forge: a successful craft proves one is right here
		if arg1 ~= "player" or not db then return end
		local name = SpellName(spellID)
		if spellID == CAMPFIRE_SPELL or name == CAMPFIRE_NAME then
			local x, y, map = PlayerPos()
			ownCampfire = { x = x, y = y, map = map, at = GetTime() }
			return
		end
		local open = TradeSkillFrame and TradeSkillFrame:IsShown()
		local kind ---@type string|false|nil
		kind = open and GetTradeSkillLine and LEARN_FROM[(GetTradeSkillLine())]
		if kind and not IsOpenRecipe(name) then kind = nil end
		if kind == "hearth" and ByOwnCampfire() then kind = nil end
		if kind and RememberSpot(kind) then
			print("|cffd8b25aImmerseMe: Weather|r You'll remember the warmth of this "
				.. (kind == "forge" and "forge." or "fire."))
			SafeRefresh()
		end
	elseif db then
		if event == "PLAYER_ENTERING_WORLD" then
			stockMisses = 0
			ApplyHidden(); PlaceOrb(); LayoutReadout()
		end
		SafeRefresh()
	end
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local function Print(msg) print("|cffd8b25aImmerseMe: Weather|r " .. msg) end

local function Report(w)
	return ("%s in %s. %s, %s, %s, humidity %d%%."):format(
		w.phase, w.zone, w.label, FormatTemp(w.temp),
		(w.indoor or w.sheltered or w.wind < 2) and WindText(w):lower()
			or ("%s from the %s"):format(w.windName:lower(), w.windDir),
		w.humidity)
end

local HELP = {
	"/imw - print the current conditions",
	"/imw emote - share the conditions as an emote",
	"/imw c | f - Celsius / Fahrenheit",
	"/imw kmh | mph - wind unit",
	"/imw time realm | local - which clock drives day and night",
	"/imw style text | orb | off - the readout beside the minimap, just the temperature beside the sky orb, or nothing but the orb (Shift-click the orb to switch)",
	"/imw readout - hide or show the readout",
	"/imw orb - hide or show the sky orb",
	"/imw icon - toggle the warm / cold badge next to the temperature",
	"/imw arc low | middle | high - where the readout sits off the minimap's left edge (it fades out while buffs or debuffs cover it)",
	"/imw gap <0-40> - distance between the readout and the minimap",
	"/imw y <-60-60> - nudge the readout up (+) or down (-)",
	"/imw font <8-18> - readout text size",
	"/imw stock on | off - draw the sky on the stock day/night icon (on), or give the orb its own spot (off)",
	"/imw fire | forge - you're standing by a fire or a forge; it's remembered, so next time it's automatic",
	"/imw forget - forget the remembered fire where you stand",
	"/imw spots - list the fires you've discovered (to share them)",
	"/imw hide <FrameName> | unhide <FrameName> - hide a stock frame (find its name with /fstack)",
	"/imw reset - restore default layout",
}

SLASH_IMMERSEMEWEATHER1 = "/imw"
SLASH_IMMERSEMEWEATHER2 = "/weather"
SlashCmdList.IMMERSEMEWEATHER = function(input)
	local cmd, arg = (input or ""):match("^%s*(%S*)%s*(.-)%s*$")
	cmd = cmd:lower()

	if cmd == "" then
		Print(Report(GetWorld()))
		return
	elseif cmd == "help" or cmd == "?" then
		for _, line in ipairs(HELP) do Print(line) end
		return
	elseif cmd == "debug" then
		local function desc(f)
			if type(f) ~= "table" or not f.GetObjectType then return "missing" end
			local x, y = f:GetCenter()
			return ("%s shown=%s visible=%s strata=%s level=%s at=%s,%s size=%dx%d"):format(
				f:GetName() or "?", tostring(f:IsShown()), tostring(f:IsVisible()), f:GetFrameStrata(), f:GetFrameLevel(),
				x and floor(x) or "-", y and floor(y) or "-", floor(f:GetWidth()), floor(f:GetHeight()))
		end
		Print("client " .. tostring((select(4, GetBuildInfo()))) .. ", orb: " .. desc(orb))
		local gw = GameWeather()
		local names = ZoneNames()
		Print(("zone: client says %s; using '%s'%s"):format(
			#names > 0 and ("'" .. table.concat(names, "', '") .. "'") or "nothing", GetWorld().zone,
			ns.Zones[GetWorld().zone] and "" or " (no climate listed: default)"))
		Print("game weather: " .. (gw and ("%s, intensity %.2f"):format(gw.kind, gw.intensity)
			or "not reported by this client (simulated only)") .. "; showing " .. GetWorld().key)
		local ww, wh = orb.window:GetSize()
		Print(("window %.1fx%.1f visible=%s, last error: %s"):format(ww, wh, tostring(orb.window:IsVisible()), tostring(lastError)))
		for _, key in ipairs({ "sky", "horizon", "stars", "base", "wx" }) do
			local t = orb[key]
			local r, g, b = t:GetVertexColor()
			local tw, th = t:GetSize()
			Print(("  %s tex=%s shown=%s alpha=%.2f color=%.2f,%.2f,%.2f size=%.1fx%.1f"):format(key, tostring(t:GetTexture()),
				tostring(t:IsShown()), t:GetAlpha(), r or -1, g or -1, b or -1, tw or -1, th or -1))
		end
		Print("stock icon: " .. (skinned and (PathOf(skinned) or "found") or "not found") .. ", art atlas " .. tostring(stockArt and AtlasOf(stockArt)))
		-- every visible frame or texture on the minimap ring's upper-right,
		-- where the stock day/night icon sits (screen pixels, so scales don't matter)
		local function screen(obj)
			local x, y = obj:GetCenter()
			if not x then return nil end
			local s = obj.GetEffectiveScale and obj:GetEffectiveScale() or 1
			return x * s, y * s, (obj:GetWidth() or 0) * s
		end
		local mx, my, mw = screen(Minimap)
		local R = mw / 2
		local seen, found = {}, 0
		local function check(obj, label)
			if seen[obj] or found >= 20 or obj == orb or obj == orb.window then return end
			seen[obj] = true
			if obj.IsVisible and not obj:IsVisible() then return end
			local x, y, w = screen(obj)
			if not (x and w) then return end
			local dx, dy = x - mx, y - my
			local r = sqrt(dx * dx + dy * dy)
			if dx > 0 and dy > 0 and r > R * 0.75 and r < R * 1.6 and w > 8 and w < R then
				found = found + 1
				local tex = obj.GetTexture and obj:GetTexture()
				local atlas = obj.GetAtlas and obj:GetAtlas()
				Print(("ring: %s [%s] %dpx tex=%s%s mouse=%s"):format(PathOf(obj) or label, obj:GetObjectType(),
					floor(w), tostring(tex), atlas and (" atlas=" .. atlas) or "",
					tostring(obj.IsMouseEnabled and obj:IsMouseEnabled() or false)))
			end
		end
		local function scan(frame, path, depth)
			if depth > 4 or frame == orb or frame == readout then return end
			check(frame, path)
			for i, region in ipairs({ frame:GetRegions() }) do
				if region:GetObjectType() == "Texture" then check(region, path .. ":tex" .. i) end
			end
			for i, child in ipairs({ frame:GetChildren() }) do
				scan(child, (PathOf(child) or (path .. ":child" .. i)), depth + 1)
			end
		end
		if MinimapCluster then scan(MinimapCluster, "MinimapCluster", 0) end
		scan(Minimap, "Minimap", 0)
		if found == 0 then Print("ring: nothing found on the upper-right of the minimap ring") end
		local foci = GetMouseFoci and GetMouseFoci() or { GetMouseFocus and GetMouseFocus() }
		Print("under mouse: " .. desc(foci and foci[1]))
		return
	elseif cmd == "emote" then
		local w = GetWorld()
		local text = ("reads the sky: %s, %s, %s."):format(w.label:lower(), FormatTemp(w.temp),
			(w.indoor or w.sheltered or w.wind < 2) and WindText(w):lower()
				or ("%s from the %s"):format(w.windName:lower(), w.windDir))
		local send = (C_ChatInfo and C_ChatInfo.SendChatMessage) or SendChatMessage
		send(text, "EMOTE")
		return
	elseif cmd == "c" then db.fahrenheit = false
	elseif cmd == "f" then db.fahrenheit = true
	elseif cmd == "kmh" then db.mph = false
	elseif cmd == "mph" then db.mph = true
	elseif cmd == "time" then
		db.localTime = (arg:lower() == "local")
		Print("Day and night now follow " .. (db.localTime and "your local clock." or "realm time."))
	elseif cmd == "readout" or cmd == "panel" then
		SetStyle(db.style == "off" and "text" or "off")
		return
	elseif cmd == "orb" then
		db.showOrb = not db.showOrb
		if not db.showOrb and db.style ~= "text" then Print("The temperature goes with the orb: /imw style text brings the readout back.") end
	elseif cmd == "style" then
		arg = arg:lower()
		if arg ~= "" and arg ~= "text" and arg ~= "orb" and arg ~= "off" then Print("Usage: /imw style text | orb | off") return end
		SetStyle(arg ~= "" and arg or ns.NextStyle(db.style, true))
		Print(db.style == "orb" and "Just the temperature, beside the sky orb."
			or db.style == "off" and "The readout is hidden: hover the sky orb for the weather."
			or "The readout is back beside the minimap.")
		if db.style ~= "text" and not db.showOrb then Print("The sky orb is hidden: /imw orb shows it.") end
		return
	elseif cmd == "icon" then db.tempIcon = not db.tempIcon
	elseif cmd == "arc" then
		arg = arg:lower()
		if arg ~= "high" and arg ~= "middle" and arg ~= "low" then Print("Usage: /imw arc high | middle | low") return end
		db.arc = arg
	elseif cmd == "gap" or cmd == "font" or cmd == "y" then
		local v = tonumber(arg)
		if not v then Print("Usage: /imw " .. cmd .. " <number>") return end
		if cmd == "gap" then db.gap = max(0, min(40, v))
		elseif cmd == "y" then db.yOffset = max(-60, min(60, floor(v)))
		else db.fontSize = max(8, min(18, floor(v))) end
	elseif cmd == "stock" then
		arg = arg:lower()
		if arg == "on" then db.useStock = true
		elseif arg == "off" then db.useStock = false
		else db.useStock = not db.useStock end
		Print(db.useStock and "The sky is drawn on the stock day/night icon."
			or "The orb now has its own spot; the stock day/night icon is back.")
	elseif cmd == "fire" or cmd == "forge" then
		local kind = cmd == "forge" and "forge" or "hearth"
		if fire and fire.kind == kind then
			fire = nil
			Print("You step away from the warmth.")
		else
			local x, y, map = PlayerPos()
			fire = { kind = kind, x = x, y = y, map = map, expires = GetTime() + FIRE_MINUTES * 60 }
			Print(kind == "forge" and "You stand in the heat of the forge. Walk away to leave it."
				or "You warm yourself by the fire. Walk away to leave it.")
			if RememberSpot(kind) then
				Print("Remembered: you'll feel it here automatically from now on (/imw forget to undo).")
			end
		end
	elseif cmd == "forget" then
		local x, y, map = PlayerPos()
		local n = 0
		for i = #db.spots, 1, -1 do
			local s = db.spots[i]
			if x and s[3] == map and (x - s[1]) ^ 2 + (y - s[2]) ^ 2 <= SPOT_RANGE * SPOT_RANGE then
				table.remove(db.spots, i)
				n = n + 1
			end
		end
		fire = nil
		Print(n > 0 and ("Forgot %d fire%s here."):format(n, n == 1 and "" or "s") or "No remembered fire here.")
	elseif cmd == "spots" then
		Print(("You have discovered %d fires and forges. As lines for ns.FireSpots in Data.lua:"):format(#db.spots))
		for _, s in ipairs(db.spots) do
			print(("{ %.1f, %.1f, %d, \"%s\" },"):format(s[1], s[2], s[3], s[4]))
		end
		return
	elseif cmd == "hide" or cmd == "unhide" then
		if arg == "" then Print("Usage: /imw " .. cmd .. " FrameName  (hover the frame with /fstack to find its name)") return end
		if cmd == "hide" then
			if type(_G[arg]) ~= "table" then Print("No frame named '" .. arg .. "' exists.") return end
			db.hide[arg] = true
			Print("Hiding " .. arg .. ".")
		else
			db.hide[arg] = nil
			if type(_G[arg]) == "table" and _G[arg].Show then _G[arg]:Show() end
			Print("No longer hiding " .. arg .. ".")
		end
	elseif cmd == "reset" then
		db.gap, db.fontSize, db.arc, db.yOffset = DEFAULTS.gap, DEFAULTS.fontSize, DEFAULTS.arc, 0
		Print("Layout reset.")
	else
		Print("Unknown command. Try /imw help")
		return
	end
	ApplySettings()
end
