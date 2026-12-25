
--!nonstrict
--[[
	================================================================================
	ON SHADER  v26.1  "APEX VISUAL ENGINE"
	================================================================================
	Client-side Luau visual enhancement framework.

	ENGINE:
	Controller-based rendering architecture with resource management,
	validated configuration, adaptive performance, scene analysis,
	time-sliced scanning, and diagnostic reporting.

	RENDERING:
	Natural lighting, atmospheric depth, simulated ray tracing,
	camera-sampled reflections, sampled bounce lighting, material
	enhancement, dynamic shadows, water effects, and environmental detail.

	V26.1 MAINTENANCE UPDATE:
	Focused bug fixes, stability improvements, safer controller cleanup,
	configuration handling, atmosphere color correction, and rendering
	consistency improvements.

	MAINTENANCE PRIORITIES:
	- Fix visual artifacts and incorrect lighting behavior.
	- Prevent unwanted atmospheric color contamination.
	- Improve controller error isolation and resource cleanup.
	- Preserve existing rendering features and public API compatibility.
	- Reduce unnecessary rendering and scene-processing overhead.
	- Maintain compatibility with existing V26.1 configurations.

	DESIGN PRINCIPLES:
	Realism over excessive gloss.
	Natural lighting over artificial brightness.
	Environmental depth over unnecessary effects.
	Performance over needless visual complexity.

	COMPATIBILITY:
	Client-side visual framework with no server-side dependencies.
	Existing V26.1 configuration and public API are preserved.

	LIMITATIONS:
	Simulated reflections and bounce lighting are approximations,
	not hardware ray tracing. Background blur and true motion blur
	are not provided by this framework.

	VALIDATION:
	Runtime behavior must be verified in Roblox.
	Static checks and stand-in tests do not guarantee device compatibility.

	================================================================================
]]


local VERSION = "26.1-Apex"
local SCHEMA_VERSION = 3
local SAVE_FILE = "ON_Shader_v26_config.json"

-- #00 BOOT DIAGNOSTICS + EXECUTOR COMPATIBILITY LAYER ---------------------------
-- NOTE: the main chunk has a hard limit of 200 local registers. Large sections
-- below run inside their own functions (Boot.try) so executors that compile
-- without optimisation can still load this file. Keep new locals inside them.
local Boot = { stage = "bootstrap", failed = {} }

function Boot.enter(stage)
	Boot.stage = stage
	pcall(print, "[ON Shader] boot: " .. stage)
end

function Boot.try(stage, fn)
	Boot.stage = stage
	local ok, err = pcall(fn)
	if not ok then
		local text = stage .. ": " .. tostring(err)
		Boot.failed[#Boot.failed + 1] = text
		pcall(warn, "[ON Shader] boot: FAILED at " .. text)
	end
	return ok, err
end

-- On-screen notice for problems, visible without opening the executor console.
function Boot.notify(text)
	pcall(function()
		game:GetService("StarterGui"):SetCore("SendNotification",
			{ Title = "ON Shader V26.1", Text = string.sub(tostring(text), 1, 180), Duration = 15 })
	end)
end

Boot.enter("bootstrap")
Boot.enter("environment detection")

-- The only place that looks for executor-specific functions.
-- EXT.<name> is nil when unavailable; callers must check before use.
local EXEC_ENV, EXT
Boot.try("compatibility layer", function()
	EXEC_ENV = _G
	pcall(function()
		if type(getgenv) == "function" then
			local env = getgenv()
			if type(env) == "table" then EXEC_ENV = env end
		end
	end)

	-- getgenv(), then _G, then the script's own globals (not every executor
	-- mirrors its functions into getgenv()).
	local function optionalFn(name, direct)
		local f = nil
		pcall(function() f = EXEC_ENV[name] end)
		if type(f) == "function" then return f end
		pcall(function() f = _G[name] end)
		if type(f) == "function" then return f end
		if direct then pcall(function() f = direct() end) end
		if type(f) == "function" then return f end
		return nil
	end

	EXT = {
		gethui = optionalFn("gethui", function() return gethui end),
		sethidden = optionalFn("sethiddenproperty", function() return sethiddenproperty end),
		writefile = optionalFn("writefile", function() return writefile end),
		readfile = optionalFn("readfile", function() return readfile end),
		isfile = optionalFn("isfile", function() return isfile end),
		clipboard = optionalFn("setclipboard", function() return setclipboard end)
			or optionalFn("toclipboard", function() return toclipboard end),
	}

	-- Diagnostics only: behaviour never depends on the executor's name.
	local executor = "unknown"
	local identify = optionalFn("identifyexecutor", function() return identifyexecutor end)
	if identify then
		pcall(function() executor = tostring((identify())) end)
	end
	local found = {}
	for _, key in ipairs({ "gethui", "sethidden", "writefile", "readfile", "isfile", "clipboard" }) do
		found[#found + 1] = key .. "=" .. (EXT[key] and "yes" or "no")
	end
	pcall(print, "[ON Shader] compat: executor=" .. executor .. " " .. table.concat(found, " "))
end)
EXEC_ENV = EXEC_ENV or _G
EXT = EXT or {}

-- #01 RE-EXECUTION GUARD ------------------------------------------------------
for _, holder in ipairs({ EXEC_ENV, _G }) do
	pcall(function()
		if type(holder) == "table" and type(holder.ONShader) == "table" then
			if type(holder.ONShader.Cleanup) == "function" then
				pcall(holder.ONShader.Cleanup)
			end
			holder.ONShader = nil
		end
	end)
end

-- #02 SERVICES ----------------------------------------------------------------
local Workspace = workspace
local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local HapticService = game:GetService("HapticService")
local StarterGui = game:GetService("StarterGui")
local HttpService = nil
pcall(function() HttpService = game:GetService("HttpService") end)
local StatsService = nil
pcall(function() StatsService = game:GetService("Stats") end)

-- Executor auto-execute can run before the client has finished loading.
if not game:IsLoaded() then
	game.Loaded:Wait()
end
while not Players.LocalPlayer do
	Players:GetPropertyChangedSignal("LocalPlayer"):Wait()
end

local LocalPlayer = Players.LocalPlayer
local Terrain = Workspace:FindFirstChildOfClass("Terrain")

-- Shared registry of controllers (declared early so modules can reference each other).
local C = {}

-- #03 UTILITIES ---------------------------------------------------------------
local function isnum(v)
	return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

-- NaN / inf / nil safe: invalid input returns lo.
local function clamp(v, lo, hi)
	if not isnum(v) then return lo end
	if v < lo then return lo elseif v > hi then return hi end
	return v
end

local function lerp(a, b, t) return a + (b - a) * t end
local function smooth(dt, speed) return 1 - math.exp(-speed * dt) end
local function rgb(r, g, b) return Color3.fromRGB(r, g, b) end
local function mulColor(a, b) return Color3.new(a.R * b.R, a.G * b.G, a.B * b.B) end
local function scaleColor(c, s)
	return Color3.new(clamp(c.R * s, 0, 1), clamp(c.G * s, 0, 1), clamp(c.B * s, 0, 1))
end
local function weakTable() return setmetatable({}, { __mode = "k" }) end
local function countKeys(t)
	local n = 0
	for _ in pairs(t) do n = n + 1 end
	return n
end
local function deepCopy(t)
	if type(t) ~= "table" or getmetatable(t) ~= nil then return t end
	local o = {}
	for k, v in pairs(t) do o[k] = deepCopy(v) end
	return o
end
local function concatLists(...)
	local out = {}
	for _, list in ipairs({ ... }) do
		for _, v in ipairs(list) do out[#out + 1] = v end
	end
	return out
end

-- Dirty-checked property writes. Avoids re-writing identical values every frame
-- (less replication of work to the renderer and no needless property-changed churn).
local Wr = { last = weakTable() }
local function wcache(inst)
	local t = Wr.last[inst]
	if not t then t = {}; Wr.last[inst] = t end
	return t
end
function Wr.num(inst, prop, v, eps)
	if not isnum(v) then return end
	local t = wcache(inst)
	local o = t[prop]
	if o == nil or math.abs(o - v) > (eps or 1e-4) then
		t[prop] = v
		inst[prop] = v
	end
end
function Wr.col(inst, prop, c, eps)
	if not c or not isnum(c.R) or not isnum(c.G) or not isnum(c.B) then return end
	local t = wcache(inst)
	local o = t[prop]
	if o == nil or math.abs(o.R - c.R) + math.abs(o.G - c.G) + math.abs(o.B - c.B) > (eps or 0.002) then
		t[prop] = c
		inst[prop] = c
	end
end
function Wr.val(inst, prop, v)
	local t = wcache(inst)
	if t[prop] ~= v then
		t[prop] = v
		inst[prop] = v
	end
end
function Wr.reset() Wr.last = weakTable() end

-- #04 DIAGNOSTICS (categorised, de-duplicated logging) -------------------------
local Diag = {
	buf = {},
	max = 200,
	dedupe = {},
	dedupeCount = 0,
	counts = { INFO = 0, WARNING = 0, ERROR = 0, DEBUG = 0 },
	suppressed = 0,
	debug = false,
	dirty = false,
}

function Diag.log(level, tag, msg)
	msg = tostring(msg)
	if level == "DEBUG" and not Diag.debug then return end
	local now = os.clock()
	local key = level .. "|" .. tag .. "|" .. msg
	local d = Diag.dedupe[key]
	if d and now - d.t < 30 then
		d.n = d.n + 1
		Diag.suppressed = Diag.suppressed + 1
		return
	end
	local suffix = ""
	if d and d.n > 1 then suffix = " (+" .. tostring(d.n - 1) .. " repeats)" end
	if Diag.dedupeCount > 300 then
		Diag.dedupe = {}
		Diag.dedupeCount = 0
	end
	if not d then Diag.dedupeCount = Diag.dedupeCount + 1 end
	Diag.dedupe[key] = { t = now, n = 1 }

	Diag.counts[level] = (Diag.counts[level] or 0) + 1
	Diag.buf[#Diag.buf + 1] = { t = now, level = level, tag = tag, msg = msg .. suffix }
	if #Diag.buf > Diag.max then table.remove(Diag.buf, 1) end
	Diag.dirty = true

	if level == "WARNING" or level == "ERROR" then
		pcall(warn, "[ON Shader] " .. level .. " " .. tag .. ": " .. msg .. suffix)
	elseif level == "INFO" then
		pcall(print, "[ON Shader] " .. tag .. ": " .. msg .. suffix)
	end
end

local function safe(tag, fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then Diag.log("ERROR", tag, err) end
	return ok
end

-- #05 RESOURCE MANAGER (ownership + idempotent cleanup) ------------------------
local Res = {
	alive = true,
	cleaned = false,
	conns = {},
	insts = setmetatable({}, { __mode = "k" }), -- weak: destroyed/unreferenced instances can be collected
	threads = {},
	binds = {},
	OWN_ATTR = "ONShaderOwned",
}

function Res.connect(signal, fn)
	if not signal or not Res.alive then return nil end
	local ok, c = pcall(function() return signal:Connect(fn) end)
	if ok and c then
		Res.conns[c] = true
		return c
	end
	return nil
end

function Res.disconnect(c)
	if not c then return end
	pcall(function() c:Disconnect() end)
	Res.conns[c] = nil
end

function Res.own(inst)
	if inst then
		Res.insts[inst] = true
		pcall(function() inst:SetAttribute(Res.OWN_ATTR, true) end)
	end
	return inst
end

function Res.destroy(inst)
	if not inst then return end
	Res.insts[inst] = nil
	pcall(function() inst:Destroy() end)
end

-- Create an instance this script owns. Failures return nil (never throw).
local function make(class, props, parent)
	local ok, obj = pcall(function()
		local inst = Instance.new(class)
		if props then
			for k, v in pairs(props) do
				pcall(function() inst[k] = v end)
			end
		end
		if parent then inst.Parent = parent end
		return inst
	end)
	if ok and obj then
		Res.own(obj)
		return obj
	end
	return nil
end

local function pruneThreads()
	for i = #Res.threads, 1, -1 do
		local th = Res.threads[i]
		local dead = false
		pcall(function() dead = (coroutine.status(th) == "dead") end)
		if dead then table.remove(Res.threads, i) end
	end
end

function Res.spawn(fn)
	if not Res.alive then return nil end
	local th = task.spawn(fn)
	if #Res.threads > 32 then pruneThreads() end
	Res.threads[#Res.threads + 1] = th
	return th
end

function Res.delay(sec, fn)
	if not Res.alive then return nil end
	local th = task.delay(sec, function()
		if Res.alive then fn() end
	end)
	if #Res.threads > 32 then pruneThreads() end
	Res.threads[#Res.threads + 1] = th
	return th
end

function Res.bindRender(name, priority, fn)
	if not Res.alive then return false end
	local ok = pcall(function() RunService:BindToRenderStep(name, priority, fn) end)
	if ok then Res.binds[name] = true end
	return ok
end

function Res.counts()
	return {
		connections = countKeys(Res.conns),
		instances = countKeys(Res.insts),
		threads = #Res.threads,
		renderBinds = countKeys(Res.binds),
	}
end

-- Remove stale script-owned instances left behind by a crashed earlier run.
local function sweepLeftovers()
	local roots = { Lighting, Terrain, Workspace.CurrentCamera }
	for _, root in ipairs(roots) do
		if root then
			pcall(function()
				for _, child in ipairs(root:GetChildren()) do
					local owned = false
					pcall(function() owned = child:GetAttribute(Res.OWN_ATTR) == true end)
					if owned then pcall(function() child:Destroy() end) end
				end
			end)
		end
	end
	-- Legacy v24 names (created by earlier versions of this same script).
	for _, n in ipairs({ "ON_ColorGrade", "ON_Bloom", "ON_SunRays", "ON_MotionBlur", "ON_DOF",
		"ON_Atmosphere", "ON_Sky", "ONShaderAtmosphere" }) do
		local o = Lighting:FindFirstChild(n)
		if o then pcall(function() o:Destroy() end) end
	end
	if Terrain then
		local o = Terrain:FindFirstChild("ON_Clouds")
		if o then pcall(function() o:Destroy() end) end
	end
end

-- GUI parent fallback: 1. gethui() 2. PlayerGui 3. CoreGui. Each is protected.
local function getPlayerGui()
	if not LocalPlayer then return nil end
	local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
	if not pg then
		pcall(function() pg = LocalPlayer:WaitForChild("PlayerGui", 5) end)
	end
	return pg
end

local GUI_NAMES = { "ON_UI_v18", "ON_UI_v19", "ON_UI_v21", "ON_UI_v22", "ON_UI_v24_0", "ON_UI_v24_3",
	"ON_UI_v24_4", "ON_Vignette", "ON_WastedScreen", "ON_UI_v26", "ON_Overlay_v26", "ON_Wasted_v26" }

local function guiParents()
	local list, seen = {}, {}
	local function add(p)
		if typeof(p) == "Instance" and not seen[p] then
			seen[p] = true
			list[#list + 1] = p
		end
	end
	if EXT.gethui then
		pcall(function() add(EXT.gethui()) end)
	end
	pcall(function() add(getPlayerGui()) end)
	pcall(function() add(game:GetService("CoreGui")) end)
	return list
end

local function sweepGuis()
	for _, parent in ipairs(guiParents()) do
		for _, n in ipairs(GUI_NAMES) do
			pcall(function()
				local g = parent:FindFirstChild(n)
				if g then g:Destroy() end
			end)
		end
	end
end

local function tryParent(gui)
	if not gui then return false end
	for _, p in ipairs(guiParents()) do
		local ok = pcall(function() gui.Parent = p end)
		if ok then
			local pOk, cur = pcall(function() return gui.Parent end)
			if pOk and cur == p then return true end
		end
	end
	return false
end

-- Property write that falls back to sethiddenproperty only when it exists.
local function forceSet(inst, prop, value)
	if not inst then return false end
	local ok = pcall(function() inst[prop] = value end)
	local cur = nil
	pcall(function() cur = inst[prop] end)
	if ok and cur == value then return true end
	if EXT.sethidden then
		if pcall(EXT.sethidden, inst, prop, value) then return true end
	end
	return false
end

-- #06 CONFIGURATION (versioned schema, validation, import/export) --------------
local SCHEMA = {}
local function def(key, kind, default, lo, hi)
	SCHEMA[#SCHEMA + 1] = { key = key, kind = kind, default = default, lo = lo, hi = hi }
end

-- Core
def("Quality", "int", 6, 1, 10) -- 9 = Custom, 10 = Super Ultra (appended: saved indices stay valid)
def("VisualsEnabled", "bool", true)
def("AdaptiveEnabled", "bool", true)
def("AdaptiveMode", "int", 2, 1, 4)
def("AdaptiveSensitivity", "num", 1, 0.25, 2)
def("DebugMode", "bool", false)
def("Persist", "bool", true)
def("AutoLoad", "bool", false)
-- Mirrors of the active preset's scan numbers (written by applyQuality)
def("ScanRadius", "num", 500, 40, 1000)
def("ScanInterval", "num", 0.75, 0.15, 10)
def("AnalyzeInterval", "num", 0.16, 0.05, 5)
def("BiomeInterval", "num", 0.85, 0, 20)
-- Feature switches (names kept from v24 where they existed)
def("EnableEngineHooks", "bool", true)
def("EngineTechnology", "bool", false)
def("EnablePBRMaterials", "bool", true)
def("EnableShadowBoost", "bool", true)
def("EnableWaterEngine", "bool", true)
def("EnableWaterFx", "bool", true)
def("EnableTerrainWater", "bool", true)
def("EnableTerrainDecoration", "bool", true)
def("EnableClouds", "bool", true)
def("EnableEyeAdaptation", "bool", true)
def("EnableBiomeFog", "bool", true)
def("EnableDOF", "bool", true)
def("EnableMotionBlur", "bool", true)
def("EnableRealisticSmoke", "bool", true)
def("EnableFakeRayTracing", "bool", true) -- name kept for v24 compat; it is a light-bounce ambient tint
def("EnableRain", "bool", true)
def("EnableWind", "bool", true)
def("EnableStormFlash", "bool", false)
def("EnableWetSurfaces", "bool", true)
def("EnableUnderwater", "bool", true)
def("EnableSceneAdapt", "bool", true)
def("EnableMaterialColor", "bool", true)
def("EnableVignette", "bool", true)
def("EnableCinematicBars", "bool", false)
def("EnableCRTEffect", "bool", false)
def("EnablePhotoMode", "bool", false)
def("EnableFlashlight", "bool", true)
def("EnableWalkShake", "bool", false)
def("EnableRunVibrate", "bool", true)
def("EnableEyeRealism", "bool", true)
def("EnableGazeSettle", "bool", false)
def("EnableTransitionBlink", "bool", true)
def("EnableWastedScreen", "bool", true)
def("EnableAutoRagdoll", "bool", true)
-- Look / weather / scene selection
def("EnableSimReflections", "bool", true)
def("ReflectionStrength", "num", 0.8, 0, 1.5)
def("EnableFoliageLight", "bool", true)
def("FoliageStrength", "num", 1, 0, 2)
def("EnableScattering", "bool", true)
def("EnableCharacterShadows", "bool", true)
def("EnableDynamicWeather", "bool", false)
def("WeatherChangeMinutes", "num", 6, 1, 60)
def("AtmospherePreset", "int", 1, 1, 7)
def("TerrainWaterReflectance", "num", 0.7, 0, 1)
def("Look", "int", 6, 1, 8)
def("WeatherIndex", "int", 1, 1, 11)
def("BiomeOverride", "int", 1, 1, 8)
def("FogColorIndex", "int", 1, 1, 6)
def("FlashlightTintIndex", "int", 1, 1, 4)
-- Time
def("CycleDay", "bool", false)
def("CycleMinutes", "num", 24, 0.1, 240)
-- Water
def("WaterProximityRadius", "num", 20, 0, 80)
def("WaterProximityBlueOnly", "bool", true)
def("WaterPartTransparency", "num", 0.35, 0.05, 0.85)
def("TerrainWaterTransparency", "num", 0.88, 0, 1)
def("TerrainWaterWaveSize", "num", 0.35, 0, 1)
def("TerrainWaterWaveSpeed", "num", 14, 0, 40)
-- Camera
def("FOVOverride", "bool", false)
def("CustomFOV", "num", 70, 40, 120)
def("CameraRollDeg", "num", 0, -45, 45)
def("WalkShakeAmount", "num", 0.045, 0, 0.3)
def("RunShakeAmount", "num", 0.095, 0, 0.4)
def("RunVibrateCooldown", "num", 0.24, 0.1, 2)
def("DOFFar", "num", 0.10, 0, 1)
def("DOFNear", "num", 0.03, 0, 1)
def("MotionBlurSens", "num", 0.85, 0, 3)
def("MotionBlurMax", "num", 10, 0, 24)
-- Smoke / bounce
def("SmokeWindStrength", "num", 2.2, 0, 10)
def("SmokeRiseBoost", "num", 1.15, 0.2, 3)
def("SmokeSoftness", "num", 1.15, 0.2, 2)
def("RTBounceStrength", "num", 0.65, 0, 1.5)
def("RTSpecularBoost", "num", 1.0, 0.2, 2)
def("RTNightContrast", "num", 0, -0.2, 0.3)
-- Advanced multipliers
def("PostIntensity", "num", 1, 0, 2)
def("AnimSpeed", "num", 1, 0.25, 3)
def("ScanDistanceMult", "num", 1, 0.4, 1.5)
def("SceneIntervalMult", "num", 1, 0.5, 3)
def("ShadowIntensity", "num", 1, 0.4, 1.6)
def("AtmosphereIntensity", "num", 1, 0, 2)
def("WaterDetail", "num", 1, 0, 1.5)
def("MaterialEnhance", "num", 1, 0, 2)
def("NightVisibility", "num", 0.35, 0, 1)
def("CinematicContrast", "num", 0, 0, 0.2)
def("MaxLightBrightness", "num", 0, 0, 20) -- 0 = never clamp game lights (v24 clamped at 6)

local TSCHEMA = {}
local function tdef(key, default, lo, hi)
	TSCHEMA[#TSCHEMA + 1] = { key = key, kind = "num", default = default, lo = lo, hi = hi }
end
tdef("Exposure", 0.00, -1, 1)
tdef("Contrast", 0.00, -0.3, 0.4)
tdef("Saturation", 0.00, -0.4, 0.5)
tdef("Bloom", 1.00, 0, 2.5) -- v26: 1.0 = neutral multiplier (v24 default 0.15 was double-scaled)
tdef("Rays", 0.85, 0, 2.5)
tdef("Haze", 0.85, 0, 2.5)
tdef("FogStart", 95, 0, 2000)
tdef("FogEnd", 1350, 30, 5000)
tdef("Vignette", 0.45, 0, 2)
tdef("CRT", 0.65, 0, 1.5)
tdef("Clouds", 1.00, 0, 1.6)
tdef("MotionBlur", 0.75, 0, 2.5)
tdef("DOF", 0.75, 0, 3)
tdef("Smoke", 0.90, 0, 2.5)

local CONFIG = {}
local TUNE = {}
local TUNE_DEFAULT = {}
for _, e in ipairs(SCHEMA) do CONFIG[e.key] = e.default end
for _, e in ipairs(TSCHEMA) do TUNE[e.key] = e.default; TUNE_DEFAULT[e.key] = e.default end
CONFIG.LockTime = nil
-- Input bindings (not part of the exported schema: Enum values are not JSON-safe)
CONFIG.FlashlightKey = Enum.KeyCode.F
CONFIG.MenuKey = Enum.KeyCode.RightShift

local Cfg = { version = 0, snap = {}, tsnap = {}, lockSnap = false, listeners = {} }

local function coerce(e, v)
	if e.kind == "bool" then
		if type(v) == "boolean" then return v end
		if type(v) == "number" and v == v then return v ~= 0 end
		return e.default
	end
	if not isnum(v) then return e.default end
	v = clamp(v, e.lo, e.hi)
	if e.kind == "int" then v = math.floor(v + 0.5) end
	return v
end

-- Validate every value; returns true when anything changed since the last call.
function Cfg.validate()
	local changed = false
	for _, e in ipairs(SCHEMA) do
		local cur = CONFIG[e.key]
		local fixed = coerce(e, cur)
		if fixed ~= cur then
			CONFIG[e.key] = fixed
			Diag.log("WARNING", "config", "invalid value for " .. e.key .. " replaced by " .. tostring(fixed))
		end
		if Cfg.snap[e.key] ~= fixed then
			Cfg.snap[e.key] = fixed
			changed = true
		end
	end
	for _, e in ipairs(TSCHEMA) do
		local cur = TUNE[e.key]
		local fixed = coerce(e, cur)
		if fixed ~= cur then
			TUNE[e.key] = fixed
			Diag.log("WARNING", "config", "invalid tune value " .. e.key .. " replaced by " .. tostring(fixed))
		end
		if Cfg.tsnap[e.key] ~= fixed then
			Cfg.tsnap[e.key] = fixed
			changed = true
		end
	end
	if CONFIG.LockTime ~= nil then
		if not isnum(CONFIG.LockTime) then
			CONFIG.LockTime = nil
		else
			CONFIG.LockTime = CONFIG.LockTime % 24
		end
	end
	local lockNow = CONFIG.LockTime ~= nil
	if lockNow ~= Cfg.lockSnap then Cfg.lockSnap = lockNow; changed = true end
	if changed then Cfg.version = Cfg.version + 1 end
	return changed
end

function Cfg.set(key, value)
	for _, e in ipairs(SCHEMA) do
		if e.key == key then
			CONFIG[key] = coerce(e, value)
			return true
		end
	end
	return false
end

function Cfg.snapshot()
	local out = { schema = SCHEMA_VERSION, config = {}, tune = {} }
	for _, e in ipairs(SCHEMA) do out.config[e.key] = CONFIG[e.key] end
	for _, e in ipairs(TSCHEMA) do out.tune[e.key] = TUNE[e.key] end
	out.lockTime = CONFIG.LockTime
	return out
end

-- Old v24 names are migrated, unknown keys ignored, every value validated.
local V24_MOOD_TO_WEATHER = { [1] = 1, [2] = 5, [3] = 4, [4] = 2 }
function Cfg.apply(data)
	if type(data) ~= "table" then return false, "not a table" end
	local cfgT = type(data.config) == "table" and data.config or data
	local tuneT = type(data.tune) == "table" and data.tune or nil
	local n = 0
	for _, e in ipairs(SCHEMA) do
		local v = cfgT[e.key]
		if v ~= nil then
			CONFIG[e.key] = coerce(e, v)
			n = n + 1
		end
	end
	if cfgT.MoodIndex ~= nil and cfgT.WeatherIndex == nil and isnum(cfgT.MoodIndex) then
		CONFIG.WeatherIndex = V24_MOOD_TO_WEATHER[math.floor(cfgT.MoodIndex)] or 1
	end
	if tuneT then
		for _, e in ipairs(TSCHEMA) do
			if tuneT[e.key] ~= nil then TUNE[e.key] = coerce(e, tuneT[e.key]); n = n + 1 end
		end
	end
	local lt = data.lockTime
	if lt == nil and type(data.config) ~= "table" then lt = cfgT.LockTime end
	if isnum(lt) then CONFIG.LockTime = lt % 24 end
	Cfg.validate()
	return true, n
end

function Cfg.resetAll()
	for _, e in ipairs(SCHEMA) do CONFIG[e.key] = e.default end
	for _, e in ipairs(TSCHEMA) do TUNE[e.key] = e.default end
	CONFIG.LockTime = nil
	Cfg.validate()
end

function Cfg.resetTune()
	for _, e in ipairs(TSCHEMA) do TUNE[e.key] = e.default end
end

function Cfg.export()
	if not HttpService then return nil, "HttpService unavailable" end
	local ok, str = pcall(function() return HttpService:JSONEncode(Cfg.snapshot()) end)
	if ok then return str end
	return nil, tostring(str)
end

function Cfg.import(str)
	if not HttpService then return false, "HttpService unavailable" end
	if type(str) ~= "string" or #str < 2 or #str > 20000 then return false, "empty or oversized text" end
	local ok, data = pcall(function() return HttpService:JSONDecode(str) end)
	if not ok or type(data) ~= "table" then return false, "not valid JSON" end
	return Cfg.apply(data)
end

-- Persistence uses executor file APIs only if they exist; the script works without them.
function Cfg.canPersist()
	return EXT.writefile ~= nil and EXT.readfile ~= nil and EXT.isfile ~= nil
end

function Cfg.save()
	if not CONFIG.Persist or not Cfg.canPersist() then return false, "persistence unavailable" end
	local str = Cfg.export()
	if not str then return false, "export failed" end
	local ok, err = pcall(EXT.writefile, SAVE_FILE, str)
	if ok then return true end
	return false, tostring(err)
end

function Cfg.load()
	if not Cfg.canPersist() then return false, "persistence unavailable" end
	local exists = false
	pcall(function() exists = EXT.isfile(SAVE_FILE) end)
	if not exists then return false, "no saved file" end
	local ok, str = pcall(EXT.readfile, SAVE_FILE)
	if not ok or type(str) ~= "string" then return false, "read failed" end
	return Cfg.import(str)
end

-- #07 STATIC DATA: QUALITY PRESETS, LOOKS, WEATHER, SCENE, KEYFRAMES ------------
local FLAG_KEYS = {
	"EnablePBRMaterials", "EnableShadowBoost", "EnableWaterEngine", "EnableWaterFx", "EnableTerrainWater",
	"EnableTerrainDecoration", "EnableClouds", "EnableEyeAdaptation", "EnableBiomeFog", "EnableDOF",
	"EnableMotionBlur", "EnableRealisticSmoke", "EnableFakeRayTracing", "EnableRain", "EnableWind",
	"EnableWetSurfaces", "EnableUnderwater", "EnableSceneAdapt", "EnableMaterialColor",
	"EnableSimReflections", "EnableFoliageLight", "EnableScattering",
}

local ON_POTATO = { "EnableTerrainWater" }
local ON_SUPERLOW = concatLists(ON_POTATO, { "EnableUnderwater" })
local ON_LOW = concatLists(ON_SUPERLOW, { "EnablePBRMaterials", "EnableWaterEngine", "EnableClouds",
	"EnableEyeAdaptation", "EnableRealisticSmoke", "EnableWind", "EnableScattering" })
local ON_MEDIUM = concatLists(ON_LOW, { "EnableShadowBoost", "EnableTerrainDecoration", "EnableBiomeFog",
	"EnableMotionBlur", "EnableWaterFx", "EnableRain", "EnableWetSurfaces", "EnableSceneAdapt",
	"EnableMaterialColor", "EnableFakeRayTracing",
	"EnableSimReflections", "EnableFoliageLight" })
local ON_HIGH = concatLists(ON_MEDIUM, { "EnableDOF" })

-- scan numbers are mirrored into CONFIG; caps are read from the preset table.
local QP = {
	{ name = "Potato", scanRadius = 100, scanInterval = 4.0, analyzeInterval = 1.0, biomeInterval = 0,
		maxParts = 250, budgetMs = 0.6, maxShadowLights = 0, splash = 0, rain = 0, animHz = 10,
		waterDetail = 0.2, bloomCap = 0.25, postScale = 0.6, globalShadows = false, soft = true,
		enum = Enum.QualityLevel.Level01, on = ON_POTATO },
	{ name = "Super Low", scanRadius = 140, scanInterval = 3.0, analyzeInterval = 0.65, biomeInterval = 0,
		maxParts = 400, budgetMs = 0.8, maxShadowLights = 0, splash = 0, rain = 0, animHz = 12,
		waterDetail = 0.3, bloomCap = 0.35, postScale = 0.75, globalShadows = true, soft = true,
		enum = Enum.QualityLevel.Level02, on = ON_SUPERLOW },
	{ name = "Low", scanRadius = 220, scanInterval = 2.2, analyzeInterval = 0.45, biomeInterval = 3.0,
		maxParts = 700, budgetMs = 1.0, maxShadowLights = 0, splash = 0, rain = 0, animHz = 15,
		waterDetail = 0.5, bloomCap = 0.5, postScale = 0.85, globalShadows = true, soft = true,
		enum = Enum.QualityLevel.Level05, on = ON_LOW },
	{ name = "Medium", scanRadius = 320, scanInterval = 1.4, analyzeInterval = 0.28, biomeInterval = 1.8,
		maxParts = 1200, budgetMs = 1.4, maxShadowLights = 8, splash = 5, rain = 14, animHz = 20,
		waterDetail = 0.7, bloomCap = 0.7, postScale = 1.0, globalShadows = true, soft = false,
		enum = Enum.QualityLevel.Level10, on = ON_MEDIUM },
	{ name = "High", scanRadius = 420, scanInterval = 1.0, analyzeInterval = 0.20, biomeInterval = 1.1,
		maxParts = 1800, budgetMs = 1.8, maxShadowLights = 14, splash = 8, rain = 22, animHz = 30,
		waterDetail = 0.85, bloomCap = 0.9, postScale = 1.0, globalShadows = true, soft = false,
		enum = Enum.QualityLevel.Level16, on = ON_HIGH },
	{ name = "Very High", scanRadius = 500, scanInterval = 0.75, analyzeInterval = 0.16, biomeInterval = 0.85,
		maxParts = 2400, budgetMs = 2.2, maxShadowLights = 18, splash = 10, rain = 30, animHz = 30,
		waterDetail = 1.0, bloomCap = 1.0, postScale = 1.0, globalShadows = true, soft = false,
		enum = Enum.QualityLevel.Level21, on = ON_HIGH },
	{ name = "Ultra", scanRadius = 600, scanInterval = 0.6, analyzeInterval = 0.14, biomeInterval = 0.7,
		maxParts = 3200, budgetMs = 2.6, maxShadowLights = 24, splash = 12, rain = 36, animHz = 40,
		waterDetail = 1.1, bloomCap = 1.1, postScale = 1.05, globalShadows = true, soft = false,
		enum = Enum.QualityLevel.Level21, on = ON_HIGH },
	{ name = "Cinematic", scanRadius = 700, scanInterval = 0.5, analyzeInterval = 0.12, biomeInterval = 0.6,
		maxParts = 4000, budgetMs = 3.0, maxShadowLights = 28, splash = 12, rain = 44, animHz = 45,
		waterDetail = 1.2, bloomCap = 1.2, postScale = 1.15, globalShadows = true, soft = false,
		enum = Enum.QualityLevel.Level21, on = ON_HIGH, cinematic = true },
}
-- Custom starts as a copy of High; markCustom() re-copies the active preset's caps.
QP[9] = deepCopy(QP[5])
QP[9].name = "Custom"
-- Super Ultra is appended after Custom so existing saved tier numbers keep their meaning.
-- Base numbers equal Cinematic (same scan radius, intervals, part and ray budgets). `boost` is
-- applied only at adaptive level 0, so under load this tier falls back to Cinematic's caps.
QP[10] = deepCopy(QP[8])
QP[10].name = "Super Ultra"
QP[10].cinematic = nil -- do not force letterbox bars
QP[10].boost = {
	maxShadowLights = 32, waterDetail = 1.35, glints = 14, planeLife = 5.5, jitter = true,
	foliageCap = 600, foliageBatch = 14, foliageSteps = 32,
	giGain = 1.12, occlusion = 0.09, haze = 1.04, density = 0.008, shadowSoft = 0.92,
}

local QUALITY_NAMES = {}
for i, q in ipairs(QP) do QUALITY_NAMES[i] = q.name end

-- Lighting profiles. Each one changes real parameters (see compose in the Lighting controller).
-- con/sat: ColorCorrection offsets; bloom/rays/haze/vig: multipliers; exp: exposure offset;
-- amb: ambient multiplier delta (negative = deeper shadows); sh: ShadowSoftness multiplier;
-- sceneMul: how strongly scene/weather colour grading applies; nv: night-vision mix.
local LOOKS = {
	{ name = "Natural", con = 0.00, sat = 0.00, bloom = 1.00, rays = 0.90, haze = 0.95, vig = 0.45, exp = 0.00,
		amb = 0.00, sh = 1.00, sceneMul = 1.0, nv = 0, tint = rgb(255, 255, 255) },
	{ name = "Cinematic", con = 0.05, sat = 0.02, bloom = 1.05, rays = 1.00, haze = 1.10, vig = 0.75, exp = 0.01,
		amb = -0.02, sh = 1.05, sceneMul = 1.0, nv = 0, tint = rgb(255, 250, 244) },
	{ name = "Realistic", con = 0.04, sat = -0.02, bloom = 0.85, rays = 0.95, haze = 1.00, vig = 0.50, exp = 0.00,
		amb = -0.06, sh = 1.15, sceneMul = 1.0, nv = 0, tint = rgb(255, 255, 255) },
	{ name = "Vibrant", con = 0.04, sat = 0.14, bloom = 1.10, rays = 1.10, haze = 0.90, vig = 0.55, exp = 0.03,
		amb = 0.02, sh = 0.95, sceneMul = 1.0, nv = 0, tint = rgb(255, 252, 250) },
	{ name = "Moody", con = 0.07, sat = -0.05, bloom = 0.90, rays = 0.80, haze = 1.30, vig = 0.90, exp = -0.03,
		amb = -0.05, sh = 1.10, sceneMul = 1.0, nv = 0, tint = rgb(226, 236, 255) },
	{ name = "Dream", con = -0.015, sat = 0.05, bloom = 1.35, rays = 1.15, haze = 1.35, vig = 0.60, exp = 0.04,
		amb = 0.04, sh = 0.80, sceneMul = 1.0, nv = 0, tint = rgb(255, 246, 252) },
	{ name = "Night Vision", con = 0.05, sat = 0.00, bloom = 0.80, rays = 0.90, haze = 0.95, vig = 0.80, exp = 0.00,
		amb = 0.00, sh = 1.00, sceneMul = 0.6, nv = 1, tint = rgb(255, 255, 255) },
	{ name = "Neutral", con = 0.00, sat = 0.00, bloom = 0.70, rays = 0.70, haze = 0.80, vig = 0.20, exp = 0.00,
		amb = 0.00, sh = 1.00, sceneMul = 0.25, nv = 0, tint = rgb(255, 255, 255) },
}
local LOOK_NAMES = {}
for i, l in ipairs(LOOKS) do LOOK_NAMES[i] = l.name end
local LOOK_ALIASES = { vivid = "Vibrant", dreamy = "Dream", nightvision = "Night Vision", ["night vision"] = "Night Vision" }

local FLASHLIGHT_TINTS = {
	{ name = "Warm Tungsten", color = rgb(255, 240, 214) },
	{ name = "Crisp Daylight", color = rgb(248, 252, 255) },
	{ name = "Moonlit Cyan", color = rgb(196, 226, 255) },
	{ name = "Amber Lantern", color = rgb(255, 198, 128) },
}

local FOG_COLOR_PRESETS = {
	{ name = "Auto (Time/Sky)", color = nil },
	{ name = "Midnight Blue", color = rgb(34, 52, 88) },
	{ name = "Misty Silver", color = rgb(186, 198, 214) },
	{ name = "Golden Haze", color = rgb(236, 184, 134) },
	{ name = "Forest Sage", color = rgb(128, 166, 152) },
	{ name = "Crimson Dusk", color = rgb(168, 76, 92) },
}

local W_NEUTRAL_TINT = rgb(255, 255, 255)
-- Weather modes are CLIENT-SIDE visual profiles only.
-- fogS/fogE: fog start/end multipliers; haze/bright/bloom/rays: multipliers; exp/sat/con/dens/cloud/vigAdd: offsets.
-- rain/wind/wet: 0..1 targets; clock: optional hour (locks time); storm: enables optional flashes.
local WEATHER = {
	{ name = "Off (Natural)", fogS = 1, fogE = 1, haze = 1, bright = 1, bloom = 1, rays = 1, exp = 0, sat = 0, con = 0,
		dens = 0, cloud = 0, cloudDen = 0, vigAdd = 0, rain = 0, wind = 0.15, wet = 0, ambAmt = 0, ambTint = rgb(120, 130, 150), tint = W_NEUTRAL_TINT },
	{ name = "Clear", fogS = 1.2, fogE = 1.35, haze = 0.7, bright = 1.0, bloom = 1.0, rays = 1.15, exp = 0.0, sat = 0.02, con = 0.01,
		dens = -0.02, cloud = -0.22, cloudDen = -0.1, vigAdd = 0, rain = 0, wind = 0.12, wet = 0, ambAmt = 0, ambTint = rgb(130, 150, 190), tint = rgb(255, 253, 250) },
	{ name = "Overcast", fogS = 0.8, fogE = 0.8, haze = 1.2, bright = 0.86, bloom = 0.85, rays = 0.3, exp = -0.02, sat = -0.07, con = -0.01,
		dens = 0.03, cloud = 0.4, cloudDen = 0.25, vigAdd = 0.02, rain = 0, wind = 0.25, wet = 0, ambAmt = 0.1, ambTint = rgb(130, 138, 150), tint = rgb(236, 241, 248) },
	{ name = "Foggy", fogS = 0.35, fogE = 0.38, haze = 1.9, bright = 0.9, bloom = 0.9, rays = 0.3, exp = -0.01, sat = -0.05, con = -0.02,
		dens = 0.12, cloud = 0.2, cloudDen = 0.1, vigAdd = 0.02, rain = 0, wind = 0.1, wet = 0, ambAmt = 0.14, ambTint = rgb(150, 158, 170), tint = rgb(240, 244, 248) },
	{ name = "Misty", fogS = 0.6, fogE = 0.62, haze = 1.4, bright = 0.95, bloom = 1.15, rays = 1.1, exp = 0.0, sat = -0.02, con = -0.01,
		dens = 0.06, cloud = 0.1, cloudDen = 0.05, vigAdd = 0, rain = 0, wind = 0.1, wet = 0.15, ambAmt = 0.08, ambTint = rgb(150, 165, 180), tint = rgb(246, 250, 252) },
	{ name = "Rain Atmosphere", fogS = 0.6, fogE = 0.55, haze = 1.5, bright = 0.8, bloom = 0.85, rays = 0.15, exp = -0.03, sat = -0.09, con = 0.01,
		dens = 0.07, cloud = 0.45, cloudDen = 0.3, vigAdd = 0.03, rain = 0.7, wind = 0.5, wet = 1, ambAmt = 0.12, ambTint = rgb(112, 124, 142), tint = rgb(226, 234, 244) },
	{ name = "Storm Atmosphere", fogS = 0.45, fogE = 0.42, haze = 1.7, bright = 0.66, bloom = 0.9, rays = 0.1, exp = -0.06, sat = -0.12, con = 0.05,
		dens = 0.1, cloud = 0.55, cloudDen = 0.4, vigAdd = 0.06, rain = 1.0, wind = 1.0, wet = 1, ambAmt = 0.16, ambTint = rgb(92, 104, 126), tint = rgb(208, 220, 236), storm = true },
	{ name = "Sunset", fogS = 0.9, fogE = 1.0, haze = 1.1, bright = 1.0, bloom = 1.1, rays = 1.25, exp = 0.0, sat = 0.03, con = 0.02,
		dens = 0, cloud = 0.0, cloudDen = 0, vigAdd = 0.01, rain = 0, wind = 0.2, wet = 0, ambAmt = 0.05, ambTint = rgb(160, 120, 130), tint = rgb(255, 244, 232), clock = 18.25 },
	{ name = "Sunrise", fogS = 0.9, fogE = 0.95, haze = 1.15, bright = 1.0, bloom = 1.1, rays = 1.25, exp = 0.0, sat = 0.02, con = 0.01,
		dens = 0.01, cloud = 0.0, cloudDen = 0, vigAdd = 0.01, rain = 0, wind = 0.15, wet = 0.1, ambAmt = 0.05, ambTint = rgb(150, 130, 150), tint = rgb(255, 246, 238), clock = 6.25 },
	{ name = "Night", fogS = 1.0, fogE = 1.0, haze = 1.0, bright = 1.0, bloom = 0.9, rays = 0.0, exp = 0.0, sat = 0.0, con = 0.0,
		dens = 0, cloud = 0.0, cloudDen = 0, vigAdd = 0, rain = 0, wind = 0.1, wet = 0, ambAmt = 0, ambTint = rgb(70, 84, 120), tint = W_NEUTRAL_TINT, clock = 0 },
	{ name = "Cinematic Night", fogS = 0.9, fogE = 0.9, haze = 1.1, bright = 1.0, bloom = 1.05, rays = 0.0, exp = 0.0, sat = -0.02, con = 0.06,
		dens = 0.02, cloud = 0.0, cloudDen = 0, vigAdd = 0.08, rain = 0, wind = 0.1, wet = 0, ambAmt = 0.04, ambTint = rgb(64, 80, 120), tint = rgb(214, 228, 255), clock = 22.5 },
}
local WEATHER_NAMES = {}
for i, w in ipairs(WEATHER) do WEATHER_NAMES[i] = w.name end

-- Scene (biome) grading targets. tint/sat/con/haze/bloom/spec modify grading; dens adds atmosphere density.
local SCENES = {
	Plain = { tint = rgb(255, 255, 255), sat = 0.0, con = 0.0, haze = 1.0, bloom = 1.0, spec = 1.0, dens = 0.0 },
	Forest = { tint = rgb(249, 255, 247), sat = 0.03, con = 0.0, haze = 1.12, bloom = 1.0, spec = 1.0, dens = 0.02 },
	Desert = { tint = rgb(255, 245, 228), sat = -0.02, con = 0.01, haze = 0.8, bloom = 1.0, spec = 1.0, dens = -0.02 },
	Snow = { tint = rgb(240, 246, 255), sat = -0.01, con = 0.02, haze = 1.2, bloom = 0.85, spec = 1.0, dens = 0.02 },
	Urban = { tint = rgb(255, 255, 255), sat = -0.03, con = 0.02, haze = 1.0, bloom = 0.85, spec = 0.8, dens = 0.0 },
	Water = { tint = rgb(246, 252, 255), sat = 0.02, con = 0.0, haze = 1.1, bloom = 1.0, spec = 1.0, dens = 0.01 },
	Lava = { tint = rgb(255, 238, 228), sat = 0.02, con = 0.03, haze = 1.3, bloom = 1.1, spec = 1.0, dens = 0.03 },
	Neutral = { tint = rgb(255, 255, 255), sat = 0.0, con = 0.0, haze = 1.0, bloom = 1.0, spec = 1.0, dens = 0.0 },
}
local BIOME_OVERRIDE_NAMES = { "Auto", "Forest", "Desert", "Snow", "Urban", "Water", "Lava", "Neutral" }

-- density/haze are multipliers; color is mixed in by `mix`.
local ATMOS_PRESETS = {
	{ name = "Auto", density = 1, haze = 1, mix = 0 },
	{ name = "Natural Morning Mist", density = 1.18, haze = 1.15, mix = 0.30, color = rgb(204, 210, 214) },
	{ name = "Forest Atmosphere", density = 1.10, haze = 0.95, mix = 0.35, color = rgb(150, 176, 158) },
	{ name = "Mountain Fog", density = 1.30, haze = 1.20, mix = 0.40, color = rgb(172, 188, 208) },
	{ name = "Coastal Haze", density = 1.05, haze = 1.35, mix = 0.28, color = rgb(184, 208, 220) },
	{ name = "Horror Atmosphere", density = 1.45, haze = 1.30, mix = 0.65, color = rgb(52, 56, 62) },
	{ name = "Clear Environment", density = 0.45, haze = 0.45, mix = 0 },
}

local PERF_MODES = {
	{ name = "Performance", targetFps = 55, maxLevel = 3, degradeSec = 1.5, recoverSec = 10 },
	{ name = "Balanced", targetFps = 45, maxLevel = 3, degradeSec = 2.5, recoverSec = 8 },
	{ name = "Quality", targetFps = 35, maxLevel = 2, degradeSec = 3.5, recoverSec = 6 },
	{ name = "Cinematic", targetFps = 24, maxLevel = 1, degradeSec = 5.0, recoverSec = 5 },
}
local PERF_MODE_NAMES = {}
for i, m in ipairs(PERF_MODES) do PERF_MODE_NAMES[i] = m.name end

local function K(t, d) d.t = t; return d end
local function copyKey(src, t)
	local d = {}
	for k, v in pairs(src) do d[k] = v end
	d.t = t
	return d
end

local NIGHT = K(0, {
	A = rgb(28, 35, 58), O = rgb(40, 52, 86), S = rgb(138, 162, 238),
	B = 1.38, E = 0.04, D = 0.24, eD = 0.88, eS = 1.0,
	aC = rgb(28, 38, 66), aD = rgb(18, 26, 48), aN = 0.34, aO = 0.04, aG = 0.02, aH = 1.55,
	bI = 0.85, bS = 32, bT = 0.92, rI = 0.0, rS = 0.60,
	cT = rgb(206, 220, 255), cC = 0.00, cS = 0.00, cB = 0.00,
	kC = rgb(54, 68, 106), kV = 0.50, kD = 0.45,
	wC = rgb(14, 34, 62), st = 4500, vg = 0.30,
})

local KEYS = {
	NIGHT,
	copyKey(NIGHT, 4),
	K(5.5, {
		A = rgb(48, 58, 88), O = rgb(72, 88, 126), S = rgb(172, 186, 240),
		B = 1.70, E = 0.04, D = 0.32, eD = 0.90, eS = 1.0,
		aC = rgb(118, 138, 198), aD = rgb(58, 72, 122), aN = 0.28, aO = 0.05, aG = 0.12, aH = 1.50,
		bI = 0.72, bS = 34, bT = 0.92, rI = 0.05, rS = 0.7,
		cT = rgb(216, 226, 255), cC = 0.00, cS = 0.00, cB = 0.00,
		kC = rgb(134, 146, 190), kV = 0.48, kD = 0.44,
		wC = rgb(24, 56, 92), st = 2200, vg = 0.26,
	}),
	K(6.25, {
		A = rgb(72, 66, 82), O = rgb(138, 114, 124), S = rgb(255, 178, 140),
		B = 1.85, E = 0.02, D = 0.38, eD = 0.92, eS = 1.0,
		aC = rgb(245, 174, 132), aD = rgb(118, 92, 146), aN = 0.27, aO = 0.06, aG = 0.45, aH = 1.95,
		bI = 0.75, bS = 36, bT = 0.88, rI = 0.30, rS = 0.85,
		cT = rgb(255, 224, 204), cC = 0.00, cS = 0.04, cB = 0.00,
		kC = rgb(245, 182, 152), kV = 0.52, kD = 0.48,
		wC = rgb(68, 90, 112), st = 350, vg = 0.25,
	}),
	K(7.25, {
		A = rgb(80, 74, 82), O = rgb(146, 128, 126), S = rgb(255, 206, 158),
		B = 2.15, E = 0.00, D = 0.38, eD = 0.95, eS = 1.0,
		aC = rgb(242, 208, 170), aD = rgb(134, 144, 188), aN = 0.24, aO = 0.07, aG = 0.35, aH = 1.65,
		bI = 0.65, bS = 34, bT = 0.94, rI = 0.25, rS = 0.9,
		cT = rgb(255, 238, 218), cC = 0.00, cS = 0.03, cB = 0.00,
		kC = rgb(245, 222, 200), kV = 0.50, kD = 0.48,
		wC = rgb(48, 108, 128), st = 0, vg = 0.22,
	}),
	K(9, {
		A = rgb(72, 80, 96), O = rgb(114, 130, 156), S = rgb(255, 240, 218),
		B = 2.55, E = -0.02, D = 0.35, eD = 1.0, eS = 1.0,
		aC = rgb(224, 220, 210), aD = rgb(114, 128, 158), aN = 0.20, aO = 0.08, aG = 0.20, aH = 1.30,
		bI = 0.55, bS = 30, bT = 0.98, rI = 0.16, rS = 0.9,
		cT = rgb(255, 250, 244), cC = 0.00, cS = 0.02, cB = 0.00,
		kC = rgb(255, 252, 248), kV = 0.48, kD = 0.46,
		wC = rgb(24, 104, 130), st = 0, vg = 0.18,
	}),
	K(12, {
		A = rgb(68, 76, 94), O = rgb(110, 126, 154), S = rgb(255, 248, 236),
		B = 2.9, E = -0.04, D = 0.32, eD = 1.0, eS = 1.0,
		aC = rgb(212, 216, 224), aD = rgb(110, 124, 154), aN = 0.18, aO = 0.08, aG = 0.16, aH = 1.15,
		bI = 0.50, bS = 28, bT = 1.0, rI = 0.12, rS = 1.0,
		cT = rgb(255, 254, 252), cC = 0.00, cS = 0.00, cB = 0.00,
		kC = rgb(255, 255, 255), kV = 0.48, kD = 0.44,
		wC = rgb(20, 106, 134), st = 0, vg = 0.16,
	}),
	K(15.5, {
		A = rgb(72, 78, 94), O = rgb(116, 128, 152), S = rgb(255, 242, 218),
		B = 2.65, E = -0.02, D = 0.34, eD = 1.0, eS = 1.0,
		aC = rgb(224, 218, 206), aD = rgb(116, 126, 152), aN = 0.20, aO = 0.08, aG = 0.22, aH = 1.35,
		bI = 0.55, bS = 30, bT = 0.98, rI = 0.16, rS = 0.9,
		cT = rgb(255, 249, 240), cC = 0.00, cS = 0.02, cB = 0.00,
		kC = rgb(255, 250, 244), kV = 0.48, kD = 0.46,
		wC = rgb(26, 104, 126), st = 0, vg = 0.18,
	}),
	K(17.25, {
		A = rgb(82, 72, 76), O = rgb(142, 118, 114), S = rgb(255, 202, 148),
		B = 2.25, E = 0.00, D = 0.36, eD = 0.95, eS = 1.0,
		aC = rgb(242, 204, 152), aD = rgb(130, 112, 154), aN = 0.24, aO = 0.07, aG = 0.40, aH = 1.80,
		bI = 0.65, bS = 36, bT = 0.92, rI = 0.28, rS = 0.9,
		cT = rgb(255, 232, 204), cC = 0.00, cS = 0.04, cB = 0.00,
		kC = rgb(255, 210, 178), kV = 0.52, kD = 0.50,
		wC = rgb(74, 106, 118), st = 0, vg = 0.22,
	}),
	K(18.25, {
		A = rgb(76, 60, 74), O = rgb(128, 92, 104), S = rgb(255, 160, 112),
		B = 1.95, E = 0.02, D = 0.34, eD = 0.92, eS = 1.0,
		aC = rgb(240, 158, 114), aD = rgb(126, 80, 136), aN = 0.28, aO = 0.06, aG = 0.55, aH = 2.10,
		bI = 0.75, bS = 38, bT = 0.88, rI = 0.35, rS = 0.85,
		cT = rgb(255, 216, 192), cC = 0.00, cS = 0.04, cB = 0.00,
		kC = rgb(255, 152, 126), kV = 0.54, kD = 0.52,
		wC = rgb(66, 78, 108), st = 0, vg = 0.25,
	}),
	K(19.25, {
		A = rgb(54, 48, 72), O = rgb(82, 68, 102), S = rgb(232, 134, 144),
		B = 1.62, E = 0.03, D = 0.28, eD = 0.90, eS = 1.0,
		aC = rgb(186, 114, 134), aD = rgb(74, 58, 112), aN = 0.30, aO = 0.05, aG = 0.32, aH = 1.90,
		bI = 0.80, bS = 38, bT = 0.88, rI = 0.14, rS = 0.8,
		cT = rgb(244, 206, 226), cC = 0.00, cS = 0.02, cB = 0.00,
		kC = rgb(196, 116, 146), kV = 0.52, kD = 0.50,
		wC = rgb(38, 52, 92), st = 1400, vg = 0.28,
	}),
	K(20.5, {
		A = rgb(38, 44, 70), O = rgb(56, 66, 102), S = rgb(162, 174, 240),
		B = 1.48, E = 0.04, D = 0.25, eD = 0.88, eS = 1.0,
		aC = rgb(72, 84, 136), aD = rgb(36, 46, 86), aN = 0.32, aO = 0.04, aG = 0.08, aH = 1.60,
		bI = 0.80, bS = 36, bT = 0.90, rI = 0.0, rS = 0.7,
		cT = rgb(216, 226, 255), cC = 0.00, cS = 0.00, cB = 0.00,
		kC = rgb(94, 102, 152), kV = 0.50, kD = 0.46,
		wC = rgb(20, 42, 74), st = 3800, vg = 0.30,
	}),
	copyKey(NIGHT, 22),
	copyKey(NIGHT, 24),
}

local function sampleKeys(hour, out)
	local a, b = KEYS[1], KEYS[#KEYS]
	for i = 1, #KEYS - 1 do
		if hour >= KEYS[i].t and hour <= KEYS[i + 1].t then
			a, b = KEYS[i], KEYS[i + 1]
			break
		end
	end
	local span = b.t - a.t
	local f = span > 0 and ((hour - a.t) / span) or 0
	f = f * f * (3 - 2 * f)
	for k, va in pairs(a) do
		if k ~= "t" then
			local vb = b[k] or va
			if typeof(va) == "Color3" then
				out[k] = va:Lerp(vb, f)
			else
				out[k] = va + (vb - va) * f
			end
		end
	end
	return out
end

-- Blend table `cur` toward `tgt` by factor a (numbers and Color3 only).
local function blendInto(cur, tgt, a)
	for k, v in pairs(tgt) do
		local c = cur[k]
		if c == nil then
			cur[k] = v
		elseif typeof(v) == "Color3" then
			cur[k] = c:Lerp(v, a)
		elseif type(v) == "number" then
			cur[k] = c + (v - c) * a
		else
			cur[k] = v
		end
	end
end

-- #08 SHARED RUNTIME STATE -------------------------------------------------------
local State = {
	startClock = os.clock(),
	Cur = {}, -- blended time-of-day keyframe
	EyeExposure = 0,
	Indoor = 0, IndoorTarget = 0,
	Light = 0, NearLightTarget = 0,
	Glare = 0, SunBlocked = false,
	DayF = 1,
	FlashlightOn = false,
	NearLightColor = rgb(210, 225, 255),
	NearLightColorTarget = rgb(210, 225, 255),
	RTBounce = 0,
	Underwater = 0, UnderwaterTarget = 0,
	SavedPreset = nil,
	TimeTouched = false,
	OrigClock = nil,
	Suspended = false,
	FrameMs = 16.7,
}

-- Effective (derived) settings: preset caps x user multipliers x adaptive level.
local E = {}

local function currentPreset()
	return QP[CONFIG.Quality] or QP[6]
end

local function getChar()
	return LocalPlayer and LocalPlayer.Character or nil
end

local function getHumanoid()
	local ch = getChar()
	return ch and ch:FindFirstChildOfClass("Humanoid") or nil
end

local function getRoot()
	local ch = getChar()
	return ch and ch:FindFirstChild("HumanoidRootPart") or nil
end

-- Parts that belong to a character model (cached; weak so removed parts are collectable).
local CharCache = weakTable()
local function inCharacter(part)
	-- Only positive results are cached: a Humanoid can arrive after the parts do.
	if CharCache[part] then return true end
	local result = false
	local m = part:FindFirstAncestorOfClass("Model")
	while m do
		if m:FindFirstChildOfClass("Humanoid") then result = true; break end
		m = m:FindFirstAncestorOfClass("Model")
	end
	if result then CharCache[part] = true end
	return result
end

local NormCache, NormCacheCount = {}, 0
local function normName(n)
	local cached = NormCache[n]
	if cached then return cached end
	if NormCacheCount > 2048 then
		table.clear(NormCache)
		NormCacheCount = 0
	end
	cached = (n:gsub("(%l)(%u)", "%1 %2")):lower()
	NormCache[n] = cached
	NormCacheCount = NormCacheCount + 1
	return cached
end

local function hasWord(norm, word)
	return norm:find("%f[%a]" .. word .. "s?%f[%A]") ~= nil
end


-- #09 CONTROLLER REGISTRY + EFFECTIVE SETTINGS -----------------------------------
-- V26.1 APEX MAINTENANCE
--
-- Controller contract:
-- Init(), Update(dt), OnSettings(), Suspend(), Resume(), Shutdown().
--
-- Improvements:
-- Validated effective settings, safe preset resolution,
-- adaptive performance bounds, protected controller notifications,
-- protected engine hooks, single-pass config loading,
-- custom preset preservation and scan invalidation protection.

local Order = {}

local function register(ctrl)
	if type(ctrl) ~= "table" then
		error("Controller registration requires a table", 2)
	end

	ctrl.ok = false
	ctrl.errors = 0

	Order[#Order + 1] = ctrl

	return ctrl
end

local Settings = {}

-- SAFE VALUE HELPERS -------------------------------------------------------------

local function settingNumber(value, fallback, minimum, maximum)
	local n = tonumber(value)

	if not n or n ~= n or n == math.huge or n == -math.huge then
		n = fallback
	end

	return clamp(n, minimum, maximum)
end

local function settingFlag(value)
	return value == true
end

local function settingLog(level, message)
	pcall(function()
		Diag.log(level, "settings", message)
	end)
end

local function settingPreset()
	local ok, preset = pcall(currentPreset)

	if ok and type(preset) == "table" then
		return preset
	end

	local fallback = QP[6] or QP[1]

	if type(fallback) == "table" then
		return fallback
	end

	error("No valid quality preset is available")
end

local function settingConfigNumber(key, fallback, minimum, maximum)
	return settingNumber(CONFIG[key], fallback, minimum, maximum)
end

local function settingPresetNumber(q, key, fallback, minimum, maximum)
	return settingNumber(q[key], fallback, minimum, maximum)
end

-- EFFECTIVE SETTINGS -------------------------------------------------------------

function Settings.recompute()
	local q = settingPreset()

	local P = C.Perf

	local L = settingNumber(
		P and P.level,
		0,
		0,
		4
	)

	local scanMs = settingNumber(
		P and P.scanMsAvg,
		0,
		0,
		1000
	)

	local cost = 1 + clamp(scanMs / 40, 0, 1)

	E.level = L
	-- Tier extras. PerformanceController's level is the only thing that switches them off.
	E.boost = (L == 0 and type(q.boost) == "table") and q.boost or nil

	-- Scanning and analysis budgets.
	E.scanRadius = clamp(
		settingConfigNumber("ScanRadius", 300, 40, 1000)
			* settingConfigNumber("ScanDistanceMult", 1, 0.1, 5)
			* (1 - 0.15 * L),
		40,
		1000
	)

	E.scanInterval = clamp(
		settingConfigNumber("ScanInterval", 1, 0.05, 20)
			* settingConfigNumber("SceneIntervalMult", 1, 0.1, 10)
			* (1 + 0.5 * L)
			* cost,
		0.15,
		20
	)

	E.analyzeInterval = clamp(
		settingConfigNumber("AnalyzeInterval", 1, 0.05, 20)
			* settingConfigNumber("SceneIntervalMult", 1, 0.1, 10)
			* (1 + 0.4 * L),
		0.05,
		8
	)

	local biomeInterval = settingConfigNumber(
		"BiomeInterval",
		1,
		0,
		30
	)

	E.biomeInterval = biomeInterval > 0
		and clamp(
			biomeInterval
				* settingConfigNumber("SceneIntervalMult", 1, 0.1, 10)
				* (1 + 0.6 * L),
			0.3,
			30
		)
		or 0

	-- Processing budgets.
	E.maxParts = math.max(
		100,
		math.floor(
			settingPresetNumber(q, "maxParts", 500, 100, 100000)
				* (1 - 0.2 * L)
		)
	)

	E.budget = math.max(
		0.0004,
		settingPresetNumber(q, "budgetMs", 2, 0.1, 100)
			/ 1000
			* (1 - 0.15 * L)
	)

	local shadowLights = settingPresetNumber(
		q,
		"maxShadowLights",
		0,
		0,
		100
	)

	E.maxShadowLights = L >= 2 and 0
		or math.floor(E.boost and E.boost.maxShadowLights or shadowLights)

	E.splash = L >= 3 and 0 or math.floor(
		settingPresetNumber(q, "splash", 0, 0, 1000)
			* (1 - 0.3 * L)
	)

	E.rain = L >= 3 and 0 or math.floor(
		settingPresetNumber(q, "rain", 0, 0, 1000)
			* (1 - 0.3 * L)
	)

	E.animHz = math.max(
		8,
		settingPresetNumber(q, "animHz", 30, 8, 240)
			* (1 - 0.25 * L)
	)

	E.animSpeed = settingConfigNumber(
		"AnimSpeed",
		1,
		0.25,
		3
	)

	E.waterDetail = clamp(
		(E.boost and E.boost.waterDetail or settingPresetNumber(q, "waterDetail", 1, 0, 2))
			* settingConfigNumber("WaterDetail", 1, 0, 3)
			* (1 - 0.25 * L),
		0,
		1.5
	)

	E.bloomCap = settingPresetNumber(
		q,
		"bloomCap",
		1,
		0,
		5
	)

	E.postScale = clamp(
		settingPresetNumber(q, "postScale", 1, 0, 3)
			* settingConfigNumber("PostIntensity", 1, 0, 3),
		0,
		4
	)

	-- Main visual toggles.
	E.visible = settingFlag(CONFIG.VisualsEnabled)

	E.pbr = settingFlag(CONFIG.EnablePBRMaterials) and L < 3
	E.shadow = settingFlag(CONFIG.EnableShadowBoost) and L < 2

	E.water = settingFlag(CONFIG.EnableWaterEngine)
	E.waterFx = settingFlag(CONFIG.EnableWaterFx) and L < 3

	E.smoke = settingFlag(CONFIG.EnableRealisticSmoke) and L < 2

	E.dof = settingFlag(CONFIG.EnableDOF) and L < 1
	E.blur = settingFlag(CONFIG.EnableMotionBlur) and L < 2

	E.biome = settingFlag(CONFIG.EnableBiomeFog)
	E.scene = settingFlag(CONFIG.EnableSceneAdapt)

	E.rainOn = settingFlag(CONFIG.EnableRain) and L < 3
	E.wet = settingFlag(CONFIG.EnableWetSurfaces) and L < 2

	E.eye = settingFlag(CONFIG.EnableEyeAdaptation)
	E.bounce = settingFlag(CONFIG.EnableFakeRayTracing)

	E.clouds = settingFlag(CONFIG.EnableClouds)
	E.terrainWater = settingFlag(CONFIG.EnableTerrainWater)
	E.under = settingFlag(CONFIG.EnableUnderwater)
	E.wind = settingFlag(CONFIG.EnableWind)
	E.matColor = settingFlag(CONFIG.EnableMaterialColor)

	-- Ray tracing and simulated reflection budgets.
	local quality = settingNumber(
		CONFIG.Quality,
		1,
		1,
		#QP
	)

	local tier = quality == 9 and 5 or quality

	tier = math.floor(clamp(tier, 1, 10))

	-- index 9 is unused (Custom maps to 5); index 10 = Super Ultra's fallback caps.
	local rayCaps = {
		0, 0, 3, 5, 8, 12, 14, 16, 8, 16
	}

	local glintCaps = {
		0, 0, 2, 4, 6, 8, 10, 12, 6, 12
	}

	local rayCount = rayCaps[tier] or 0
	local glintCount = glintCaps[tier] or 0

	if tier == 10 and E.boost then
		glintCount = E.boost.glints
	end

	E.rtRays = E.bounce
		and math.max(
			0,
			math.floor(rayCount * (1 - 0.3 * L))
		)
		or 0

	E.glints = (
		E.bounce
		and settingFlag(CONFIG.EnableSimReflections)
		and L < 3
	)
		and glintCount
		or 0

	E.foliage = settingFlag(CONFIG.EnableFoliageLight) and L < 2
	E.scatter = settingFlag(CONFIG.EnableScattering)

	return true
end

-- CONTROLLER SETTINGS NOTIFICATIONS ---------------------------------------------

-- Snapshot of the effective settings controllers were last notified about.
-- scanInterval is left out: it follows measured scan cost, changes after most
-- scans, and only the scheduler (which reads it directly) depends on it.
Settings.notified = {}
Settings.quiet = { scanInterval = true }

function Settings.changed()
	local seen = Settings.notified
	for key, value in pairs(E) do
		if type(value) ~= "table" and not Settings.quiet[key] and seen[key] ~= value then
			return true
		end
	end
	for key in pairs(seen) do
		if E[key] == nil then return true end
	end
	return false
end

function Settings.notify()
	local notified = 0

	table.clear(Settings.notified)
	for key, value in pairs(E) do
		if type(value) ~= "table" and not Settings.quiet[key] then
			Settings.notified[key] = value
		end
	end

	for _, controller in ipairs(Order) do
		if controller.ok and type(controller.OnSettings) == "function" then
			local ok = pcall(
				safe,
				controller.name .. ".OnSettings",
				controller.OnSettings,
				controller
			)

			if ok then
				notified = notified + 1
			else
				settingLog(
					"WARNING",
					tostring(controller.name) .. " settings notification failed"
				)
			end
		end
	end

	return notified
end

-- SAFE FINALIZATION --------------------------------------------------------------

local function settingsFinalize()
	local ok, err = pcall(Settings.recompute)

	if not ok then
		settingLog(
			"ERROR",
			"effective settings recomputation failed: " .. tostring(err)
		)

		return false
	end

	if C.Light and C.Light.ok
		and type(C.Light.applyEngineHooks) == "function" then

		local hookOK = pcall(C.Light.applyEngineHooks)

		if not hookOK then
			settingLog("WARNING", "lighting engine hook update failed")
		end
	end

	Settings.notify()

	if C.Scan and type(C.Scan.invalidate) == "function" then
		local scanOK = pcall(C.Scan.invalidate)

		if not scanOK then
			settingLog("WARNING", "scan cache invalidation failed")
		end
	end

	return true
end

-- QUALITY APPLICATION ------------------------------------------------------------

local function applyQuality(idx, deferFinalize)
	local count = #QP

	if count < 1 then
		settingLog("ERROR", "quality preset list is empty")
		return false
	end

	idx = math.floor(
		settingNumber(idx, 1, 1, count)
	)

	local q = QP[idx]

	if type(q) ~= "table" then
		settingLog("ERROR", "requested quality preset is invalid")
		return false
	end

	CONFIG.Quality = idx

	-- Apply preset scanning values.
	CONFIG.ScanRadius = settingPresetNumber(
		q,
		"scanRadius",
		300,
		40,
		1000
	)

	CONFIG.ScanInterval = settingPresetNumber(
		q,
		"scanInterval",
		1,
		0.05,
		20
	)

	CONFIG.AnalyzeInterval = settingPresetNumber(
		q,
		"analyzeInterval",
		1,
		0.05,
		20
	)

	CONFIG.BiomeInterval = settingPresetNumber(
		q,
		"biomeInterval",
		1,
		0,
		30
	)

	-- Custom quality keeps its own feature toggles.
	if idx ~= 9 then
		local enabled = {}

		if type(q.on) == "table" then
			for _, key in ipairs(q.on) do
				if type(key) == "string" then
					enabled[key] = true
				end
			end
		end

		for _, key in ipairs(FLAG_KEYS) do
			CONFIG[key] = enabled[key] == true
		end

		if q.cinematic then
			CONFIG.EnableCinematicBars = true
			CONFIG.EnableVignette = true
		end
	end

	-- Validate configuration without allowing a failure to silently
	-- continue into a broken recomputation.
	local valid, validationError = pcall(Cfg.validate)

	if not valid then
		settingLog(
			"ERROR",
			"configuration validation failed: " .. tostring(validationError)
		)

		return false
	end

	if not deferFinalize then
		return settingsFinalize()
	end

	return true
end

-- CUSTOM QUALITY ----------------------------------------------------------------

local function markCustom()
	if CONFIG.Quality == 9 then
		return true
	end

	local active = QP[CONFIG.Quality] or QP[6] or QP[1]

	if type(active) ~= "table" then
		settingLog("ERROR", "cannot create Custom preset")
		return false
	end

	local ok, copy = pcall(deepCopy, active)

	if not ok or type(copy) ~= "table" then
		settingLog("ERROR", "Custom preset cloning failed")
		return false
	end

	copy.name = "Custom"

	-- Keep the existing Custom slot stable.
	QP[9] = copy
	CONFIG.Quality = 9

	return true
end

-- CONFIG LOAD / IMPORT ------------------------------------------------------------

local function applyLoaded()
	-- Preserve loaded feature toggles before preset processing.
	local keep = {}

	for _, key in ipairs(FLAG_KEYS) do
		keep[key] = CONFIG[key]
	end

	local bars = CONFIG.EnableCinematicBars
	local vignette = CONFIG.EnableVignette

	local requestedQuality = settingNumber(
		CONFIG.Quality,
		1,
		1,
		#QP
	)

	-- Defer notifications until restored values are applied.
	local applied = applyQuality(requestedQuality, true)

	if not applied then
		return false
	end

	-- Restore imported feature settings.
	for key, value in pairs(keep) do
		CONFIG[key] = value
	end

	CONFIG.EnableCinematicBars = bars
	CONFIG.EnableVignette = vignette

	local valid, validationError = pcall(Cfg.validate)

	if not valid then
		settingLog(
			"ERROR",
			"loaded configuration validation failed: "
				.. tostring(validationError)
		)

		return false
	end

	-- One recomputation and one notification pass.
	return settingsFinalize()
end

-- #10 ADAPTIVE PERFORMANCE CONTROLLER -------------------------------------------
-- Signals actually available on the client: RenderStepped delta (frame time), Stats memory
-- (when the service answers), scan cost measured with os.clock, tracked object counts.
-- No FPS value is invented: fps = 1000 / smoothed frame ms.
local Perf = register({
	name = "PerformanceController",
	level = 0, fps = 60, best = 0, frameMs = 16.7,
	badT = 0, goodT = 0, lastChange = 0,
	scanMsAvg = 0, scanParts = 0, scanJobs = 0,
	mem = nil, memBase = nil, memNext = 0, memPressure = false,
	hitches = 0, lastReason = "none", recomputeT = 0,
	hitchStreak = 0, severeT = 0, recoverScale = 1, lastRecover = -math.huge,
})
C.Perf = Perf

function Perf.Init(self) self.ok = true end

function Perf.setLevel(n, reason)
	n = math.floor(clamp(n, 0, 3))
	if n == Perf.level then return end
	local now = os.clock()
	if n > Perf.level and now - Perf.lastRecover < 30 then
		-- The last restore did not hold: wait longer before trying again.
		Perf.recoverScale = math.min(Perf.recoverScale * 2, 4)
	elseif n < Perf.level then
		Perf.lastRecover = now
	end
	Perf.level = n
	Perf.lastChange = now
	Perf.badT, Perf.goodT, Perf.severeT = 0, 0, 0
	Perf.lastReason = reason or "n/a"
	Diag.log("INFO", "adaptive", "level " .. n .. " (" .. Perf.lastReason .. ")")
	Settings.recompute()
	Settings.notify()
end

function Perf.noteScan(ms, parts)
	Perf.scanJobs = Perf.scanJobs + 1
	Perf.scanMsAvg = lerp(Perf.scanMsAvg, ms, 0.3)
	Perf.scanParts = parts
end

function Perf.Update(self, dt)
	if not isnum(dt) or dt <= 0 then return end
	if dt > 0.5 then
		self.hitches = self.hitches + 1 -- long stall (loading, app backgrounded): do not react to it
		self.hitchStreak = self.hitchStreak + 1
		if self.hitchStreak < 3 then return end
		dt = 0.5 -- several in a row is real slowness, not a one-off stall
	else
		self.hitchStreak = 0
	end
	local ms = dt * 1000
	self.frameMs = lerp(self.frameMs, ms, smooth(dt, 2.5))
	State.FrameMs = self.frameMs
	self.fps = 1000 / math.max(self.frameMs, 0.5)
	local now = os.clock()

	if StatsService and now >= self.memNext then
		self.memNext = now + 5
		local ok, mb = pcall(function() return StatsService:GetTotalMemoryUsageMb() end)
		if ok and isnum(mb) then
			self.mem = mb
			if now - State.startClock > 10 and not self.memBase then self.memBase = mb end
			if self.memBase then
				local limit = math.max(1500, self.memBase * 1.7)
				self.memPressure = mb > limit or (self.memPressure and mb > limit * 0.9)
			end
		end
	end

	if now - State.startClock < 8 then return end -- warm-up: ignore start-up load
	self.best = math.max(self.fps, self.best - dt * 0.3)

	self.recomputeT = self.recomputeT + dt
	if self.recomputeT > 2 then
		self.recomputeT = 0
		Settings.recompute() -- keeps scan-cost scaling current
	end

	if not CONFIG.AdaptiveEnabled then
		self.badT, self.goodT, self.severeT = 0, 0, 0
		self.recoverScale, self.lastRecover = 1, -math.huge
		if self.level ~= 0 then self.setLevel(0, "adaptive off") end
		return
	end

	local mode = PERF_MODES[CONFIG.AdaptiveMode] or PERF_MODES[2]
	-- Target is the mode's fps, but never above what this device demonstrably reaches (frame caps).
	local target = math.min(mode.targetFps, math.max(20, self.best * 0.85))
	if self.fps < target * 0.9 then
		self.badT = self.badT + dt; self.goodT = 0
	elseif self.fps > target * 1.1 then
		self.goodT = self.goodT + dt; self.badT = 0
	else
		self.badT = math.max(0, self.badT - dt * 0.5)
		self.goodT = math.max(0, self.goodT - dt * 0.5)
	end

	if self.fps < target * 0.6 then
		self.severeT = self.severeT + dt
	else
		self.severeT = 0
	end
	if now - self.lastChange >= 60 then self.recoverScale = 1 end

	-- Severe drop: one step after a short confirmation and a shorter cooldown.
	if self.severeT >= 1.5 and now - self.lastChange >= 3 and self.level < mode.maxLevel then
		self.setLevel(self.level + 1, string.format("severe: %.0f fps, target %.0f", self.fps, target))
		return
	end

	if now - self.lastChange < 6 then return end -- cooldown between any two changes (hysteresis)
	if self.level > mode.maxLevel then
		self.setLevel(mode.maxLevel, "mode limit")
	elseif self.memPressure and self.level < 1 then
		self.setLevel(1, "memory pressure")
	elseif self.badT >= mode.degradeSec / CONFIG.AdaptiveSensitivity and self.level < mode.maxLevel then
		self.setLevel(self.level + 1, string.format("%.0f fps below %.0f", self.fps, target))
	elseif self.goodT >= mode.recoverSec * self.recoverScale / CONFIG.AdaptiveSensitivity and self.level > 0 and not self.memPressure then
		self.setLevel(self.level - 1, "performance recovered")
	end
end

-- #11 LIGHTING CONTROLLER ---------------------------------------------------------
local LIGHTING_PROPS = { "Ambient", "OutdoorAmbient", "ColorShift_Top", "ColorShift_Bottom", "Brightness",
	"ExposureCompensation", "EnvironmentDiffuseScale", "EnvironmentSpecularScale", "ShadowSoftness",
	"FogColor", "FogStart", "FogEnd", "GlobalShadows", "LightingStyle", "PrioritizeLightingQuality" }

local WHITE = rgb(255, 255, 255)
local LightC = register({ name = "LightingController" })
C.Light = LightC
LightC.orig = {}
LightC.frame = {}
LightC.prof = {}

local function renderSettings()
	local r = nil
	pcall(function()
		if type(settings) == "function" then
			local s = settings()
			r = s and s.Rendering or nil
		end
	end)
	return r
end

function LightC.applyEngineHooks()
	if not CONFIG.EnableEngineHooks then return end
	local q = currentPreset()
	local r = renderSettings()
	if r then
		pcall(function()
			if LightC.origQL == nil then LightC.origQL = r.QualityLevel end
			r.QualityLevel = q.enum
		end)
	end
	if CONFIG.EngineTechnology and CONFIG.Quality >= 5 then
		-- Lighting.Technology is not scriptable in normal clients; this only works where sethiddenproperty exists.
		if forceSet(Lighting, "Technology", Enum.Technology.Future) then LightC.techTouched = true end
	end
	pcall(function()
		Lighting.LightingStyle = q.soft and Enum.LightingStyle.Soft or Enum.LightingStyle.Realistic
	end)
	pcall(function() Lighting.PrioritizeLightingQuality = (CONFIG.Quality >= 5) end)
	pcall(function() Lighting.GlobalShadows = q.globalShadows end)
	Wr.reset()
end

function LightC.Init(self)
	for _, p in ipairs(LIGHTING_PROPS) do
		pcall(function() self.orig[p] = Lighting[p] end)
	end
	pcall(function() self.origTech = Lighting.Technology end)
	local clock = 12
	pcall(function()
		if isnum(Lighting.ClockTime) then clock = Lighting.ClockTime % 24 end
	end)
	State.OrigClock = clock
	sampleKeys(clock, State.Cur)
	local look = LOOKS[CONFIG.Look] or LOOKS[1]
	for k, v in pairs(look) do
		if type(v) == "number" or typeof(v) == "Color3" then self.prof[k] = v end
	end
	self.openness = 0.6
	self.ok = true
	self.applyEngineHooks()
end

-- Time of day: lock / cycle / follow game clock. Marks the clock as touched so shutdown can restore it.
function LightC.stepTime(dt)
	if CONFIG.LockTime then
		pcall(function() Lighting.ClockTime = CONFIG.LockTime % 24 end)
		State.TimeTouched = true
	elseif CONFIG.CycleDay then
		pcall(function()
			local cur = isnum(Lighting.ClockTime) and Lighting.ClockTime or 12
			Lighting.ClockTime = (cur + dt * 24 / (math.max(CONFIG.CycleMinutes, 0.1) * 60)) % 24
		end)
		State.TimeTouched = true
	end
end

-- Compose one frame of lighting data from: keyframe x look profile x weather x scene x eye state.
local function composeFrame()
	local F = LightC.frame
	local P = LightC.prof
	local W = C.Weather.cur
	local S = C.Scene.cur
	for k, v in pairs(State.Cur) do F[k] = v end

	local dayF = clamp(State.DayF, 0, 1)
	local nightF = 1 - dayF
	local post = E.postScale
	local indoor = clamp(State.Indoor, 0, 1)
	local glare = clamp(State.Glare, 0, 1)
	local bounce = clamp(State.RTBounce, 0, 1)
	local uw = clamp(State.Underwater, 0, 1)
	local sc = (E.scene and CONFIG.EnableSceneAdapt) and P.sceneMul or 0
	local nv = P.nv or 0

	-- Colour grade
	local tint = mulColor(P.tint, mulColor(S.tint:Lerp(WHITE, 1 - sc), W.tint))
	if nv > 0.01 then tint = tint:Lerp(rgb(130, 255, 150), clamp(nightF * nv * 0.75, 0, 1)) end
	if uw > 0.01 then tint = tint:Lerp(rgb(120, 190, 225), uw * 0.5) end
	F.cT = mulColor(F.cT, tint)
	F.cC = F.cC + (P.con + W.con + S.con * sc) * post + TUNE.Contrast + CONFIG.CinematicContrast
	F.cS = F.cS + (P.sat + W.sat + S.sat * sc) * post + TUNE.Saturation - nightF * nv * 0.45 - uw * 0.08

	-- Bloom: keyframe value scaled down (v24 effective bloom was ~0.02, i.e. invisible) and capped per preset.
	local bloom = F.bI * 0.2 * P.bloom * TUNE.Bloom * W.bloom * lerp(1, S.bloom, sc)
	bloom = bloom * (1 + glare * 0.35) * (1 + nightF * bounce * 0.10) * (1 - nightF * 0.18) * (1 + uw * 0.3)
	if CONFIG.EnableCRTEffect then bloom = bloom + 0.12 * clamp(TUNE.CRT, 0, 1.5) * 0.4 end
	F.bI = clamp(bloom * post, 0, E.bloomCap)

	F.rI = clamp(F.rI * P.rays * TUNE.Rays * W.rays * (1 + glare * 0.65) * (1 - indoor * 0.85), 0, 1)
	local boost = E.boost
	F.aH = F.aH * P.haze * TUNE.Haze * W.haze * lerp(1, S.haze, sc) * (0.78 + 0.22 * LightC.openness)
		* (boost and boost.haze or 1)
	F.vg = F.vg * P.vig * TUNE.Vignette + W.vigAdd
	F.aN = F.aN + W.dens + S.dens * sc + (boost and boost.density or 0)
	C.Scene.applyBiomeFog(F)

	local flash = C.Weather.flash or 0
	F.E = F.E + P.exp + W.exp + State.EyeExposure + TUNE.Exposure + nightF * nv * 0.35 + flash * 0.3 - uw * 0.15

	-- Ambient / shadow depth
	local lift = 0.12 * lerp(0.14, 0.24, dayF)
	local A = F.A:Lerp(rgb(84, 96, 128), lift)
	local O = F.O:Lerp(rgb(108, 122, 156), lift)
	if W.ambAmt > 0.001 then
		local wt = scaleColor(W.ambTint, 0.35 + 0.65 * dayF)
		A = A:Lerp(wt, W.ambAmt)
		O = O:Lerp(wt, W.ambAmt)
	end
	local nl = CONFIG.NightVisibility * nightF * 0.22 -- brighter night shadows without erasing darkness
	if nl > 0.001 then
		A = A:Lerp(rgb(66, 80, 118), nl)
		O = O:Lerp(rgb(86, 102, 146), nl)
	end
	if nv > 0.01 then
		local k = clamp(nightF * nv * 0.6, 0, 1)
		A = A:Lerp(rgb(110, 150, 120), k)
		O = O:Lerp(rgb(130, 170, 140), k)
	end
	if indoor > 0.01 then -- indoors: less sky colour, a touch dimmer
		O = O:Lerp(A, indoor * 0.45)
		F.S = F.S:Lerp(A, indoor * 0.55)
	end
	if E.bounce then
		local rt = State.NearLightColor
		A = A:Lerp(rt, clamp(bounce * 0.22, 0, 0.18))
		O = O:Lerp(rt, clamp(bounce * 0.18, 0, 0.15))
		F.eS = clamp(F.eS * clamp(CONFIG.RTSpecularBoost, 0.2, 2), 0, 1)
		F.cC = F.cC + nightF * CONFIG.RTNightContrast * 0.5
		F.D = lerp(F.D, math.min(F.D, 0.24), nightF * 0.65)
	end
	if E.bounce and State.GIColor then
		-- colour bleeding from sunlit surfaces in view, plus a small crevice-occlusion term
		local gi = clamp(State.GIAmount or 0, 0, 1) * dayF * clamp(CONFIG.RTBounceStrength, 0, 1.5)
		local gain = boost and boost.giGain or 1 -- upper clamps are unchanged
		A = A:Lerp(State.GIColor, clamp(gi * 0.14 * gain, 0, 0.16))
		O = O:Lerp(State.GIColor, clamp(gi * 0.09 * gain, 0, 0.11))
		local ao = 1 - clamp(State.Occlusion or 0, 0, 1) * (boost and boost.occlusion or 0.07)
		A, O = scaleColor(A, ao), scaleColor(O, ao)
	end
	F.eS = clamp(F.eS * lerp(1, S.spec, sc), 0, 1)
	local ambMul = clamp(1 + P.amb - (CONFIG.ShadowIntensity - 1) * 0.30, 0.55, 1.35)
	F.A = scaleColor(A, ambMul)
	F.O = scaleColor(O, ambMul)

	F.B = clamp(F.B * W.bright * (1 - 0.12 * indoor), 0, 4.2)
	F.D = clamp(F.D * P.sh * (boost and boost.shadowSoft or 1), 0.12, 0.7)
	return F
end

function LightC.fogPower(F)
	local den = clamp(F.aN, 0, 0.55)
	local haze = clamp(F.aH, 0, 5)
	local hazeScale = clamp(TUNE.Haze, 0, 2.5)
	return clamp(0.20 + den * 0.55 + math.max(haze - 0.25, 0) * 0.09 * hazeScale, 0.16, 0.68)
end

local function customFogColor()
	local preset = FOG_COLOR_PRESETS[CONFIG.FogColorIndex]
	return preset and preset.color or nil
end
LightC.customFogColor = customFogColor

function LightC.apply(F)
	Wr.col(Lighting, "Ambient", F.A)
	Wr.col(Lighting, "OutdoorAmbient", F.O)
	Wr.col(Lighting, "ColorShift_Top", F.S)
	Wr.num(Lighting, "Brightness", F.B, 0.002)
	Wr.num(Lighting, "ExposureCompensation", clamp(F.E, -5, 5), 0.002)
	Wr.num(Lighting, "EnvironmentDiffuseScale", clamp(F.eD, 0, 1), 0.002)
	Wr.num(Lighting, "EnvironmentSpecularScale", clamp(F.eS, 0, 1), 0.002)
	Wr.num(Lighting, "ShadowSoftness", F.D, 0.002)

	local W = C.Weather.cur
	local fogPower = LightC.fogPower(F)
	local hazeScale = clamp(TUNE.Haze, 0, 2.5)
	local dayF = clamp(State.DayF, 0, 1)
	local nightF = 1 - dayF
	local uw = clamp(State.Underwater, 0, 1)
	local effPower = clamp(fogPower + nightF * 0.22 + (hazeScale - 1) * 0.12, 0.12, 0.82)

	local baseTint = rgb(26, 36, 62):Lerp(rgb(146, 166, 196), dayF)
	local fogCol = F.aC:Lerp(baseTint, 0.35)
	local custom = customFogColor()
	if custom then fogCol = fogCol:Lerp(scaleColor(custom, lerp(0.38, 1.0, dayF)), 0.72) end
	if uw > 0.01 then fogCol = fogCol:Lerp(scaleColor(rgb(30, 100, 130), 0.4 + 0.6 * dayF), uw * 0.85) end

	local autoStart = lerp(110, 22, effPower)
	local autoEnd = lerp(2200, 240, clamp(effPower * (0.75 + hazeScale * 0.45), 0.1, 1.0))
	local userStart = clamp(TUNE.FogStart, 0, 2000) * W.fogS
	local userEnd = clamp(TUNE.FogEnd, 30, 5000) * W.fogE
	if userEnd <= userStart + 15 then userEnd = userStart + 15 end
	local fStart = lerp(autoStart, userStart, 0.75)
	local fEnd = lerp(autoEnd, userEnd, 0.75)
	fStart = lerp(fStart, 0, uw)
	fEnd = lerp(fEnd, 90, uw)
	Wr.col(Lighting, "FogColor", fogCol)
	Wr.num(Lighting, "FogStart", fStart, 0.5)
	Wr.num(Lighting, "FogEnd", fEnd, 0.5)
end

function LightC.Update(self, dt)
	self.stepTime(dt)
	local hour = (isnum(Lighting.ClockTime) and Lighting.ClockTime or 12) % 24
	local sampled = sampleKeys(hour, LightC.sample)
	blendInto(State.Cur, sampled, smooth(dt, 5))

	-- Smooth transitions between lighting profiles
	local look = LOOKS[CONFIG.Look] or LOOKS[1]
	local a = smooth(dt, 2.5)
	for k, v in pairs(look) do
		if k ~= "name" and (type(v) == "number" or typeof(v) == "Color3") then
			local c = self.prof[k]
			if c == nil then self.prof[k] = v
			elseif typeof(v) == "Color3" then self.prof[k] = c:Lerp(v, a)
			else self.prof[k] = c + (v - c) * a end
		end
	end
	local open = C.Scene.openness or 0.6
	self.openness = lerp(self.openness, open, smooth(dt, 1.2))

	local F = composeFrame()
	-- eye-realism extras (blink / pupil bias) set by the camera controller
	F.E = clamp(F.E + (C.Camera.extraExp or 0), -5, 5)
	F.vg = clamp(F.vg + (C.Camera.extraVig or 0), 0, 0.78)
	self.apply(F)
	return F
end
LightC.sample = {}

function LightC.Suspend(self)
	for prop, value in pairs(self.orig) do
		pcall(function() Lighting[prop] = value end)
	end
	local r = renderSettings()
	if r and self.origQL ~= nil then pcall(function() r.QualityLevel = self.origQL end) end
	if self.techTouched and self.origTech ~= nil then forceSet(Lighting, "Technology", self.origTech) end
	Wr.reset()
end

function LightC.Resume(self)
	self.applyEngineHooks()
end

function LightC.Shutdown(self)
	self.Suspend(self)
	if State.TimeTouched and State.OrigClock then
		pcall(function() Lighting.ClockTime = State.OrigClock end)
	end
end


-- #12 ATMOSPHERE / SKY / CLOUDS CONTROLLER ----------------------------------------
-- V26.1: Night Color Isolation + Sun-Aware Atmospheric Scattering
-- Prevents daytime environmental tint from leaking into nighttime haze.
-- Preserves existing fog, weather, underwater, preset and cloud behavior.

local AtmosC = register({ name = "AtmosphereController" })
C.Atmos = AtmosC

function AtmosC.Init(self)
	self.atmos = Lighting:FindFirstChildOfClass("Atmosphere")
	self.atmosOwned = false

	if self.atmos then
		self.atmosOrig = {
			Color = self.atmos.Color,
			Decay = self.atmos.Decay,
			Density = self.atmos.Density,
			Offset = self.atmos.Offset,
			Glare = self.atmos.Glare,
			Haze = self.atmos.Haze,
		}
	else
		self.atmos = make("Atmosphere", {
			Name = "ON_Atmosphere",
		}, Lighting)

		self.atmosOwned = self.atmos ~= nil
	end

	self.sky = Lighting:FindFirstChildOfClass("Sky")
	self.skyOwned = false

	if self.sky then
		self.skyOrig = {
			StarCount = self.sky.StarCount,
			SunAngularSize = self.sky.SunAngularSize,
			MoonAngularSize = self.sky.MoonAngularSize,
			CelestialBodiesShown = self.sky.CelestialBodiesShown,
		}
	else
		self.sky = make("Sky", {
			Name = "ON_Sky",
		}, Lighting)

		self.skyOwned = self.sky ~= nil
	end

	if self.sky then
		pcall(function()
			self.sky.SunAngularSize = 24
			self.sky.MoonAngularSize = 16
			self.sky.CelestialBodiesShown = true
		end)
	end

	local terr = Terrain
	self.clouds = terr and terr:FindFirstChildOfClass("Clouds") or nil
	self.cloudsOwned = false

	if self.clouds then
		self.cloudsOrig = {
			Cover = self.clouds.Cover,
			Density = self.clouds.Density,
			Color = self.clouds.Color,
			Enabled = self.clouds.Enabled,
		}
	elseif terr then
		self.clouds = make("Clouds", {
			Name = "ON_Clouds",
		}, terr)

		self.cloudsOwned = self.clouds ~= nil
	end

	self.lastStars = -1
	self.scatter = 0
	self.ok = true
end

function AtmosC.Update(self, dt, F)
	local W = C.Weather.cur
	local at = self.atmos

	-- Calculate sunlight once for all atmospheric color calculations.
	local sun = Lighting:GetSunDirection()
	local sunHeight = sun.Y

	-- Sunlight fades naturally near the horizon and becomes zero below it.
	local sunVisibility = clamp((sunHeight + 0.025) / 0.225, 0, 1)

	local dayF = clamp(State.DayF, 0, 1)
	local nightF = 1 - dayF

	-- Both clock state and actual sun direction must agree for daytime tint.
	local dayTint = dayF * sunVisibility

	-- Neutral nighttime colors prevent green environmental tint from
	-- remaining visible when direct sunlight is unavailable.
	local nightColor = rgb(34, 46, 78)
	local nightDecay = rgb(18, 26, 46)

	if at then
		if not at.Parent then
			at.Parent = Lighting
		end

		local fogPower = LightC.fogPower(F)
		local hazeScale = clamp(TUNE.Haze, 0, 2.5)
		local uw = clamp(State.Underwater, 0, 1)
		local intensity = clamp(CONFIG.AtmosphereIntensity, 0, 2)

		local preset = ATMOS_PRESETS[CONFIG.AtmospherePreset]
			or ATMOS_PRESETS[1]

		-- -------------------------------------------------------------
		-- SUN SCATTERING
		-- Calculate before composing atmosphere color so the current
		-- frame does not use stale scattering from the previous frame.
		-- -------------------------------------------------------------

		local scatterTarget = 0

		if E.scatter and sunVisibility > 0.01 and dayF > 0.01 then
			local cam = Workspace.CurrentCamera

			if cam and not State.SunBlocked then
				local facing = clamp(
					cam.CFrame.LookVector:Dot(sun),
					0,
					1
				)

				local low = 1 - clamp(
					math.abs(sunHeight - 0.08) / 0.45,
					0,
					1
				)

				local indoorFactor = 1 - clamp(
					State.Indoor,
					0,
					1
				)

				scatterTarget =
					facing
					* facing
					* low
					* indoorFactor
					* dayTint
			end
		end

		-- Fade scattering faster when the sun disappears.
		local scatterSpeed = sunVisibility > 0.05 and 2 or 8

		self.scatter = lerp(
			self.scatter or 0,
			scatterTarget,
			smooth(dt, scatterSpeed)
		)

		local scatter = clamp(self.scatter, 0, 1)

		-- -------------------------------------------------------------
		-- ATMOSPHERE COLOR
		-- -------------------------------------------------------------

		-- Daytime environmental color is removed at night.
		local base = nightColor:Lerp(F.aC, dayTint)

		-- Warm scattering is only allowed while sunlight is present.
		base = base:Lerp(
			rgb(255, 196, 140),
			scatter * 0.30
		)

		-- Custom fog tint fades with sunlight instead of remaining
		-- permanently blended into the nighttime atmosphere.
		local custom = LightC.customFogColor()

		if custom then
			base = base:Lerp(
				scaleColor(custom, lerp(0.45, 1.0, dayTint)),
				0.55 * dayTint
			)
		end

		-- Underwater coloring remains independent of sunlight.
		if uw > 0.01 then
			base = base:Lerp(
				scaleColor(
					rgb(30, 100, 130),
					0.5 + 0.5 * dayF
				),
				uw * 0.8
			)
		end

		-- -------------------------------------------------------------
		-- FOG DISTANCE AND DENSITY
		-- -------------------------------------------------------------

		local fogEnd = math.max(
			clamp(TUNE.FogEnd, 30, 5000) * W.fogE,
			60
		)

		local fogStart = clamp(TUNE.FogStart, 0, 2000) * W.fogS

		local distScale = clamp(
			(1350 / fogEnd) ^ 0.55
				* (1 - (fogStart - 95) / 4000),
			0.35,
			2.4
		)

		local density =
			(0.12 + fogPower * 0.36)
			* clamp(0.55 + hazeScale * 0.65, 0.2, 2.0)
			* intensity

		density = clamp(
			density * distScale * preset.density + uw * 0.15,
			0.02,
			0.65
		)

		-- -------------------------------------------------------------
		-- PRESET COLOR BLENDING
		-- -------------------------------------------------------------

		local finalColor = base

		if preset.mix > 0 then
			-- Preset daytime colors cannot contaminate nighttime haze.
			local presetColor = nightColor:Lerp(
				preset.color,
				dayTint
			)

			finalColor = base:Lerp(
				presetColor,
				preset.mix
			)
		end

		Wr.col(at, "Color", finalColor)

		-- Decay also transitions toward a neutral nighttime color.
		local decayColor = nightDecay:Lerp(
			F.aD,
			dayTint
		)

		Wr.col(at, "Decay", decayColor)

		-- -------------------------------------------------------------
		-- ATMOSPHERE PROPERTIES
		-- -------------------------------------------------------------

		Wr.num(at, "Density", density, 0.002)

		Wr.num(
			at,
			"Offset",
			clamp(F.aO, -0.05, 0.25),
			0.002
		)

		Wr.num(
			at,
			"Glare",
			clamp(
				F.aG * clamp(0.6 + 0.4 * intensity, 0, 1.2)
					+ scatter * 0.22,
				0,
				0.45
			),
			0.002
		)

		Wr.num(
			at,
			"Haze",
			clamp(
				(0.7 + fogPower * 3.0)
					* clamp(0.60 + hazeScale * 0.60, 0.2, 2.4)
					* clamp(0.5 + 0.5 * intensity, 0.2, 1.4)
					* preset.haze
					+ scatter * 0.5,
				0.2,
				3.6
			),
			0.01
		)
	end

	-- -------------------------------------------------------------
	-- SKY
	-- -------------------------------------------------------------

	local sky = self.sky

	if sky then
		if not sky.Parent then
			sky.Parent = Lighting
		end

		local st = math.floor(clamp(F.st, 0, 5000))

		if st ~= self.lastStars then
			self.lastStars = st
			sky.StarCount = st
		end
	end

	-- -------------------------------------------------------------
	-- CLOUDS
	-- -------------------------------------------------------------

	local cl = self.clouds

	if cl then
		if not E.clouds then
			if cl.Enabled then
				cl.Enabled = false
			end
		else
			if not cl.Enabled then
				cl.Enabled = true
			end

			local drift = math.sin(os.clock() * 0.045) * 0.05

			Wr.num(
				cl,
				"Cover",
				clamp(
					(F.kV + drift + W.cloud) * TUNE.Clouds,
					0,
					1
				),
				0.003
			)

			Wr.num(
				cl,
				"Density",
				clamp(F.kD + W.cloudDen, 0, 1),
				0.003
			)

			local dark = clamp(
				(W.bright < 1)
					and (1 - W.bright) * 1.1
					or 0,
				0,
				0.5
			)

			Wr.col(
				cl,
				"Color",
				scaleColor(F.kC, 1 - dark)
			)
		end
	end
end

function AtmosC.OnSettings(self)
	if not E.clouds and self.clouds then
		pcall(function()
			self.clouds.Enabled = false
		end)
	end
end

function AtmosC.Suspend(self)
	if self.atmos then
		if self.atmosOwned then
			self.atmos.Parent = nil
		elseif self.atmosOrig then
			pcall(function()
				for k, v in pairs(self.atmosOrig) do
					self.atmos[k] = v
				end
			end)
		end
	end

	if self.sky then
		if self.skyOwned then
			self.sky.Parent = nil
		elseif self.skyOrig then
			pcall(function()
				for k, v in pairs(self.skyOrig) do
					self.sky[k] = v
				end
			end)
		end
	end

	if self.clouds then
		pcall(function()
			if self.cloudsOrig then
				self.clouds.Cover = self.cloudsOrig.Cover
				self.clouds.Density = self.cloudsOrig.Density
				self.clouds.Color = self.cloudsOrig.Color
				self.clouds.Enabled = self.cloudsOrig.Enabled
			else
				self.clouds.Enabled = false
			end
		end)
	end

	self.lastStars = -1
	self.scatter = 0
end

function AtmosC.Resume(self)
	if self.atmos and self.atmosOwned then
		self.atmos.Parent = Lighting
	end

	if self.sky then
		if self.skyOwned then
			self.sky.Parent = Lighting
		end

		pcall(function()
			self.sky.SunAngularSize = 24
			self.sky.MoonAngularSize = 16
			self.sky.CelestialBodiesShown = true
		end)
	end

	Wr.reset()
end

function AtmosC.Shutdown(self)
	self.Suspend(self)

	if self.cloudsOwned then
		Res.destroy(self.clouds)
	end

	if self.atmosOwned then
		Res.destroy(self.atmos)
	end

	if self.skyOwned then
		Res.destroy(self.sky)
	end
end



-- #13 POST-PROCESSING CONTROLLER ---------------------------------------------------
-- ON SHADER V26.1 APEX
-- POST FX SUITE 2.0
--
-- Features:
-- Adaptive color grading, controlled bloom, sun rays,
-- smoothed depth of field, camera-motion blur approximation,
-- camera replacement detection, safe property updates,
-- independent effect recovery and lifecycle protection.
--
-- NOTE:
-- Motion blur is a camera-speed approximation.
-- Roblox does not expose a per-pixel motion-vector buffer.

local PostC = register({ name = "PostProcessingController" })
C.Post = PostC

PostC.fxCache = setmetatable({}, { __mode = "k" })
PostC.camera = nil
PostC.cameraCF = nil

PostC.dofMix = 0
PostC.blurMix = 0
PostC.focus = 80
PostC.blurSize = 0

PostC.angularVelocity = 0
PostC.linearVelocity = 0

PostC.lastLook = Vector3.new(0, 0, -1)
PostC.lastPos = nil

PostC.focusTarget = 80
PostC.focusStable = 80
PostC.focusTimer = 0

PostC.initialized = false
PostC.suspended = false

function PostC.setProperty(object, property, value)
	object[property] = value
end

local function postNumber(value, fallback, minimum, maximum)
	local n = tonumber(value)

	if not n or n ~= n or n == math.huge or n == -math.huge then
		n = fallback
	end

	return clamp(n, minimum, maximum)
end

local function postWrite(self, object, property, value, epsilon)
	if not object or value == nil then
		return false
	end

	local cache = self.fxCache[object]

	if not cache then
		cache = {}
		self.fxCache[object] = cache
	end

	local previous = cache[property]

	if previous ~= nil then
		if type(value) == "number" and type(previous) == "number" then
			if math.abs(value - previous) <= (epsilon or 0.001) then
				return true
			end
		elseif typeof(value) == "Color3" and typeof(previous) == "Color3" then
			if math.abs(value.R - previous.R) + math.abs(value.G - previous.G)
				+ math.abs(value.B - previous.B) <= (epsilon or 0.001) then
				return true
			end
		elseif value == previous then
			return true
		end
	end

	-- pcall on a shared function: no closure is allocated per write.
	local ok = pcall(PostC.setProperty, object, property, value)

	if ok then
		cache[property] = value
	end

	return ok
end

local function postEnabled(self, object, enabled)
	if not object then
		return
	end

	postWrite(self, object, "Enabled", enabled == true)
end

local function postCreate(className, properties)
	local ok, object = pcall(function()
		return make(className, properties, Lighting)
	end)

	if ok then
		return object
	end

	return nil
end

PostC.EFFECTS = {
	{ key = "cc", class = "ColorCorrectionEffect", props = function()
		return { Name = "ON_ColorGrade", TintColor = WHITE, Brightness = 0, Contrast = 0, Saturation = 0, Enabled = true }
	end },
	{ key = "bloom", class = "BloomEffect", props = function()
		return { Name = "ON_Bloom", Intensity = 0, Size = 24, Threshold = 1, Enabled = true }
	end },
	{ key = "rays", class = "SunRaysEffect", props = function()
		return { Name = "ON_SunRays", Intensity = 0, Spread = 0.5, Enabled = true }
	end },
	{ key = "dof", class = "DepthOfFieldEffect", props = function()
		return { Name = "ON_DOF", FarIntensity = 0, NearIntensity = 0, FocusDistance = 80, InFocusRadius = 120, Enabled = false }
	end },
	{ key = "blur", class = "BlurEffect", props = function()
		return { Name = "ON_MotionBlur", Size = 0, Enabled = false }
	end },
}
PostC.MAX_REBUILDS = 3

function PostC.Init(self)
	self.fxCache = setmetatable({}, { __mode = "k" })
	self.rebuilds = {}
	self.checkAcc = 0
	self.softFailures = 0
	self.lastSoftError = nil
	self.degraded = nil

	for _, spec in ipairs(self.EFFECTS) do
		self[spec.key] = postCreate(spec.class, spec.props())
	end

	self.dofMix = 0
	self.blurMix = 0

	self.focus = 80
	self.focusTarget = 80
	self.focusStable = 80
	self.focusTimer = 0

	self.blurSize = 0
	self.angularVelocity = 0
	self.linearVelocity = 0

	self.lastLook = Vector3.new(0, 0, -1)
	self.lastPos = nil

	self.camera = Workspace.CurrentCamera
	self.cameraCF = nil

	self.suspended = false
	self.initialized = true

	self.ok = true

	-- Start-up marks every controller ok after Init, so partial failure is
	-- published separately for AdvancedController. Each updater nil-checks.
	for _, spec in ipairs(self.EFFECTS) do
		if not self[spec.key] then
			self.degraded = "effect unavailable: " .. spec.class
			Diag.log("WARNING", "post", self.degraded)
		end
	end
end

-- Rebuilds an effect that something else removed from Lighting (bounded).
function PostC.verifyEffects(self)
	for _, spec in ipairs(self.EFFECTS) do
		local fx = self[spec.key]

		if fx and fx.Parent == nil then
			local count = self.rebuilds[spec.key] or 0
			Res.destroy(fx)
			self.fxCache[fx] = nil

			if count < self.MAX_REBUILDS then
				self.rebuilds[spec.key] = count + 1
				self[spec.key] = postCreate(spec.class, spec.props())
			else
				self[spec.key] = nil
				self.degraded = "effect repeatedly removed: " .. spec.class
			end
		end
	end
end

function PostC.footprint(self)
	local n = 0
	for _, spec in ipairs(self.EFFECTS) do
		if self[spec.key] then n = n + 1 end
	end
	return n
end

-- CAMERA TRACKING ---------------------------------------------------------------

function PostC.refreshCamera(self, cam)
	if self.camera == cam then
		return false
	end

	self.camera = cam
	self.cameraCF = nil

	self.lastPos = nil
	self.lastLook = cam and cam.CFrame.LookVector
		or Vector3.new(0, 0, -1)

	self.angularVelocity = 0
	self.linearVelocity = 0

	-- Prevent camera replacement from creating artificial blur.
	self.blurSize = 0
	self.focusTimer = 0

	return true
end

-- COLOR GRADING -----------------------------------------------------------------

function PostC.updateColor(self, F, dt)
	local cc = self.cc

	if not cc then
		return
	end

	postEnabled(self, cc, true)

	local tint = typeof(F.cT) == "Color3" and F.cT or WHITE

	local contrast = postNumber(F.cC, 0, -1, 1)
	local saturation = postNumber(F.cS, 0, -1, 1)
	local brightness = postNumber(F.cB, 0, -1, 1)

	postWrite(self, cc, "TintColor", tint, 0.002)
	postWrite(self, cc, "Contrast", contrast, 0.002)
	postWrite(self, cc, "Saturation", saturation, 0.002)
	postWrite(self, cc, "Brightness", brightness, 0.002)
end

-- BLOOM -------------------------------------------------------------------------

function PostC.updateBloom(self, F)
	local bloom = self.bloom

	if not bloom then
		return
	end

	postEnabled(self, bloom, true)

	local intensity = postNumber(F.bI, 0, 0, 3)
	local size = postNumber(F.bS, 24, 0, 56)
	local threshold = postNumber(F.bT, 1, 0, 5)

	postWrite(self, bloom, "Intensity", intensity, 0.002)
	postWrite(self, bloom, "Size", size, 0.2)
	postWrite(self, bloom, "Threshold", threshold, 0.002)
end

-- SUN RAYS ----------------------------------------------------------------------

function PostC.updateRays(self, F)
	local rays = self.rays

	if not rays then
		return
	end

	postEnabled(self, rays, true)

	local intensity = postNumber(F.rI, 0, 0, 1)
	local spread = postNumber(F.rS, 0.5, 0, 1)

	postWrite(self, rays, "Intensity", intensity, 0.002)
	postWrite(self, rays, "Spread", spread, 0.005)
end

-- DEPTH OF FIELD ----------------------------------------------------------------

function PostC.updateDOF(self, dt)
	local dof = self.dof

	if not dof then
		return
	end

	local targetMix = E.dof and 1 or 0

	self.dofMix = lerp(
		self.dofMix,
		targetMix,
		smooth(dt, 3.5)
	)

	if self.dofMix < 0.005 then
		postEnabled(self, dof, false)
		return
	end

	postEnabled(self, dof, true)

	local scene = C.Scene
	local sceneDistance = scene and scene.lookDist

	sceneDistance = postNumber(sceneDistance, 80, 10, 400)

	-- Ignore tiny focus fluctuations.
	if math.abs(sceneDistance - self.focusTarget) > 3 then
		self.focusTarget = sceneDistance
		self.focusTimer = 0
	else
		self.focusTimer = self.focusTimer + dt
	end

	-- Smooth the target before applying it.
	self.focusStable = lerp(
		self.focusStable,
		self.focusTarget,
		smooth(dt, 3)
	)

	self.focus = lerp(
		self.focus,
		self.focusStable,
		smooth(dt, 4)
	)

	self.focus = postNumber(self.focus, 80, 10, 400)

	local radius = clamp(
		self.focus * 0.9 + 45,
		60,
		320
	)

	local scale = postNumber(E.postScale, 1, 0, 2)

	local farIntensity = postNumber(
		CONFIG.DOFFar,
		0,
		0,
		1
	) * postNumber(TUNE.DOF, 1, 0, 3)
		* self.dofMix * scale

	local nearIntensity = postNumber(
		CONFIG.DOFNear,
		0,
		0,
		1
	) * postNumber(TUNE.DOF, 1, 0, 3)
		* self.dofMix * scale

	postWrite(self, dof, "FocusDistance", self.focus, 0.2)
	postWrite(self, dof, "InFocusRadius", radius, 0.5)

	postWrite(
		self,
		dof,
		"FarIntensity",
		clamp(farIntensity, 0, 1),
		0.002
	)

	postWrite(
		self,
		dof,
		"NearIntensity",
		clamp(nearIntensity, 0, 1),
		0.002
	)
end

-- CAMERA MOTION ANALYSIS ---------------------------------------------------------

function PostC.sampleCameraMotion(self, cam, dt)
	local cf = cam.CFrame
	local look = cf.LookVector
	local position = cf.Position
	local step = math.max(dt, 1 / 240)

	if not self.lastPos then
		self.lastPos = position
		self.lastLook = look
		self.cameraCF = cf

		return 0, 0
	end

	local angular = math.acos(clamp(look:Dot(self.lastLook), -1, 1)) / step
	local linear = (position - self.lastPos).Magnitude / step

	-- Ignore teleportation and extreme camera jumps.
	if linear > 500 then
		linear = 0
	end

	if angular > 30 then
		angular = 0
	end

	self.lastLook = look
	self.lastPos = position
	self.cameraCF = cf

	-- Filter sudden movement changes.
	local response = smooth(dt, 9)

	self.angularVelocity = lerp(
		self.angularVelocity,
		angular,
		response
	)

	self.linearVelocity = lerp(
		self.linearVelocity,
		linear,
		response
	)

	return self.angularVelocity, self.linearVelocity
end

-- MOTION BLUR -------------------------------------------------------------------

function PostC.updateMotionBlur(self, cam, dt)
	local blur = self.blur

	if not blur then
		return
	end

	local targetMix = E.blur and 1 or 0

	self.blurMix = lerp(
		self.blurMix,
		targetMix,
		smooth(dt, 3)
	)

	if self.blurMix < 0.005 then
		-- Forget the old sample so re-enabling does not read a huge jump.
		self.lastPos = nil

		self.blurSize = lerp(
			self.blurSize,
			0,
			smooth(dt, 12)
		)

		if self.blurSize < 0.05 then
			self.blurSize = 0
			postEnabled(self, blur, false)
		else
			postEnabled(self, blur, true)
			postWrite(self, blur, "Size", self.blurSize, 0.05)
		end

		return
	end

	postEnabled(self, blur, true)

	local angular, linear = self.sampleCameraMotion(self, cam, dt)

	local angularContribution = math.max(angular - 1.4, 0) * 1.5
	local linearContribution = math.max(linear - 70, 0) * 0.04

	local sensitivity = postNumber(
		CONFIG.MotionBlurSens,
		1,
		0,
		5
	)

	local tune = postNumber(TUNE.MotionBlur, 1, 0, 3)

	local maximum = postNumber(
		CONFIG.MotionBlurMax,
		8,
		0,
		24
	)

	local target = (
		angularContribution + linearContribution
	) * sensitivity * tune * self.blurMix

	target = clamp(target, 0, maximum)

	-- Smooth both acceleration and deceleration.
	local response = target > self.blurSize and 14 or 8

	self.blurSize = lerp(
		self.blurSize,
		target,
		smooth(dt, response)
	)

	self.blurSize = postNumber(self.blurSize, 0, 0, 24)

	postWrite(self, blur, "Size", self.blurSize, 0.05)
end

-- MAIN UPDATE -------------------------------------------------------------------

-- Each effect keeps its own error boundary. Failures are counted so the
-- supervisor can see them even though this Update still returns normally.
function PostC.runEffect(self, name, method, a, b)
	local ok, err = pcall(method, self, a, b)

	if not ok then
		self.softFailures = (self.softFailures or 0) + 1
		self.lastSoftError = name .. ": " .. tostring(err)

		Diag.log("WARNING", "post", name .. " update failed: " .. tostring(err))
	end
end

function PostC.Update(self, dt, F)
	if not self.initialized or self.suspended then
		return
	end

	dt = postNumber(dt, 0, 0, 0.5)

	if type(F) ~= "table" then
		return
	end

	self.checkAcc = (self.checkAcc or 0) + dt
	if self.checkAcc >= 2 then
		self.checkAcc = 0
		self:verifyEffects()
	end

	self:runEffect("Color grading", self.updateColor, F, dt)
	self:runEffect("Bloom", self.updateBloom, F)
	self:runEffect("Sun rays", self.updateRays, F)

	local cam = Workspace.CurrentCamera

	if not cam then
		self.blurSize = 0
		self.lastPos = nil
		self.angularVelocity = 0
		self.linearVelocity = 0

		postEnabled(self, self.dof, false)
		postEnabled(self, self.blur, false)

		return
	end

	self.refreshCamera(self, cam)

	self:runEffect("Depth of field", self.updateDOF, dt)
	self:runEffect("Motion blur", self.updateMotionBlur, cam, dt)
end

-- SUSPEND / RESUME ---------------------------------------------------------------

function PostC.Suspend(self)
	self.suspended = true

	for _, fx in ipairs({
		self.cc,
		self.bloom,
		self.rays,
		self.dof,
		self.blur
	}) do
		if fx then
			pcall(function()
				fx.Enabled = false
			end)
		end
	end

	self.dofMix = 0
	self.blurMix = 0
	self.blurSize = 0

	self.angularVelocity = 0
	self.linearVelocity = 0

	self.lastPos = nil
	self.cameraCF = nil

	-- Clear only this controller's property cache.
	self.fxCache = setmetatable({}, { __mode = "k" })
end

function PostC.Resume(self)
	self.suspended = false

	self.lastPos = nil
	self.cameraCF = nil

	self.angularVelocity = 0
	self.linearVelocity = 0

	self.focusTimer = 0

	-- Force our own effects to reapply their settings.
	self.fxCache = setmetatable({}, { __mode = "k" })
end

-- CLEANUP -----------------------------------------------------------------------

function PostC.Shutdown(self)
	self.Suspend(self)

	for _, fx in ipairs({
		self.cc,
		self.bloom,
		self.rays,
		self.dof,
		self.blur
	}) do
		pcall(function()
			Res.destroy(fx)
		end)
	end

	self.cc = nil
	self.bloom = nil
	self.rays = nil
	self.dof = nil
	self.blur = nil

	self.camera = nil
	self.cameraCF = nil

	self.initialized = false
end

-- #14 SCREEN OVERLAY (vignette, CRT, letterbox, rain, flash) -------------------------
local Overlay = register({ name = "OverlayController" })
C.Overlay = Overlay

function Overlay.Init(self)
	self.degraded = nil
	local g = make("ScreenGui", { Name = "ON_Overlay_v26", ResetOnSpawn = false, IgnoreGuiInset = true,
		DisplayOrder = 50, ZIndexBehavior = Enum.ZIndexBehavior.Sibling })
	if not g then self.degraded = "ScreenGui could not be created"; Diag.log("WARNING", "overlay", self.degraded); return end
	if not tryParent(g) then
		Res.destroy(g)
		self.degraded = "no GUI parent available"
		Diag.log("WARNING", "overlay", "no GUI parent available (gethui/PlayerGui/CoreGui all failed)")
		return
	end
	self.gui = g
	self.grads, self.frames, self.bars, self.lines, self.drops = {}, {}, {}, {}, {}
	self.lastVig, self.lastCRT = -1, -1
	self.rainShown = 0
	self.rainAcc = 0
	-- Last values written, so unchanged properties are not rewritten each frame.
	self.vigOn, self.lastBar, self.crtOn, self.crtX, self.lastTint, self.lastFlash = nil, -1, nil, nil, -1, -1

	local function edge(size, pos, rot)
		local f = make("Frame", { Size = size, Position = pos, BackgroundColor3 = Color3.new(0, 0, 0),
			BorderSizePixel = 0, Active = false }, g)
		if f then
			self.grads[#self.grads + 1] = make("UIGradient", { Rotation = rot }, f)
			self.frames[#self.frames + 1] = f
		end
	end
	edge(UDim2.new(1, 0, 0.28, 0), UDim2.new(0, 0, 0, 0), 90)
	edge(UDim2.new(1, 0, 0.28, 0), UDim2.new(0, 0, 0.72, 0), 270)
	edge(UDim2.new(0.20, 0, 1, 0), UDim2.new(0, 0, 0, 0), 0)
	edge(UDim2.new(0.20, 0, 1, 0), UDim2.new(0.80, 0, 0, 0), 180)

	self.crt = make("Frame", { Name = "CRT", Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1,
		BorderSizePixel = 0, Active = false, Visible = false, ClipsDescendants = true }, g)
	if self.crt then
		self.crtTint = make("Frame", { Size = UDim2.fromScale(1, 1), BackgroundColor3 = rgb(195, 225, 255),
			BackgroundTransparency = 0.94, BorderSizePixel = 0, Active = false }, self.crt)
		for i = 0, 35 do
			local line = make("Frame", { Size = UDim2.new(1, 0, 0, 1), Position = UDim2.new(0, 0, i / 36, 0),
				BackgroundColor3 = Color3.new(0, 0, 0), BackgroundTransparency = 0.72, BorderSizePixel = 0,
				Active = false }, self.crt)
			if line then self.lines[#self.lines + 1] = line end
		end
	end

	-- Rain streak pool (UI frames, no 3D particles): count is capped by the quality preset.
	self.rainLayer = make("Frame", { Name = "Rain", Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1,
		BorderSizePixel = 0, Active = false, ClipsDescendants = true }, g)
	if self.rainLayer then
		for i = 1, 48 do
			local d = make("Frame", { Size = UDim2.fromOffset(1, 18), BackgroundColor3 = rgb(205, 222, 240),
				BackgroundTransparency = 0.62, BorderSizePixel = 0, Active = false, Visible = false,
				Rotation = 10 }, self.rainLayer)
			if d then
				self.drops[#self.drops + 1] = { f = d, shown = false, x = math.random(), y = math.random(), v = 0.9 + math.random() * 0.8,
					len = 14 + math.random() * 16 }
				d.Size = UDim2.fromOffset(1, self.drops[#self.drops].len) -- constant per drop
			end
		end
	end

	self.flash = make("Frame", { Size = UDim2.fromScale(1, 1), BackgroundColor3 = rgb(225, 235, 255),
		BackgroundTransparency = 1, BorderSizePixel = 0, Active = false }, g)

	-- Letterbox bars. Height is driven by a value in 0..1 that eases toward the target (no instance churn).
	for _, y in ipairs({ 0, 1 }) do
		local b = make("Frame", { Size = UDim2.new(1, 0, 0, 0), Position = UDim2.new(0, 0, y, 0),
			AnchorPoint = Vector2.new(0, y), BackgroundColor3 = Color3.new(0, 0, 0), BorderSizePixel = 0,
			Active = false, Visible = false }, g)
		if b then self.bars[#self.bars + 1] = b end
	end
	self.barVal = 0
	self.ok = true
end

function Overlay.Update(self, dt, vgStrength)
	if not self.gui then return end

	local vigOn = CONFIG.EnableVignette == true
	if vigOn ~= self.vigOn then
		self.vigOn = vigOn
		for _, f in ipairs(self.frames) do f.Visible = vigOn end
	end

	-- letterbox easing; bars are only written while the value is moving
	local barTarget = CONFIG.EnableCinematicBars and 1 or 0
	if self.barVal ~= barTarget then
		self.barVal = lerp(self.barVal, barTarget, smooth(dt, 6))
		if math.abs(self.barVal - barTarget) < 0.002 then self.barVal = barTarget end
	end
	if self.barVal ~= self.lastBar then
		self.lastBar = self.barVal
		local vis = self.barVal > 0.004
		for _, b in ipairs(self.bars) do
			if b.Visible ~= vis then b.Visible = vis end
			if vis then b.Size = UDim2.new(1, 0, 0.1 * self.barVal, 0) end
		end
	end

	local crtOn = CONFIG.EnableCRTEffect == true
	if self.crt and crtOn ~= self.crtOn then
		self.crtOn = crtOn
		self.crt.Visible = crtOn
	end
	local crtAmt = clamp(TUNE.CRT, 0, 1.5)
	if crtOn and self.crt then
		local now = os.clock()
		local flicker = math.sin(now * 37) * 0.03 * crtAmt + math.cos(now * 11) * 0.02 * crtAmt
		local x = math.floor(math.sin(now * 23) * 1.4 * crtAmt)
		if x ~= self.crtX then
			self.crtX = x
			self.crt.Position = UDim2.fromOffset(x, 0)
		end
		if self.crtTint then
			local tint = clamp(0.97 - crtAmt * 0.045 + flicker, 0.84, 0.99)
			if math.abs(tint - self.lastTint) > 0.004 then
				self.lastTint = tint
				self.crtTint.BackgroundTransparency = tint
			end
		end
		local lt = clamp(0.92 - crtAmt * 0.28 + flicker * 0.5, 0.5, 0.96)
		if math.abs(lt - self.lastCRT) > 0.008 then
			self.lastCRT = lt
			for _, line in ipairs(self.lines) do line.BackgroundTransparency = lt end
		end
	end

	if vigOn then
		-- The main loop passes the whole frame table when F.vg is missing.
		local base = type(vgStrength) == "number" and vgStrength or 0
		local s = clamp(base + (crtOn and crtAmt * 0.14 or 0), 0, 0.78)
		if math.abs(s - self.lastVig) > 0.004 then
			self.lastVig = s
			local seq = NumberSequence.new({ NumberSequenceKeypoint.new(0, 1 - s),
				NumberSequenceKeypoint.new(0.45, 1 - s * 0.25), NumberSequenceKeypoint.new(1, 1) })
			for _, grad in ipairs(self.grads) do if grad then grad.Transparency = seq end end
		end
	end

	local weather = C.Weather

	-- storm flash fade
	if self.flash then
		local value = clamp(1 - ((weather and weather.flash) or 0) * 0.35, 0.6, 1)
		if value ~= self.lastFlash then
			self.lastFlash = value
			self.flash.BackgroundTransparency = value
		end
	end

	-- rain streaks (rate-limited to the preset animation rate)
	local want = 0
	local current = weather and weather.cur
	if current and E.rainOn and E.visible and (State.IndoorTarget or 0) < 0.6 then
		want = math.floor(clamp(E.rain * clamp(current.rain, 0, 1.4), 0, #self.drops) + 0.5)
	end
	if want == 0 and self.rainShown == 0 then
		self.rainAcc = 0 -- idle time must not turn into one giant first step
		return
	end
	self.rainAcc = math.min(self.rainAcc + dt, 0.25)
	if self.rainAcc < 1 / math.max(E.animHz, 8) then return end
	local step = self.rainAcc * E.animSpeed
	self.rainAcc = 0
	for i = 1, math.max(want, self.rainShown) do
		local d = self.drops[i]
		local show = i <= want
		if show then
			d.y = d.y + d.v * step * 1.4
			d.x = d.x - d.v * step * 0.12
			if d.y > 1.05 then d.y = -0.05; d.x = math.random() end
			if d.x < -0.05 then d.x = 1.05 end
			d.f.Position = UDim2.new(d.x, 0, d.y, 0)
		end
		if d.shown ~= show then d.shown = show; d.f.Visible = show end
	end
	self.rainShown = want
end

function Overlay.footprint(self)
	return self.gui and (#self.frames + #self.lines + #self.drops + #self.bars) or 0
end

function Overlay.Suspend(self)
	if self.gui then pcall(function() self.gui.Enabled = false end) end
end
function Overlay.Resume(self)
	if self.gui then pcall(function() self.gui.Enabled = true end) end
end
function Overlay.Shutdown(self)
	Res.destroy(self.gui)
	self.gui = nil
end
-- P3_WRAP
Boot.try("controllers #15-#22 definition", function()


-- #15 SHADOW CONTROLLER ----------------------------------------------------------
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- v26.1: Nearby shadow management with bounded light enhancement.
-- Original brightness is restored only when this controller changed it.

local M = Enum.Material
local ShadowC = register({ name = "ShadowController" })
C.Shadow = ShadowC

ShadowC.origParts = weakTable()
ShadowC.origLights = weakTable()
ShadowC.seen = weakTable()
ShadowC.nLights = 0

function ShadowC.Init(self)
	self.maxB = CONFIG.MaxLightBrightness or 0
	self.ok = true
end

-- Undo only what this controller changed, and only if the game has not
-- changed the property again since.
local function restoreShadow(light, o)
	if o.didShadow then
		if light.Shadows == true then light.Shadows = o.Shadows end
		o.didShadow = false
	end
end

local function restoreClamp(light, o)
	if o.didClamp then
		if math.abs(light.Brightness - o.applied) < 0.001 then light.Brightness = o.Brightness end
		o.didClamp = false
	end
end

local function restoreLight(light, o)
	restoreShadow(light, o)
	restoreClamp(light, o)
end

local function lightPosition(light)
	local parent = light.Parent
	if not parent then return nil end
	if parent:IsA("Attachment") then return parent.WorldPosition end
	if parent:IsA("BasePart") then return parent.Position end
	return nil
end

-- Returns true when the record can be forgotten.
local function auditLight(self, light, o, camPos, limit)
	local pos = lightPosition(light)

	if not pos then
		restoreLight(light, o)
		return true
	end

	if o.didShadow and light.Shadows then
		local far = camPos and (camPos - pos).Magnitude > limit

		if far or self.nLights >= E.maxShadowLights then
			restoreShadow(light, o) -- the brightness clamp stays: no flicker
		else
			self.nLights = self.nLights + 1
		end
	end

	return not (o.didShadow or o.didClamp)
end

-- Releases boosted lights that are outside the active camera budget.
function ShadowC.recount()
	local self = ShadowC
	local cam = Workspace.CurrentCamera
	local camPos = cam and cam.CFrame.Position
	local limit = E.scanRadius * 0.7
	local maxB = CONFIG.MaxLightBrightness or 0

	if maxB ~= self.maxB then
		-- Setting changed: drop old clamps; the next scan applies the new one.
		self.maxB = maxB
		for light, o in pairs(self.origLights) do pcall(restoreClamp, light, o) end
	end

	self.nLights = 0

	for light, o in pairs(self.origLights) do
		local success, released = pcall(auditLight, self, light, o, camPos, limit)

		if not success or released then
			self.origLights[light] = nil
		end
	end
end

local function isShadowEligible(part)
	return part.Parent ~= nil
		and part.Transparency < 0.9
		and not part.CastShadow
		and part.Size.Magnitude > 2
end

local function enableShadow(self, part)
	self.origParts[part] = part.CastShadow
	part.CastShadow = true
end

function ShadowC.processPart(part)
	local self = ShadowC

	if not part or self.seen[part] then return end

	local success, eligible = pcall(isShadowEligible, part)

	if not success then return end

	if not eligible or pcall(enableShadow, self, part) then
		self.seen[part] = true
	end
end

local function applyBoost(self, light)
	local o = self.origLights[light]
	if not light.Parent then return end

	local maxB = CONFIG.MaxLightBrightness or 0
	local shadows, brightness = light.Shadows, light.Brightness
	-- A property we still own is not written again: if the game changed it
	-- since, the game's choice stands.
	local wantShadow = not shadows and not (o and o.didShadow)
		and self.nLights < E.maxShadowLights
	local wantClamp = maxB > 0 and brightness > maxB and not (o and o.didClamp)

	if not wantShadow and not wantClamp then return end

	-- Record before writing so a partial failure can still be undone.
	if not o then
		o = { Shadows = shadows, Brightness = brightness, didShadow = false, didClamp = false }
		self.origLights[light] = o
	end

	if wantShadow then
		o.Shadows, o.didShadow = shadows, true
		light.Shadows = true
		self.nLights = self.nLights + 1
	end

	if wantClamp then
		o.Brightness, o.didClamp, o.applied = brightness, true, maxB
		light.Brightness = maxB
		o.applied = light.Brightness
	end
end

function ShadowC.boostLight(light)
	if not light then return end
	pcall(applyBoost, ShadowC, light)
end

local function enableRestore(part, value)
	part.CastShadow = value
end

function ShadowC.revert(self)
	self = self or ShadowC

	for part, original in pairs(self.origParts) do
		pcall(enableRestore, part, original)
	end

	for light, o in pairs(self.origLights) do
		pcall(restoreLight, light, o)
	end

	self.origParts = weakTable()
	self.origLights = weakTable()
	self.seen = weakTable()
	self.nLights = 0
end

function ShadowC.OnSettings(self)
	if not E.shadow and (next(self.seen) ~= nil or next(self.origParts) ~= nil
		or next(self.origLights) ~= nil) then
		self.revert(self)
	end
end

function ShadowC.footprint(self)
	return countKeys(self.origParts) + countKeys(self.origLights)
end

ShadowC.Suspend = ShadowC.revert
ShadowC.Shutdown = ShadowC.revert


-- #16 MATERIAL CONTROLLER ---------------------------------------------------------
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Material enhancement, original-property preservation and sliced wetness updates.

local MatC = register({ name = "MaterialController" })
C.Mat = MatC

MatC.orig = weakTable()
MatC.seen = weakTable()
MatC.wetSeen = weakTable()
MatC.wet = {}
MatC.wetApplied = 0
MatC.job = nil

local NameRules = {
	{ words = { "grass", "lawn", "turf" }, mat = M.Grass, ref = 0 },
	{ words = { "leaf", "leave", "foliage", "bush", "hedge", "shrub" }, mat = M.LeafyGrass, ref = 0 },
	{ words = { "tree", "trunk", "log", "bark" }, mat = M.Wood, ref = 0.02 },
	{ words = { "plank", "wood", "deck", "fence" }, mat = M.WoodPlanks, ref = 0.03 },
	{ words = { "brick" }, mat = M.Brick, ref = 0.02 },
	{ words = { "stone", "rock", "boulder", "cliff" }, mat = M.Slate, ref = 0.03 },
	{ words = { "concrete", "cement", "pavement", "sidewalk" }, mat = M.Concrete, ref = 0.02 },
	{ words = { "road", "asphalt" }, mat = M.Asphalt, ref = 0.08 },
	{ words = { "sand", "beach" }, mat = M.Sand, ref = 0 },
	{ words = { "glass", "window" }, mat = M.Glass, ref = 0.22, needsTransparency = true, ownOnly = true },
	{ words = { "chrome", "alloy" }, mat = M.Metal, ref = 0.58, ownOnly = true },
	{ words = { "metal", "steel", "iron", "pipe", "rail" }, mat = M.Metal, ref = 0.34, ownOnly = true },
	{ words = { "car", "vehicle", "wheel", "rim" }, mat = M.Metal, ref = 0.32, ownOnly = true },
}

local ReflectFloor = {
	[M.Metal] = 0.26,
	[M.DiamondPlate] = 0.28,
	[M.CorrodedMetal] = 0.10,
	[M.Foil] = 0.42,
	[M.Glass] = 0.14,
	[M.Ice] = 0.14,
	[M.Marble] = 0.08,
	[M.Granite] = 0.05,
}

local WET_MATS = {
	[M.Concrete] = true,
	[M.Asphalt] = true,
	[M.Slate] = true,
	[M.Cobblestone] = true,
	[M.Pavement] = true,
	[M.Granite] = true,
	[M.Marble] = true,
	[M.Brick] = true,
}

local function matchIn(norm, part, allowOwnOnly)
	for _, rule in ipairs(NameRules) do
		if (allowOwnOnly or not rule.ownOnly)
			and not (rule.needsTransparency and part.Transparency <= 0.05) then

			for _, word in ipairs(rule.words) do
				if hasWord(norm, word) then
					return rule
				end
			end
		end
	end

	return nil
end

local function matchRule(part)
	local rule = matchIn(normName(part.Name), part, true)
	if rule then return rule end

	local parent = part.Parent

	if parent and parent ~= Workspace then
		return matchIn(normName(parent.Name), part, false)
	end

	return nil
end

function MatC.Init(self)
	self.ok = true
end

-- Captures original properties once, before any enhancement is applied.
function MatC.record(part)
	local self = MatC

	local existing = self.orig[part]
	if existing then return existing end

	local success, original = pcall(function()
		return {
			Mat = part.Material,
			Ref = part.Reflectance,
			Col = part.Color
		}
	end)

	if not success or not original then return nil end

	self.orig[part] = original
	return original
end

local function isParented(part)
	return part.Parent ~= nil
end

-- Single compacting pass (repeated table.remove was quadratic).
local function cleanWetList(self)
	local wet = self.wet
	local kept = 0

	for i = 1, #wet do
		local entry = wet[i]
		local part = entry and entry.part
		local ok, alive = pcall(isParented, part)

		wet[i] = nil

		if ok and alive then
			kept = kept + 1
			wet[kept] = entry
		elseif part then
			self.wetSeen[part] = nil
		end
	end
end

local function applyWet(part, base, color, level, enh)
	part.Reflectance = clamp(base + level * 0.16 * enh, 0, 0.6)
	part.Color = color:Lerp(Color3.new(0, 0, 0), 0.10 * level)
end

local function registerWetPart(self, part, original, enh)
	if self.wetSeen[part] then return end

	if #self.wet >= 200 then
		-- Full list: compact at most every 5 s, never under a running job.
		local now = os.clock()
		if self.job or now < (self.nextClean or 0) then return end
		self.nextClean = now + 5
		cleanWetList(self)
		if #self.wet >= 200 then return end
	end

	local base = part.Reflectance

	self.wet[#self.wet + 1] = { part = part, base = base }
	self.wetSeen[part] = true

	-- Newly discovered surfaces must inherit the current rain state.
	if self.wetApplied > 0 then
		pcall(applyWet, part, base, original.Col, self.wetApplied, enh)
	end
end

local function processMaterial(self, part, tier)
	if not part.Parent then return end

	-- WaterController owns the surfaces it converted.
	local water = C.Water
	if water and water.orig[part] then return end

	if part.Transparency >= 0.9 then
		self.seen[part] = tier
		return
	end

	local enh = CONFIG.MaterialEnhance or 0

	if enh < 0.05 then
		return
	end

	local original = self.orig[part]

	-- Name-based material conversion.
	if tier == 1
		and (part.Material == M.Plastic or part.Material == M.SmoothPlastic) then

		local rule = matchRule(part)

		if rule then
			original = original or self.record(part)
			if original then
				part.Material = rule.mat
				part.Reflectance = math.max(part.Reflectance, (rule.ref or 0) * enh)
			end
		end
	end

	-- Reflectance floors for selected materials.
	local floor = ReflectFloor[part.Material]

	if floor then
		local target = floor * enh

		if part.Reflectance < target then
			original = original or self.record(part)
			if original then part.Reflectance = target end
		end
	end

	-- Subtle vegetation colour enhancement.
	if tier == 1
		and E.matColor
		and (part.Material == M.Grass or part.Material == M.LeafyGrass) then

		original = original or self.record(part)
		if original then
			local h, s, v = part.Color:ToHSV()

			part.Color = Color3.fromHSV(
				h,
				clamp(s * (1 + 0.07 * enh), 0, 1),
				clamp(v * (1 + 0.02 * enh), 0, 1)
			)
		end
	end

	-- Wet-surface registration.
	if tier == 1 and WET_MATS[part.Material] then
		original = original or self.record(part)

		if original then
			registerWetPart(self, part, original, enh)
		end
	end

	-- Only cache the tier after successful processing.
	self.seen[part] = tier
end

function MatC.process(part, tier)
	local self = MatC

	if not part then return end

	-- Already handled at this detail or better (lower tier = more detail).
	-- Checked first: most parts of every later scan stop here, allocation-free.
	local previousTier = self.seen[part]
	if previousTier and previousTier <= tier then return end

	if not pcall(processMaterial, self, part, tier) then
		-- Do not mark failed parts as processed; a later scan can retry.
		self.seen[part] = nil
	end
end

-- Wet surfaces: reflectance increase and subtle darkening.
-- Work is sliced to prevent large weather updates from blocking a frame.
function MatC.Update(self, dt)
	local weather = C.Weather
	local currentWeather = weather and weather.cur

	local target = 0

	if E.wet and currentWeather then
		target = clamp(currentWeather.wet or 0, 0, 1)
	end

	local q = math.floor(target * 5 + 0.5) / 5

	if not self.job and q ~= self.wetApplied then
		self.job = { level = q, i = 1 }
	end

	local job = self.job
	if not job then return end

	local enh = CONFIG.MaterialEnhance or 0
	local water = C.Water
	local processed = 0

	while job.i <= #self.wet and processed < 40 do
		local entry = self.wet[job.i]
		local part = entry and entry.part
		local original = part and self.orig[part]

		if original and not (water and water.orig[part]) then
			local ok, alive = pcall(isParented, part)

			if ok and alive then
				pcall(applyWet, part, entry.base, original.Col, job.level, enh)
			end
		end

		job.i = job.i + 1
		processed = processed + 1
	end

	if job.i > #self.wet then
		self.wetApplied = job.level
		self.job = nil
		cleanWetList(self)
	end
end

function MatC.footprint(self)
	return countKeys(self.orig)
end

function MatC.revert(self)
	self = self or MatC

	if C.Foliage then
		pcall(function()
			C.Foliage.revert()
		end)
	end

	for part, original in pairs(self.orig) do
		pcall(function()
			if part.Parent then
				part.Material = original.Mat
				part.Reflectance = original.Ref
				part.Color = original.Col
			end
		end)
	end

	self.orig = weakTable()
	self.seen = weakTable()
	self.wetSeen = weakTable()
	self.wet = {}
	self.wetApplied = 0
	self.job = nil
	self.nextClean = 0
end

function MatC.OnSettings(self)
	if not E.pbr and next(self.orig) ~= nil then
		self.revert(self)
	end
end

MatC.Suspend = MatC.revert
MatC.Shutdown = MatC.revert


-- #17 REALISTIC SMOKE -------------------------------------------------------------
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Made by ON shader dev
-- Smoke enhancement with cached originals and protected property updates.

local SmokeC = register({ name = "SmokeController" })
C.Smoke = SmokeC

SmokeC.orig = weakTable()

function SmokeC.Init(self)
	self.ok = true
end

function SmokeC.register(smoke)
	if not smoke or SmokeC.orig[smoke] then return end

	local success, original = pcall(function()
		if not smoke.Parent then return nil end

		return {
			Color = smoke.Color,
			Opacity = smoke.Opacity,
			RiseVelocity = smoke.RiseVelocity,
			Size = smoke.Size
		}
	end)

	if success and original then
		SmokeC.orig[smoke] = original
	end
end

-- Property reads and writes for one emitter (shared, so no per-frame closures).
local function styleSmoke(smoke, original, tint, step, scale, softness, rise, sway)
	local color = original.Color:Lerp(tint, 0.45)
	local current = smoke.Color
	if math.abs(current.R - color.R) + math.abs(current.G - color.G) + math.abs(current.B - color.B) > 0.004 then
		smoke.Color = color
	end

	local opacity = smoke.Opacity
	local nextOpacity = lerp(opacity,
		clamp(original.Opacity * 0.68 * scale / math.max(softness, 0.5), 0.03, 0.72),
		smooth(step, 4))
	if math.abs(nextOpacity - opacity) > 0.001 then smoke.Opacity = nextOpacity end

	local velocity = smoke.RiseVelocity
	local nextVelocity = lerp(velocity,
		clamp(math.max(original.RiseVelocity, 1.5) * rise + sway, 1, 22),
		smooth(step, 3.5))
	if math.abs(nextVelocity - velocity) > 0.005 then smoke.RiseVelocity = nextVelocity end

	local size = smoke.Size
	local nextSize = lerp(size, clamp(original.Size * (0.95 + 0.22 * scale), 0.25, 16), smooth(step, 3))
	if math.abs(nextSize - size) > 0.005 then smoke.Size = nextSize end
end

local function smokeAlive(smoke)
	return smoke.Parent ~= nil
end

function SmokeC.Update(self, dt)
	if not E.smoke or next(self.orig) == nil then
		self.acc = 0
		return
	end

	-- 30 Hz is enough for these slow parameters. Smoothing uses the elapsed
	-- time, so the look converges at the same speed.
	self.acc = (self.acc or 0) + dt
	if self.acc < 1 / 30 then return end
	local step = self.acc
	self.acc = 0

	local scale = clamp(TUNE.Smoke or 1, 0, 2.5)
	local softness = clamp(CONFIG.SmokeSoftness or 1, 0.2, 2)
	local rise = clamp(CONFIG.SmokeRiseBoost or 1, 0.2, 3)
	local wind = CONFIG.SmokeWindStrength or 0

	local t = os.clock()
	local breeze = math.sin(t * 0.65) * wind * 0.45 + math.cos(t * 0.27) * wind * 0.25
	local sway = math.sin(t * 1.1 + breeze * 0.3) * 0.65
	local tint = rgb(146, 158, 182):Lerp(rgb(232, 236, 242), clamp(State.DayF, 0, 1))

	for smoke, original in pairs(self.orig) do
		local ok, alive = pcall(smokeAlive, smoke)

		if not ok or not alive then
			self.orig[smoke] = nil
		else
			pcall(styleSmoke, smoke, original, tint, step, scale, softness, rise, sway)
		end
	end
end

function SmokeC.footprint(self)
	return countKeys(self.orig)
end

function SmokeC.revert(self)
	self = self or SmokeC

	for smoke, original in pairs(self.orig) do
		pcall(function()
			if smoke.Parent then
				smoke.Color = original.Color
				smoke.Opacity = original.Opacity
				smoke.RiseVelocity = original.RiseVelocity
				smoke.Size = original.Size
			end
		end)
	end

	self.orig = weakTable()
end

function SmokeC.OnSettings(self)
	if not E.smoke and next(self.orig) ~= nil then
		self.revert(self)
	end
end

SmokeC.Suspend = SmokeC.revert
SmokeC.Shutdown = SmokeC.revert


-- #18 WATER CONTROLLER ------------------------------------------------------------
local WaterC = register({ name = "WaterController" })
C.Water = WaterC

WaterC.orig = weakTable()
WaterC.parts = weakTable()
WaterC.info = weakTable()
WaterC.seen = weakTable()
WaterC.cache = {}
WaterC.rings = {}
WaterC.terrainOrig = {}
WaterC.folder = nil
WaterC.folderCamera = nil

local WATER_WORDS = {
	"water", "pool", "lake", "ocean", "sea", "river",
	"pond", "lagoon", "fountain", "waterfall", "canal", "stream"
}
local WATER_TINT = rgb(125, 195, 220)
local WATER_MIN_SIZE, WATER_MAX_THICK = 8, 0.35

-- Name -> is-water answer, bounded like the name normaliser.
local waterNames, waterNameCount = {}, 0

local function wordIsWater(raw)
	local hit = waterNames[raw]
	if hit ~= nil then return hit end

	local n = normName(raw)
	hit = false
	for _, word in ipairs(WATER_WORDS) do
		if hasWord(n, word) then hit = true; break end
	end

	if waterNameCount > 1024 then
		table.clear(waterNames)
		waterNameCount = 0
	end
	waterNames[raw] = hit
	waterNameCount = waterNameCount + 1
	return hit
end

local function nameChain(part)
	local cur = part
	for _ = 1, 3 do
		if not cur then break end
		if wordIsWater(cur.Name) then return true end
		cur = cur.Parent
		if cur == Workspace then break end
	end
	return false
end

local function nameIsWater(part)
	local ok, result = pcall(nameChain, part)
	return ok and result == true
end

local function hsvOf(color)
	return color:ToHSV()
end

local function isBlueish(color)
	local ok, h, s, v = pcall(hsvOf, color)

	if not ok then return false end
	return h >= 0.45 and h <= 0.72 and s >= 0.22 and v >= 0.18
end

local function surfaceShape(part)
	local size = part.Size

	if size.X < WATER_MIN_SIZE or size.Z < WATER_MIN_SIZE then
		return false
	end

	return size.Y <= math.min(size.X, size.Z) * WATER_MAX_THICK
end

local function isWaterSurface(part)
	local ok, result = pcall(surfaceShape, part)
	return ok and result == true
end

local function validWaterConfig(value, fallback, minValue, maxValue)
	if type(value) ~= "number" or value ~= value then
		value = fallback
	end

	return clamp(value, minValue, maxValue)
end

function WaterC.Init(self)
	if Terrain then
		for _, property in ipairs({
			"WaterColor",
			"WaterReflectance",
			"WaterTransparency",
			"WaterWaveSize",
			"WaterWaveSpeed"
		}) do
			pcall(function()
				self.terrainOrig[property] = Terrain[property]
			end)
		end
	end

	self.rayParams = RaycastParams.new()
	self.rayParams.FilterType = Enum.RaycastFilterType.Exclude

	pcall(function()
		self.rayParams.IgnoreWater = false
	end)

	self.t = 0
	self.animAcc = 0
	self.playerAcc = 0
	self.uwAcc = 0
	self.wasIn = false
	self.rippleT = 0
	self.surfaceY = nil
	self.dirty = true
	self.sortPos, self.sortAt = nil, 0
	self.probePos, self.probeAt, self.probeWet = nil, 0, false
	self.filterChar = false
	self.ok = true
end

local function convertToWater(part, transparency, reflectance, kind)
	if not part or not part.Parent or WaterC.orig[part] then
		return false
	end

	local ok, original = pcall(function()
		return {
			Mat = part.Material,
			Trans = part.Transparency,
			Ref = part.Reflectance,
			Col = part.Color,
			Shadow = part.CastShadow
		}
	end)

	if not ok or not original then return false end

	local changed = pcall(function()
		part.Material = M.Glass
		part.Transparency = clamp(transparency, 0.05, 0.85)
		part.Reflectance = clamp(reflectance, 0, 0.5)
		part.Color = original.Col:Lerp(WATER_TINT, 0.14)
		part.CastShadow = false
	end)

	if not changed then
		pcall(function()
			part.Material = original.Mat
			part.Transparency = original.Trans
			part.Reflectance = original.Ref
			part.Color = original.Col
			part.CastShadow = original.Shadow
		end)
		return false
	end

	WaterC.orig[part] = original
	WaterC.info[part] = {
		kind = kind,
		baseRef = clamp(reflectance, 0, 0.5),
		baseTrans = clamp(transparency, 0.05, 0.85),
		phase = math.random() * 6.28
	}

	return true
end

local function isDetectable(part)
	return part:IsA("BasePart")
		and part.Parent ~= nil
		and part.Transparency < 0.98
		and isWaterSurface(part)
end

local function looksBlue(part)
	return isBlueish(part.Color)
		and (part.Transparency >= 0.1 or part.Material == M.Glass)
end

function WaterC.detect(part)
	local self = WaterC

	if not part or self.seen[part] or self.orig[part] then return end

	local ok, valid = pcall(isDetectable, part)

	if not ok or not valid then return end

	local byName = nameIsWater(part)
	local okBlue, blue = pcall(looksBlue, part)
	blue = okBlue and blue == true

	if not byName and not blue then return end

	local size = part.Size
	local kind = math.max(size.X, size.Z) < 60 and "pool" or "lake"
	local transparency = validWaterConfig(
		CONFIG.WaterPartTransparency, 0.35, 0.05, 0.85
	)

	if convertToWater(part, transparency, 0.16, kind) then
		self.parts[part] = true
		self.seen[part] = true
		self.dirty = true

		if blue then
			self.info[part].tinted = true
		end
	end
end

local function distToPart(point, part)
	local lp = part.CFrame:PointToObjectSpace(point)
	local h = part.Size * 0.5

	local dx = math.max(math.abs(lp.X) - h.X, 0)
	local dy = math.max(math.abs(lp.Y) - h.Y, 0)
	local dz = math.max(math.abs(lp.Z) - h.Z, 0)

	return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local waterDist = {}

local function byDistance(a, b)
	return waterDist[a] < waterDist[b]
end

local function cacheStillValid(cache)
	for i = 1, #cache do
		if not cache[i].Parent then return false end
	end
	return true
end

-- Re-sorts only when membership changed, the camera moved, or the order is old.
function WaterC.rebuildCache()
	local self = WaterC
	local cam = Workspace.CurrentCamera
	local camPos = cam and cam.CFrame.Position
	local now = os.clock()

	if not self.dirty and camPos and self.sortPos
		and now - self.sortAt < 3
		and (camPos - self.sortPos).Magnitude < 4
		and cacheStillValid(self.cache) then
		return
	end

	table.clear(self.cache)
	table.clear(waterDist)

	for water in pairs(self.parts) do
		-- Unparented parts stay registered so they can return and be restored.
		if water.Parent then
			self.cache[#self.cache + 1] = water
			waterDist[water] = camPos and (water.Position - camPos).Magnitude or 0
		end
	end

	table.sort(self.cache, byDistance)
	table.clear(waterDist)

	self.dirty = false
	self.sortPos, self.sortAt = camPos, now
end

local function proximityShape(part)
	if not (part.Material == M.Plastic or part.Material == M.SmoothPlastic) then
		return false
	end

	if part.Transparency >= 0.9 or not isWaterSurface(part) then
		return false
	end

	-- WaterProximityBlueOnly never loosened this test: a plausible water
	-- surface (blue or water-named) is always required.
	return isBlueish(part.Color) or nameIsWater(part)
end

function WaterC.isProximityCandidate(part)
	if not part or not part.Parent then return false end

	local ok, result = pcall(proximityShape, part)

	return ok and result == true
end

-- True when the candidate is within `radius` studs of a directly detected
-- water surface. Parts converted by proximity are not anchors, so the effect
-- cannot spread from slab to slab across a map.
local function nearWater(self, position, radius)
	local cache = self.cache

	for i = 1, #cache do
		local water = cache[i]
		local info = self.info[water]

		if info and not info.viaProximity and water.Parent then
			local offset = position - water.Position
			local reach = water.Size.Magnitude * 0.5 + radius

			if offset:Dot(offset) <= reach * reach
				and distToPart(position, water) <= radius then
				return true
			end
		end
	end

	return false
end

function WaterC.proximity(cands)
	local self = WaterC
	if not E.water or type(cands) ~= "table" then return end

	self.rebuildCache()
	if #self.cache == 0 then return end

	local radius = validWaterConfig(
		CONFIG.WaterProximityRadius, 12, 0, 100
	)

	local transparency = math.max(
		validWaterConfig(CONFIG.WaterPartTransparency, 0.35, 0.05, 0.85),
		0.45
	)

	for _, part in ipairs(cands) do
		if part and part.Parent
			and not self.parts[part]
			and not self.orig[part]
			and self.isProximityCandidate(part) then

			local ok, near = pcall(nearWater, self, part.Position, radius)

			if ok and near and convertToWater(part, transparency, 0.14, "pool") then
				self.parts[part] = true
				self.seen[part] = true
				self.dirty = true

				local info = self.info[part]
				info.tinted = true
				info.viaProximity = true
			end
		end
	end
end

-- Camera-owned pooled ripple effects.
function WaterC.ensureFolder()
	local cam = Workspace.CurrentCamera
	if not cam then return nil end

	if WaterC.folder and (
		not WaterC.folder.Parent
		or WaterC.folder.Parent ~= cam
		or WaterC.folderCamera ~= cam
	) then
		pcall(function()
			Res.destroy(WaterC.folder)
		end)

		WaterC.folder = nil
		WaterC.folderCamera = nil
		WaterC.rings = {}
	end

	if not WaterC.folder then
		local folder = make("Folder", { Name = "ON_WaterFx" }, cam)

		if folder then
			WaterC.folder = folder
			WaterC.folderCamera = cam
			WaterC.rings = {}
		end
	end

	return WaterC.folder
end

function WaterC.spawnRing(pos, size1, delay, strength)
	local folder = WaterC.ensureFolder()
	if not folder then return end

	local active = 0
	local free = nil

	for _, ring in ipairs(WaterC.rings) do
		if ring.active then
			active = active + 1
		elseif not free then
			free = ring
		end
	end

	if active >= E.splash then return end

	if not free and #WaterC.rings < 12 then
		local part = make("Part", {
			Name = "Ring",
			Anchored = true,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			CastShadow = false,
			Shape = Enum.PartType.Cylinder,
			Material = Enum.Material.SmoothPlastic,
			Color = rgb(215, 238, 250),
			Transparency = 1,
			Size = Vector3.new(0.1, 1, 1)
		}, folder)

		if part then
			free = { part = part, active = false }
			WaterC.rings[#WaterC.rings + 1] = free
		end
	end

	if not free or not free.part or not free.part.Parent then return end

	local ok = pcall(function()
		free.active = true
		free.t0 = os.clock()
		free.delay = math.max(tonumber(delay) or 0, 0)
		free.dur = 0.9 + strength * 0.5
		free.s0 = 0.6
		free.s1 = size1
		free.pos = pos
		free.str = strength
		free.part.CFrame = CFrame.new(pos) * CFrame.Angles(0, 0, math.pi / 2)
	end)

	if not ok then free.active = false end
end

function WaterC.splash(pos, strength)
	if not E.waterFx or E.splash <= 0 then return end

	local cam = Workspace.CurrentCamera
	if cam then
		local ok, distance = pcall(function()
			return (cam.CFrame.Position - pos).Magnitude
		end)

		if not ok or distance > 90 then return end
	end

	strength = clamp(tonumber(strength) or 0.3, 0.2, 1.5)

	WaterC.spawnRing(pos, 3 + 6 * strength, 0, strength)
	WaterC.spawnRing(pos, 2 + 4 * strength, 0.12, strength * 0.7)
end

function WaterC.stepRings()
	local now = os.clock()
	local cam = Workspace.CurrentCamera

	for _, ring in ipairs(WaterC.rings) do
		if ring.active then
			local part = ring.part

			if not part or not part.Parent then
				ring.active = false
			else
				local a = (now - ring.t0 - ring.delay) / ring.dur

				if a >= 1 then
					ring.active = false
					pcall(function() part.Transparency = 1 end)
				elseif a >= 0 then
					pcall(function()
						local s = lerp(
							ring.s0,
							ring.s1,
							1 - (1 - a) * (1 - a)
						)

						part.Size = Vector3.new(0.08, s, s)

						local fade = 0
						if cam then
							fade = clamp(
								((cam.CFrame.Position - ring.pos).Magnitude - 40) / 50,
								0, 1
							)
						end

						part.Transparency = clamp(
							lerp(0.4, 1, a) + fade * 0.6,
							0, 1
						)
					end)
				end
			end
		end
	end
end

local function insidePart(water, point)
	local lp = water.CFrame:PointToObjectSpace(point)
	local h = water.Size * 0.5

	return math.abs(lp.X) < h.X
		and lp.Y < h.Y
		and lp.Y > -(h.Y + 1.2)
		and math.abs(lp.Z) < h.Z
end

local function probeCameraInWater(cam)
	if not cam then return false end

	local okPosition, cp = pcall(function()
		return cam.CFrame.Position
	end)

	if not okPosition then return false end

	-- Check every returned terrain voxel, not only [1][1][1].
	if Terrain then
		local ok, mats, occupancy = pcall(function()
			local region = Region3.new(
				cp - Vector3.new(2, 2, 2),
				cp + Vector3.new(2, 2, 2)
			):ExpandToGrid(4)

			return Terrain:ReadVoxels(region, 4)
		end)

		if ok and type(mats) == "table" then
			for x = 1, #mats do
				local column = mats[x]

				if type(column) == "table" then
					for y = 1, #column do
						local row = column[y]

						if type(row) == "table" then
							for z = 1, #row do
								local material = row[z]
								local occupied = true

								if type(occupancy) == "table"
									and type(occupancy[x]) == "table"
									and type(occupancy[x][y]) == "table" then

									occupied = (tonumber(occupancy[x][y][z]) or 0) > 0.05
								end

								if material == M.Water and occupied then
									return true
								end
							end
						end
					end
				end
			end
		end
	end

	for i = 1, math.min(#WaterC.cache, 12) do
		local water = WaterC.cache[i]

		if water and water.Parent then
			local ok, inside = pcall(insidePart, water, cp)
			if ok and inside then return true end
		end
	end

	return false
end

function WaterC.Update(self, dt, F)
	dt = clamp(tonumber(dt) or 0, 0, 0.25)
	self.t = self.t + dt * E.animSpeed

	local cam = Workspace.CurrentCamera

	-- Rebuild periodically so removed parts and camera movement are handled.
	self.cacheAcc = (self.cacheAcc or 0) + dt
	if self.cacheAcc >= 0.5 then
		self.cacheAcc = 0
		self.rebuildCache()
	end

	-- Underwater camera state.
	self.uwAcc = self.uwAcc + dt
	if self.uwAcc >= 0.3 then
		self.uwAcc = 0
		if E.under and cam then
			-- Voxel reads allocate: reuse the answer while the camera is still.
			local pos = cam.CFrame.Position
			local now = os.clock()

			if not self.probePos or now - self.probeAt >= 1.2
				or (pos - self.probePos).Magnitude > 0.25 then

				self.probePos, self.probeAt = pos, now
				self.probeWet = probeCameraInWater(cam)
			end

			State.UnderwaterTarget = self.probeWet and 1 or 0
		else
			self.probePos = nil
			State.UnderwaterTarget = 0
		end
	end

	State.Underwater = lerp(
		State.Underwater,
		State.UnderwaterTarget,
		smooth(dt, 5)
	)

	self.animAcc = self.animAcc + dt
	if self.animAcc >= 1 / math.max(E.animHz, 8) then
		self.animAcc = 0

		local detail = clamp(E.waterDetail, 0, 1.5)

		-- Terrain water.
		if Terrain and E.terrainWater then
			Wr.col(Terrain, "WaterColor", F.wC, 0.004)

			Wr.num(
				Terrain,
				"WaterReflectance",
				validWaterConfig(CONFIG.TerrainWaterReflectance, 0.25, 0, 1),
				0.002
			)

			Wr.num(
				Terrain,
				"WaterTransparency",
				validWaterConfig(CONFIG.TerrainWaterTransparency, 0.35, 0, 1),
				0.002
			)

			local pulse = 1 + 0.12 * math.sin(self.t * 0.4) * detail

			Wr.num(
				Terrain,
				"WaterWaveSize",
				clamp(
					validWaterConfig(CONFIG.TerrainWaterWaveSize, 0.15, 0, 1)
					* (0.5 + 0.5 * math.min(detail, 1))
					* pulse,
					0, 1
				),
				0.004
			)

			Wr.num(
				Terrain,
				"WaterWaveSpeed",
				clamp(
					validWaterConfig(CONFIG.TerrainWaterWaveSpeed, 10, 0, 40)
					* (0.6 + 0.4 * math.min(detail, 1)),
					0, 40
				),
				0.1
			)
		end

		-- Nearby converted water surfaces.
		if E.water and #self.cache > 0 then
			local tintPool = F.wC:Lerp(rgb(70, 190, 205), 0.5)
			local count = math.min(#self.cache, 40)

			for i = 1, count do
				local water = self.cache[i]
				local info = self.info[water]

				if water and water.Parent and info then
					if info.tinted then
						local color = info.kind == "pool" and tintPool or F.wC
						Wr.col(water, "Color", color, 0.01)
					end

					if detail > 0.05 then
						local wave = math.sin(self.t * 1.3 + info.phase)

						Wr.num(
							water,
							"Reflectance",
							clamp(info.baseRef + wave * 0.04 * detail, 0, 0.5),
							0.004
						)

						Wr.num(
							water,
							"Transparency",
							clamp(info.baseTrans + wave * 0.02 * detail, 0.05, 0.85),
							0.004
						)
					end
				end
			end
		end

		self.stepRings()
	end

	-- Player interaction.
	self.playerAcc = self.playerAcc + dt

	if E.waterFx and E.splash > 0 and self.playerAcc >= 0.12 then
		local step = self.playerAcc
		self.playerAcc = 0

		local root, hum = getRoot(), getHumanoid()

		if root and hum and hum.Health > 0 then
			local character = getChar()

			if character ~= self.filterChar then
				self.filterChar = character
				self.rayParams.FilterDescendantsInstances =
					character and { character } or {}
			end

			local ok, hit = pcall(
				Workspace.Raycast,
				Workspace,
				root.Position + Vector3.new(0, 2, 0),
				Vector3.new(0, -9, 0),
				self.rayParams
			)

			if ok then
				local onWater = hit
					and (hit.Material == M.Water or self.parts[hit.Instance])
					or false

				local vel = root.AssemblyLinearVelocity

				if onWater then
					self.surfaceY = hit.Position.Y
				end

				local inWater = onWater
					and (root.Position.Y - 3 <= hit.Position.Y + 0.8)

				local swimming =
					hum:GetState() == Enum.HumanoidStateType.Swimming
					and self.surfaceY ~= nil

				if inWater and not self.wasIn then
					self.splash(
						Vector3.new(
							root.Position.X,
							hit.Position.Y + 0.1,
							root.Position.Z
						),
						math.abs(vel.Y) / 35 + 0.3
					)
				end

				self.wasIn = inWater or swimming
				self.rippleT = self.rippleT + step

				local horizontal = Vector3.new(vel.X, 0, vel.Z).Magnitude

				if (inWater or swimming)
					and horizontal > 4
					and self.rippleT > 0.45 then

					self.rippleT = 0

					local y = (inWater and hit.Position.Y or self.surfaceY) + 0.1

					self.splash(
						Vector3.new(root.Position.X, y, root.Position.Z),
						0.25
					)
				end
			else
				self.wasIn = false
			end
		else
			self.wasIn = false
			self.surfaceY = nil
		end
	end
end

local function restorePart(part, original)
	part.Material = original.Mat
	part.Transparency = original.Trans
	part.Reflectance = original.Ref
	part.Color = original.Col
	part.CastShadow = original.Shadow
end

function WaterC.revertParts(self)
	self = self or WaterC

	for part, original in pairs(self.orig) do
		Wr.last[part] = nil
		pcall(restorePart, part, original)
	end

	self.orig = weakTable()
	self.parts = weakTable()
	self.info = weakTable()
	self.seen = weakTable()
	self.dirty = true
	self.sortPos = nil

	table.clear(self.cache)
end

function WaterC.footprint(self)
	return countKeys(self.orig)
end

function WaterC.revertTerrain(self)
	self = self or WaterC

	if Terrain then
		for property, value in pairs(self.terrainOrig) do
			pcall(function()
				Terrain[property] = value
			end)
		end
	end

	Wr.reset()
end

function WaterC.clearFx(self)
	self = self or WaterC

	if self.folder then
		pcall(function()
			Res.destroy(self.folder)
		end)
	end

	self.folder = nil
	self.folderCamera = nil
	self.rings = {}
end

function WaterC.OnSettings(self)
	if not E.water and next(self.orig) ~= nil then
		self.revertParts(self)
	end

	if not E.terrainWater then
		self.revertTerrain(self)
	end

	if not E.waterFx then
		self.clearFx(self)
	end

	if not E.under then
		State.Underwater = 0
		State.UnderwaterTarget = 0
	end
end

function WaterC.Suspend(self)
	self.revertParts(self)
	self.revertTerrain(self)
	self.clearFx(self)

	self.wasIn = false
	self.surfaceY = nil
	self.cacheAcc = 0
	self.probePos = nil

	State.Underwater = 0
	State.UnderwaterTarget = 0
end

WaterC.Shutdown = WaterC.Suspend



-- #19 WEATHER CONTROLLER -----------------------------------------------------------
-- V26.1 maintenance: safer profile validation, clock ownership,
-- wind restoration, dynamic transitions and update error isolation.

local WeatherC = register({ name = "WeatherController" })
C.Weather = WeatherC

WeatherC.cur = {}
WeatherC.flash = 0

WeatherC.clockOriginal = nil
WeatherC.clockApplied = nil
WeatherC.cycleOriginal = nil
WeatherC.clockOwned = false

local function weatherNumber(value, fallback, minimum, maximum)
	local n = tonumber(value)

	if not n or n ~= n or n == math.huge or n == -math.huge then
		n = fallback
	end

	return clamp(n, minimum, maximum)
end

local function weatherIndex(value)
	local count = type(WEATHER) == "table" and #WEATHER or 0

	if count < 1 then
		return 1
	end

	return math.floor(weatherNumber(value, 1, 1, count))
end

local function weatherLog(level, message)
	pcall(function()
		Diag.log(level, "weather", message)
	end)
end

local function weatherRefreshUI()
	if C.UI and type(C.UI.refreshAll) == "function" then
		pcall(C.UI.refreshAll)
	end
end

local firstWeather = type(WEATHER) == "table" and WEATHER[1]

if type(firstWeather) == "table" then
	for k, v in pairs(firstWeather) do
		if type(v) == "number" or typeof(v) == "Color3" then
			WeatherC.cur[k] = v
		end
	end
end

function WeatherC.Init(self)
	self.lastIndex = nil
	self.dynT = 0

	self.windOrig = nil
	self.windApplied = nil

	self.clockOriginal = nil
	self.clockApplied = nil
	self.cycleOriginal = nil
	self.clockOwned = false

	self.flash = 0
	self.nextFlash = os.clock() + 12

	pcall(function()
		self.windOrig = Workspace.GlobalWind
	end)

	self.initialized = true
end

function WeatherC.setIndex(i)
	CONFIG.WeatherIndex = weatherIndex(i)
end

function WeatherC.restoreClock(self)
	if not self.clockOwned then
		return
	end

	pcall(function()
		-- Restore only values that still match our last changes.
		if CONFIG.LockTime == self.clockApplied then
			CONFIG.LockTime = self.clockOriginal
		end

		if CONFIG.CycleDay == false then
			CONFIG.CycleDay = self.cycleOriginal
		end
	end)

	self.clockOriginal = nil
	self.clockApplied = nil
	self.cycleOriginal = nil
	self.clockOwned = false
end

function WeatherC.applyClock(self, clock)
	if type(clock) ~= "number" or clock ~= clock then
		return
	end

	if not self.clockOwned then
		self.clockOriginal = CONFIG.LockTime
		self.cycleOriginal = CONFIG.CycleDay
		self.clockOwned = true
	end

	local ok = pcall(function()
		CONFIG.LockTime = clock
		CONFIG.CycleDay = false
	end)

	if ok then
		self.clockApplied = clock
	end
end

function WeatherC.restoreWind(self)
	if self.windOrig == nil then
		return
	end

	pcall(function()
		-- Avoid overwriting another system's newer wind setting.
		if self.windApplied ~= nil and Workspace.GlobalWind == self.windApplied then
			Workspace.GlobalWind = self.windOrig
		end
	end)

	self.windApplied = nil
end

local function weatherBlend(self, target, dt)
	if type(target) ~= "table" then
		return
	end

	local speed = CONFIG.EnableDynamicWeather and 0.15 or 1.3
	local alpha = smooth(dt, speed)

	if type(blendInto) == "function" then
		local ok = pcall(blendInto, self.cur, target, alpha)

		if not ok then
			weatherLog("WARN", "profile blending failed")
		end
	end
end

local function weatherDynamicOptions(index)
	local options = {
		[1] = { 2, 3, 5 },
		[2] = { 1, 3 },
		[3] = { 1, 4, 6 },
		[4] = { 3, 5 },
		[5] = { 1, 4 },
		[6] = { 3, 7 },
		[7] = { 6 }
	}

	return options[index] or { 1 }
end

function WeatherC.Update(self, dt)
	if not self.initialized then
		return
	end

	dt = weatherNumber(dt, 0, 0, 0.5)

	-- Dynamic weather selection.
	if CONFIG.EnableDynamicWeather then
		local minutes = weatherNumber(
			CONFIG.WeatherChangeMinutes,
			10,
			1,
			1440
		)

		local interval = minutes * 60

		self.dynT = (self.dynT or 0) + dt

		if self.dynT >= interval then
			-- One transition per update; discard excess accumulated time.
			self.dynT = 0

			local currentIndex = weatherIndex(CONFIG.WeatherIndex)
			local options = weatherDynamicOptions(currentIndex)

			local selected = options[math.random(1, #options)]

			if WEATHER[selected] then
				CONFIG.WeatherIndex = selected
				weatherRefreshUI()
			end
		end
	else
		self.dynT = 0
	end

	-- Validate selected weather profile.
	local index = weatherIndex(CONFIG.WeatherIndex)
	CONFIG.WeatherIndex = index

	local target = WEATHER[index]

	if type(target) ~= "table" then
		target = WEATHER[1]
	end

	if type(target) ~= "table" then
		weatherLog("ERROR", "no valid weather profile available")
		return
	end

	-- Apply clock ownership only when the profile changes.
	if index ~= self.lastIndex then
		self.lastIndex = index

		if type(target.clock) == "number" then
			self.applyClock(self, target.clock)
		else
			self.restoreClock(self)
		end

		weatherLog(
			"INFO",
			"mode: " .. tostring(target.name or index)
				.. " (local visual profile only)"
		)
	end

	-- Blend weather values without allowing a bad profile to kill updates.
	weatherBlend(self, target, dt)

	-- Optional storm flashes.
	local now = os.clock()

	if CONFIG.EnableStormFlash and target.storm and E.rainOn then
		if now >= (self.nextFlash or now) then
			self.flash = 1
			self.nextFlash = now + 9 + math.random() * 13
		end
	end

	self.flash = math.max(
		0,
		weatherNumber(self.flash, 0, 0, 1) - dt * 2.5
	)

	-- Local wind simulation.
	if E.wind and self.windOrig ~= nil then
		local windStrength = weatherNumber(
			self.cur.wind,
			0,
			0,
			1
		)

		local ok, applied = pcall(function()
			local value = Vector3.new(1, 0, 0.35).Unit
				* (windStrength * 16)

			Workspace.GlobalWind = value

			return value
		end)

		if ok then
			self.windApplied = applied
		end
	else
		self.restoreWind(self)
	end
end

function WeatherC.OnSettings(self)
	if not E.wind then
		self.restoreWind(self)
	end

	-- Re-evaluate the profile on the next update.
	self.lastIndex = nil
end

function WeatherC.Suspend(self)
	self.restoreWind(self)
	self.restoreClock(self)

	self.flash = 0
	self.dynT = 0
	self.lastIndex = nil
end

WeatherC.Shutdown = WeatherC.Suspend

-- #20 SCENE ANALYZER ---------------------------------------------------------------
local SceneC = register({ name = "SceneAnalyzer" })
C.Scene = SceneC

SceneC.cur = deepCopy(SCENES.Plain)
SceneC.biome = "Plain"
SceneC.biomeAuto = "Plain"
SceneC.counts = {
	total = 0,
	foliage = 0,
	urban = 0,
	sand = 0,
	snow = 0
}
SceneC.lookDist = 120
SceneC.openness = 0.6

local BIOMES = {
	{ name = "water", mats = { M.Water } },
	{ name = "snow", mats = { M.Snow, M.Ice, M.Glacier } },
	{ name = "desert", mats = { M.Sand, M.Sandstone, M.Salt } },
	{ name = "lava", mats = { M.Basalt, M.CrackedLava } },
	{ name = "forest", mats = { M.LeafyGrass } }
}

local BIOME_FOG = {
	water = {
		color = rgb(88, 158, 202),
		mix = 0.42,
		den = 0.05,
		haze = 0.95
	},
	snow = {
		color = rgb(228, 238, 252),
		mix = 0.50,
		den = 0.07,
		haze = 1.35
	},
	desert = {
		color = rgb(238, 208, 166),
		mix = 0.42,
		den = 0.05,
		haze = 1.05
	},
	lava = {
		color = rgb(214, 104, 74),
		mix = 0.45,
		den = 0.08,
		haze = 1.40
	},
	forest = {
		color = rgb(162, 200, 172),
		mix = 0.24,
		den = 0.04,
		haze = 0.75
	}
}

local MatToBiome = {}

for _, biome in ipairs(BIOMES) do
	biome.value = 0
	biome.target = 0

	for _, material in ipairs(biome.mats) do
		MatToBiome[material] = biome.name
	end
end

SceneC.biomes = BIOMES
SceneC.biomeFog = BIOME_FOG

local BIOME_SAMPLE_DISTANCE = 24
local BIOME_RES = 4
local BIOME_HALF = Vector3.new(64, 20, 64)

function SceneC.Init(self)
	self.rayParams = RaycastParams.new()
	self.rayParams.FilterType = Enum.RaycastFilterType.Exclude

	pcall(function()
		self.rayParams.IgnoreWater = true
	end)

	self.lookParams = RaycastParams.new()
	self.lookParams.FilterType = Enum.RaycastFilterType.Exclude

	self.filter = {}
	self.filterChar, self.filterCam = false, false
	self.lookFrom, self.lookDir, self.lookAt = nil, nil, 0
	self.lastBiomePos = nil
	self.lastBiomeAt = 0
	self.lastLightAt = 0
	self.lookAcc = 0
	self.failedBiomeAt = 0

	self.upRays = {
		Vector3.new(0, 1, 0),
		Vector3.new(0.4, 1, 0).Unit,
		Vector3.new(-0.4, 1, 0).Unit,
		Vector3.new(0, 1, 0.4).Unit,
		Vector3.new(0, 1, -0.4).Unit
	}

	self.ok = true
end

-- Assigning FilterDescendantsInstances copies the list, so only do it on change.
local function sceneFilter(self)
	local character = getChar()
	local cam = Workspace.CurrentCamera

	if character == self.filterChar and cam == self.filterCam then return end
	self.filterChar, self.filterCam = character, cam

	table.clear(self.filter)

	if character then
		self.filter[#self.filter + 1] = character
	end

	if cam then
		self.filter[#self.filter + 1] = cam
	end

	self.rayParams.FilterDescendantsInstances = self.filter
	self.lookParams.FilterDescendantsInstances = self.filter
end

function SceneC.onScan(counts)
	if type(counts) ~= "table" then return end

	SceneC.counts = counts
	SceneC.classify()
end

function SceneC.classify()
	local counts = SceneC.counts
	local total = math.max(tonumber(counts.total) or 0, 1)
	local fractions = {}

	for _, biome in ipairs(BIOMES) do
		fractions[biome.name] = biome.target
	end

	local waterNearby = false
	local cam = Workspace.CurrentCamera

	if cam then
		for i = 1, math.min(#C.Water.cache, 12) do
			local water = C.Water.cache[i]

			if water and water.Parent then
				local ok, distance = pcall(function()
					return (water.Position - cam.CFrame.Position).Magnitude
				end)

				if ok and distance <= 180 then
					waterNearby = true
					break
				end
			end
		end
	end

	local scores = {
		Forest = (fractions.forest or 0)
			+ clamp((tonumber(counts.foliage) or 0) / total * 3, 0, 1) * 0.8,

		Desert = (fractions.desert or 0)
			+ clamp((tonumber(counts.sand) or 0) / total * 2, 0, 1) * 0.5,

		Snow = (fractions.snow or 0)
			+ clamp((tonumber(counts.snow) or 0) / total * 2, 0, 1) * 0.5,

		Urban = clamp((tonumber(counts.urban) or 0) / total * 1.6, 0, 1),

		Water = (fractions.water or 0) + (waterNearby and 0.3 or 0),

		Lava = fractions.lava or 0
	}

	local best = "Plain"
	local bestScore = 0.3

	for name, score in pairs(scores) do
		if score > bestScore then
			best = name
			bestScore = score
		end
	end

	SceneC.biomeAuto = best
end

-- Terrain material sampling.
function SceneC.sampleBiomes()
	local self = SceneC

	if not Terrain or not E.biomeInterval or E.biomeInterval <= 0 then
		for _, biome in ipairs(BIOMES) do
			biome.target = 0
		end

		self.lastBiomePos = nil
		return
	end

	local cam = Workspace.CurrentCamera
	if not cam then return end

	local pos = cam.CFrame.Position
	local now = os.clock()

	local interval = clamp(tonumber(E.biomeInterval) or 1, 0.1, 120)

	if now - self.lastBiomeAt < interval then return end

	if self.lastBiomePos then
		local delta = pos - self.lastBiomePos

		if delta:Dot(delta) < BIOME_SAMPLE_DISTANCE * BIOME_SAMPLE_DISTANCE then
			self.lastBiomeAt = now
			return
		end
	end

	-- Failed samples are throttled instead of retried every scheduler pass.
	if now - self.failedBiomeAt < 2 then return end

	local okRegion, region = pcall(function()
		return Region3.new(
			pos - BIOME_HALF,
			pos + BIOME_HALF
		):ExpandToGrid(BIOME_RES)
	end)

	if not okRegion or not region then
		self.failedBiomeAt = now
		return
	end

	local okRead, materials, occupancy = pcall(function()
		return Terrain:ReadVoxels(region, BIOME_RES)
	end)

	if not okRead
		or type(materials) ~= "table"
		or type(materials[1]) ~= "table"
		or type(materials[1][1]) ~= "table" then

		self.failedBiomeAt = now
		return
	end

	local counts = {}
	local total = 0
	local stride = E.level >= 1 and 2 or 1

	for x = 1, #materials, stride do
		local column = materials[x]
		local occupancyColumn =
			type(occupancy) == "table" and occupancy[x] or nil

		if type(column) == "table" then
			for y = 1, #column do
				local row = column[y]
				local occupancyRow =
					type(occupancyColumn) == "table"
					and occupancyColumn[y] or nil

				if type(row) == "table" then
					for z = 1, #row, stride do
						local material = row[z]

						if material ~= nil and material ~= M.Air then
							local occupied = true

							if type(occupancyRow) == "table" then
								occupied =
									(tonumber(occupancyRow[z]) or 0) > 0.05
							end

							if occupied then
								total = total + 1

								local biomeName = MatToBiome[material]

								if biomeName then
									counts[biomeName] =
										(counts[biomeName] or 0) + 1
								end
							end
						end
					end
				end
			end
		end
	end

	for _, biome in ipairs(BIOMES) do
		biome.target = total >= 24
			and clamp((counts[biome.name] or 0) / total * 2.8, 0, 1)
			or 0
	end

	self.lastBiomePos = pos
	self.lastBiomeAt = now
	self.failedBiomeAt = 0

	self.classify()
end

-- Light contribution from the last scan.
local function lightContribution(light, pos)
	if not light or not light.Parent then return 0 end

	local ok, contribution = pcall(function()
		if not light.Enabled or light.Range <= 0 then return 0 end

		local parent = light.Parent
		local lightPosition

		if parent:IsA("Attachment") then
			lightPosition = parent.WorldPosition
		elseif parent:IsA("BasePart") then
			lightPosition = parent.Position
		else
			return 0
		end

		local offset = pos - lightPosition
		local distance = offset.Magnitude

		if distance >= light.Range then return 0 end

		local proximity = clamp(1 - distance / light.Range, 0, 1)
		proximity = proximity * proximity

		if light:IsA("SpotLight") and distance > 0.001 then
			local basePart =
				parent:IsA("Attachment") and parent.Parent or parent

			if basePart and basePart:IsA("BasePart") then
				local direction = basePart.CFrame:VectorToWorldSpace(
					Vector3.FromNormalId(light.Face)
				)

				local facing = direction:Dot(offset.Unit)

				if facing <= 0 then return 0 end

				proximity = proximity * clamp(facing, 0, 1)
			end
		end

		return math.max(light.Brightness, 0) * proximity
	end)

	return ok and contribution or 0
end

-- Runs from the scheduler thread.
function SceneC.analyze()
	local self = SceneC
	local cam = Workspace.CurrentCamera

	if not cam then return end

	if not (E.eye or E.bounce) then
		State.IndoorTarget = 0
		State.NearLightTarget = 0
		State.SunBlocked = false
		State.NearLightColorTarget = rgb(190, 210, 255)
		return
	end

	local okFilter = pcall(function()
		sceneFilter(self)
	end)

	if not okFilter then return end

	local character = getChar()
	local head = character and character:FindFirstChild("Head")
	local origin = head and head.Position or cam.CFrame.Position

	local hits = 0

	for _, direction in ipairs(self.upRays) do
		local ok, hit = pcall(function()
			return Workspace:Raycast(
				origin,
				direction * 120,
				self.rayParams
			)
		end)

		if ok and hit then
			hits = hits + 1
		end
	end

	State.IndoorTarget = clamp(hits / #self.upRays, 0, 1)

	local sun = Lighting:GetSunDirection()

	if sun.Y > -0.02 then
		local ok, hit = pcall(function()
			return Workspace:Raycast(
				cam.CFrame.Position,
				sun * 500,
				self.rayParams
			)
		end)

		State.SunBlocked = ok and hit ~= nil
	else
		State.SunBlocked = false
	end

	local now = os.clock()
	if now - self.lastLightAt < 0.35 then return end

	self.lastLightAt = now

	local total = 0
	local wr, wg, wb, weight = 0, 0, 0, 0
	local lights = C.Scan and C.Scan.lights or {}

	for i = 1, #lights do
		local light = lights[i]
		local contribution = lightContribution(light, origin)

		if contribution > 0 then
			local ok, color = pcall(function()
				return light.Color
			end)

			if ok then
				total = total + contribution
				wr = wr + color.R * contribution
				wg = wg + color.G * contribution
				wb = wb + color.B * contribution
				weight = weight + contribution
			end

			if total >= 8 then break end
		end
	end

	if weight > 0.001 then
		State.NearLightColorTarget = Color3.new(
			clamp(wr / weight, 0, 1),
			clamp(wg / weight, 0, 1),
			clamp(wb / weight, 0, 1)
		)
	else
		State.NearLightColorTarget = rgb(190, 210, 255)
	end

	State.NearLightTarget = clamp(total / 8, 0, 1)
end

function SceneC.Update(self, dt)
	dt = clamp(tonumber(dt) or 0, 0, 0.25)

	local cam = Workspace.CurrentCamera
	if not cam then return end

	local sun = Lighting:GetSunDirection()

	State.DayF = clamp((sun.Y + 0.08) * 3.2, 0, 1)

	-- Look ray.
	self.lookAcc = self.lookAcc + dt

	if self.lookAcc >= 0.1 then
		self.lookAcc = 0

		local cf = cam.CFrame
		local from, dir = cf.Position, cf.LookVector
		local now = os.clock()

		-- A still camera reuses the last answer for up to half a second.
		if not self.lookFrom
			or now - self.lookAt >= 0.5
			or (from - self.lookFrom).Magnitude > 0.25
			or dir:Dot(self.lookDir) < 0.9999 then

			local ok, hit = pcall(sceneFilter, self)
			if ok then
				ok, hit = pcall(Workspace.Raycast, Workspace, from, dir * 400, self.lookParams)
			end

			if ok then
				self.lookDist = hit and hit.Distance or 400
				self.lookFrom, self.lookDir, self.lookAt = from, dir, now
			else
				self.lookDist = 120
				self.lookFrom = nil
			end
		end
	end

	self.openness = lerp(
		self.openness,
		clamp(self.lookDist / 200, 0, 1),
		smooth(dt, 2)
	)

	-- Manual biome override takes priority.
	local override = BIOME_OVERRIDE_NAMES[CONFIG.BiomeOverride]

	self.biome =
		(override and override ~= "Auto")
		and override
		or self.biomeAuto

	local targetScene = SCENES[self.biome] or SCENES.Plain

	blendInto(self.cur, targetScene, smooth(dt, 0.7))

	for _, biome in ipairs(BIOMES) do
		biome.value = lerp(
			biome.value,
			E.biome and biome.target or 0,
			smooth(dt, 0.8)
		)
	end

	-- Bounce tint and eye adaptation.
	State.NearLightColor = State.NearLightColor:Lerp(
		State.NearLightColorTarget,
		smooth(dt, 3)
	)

	State.RTBounce = lerp(
		State.RTBounce,
		E.bounce and State.NearLightTarget * CONFIG.RTBounceStrength or 0,
		smooth(dt, 4)
	)

	if not E.eye then
		State.EyeExposure = 0
		State.Glare = 0
		State.Indoor = 0
		State.Light = 0
		return
	end

	State.Indoor = lerp(
		State.Indoor,
		State.IndoorTarget,
		smooth(dt, 2)
	)

	State.Light = lerp(
		State.Light,
		State.NearLightTarget,
		smooth(dt, 3)
	)

	local glareTarget = 0

	if sun.Y > -0.02 and not State.SunBlocked then
		local facing = cam.CFrame.LookVector:Dot(sun)
		local g = clamp((facing - 0.60) / 0.40, 0, 1)

		glareTarget =
			g * g
			* (1 - State.Indoor)
			* (1 - State.Light * 0.25)
	end

	State.Glare = lerp(
		State.Glare,
		glareTarget,
		smooth(dt, 3.5)
	)

	local targetExposure = clamp(
		State.Indoor * 0.18 * State.DayF
			- State.Light * 0.06
			- State.Glare * 0.08,
		-0.18,
		0.24
	)

	State.EyeExposure = lerp(
		State.EyeExposure,
		targetExposure,
		smooth(
			dt,
			targetExposure > State.EyeExposure and 0.85 or 2.5
		)
	)
end

-- Biome fog: color contribution fades at night to prevent unwanted green tint.
function SceneC.applyBiomeFog(F)
	if not E.biome then return end

	local day = clamp(State.DayF, 0, 1)

	-- Keep environmental density/haze, but greatly reduce biome color influence
	-- when the sun is below the horizon.
	local colorDay = day * day
	local densityScale = 0.45 + 0.55 * day

	for _, biome in ipairs(BIOMES) do
		if biome.value > 0.001 then
			local fog = BIOME_FOG[biome.name]
			local influence = clamp(biome.value, 0, 1)

			local colorMix = clamp(
				influence * fog.mix * 0.38 * colorDay,
				0,
				0.30
			)

			if colorMix > 0.001 then
				local luminance = 0.32 + 0.68 * day

				F.aC = F.aC:Lerp(
					scaleColor(fog.color, luminance),
					colorMix
				)
			end

			F.aN = F.aN
				+ influence * fog.den * 0.45 * densityScale

			F.aH = F.aH
				+ influence * fog.haze * 0.35 * densityScale
		end
	end
end

function SceneC.Suspend(self)
	State.Indoor = 0
	State.IndoorTarget = 0
	State.Light = 0
	State.NearLightTarget = 0
	State.Glare = 0
	State.EyeExposure = 0
	State.RTBounce = 0
	State.SunBlocked = false
end

SceneC.Shutdown = SceneC.Suspend

-- #21 SCAN CONTROLLER (time-sliced world pass) -----------------------------------------
local ScanC = register({ name = "ScanController" })
C.Scan = ScanC
ScanC.lights = {}
ScanC.job = nil
ScanC.lastPos = nil
ScanC.lastKey = nil
ScanC.stats = { jobs = 0, lastParts = 0, lastMs = 0 }

local FOLIAGE = { [M.Grass] = true, [M.LeafyGrass] = true }
local URBAN = { [M.Concrete] = true, [M.Metal] = true, [M.Asphalt] = true, [M.Glass] = true, [M.Pavement] = true,
	[M.DiamondPlate] = true, [M.Brick] = true, [M.Cobblestone] = true, [M.CorrodedMetal] = true }

function ScanC.Init(self)
	self.params = OverlapParams.new()
	self.params.FilterType = Enum.RaycastFilterType.Exclude
	self.ok = true
end

function ScanC.invalidate() ScanC.lastPos = nil end

local function needsScan()
	return E.pbr or E.shadow or E.water or E.smoke or E.wet or E.eye or E.scene or E.foliage
end

-- Called from the scheduler thread; only creates the job (one spatial query).
function ScanC.begin()
	local self = ScanC
	if self.job or not needsScan() then return end
	local cam = Workspace.CurrentCamera
	if not cam then return end
	local pos = cam.CFrame.Position
	local key = tostring(CONFIG.Quality) .. ":" .. tostring(E.level)
	local now = os.clock()
	if self.lastPos and self.lastKey == key and (pos - self.lastPos).Magnitude < 12
		and now - (self.lastAt or 0) < 10 then return end -- refresh catches streamed-in parts
	self.lastPos, self.lastKey, self.lastAt = pos, key, now
	local ch = getChar()
	self.params.FilterDescendantsInstances = ch and { ch } or {}
	self.params.MaxParts = E.maxParts
	local ok, parts = pcall(function() return Workspace:GetPartBoundsInRadius(pos, E.scanRadius, self.params) end)
	if not ok or type(parts) ~= "table" then return end
	-- A capped query returns an arbitrary subset, so on busy maps fetch the near field first.
	if #parts >= E.maxParts then
		self.params.MaxParts = math.floor(E.maxParts * 0.6)
		local okN, near = pcall(function() return Workspace:GetPartBoundsInRadius(pos, E.scanRadius * 0.3, self.params) end)
		if okN and type(near) == "table" then
			local seen, merged = {}, {}
			for _, list in ipairs({ near, parts }) do
				for _, p in ipairs(list) do
					if #merged < E.maxParts and not seen[p] then seen[p] = true; merged[#merged + 1] = p end
				end
			end
			parts = merged
		end
	end
	ShadowC.recount()
	self.job = { parts = parts, i = 1, pos = pos, t0 = os.clock(), cpu = 0, lights = {}, cands = {},
		counts = { total = 0, foliage = 0, urban = 0, sand = 0, snow = 0 }, near = E.scanRadius * 0.55 }
end

local function processChildren(parent, job, tier)
	for _, child in ipairs(parent:GetChildren()) do
		if child:IsA("Light") then
			if #job.lights < 80 then job.lights[#job.lights + 1] = child end
			if tier == 1 and E.shadow then ShadowC.boostLight(child) end
		elseif child:IsA("Smoke") then
			if E.smoke then SmokeC.register(child) end
		elseif child:IsA("Attachment") then
			for _, sub in ipairs(child:GetChildren()) do
				if sub:IsA("Light") then
					if #job.lights < 80 then job.lights[#job.lights + 1] = sub end
					if tier == 1 and E.shadow then ShadowC.boostLight(sub) end
				elseif sub:IsA("Smoke") and E.smoke then
					SmokeC.register(sub)
				end
			end
		end
	end
end

-- Called every frame: processes parts until the time budget is spent.
function ScanC.pump(budget)
	local job = ScanC.job
	if not job then return end
	local t = os.clock()
	local parts = job.parts
	while job.i <= #parts and (os.clock() - t) < budget do
		local part = parts[job.i]
		job.i = job.i + 1
		if part and part.Parent and part:IsA("BasePart") and not part:IsA("Terrain") and not inCharacter(part) then
			local dist = (part.Position - job.pos).Magnitude
			local tier = dist < job.near and 1 or 2
			local c = job.counts
			c.total = c.total + 1
			local m = part.Material
			if FOLIAGE[m] then c.foliage = c.foliage + 1
			elseif URBAN[m] then c.urban = c.urban + 1
			elseif m == M.Sand or m == M.Sandstone then c.sand = c.sand + 1
			elseif m == M.Snow or m == M.Ice or m == M.Glacier then c.snow = c.snow + 1 end
			if E.shadow and tier == 1 then ShadowC.processPart(part) end
			if E.water then WaterC.detect(part) end
			if E.pbr and not WaterC.parts[part] then MatC.process(part, tier) end
			if E.foliage and tier == 1 then C.Foliage.register(part) end
			if E.water then
				if #job.cands < 120 and WaterC.isProximityCandidate(part) then job.cands[#job.cands + 1] = part end
			end
			processChildren(part, job, tier)
		end
	end
	job.cpu = job.cpu + (os.clock() - t)
	if job.i > #parts then
		ScanC.lights = job.lights
		WaterC.proximity(job.cands)
		WaterC.rebuildCache()
		SceneC.onScan(job.counts)
		ScanC.stats.jobs = ScanC.stats.jobs + 1
		ScanC.stats.lastParts = #parts
		ScanC.stats.lastMs = job.cpu * 1000
		Perf.noteScan(job.cpu * 1000, #parts)
		ScanC.job = nil
	end
end

function ScanC.Shutdown(self)
	self.job = nil
	self.lights = {}
end
ScanC.Suspend = ScanC.Shutdown

-- #21b SIMULATED RAY TRACING -------------------------------------------------------
-- Not hardware ray tracing and not true screen-space reflection (scripts cannot read the frame).
-- A few CPU raycasts through screen points find surfaces; from those we derive
--   1) reflections: the mirror point of the sun / nearby lights on flat glossy surfaces,
--   2) colour bleeding from sunlit surfaces, 3) a crevice-occlusion estimate.
do
local WET_HIT = { [M.Concrete] = true, [M.Asphalt] = true, [M.Slate] = true, [M.Cobblestone] = true,
	[M.Pavement] = true, [M.Brick] = true }
local RT = register({ name = "SimRayTracing" })
C.RT = RT
RT.planes, RT.pool, RT.slots = {}, {}, {}
RT.visibleCount = 0

local SCREEN = { { 0.5, 0.62 }, { 0.3, 0.75 }, { 0.7, 0.75 }, { 0.5, 0.88 }, { 0.15, 0.6 }, { 0.85, 0.6 },
	{ 0.4, 0.55 }, { 0.6, 0.55 }, { 0.2, 0.9 }, { 0.8, 0.9 }, { 0.5, 0.45 }, { 0.3, 0.4 }, { 0.7, 0.4 },
	{ 0.1, 0.8 }, { 0.9, 0.8 }, { 0.5, 0.72 } }
local GLOSS = { [M.Water] = 1, [M.Glass] = 0.55, [M.Ice] = 0.6, [M.Metal] = 0.45, [M.Foil] = 0.6,
	[M.DiamondPlate] = 0.35, [M.Marble] = 0.3, [M.Granite] = 0.18 }

function RT.Init(self)
	self.params = RaycastParams.new()
	self.params.FilterType = Enum.RaycastFilterType.Exclude
	self.acc, self.cursor = 0, 0
	self.gi, self.giW, self.occ, self.samples = Vector3.new(0, 0, 0), 0, 0, 0
	State.GIColor, State.GIAmount, State.Occlusion = nil, 0, 0
	self.ok = true
end

local function cast(origin, dir)
	return Workspace:Raycast(origin, dir, RT.params)
end

local function glossOf(hit)
	local inst = hit.Instance
	if C.Water.parts[inst] then return 1 end
	local g = GLOSS[hit.Material] or 0
	if inst ~= Terrain and inst:IsA("BasePart") then
		if inst.Transparency >= 0.95 then return 0 end
		g = math.max(g, clamp(inst.Reflectance * 2, 0, 0.7))
	end
	if WET_HIT[hit.Material] then g = math.max(g, clamp(C.Weather.cur.wet or 0, 0, 1) * 0.5) end
	return g
end

local function surfaceColor(hit)
	if hit.Instance == Terrain then
		local ok, c = pcall(function() return Terrain:GetMaterialColor(hit.Material) end)
		return ok and c or nil
	end
	return hit.Instance.Color
end

local JITTER = { { 0, 0 }, { 0.04, 0.025 }, { -0.04, 0.015 }, { 0.02, -0.03 } }

function RT.sample(cam, sun, rays)
	local vp = cam.ViewportSize
	for _ = 1, rays or E.rtRays do
		RT.cursor = RT.cursor % #SCREEN + 1
		local s = SCREEN[RT.cursor]
		if RT.cursor == 1 then RT.pass = ((RT.pass or 0) + 1) % #JITTER end
		local j = E.boost and E.boost.jitter and JITTER[(RT.pass or 0) + 1] or JITTER[1]
		local ray = cam:ViewportPointToRay(vp.X * (s[1] + j[1]), vp.Y * (s[2] + j[2]))
		local hit = cast(ray.Origin, ray.Direction * 180)
		if hit then
			local n, p = hit.Normal, hit.Position
			local g = glossOf(hit)
			if g > 0.12 and n.Y > 0.96 then
				-- one entry per 8x8 stud cell and height, so the list stays stable between ticks
				local key = math.floor(p.X / 8) .. ":" .. math.floor(p.Y * 2 + 0.5) .. ":" .. math.floor(p.Z / 8)
				local pl = RT.planes[key]
				if pl then
					pl.y, pl.gloss, pl.pos, pl.t = p.Y, g, p, os.clock()
				else
					RT.planes[key] = { y = p.Y, gloss = g, pos = p, t = os.clock(), key = key, d = 0 }
				end
			end
			local lift = p + n * 0.15
			if sun.Y > 0.05 and n:Dot(sun) > 0.1 and not cast(lift, sun * 300) then
				local c = surfaceColor(hit)
				if c then
					local w = n:Dot(sun)
					RT.gi = RT.gi + Vector3.new(c.R, c.G, c.B) * w
					RT.giW = RT.giW + w
				end
			end
			local side = n:Cross(math.abs(n.Y) < 0.9 and Vector3.new(0, 1, 0) or Vector3.new(1, 0, 0)).Unit
			if cast(lift, (n + side).Unit * 3) then RT.occ = RT.occ + 1 end
			RT.samples = RT.samples + 1
		end
	end
	if RT.samples >= 16 then
		if RT.giW > 0 then
			local v = RT.gi / RT.giW
			local c = Color3.new(clamp(v.X, 0, 1), clamp(v.Y, 0, 1), clamp(v.Z, 0, 1))
			State.GIColor = State.GIColor and State.GIColor:Lerp(c, 0.35) or c
		end
		State.GIAmount = lerp(State.GIAmount, clamp(RT.giW / RT.samples * 2, 0, 1), 0.35)
		State.Occlusion = lerp(State.Occlusion, RT.occ / RT.samples, 0.35)
		RT.gi, RT.giW, RT.occ, RT.samples = Vector3.new(0, 0, 0), 0, 0, 0
	end
end

-- Returns the reflection point if it is really visible on the surface and the source is unobstructed.
local function verify(camPos, point, toSource, reach)
	local to = point - camPos
	if to.Magnitude < 4 or to.Magnitude > 160 then return false end
	local hit = cast(camPos, to.Unit * (to.Magnitude + 2))
	if not hit or (hit.Position - point).Magnitude > 2 or glossOf(hit) <= 0.12 then return false end
	return cast(hit.Position + Vector3.new(0, 0.2, 0), toSource * reach) == nil
end

local function mark(key, point, color, alpha, width, length)
	local s = RT.slots[key]
	if not s then
		s = { key = key, a = 0, hits = 0, pos = point }
		RT.slots[key] = s
	end
	s.hits = math.min(s.hits + 1, 4)
	s.miss = 0
	s.target, s.color, s.alpha, s.w, s.l = point, color, alpha, width, length
	s.seen = true
end

RT.planeList, RT.usedHeight = {}, {}
function RT.nearer(a, b) return a.d < b.d end

function RT.solve(cam, sun)
	local camPos = cam.CFrame.Position
	for _, s in pairs(RT.slots) do s.seen = false end
	local now, planes = os.clock(), RT.planeList
	local usedHeight = RT.usedHeight
	table.clear(planes)
	for key, pl in pairs(RT.planes) do
		if now - pl.t > (E.boost and E.boost.planeLife or 4) or (pl.pos - camPos).Magnitude > 170 then
			RT.planes[key] = nil
		elseif camPos.Y > pl.y + 0.5 then
			pl.d = (pl.pos - camPos).Magnitude
			planes[#planes + 1] = pl
		end
	end
	table.sort(planes, RT.nearer)

	local budget, count = E.glints * 2, 0
	table.clear(usedHeight)
	-- sun or moon: one streak per distinct surface height
	local body = sun.Y > 0 and sun or -sun
	local bodyColor = sun.Y > 0 and (State.Cur.S or rgb(255, 240, 215)) or rgb(170, 190, 235)
	if body.Y > 0.03 and State.IndoorTarget < 0.6 then
		for _, e in ipairs(planes) do
			local y = math.floor(e.y + 0.5)
			if not usedHeight[y] and count < E.glints and budget > 0 then
				usedHeight[y] = true
				local t = (camPos.Y - e.y) / body.Y
				local point = camPos + Vector3.new(body.X, -body.Y, body.Z) * t
				budget = budget - 1
				if verify(camPos, point, body, 500) then
					count = count + 1
					local low = 1 - clamp(body.Y, 0, 0.8)
					local dim = (sun.Y > 0 and 0.75 or 0.4) * (1 - clamp(C.Weather.cur.rain or 0, 0, 1) * 0.7)
					mark("sun:" .. y, point, bodyColor, e.gloss * dim, 2.5 + t * 0.02, 5 + low * low * 26)
				end
			end
		end
	end
	-- local lights: mirror the light through the surface plane
	local lights = C.Scan.lights
	for i = 1, #lights do
		if count >= E.glints or budget <= 0 then break end
		local l = lights[i]
		local parent = l.Parent
		local lp = parent and ((parent:IsA("Attachment") and parent.WorldPosition) or (parent:IsA("BasePart") and parent.Position))
		if lp and l.Enabled and (lp - camPos).Magnitude < 120 then
			for _, e in ipairs(planes) do
				local h = e.y
				if lp.Y > h + 0.5 then
					local mirrored = Vector3.new(lp.X, 2 * h - lp.Y, lp.Z)
					local t = (camPos.Y - h) / (camPos.Y - mirrored.Y)
					local point = camPos + (mirrored - camPos) * t
					if math.abs(point.X - e.pos.X) < 14 and math.abs(point.Z - e.pos.Z) < 14 then
						local to = lp - point
						budget = budget - 1
						if to.Magnitude < l.Range * 2.5 and verify(camPos, point, to.Unit, math.max(to.Magnitude - 1.5, 0)) then
							count = count + 1
							local a = e.gloss * clamp(l.Brightness / 3, 0.2, 1) * (1 - 0.6 * clamp(State.DayF, 0, 1))
							mark(l, point, l.Color, a, 0.8 + l.Range * 0.02, 2.5 + l.Range * 0.08)
						end
						break
					end
				end
			end
		end
	end
	for key, s in pairs(RT.slots) do
		if not s.seen then
			s.miss = (s.miss or 0) + 1
			if s.miss >= 3 then s.alpha, s.hits = 0, 0 end -- hysteresis stops flicker
		end
	end
end

local function newGlint()
	local cam = Workspace.CurrentCamera
	if not RT.folder or not RT.folder.Parent then
		RT.folder = make("Folder", { Name = "ON_Reflections" }, cam)
		if not RT.folder then return nil end
	end
	local part = make("Part", { Name = "Glint", Anchored = true, CanCollide = false, CanQuery = false, CanTouch = false,
		CastShadow = false, Transparency = 1, Size = Vector3.new(1, 0.05, 1) }, RT.folder)
	if not part then return nil end
	local gui = make("SurfaceGui", { Face = Enum.NormalId.Top, LightInfluence = 0, Brightness = 1.4,
		SizingMode = Enum.SurfaceGuiSizingMode.FixedSize, CanvasSize = Vector2.new(64, 256) }, part)
	local layers, grads = {}, {}
	-- three nested soft bars give feathered sides without any image asset
	for i, w in ipairs({ 0.9, 0.55, 0.22 }) do
		local f = make("Frame", { Size = UDim2.fromScale(w, 1), Position = UDim2.fromScale(0.5, 0.5),
			AnchorPoint = Vector2.new(0.5, 0.5), BorderSizePixel = 0, BackgroundTransparency = 1 }, gui)
		make("UICorner", { CornerRadius = UDim.new(1, 0) }, f)
		grads[i] = make("UIGradient", { Rotation = 90, Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.5, 0), NumberSequenceKeypoint.new(1, 1) }) }, f)
		layers[i] = f
	end
	return { part = part, layers = layers }
end

local function release(s)
	if s.glint then
		s.glint.part.Transparency = 1
		for _, f in ipairs(s.glint.layers) do f.BackgroundTransparency = 1 end
		s.glint.alpha = nil -- the next owner must rewrite transparency
		RT.pool[#RT.pool + 1] = s.glint
		s.glint = nil
	end
end

function RT.draw(cam, dt)
	local camPos = cam.CFrame.Position
	local n = 0
	for key, s in pairs(RT.slots) do
		local want = (s.hits >= 2 and s.alpha or 0) * clamp(CONFIG.ReflectionStrength, 0, 1.5)
		local dist = (s.target - camPos).Magnitude
		want = want * clamp((160 - dist) / 50, 0, 1) * (1 - clamp(State.Underwater, 0, 1))
		s.a = lerp(s.a, want, smooth(dt, 5))
		s.pos = s.pos:Lerp(s.target, smooth(dt, 12))
		if s.a < 0.01 then
			release(s)
			if want <= 0 and s.alpha <= 0 then RT.slots[key] = nil end
		else
			if not s.glint or not s.glint.part.Parent then
				s.glint = nil
				while #RT.pool > 0 and not s.glint do
					local g = table.remove(RT.pool)
					if g.part.Parent then s.glint = g end
				end
				if not s.glint and n < E.glints then s.glint = newGlint() end
			end
			if s.glint and n < E.glints then
				n = n + 1
				local g = s.glint
				local flat = Vector3.new(camPos.X - s.pos.X, 0, camPos.Z - s.pos.Z)
				if flat.Magnitude > 0.1 then
					local p = s.pos + Vector3.new(0, 0.08, 0)
					local dir = flat.Unit
					if not g.at or (p - g.at).Magnitude > 0.005 or dir:Dot(g.dir) < 0.999999 then
						g.at, g.dir = p, dir
						g.part.CFrame = CFrame.lookAt(p, p + flat)
					end
				end
				if g.w ~= s.w or g.l ~= s.l then
					g.w, g.l = s.w, s.l
					g.part.Size = Vector3.new(s.w, 0.05, s.l)
				end
				local recolor = g.color ~= s.color
				local refade = not g.alpha or math.abs(g.alpha - s.a) > 0.002
				if recolor or refade then
					g.color = s.color
					if refade then g.alpha = s.a end
					for i, f in ipairs(g.layers) do
						if recolor then f.BackgroundColor3 = s.color end
						if refade then f.BackgroundTransparency = clamp(1 - s.a * (0.18 + i * 0.12), 0, 1) end
					end
				end
			else
				release(s)
			end
		end
	end
	RT.visibleCount = n
end

function RT.clear()
	RT.planes, RT.slots, RT.pool = {}, {}, {}
	table.clear(RT.planeList)
	RT.pending, RT.filterCam, RT.filterChar = 0, false, false
	if RT.folder then Res.destroy(RT.folder) end
	RT.folder = nil
	RT.visibleCount = 0
	State.GIAmount, State.Occlusion, State.GIColor = 0, 0, nil
end

function RT.Update(self, dt)
	local cam = Workspace.CurrentCamera
	if not cam then return end
	if E.rtRays <= 0 then
		if next(self.slots) or self.folder or State.GIColor then self.clear() end
		return
	end
	self.acc = self.acc + dt
	local due = self.acc >= 0.1
	if due then
		self.acc = 0
		self.pending = E.rtRays -- same rays per tick as before, spread over frames
	end
	local pending = math.min(self.pending or 0, E.rtRays)
	if due or pending > 0 then
		local character = getChar()
		if cam ~= self.filterCam or character ~= self.filterChar then
			self.filterCam, self.filterChar = cam, character
			self.params.FilterDescendantsInstances = { cam, character }
		end
		local sun = Lighting:GetSunDirection()
		if pending > 0 then
			local rays = math.min(pending, math.max(1, math.ceil(E.rtRays * dt / 0.1)))
			self.pending = pending - rays
			self.sample(cam, sun, rays)
		end
		if due then
			if E.glints > 0 then self.solve(cam, sun) else
				for _, s in pairs(self.slots) do s.alpha = 0 end
			end
		end
	end
	self.draw(cam, dt)
end

RT.Suspend = RT.clear
RT.Shutdown = RT.clear
end

-- #21c FOLIAGE LIGHT -----------------------------------------------------------------
-- Approximate translucency: nearby leaf parts warm and brighten when the sun is behind them.
-- Only Color is changed (originals restored). Geometry is never moved or added.
do
local Fol = register({ name = "FoliageController" })
C.Foliage = Fol
Fol.base, Fol.list = weakTable(), {}
local LEAF_WORDS = { "leaf", "leave", "foliage", "bush", "hedge", "shrub" }

function Fol.Init(self) self.i, self.acc = 1, 0; self.ok = true end

function Fol.register(part)
	if Fol.base[part] or #Fol.list >= (E.boost and E.boost.foliageCap or 400) or part.Transparency >= 0.9 then return end
	local leaf = part.Material == M.LeafyGrass
	if not leaf and part.Material == M.Grass then
		local n = normName(part.Name)
		for _, w in ipairs(LEAF_WORDS) do
			if hasWord(n, w) then leaf = true; break end
		end
	end
	if not leaf then return end
	local p = part.Position
	-- deterministic per-part variation so a canopy is not one flat colour
	local v = math.sin(p.X * 12.9898 + p.Y * 4.1414 + p.Z * 78.233) * 0.5
	Fol.base[part] = { color = part.Color, vary = v, k = -1 }
	Fol.list[#Fol.list + 1] = part
end

function Fol.revert()
	for part, o in pairs(Fol.base) do
		if part.Parent then part.Color = o.color end
	end
	Fol.base, Fol.list, Fol.i = weakTable(), {}, 1
	Fol.seenPos = nil
end

function Fol.Update(self, dt)
	if not E.foliage then
		if #self.list > 0 then self.revert() end
		return
	end
	local cam = Workspace.CurrentCamera
	if not cam or #self.list == 0 then return end
	local sun = Lighting:GetSunDirection()
	local camPos = cam.CFrame.Position
	local day = clamp(State.DayF, 0, 1)
	local strength = clamp(CONFIG.FoliageStrength, 0, 2)
	local batch = E.boost and E.boost.foliageBatch or 12
	local steps = E.boost and E.boost.foliageSteps or 20
	-- After one full pass with a still camera and sun, idle. A one-second
	-- refresh still catches parts that move on their own.
	local now = os.clock()
	if not self.seenPos or (camPos - self.seenPos).Magnitude > 0.5 or sun:Dot(self.seenSun) < 0.99999
		or math.abs(day - self.seenDay) > 0.01 or strength ~= self.seenStrength or steps ~= self.seenSteps
		or #self.list ~= self.seenCount or now - self.seenAt >= 1 then
		self.seenPos, self.seenSun, self.seenDay = camPos, sun, day
		self.seenStrength, self.seenSteps, self.seenCount, self.seenAt = strength, steps, #self.list, now
		self.remaining = #self.list
	end
	if self.remaining <= 0 then return end
	local visits = math.min(batch, #self.list)
	self.remaining = self.remaining - visits
	for _ = 1, visits do
		if self.i > #self.list then self.i = 1 end
		local part = self.list[self.i]
		local o = part and self.base[part]
		if not o or not part.Parent then
			table.remove(self.list, self.i)
			if #self.list == 0 then break end
		else
			local to = part.Position - camPos
			local back = to.Magnitude > 0.1 and clamp(to.Unit:Dot(sun), 0, 1) or 0
			local k = math.floor(back * back * back * day * strength * steps + 0.5) / steps
			if k ~= o.k then
				o.k = k
				local h, s, v = o.color:ToHSV()
				local varied = Color3.fromHSV((h + o.vary * 0.02) % 1, s, clamp(v * (1 + o.vary * 0.10), 0, 1))
				part.Color = varied:Lerp(rgb(190, 214, 96), clamp(k * 0.28, 0, 0.45))
			end
			self.i = self.i + 1
		end
	end
end

Fol.Suspend = Fol.revert
Fol.Shutdown = Fol.revert
end

-- #21d CHARACTER SHADOWS ---------------------------------------------------------------
-- Keeps real engine shadows enabled on character parts (R6, R15, accessories, respawns).
-- A one-second sweep needs no per-character connections, so nothing can leak or duplicate.
do
local CS = register({ name = "CharacterShadows" })
C.CharShadow = CS
CS.orig = weakTable()

function CS.Init(self) self.acc = 1; self.ok = true end

function CS.revert()
	for part, v in pairs(CS.orig) do
		if part.Parent then part.CastShadow = v end
	end
	CS.orig = weakTable()
end

function CS.Update(self, dt)
	self.acc = self.acc + dt
	if self.acc < 1 then return end
	self.acc = 0
	if not CONFIG.EnableCharacterShadows then
		self.revert()
		return
	end
	if CONFIG.EnableEngineHooks and currentPreset().globalShadows and not Lighting.GlobalShadows then
		Lighting.GlobalShadows = true -- the game or another script switched it off
	end
	for _, player in ipairs(Players:GetPlayers()) do
		local char = player.Character
		if char then
			for _, d in ipairs(char:GetDescendants()) do
				if d:IsA("BasePart") and d.Name ~= "HumanoidRootPart" and d.Transparency < 0.9 and not d.CastShadow then
					if self.orig[d] == nil then self.orig[d] = false end
					d.CastShadow = true
				end
			end
		end
	end
end

CS.Suspend = CS.revert
CS.Shutdown = CS.revert
end


-- #22 CAMERA + CHARACTER CONTROLLER
-- FOV / ROLL / SHAKE / FLASHLIGHT / PHOTO / HAPTICS / RAGDOLL
-- V26.1 APEX - TARGETED STABILITY UPDATE

local CamC = register({ name = "CameraController" })
C.Camera = CamC
CamC.extraExp, CamC.extraVig = 0, 0

local CoreGuiTypes = {
	Enum.CoreGuiType.PlayerList,
	Enum.CoreGuiType.Health,
	Enum.CoreGuiType.Backpack,
	Enum.CoreGuiType.Chat,
	Enum.CoreGuiType.EmotesMenu
}

function CamC.Init(self)
	local cam = Workspace.CurrentCamera

	self.origFov = cam and cam.FieldOfView or 70
	self.lastCamera = cam
	self.fovTouched = false

	self.movePhase = 0
	self.shakeAmp = 0
	self.gazePhase = 0
	self.blink = 0
	self.lastVibrate = 0

	self.coreOrig = {}
	self.photoApplied = false

	self.flashPart = nil
	self.flashLight = nil

	self.ok = true
end

function CamC.refreshCamera(self, cam)
	if self.lastCamera == cam then return end

	if self.lastCamera and self.fovTouched then
		pcall(function()
			self.lastCamera.FieldOfView = self.origFov
		end)
	end

	self.lastCamera = cam
	self.origFov = cam and cam.FieldOfView or 70
	self.fovTouched = false
end

function CamC.triggerBlink(strength)
	if not CONFIG.EnableTransitionBlink then return end

	CamC.blink = math.max(
		CamC.blink,
		clamp(strength or 0.35, 0.05, 0.75)
	)
end

function CamC.setPhotoMode(on)
	local self = CamC
	on = on == true

	CONFIG.EnablePhotoMode = on

	if on and not self.photoApplied then
		self.photoApplied = true
		table.clear(self.coreOrig)

		for _, g in ipairs(CoreGuiTypes) do
			local success, previous = pcall(function()
				return StarterGui:GetCoreGuiEnabled(g)
			end)

			if success then
				self.coreOrig[g] = previous

				pcall(function()
					StarterGui:SetCoreGuiEnabled(g, false)
				end)
			end
		end

	elseif not on and self.photoApplied then
		self.photoApplied = false

		for g, was in pairs(self.coreOrig) do
			pcall(function()
				StarterGui:SetCoreGuiEnabled(g, was)
			end)
		end

		table.clear(self.coreOrig)
	end
end

function CamC.stopHaptics()
	pcall(function()
		for _, input in ipairs({
			Enum.UserInputType.Touch,
			Enum.UserInputType.Gamepad1
		}) do
			if HapticService:IsVibrationSupported(input) then
				for _, motor in ipairs({
					Enum.VibrationMotor.Small,
					Enum.VibrationMotor.Medium,
					Enum.VibrationMotor.Large
				}) do
					pcall(function()
						HapticService:SetMotor(input, motor, 0)
					end)
				end
			end
		end
	end)
end

function CamC.vibrate(strength)
	local self = CamC

	if not CONFIG.EnableRunVibrate then return end

	local now = os.clock()
	local cooldown = math.max(CONFIG.RunVibrateCooldown or 0.15, 0)

	if now - self.lastVibrate < cooldown then return end
	self.lastVibrate = now

	local power = clamp(strength or 0.22, 0.05, 0.4)

	pcall(function()
		local input = UserInputService.TouchEnabled
			and Enum.UserInputType.Touch
			or Enum.UserInputType.Gamepad1

		if not HapticService:IsVibrationSupported(input) then return end

		local motor = input == Enum.UserInputType.Touch
			and Enum.VibrationMotor.Small
			or Enum.VibrationMotor.Large

		HapticService:SetMotor(input, motor, power)

		Res.delay(0.05, function()
			pcall(function()
				HapticService:SetMotor(input, motor, 0)
			end)
		end)
	end)
end

local function isFirstPerson(cam)
	local success, result = pcall(function()
		return (cam.Focus.Position - cam.CFrame.Position).Magnitude < 1.6
	end)

	return success and result or false
end

function CamC.updateFlashlight(cam)
	local self = CamC

	local want =
		CONFIG.EnableFlashlight
		and State.FlashlightOn
		and E.visible

	if not want then
		local light = self.flashLight
		if light and light.Enabled then
			pcall(PostC.setProperty, light, "Enabled", false)
		end
		return
	end

	if not self.flashPart or not self.flashPart.Parent then
		self.flashPart = make("Part", {
			Name = "ON_Flashlight",
			Anchored = true,
			CanCollide = false,
			CanQuery = false,
			CanTouch = false,
			CastShadow = false,
			Transparency = 1,
			Size = Vector3.new(0.2, 0.2, 0.2)
		})

		if self.flashPart then
			self.flashLight = make("SpotLight", {
				Face = Enum.NormalId.Front,
				Angle = 62,
				Range = 64,
				Brightness = 6,
				Shadows = true,
				Enabled = false
			}, self.flashPart)
		end
	end

	if self.flashPart and self.flashLight then
		pcall(CamC.placeFlashlight, self.flashPart, self.flashLight, cam)
	end
end

function CamC.placeFlashlight(part, light, cam)
	if part.Parent ~= cam then
		part.Parent = cam
	end

	local cf = cam.CFrame * CFrame.new(0.9, -0.7, -0.5)
	if part.CFrame ~= cf then part.CFrame = cf end

	local entry = FLASHLIGHT_TINTS[CONFIG.FlashlightTintIndex] or FLASHLIGHT_TINTS[1]
	if entry and light.Color ~= entry.color then
		light.Color = entry.color
	end

	if not light.Enabled then light.Enabled = true end
end

-- Camera update runs after Roblox's default camera controller.
function CamC.Step(dt)
	local self = CamC

	if not Res.alive then return end

	local cam = Workspace.CurrentCamera
	if not cam then return end

	self.refreshCamera(self, cam)

	safe("flashlight", self.updateFlashlight, cam)

	if not CONFIG.VisualsEnabled then
		self.extraExp, self.extraVig = 0, 0
		self.shakeAmp = 0
		return
	end

	-- FOV control.
	if CONFIG.FOVOverride then
		self.fovTouched = true

		local target = clamp(CONFIG.CustomFOV, 40, 120)

		if math.abs(cam.FieldOfView - target) > 0.05 then
			cam.FieldOfView = lerp(
				cam.FieldOfView,
				target,
				smooth(dt, 12)
			)
		end

	elseif self.fovTouched then
		self.fovTouched = false

		pcall(function()
			cam.FieldOfView = self.origFov
		end)
	end

	local rollRad = math.rad(
		clamp(CONFIG.CameraRollDeg, -45, 45)
	)

	local hum = getHumanoid()
	local canBob =
		CONFIG.EnableWalkShake
		and hum
		and hum.Health > 0
		and isFirstPerson(cam)

	local cf = cam.CFrame
	local changed = false

	if canBob then
		local rootPart = getRoot()

		local vel = rootPart
			and rootPart.AssemblyLinearVelocity
			or Vector3.zero

		local horizontalSpeed =
			Vector3.new(vel.X, 0, vel.Z).Magnitude

		local speed = math.max(
			horizontalSpeed,
			hum.MoveDirection.Magnitude * hum.WalkSpeed
		)

		local walking =
			hum.MoveDirection.Magnitude > 0.08
			and speed > 1.5

		local running =
			walking
			and (
				speed > math.max(hum.WalkSpeed * 1.2, 18.5)
				or speed > 20
			)

		local targetAmplitude, frequency = 0, 8.5

		if running then
			targetAmplitude = CONFIG.RunShakeAmount
			frequency = 13.5
		elseif walking then
			targetAmplitude = CONFIG.WalkShakeAmount
		end

		self.shakeAmp = lerp(
			self.shakeAmp,
			targetAmplitude,
			smooth(dt, 10)
		)

		if walking then
			self.movePhase =
				(self.movePhase + dt * frequency) % (math.pi * 2)
		end

		if self.shakeAmp > 0.001 then
			local wave = math.sin(self.movePhase)

			cf = cf
				* CFrame.new(
					math.cos(self.movePhase * 0.5)
						* self.shakeAmp * 0.65,
					math.abs(wave) * self.shakeAmp,
					0
				)
				* CFrame.Angles(
					0,
					0,
					math.sin(self.movePhase * 0.5)
						* self.shakeAmp * 0.035
				)

			changed = true

			if running and math.abs(wave) > 0.9 then
				self.vibrate(0.22)
			end
		end
	else
		self.shakeAmp = lerp(
			self.shakeAmp,
			0,
			smooth(dt, 10)
		)
	end

	if math.abs(rollRad) > 0.0005 then
		cf = cf * CFrame.Angles(0, 0, rollRad)
		changed = true
	end

	-- Eye realism.
	local ex, ev = 0, 0

	if CONFIG.EnableEyeRealism then
		local dayF = clamp(State.DayF, 0, 1)
		local indoor = clamp(State.Indoor, 0, 1)

		local dim = clamp(
			(1 - dayF * 0.7) * 0.6
				+ indoor * 0.55
				- clamp(State.Light, 0, 1) * 0.25,
			0,
			1
		)

		local pupil =
			lerp(-0.08, 0.22, dim)
			- clamp(State.Glare, 0, 1) * 0.14

		self.blink = math.max(0, self.blink - dt * 2.4)

		ex = clamp(pupil - self.blink * 0.14, -0.25, 0.30)
		ev = clamp(self.blink * 0.16, 0, 0.30)

		local gazeRoot = getRoot()

		if CONFIG.EnableGazeSettle and gazeRoot then
			local velocity = gazeRoot.AssemblyLinearVelocity

			if Vector3.new(velocity.X, 0, velocity.Z).Magnitude < 1.2 then
				self.gazePhase =
					(self.gazePhase + dt * 0.9) % (math.pi * 2)

				cf = cf * CFrame.new(
					math.sin(self.gazePhase) * 0.006,
					math.cos(self.gazePhase * 0.7) * 0.005,
					0
				)

				changed = true
			end
		end
	else
		self.blink = 0
	end

	self.extraExp, self.extraVig = ex, ev

	if changed then
		cam.CFrame = cf
	end
end

function CamC.Suspend(self)
	self.stopHaptics()
	self.setPhotoMode(false)

	local cam = Workspace.CurrentCamera

	if cam and self.fovTouched then
		pcall(function()
			cam.FieldOfView = self.origFov
		end)
	end

	self.fovTouched = false
	State.FlashlightOn = false

	if self.flashLight then
		pcall(function()
			self.flashLight.Enabled = false
		end)
	end

	self.shakeAmp = 0
	self.extraExp, self.extraVig = 0, 0
end

function CamC.Shutdown(self)
	self.Suspend(self)

	Res.destroy(self.flashPart)

	self.flashPart = nil
	self.flashLight = nil
	self.lastCamera = nil
end

-- DEATH PRESENTATION
local Death = {
	conns = {},
	active = false,
	ragdolled = setmetatable({}, { __mode = "k" })
}

C.Death = Death

function Death.clear()
	for i = 1, #Death.conns do
		Res.disconnect(Death.conns[i])
	end

	table.clear(Death.conns)
end

function Death.ensureGui()
	if Death.gui and Death.gui.Parent then
		return true
	end

	local g = make("ScreenGui", {
		Name = "ON_Wasted_v26",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		DisplayOrder = 100,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	})

	if not g then return false end

	if not tryParent(g) then
		Res.destroy(g)
		return false
	end

	local bg = make("Frame", {
		Size = UDim2.fromScale(1, 1),
		BackgroundColor3 = Color3.new(0, 0, 0),
		BackgroundTransparency = 1,
		BorderSizePixel = 0,
		Visible = false,
		Active = false
	}, g)

	if not bg then
		Res.destroy(g)
		return false
	end

	local label = make("TextLabel", {
		Size = UDim2.new(1, 0, 0.22, 0),
		Position = UDim2.fromScale(0.5, 0.5),
		AnchorPoint = Vector2.new(0.5, 0.5),
		BackgroundTransparency = 1,
		Text = "(WASTED)",
		TextColor3 = rgb(215, 28, 36),
		TextTransparency = 1,
		TextScaled = true,
		Font = Enum.Font.GothamBlack
	}, bg)

	if not label then
		Res.destroy(g)
		return false
	end

	make("UITextSizeConstraint", {
		MaxTextSize = 84,
		MinTextSize = 28
	}, label)

	make("UIStroke", {
		Color = Color3.new(0, 0, 0),
		Thickness = 2,
		Transparency = 0.25
	}, label)

	Death.gui = g
	Death.bg = bg
	Death.label = label

	return true
end

function Death.hide()
	Death.active = false

	if Death.bg then
		pcall(function()
			Death.bg.Visible = false
			Death.bg.BackgroundTransparency = 1
		end)
	end

	if Death.label then
		pcall(function()
			Death.label.TextTransparency = 1
		end)
	end
end

function Death.show()
	if not CONFIG.EnableWastedScreen
		or not Res.alive
		or Death.active then
		return
	end

	if not Death.ensureGui() then return end
	if not Death.bg or not Death.label then return end

	Death.active = true
	Death.bg.Visible = true

	local t0 = os.clock()
	local bg = Death.bg
	local label = Death.label

	Res.spawn(function()
		while Death.active
			and Res.alive
			and bg
			and bg.Parent
			and label
			and label.Parent do

			local a = clamp(
				(os.clock() - t0) / 0.65,
				0,
				1
			)

			local e = 1 - (1 - a) ^ 3

			pcall(function()
				bg.BackgroundTransparency = lerp(1, 0.35, e)
				label.TextTransparency = lerp(1, 0, e)
			end)

			if a >= 1 then break end

			task.wait()
		end
	end)
end

-- RAGDOLL
function Death.ragdoll(char)
	if not CONFIG.EnableAutoRagdoll or not char or not char.Parent then
		return
	end

	if Death.ragdolled[char] then return end

	local hum = char:FindFirstChildOfClass("Humanoid")

	if not hum or hum.Health > 0 then return end

	Death.ragdolled[char] = true

	pcall(function()
		hum:ChangeState(Enum.HumanoidStateType.Physics)
		hum.PlatformStand = true
		hum.AutoRotate = false
	end)

	local root = char:FindFirstChild("HumanoidRootPart")

	local velocity = root
		and root:IsA("BasePart")
		and root.AssemblyLinearVelocity
		or Vector3.zero

	for _, d in ipairs(char:GetDescendants()) do
		if not char.Parent then break end

		if d:IsA("BasePart") and d.Name ~= "HumanoidRootPart" then
			pcall(function()
				d.CanCollide = true
				d.Massless = false
			end)

		elseif d:IsA("Motor6D") and d.Enabled then
			local p0, p1 = d.Part0, d.Part1

			if p0 and p1
				and p0:IsA("BasePart")
				and p1:IsA("BasePart")
				and p0.Parent
				and p1.Parent then

				local success = pcall(function()
					local a0 = make("Attachment", {
						Name = "ON_Ragdoll_A0",
						CFrame = d.C0
					}, p0)

					local a1 = make("Attachment", {
						Name = "ON_Ragdoll_A1",
						CFrame = d.C1
					}, p1)

					if not a0 or not a1 then
						Res.destroy(a0)
						Res.destroy(a1)
						return
					end

					local constraint = make("BallSocketConstraint", {
						Name = "ON_Ragdoll_Constraint",
						Attachment0 = a0,
						Attachment1 = a1,
						LimitsEnabled = true,
						TwistLimitsEnabled = true,
						MaxFrictionTorque = 8,
						UpperAngle = p1.Name == "Head" and 28 or 55,
						TwistLowerAngle = -35,
						TwistUpperAngle = 35
					}, p1)

					if constraint then
						d.Enabled = false
					else
						Res.destroy(a0)
						Res.destroy(a1)
					end
				end)

				if not success then
					-- Keep the remaining joints processing if one fails.
				end
			end
		end
	end

	if root and root:IsA("BasePart") and root.Parent then
		pcall(function()
			root.CanCollide = false

			if velocity.Magnitude > 2 then
				root.AssemblyLinearVelocity =
					velocity * 0.85 + Vector3.new(0, 2, 0)
			end
		end)
	end
end

function Death.bind(char)
	Death.clear()
	Death.hide()

	CamC.blink = 0

	if not char then return end

	local watched = setmetatable({}, { __mode = "k" })

	local function watch(hum)
		if not hum
			or not hum:IsA("Humanoid")
			or watched[hum] then
			return
		end

		watched[hum] = true

		local fired = false

		local function onDeath()
			if fired or not Res.alive then return end

			fired = true

			Death.show()
			Death.ragdoll(char)
		end

		if hum.Health <= 0 then
			onDeath()
		end

		Death.conns[#Death.conns + 1] =
			Res.connect(hum.Died, onDeath)

		Death.conns[#Death.conns + 1] =
			Res.connect(hum.HealthChanged, function(hp)
				if hp <= 0 then
					onDeath()
				end
			end)
	end

	local existing = char:FindFirstChildOfClass("Humanoid")

	if existing then
		watch(existing)
	end

	Death.conns[#Death.conns + 1] =
		Res.connect(char.ChildAdded, function(child)
			if child:IsA("Humanoid") then
				watch(child)
			end
		end)
end

function Death.shutdown()
	Death.clear()
	Death.hide()

	Res.destroy(Death.gui)

	Death.gui = nil
	Death.bg = nil
	Death.label = nil

	Death.ragdolled = setmetatable({}, { __mode = "k" })
end

end) -- P3_WRAP

-- #23 LIQUID GLASS UI 4.0  "APEX CONSOLE" ----------------------------------------------------------
-- Simulated glass: layered charcoal surfaces, hairline strokes and restrained accent light.
-- Roblox gives scripts no real background blur, so nothing here claims to blur the game behind it.
-- Icons are drawn from Frames, so there are no asset ids to load and no missing glyphs.
local UI = register({ name = "UIController" })
C.UI = UI
UI.open = false
UI.page = 1
UI.pos = Vector2.new(70, 150)
UI.refreshers = {}
UI.reflows = {} -- callbacks(contentWidth) run when the window size changes
UI.onUnload = nil -- assigned by the startup section

Boot.try("UIController definition", function()
	-- theme and component tables keep this block well under Luau's local register limit
	local T = {
		base = rgb(11, 12, 15), layer = rgb(19, 21, 26), card = rgb(28, 31, 38), raise = rgb(40, 44, 54),
		txt = rgb(237, 240, 245), sub = rgb(154, 162, 176), dim = rgb(108, 116, 131),
		acc = rgb(104, 204, 255), deep = rgb(36, 116, 184), off = rgb(56, 61, 73),
		good = rgb(112, 220, 164), warn = rgb(247, 196, 96), bad = rgb(255, 122, 122),
		white = rgb(255, 255, 255),
		font = Enum.Font.GothamMedium, bold = Enum.Font.GothamBold, mono = Enum.Font.RobotoMono,
		left = Enum.TextXAlignment.Left, right = Enum.TextXAlignment.Right, center = Enum.TextXAlignment.Center,
	}
	local W = {} -- reusable components
	local PAGES = { "Home", "Look", "World", "Cam", "Adv", "Log" }
	local SUBTITLES = { "Live engine telemetry", "Presets, grade and light", "Weather and environment",
		"Lens, camera and flashlight", "Diagnostics and configuration", "Engine event history" }

	local isFlag = {}
	for _, k in ipairs(FLAG_KEYS) do isFlag[k] = true end
	local CDEF = {}
	for _, e in ipairs(SCHEMA) do CDEF[e.key] = e end
	local TDEF = {}
	for _, e in ipairs(TSCHEMA) do TDEF[e.key] = e end

	-- spring engine -------------------------------------------------------------------
	-- Lazy-removal active list: a spring is queued once (flag) and dropped when settled.
	local active = {}
	local function newSpring(v, k, d, apply)
		return { v = v, vel = 0, target = v, k = k or 220, d = d or 24, apply = apply, queued = false }
	end
	local function springTo(s, target, snap)
		s.target = target
		if snap then
			s.v, s.vel = target, 0
			pcall(s.apply, target)
			return
		end
		if not s.queued then
			s.queued = true
			active[#active + 1] = s
		end
	end
	local function stepSprings(dt)
		dt = math.min(dt, 0.05)
		local i = 1
		while i <= #active do
			local s = active[i]
			s.vel = s.vel + (s.k * (s.target - s.v) - s.d * s.vel) * dt
			s.v = s.v + s.vel * dt
			local done = math.abs(s.target - s.v) < 0.0008 and math.abs(s.vel) < 0.004
			if done then s.v, s.vel = s.target, 0 end
			local ok = pcall(s.apply, s.v)
			if done or not ok then
				s.queued = false
				active[i] = active[#active]
				active[#active] = nil
			else
				i = i + 1
			end
		end
	end

	-- element helpers ---------------------------------------------------------------------
	local ord = 0
	local function nextOrder()
		ord = ord + 1
		return ord
	end
	local function corner(p, r) return make("UICorner", { CornerRadius = UDim.new(0, r) }, p) end
	local function stroke(p, color, transp, thickness)
		return make("UIStroke", { Color = color or T.white, Thickness = thickness or 1, Transparency = transp or 0.9,
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, p)
	end
	local function fade(p, rotation, a, b, c)
		local keys = { NumberSequenceKeypoint.new(0, a) }
		if c then
			keys[2] = NumberSequenceKeypoint.new(0.5, b)
			keys[3] = NumberSequenceKeypoint.new(1, c)
		else
			keys[2] = NumberSequenceKeypoint.new(1, b)
		end
		return make("UIGradient", { Rotation = rotation, Transparency = NumberSequence.new(keys) }, p)
	end
	-- lit top edge, dim bottom edge: the main "glass" cue
	local function glassStroke(p, transp)
		local s = stroke(p, T.white, transp or 0.7)
		if s then fade(s, 90, 0, 0.8) end
		return s
	end
	local function box(parent, props, radius)
		props.BorderSizePixel = 0
		local f = make("Frame", props, parent)
		if f and radius then corner(f, radius) end
		return f
	end
	local function label(parent, text, size, color, font, align)
		return make("TextLabel", { BackgroundTransparency = 1, BorderSizePixel = 0, Text = text, TextSize = size or 13,
			TextColor3 = color or T.txt, Font = font or T.font, TextXAlignment = align or T.left,
			TextTruncate = Enum.TextTruncate.AtEnd }, parent)
	end
	local function place(o, x, y, w, h)
		if o then o.Position, o.Size = UDim2.fromOffset(x, y), UDim2.new(1, w, 0, h) end
		return o
	end
	local function listLayout(p, pad, horizontal)
		return make("UIListLayout", { Padding = UDim.new(0, pad or 6), SortOrder = Enum.SortOrder.LayoutOrder,
			FillDirection = horizontal and Enum.FillDirection.Horizontal or Enum.FillDirection.Vertical }, p)
	end
	local function padding(p, l, r, t, b)
		return make("UIPadding", { PaddingLeft = UDim.new(0, l), PaddingRight = UDim.new(0, r),
			PaddingTop = UDim.new(0, t), PaddingBottom = UDim.new(0, b) }, p)
	end
	local function autoFrame(parent, order)
		return box(parent, { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
			BackgroundTransparency = 1, LayoutOrder = order or nextOrder() })
	end

	-- view helpers: write only on change, and hover only where there is a mouse -----------
	local function put(l, text, color)
		if not l then return end
		if l.Text ~= text then l.Text = text end
		if color and l.TextColor3 ~= color then l.TextColor3 = color end
	end
	local function hover(btn, frame, amount)
		if not btn or not frame or not UserInputService.MouseEnabled then return end
		local base = nil
		Res.connect(btn.MouseEnter, function()
			base = base or frame.BackgroundTransparency
			frame.BackgroundTransparency = base - (amount or 0.04)
		end)
		Res.connect(btn.MouseLeave, function()
			if base then frame.BackgroundTransparency = base end
		end)
	end
	-- full-size transparent button laid over a component
	local function hit(parent, fn, z)
		local b = make("TextButton", { Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, BorderSizePixel = 0,
			Text = "", AutoButtonColor = false, ZIndex = z or 4 }, parent)
		if b and fn then Res.connect(b.Activated, fn) end
		return b
	end
	local function topInset()
		local ok, inset = pcall(function() return game:GetService("GuiService"):GetGuiInset() end)
		return (ok and inset and isnum(inset.Y)) and clamp(inset.Y, 0, 64) or 0
	end

	-- drag state (one at a time) ----------------------------------------------------------------
	local drag = nil
	local pageFrames = {}
	local gui, panel, ball, pscale, bscale, openSp, tabSp, pageSp
	local B = { list = {}, built = {} } -- page builders; pages are built once, on first visit
	local nav = { items = {}, compact = false }
	local head = {} -- header widgets
	local toastBox, toastLbl, toastTok = nil, nil, 0
	local confirmFrame, confirmMsg, confirmFn
	local openDD = nil

	local function setScroll(on)
		for _, sf in ipairs(pageFrames) do pcall(function() sf.ScrollingEnabled = on end) end
	end
	local function isPress(input)
		local t = input.UserInputType
		return t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch
	end
	local sliderValue -- forward declaration: endDrag() uses it
	local function endDrag()
		local d = drag
		drag = nil
		setScroll(true)
		if d and d.kind == "move" and not d.moved and d.onTap then safe("ui.tap", d.onTap) end
		if d and d.kind == "pending" and d.input.UserInputState ~= Enum.UserInputState.Cancel then -- a tap
			d.S.set(sliderValue(d.S, d.input.Position.X))
			d.S.show()
		end
	end

	local function viewport()
		if gui then
			local s = gui.AbsoluteSize
			if s.X > 50 and s.Y > 50 then return s end
		end
		local cam = Workspace.CurrentCamera
		return cam and cam.ViewportSize or Vector2.new(800, 600)
	end

	-- responsive composition ----------------------------------------------------------------------
	-- Wide screens: side rail. Narrow portrait screens: thumb-reachable bottom bar.
	local function compose(w, h, compact)
		nav.compact = compact
		local railW = compact and 0 or ((w >= 600) and 132 or 76)
		local navH = compact and 58 or 0
		local bar = nav.frame
		if not bar then return end
		if compact then
			bar.Position, bar.Size = UDim2.new(0, 8, 1, -(navH + 6)), UDim2.new(1, -16, 0, navH)
		else
			bar.Position, bar.Size = UDim2.fromOffset(8, 8), UDim2.new(0, railW - 8, 1, -16)
		end
		nav.brand.Visible = not compact
		local n = #PAGES
		local itemH = compact and navH or math.floor(math.min(50, (h - 16 - 48) / n))
		nav.itemH = itemH
		local sideLabels = not compact and railW > 100
		for i, it in ipairs(nav.items) do
			if compact then
				it.button.Position, it.button.Size = UDim2.new((i - 1) / n, 0, 0, 0), UDim2.new(1 / n, 0, 1, 0)
			else
				it.button.Position, it.button.Size = UDim2.fromOffset(0, 46 + (i - 1) * itemH), UDim2.new(1, 0, 0, itemH)
			end
			if sideLabels then
				it.icon.AnchorPoint, it.icon.Position = Vector2.new(0, 0.5), UDim2.new(0, 14, 0.5, 0)
				it.text.Position, it.text.Size = UDim2.fromOffset(44, 0), UDim2.new(1, -48, 1, 0)
				it.text.TextXAlignment, it.text.TextSize = T.left, 13
			else
				it.icon.AnchorPoint, it.icon.Position = Vector2.new(0.5, 0.5), UDim2.new(0.5, 0, 0.5, -7)
				it.text.Position, it.text.Size = UDim2.new(0, 0, 0.5, 5), UDim2.new(1, 0, 0, 12)
				it.text.TextXAlignment, it.text.TextSize = T.center, 10
			end
		end
		if compact then
			nav.indicator.Size = UDim2.new(1 / n, -6, 1, -8)
			nav.mark.Position, nav.mark.Size = UDim2.new(0.3, 0, 0, 0), UDim2.new(0.4, 0, 0, 2)
		else
			nav.indicator.Size = UDim2.new(1, -8, 0, itemH - 4)
			nav.mark.Position, nav.mark.Size = UDim2.new(0, 0, 0.25, 0), UDim2.new(0, 3, 0.5, 0)
		end
		head.frame.Position, head.frame.Size = UDim2.fromOffset(railW, 0), UDim2.new(1, -railW, 0, 56)
		head.area.Position = UDim2.fromOffset(railW, 56)
		head.area.Size = UDim2.new(1, -railW, 1, -(56 + (compact and (navH + 10) or 6)))
		springTo(tabSp, UI.page - 1, true)
		nav.contentW = w - railW - 24
		for _, fn in ipairs(UI.reflows) do pcall(fn, nav.contentW) end
	end

	function UI.layout()
		if not panel or not ball then return end
		local vp = viewport()
		local m, top = 6, topInset()
		local availW, availH = math.max(vp.X - 12, 200), math.max(vp.Y - top - 12, 180)
		local compact = not (vp.X >= 560 and (vp.X > vp.Y or vp.X >= 700))
		local w, h
		if compact then
			w = math.min(clamp(vp.X * 0.94, 290, 430), availW)
			h = math.min(clamp(vp.Y * 0.82, 320, 640), availH)
		else
			w = math.min(clamp(vp.X * 0.7, 500, (vp.X >= 1000) and 660 or 600), availW)
			h = math.min(clamp(vp.Y * 0.86, 300, (vp.Y >= 700) and 580 or 520), availH)
		end
		w, h = math.floor(w), math.floor(h)
		UI.size = Vector2.new(w, h)
		-- dragging calls layout() every move, so only recompose when the shape really changes
		if w ~= nav.w or h ~= nav.h or compact ~= nav.compact then
			nav.w, nav.h = w, h
			panel.Size = UDim2.fromOffset(w, h)
			compose(w, h, compact)
		end
		local c = UI.pos
		ball.Position = UDim2.fromOffset(clamp(c.X, 27 + m, vp.X - 27 - m),
			clamp(c.Y, top + 27 + m, math.max(top + 27 + m, vp.Y - 27 - m)))
		local minY = top + h / 2 + m
		panel.Position = UDim2.fromOffset(clamp(c.X, w / 2 + m, math.max(w / 2 + m, vp.X - w / 2 - m)),
			clamp(c.Y, minY, math.max(minY, vp.Y - h / 2 - m)))
	end

	local function currentCenter()
		-- Offsets, not AbsolutePosition: that can be shifted by the top-bar inset and make the window jump.
		if UI.open and panel then return Vector2.new(panel.Position.X.Offset, panel.Position.Y.Offset) end
		if ball then return Vector2.new(ball.Position.X.Offset, ball.Position.Y.Offset) end
		return UI.pos
	end

	local function startMove(input, onTap)
		local c = currentCenter()
		if c.X ~= c.X or c.Y ~= c.Y then c = UI.pos end
		drag = { kind = "move", input = input, start = Vector2.new(input.Position.X, input.Position.Y),
			pos0 = c, moved = false, onTap = onTap }
	end

	function sliderValue(S, x)
		local w = math.max(S.track.AbsoluteSize.X, 1)
		local a = clamp((x - S.track.AbsolutePosition.X) / w, 0, 1)
		local v = S.lo + a * (S.hi - S.lo)
		if S.step and S.step > 0 then v = S.lo + math.floor((v - S.lo) / S.step + 0.5) * S.step end
		return clamp(v, S.lo, S.hi)
	end

	local function startSlider(S, input)
		local now = os.clock()
		if S.default ~= nil and now - S.lastTap < 0.35 then -- double tap resets to default
			S.lastTap = 0
			S.set(S.default)
			S.show()
			return
		end
		S.lastTap = now
		if input.UserInputType == Enum.UserInputType.Touch then
			-- wait for the gesture direction so scrolling past a slider does not change it
			drag = { kind = "pending", S = S, input = input, start = Vector2.new(input.Position.X, input.Position.Y) }
			return
		end
		drag = { kind = "slider", S = S, input = input }
		setScroll(false)
		S.set(sliderValue(S, input.Position.X))
		S.show()
	end

	function UI.toast(text)
		if not toastBox then return end
		toastTok = toastTok + 1
		local tok = toastTok
		toastLbl.Text = tostring(text)
		toastBox.Visible = true
		Res.delay(3, function()
			if tok == toastTok and toastBox then toastBox.Visible = false end
		end)
	end

	function UI.refreshAll()
		for _, fn in ipairs(UI.refreshers) do pcall(fn) end
	end
	local function onRefresh(fn)
		UI.refreshers[#UI.refreshers + 1] = fn
		pcall(fn)
	end
	local function onReflow(fn)
		UI.reflows[#UI.reflows + 1] = fn
		if nav.contentW then pcall(fn, nav.contentW) end
	end
	local function touched(key)
		if key and isFlag[key] then markCustom() end
		UI.refreshAll()
	end

	-- components ------------------------------------------------------------------------------------

	-- Icon: small geometric glyphs built from frames. Returns holder and a tint(color) function.
	function W.Icon(parent, kind)
		local holder = box(parent, { Size = UDim2.fromOffset(18, 18), BackgroundTransparency = 1 })
		local fills, lines = {}, {}
		local function fill(x, y, w, h, r)
			local f = box(holder, { Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, h),
				BackgroundColor3 = T.sub }, r or 1)
			fills[#fills + 1] = f
		end
		local function ring(x, y, w, h, r)
			local f = box(holder, { Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(w, h),
				BackgroundTransparency = 1 }, r)
			lines[#lines + 1] = stroke(f, T.sub, 0, 1.5)
		end
		if kind == "Home" then
			fill(1, 1, 7, 7, 2); fill(10, 1, 7, 7, 2); fill(1, 10, 7, 7, 2); fill(10, 10, 7, 7, 2)
		elseif kind == "Look" then
			ring(1, 1, 16, 16, 8); fill(6, 6, 6, 6, 3)
		elseif kind == "World" then
			ring(1, 1, 16, 16, 8); ring(5, 1, 8, 16, 4); fill(2, 8, 14, 2)
		elseif kind == "Cam" then
			ring(1, 4, 16, 12, 3); ring(6, 7, 6, 6, 3); fill(5, 1, 8, 2)
		elseif kind == "Adv" then
			fill(1, 3, 16, 2); fill(1, 8, 16, 2); fill(1, 13, 16, 2)
			fill(4, 1, 3, 6); fill(11, 6, 3, 6); fill(6, 11, 3, 6)
		else
			for _, y in ipairs({ 3, 8, 13 }) do fill(1, y, 2, 2); fill(5, y, 12, 2) end
		end
		return holder, function(color)
			for _, f in ipairs(fills) do f.BackgroundColor3 = color end
			for _, s in ipairs(lines) do s.Color = color end
		end
	end

	function W.GlassPanel(parent, props, radius, strokeTransparency)
		local f = box(parent, props, radius)
		if f then glassStroke(f, strokeTransparency or 0.82) end
		return f
	end

	-- SectionHeader + its card. Returns the body that rows are added to.
	function W.Section(page, title, desc, open)
		local card = autoFrame(page)
		if not card then return page end
		card.BackgroundColor3, card.BackgroundTransparency = T.card, 0.18
		corner(card, 14)
		stroke(card, T.white, 0.91)
		listLayout(card, 0)
		local header = make("TextButton", { Size = UDim2.new(1, 0, 0, 52), BackgroundColor3 = T.white,
			BackgroundTransparency = 1, BorderSizePixel = 0, Text = "", AutoButtonColor = false, LayoutOrder = 1 }, card)
		corner(header, 14)
		box(header, { Position = UDim2.fromOffset(12, 14), Size = UDim2.fromOffset(3, 24), BackgroundColor3 = T.acc }, 2)
		place(label(header, title, 14, T.txt, T.bold), 24, desc and 9 or 17, -60, 18)
		if desc then place(label(header, desc, 11, T.sub), 24, 28, -60, 15) end
		local arrow = label(header, "›", 20, T.sub, T.bold, T.center)
		arrow.Size, arrow.Position = UDim2.fromOffset(24, 24), UDim2.new(1, -34, 0.5, -12)
		arrow.Rotation = open and 90 or 0
		local turn = newSpring(open and 1 or 0, 320, 30, function(v) arrow.Rotation = v * 90 end)
		local body = autoFrame(card, 2)
		body.Visible = open and true or false
		listLayout(body, 0)
		Res.connect(header.Activated, function()
			body.Visible = not body.Visible
			springTo(turn, body.Visible and 1 or 0)
		end)
		hover(header, header)
		return body
	end

	-- one row inside a section, separated by a hairline
	function W.Row(parent, h)
		local r = box(parent, { Size = UDim2.new(1, 0, 0, h), BackgroundColor3 = T.white, BackgroundTransparency = 1,
			LayoutOrder = nextOrder() })
		if r then
			box(r, { Position = UDim2.fromOffset(12, 0), Size = UDim2.new(1, -24, 0, 1), BackgroundColor3 = T.white,
				BackgroundTransparency = 0.93 })
		end
		return r
	end

	function W.ModernToggle(parent, text, get, set, desc)
		local r = W.Row(parent, desc and 54 or 46)
		if not r then return end
		place(label(r, text, 13, T.txt), 14, desc and 9 or 0, -78, desc and 18 or 46)
		if desc then place(label(r, desc, 11, T.sub), 14, 29, -78, 15) end
		local sw = box(r, { Size = UDim2.fromOffset(44, 24), AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.new(1, -14, 0.5, 0), BackgroundColor3 = T.off }, 12)
		local knob = box(sw, { Size = UDim2.fromOffset(18, 18), AnchorPoint = Vector2.new(0, 0.5),
			Position = UDim2.new(0, 3, 0.5, 0), BackgroundColor3 = T.sub }, 9)
		local sp = newSpring(0, 260, 26, function(v)
			local a = clamp(v, 0, 1)
			knob.Position = UDim2.new(0, 3 + v * 20, 0.5, 0)
			knob.BackgroundColor3 = T.sub:Lerp(T.white, a)
			sw.BackgroundColor3 = T.off:Lerp(T.deep, a)
		end)
		local btn = hit(r, function() set(not get()) end)
		hover(btn, r)
		local painted = false
		local function show()
			springTo(sp, get() and 1 or 0, not (UI.open and painted))
			painted = true
		end
		onRefresh(show)
		return show
	end
	local function toggle(parent, text, key, desc)
		W.ModernToggle(parent, text, function() return CONFIG[key] end,
			function(v) CONFIG[key] = v; touched(key) end, desc)
	end

	function W.ModernSlider(parent, text, get, set, lo, hi, step, fmt, default, depends)
		local r = W.Row(parent, 62)
		if not r then return end
		local lb = label(r, text, 13, T.txt)
		place(lb, 14, 9, -100, 20)
		local vl = label(r, "", 12, T.acc, T.mono, T.center)
		vl.Size, vl.Position = UDim2.fromOffset(66, 22), UDim2.new(1, -80, 0, 8)
		vl.BackgroundColor3, vl.BackgroundTransparency = T.base, 0.2
		corner(vl, 6)
		local track = box(r, { Size = UDim2.new(1, -36, 0, 4), Position = UDim2.fromOffset(18, 44),
			BackgroundColor3 = T.off }, 2)
		if default ~= nil then -- default-value tick (double tap the track to return to it)
			box(track, { Size = UDim2.fromOffset(2, 10), AnchorPoint = Vector2.new(0.5, 0.5),
				Position = UDim2.fromScale(clamp((default - lo) / (hi - lo), 0, 1), 0.5), BackgroundColor3 = T.dim })
		end
		local fillBar = box(track, { Size = UDim2.fromScale(0, 1), BackgroundColor3 = T.acc }, 2)
		local knob = box(track, { Size = UDim2.fromOffset(16, 16), AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0, 0.5), BackgroundColor3 = T.txt, ZIndex = 2 }, 8)
		local ring = stroke(knob, T.deep, 0, 3)
		local press = make("TextButton", { Size = UDim2.new(1, 0, 0, 34), Position = UDim2.fromOffset(0, 28),
			BackgroundTransparency = 1, Text = "", AutoButtonColor = false, ZIndex = 4 }, r)
		local S = { track = track, lo = lo, hi = hi, step = step, set = set, default = default, lastTap = 0 }
		function S.show()
			local v = get()
			local a = clamp((v - lo) / (hi - lo), 0, 1)
			if a ~= S.shown then
				S.shown = a
				fillBar.Size = UDim2.fromScale(a, 1)
				knob.Position = UDim2.fromScale(a, 0.5)
			end
			put(vl, string.format(fmt or "%.2f", v))
			if depends then -- dimmed (still editable) while the parent effect is off
				local on = CONFIG[depends] and true or false
				lb.TextColor3 = on and T.txt or T.dim
				vl.TextColor3 = on and T.acc or T.dim
				fillBar.BackgroundColor3 = on and T.acc or T.dim
				if ring then ring.Color = on and T.deep or T.off end
			end
		end
		Res.connect(press.InputBegan, function(input) if isPress(input) then startSlider(S, input) end end)
		hover(press, r)
		onRefresh(S.show)
		return S
	end
	local function sliderC(parent, text, key, step, fmt, depends)
		local e = CDEF[key]
		W.ModernSlider(parent, text, function() return CONFIG[key] end, function(v) CONFIG[key] = v end,
			e.lo, e.hi, step, fmt, e.default, depends)
	end
	local function sliderT(parent, text, key, step, fmt, depends)
		local e = TDEF[key]
		W.ModernSlider(parent, text, function() return TUNE[key] end, function(v) TUNE[key] = v end,
			e.lo, e.hi, step, fmt, e.default, depends)
	end

	local function closeDropdown()
		if openDD then openDD.close(); openDD = nil end
	end
	function W.DropdownSelector(parent, text, names, get, set)
		local wrap = autoFrame(parent)
		if not wrap then return end
		listLayout(wrap, 0)
		local r = W.Row(wrap, 50)
		r.LayoutOrder = 1
		place(label(r, text, 13, T.txt), 14, 0, -182, 50)
		local field = box(r, { Size = UDim2.new(0, 148, 0, 32), AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.new(1, -14, 0.5, 0), BackgroundColor3 = T.base, BackgroundTransparency = 0.2 }, 8)
		stroke(field, T.white, 0.88)
		local val = label(field, "", 12, T.acc, T.bold)
		place(val, 10, 0, -34, 32)
		local arrow = label(field, "›", 17, T.sub, T.bold, T.center)
		arrow.Size, arrow.Position = UDim2.fromOffset(20, 20), UDim2.new(1, -24, 0.5, -10)
		local list = autoFrame(wrap, 2)
		list.Visible = false
		listLayout(list, 2)
		padding(list, 10, 10, 0, 8)
		local D = { opts = {} }
		local turn = newSpring(0, 320, 30, function(v) arrow.Rotation = v * 90 end)
		function D.close() list.Visible = false; springTo(turn, 0, not UI.open) end
		for i, name in ipairs(names) do
			local b = make("TextButton", { Size = UDim2.new(1, 0, 0, 40), BackgroundColor3 = T.raise,
				BackgroundTransparency = 0.55, BorderSizePixel = 0, Text = "", AutoButtonColor = false, LayoutOrder = i }, list)
			corner(b, 8)
			local t = label(b, name, 12, T.sub)
			place(t, 12, 0, -36, 40)
			local dot = box(b, { Size = UDim2.fromOffset(6, 6), Position = UDim2.new(1, -18, 0.5, -3),
				BackgroundColor3 = T.acc, Visible = false }, 3)
			D.opts[i] = { text = t, dot = dot, button = b }
			hover(b, b, 0.2)
			Res.connect(b.Activated, function()
				if i ~= get() then set(i) end -- re-picking the current value broadcasts nothing
				closeDropdown()
				UI.refreshAll()
			end)
		end
		local press = hit(r, function()
			if openDD == D then closeDropdown(); return end
			closeDropdown()
			list.Visible = true
			springTo(turn, 1)
			openDD = D
		end)
		hover(press, r)
		onRefresh(function()
			local cur = get()
			put(val, tostring(names[cur] or "?"))
			for i, o in ipairs(D.opts) do
				o.text.TextColor3 = (i == cur) and T.txt or T.sub
				o.dot.Visible = i == cur
			end
		end)
	end

	-- wrapping grid whose column count follows the window width
	function W.Grid(parent, cellH, colsFor, inset)
		local wrap = autoFrame(parent)
		padding(wrap, inset, inset, inset > 0 and 4 or 0, inset > 0 and 10 or 0)
		local grid = autoFrame(wrap, 1)
		local layout = make("UIGridLayout", { CellPadding = UDim2.fromOffset(8, 8), CellSize = UDim2.new(0.5, -4, 0, cellH),
			SortOrder = Enum.SortOrder.LayoutOrder, FillDirectionMaxCells = 2 }, grid)
		onReflow(function(width)
			local cols = colsFor(width)
			layout.CellSize = UDim2.new(1 / cols, -math.ceil(8 * (cols - 1) / cols), 0, cellH)
			layout.FillDirectionMaxCells = cols
		end)
		return grid
	end

	-- segmented single choice
	function W.Chips(parent, caption, names, get, set, colsFor)
		if caption then
			local r = W.Row(parent, 30)
			place(label(r, caption, 12, T.sub), 14, 4, -28, 26)
		end
		local grid = W.Grid(parent, 36, colsFor, 12)
		local chips = {}
		for i, name in ipairs(names) do
			local b = make("TextButton", { BackgroundColor3 = T.raise, BackgroundTransparency = 0.35, BorderSizePixel = 0,
				Text = name, TextColor3 = T.sub, TextSize = 11, Font = T.bold, AutoButtonColor = false, LayoutOrder = i,
				TextTruncate = Enum.TextTruncate.AtEnd }, grid)
			corner(b, 9)
			chips[i] = { button = b, ring = stroke(b, T.white, 0.9) }
			Res.connect(b.Activated, function()
				if i ~= get() then set(i) end
				UI.refreshAll()
			end)
		end
		onRefresh(function()
			local cur = get()
			for i, c in ipairs(chips) do
				local on = i == cur
				c.button.BackgroundColor3 = on and T.deep or T.raise
				c.button.TextColor3 = on and T.white or T.sub
				if c.ring then c.ring.Color = on and T.acc or T.white; c.ring.Transparency = on and 0.25 or 0.9 end
			end
		end)
	end

	function W.Meter(parent, count)
		local holder = box(parent, { BackgroundTransparency = 1 })
		local segs = {}
		for i = 1, count do
			segs[i] = box(holder, { Position = UDim2.new((i - 1) / count, 0, 0, 0), Size = UDim2.new(1 / count, -2, 1, 0),
				BackgroundColor3 = T.off }, 2)
		end
		return holder, segs
	end

	local QUALITY_HINTS = { "Bare essentials", "Very light", "Light", "Balanced", "Detailed", "Rich", "Heavy",
		"Film look + bars", "Your own mix", "Cinematic + boost" }

	function W.QualityCard(grid, i)
		local b = make("TextButton", { BackgroundColor3 = T.card, BackgroundTransparency = 0.1, BorderSizePixel = 0,
			Text = "", AutoButtonColor = false, LayoutOrder = i }, grid)
		corner(b, 12)
		local ring = stroke(b, T.white, 0.9)
		local name = label(b, QUALITY_NAMES[i], 13, T.txt, T.bold)
		place(name, 12, 9, -24, 17)
		place(label(b, QUALITY_HINTS[i] or "", 11, T.sub), 12, 28, -24, 14)
		local stats = label(b, "", 10, T.dim, T.mono)
		place(stats, 12, 45, -20, 13)
		local meter, segs = W.Meter(b, 5)
		meter.Position, meter.Size = UDim2.new(0, 12, 1, -13), UDim2.new(1, -24, 0, 4)
		local tag = box(b, { Size = UDim2.fromOffset(8, 8), Position = UDim2.new(1, -18, 0, 13),
			BackgroundColor3 = T.acc, Visible = false }, 4)
		Res.connect(b.Activated, function()
			if i ~= CONFIG.Quality then applyQuality(i) end
			UI.refreshAll()
		end)
		onRefresh(function()
			local q, on = QP[i], CONFIG.Quality == i
			b.BackgroundColor3 = on and T.deep or T.card
			b.BackgroundTransparency = on and 0.45 or 0.1
			if ring then ring.Color = on and T.acc or T.white; ring.Transparency = on and 0.1 or 0.9 end
			tag.Visible = on
			if not q then return end
			local lights = (q.boost and q.boost.maxShadowLights) or q.maxShadowLights or 0
			put(stats, string.format("%d Hz · %d lights", q.animHz or 0, lights))
			local load = clamp(math.ceil((q.budgetMs or 0) * 5 / 3 - 0.001), 1, 5)
			for k, s in ipairs(segs) do s.BackgroundColor3 = (k <= load) and (on and T.white or T.acc) or T.off end
		end)
	end

	-- StatusCard / TelemetryCard: caption, large value, supporting line
	function W.StatusCard(grid, order, caption, onTap)
		local card = W.GlassPanel(grid, { BackgroundColor3 = T.card, BackgroundTransparency = 0.12, LayoutOrder = order }, 14, 0.86)
		place(label(card, caption, 10, T.dim, T.bold), 12, 10, -24, 12)
		local value = label(card, "-", 17, T.txt, T.bold)
		place(value, 12, 27, -20, 21)
		local note = label(card, "", 11, T.sub)
		place(note, 12, 50, -20, 14)
		if onTap then
			local go = label(card, "›", 16, T.acc, T.bold, T.right)
			go.Position, go.Size = UDim2.new(1, -28, 0, 6), UDim2.fromOffset(18, 18)
			hover(hit(card, onTap), card, 0.1)
		end
		return { card = card, value = value, note = note }
	end

	function W.TelemetryCard(page)
		local card = W.GlassPanel(page, { Size = UDim2.new(1, 0, 0, 142), BackgroundColor3 = T.layer,
			BackgroundTransparency = 0.05, LayoutOrder = nextOrder() }, 16, 0.72)
		place(label(card, "FRAME RATE", 10, T.dim, T.bold), 14, 11, -28, 12)
		local fps = label(card, "-", 34, T.txt, T.mono)
		fps.Position, fps.Size = UDim2.fromOffset(14, 27), UDim2.new(0.5, -14, 0, 36)
		local cap = label(card, "FRAME TIME", 10, T.dim, T.bold, T.right)
		cap.Position, cap.Size = UDim2.new(0.5, 0, 0, 11), UDim2.new(0.5, -14, 0, 12)
		local ms = label(card, "-", 18, T.acc, T.mono, T.right)
		ms.Position, ms.Size = UDim2.new(0.5, 0, 0, 27), UDim2.new(0.5, -14, 0, 22)
		local target = label(card, "", 10, T.sub, T.font, T.right)
		target.Position, target.Size = UDim2.new(0.5, 0, 0, 51), UDim2.new(0.5, -14, 0, 13)
		local graph = box(card, { Position = UDim2.fromOffset(14, 72), Size = UDim2.new(1, -28, 0, 58),
			BackgroundTransparency = 1 })
		local bars = {}
		for i = 1, 30 do
			bars[i] = box(graph, { AnchorPoint = Vector2.new(0, 1), Position = UDim2.new((i - 1) / 30, 0, 1, 0),
				Size = UDim2.new(1 / 30, -2, 0, 2), BackgroundColor3 = T.off }, 2)
		end
		local goal = box(graph, { Size = UDim2.new(1, 0, 0, 1), BackgroundColor3 = T.white, BackgroundTransparency = 0.65,
			ZIndex = 2 })
		onReflow(function() -- shorter graph on short (landscape phone) windows
			local short = (nav.h or 480) < 400
			card.Size = UDim2.new(1, 0, 0, short and 112 or 142)
			graph.Size = UDim2.new(1, -28, 0, short and 30 or 58)
		end)
		return { fps = fps, ms = ms, target = target, bars = bars, goal = goal }
	end

	function W.KeyValue(parent, key)
		local r = autoFrame(parent)
		padding(r, 14, 14, 3, 3)
		local k = label(r, key, 11, T.dim, T.bold)
		k.Size = UDim2.fromOffset(72, 16)
		local v = label(r, "-", 11, T.sub)
		v.Position, v.Size = UDim2.fromOffset(78, 0), UDim2.new(1, -78, 0, 16)
		v.AutomaticSize, v.TextWrapped, v.TextTruncate = Enum.AutomaticSize.Y, true, Enum.TextTruncate.None
		v.TextYAlignment = Enum.TextYAlignment.Top
		return v
	end

	function W.ActionButton(parent, text, fn, style, order)
		local fill = (style == "danger" and rgb(120, 46, 52)) or (style == "primary" and T.deep) or T.raise
		local b = make("TextButton", { BackgroundColor3 = fill, BackgroundTransparency = 0.2, BorderSizePixel = 0,
			Text = text, TextColor3 = (style == "danger") and rgb(255, 196, 196) or T.txt, TextSize = 12, Font = T.bold,
			AutoButtonColor = false, LayoutOrder = order or 1, TextTruncate = Enum.TextTruncate.AtEnd }, parent)
		if not b then return end
		corner(b, 10)
		stroke(b, (style == "danger") and T.bad or (style == "primary" and T.acc or T.white), style and 0.55 or 0.86)
		local function press(on) b.BackgroundTransparency = on and 0 or 0.2 end
		Res.connect(b.InputBegan, function(input) if isPress(input) then press(true) end end)
		Res.connect(b.InputEnded, function() press(false) end)
		Res.connect(b.MouseEnter, function() b.BackgroundTransparency = 0.08 end)
		Res.connect(b.MouseLeave, function() press(false) end)
		Res.connect(b.Activated, function() press(false); safe("ui.button", fn) end)
		return b
	end
	-- up to three actions side by side: { {text, fn, style}, ... }
	function W.Actions(parent, list)
		local r = W.Row(parent, 56)
		local n = #list
		for i, a in ipairs(list) do
			local b = W.ActionButton(r, a[1], a[2], a[3], i)
			b.Position = UDim2.new((i - 1) / n, (i == 1) and 12 or 4, 0, 8)
			b.Size = UDim2.new(1 / n, (n == 1) and -24 or ((i == 1 or i == n) and -16 or -8), 0, 40)
		end
	end

	-- status badge: coloured dot + short text
	function W.Badge(parent, width)
		local f = box(parent, { Size = UDim2.fromOffset(width, 24), BackgroundColor3 = T.base, BackgroundTransparency = 0.2 }, 12)
		local ring = stroke(f, T.sub, 0.6)
		local dot = box(f, { Size = UDim2.fromOffset(7, 7), Position = UDim2.new(0, 9, 0.5, -3), BackgroundColor3 = T.sub }, 4)
		local t = label(f, "", 10, T.sub, T.bold)
		place(t, 21, 0, -26, 24)
		return f, function(text, color)
			put(t, text, color)
			dot.BackgroundColor3 = color
			if ring then ring.Color = color end
		end
	end

	-- controller diagnostics row used by the supervisor list
	function W.ControllerStatus(list, order, name, onResume)
		local r = box(list, { Size = UDim2.new(1, 0, 0, 58), BackgroundColor3 = T.base, BackgroundTransparency = 0.35,
			LayoutOrder = order }, 10)
		local edge = stroke(r, T.white, 0.92)
		local dot = box(r, { Size = UDim2.fromOffset(8, 8), Position = UDim2.fromOffset(12, 13), BackgroundColor3 = T.sub }, 4)
		place(label(r, (string.gsub(name, "Controller$", "")), 12, T.txt, T.bold), 28, 8, -168, 18)
		local state = label(r, "", 10, T.sub, T.bold, T.right)
		state.Position, state.Size = UDim2.new(1, -140, 0, 9), UDim2.fromOffset(128, 16)
		local detail = label(r, "", 10, T.sub, T.mono)
		place(detail, 28, 33, -114, 16)
		local resume = make("TextButton", { Size = UDim2.fromOffset(72, 28), Position = UDim2.new(1, -80, 0, 26),
			BackgroundColor3 = T.deep, BackgroundTransparency = 0.15, BorderSizePixel = 0, Text = "Resume", TextColor3 = T.white,
			TextSize = 11, Font = T.bold, AutoButtonColor = false, Visible = false }, r)
		corner(resume, 8)
		Res.connect(resume.Activated, onResume)
		return { state = state, detail = detail, resume = resume, dot = dot, edge = edge }
	end

	function W.LogEntry(parent)
		local r = autoFrame(parent)
		r.BackgroundColor3, r.BackgroundTransparency, r.Visible = T.card, 0.2, false
		corner(r, 10)
		padding(r, 0, 0, 0, 8)
		local level = label(r, "", 9, T.sub, T.bold, T.center)
		level.Size, level.Position = UDim2.fromOffset(46, 16), UDim2.fromOffset(10, 8)
		level.BackgroundColor3, level.BackgroundTransparency = T.sub, 0.84
		corner(level, 5)
		local tag = label(r, "", 11, T.txt, T.mono)
		place(tag, 64, 8, -128, 16)
		local at = label(r, "", 10, T.dim, T.mono, T.right)
		at.Position, at.Size = UDim2.new(1, -62, 0, 8), UDim2.fromOffset(52, 16)
		local msg = label(r, "", 11, T.sub)
		place(msg, 10, 30, -20, 14)
		msg.AutomaticSize, msg.TextWrapped, msg.TextTruncate = Enum.AutomaticSize.Y, true, Enum.TextTruncate.None
		msg.TextYAlignment = Enum.TextYAlignment.Top
		return { row = r, level = level, tag = tag, at = at, text = msg }
	end

	function UI.confirm(msg, fn)
		if not confirmFrame then return end
		confirmMsg.Text = msg
		confirmFn = fn
		confirmFrame.Visible = true
	end

	-- page content ----------------------------------------------------------------------------
	local dash = {}
	local history = {} -- recent FPS samples, at most 30
	local logPool, logPage = {}, nil
	local logFilter, logChips, logSummary, logQuery = 1, {}, nil, ""
	local live = {} -- Adv page diagnostics, polled only while visible

	local function two(width) return (width >= 440) and 3 or 2 end
	local function four(width) return (width >= 400) and 4 or 2 end

	local function lockTimeSet(v)
		CONFIG.LockTime = clamp(v, 0, 24) % 24
		CONFIG.CycleDay = false
	end

	function B.home(p)
		dash.hero = W.TelemetryCard(p)
		local grid = W.Grid(p, 74, function(width) return (width >= 500) and 4 or 2 end, 0)
		dash.adapt = W.StatusCard(grid, 1, "ADAPTIVE")
		local meter, segs = W.Meter(dash.adapt.card, 3)
		meter.Position, meter.Size = UDim2.new(0, 12, 1, -8), UDim2.new(1, -24, 0, 3)
		dash.adaptSegs = segs
		dash.preset = W.StatusCard(grid, 2, "VISUAL QUALITY", function() UI.setPage(2) end)
		dash.health = W.StatusCard(grid, 3, "CONTROLLERS", function() UI.setPage(5) end)
		local hm, hs = W.Meter(dash.health.card, math.max(#Order, 1))
		hm.Position, hm.Size = UDim2.new(0, 12, 1, -8), UDim2.new(1, -24, 0, 3)
		dash.healthSegs = hs
		dash.mem = W.StatusCard(grid, 4, "MEMORY")

		local q = W.Section(p, "Quick controls", "Master switches", true)
		W.ModernToggle(q, "Visuals enabled", function() return CONFIG.VisualsEnabled end,
			function(v) CONFIG.VisualsEnabled = v; UI.refreshAll() end, "Off restores the game's own look")
		W.ModernToggle(q, "Adaptive performance", function() return CONFIG.AdaptiveEnabled end,
			function(v) CONFIG.AdaptiveEnabled = v; UI.refreshAll() end, "Lowers detail when frame rate drops")
		W.Chips(q, "Adaptive mode", PERF_MODE_NAMES, function() return CONFIG.AdaptiveMode end,
			function(i) CONFIG.AdaptiveMode = i end, four)

		local d = W.Section(p, "Session details", "Scene, scanning and resources", true)
		box(d, { Size = UDim2.new(1, 0, 0, 2), BackgroundTransparency = 1, LayoutOrder = nextOrder() })
		for _, def_ in ipairs({ { "reason", "ADAPT" }, { "scene", "SCENE" }, { "scan", "SCAN" },
			{ "track", "TRACKED" }, { "rt", "SIM RT" } }) do
			dash[def_[1]] = W.KeyValue(d, def_[2])
		end
		box(d, { Size = UDim2.new(1, 0, 0, 8), BackgroundTransparency = 1, LayoutOrder = nextOrder() })
	end

	function B.look(p)
		local q = W.Section(p, "Quality preset", "Sets detail, budgets and enabled effects", true)
		local grid = W.Grid(q, 80, two, 12)
		for i = 1, #QUALITY_NAMES do W.QualityCard(grid, i) end
		local l = W.Section(p, "Lighting look", "Colour and mood profile", true)
		W.Chips(l, nil, LOOK_NAMES, function() return CONFIG.Look end, function(i) CONFIG.Look = i end, four)
		local a = W.Section(p, "Grade", "Exposure, colour and glare", true)
		sliderT(a, "Exposure", "Exposure", 0.01)
		sliderT(a, "Contrast", "Contrast", 0.01)
		sliderT(a, "Saturation", "Saturation", 0.01)
		sliderT(a, "Bloom", "Bloom", 0.05)
		sliderT(a, "Sun rays", "Rays", 0.05)
		local e = W.Section(p, "Light effects", "Simulated, not hardware ray tracing", false)
		toggle(e, "Simulated ray tracing", "EnableFakeRayTracing")
		toggle(e, "Simulated reflections", "EnableSimReflections")
		sliderC(e, "Reflection strength", "ReflectionStrength", 0.05, nil, "EnableSimReflections")
		toggle(e, "Sun scattering", "EnableScattering")
		toggle(e, "Eye adaptation", "EnableEyeAdaptation")
		local b = W.Section(p, "Light bounce", "Bounce, specular and night contrast", false)
		sliderC(b, "Bounce strength", "RTBounceStrength", 0.05)
		sliderC(b, "Specular boost", "RTSpecularBoost", 0.05)
		sliderC(b, "Night contrast", "RTNightContrast", 0.01)
	end

	function B.world(p)
		local t = W.Section(p, "Time & weather", "Clock, rain, wind and storms", true)
		W.DropdownSelector(t, "Weather mode", WEATHER_NAMES, function() return CONFIG.WeatherIndex end,
			function(i) C.Weather.setIndex(i) end)
		W.ModernToggle(t, "Lock time of day", function() return CONFIG.LockTime ~= nil end, function(v)
			if v then
				lockTimeSet(isnum(Lighting.ClockTime) and Lighting.ClockTime or 12)
			else
				CONFIG.LockTime = nil
			end
			UI.refreshAll()
		end)
		live.time = W.ModernSlider(t, "Time of day (hours)",
			function() return CONFIG.LockTime or ((isnum(Lighting.ClockTime) and Lighting.ClockTime or 12) % 24) end,
			lockTimeSet, 0, 23.75, 0.25, "%.2f", nil)
		toggle(t, "Cycle day automatically", "CycleDay")
		toggle(t, "Dynamic weather", "EnableDynamicWeather")
		sliderC(t, "Weather change (minutes)", "WeatherChangeMinutes", 1, "%.0f", "EnableDynamicWeather")
		toggle(t, "Rain streaks", "EnableRain")
		toggle(t, "Wind (GlobalWind)", "EnableWind")
		toggle(t, "Wet surfaces", "EnableWetSurfaces")
		toggle(t, "Storm flashes", "EnableStormFlash", "Warning: flashing light")

		local a = W.Section(p, "Atmosphere & sky", "Haze, fog and clouds", false)
		local presetNames = {}
		for i, v in ipairs(ATMOS_PRESETS) do presetNames[i] = v.name end
		W.DropdownSelector(a, "Atmosphere preset", presetNames, function() return CONFIG.AtmospherePreset end,
			function(i) CONFIG.AtmospherePreset = i end)
		sliderT(a, "Haze", "Haze", 0.05)
		sliderT(a, "Fog start", "FogStart", 5, "%.0f")
		sliderT(a, "Fog end", "FogEnd", 10, "%.0f")
		local fogNames = {}
		for i, f in ipairs(FOG_COLOR_PRESETS) do fogNames[i] = f.name end
		W.DropdownSelector(a, "Fog colour", fogNames, function() return CONFIG.FogColorIndex end,
			function(i) CONFIG.FogColorIndex = i end)
		toggle(a, "Biome fog", "EnableBiomeFog")
		toggle(a, "Clouds", "EnableClouds")
		sliderT(a, "Cloud cover", "Clouds", 0.05, nil, "EnableClouds")

		local w = W.Section(p, "Water", "Part water, terrain water and shoreline", true)
		toggle(w, "Water engine (parts)", "EnableWaterEngine")
		toggle(w, "Terrain water tuning", "EnableTerrainWater")
		toggle(w, "Splash and ripples", "EnableWaterFx")
		toggle(w, "Underwater look", "EnableUnderwater")
		sliderC(w, "Water detail", "WaterDetail", 0.05)
		sliderC(w, "Part transparency", "WaterPartTransparency", 0.01, nil, "EnableWaterEngine")
		sliderC(w, "Terrain wave size", "TerrainWaterWaveSize", 0.01, nil, "EnableTerrainWater")
		sliderC(w, "Terrain wave speed", "TerrainWaterWaveSpeed", 0.5, "%.1f", "EnableTerrainWater")
		sliderC(w, "Terrain water reflectance", "TerrainWaterReflectance", 0.05, nil, "EnableTerrainWater")
		sliderC(w, "Shore radius (studs)", "WaterProximityRadius", 1, "%.0f")
		toggle(w, "Shore: blue parts only", "WaterProximityBlueOnly")

		local f = W.Section(p, "Foliage & materials", "Leaves, surfaces and colour", false)
		toggle(f, "Leaf translucency", "EnableFoliageLight")
		sliderC(f, "Translucency strength", "FoliageStrength", 0.05, nil, "EnableFoliageLight")
		toggle(f, "Material enhancement", "EnablePBRMaterials")
		toggle(f, "Foliage colour", "EnableMaterialColor")
		sliderC(f, "Material strength", "MaterialEnhance", 0.05)

		local s = W.Section(p, "Shadows & lights", "Character and nearby light shadows", false)
		toggle(s, "Character shadows", "EnableCharacterShadows")
		toggle(s, "Shadow boost (nearby)", "EnableShadowBoost")
		sliderC(s, "Shadow depth", "ShadowIntensity", 0.05)
		sliderC(s, "Max light brightness (0=off)", "MaxLightBrightness", 0.5, "%.1f")

		local m = W.Section(p, "Smoke", "Volume, drift and softness", false)
		toggle(m, "Realistic smoke", "EnableRealisticSmoke")
		sliderT(m, "Smoke amount", "Smoke", 0.05, nil, "EnableRealisticSmoke")
		sliderC(m, "Wind strength", "SmokeWindStrength", 0.1, "%.1f", "EnableRealisticSmoke")
		sliderC(m, "Rise boost", "SmokeRiseBoost", 0.05, nil, "EnableRealisticSmoke")
		sliderC(m, "Softness", "SmokeSoftness", 0.05, nil, "EnableRealisticSmoke")

		local v = W.Section(p, "Scene response", "How the world is classified", false)
		W.DropdownSelector(v, "Biome override", BIOME_OVERRIDE_NAMES, function() return CONFIG.BiomeOverride end,
			function(i) CONFIG.BiomeOverride = i end)
		toggle(v, "Scene adaptation", "EnableSceneAdapt")
		toggle(v, "Terrain decoration", "EnableTerrainDecoration")
	end

	function B.cam(p)
		local a = W.Section(p, "Lens", "Focus, blur and framing", true)
		toggle(a, "Depth of field", "EnableDOF")
		sliderT(a, "DOF strength", "DOF", 0.05, nil, "EnableDOF")
		toggle(a, "Motion blur", "EnableMotionBlur", "Approximation")
		sliderT(a, "Motion blur amount", "MotionBlur", 0.05, nil, "EnableMotionBlur")
		toggle(a, "Vignette", "EnableVignette")
		sliderT(a, "Vignette strength", "Vignette", 0.05, nil, "EnableVignette")
		toggle(a, "Cinematic bars", "EnableCinematicBars")
		toggle(a, "CRT overlay", "EnableCRTEffect")
		sliderT(a, "CRT strength", "CRT", 0.05, nil, "EnableCRTEffect")

		local f = W.Section(p, "Flashlight", "Keyboard shortcut: F", true)
		W.ModernToggle(f, "Flashlight enabled", function() return CONFIG.EnableFlashlight end, function(v)
			CONFIG.EnableFlashlight = v
			if not v then State.FlashlightOn = false end
			UI.refreshAll()
		end)
		W.ModernToggle(f, "Flashlight on now", function() return State.FlashlightOn end,
			function(v) if CONFIG.EnableFlashlight then State.FlashlightOn = v end; UI.refreshAll() end)
		local tn = {}
		for i, t in ipairs(FLASHLIGHT_TINTS) do tn[i] = t.name end
		W.DropdownSelector(f, "Flashlight tint", tn, function() return CONFIG.FlashlightTintIndex end,
			function(i) CONFIG.FlashlightTintIndex = i end)

		local b = W.Section(p, "Camera motion", "Field of view, shake and eye effects", false)
		toggle(b, "Override field of view", "FOVOverride")
		sliderC(b, "Field of view", "CustomFOV", 1, "%.0f", "FOVOverride")
		sliderC(b, "Camera roll (deg)", "CameraRollDeg", 0.5, "%.1f")
		toggle(b, "Walk / run shake", "EnableWalkShake")
		sliderC(b, "Walk shake", "WalkShakeAmount", 0.005, "%.3f", "EnableWalkShake")
		sliderC(b, "Run shake", "RunShakeAmount", 0.005, "%.3f", "EnableWalkShake")
		toggle(b, "Eye realism", "EnableEyeRealism")
		toggle(b, "Gaze settle", "EnableGazeSettle")
		toggle(b, "Blink on transitions", "EnableTransitionBlink")
		toggle(b, "Run haptics", "EnableRunVibrate")
		W.ModernToggle(b, "Photo mode", function() return CONFIG.EnablePhotoMode end,
			function(v) C.Camera.setPhotoMode(v); UI.refreshAll() end, "Hides the core GUI")

		local c = W.Section(p, "Death effects", "What happens when your character dies", false)
		toggle(c, "Wasted screen", "EnableWastedScreen")
		toggle(c, "Auto ragdoll", "EnableAutoRagdoll")
	end

	local function exportConfig()
		local str, err = Cfg.export()
		if not str then UI.toast("Export failed: " .. tostring(err)); return end
		UI.exportBox.Text = str
		if EXT.clipboard then
			local ok = pcall(EXT.clipboard, str)
			UI.toast(ok and "Config exported and copied" or "Config exported (copy failed)")
		else
			UI.toast("Config exported (no clipboard API: copy from box)")
		end
	end

	local STATE_COLOR = {
		HEALTHY = T.good, IDLE = T.sub, SUSPENDED = T.sub, INACTIVE = T.sub,
		DEGRADED = T.warn, WARNING = T.warn, RECOVERING = T.acc,
		DEPENDENCY_BLOCKED = T.warn, FAILING = T.bad, STALLED = T.bad, FAILED = T.bad,
	}
	local RESUMABLE = { DEGRADED = true, WARNING = true, FAILING = true, STALLED = true, SUSPENDED = true }

	local function controllerRow(name)
		live.rowCount = live.rowCount + 1
		return W.ControllerStatus(live.list, live.rowCount, name, function()
			UI.confirm("Ask the supervisor to resume " .. name .. "?", function()
				local ok, why = C.Advanced:RequestResume(name)
				UI.toast(ok and "Resume requested" or tostring(why))
				live.last = 0
			end)
		end)
	end

	local function updateDiagnostics()
		if C.Advanced and live.advBody and live.advBody.Visible then
			local st = C.Advanced:GetStatus()
			live.monitoring = st.monitoring
			live.showMonitoring()
			local res = st.resources or {}
			put(live.engine.value, tostring(st.engine))
			put(live.engine.note, st.monitoring and "Monitoring live" or "Paused: not live", st.monitoring and T.sub or T.warn)
			put(live.healthy.value, string.format("%s / %s", tostring(st.healthyCount), tostring(st.controllerCount)))
			put(live.healthy.note, "initialised")
			local warnings = st.warningCount or 0
			put(live.warnings.value, tostring(warnings), warnings > 0 and T.warn or T.good)
			put(live.warnings.note, tostring(st.resourceWarnings or 0) .. " resource")
			put(live.workload.value, tostring(st.workload))
			put(live.workload.note, st.baselineStable and "baseline stable" or "warming up")
			put(live.resources, string.format("conn %s  ·  inst %s  ·  threads %s", tostring(res.connections or "?"),
				tostring(res.instances or "?"), tostring(res.threads or "?")))
			local names = {}
			for name in pairs(st.controllers) do names[#names + 1] = name end
			table.sort(names)
			for _, name in ipairs(names) do
				local e = st.controllers[name]
				local v = live.rows[name]
				if not v then
					v = controllerRow(name)
					live.rows[name] = v
				end
				local color = STATE_COLOR[e.state] or T.sub
				local quiet = color == T.good or color == T.sub
				put(v.state, tostring(e.state), color)
				v.dot.BackgroundColor3 = color
				if v.edge then v.edge.Color = quiet and T.white or color; v.edge.Transparency = quiet and 0.92 or 0.45 end
				put(v.detail, e.lastError and tostring(e.lastError)
					or string.format("%s · err %d · %.2f ms", tostring(e.detail), e.totalFailures or 0, e.averageMs or 0),
					e.lastError and T.bad or T.sub)
				v.resume.Visible = RESUMABLE[e.state] == true
			end
		end
		if C.SceneIntel and live.sceneBody and live.sceneBody.Visible then
			local st = C.SceneIntel:GetStatus()
			live.sceneOn = st.enabled
			live.showScene()
			local n = st.snapshot
			local k = live.scene
			if n and n.lighting then
				put(k.biome, tostring(n.biome))
				put(k.setting, tostring(n.setting))
				put(k.env, tostring(n.environment))
				put(k.density, tostring(n.density))
				put(k.light, string.format("%s, %.1f h", tostring(n.lighting.phase), n.lighting.clockTime))
				put(k.weather, tostring(n.weather.name))
				put(k.water, n.water.nearby and "nearby" or "none nearby")
				put(k.parts, string.format("%d counted", n.parts.total))
				if not st.enabled then
					live.sceneBadge("PAUSED", T.sub)
				elseif n.flags.sceneStale then
					live.sceneBadge("STALE", T.warn)
				else
					live.sceneBadge("LIVE", T.good)
				end
			else
				live.sceneBadge("NO DATA", T.sub)
			end
			put(live.sceneErrors, string.format("Errors: %d", st.errorCount or 0), (st.errorCount or 0) > 0 and T.warn or T.sub)
		end
	end

	function B.diagnostics(p)
		live.rows, live.rowCount, live.monitoring, live.sceneOn = {}, 0, true, true
		local s = W.Section(p, "Controller supervisor · #27", "Health, resources and recovery", true)
		live.advBody = s
		local grid = W.Grid(s, 74, function(width) return (width >= 500) and 4 or 2 end, 12)
		live.engine = W.StatusCard(grid, 1, "ENGINE")
		live.healthy = W.StatusCard(grid, 2, "CONTROLLERS")
		live.warnings = W.StatusCard(grid, 3, "WARNINGS")
		live.workload = W.StatusCard(grid, 4, "WORKLOAD")
		local rr = W.Row(s, 30)
		live.resources = label(rr, "Waiting for data", 11, T.sub, T.mono)
		place(live.resources, 14, 1, -28, 29)
		live.showMonitoring = W.ModernToggle(s, "Health monitoring", function() return live.monitoring end, function(v)
			if C.Advanced and C.Advanced:SetMonitoring(v) then live.monitoring = v end
			live.showMonitoring()
			live.last = 0
		end)
		W.Actions(s, { { "Reset profiling counters", function()
			if C.Advanced then C.Advanced:ResetProfile(); UI.toast("Profiling counters reset") end
		end } })
		live.list = autoFrame(s)
		listLayout(live.list, 6)
		padding(live.list, 10, 10, 2, 10)

		local e = W.Section(p, "Scene intelligence · #28", "What the engine currently sees", true)
		live.sceneBody = e
		local br = W.Row(e, 40)
		place(label(br, "Snapshot", 12, T.sub), 14, 0, -120, 40)
		local badge, setBadge = W.Badge(br, 90)
		badge.AnchorPoint, badge.Position = Vector2.new(1, 0.5), UDim2.new(1, -14, 0.5, 0)
		live.sceneBadge = setBadge
		setBadge("NO DATA", T.sub)
		local tiles = W.Grid(e, 46, two, 12)
		live.scene = {}
		for i, d in ipairs({ { "biome", "BIOME" }, { "setting", "SETTING" }, { "env", "ENVIRONMENT" },
			{ "density", "DENSITY" }, { "light", "LIGHT" }, { "weather", "WEATHER" }, { "water", "WATER" }, { "parts", "PARTS" } }) do
			local tile = box(tiles, { BackgroundColor3 = T.base, BackgroundTransparency = 0.35, LayoutOrder = i }, 9)
			stroke(tile, T.white, 0.92)
			place(label(tile, d[2], 9, T.dim, T.bold), 10, 6, -16, 12)
			local v = label(tile, "-", 12, T.txt, T.bold)
			place(v, 10, 22, -16, 17)
			live.scene[d[1]] = v
		end
		local er = W.Row(e, 28)
		live.sceneErrors = label(er, "Errors: -", 11, T.sub)
		place(live.sceneErrors, 14, 1, -28, 27)
		live.showScene = W.ModernToggle(e, "Scene intelligence", function() return live.sceneOn end, function(v)
			if C.SceneIntel and C.SceneIntel:SetEnabled(v) then live.sceneOn = v end
			live.showScene()
			live.last = 0
		end)
	end

	function B.adv(p)
		B.diagnostics(p)
		local a = W.Section(p, "Multipliers", "Fine control over engine intensity", false)
		sliderC(a, "Post intensity", "PostIntensity", 0.05)
		sliderC(a, "Atmosphere intensity", "AtmosphereIntensity", 0.05)
		sliderC(a, "Animation speed", "AnimSpeed", 0.05)
		sliderC(a, "Scan distance", "ScanDistanceMult", 0.05)
		sliderC(a, "Scene interval", "SceneIntervalMult", 0.05)
		sliderC(a, "Night visibility", "NightVisibility", 0.05)
		sliderC(a, "Cinematic contrast", "CinematicContrast", 0.005, "%.3f")
		sliderC(a, "Adaptive sensitivity", "AdaptiveSensitivity", 0.05)
		sliderC(a, "Day cycle minutes", "CycleMinutes", 0.5, "%.1f")
		local b = W.Section(p, "Engine", "Opt-in engine integration", false)
		toggle(b, "Engine hooks (shadow/quality)", "EnableEngineHooks")
		toggle(b, "Request Future lighting", "EngineTechnology", "Opt-in")
		local c = W.Section(p, "Config", "Save, load, export and import", true)
		toggle(c, "Persist (executor files)", "Persist")
		toggle(c, "Auto-load saved config", "AutoLoad")
		W.Actions(c, { { "Save now", function()
			local ok, err = Cfg.save()
			UI.toast(ok and "Saved" or ("Not saved: " .. tostring(err)))
		end, "primary" }, { "Load saved", function()
			local ok, err = Cfg.load()
			if ok then applyLoaded() end
			UI.toast(ok and "Loaded" or ("Not loaded: " .. tostring(err)))
			UI.refreshAll()
		end } })
		local r = W.Row(c, 52)
		local field = box(r, { Position = UDim2.fromOffset(12, 6), Size = UDim2.new(1, -24, 0, 40),
			BackgroundColor3 = T.base, BackgroundTransparency = 0.15 }, 9)
		stroke(field, T.white, 0.86)
		UI.exportBox = make("TextBox", { Size = UDim2.new(1, -20, 1, 0), Position = UDim2.fromOffset(10, 0),
			BackgroundTransparency = 1, Text = "", PlaceholderText = "Paste config JSON here, then Import",
			TextColor3 = T.txt, PlaceholderColor3 = T.dim, TextSize = 12, Font = T.mono, TextXAlignment = T.left,
			ClearTextOnFocus = false, TextTruncate = Enum.TextTruncate.AtEnd }, field)
		W.Actions(c, { { "Export config", exportConfig }, { "Import config", function()
			local ok, res = Cfg.import(UI.exportBox.Text)
			if ok then
				applyLoaded()
				UI.toast("Imported " .. tostring(res) .. " values")
			else
				UI.toast("Import failed: " .. tostring(res))
			end
			UI.refreshAll()
		end } })
		local d = W.Section(p, "Reset", "Restore or unload", false)
		W.Actions(d, { { "Reset tuning sliders", function() Cfg.resetTune(); UI.refreshAll(); UI.toast("Tuning reset") end } })
		W.Actions(d, { { "Restore all defaults", function()
			UI.confirm("Restore every setting to its default?", function()
				Cfg.resetAll()
				applyQuality(CONFIG.Quality)
				UI.refreshAll()
				UI.toast("Defaults restored")
			end)
		end, "danger" }, { "Unload ON Shader", function()
			UI.confirm("Unload ON Shader and restore the game's own look?", function()
				Res.delay(0.05, function() if UI.onUnload then UI.onUnload() end end)
			end)
		end, "danger" } })
	end

	local LEVEL = {
		ERROR = { 3, "ERROR", T.bad },
		WARNING = { 2, "WARN", T.warn },
		WARN = { 2, "WARN", T.warn }, -- #27 and #28 log with this spelling
		DEBUG = { 1, "DEBUG", T.dim },
		INFO = { 1, "INFO", T.acc },
	}

	local function refreshLog()
		if not logPage then return end
		local buf = Diag.buf
		local shown, matched, errors, warnings = 0, 0, 0, 0
		for i = #buf, 1, -1 do
			local e = buf[i]
			local lv = LEVEL[e.level] or LEVEL.INFO
			if lv[1] == 3 then errors = errors + 1 elseif lv[1] == 2 then warnings = warnings + 1 end
			if lv[1] >= logFilter and (logQuery == ""
				or string.find(string.lower(lv[2] .. " " .. tostring(e.tag) .. " " .. tostring(e.msg)), logQuery, 1, true)) then
				matched = matched + 1
				if shown < #logPool then
					shown = shown + 1
					local v = logPool[shown]
					local seconds = math.max(0, math.floor((e.t or 0) - (State.startClock or 0)))
					put(v.level, lv[2], lv[3])
					put(v.tag, tostring(e.tag))
					put(v.at, string.format("+%d:%02d", math.floor(seconds / 60), seconds % 60))
					put(v.text, tostring(e.msg))
					v.level.BackgroundColor3 = lv[3]
					v.row.Visible = true
				end
			end
		end
		for i = shown + 1, #logPool do logPool[i].row.Visible = false end
		put(logSummary, (matched == 0) and "No matching entries"
			or string.format("Showing %d of %d matching, newest first", shown, matched))
		local captions = { "All " .. #buf, "Warnings + " .. (warnings + errors), "Errors " .. errors }
		for i, chip in ipairs(logChips) do
			put(chip, captions[i], (i == logFilter) and T.white or T.sub)
			chip.BackgroundColor3 = (i == logFilter) and T.deep or T.raise
		end
		local st = {}
		for _, c in ipairs(Order) do
			st[#st + 1] = c.name .. ": " .. (c.ok and "ok" or "inactive") .. ((c.errors or 0) > 0 and (" (" .. c.errors .. " err)") or "")
		end
		put(UI.statusLbl, table.concat(st, "\n"))
		Diag.dirty = false
	end

	local function copyLog()
		local lines = {}
		for _, e in ipairs(Diag.buf) do lines[#lines + 1] = string.format("[%s] %s: %s", e.level, e.tag, e.msg) end
		local text = table.concat(lines, "\n")
		if EXT.clipboard then
			UI.toast(pcall(EXT.clipboard, text) and "Log copied" or "Copy failed")
		else
			UI.toast("No clipboard API available")
		end
	end

	function B.log(p)
		local tools = W.GlassPanel(p, { Size = UDim2.new(1, 0, 0, 146), BackgroundColor3 = T.layer,
			BackgroundTransparency = 0.05, LayoutOrder = nextOrder() }, 14)
		local field = box(tools, { Position = UDim2.fromOffset(10, 10), Size = UDim2.new(1, -20, 0, 38),
			BackgroundColor3 = T.base, BackgroundTransparency = 0.1 }, 9)
		stroke(field, T.white, 0.86)
		local search: any = make("TextBox", { Size = UDim2.new(1, -20, 1, 0), Position = UDim2.fromOffset(10, 0),
			BackgroundTransparency = 1, Text = "", PlaceholderText = "Search tag or message", TextColor3 = T.txt,
			PlaceholderColor3 = T.dim, TextSize = 12, Font = T.font, TextXAlignment = T.left, ClearTextOnFocus = false }, field)
		if search then
			Res.connect(search:GetPropertyChangedSignal("Text"), function()
				logQuery = string.lower(search.Text)
				refreshLog()
			end)
		end
		for i = 1, 3 do
			local chip = make("TextButton", { Size = UDim2.new(1 / 3, -10, 0, 36), Position = UDim2.new((i - 1) / 3, (i == 1) and 10 or 5, 0, 54),
				BackgroundColor3 = T.raise, BackgroundTransparency = 0.25, BorderSizePixel = 0, Text = "", TextColor3 = T.sub,
				TextSize = 11, Font = T.bold, AutoButtonColor = false, TextTruncate = Enum.TextTruncate.AtEnd }, tools)
			corner(chip, 9)
			logChips[i] = chip
			Res.connect(chip.Activated, function() logFilter = i; refreshLog() end)
		end
		for i, d in ipairs({ { "Copy log", copyLog, "primary" }, { "Clear log", function() Diag.buf = {}; refreshLog() end } }) do
			local button = W.ActionButton(tools, d[1], d[2], d[3], i)
			button.Position = UDim2.new((i - 1) / 2, (i == 1) and 10 or 4, 0, 98)
			button.Size = UDim2.new(1 / 2, -14, 0, 38)
		end

		local status = W.Section(p, "Controller status", "Start-up state, error counts, debug", false)
		W.ModernToggle(status, "Debug logging", function() return Diag.debug end,
			function(v) Diag.debug = v; CONFIG.DebugMode = v; UI.refreshAll() end)
		local r = W.Row(status, 15 * #Order + 16)
		UI.statusLbl = label(r, "", 11, T.sub, T.mono)
		place(UI.statusLbl, 14, 6, -28, 15 * #Order + 4)
		UI.statusLbl.TextYAlignment = Enum.TextYAlignment.Top
		UI.statusLbl.TextTruncate = Enum.TextTruncate.None

		logSummary = label(p, "", 11, T.dim)
		logSummary.Size, logSummary.LayoutOrder = UDim2.new(1, 0, 0, 18), nextOrder()
		logPage = p
		for i = 1, 30 do logPool[i] = W.LogEntry(p) end
	end

	-- live status ------------------------------------------------------------------------------
	function UI.updateStatus()
		if not head.badge then return end
		local P = C.Perf
		local text, color = "LIVE", T.good
		if not CONFIG.VisualsEnabled then
			text, color = "PAUSED", T.sub
		elseif CONFIG.AdaptiveEnabled and P.level > 0 then
			text, color = "ADAPT L" .. P.level, T.warn
		end
		head.badge(text, color)
		if head.ballDot then head.ballDot.BackgroundColor3 = color end
	end

	local function fmtCounts()
		local rc = Res.counts()
		return string.format("%d conn, %d inst, %d thr, %d bind | water %d, mat %d, shadow-lights %d",
			rc.connections, rc.instances, rc.threads, rc.renderBinds, countKeys(C.Water.parts), countKeys(C.Mat.orig),
			C.Shadow.nLights or 0)
	end

	local function targetFps()
		return (PERF_MODES[CONFIG.AdaptiveMode] or PERF_MODES[2]).targetFps
	end

	local function drawGraph()
		local hero = dash.hero
		if not hero then return end
		local target, top = targetFps(), 60
		for _, v in ipairs(history) do top = math.max(top, v) end
		local offset = #hero.bars - #history
		for i, bar in ipairs(hero.bars) do
			local v = history[i - offset]
			if v then
				bar.Size = UDim2.new(1 / #hero.bars, -2, clamp(v / top, 0.04, 1), 0)
				bar.BackgroundColor3 = (v < 30 and T.bad) or (v < target and T.warn) or T.acc
			else
				bar.Size = UDim2.new(1 / #hero.bars, -2, 0, 2)
				bar.BackgroundColor3 = T.off
			end
		end
		hero.goal.Position = UDim2.fromScale(0, 1 - clamp(target / top, 0, 1))
	end

	local function sample()
		history[#history + 1] = C.Perf.fps
		if #history > 30 then table.remove(history, 1) end
	end

	function UI.updateDash()
		if not dash.hero then return end
		local P = C.Perf
		local mode = PERF_MODES[CONFIG.AdaptiveMode] or PERF_MODES[2]
		put(dash.hero.fps, string.format("%.0f", P.fps), (P.fps < 30 and T.bad) or (P.fps < 45 and T.warn) or T.txt)
		put(dash.hero.ms, string.format("%.1f ms", P.frameMs))
		put(dash.hero.target, string.format("line = %d fps target", mode.targetFps))

		local on = CONFIG.AdaptiveEnabled
		put(dash.adapt.value, on and string.format("Level %d / %d", P.level, mode.maxLevel) or "Off",
			(on and P.level > 0) and T.warn or T.txt)
		put(dash.adapt.note, on and (mode.name .. " mode") or "Fixed quality")
		for i, s in ipairs(dash.adaptSegs) do
			s.Visible = i <= mode.maxLevel
			s.BackgroundColor3 = (on and i <= P.level) and T.warn or T.off
		end

		put(dash.preset.value, QUALITY_NAMES[CONFIG.Quality] or "?")
		put(dash.preset.note, CONFIG.VisualsEnabled and ((LOOK_NAMES[CONFIG.Look] or "?") .. " look") or "Visuals off",
			CONFIG.VisualsEnabled and T.sub or T.warn)

		local online, errored = 0, 0
		for i, c in ipairs(Order) do
			if c.ok then online = online + 1 end
			if (c.errors or 0) > 0 then errored = errored + 1 end
			local s = dash.healthSegs[i]
			if s then s.BackgroundColor3 = (not c.ok and T.bad) or ((c.errors or 0) > 0 and T.warn) or T.good end
		end
		put(dash.health.value, string.format("%d / %d", online, #Order),
			(online < #Order and T.bad) or (errored > 0 and T.warn) or T.good)
		put(dash.health.note, (online < #Order and (#Order - online) .. " offline")
			or (errored > 0 and errored .. " with errors") or "All healthy")

		put(dash.mem.value, P.mem and string.format("%.0f MB", P.mem) or "n/a", P.memPressure and T.warn or T.txt)
		put(dash.mem.note, P.memPressure and "Memory pressure" or (P.mem and "Client total" or "Not reported"))

		put(dash.reason, string.format("%s  |  %s", on and mode.name or "off", tostring(P.lastReason)))
		put(dash.scene, string.format("%s  |  Weather: %s", tostring(C.Scene.biome), WEATHER_NAMES[CONFIG.WeatherIndex] or "?"))
		local st = C.Scan.stats
		put(dash.scan, string.format("%d jobs, last %d parts in %.1f ms  |  Persist: %s", st.jobs, st.lastParts,
			st.lastMs, Cfg.canPersist() and "yes" or "no"))
		put(dash.track, fmtCounts())
		put(dash.rt, string.format("%d rays/tick, %d/%d reflections", E.rtRays or 0, C.RT.visibleCount or 0, E.glints or 0))
		drawGraph()
	end

	local function ensurePage(i)
		local sf = pageFrames[i]
		if sf and not B.built[i] then
			B.built[i] = true
			safe("ui.build." .. PAGES[i], B.list[i], sf)
		end
	end

	function UI.setPage(i)
		local previous = UI.page
		UI.page = clamp(i, 1, #PAGES)
		closeDropdown()
		ensurePage(UI.page)
		for _, pf in ipairs(pageFrames) do pf.Position = UDim2.fromOffset(0, 0) end
		if UI.open and pageSp and UI.page ~= previous then
			pageSp.dir = (UI.page > previous) and 1 or -1
			pageSp.v, pageSp.vel = 1, 0
			springTo(pageSp, 0)
		end
		live.last = 0
		for k, pf in ipairs(pageFrames) do pf.Visible = (k == UI.page) end
		for k, it in ipairs(nav.items) do
			local on = k == UI.page
			it.text.TextColor3 = on and T.txt or T.sub
			it.tint(on and T.acc or T.sub)
		end
		put(head.title, PAGES[UI.page])
		put(head.sub, SUBTITLES[UI.page])
		springTo(tabSp, UI.page - 1, not UI.open)
		if UI.page == 1 then safe("ui.dash", UI.updateDash) end
		if UI.page == 6 then refreshLog() end
	end

	function UI.setOpen(on)
		on = on and true or false
		if on == UI.open then return end
		UI.open = on
		closeDropdown()
		if confirmFrame and not on then confirmFrame.Visible = false end
		if on then
			UI.layout()
			UI.refreshAll()
			UI.lastDash = 0
		end
		springTo(openSp, on and 1 or 0)
	end
	function UI.toggle() UI.setOpen(not UI.open) end

	function UI.setPos(v)
		local vp = viewport()
		local hw, hh = 27, 27
		if UI.open and UI.size then hw, hh = UI.size.X / 2, UI.size.Y / 2 end
		local minY = topInset() + hh + 6
		UI.pos = Vector2.new(clamp(v.X, hw + 6, math.max(hw + 6, vp.X - hw - 6)), clamp(v.Y, minY, math.max(minY, vp.Y - hh - 6)))
		UI.layout()
	end

	-- build -----------------------------------------------------------------------------------------
	function B.ball()
		ball = make("TextButton", { Name = "Ball", Size = UDim2.fromOffset(54, 54), AnchorPoint = Vector2.new(0.5, 0.5),
			BackgroundColor3 = T.base, BackgroundTransparency = 0.08, BorderSizePixel = 0, Text = "ON",
			TextColor3 = T.txt, TextSize = 16, Font = T.bold, AutoButtonColor = false, Active = true }, gui)
		corner(ball, 27)
		stroke(ball, T.acc, 0.25, 2)
		head.ballDot = box(ball, { Size = UDim2.fromOffset(10, 10), Position = UDim2.new(1, -13, 0, 3),
			BackgroundColor3 = T.good }, 5)
		bscale = make("UIScale", { Scale = 1 }, ball)
		Res.connect(ball.InputBegan, function(input)
			if isPress(input) and not UI.open then startMove(input, function() UI.setOpen(true) end) end
		end)
	end

	function B.shell()
		panel = make("Frame", { Name = "Panel", AnchorPoint = Vector2.new(0.5, 0.5), Size = UDim2.fromOffset(340, 480),
			BackgroundColor3 = T.base, BackgroundTransparency = 0.07, BorderSizePixel = 0, Visible = false,
			Active = true, ClipsDescendants = true }, gui)
		corner(panel, 20)
		glassStroke(panel, 0.55)
		pscale = make("UIScale", { Scale = 0.01 }, panel)
		-- accent light along the top edge and a soft specular wash under it
		local glow = box(panel, { Size = UDim2.new(1, 0, 0, 120), BackgroundColor3 = T.acc, BackgroundTransparency = 0 }, 20)
		fade(glow, 90, 0.9, 1)
		local line = box(panel, { Position = UDim2.new(0.08, 0, 0, 0), Size = UDim2.new(0.84, 0, 0, 2),
			BackgroundColor3 = T.acc, ZIndex = 6 })
		fade(line, 0, 1, 0.1, 1)

		-- header
		local header = box(panel, { BackgroundTransparency = 1, Active = true, ZIndex = 2 })
		head.frame = header
		place(label(header, "ON SHADER  ·  V26.1 APEX", 9, T.acc, T.bold), 14, 11, -160, 12)
		head.title = label(header, PAGES[1], 18, T.txt, T.bold)
		place(head.title, 14, 24, -160, 20)
		head.sub = label(header, SUBTITLES[1], 10, T.dim)
		place(head.sub, 14, 43, -160, 12)
		local badge, setBadge = W.Badge(header, 86)
		badge.Position = UDim2.new(1, -140, 0, 16)
		head.badge = setBadge
		local close = make("TextButton", { Size = UDim2.fromOffset(40, 40), Position = UDim2.new(1, -48, 0, 8),
			BackgroundColor3 = T.raise, BackgroundTransparency = 0.35, BorderSizePixel = 0, Text = "×",
			TextColor3 = T.txt, TextSize = 22, Font = T.font, AutoButtonColor = false, ZIndex = 3 }, header)
		corner(close, 12)
		stroke(close, T.white, 0.88)
		Res.connect(close.Activated, function() UI.setOpen(false) end)
		Res.connect(header.InputBegan, function(input) if isPress(input) then startMove(input, nil) end end)

		-- navigation
		local bar = W.GlassPanel(panel, { BackgroundColor3 = T.layer, BackgroundTransparency = 0.08, ZIndex = 3 }, 14, 0.84)
		nav.frame = bar
		local n = #PAGES
		nav.brand = box(bar, { Size = UDim2.new(1, 0, 0, 44), BackgroundTransparency = 1, Active = true })
		local mark = label(nav.brand, "ON", 17, T.txt, T.bold, T.center)
		mark.Size = UDim2.new(1, 0, 0, 30)
		mark.Position = UDim2.fromOffset(0, 5)
		box(nav.brand, { Size = UDim2.fromOffset(20, 2), AnchorPoint = Vector2.new(0.5, 0), Position = UDim2.new(0.5, 0, 0, 36),
			BackgroundColor3 = T.acc }, 1)
		Res.connect(nav.brand.InputBegan, function(input) if isPress(input) then startMove(input, nil) end end)
		nav.indicator = box(bar, { BackgroundColor3 = T.acc, BackgroundTransparency = 0.86 }, 10)
		stroke(nav.indicator, T.acc, 0.6)
		nav.mark = box(nav.indicator, { BackgroundColor3 = T.acc }, 1)
		tabSp = newSpring(0, 240, 24, function(v)
			if nav.compact then
				nav.indicator.Position = UDim2.new(v / n, 3, 0, 4)
			else
				nav.indicator.Position = UDim2.fromOffset(4, 48 + v * (nav.itemH or 44))
			end
		end)
		for i, name in ipairs(PAGES) do
			local b = make("TextButton", { BackgroundTransparency = 1, BorderSizePixel = 0, Text = "",
				AutoButtonColor = false, ZIndex = 3 }, bar)
			local icon, tint = W.Icon(b, name)
			local t = label(b, name, 10, T.sub, T.bold, T.center)
			nav.items[i] = { button = b, icon = icon, tint = tint, text = t }
			Res.connect(b.MouseEnter, function() t.TextColor3 = T.txt end)
			Res.connect(b.MouseLeave, function() t.TextColor3 = (i == UI.page) and T.txt or T.sub end)
			Res.connect(b.Activated, function() UI.setPage(i) end)
		end

		-- pages
		local area = box(panel, { BackgroundTransparency = 1, ClipsDescendants = true, ZIndex = 2 })
		head.area = area
		pageSp = newSpring(0, 300, 32, function(v)
			local pf = pageFrames[UI.page]
			if pf then pf.Position = UDim2.fromOffset(v * 18 * (pageSp.dir or 1), 0) end
		end)
		B.list = { B.home, B.look, B.world, B.cam, B.adv, B.log }
		for i = 1, n do
			local sf = make("ScrollingFrame", { Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, BorderSizePixel = 0,
				ScrollBarThickness = 3, ScrollBarImageColor3 = T.acc, CanvasSize = UDim2.new(),
				AutomaticCanvasSize = Enum.AutomaticSize.Y, ScrollingDirection = Enum.ScrollingDirection.Y,
				Visible = false, ElasticBehavior = Enum.ElasticBehavior.Never, ZIndex = 2 }, area)
			listLayout(sf, 8)
			padding(sf, 10, 12, 4, 36)
			pageFrames[i] = sf
		end
	end

	function B.overlays()
		toastBox = box(panel, { Size = UDim2.new(1, -28, 0, 38), AnchorPoint = Vector2.new(0.5, 1),
			Position = UDim2.new(0.5, 0, 1, -12), BackgroundColor3 = T.raise, BackgroundTransparency = 0.02,
			Visible = false, ZIndex = 8 }, 10)
		glassStroke(toastBox, 0.6)
		box(toastBox, { Position = UDim2.fromOffset(8, 9), Size = UDim2.fromOffset(3, 20), BackgroundColor3 = T.acc }, 2)
		toastLbl = label(toastBox, "", 12, T.txt)
		place(toastLbl, 20, 0, -28, 38)

		confirmFrame = make("TextButton", { Text = "", AutoButtonColor = false, Size = UDim2.fromScale(1, 1),
			BackgroundColor3 = rgb(0, 0, 0), BackgroundTransparency = 0.4, BorderSizePixel = 0, Visible = false,
			Active = true, ZIndex = 20 }, panel)
		corner(confirmFrame, 20)
		local cbox = W.GlassPanel(confirmFrame, { Size = UDim2.new(0.84, 0, 0, 160), AnchorPoint = Vector2.new(0.5, 0.5),
			Position = UDim2.fromScale(0.5, 0.5), BackgroundColor3 = T.card, BackgroundTransparency = 0.02, ZIndex = 21 }, 16, 0.6)
		make("UISizeConstraint", { MaxSize = Vector2.new(360, 160) }, cbox)
		place(label(cbox, "CONFIRM ACTION", 10, T.warn, T.bold, T.center), 12, 14, -24, 12)
		confirmMsg = label(cbox, "", 13, T.txt, T.font, T.center)
		place(confirmMsg, 16, 34, -32, 58)
		confirmMsg.TextWrapped, confirmMsg.TextTruncate = true, Enum.TextTruncate.None
		local cancel = W.ActionButton(cbox, "Cancel", function() confirmFrame.Visible = false; confirmFn = nil end, nil, 1)
		cancel.Position, cancel.Size = UDim2.new(0, 12, 1, -56), UDim2.new(0.5, -18, 0, 44)
		local ok = W.ActionButton(cbox, "Confirm", function()
			local f = confirmFn
			confirmFn, confirmFrame.Visible = nil, false
			if f then safe("ui.confirm", f) end
		end, "danger", 2)
		ok.Position, ok.Size = UDim2.new(0.5, 6, 1, -56), UDim2.new(0.5, -18, 0, 44)
	end

	function UI.Init(self)
		gui = make("ScreenGui", { Name = "ON_UI_v26", ResetOnSpawn = false, IgnoreGuiInset = true, DisplayOrder = 50,
			ZIndexBehavior = Enum.ZIndexBehavior.Sibling })
		if not gui then Diag.log("ERROR", "ui", "could not create ScreenGui"); return end
		if not tryParent(gui) then
			Res.destroy(gui)
			gui = nil
			Diag.log("ERROR", "ui", "no valid GUI parent (gethui/PlayerGui/CoreGui)")
			return
		end
		self.gui = gui
		local vp = viewport()
		UI.pos = Vector2.new(clamp(vp.X * 0.08, 40, 90), clamp(vp.Y * 0.3, 60, 220))
		nav.w, nav.h, nav.contentW = nil, nil, nil

		B.ball()
		B.shell()
		B.overlays()

		-- one spring morphs ball <-> panel through a single UIScale each
		openSp = newSpring(0, 210, 25, function(v)
			local pv = clamp(v, 0, 1.06)
			pscale.Scale = math.max(pv, 0.01)
			panel.Visible = v > 0.03
			local bs = clamp(1 - v * 1.15, 0, 1)
			bscale.Scale = math.max(bs, 0.01)
			ball.Visible = bs > 0.03
		end)

		-- global drag handling (single connections)
		Res.connect(UserInputService.InputChanged, function(input)
			if not drag then return end
			local t = input.UserInputType
			if drag.input.UserInputType == Enum.UserInputType.Touch then
				if input ~= drag.input then return end
			elseif t ~= Enum.UserInputType.MouseMovement then
				return
			end
			if drag.kind == "pending" then
				local d = Vector2.new(input.Position.X, input.Position.Y) - drag.start
				if math.abs(d.X) > 6 and math.abs(d.X) > math.abs(d.Y) then
					drag.kind = "slider"
					setScroll(false)
				elseif math.abs(d.Y) > 6 then
					drag = nil
					return
				end
			end
			if drag.kind == "slider" then
				drag.S.set(sliderValue(drag.S, input.Position.X))
				drag.S.show()
			elseif drag.kind == "move" then
				local d = Vector2.new(input.Position.X, input.Position.Y) - drag.start
				if d.Magnitude > 8 then drag.moved = true end
				if drag.moved then UI.setPos(drag.pos0 + d) end
			end
		end)
		Res.connect(UserInputService.InputEnded, function(input)
			if not drag then return end
			local dt = drag.input.UserInputType
			if dt == Enum.UserInputType.Touch then
				if input == drag.input then endDrag() end
			elseif input.UserInputType == Enum.UserInputType.MouseButton1 then
				endDrag()
			end
		end)
		Res.connect(gui:GetPropertyChangedSignal("AbsoluteSize"), function() UI.layout() end)

		UI.layout()
		UI.setPage(1)
		onRefresh(UI.updateStatus)
		UI.lastDash = 0
		self.ok = true
	end

	function UI.Update(self, dt)
		if not self.ok then return end
		stepSprings(dt)
		if drag and drag.input then
			local st = drag.input.UserInputState
			if st == Enum.UserInputState.End or st == Enum.UserInputState.Cancel then endDrag() end
		end
		local now = os.clock()
		if now - (UI.lastDash or 0) > 0.5 then
			UI.lastDash = now
			UI.updateStatus() -- also drives the dot on the closed floating button
			if UI.open then
				if UI.page == 1 then
					sample()
					UI.updateDash()
				end
				if UI.page == 3 and live.time and not (drag and drag.S == live.time) then live.time.show() end
				if UI.page == 6 and Diag.dirty then refreshLog() end
			end
		end
		-- diagnostics copy supervisor tables, so they refresh at 1 Hz and only when visible
		if UI.open and UI.page == 5 and now - (live.last or 0) > 1 then
			live.last = now
			safe("ui.diagnostics", updateDiagnostics)
		end
	end

	function UI.Shutdown(self)
		drag, openDD = nil, nil
		active = {}
		for _, t in ipairs({ UI.refreshers, UI.reflows, pageFrames, nav.items, head, dash, history, logPool, logChips, live, B.list, B.built }) do
			table.clear(t)
		end
		logPage, logSummary, logQuery, logFilter = nil, nil, "", 1
		toastBox, toastLbl, confirmFrame, confirmMsg, confirmFn = nil, nil, nil, nil, nil
		nav.frame, nav.w, nav.h, nav.contentW = nil, nil, nil, nil
		Res.destroy(gui)
		gui, panel, ball = nil, nil, nil
		self.gui = nil
	end
	UI.Suspend = function(self) UI.setOpen(false) end
end) -- UIController definition


-- #24 MAIN UPDATE, SCHEDULER, START-UP, CLEANUP, PUBLIC API ------------------------------
-- V26.1 APEX STABILITY UPDATE
--
-- Goals:
-- - Isolate controller failures.
-- - Track consecutive errors instead of lifetime errors.
-- - Protect scan, scheduler and settings operations.
-- - Correct initial visual suspension state.
-- - Avoid redundant settings notifications.
-- - Preserve controller execution order and existing APIs.

local MainState = {
	validateT = 0,
	validateInterval = 0.5,
	seenConfig = {},
	seenTune = {},
	lastVisual = nil,
	lastPerfSignature = "",
}

local FrameF = nil

local MAX_CTRL_ERRORS = 25
local MAX_FRAME_DT = 0.25

-- DIAGNOSTIC HELPERS ----------------------------------------------------------------

local function mainLog(level, tag, message)
	pcall(function()
		Diag.log(level, tag, tostring(message))
	end)
end

local function mainCall(tag, fn, ...)
	if type(fn) ~= "function" then
		return false, "missing function"
	end

	local ok, result = pcall(fn, ...)
	if not ok then
		mainLog("ERROR", tag, result)
		return false, result
	end

	return true, result
end

local function mainSafe(tag, fn, ...)
	if type(safe) == "function" then
		local ok, result = pcall(safe, tag, fn, ...)
		if not ok then
			mainLog("ERROR", tag, result)
			return false, result
		end
		return true, result
	end

	return mainCall(tag, fn, ...)
end

-- CONFIG CHANGE DETECTION -----------------------------------------------------

-- Compares primitive values against the last seen copy without building
-- strings or temporary tables. Returns true when anything was added, changed
-- or removed.
local function trackChanges(source, store)
	local changed = false

	for key, value in pairs(source) do
		local kind = type(value)

		if kind == "string" or kind == "number" or kind == "boolean" then
			if value ~= value then value = "invalid-number" end

			if store[key] ~= value then
				store[key] = value
				changed = true
			end
		end
	end

	for key in pairs(store) do
		if source[key] == nil then
			store[key] = nil -- clearing an existing field is allowed during traversal
			changed = true
		end
	end

	return changed
end

local function performanceSignature()
	local P = C.Perf

	if not P then
		return "no-performance-controller"
	end

	local level = tonumber(P.level) or 0
	local scanMs = tonumber(P.scanMsAvg) or 0

	return string.format(
		"level=%.2f;scan=%.1f",
		level,
		scanMs
	)
end

-- CONTROLLER EXECUTION -------------------------------------------------------------

local function runCtrl(ctrl, dt, F)
	if type(ctrl) ~= "table" or not ctrl.ok then
		return nil
	end

	local update = ctrl.Update

	if type(update) ~= "function" then
		return nil
	end

	local ok, result = pcall(update, ctrl, dt, F)

	if ok then
		-- Consecutive failure counter: successful execution resets it.
		ctrl.errors = 0
		ctrl.lastError = nil
		return result
	end

	ctrl.errors = (tonumber(ctrl.errors) or 0) + 1
	ctrl.lastError = tostring(result)

	mainLog("ERROR", ctrl.name or "controller", result)

	if ctrl.errors >= MAX_CTRL_ERRORS then
		ctrl.ok = false

		mainLog(
			"ERROR",
			ctrl.name or "controller",
			"disabled after " .. tostring(MAX_CTRL_ERRORS)
				.. " consecutive update errors"
		)

		if type(ctrl.Suspend) == "function" then
			mainSafe(
				tostring(ctrl.name) .. ".Suspend",
				ctrl.Suspend,
				ctrl
			)
		end
	end

	return nil
end

-- FLAG SIGNATURE -------------------------------------------------------------------

local function flagSignature()
	local parts = {
		tostring(CONFIG.Quality),
		tostring(CONFIG.BiomeOverride),
		tostring(CONFIG.VisualsEnabled),
	}

	for _, key in ipairs(FLAG_KEYS) do
		parts[#parts + 1] = CONFIG[key] == true and "1" or "0"
	end

	return table.concat(parts, "|")
end

-- SETTINGS REFRESH -----------------------------------------------------------------

local function refreshEffectiveSettings(forceNotify)
	local ok, err = pcall(Settings.recompute)

	if not ok then
		mainLog("ERROR", "settings.recompute", err)
		return false
	end

	if forceNotify or Settings.changed() then
		mainSafe(
			"settings.notify",
			Settings.notify
		)
	end

	return true
end

-- VISUALS SUSPENSION ---------------------------------------------------------------

local function setVisuals(on)
	on = on == true

	if MainState.lastVisual == on then
		return
	end

	MainState.lastVisual = on
	State.Suspended = not on

	if not on then
		-- Reverse order: downstream visual controllers suspend first.
		for i = #Order, 1, -1 do
			local controller = Order[i]

			if controller ~= C.UI
				and controller.ok
				and type(controller.Suspend) == "function" then

				mainSafe(
					tostring(controller.name) .. ".Suspend",
					controller.Suspend,
					controller
				)
			end
		end

		mainLog("INFO", "visuals", "disabled; game look restored")
	else
		-- Recalculate settings before resuming visual controllers.
		refreshEffectiveSettings(true)

		for _, controller in ipairs(Order) do
			if controller ~= C.UI
				and controller.ok
				and type(controller.Resume) == "function" then

				mainSafe(
					tostring(controller.name) .. ".Resume",
					controller.Resume,
					controller
				)
			end
		end

		if C.Scan and type(C.Scan.invalidate) == "function" then
			mainSafe("scan.invalidate", C.Scan.invalidate)
		end

		mainLog("INFO", "visuals", "enabled")
	end
end

-- CONFIG VALIDATION ---------------------------------------------------------------

local function validateConfiguration()
	local ok, result = pcall(Cfg.validate)

	if not ok then
		mainLog("ERROR", "config.validate", result)
		return false
	end

	if result == false then
		return false
	end

	return true
end

-- MAIN FRAME UPDATE ---------------------------------------------------------------

local function mainUpdate(dt)
	if not Res.alive then
		return
	end

	if not isnum(dt) or dt <= 0 then
		return
	end

	-- Perf must see the real frame time, or its stall filter can never trigger.
	local rawDt = dt

	-- Prevent extreme frame spikes from destabilizing interpolation.
	dt = clamp(dt, 0.0001, MAX_FRAME_DT)

	-- UI and performance monitoring remain active while visuals are disabled.
	runCtrl(C.UI, dt)
	runCtrl(C.Perf, rawDt)

	-- Periodic configuration validation.
	MainState.validateT = MainState.validateT + dt

	if MainState.validateT >= MainState.validateInterval then
		MainState.validateT = 0

		if validateConfiguration() then
			local configDiff = trackChanges(CONFIG, MainState.seenConfig)
			local tuneDiff = trackChanges(TUNE, MainState.seenTune)
			local newPerfSignature = performanceSignature()

			local configChanged = configDiff or tuneDiff

			local perfChanged =
				newPerfSignature ~= MainState.lastPerfSignature

			if configChanged or perfChanged then
				MainState.lastPerfSignature = newPerfSignature

				refreshEffectiveSettings(false)

				-- Invalidate scanning when relevant settings change.
				if configChanged then
					local sig = flagSignature()

					if sig ~= MainState.flagSig then
						MainState.flagSig = sig

						if C.Scan
							and type(C.Scan.invalidate) == "function" then

							mainSafe(
								"scan.invalidate",
								C.Scan.invalidate
							)
						end
					end
				end
			end
		end
	end

	-- This runs on the first frame, even if VisualsEnabled starts false.
	setVisuals(CONFIG.VisualsEnabled)

	if not CONFIG.VisualsEnabled then
		return
	end

	-- Independent environmental controllers.
	runCtrl(C.Weather, dt)
	runCtrl(C.Scene, dt)

	-- Lighting generates the shared frame data used by dependent controllers.
	local F = runCtrl(C.Light, dt)

	if F then
		FrameF = F

		runCtrl(C.Atmos, dt, F)
		runCtrl(C.Post, dt, F)
		runCtrl(C.Water, dt, F)

		if F.vg ~= nil then
			runCtrl(C.Overlay, dt, F.vg)
		else
			runCtrl(C.Overlay, dt, F)
		end
	end

	-- Independent visual effects.
	runCtrl(C.RT, dt)
	runCtrl(C.Foliage, dt)
	runCtrl(C.CharShadow, dt)
	runCtrl(C.Mat, dt)
	runCtrl(C.Smoke, dt)

	-- Scan pumping is isolated so a scan failure cannot abort the frame.
	if C.Scan and C.Scan.ok and type(C.Scan.pump) == "function" then
		local ok, err = pcall(C.Scan.pump, E.budget)

		if not ok then
			mainLog("ERROR", "ScanController.pump", err)

			C.Scan.errors = (tonumber(C.Scan.errors) or 0) + 1

			if C.Scan.errors >= MAX_CTRL_ERRORS then
				C.Scan.ok = false

				mainLog(
					"ERROR",
					"ScanController",
					"disabled after repeated pump failures"
				)

				if type(C.Scan.Suspend) == "function" then
					mainSafe(
						"ScanController.Suspend",
						C.Scan.Suspend,
						C.Scan
					)
				end
			end
		else
			C.Scan.errors = 0
			C.Scan.lastError = nil
		end
	end
end

-- SCHEDULER ------------------------------------------------------------------------

local function schedulerLoop()
	local nScan = 0
	local nAnalyze = 0
	local nBiome = 0

	while Res.alive do
		local waitT = 1

		if CONFIG.VisualsEnabled then
			local now = os.clock()

			-- Spatial scanning.
			if now >= nScan then
				if C.Scan and C.Scan.ok
					and type(C.Scan.begin) == "function" then

					mainSafe(
						"scan.begin",
						C.Scan.begin
					)
				end

				nScan = now + settingNumber(
					E.scanInterval,
					1,
					0.15,
					20
				)
			end

			-- Scene analysis.
			if now >= nAnalyze then
				if C.Scene and C.Scene.ok
					and type(C.Scene.analyze) == "function" then

					mainSafe(
						"scene.analyze",
						C.Scene.analyze
					)
				end

				nAnalyze = now + settingNumber(
					E.analyzeInterval,
					1,
					0.05,
					8
				)
			end

			-- Biome sampling.
			if now >= nBiome then
				if C.Scene and C.Scene.ok
					and type(C.Scene.sampleBiomes) == "function" then

					mainSafe(
						"scene.biomes",
						C.Scene.sampleBiomes
					)
				end

				local interval = settingNumber(
					E.biomeInterval,
					3,
					0,
					30
				)

				if interval <= 0 then
					interval = 3
				end

				nBiome = now + interval
			end

			now = os.clock()

			local nextTask = math.min(
				nScan,
				nAnalyze,
				nBiome
			)

			waitT = clamp(nextTask - now, 0.1, 1)
		else
			-- Avoid stale overdue task timestamps after suspension.
			local now = os.clock()

			nScan = now + 0.5
			nAnalyze = now + 0.5
			nBiome = now + 1

			waitT = 0.5
		end

		local ok, err = pcall(task.wait, waitT)

		if not ok then
			mainLog("ERROR", "scheduler.wait", err)
			break
		end
	end
end

-- #25 CLEANUP + PUBLIC API ------------------------------------------------------------

local function apiRefresh()
	if C.UI and type(C.UI.refreshAll) == "function" then
		pcall(C.UI.refreshAll)
	end
end

local function cleanup()
	if Res.cleaned then return end

	Res.cleaned = true
	Res.alive = false

	-- Unbind render callbacks first.
	for name in pairs(Res.binds) do
		pcall(function()
			RunService:UnbindFromRenderStep(name)
		end)
	end
	Res.binds = {}

	-- Shut down controllers in reverse initialization order.
	for i = #Order, 1, -1 do
		local c = Order[i]
		if c and type(c.Shutdown) == "function" then
			safe(c.name .. ".Shutdown", c.Shutdown, c)
		end
		if c then c.ok = false end
	end

	-- Extra protection if the death controller was not registered.
	if C.Death and type(C.Death.shutdown) == "function" then
		safe("death.shutdown", C.Death.shutdown)
	end

	-- Cancel tracked threads.
	local currentThread = coroutine.running()
	for i = #Res.threads, 1, -1 do
		local th = Res.threads[i]
		if th and th ~= currentThread then
			pcall(task.cancel, th)
		end
	end
	Res.threads = {}

	-- Disconnect tracked connections.
	for conn in pairs(Res.conns) do
		pcall(function()
			conn:Disconnect()
		end)
	end
	Res.conns = {}

	-- Destroy remaining tracked instances.
	for inst in pairs(Res.insts) do
		pcall(function()
			inst:Destroy()
		end)
	end
	Res.insts = {}

	-- Clear both environments independently.
	local function clearAPI(holder)
		if type(holder) ~= "table" then return end
		pcall(function()
			if holder.ONShader == C.API then
				holder.ONShader = nil
			end
		end)
	end

	clearAPI(_G)
	clearAPI(EXEC_ENV)

	pcall(print, "[ON Shader] cleaned up.")
end

local function resolveIndex(list, name)
	if type(list) ~= "table" or name == nil then
		return nil
	end

	local key = tostring(name):lower()

	for i, n in ipairs(list) do
		if type(n) == "string" and n:lower() == key then
			return i
		end
	end

	return nil
end

local EFFECT_KEYS = {}

for _, e in ipairs(SCHEMA) do
	if e.kind == "bool" and string.sub(e.key, 1, 6) == "Enable" then
		EFFECT_KEYS[string.sub(e.key, 7):lower()] = e.key
		EFFECT_KEYS[e.key:lower()] = e.key
	end
end

local API = {
	Version = VERSION,
	Cleanup = cleanup,
	Config = CONFIG,
	Tune = TUNE,
	Looks = LOOKS,
	QualityLevels = QP,
}

local function apiReady()
	return Res.alive and not Res.cleaned
end

function API.SetTime(h)
	if not apiReady() then return false end

	if h == nil then
		CONFIG.LockTime = nil
	elseif isnum(h) then
		CONFIG.LockTime = h % 24
		CONFIG.CycleDay = false
	else
		return false
	end

	apiRefresh()
	return true
end

function API.SetQuality(q)
	if not apiReady() then return false end

	local idx
	if isnum(q) then
		idx = math.floor(q)
	else
		idx = resolveIndex(QUALITY_NAMES, q)
	end

	if not idx or idx < 1 or idx > #QP then
		return false
	end

	local ok = pcall(applyQuality, idx)
	if not ok then return false end

	apiRefresh()
	return true
end

function API.SetPreset(name)
	if not apiReady() or name == nil then return false end

	local key = tostring(name):lower()
	if LOOK_ALIASES[key] then
		key = LOOK_ALIASES[key]:lower()
	end

	local idx = resolveIndex(LOOK_NAMES, key)
	if not idx then return false end

	CONFIG.Look = idx
	apiRefresh()
	return true
end

function API.SetEffect(name, enabled)
	if not apiReady() or name == nil or type(enabled) ~= "boolean" then
		return false
	end

	local key = EFFECT_KEYS[tostring(name):lower()]
	if not key then return false end

	CONFIG[key] = enabled

	for _, fk in ipairs(FLAG_KEYS) do
		if fk == key then
			markCustom()
			break
		end
	end

	apiRefresh()
	return true
end

function API.SetAdaptive(enabled)
	if not apiReady() or type(enabled) ~= "boolean" then
		return false
	end

	CONFIG.AdaptiveEnabled = enabled
	apiRefresh()
	return true
end

function API.SetWeather(name)
	if not apiReady() then return false end

	local idx
	if isnum(name) then
		idx = math.floor(name)
	else
		idx = resolveIndex(WEATHER_NAMES, name)
	end

	if not idx or idx < 1 or idx > #WEATHER then
		return false
	end

	if not C.Weather or type(C.Weather.setIndex) ~= "function" then
		return false
	end

	local ok = pcall(C.Weather.setIndex, idx)
	if not ok then return false end

	apiRefresh()
	return true
end

function API.SetBiome(name)
	if not apiReady() then return false end

	local idx
	if isnum(name) then
		idx = math.floor(name)
	else
		idx = resolveIndex(BIOME_OVERRIDE_NAMES, name)
	end

	if not idx or idx < 1 or idx > #BIOME_OVERRIDE_NAMES then
		return false
	end

	CONFIG.BiomeOverride = idx
	apiRefresh()
	return true
end

function API.GetStatus()
	local P = C.Perf

	local ctrls = {}
	for _, c in ipairs(Order) do
		ctrls[c.name] = {
			ok = c.ok,
			errors = c.errors or 0,
		}
	end

	return {
		version = VERSION,
		alive = Res.alive,
		visuals = CONFIG.VisualsEnabled,
		quality = QUALITY_NAMES[CONFIG.Quality],
		look = LOOK_NAMES[CONFIG.Look],
		weather = WEATHER_NAMES[CONFIG.WeatherIndex],
		biome = C.Scene and C.Scene.biome,

		adaptive = {
			enabled = CONFIG.AdaptiveEnabled,
			mode = PERF_MODE_NAMES[CONFIG.AdaptiveMode],
			level = P.level,
			fps = P.fps,
			frameMs = P.frameMs,
			memoryMb = P.mem,
			lastReason = P.lastReason,
		},

		tracked = Res.counts(),

		scan = {
			jobs = C.Scan.stats.jobs,
			lastParts = C.Scan.stats.lastParts,
			lastMs = C.Scan.stats.lastMs,
		},

		controllers = ctrls,
		persistence = Cfg.canPersist(),
	}
end

function API.ResetConfig()
	if not apiReady() then return false end

	local ok = pcall(function()
		Cfg.resetAll()
		applyQuality(CONFIG.Quality)
	end)

	if not ok then return false end

	apiRefresh()
	return true
end

function API.ExportConfig()
	if not apiReady() then return nil, "Shader is not running" end

	local ok, result = pcall(Cfg.export)
	if not ok then return nil, tostring(result) end

	return result
end

function API.ImportConfig(str)
	if not apiReady() then return false, "Shader is not running" end
	if type(str) ~= "string" then return false, "Expected a config string" end

	local ok, imported, result = pcall(Cfg.import, str)

	if not ok then
		return false, tostring(imported)
	end

	if not imported then
		return false, result
	end

	local applied, applyError = pcall(applyLoaded)
	if not applied then
		return false, tostring(applyError)
	end

	apiRefresh()
	return true, result
end

function API.SavePreset()
	if not apiReady() then return false end

	local ok, snapshot = pcall(Cfg.snapshot)
	if not ok or snapshot == nil then return false end

	State.SavedPreset = snapshot
	return true
end

function API.LoadPreset()
	if not apiReady() or not State.SavedPreset then
		return false
	end

	local ok = pcall(function()
		Cfg.apply(State.SavedPreset)
		applyLoaded()
	end)

	if not ok then return false end

	apiRefresh()
	return true
end

function API.ResetSettings()
	if not apiReady() then return false end

	local ok = pcall(function()
		Cfg.resetTune()
		CONFIG.Look = 6
		CONFIG.WeatherIndex = 1
		CONFIG.FogColorIndex = 1

		Settings.recompute()
		Settings.notify()
	end)

	if not ok then return false end

	apiRefresh()
	return true
end

C.API = API


-- #26 START-UP ------------------------------------------------------------------------

local function startup()
	if Res.cleaned or not Res.alive then
		error("Resource manager is not available")
	end

	Diag.debug = CONFIG.DebugMode

	Boot.try("leftover cleanup", function()
		sweepLeftovers()
		sweepGuis()
	end)

	-- A damaged config file or unsupported file API must not stop start-up.
	Boot.try("configuration", function()
		Cfg.validate()

		local loaded = false

		if Cfg.canPersist() then
			local before = Cfg.snapshot()
			local loadCall, loadResult = pcall(Cfg.load)

			if loadCall and loadResult and CONFIG.AutoLoad then
				loaded = true
			else
				Cfg.resetAll()
				Cfg.apply(before)
			end
		end

		if loaded then
			applyLoaded()
		else
			applyQuality(CONFIG.Quality)
		end
	end)

	Boot.enter("registry: " .. tostring(#Order) .. " controllers")
	Boot.enter("controller initialization")

	-- Initialize each controller independently.
	for _, c in ipairs(Order) do
		if c == C.UI then Boot.enter("UI initialization") end

		local ok, err = pcall(c.Init, c)

		if not ok then
			c.ok = false
			Boot.failed[#Boot.failed + 1] = tostring(c.name) .. " init: " .. tostring(err)
			Diag.log("ERROR", c.name, "init failed: " .. tostring(err))
		else
			c.ok = true
		end
	end

	Boot.try("settings", function()
		Settings.recompute()
		MainState.flagSig = flagSignature()
	end)

	-- Apply engine hooks after controller initialization.
	if C.Light and C.Light.ok then
		safe("hooks", C.Light.applyEngineHooks)
	end

	Boot.try("settings notify", Settings.notify)

	-- UI unload cleanup.
	if C.UI then
		C.UI.onUnload = cleanup
	end

	if C.Death then
		Boot.try("death screen bind", function() C.Death.bind(getChar()) end)
	end

	if LocalPlayer then
		Res.connect(LocalPlayer.CharacterAdded, function(char)
			if C.Death then
				C.Death.bind(char)
			end

			if C.Camera then
				C.Camera.triggerBlink(0.35)
			end

			if C.Scan then
				C.Scan.invalidate()
			end
		end)
	end

	Res.connect(Players.PlayerRemoving, function(player)
		if player == LocalPlayer then
			cleanup()
		end
	end)

	Res.connect(Workspace:GetPropertyChangedSignal("CurrentCamera"), function()
		if C.Scan then
			C.Scan.invalidate()
		end

		local cam = Workspace.CurrentCamera
		if cam and C.Camera then
			if not C.Camera.fovTouched then
				C.Camera.origFov = cam.FieldOfView
			end
		end
	end)

	Res.connect(Workspace.ChildAdded, function(child)
		if child:IsA("Terrain") then
			Terrain = child
		end
	end)

	Res.connect(UserInputService.InputBegan, function(input, processed)
		if processed then return end

		if input.KeyCode == CONFIG.FlashlightKey
			and CONFIG.EnableFlashlight
			and CONFIG.VisualsEnabled then

			State.FlashlightOn = not State.FlashlightOn
			apiRefresh()

		elseif input.KeyCode == CONFIG.MenuKey then
			if C.UI and C.UI.toggle then
				C.UI.toggle()
			end
		end
	end)

	Boot.enter("main loop installation")

	-- BindToRenderStep is preferred (ordering); RenderStepped is the standard fallback.
	local function install(name, priority, fn)
		if Res.bindRender(name, priority, fn) then return true end
		pcall(warn, "[ON Shader] compat: BindToRenderStep failed for " .. name .. "; using RenderStepped")
		return Res.connect(RunService.RenderStepped, fn) ~= nil
	end

	-- Camera effects run after the default camera script.
	if C.Camera and C.Camera.Step then
		install("ON_Camera", Enum.RenderPriority.Camera.Value + 1, C.Camera.Step)
	end

	-- Main visual update runs at the end of the frame.
	local firstFrame = false
	local installed = install("ON_Main", Enum.RenderPriority.Last.Value, function(dt)
		if not firstFrame then
			firstFrame = true
			pcall(print, "[ON Shader] boot: main loop running")
		end
		local ok, err = pcall(mainUpdate, dt)
		if not ok then
			Diag.log("ERROR", "main", err)
		end
	end)
	if not installed then
		error("could not install the main loop")
	end
	Res.delay(5, function()
		if not firstFrame then
			Diag.log("ERROR", "boot", "main loop was installed but no frame has run")
			Boot.notify("Main loop is not running; visuals are inactive.")
		end
	end)

	Res.spawn(schedulerLoop)

	Diag.log(
		"INFO",
		"init",
		"v" .. VERSION .. " ready; ON ball / RightShift = menu, F = flashlight"
	)

	-- Report honestly: "ready" with a missing UI or controller is called out.
	local ui = C.UI
	local parent = nil
	pcall(function() parent = ui.gui.Parent end)
	if not (ui and ui.ok and parent) then
		Boot.failed[#Boot.failed + 1] = "UI did not appear (engine is running without it)"
	else
		pcall(print, "[ON Shader] boot: UI parented to " .. tostring(parent.Name))
	end

	if #Boot.failed == 0 then
		Boot.enter("ready")
	else
		Boot.enter("ready with " .. tostring(#Boot.failed) .. " problem(s)")
		for _, text in ipairs(Boot.failed) do
			pcall(warn, "[ON Shader] boot: problem: " .. text)
		end
		Boot.notify(Boot.failed[1])
	end
end

Boot.try("AdvancedController definition", function()
-- #27 ADVANCED CONTROLLER — APEX ENGINE SUPERVISOR ------------------------------
-- ON SHADER V26.1 APEX
--
-- Monitoring / coordination layer over the registered controllers. It does not
-- render, rewrite controller settings, or duplicate PerformanceController logic.
--
-- Safety:
--   * No new RenderStep bindings, connections, or background threads.
--   * No Init() retries. Resume() is only called on an explicit request.
--   * No changes to E, CONFIG, TUNE, lighting, materials, or RT settings.
--   * Monitored functions are restored during Shutdown().

local Advanced = register({ name = "AdvancedController" })
C.Advanced = Advanced

local ADV = {
    version = "1.3.0",
    active = false,
    monitoring = true,

    -- Behaviour switches (rollback points)
    profiling = true,               -- false: install no function wrappers
    profileLateControllers = false, -- true: also wrap controllers registered after Init
    refuseHealthyResume = true,     -- false: allow Resume on healthy controllers

    -- Timing (seconds)
    interval = 0.75,
    resourceInterval = 12,
    reportInterval = 30,
    errorLimit = 25,
    errorHold = 30,        -- how long a new error keeps a controller in WARNING
    slowMs = 4,            -- window-average Update cost treated as slow
    slowSamples = 3,       -- consecutive slow windows before DEGRADED
    expectedRenderBinds = 2, -- ON_Camera and ON_Main
    subscriberLimit = 24,  -- scene subscribers above this look like a leak
    recoveryCooldown = 20,
    recoveryVerify = 5,
    maxRecoveryAttempts = 2,
    failingStreak = 5,     -- consecutive errors that mean FAILING
    failingRate = 0.5,     -- failed share of a window that means FAILING
    failingMinCalls = 4,   -- smallest window the rate is judged on
    degradedErrors = 3,    -- errors inside errorHold that mean DEGRADED, not WARNING
    idleAfter = 5,         -- seconds without a call before IDLE
    stallMinCalls = 20,
    stallFloor = 15,
    stallCeiling = 120,
    pauseGap = 3,          -- frame gap treated as a pause (app backgrounded, hitch)
    baselineDeadline = 120,
    statusMaxAge = 0.25,

    lastHealthCheck = -math.huge,
    lastHealthRun = -math.huge,
    lastResourceCheck = 0,
    lastReport = 0,
    lastTick = 0,
    stallEpoch = 0,
    startedAt = 0,

    workload = "NORMAL",
    pendingWorkload = "NORMAL",
    pendingSamples = 0,
    engineHealth = "UNKNOWN",
    engineChecks = {},
    performance = {},
    controllerCount = 0,
    healthyCount = 0,
    failedCount = 0,
    warningCount = 0,
    controllers = {},
    registry = { list = {}, names = {}, size = -1, infos = {}, byName = {} },

    baselineResources = nil,
    latestResources = nil,
    baselineStable = false,
    calmSamples = 0,
    resourceStreak = {},
    resourceWarned = {},
    resourceWarnings = 0,
    lastWarning = {},

    wrappers = {},
    metrics = {},
    recovery = {},
    dependencyState = {},
    registryIssues = {},
    stateCounts = {},
    ticking = false,
    lastError = nil,
}

-- Hard dependencies only: without the named controller, the dependent one gets
-- no calls or no work. Soft reads (nil-checked tables) are not listed.
local ADV_DEPENDENCIES = {
    AtmosphereController = { "LightingController" },     -- needs its frame table F
    PostProcessingController = { "LightingController" }, -- F
    OverlayController = { "LightingController" },        -- F
    WaterController = { "LightingController" },          -- F
    ShadowController = { "ScanController" },             -- fed by the world scan
    MaterialController = { "ScanController" },
    SmokeController = { "ScanController" },
    FoliageController = { "ScanController" },
    SceneIntelligenceController = { "SceneAnalyzer" },
    LightingController = {},
    WeatherController = {},
    SceneAnalyzer = {},
    ScanController = {},
    SimRayTracing = {},
    CharacterShadows = {},
    CameraController = {},
    UIController = {},
    PerformanceController = {},
}

-- Clock is resolved once, so wrapped calls pay for one plain function call.
local advNow = (type(os) == "table" and os.clock) or tick or time
    or function() return 0 end

local function advNumber(value, fallback)
    local n = tonumber(value)
    if not n or n ~= n or n == math.huge or n == -math.huge then
        return fallback
    end
    return n
end

local function advLog(level, tag, message)
    pcall(function()
        Diag.log(level, "AdvancedController/" .. tostring(tag), tostring(message))
    end)
end

local function advText(value)
    local ok, text = pcall(tostring, value)
    return ok and text or "unprintable value"
end

-- Detached deep copy for status APIs. Cycle-safe and depth-bounded.
local function advCopy(value, depth, seen)
    if type(value) ~= "table" then
        return value
    end
    depth = depth or 0
    seen = seen or {}
    if seen[value] then
        return seen[value]
    end
    if depth >= 6 then
        return nil
    end
    local copy = {}
    seen[value] = copy
    for key, child in pairs(value) do
        copy[key] = advCopy(child, depth + 1, seen)
    end
    return copy
end

local function advNameOf(ctrl)
    if type(ctrl) == "table" and type(ctrl.name) == "string" and ctrl.name ~= "" then
        return ctrl.name
    end
    return "UnknownController"
end

-- PROFILER ------------------------------------------------------------------------

local function advMetric(name)
    local metric = ADV.metrics[name]
    if not metric then
        metric = {
            calls = 0,
            failures = 0,
            totalMs = 0,
            lastMs = 0,
            maxMs = 0,
            averageMs = 0,
            lastCall = 0,
            lastFailure = nil,
            windowCalls = 0,
            windowMs = 0,
            windowAverageMs = 0,
            slowStreak = 0,
            windowStart = advNow(),
            callsPerSecond = 0,
            maxGap = 0,
            windowFailures = 0,
            failureRate = 0,
            baselineMs = 0,
            trend = "STEADY",
        }
        ADV.metrics[name] = metric
    end
    return metric
end

-- Receives pcall results as varargs: no table is allocated, and the exact
-- return count (including trailing nils) passes through unchanged.
local function advFinish(label, started, ok, ...)
    local now = advNow()
    local metric = ADV.metrics[label] or advMetric(label)
    local ms = (now - started) * 1000
    if ms < 0 then
        ms = 0
    end
    local calls = metric.calls + 1
    local total = metric.totalMs + ms
    local last = metric.lastCall
    if last > ADV.stallEpoch and now - last > metric.maxGap then
        metric.maxGap = now - last
    end
    metric.calls = calls
    metric.totalMs = total
    metric.averageMs = total / calls
    metric.windowCalls = metric.windowCalls + 1
    metric.windowMs = metric.windowMs + ms
    metric.lastMs = ms
    metric.lastCall = now
    if ms > metric.maxMs then
        metric.maxMs = ms
    end
    if ok then
        return ...
    end
    local err = ...
    metric.failures = metric.failures + 1
    metric.windowFailures = metric.windowFailures + 1
    local printable, text = pcall(tostring, err)
    metric.lastFailure = printable and text or "unprintable error"
    error(err, 0)
end

local function advWrapFunction(owner, key, label)
    if type(owner) ~= "table" or type(owner[key]) ~= "function" then
        return false
    end

    -- One record per owner/key, ever. A record that could not be restored
    -- (someone wrapped on top of us) is re-enabled, never stacked.
    for _, item in ipairs(ADV.wrappers) do
        if item.owner == owner and item.key == key then
            item.on = true
            return false
        end
    end

    local item = { owner = owner, key = key, label = label, on = true }
    local original = owner[key]
    item.original = original
    item.wrapper = function(...)
        if not item.on then
            return original(...)
        end
        return advFinish(label, advNow(), pcall(original, ...))
    end

    local installed = pcall(function()
        owner[key] = item.wrapper
    end)
    if not installed then
        advLog("WARN", "profiler", "cannot wrap " .. label)
        return false
    end
    ADV.wrappers[#ADV.wrappers + 1] = item
    return true
end

local function advInstallProfilers(controllersOnlyFrom)
    if not ADV.profiling then
        return
    end

    for i = controllersOnlyFrom or 1, #Order do
        local ctrl = Order[i]
        if ctrl ~= Advanced and type(ctrl) == "table" then
            local name = advNameOf(ctrl)
            advWrapFunction(ctrl, "Update", name .. ".Update")
        end
    end

    -- Scheduled functions not routed through controller Update().
    if C.Scan then
        advWrapFunction(C.Scan, "begin", "ScanController.begin")
        advWrapFunction(C.Scan, "pump", "ScanController.pump")
    end
    if C.Scene then
        advWrapFunction(C.Scene, "analyze", "SceneAnalyzer.analyze")
        advWrapFunction(C.Scene, "sampleBiomes", "SceneAnalyzer.sampleBiomes")
    end
end

local function advRestoreProfilers()
    for i = #ADV.wrappers, 1, -1 do
        local item = ADV.wrappers[i]
        item.on = false
        -- Do not overwrite a third-party replacement installed after us.
        if item.owner[item.key] == item.wrapper then
            local restored = pcall(function()
                item.owner[item.key] = item.original
            end)
            if restored then
                table.remove(ADV.wrappers, i)
            end
        end
    end
end

-- ENGINE --------------------------------------------------------------------------

local function advResourceSnapshot()
    local ok, counts = pcall(function()
        return Res.counts()
    end)
    if not ok or type(counts) ~= "table" then
        return nil
    end
    local subscribers = 0
    local intel = C.SceneIntel
    if intel and type(intel.SubscriberCount) == "function" then
        local counted, n = pcall(intel.SubscriberCount, intel)
        subscribers = counted and advNumber(n, 0) or 0
    end
    return {
        subscribers = subscribers,
        connections = advNumber(counts.connections, 0),
        instances = advNumber(counts.instances, 0),
        threads = advNumber(counts.threads, 0),
        renderBinds = advNumber(counts.renderBinds, 0),
    }
end

local function advEngineCheck()
    local checks = ADV.engineChecks
    checks.resourceManager = Res.alive == true and Res.cleaned ~= true
    checks.workspace = Workspace ~= nil
    checks.lighting = Lighting ~= nil
    checks.runService = RunService ~= nil
    checks.players = Players ~= nil
    checks.localPlayer = LocalPlayer ~= nil and LocalPlayer.Parent ~= nil

    local cameraOk, camera = pcall(function()
        return Workspace.CurrentCamera
    end)
    checks.camera = cameraOk and camera ~= nil

    -- A loaded game stays loaded, so stop asking once it has answered true.
    if not checks.gameLoaded then
        local loadedOk, loaded = pcall(function()
            return game:IsLoaded()
        end)
        checks.gameLoaded = loadedOk and loaded == true
    end

    local failed = 0
    for _, passed in pairs(checks) do
        if not passed then
            failed = failed + 1
        end
    end

    ADV.engineHealth = failed == 0 and "HEALTHY"
        or (failed <= 1 and "DEGRADED" or "UNHEALTHY")
    return ADV.engineHealth, checks
end

-- CONTROLLER HEALTH ---------------------------------------------------------------

-- Rebuilds cached controller records only when Order actually changes.
-- Reports problems only; the registry itself is never modified.
local function advValidateRegistry()
    local issues, tables, names = {}, {}, {}
    local function issue(text)
        issues[#issues + 1] = text
    end

    for i = 1, #Order do
        local ctrl = Order[i]
        if type(ctrl) ~= "table" then
            issue("entry " .. i .. " is not a table")
        else
            local name = advNameOf(ctrl)
            if name == "UnknownController" then
                issue("entry " .. i .. " has no valid name")
            elseif tables[ctrl] then
                issue("controller registered twice: " .. name)
            elseif names[name] then
                issue("duplicate controller name: " .. name)
            end
            tables[ctrl], names[name] = true, true
            if type(ctrl.Init) ~= "function" then
                issue(name .. " has no Init")
            end
            for _, key in ipairs({ "Update", "OnSettings", "Suspend", "Resume", "Shutdown" }) do
                if ctrl[key] ~= nil and type(ctrl[key]) ~= "function" then
                    issue(name .. "." .. key .. " is not a function")
                end
            end
        end
    end

    local visiting, done = {}, {}
    local function walk(name)
        if done[name] then return end
        if visiting[name] then
            issue("dependency cycle at " .. name)
            return
        end
        visiting[name] = true
        for _, dep in ipairs(ADV_DEPENDENCIES[name] or {}) do
            if not names[dep] then
                issue(name .. " depends on unregistered " .. dep)
            end
            walk(dep)
        end
        visiting[name], done[name] = nil, true
    end
    for name in pairs(names) do
        walk(name)
    end

    ADV.registryIssues = issues
    for _, text in ipairs(issues) do
        advLog("WARN", "registry", text)
    end
end

local function advRefreshRegistry()
    local registry = ADV.registry
    local changed = #Order ~= registry.size
    if not changed then
        for i = 1, #Order do
            local ctrl = Order[i]
            if registry.list[i] ~= ctrl
                or registry.names[i] ~= (type(ctrl) == "table" and ctrl.name or false) then
                changed = true
                break
            end
        end
    end
    if not changed then
        return false
    end

    local previous = {}
    for _, info in ipairs(registry.infos) do
        previous[info.ctrl] = info
    end

    local list, names, infos, byName = {}, {}, {}, {}
    local snapshots, listed = {}, {}
    for i = 1, #Order do
        local ctrl = Order[i]
        list[i] = ctrl
        names[i] = type(ctrl) == "table" and ctrl.name or false
        if type(ctrl) == "table" and ctrl ~= Advanced and not listed[ctrl] then
            listed[ctrl] = true
            local name = advNameOf(ctrl)
            local info = previous[ctrl]
            if not info or info.name ~= name then
                local labels = { name .. ".Update" }
                if name == "ScanController" then
                    labels = { name .. ".Update", name .. ".begin", name .. ".pump" }
                elseif name == "SceneAnalyzer" then
                    labels = { name .. ".Update", name .. ".analyze", name .. ".sampleBiomes" }
                end
                info = {
                    ctrl = ctrl,
                    name = name,
                    updateLabel = labels[1],
                    labels = labels,
                    errors = 0,
                    failuresSeen = 0,
                    errorAt = -math.huge,
                    everOk = false,
                    stalled = false,
                    recentErrors = 0,
                    entry = { missingDependencies = {} },
                    dependency = { ready = true },
                }
                info.dependency.missing = info.entry.missingDependencies
            end
            infos[#infos + 1] = info
            byName[name] = byName[name] or info
            snapshots[name] = snapshots[name] or info.entry
            ADV.dependencyState[name] = info.dependency
        end
    end

    for name in pairs(ADV.dependencyState) do
        if not byName[name] then
            ADV.dependencyState[name] = nil
        end
    end

    registry.list, registry.names, registry.size = list, names, #Order
    registry.infos, registry.byName = infos, byName
    registry.dirty = true
    ADV.controllers = snapshots
    advValidateRegistry()
    return true
end

-- Collects the root unavailable dependencies of `name`, following the graph.
-- `seen` guards against cycles and duplicate entries.
local function advBlockers(name, out, seen)
    local deps = ADV_DEPENDENCIES[name]
    if not deps then
        return
    end
    for i = 1, #deps do
        local depName = deps[i]
        if not seen[depName] then
            seen[depName] = true
            local info = ADV.registry.byName[depName]
            if not info or info.ctrl.ok ~= true then
                out[#out + 1] = depName
            else
                advBlockers(depName, out, seen)
            end
        end
    end
end

local function advHealthCheck(now)
    local previousCount = math.max(ADV.registry.size, 0)
    if advRefreshRegistry() and ADV.profileLateControllers
        and ADV.active and #Order > previousCount then
        advInstallProfilers(previousCount + 1)
    end

    local total, healthy, failed, warnings = 0, 0, 0, 0
    -- The dependency graph is only re-walked when the registry or an ok flag
    -- changes.
    local registry = ADV.registry
    local dirty = registry.dirty
    for _, info in ipairs(registry.infos) do
        local ok = info.ctrl.ok == true
        if ok ~= info.ok then
            info.ok = ok
            dirty = true
        end
    end
    if dirty then
        for _, info in ipairs(registry.infos) do
            local missing = info.entry.missingDependencies
            for i = #missing, 1, -1 do
                missing[i] = nil
            end
            advBlockers(info.name, missing, {})
            info.dependency.ready = #missing == 0
        end
        registry.dirty = false
    end

    -- Stalls are only judged while frames are arriving and load is not severe.
    local judgeStalls = ADV.profiling and ADV.monitoring
        and not ADV.visualsSuspended
        and ADV.workload ~= "CONSTRAINED"
        and now - ADV.lastTick < 1

    local states = { HEALTHY = 0, IDLE = 0, INACTIVE = 0, DEGRADED = 0,
        WARNING = 0, FAILING = 0, STALLED = 0, DEPENDENCY_BLOCKED = 0,
        RECOVERING = 0, FAILED = 0, SUSPENDED = 0 }
    -- These keep running while visuals are off.
    local alwaysOn = { PerformanceController = true, UIController = true,
        SceneIntelligenceController = true }

    local function evaluate(info)
        local ctrl, entry = info.ctrl, info.entry
        local initialized = ctrl.ok == true
        if initialized then info.everOk = true end
        local errors = advNumber(ctrl.errors, 0)

        -- ctrl.errors resets on every success, so intermittent faults are also
        -- read from the profiler's cumulative counters and from controllers
        -- that isolate their own errors (ctrl.softFailures).
        local soft = advNumber(ctrl.softFailures, 0)
        local failures, slow, rate = soft, false, 0
        local callsPerSecond, lastCall, averageMs, maxMs, trend = 0, nil, 0, 0, nil
        for _, label in ipairs(info.labels) do
            local metric = ADV.metrics[label]
            if metric then
                failures = failures + metric.failures
                slow = slow or metric.slowStreak >= ADV.slowSamples
                rate = math.max(rate, metric.failureRate)
                callsPerSecond = callsPerSecond + metric.callsPerSecond
                lastCall = math.max(lastCall or 0, metric.lastCall)
                averageMs = averageMs + metric.averageMs
                maxMs = math.max(maxMs, metric.maxMs)
                if trend ~= "RISING" then trend = metric.trend end
            end
        end
        if now - info.errorAt >= ADV.errorHold then
            info.recentErrors = 0
        end
        local fresh = math.max(failures - info.failuresSeen, errors - info.errors, 0)
        if fresh > 0 then
            info.errorAt = now
            info.recentErrors = info.recentErrors + fresh
        end
        info.errors, info.failuresSeen = errors, failures

        local depsReady = info.dependency.ready
        local suspended = ctrl.suspended == true
            or (ADV.visualsSuspended and not alwaysOn[info.name]) or false

        -- When stalls cannot be judged, an existing flag holds until a new call.
        local stalled = false
        if initialized and depsReady and not suspended and not ADV.visualsSuspended then
            local metric = ADV.metrics[info.updateLabel]
            if not judgeStalls then
                stalled = info.stalled and metric ~= nil
                    and metric.lastCall == info.stallCall
            elseif metric and metric.calls >= ADV.stallMinCalls then
                local since = math.max(metric.lastCall, ADV.stallEpoch)
                local limit = math.min(ADV.stallCeiling,
                    math.max(ADV.stallFloor, metric.maxGap * 4))
                stalled = now - since > limit
                info.stallCall = metric.lastCall
            end
        end
        if stalled and not info.stalled then
            advLog("WARN", "stall", info.name .. ": Update has stopped being called")
        end
        info.stalled = stalled

        local recovery = ADV.recovery[info.name]
        if recovery and recovery.pending and now - recovery.last >= ADV.recoveryVerify then
            local metric = ADV.metrics[info.updateLabel]
            local clean = initialized and errors <= recovery.errors
                and failures <= recovery.failures
            local ran = metric ~= nil and metric.calls > recovery.calls
            if clean and ran then
                recovery.pending, recovery.outcome, recovery.attempts = false, "VERIFIED", 0
            elseif clean and not metric then
                -- nothing to observe: do not claim success or reset attempts
                recovery.pending, recovery.outcome = false, "UNVERIFIABLE"
            elseif not clean or now - recovery.last >= ADV.recoveryVerify * 3 then
                recovery.pending, recovery.outcome = false, "FAILED"
                advLog("WARN", "recovery", info.name .. ": Resume was not confirmed")
            end
        end

        local degraded = type(ctrl.degraded) == "string" and ctrl.degraded or nil
        local sinceCall = lastCall and lastCall > 0 and now - lastCall or nil
        local recent = info.recentErrors
        local event = type(ctrl.Update) ~= "function" and #info.labels == 1
        local quiet = ADV.profiling and not event
            and (sinceCall or now - ADV.startedAt) > ADV.idleAfter

        -- status keeps the V26.1 values; state is the finer classification.
        local state, status, detail
        if not initialized then
            state = (info.everOk or errors >= ADV.errorLimit) and "FAILED" or "INACTIVE"
            status = "INACTIVE"
            detail = state == "FAILED" and "FAILED" or "NOT_INITIALIZED"
        elseif not depsReady then
            state, status, detail = "DEPENDENCY_BLOCKED", "DEPENDENCY_WARNING", "DEPENDENCY_DOWN"
        elseif recovery and recovery.pending then
            state, status, detail = "RECOVERING", "WARNING", "VERIFYING_RESUME"
        elseif stalled then
            state, status, detail = "STALLED", "WARNING", "STALLED"
        elseif errors >= ADV.failingStreak then
            state, status, detail = "FAILING", "WARNING",
                errors >= ADV.errorLimit and "ERROR_LIMIT" or "CONSECUTIVE_ERRORS"
        elseif recent >= ADV.failingMinCalls and rate >= ADV.failingRate then
            state, status, detail = "FAILING", "WARNING", "FAILURE_RATE"
        elseif degraded then
            state, status, detail = "DEGRADED", "WARNING", "SELF_REPORTED"
        elseif recent >= ADV.degradedErrors then
            state, status, detail = "DEGRADED", "WARNING", "RECENT_ERRORS"
        elseif slow then
            state, status, detail = "DEGRADED", "WARNING", "SLOW"
        elseif recent > 0 then
            state, status, detail = "WARNING", "WARNING", "RECENT_ERRORS"
        else
            status = "HEALTHY"
            detail = (errors > 0 or failures > 0) and "RECOVERED" or "OK"
            if suspended then
                state = "SUSPENDED"
            elseif event then
                state, detail = "IDLE", "EVENT_DRIVEN"
            elseif quiet then
                state = "IDLE"
            else
                state = "HEALTHY"
            end
        end

        local footprint = nil
        if type(ctrl.footprint) == "function" then
            local ok, n = pcall(ctrl.footprint, ctrl)
            footprint = ok and advNumber(n, nil) or nil
        end

        entry.status = status
        entry.state = state
        entry.detail = detail
        entry.initialized = initialized
        entry.errors = errors
        entry.totalFailures = failures
        local lastError = ctrl.lastError or ctrl.lastSoftError or degraded
        entry.lastError = lastError ~= nil and advText(lastError) or nil
        entry.dependenciesReady = depsReady
        entry.stalled = stalled
        entry.recovery = recovery and recovery.outcome or nil
        entry.failureRate = rate
        entry.callsPerSecond = callsPerSecond
        entry.secondsSinceCall = sinceCall
        entry.averageMs = averageMs
        entry.maxMs = maxMs
        entry.trend = trend
        entry.footprint = footprint
    end

    for _, info in ipairs(registry.infos) do
        total = total + 1
        local ok, err = pcall(evaluate, info)
        if not ok then
            ADV.lastError = advText(err)
            info.entry.status, info.entry.state = "WARNING", "DEGRADED"
            info.entry.detail = "MALFORMED"
            advLog("ERROR", "health", info.name .. ": " .. ADV.lastError)
        end
        local state = info.entry.state
        states[state] = (states[state] or 0) + 1
        if info.ctrl.ok == true then
            healthy = healthy + 1
            if info.entry.status ~= "HEALTHY" then
                warnings = warnings + 1
            end
        else
            failed = failed + 1
        end
    end
    ADV.stateCounts = states

    ADV.controllerCount = total
    ADV.healthyCount = healthy
    ADV.failedCount = failed
    ADV.warningCount = warnings
    ADV.lastHealthRun = now
    return ADV.controllers
end

-- WORKLOAD ------------------------------------------------------------------------

local function advClassifyWorkload(immediate)
    local perf = C.Perf
    local level = advNumber(perf and perf.level, 0)
    local fps = advNumber(perf and perf.fps, 60)
    local frameMs = advNumber(perf and perf.frameMs, 16.7)

    local sample = "NORMAL"
    if level >= 3 or fps < 30 or frameMs > 33.5 then
        sample = "CONSTRAINED"
    elseif level >= 2 or fps < 45 or frameMs > 22.5 then
        sample = "BALANCED"
    end

    -- Hysteresis: 2 samples to get worse, 4 to get better.
    if sample == ADV.workload then
        ADV.pendingSamples = 0
    else
        if sample ~= ADV.pendingWorkload then
            ADV.pendingWorkload = sample
            ADV.pendingSamples = 0
        end
        ADV.pendingSamples = ADV.pendingSamples + 1
        local worse = sample == "CONSTRAINED" or ADV.workload == "NORMAL"
        if immediate or ADV.pendingSamples >= (worse and 2 or 4) then
            advLog("INFO", "workload", ADV.workload .. " -> " .. sample)
            ADV.workload = sample
            ADV.pendingSamples = 0
        end
    end

    local performance = ADV.performance
    performance.level = level
    performance.fps = fps
    performance.frameMs = frameMs
    performance.workload = ADV.workload
    performance.adaptiveEnabled = CONFIG ~= nil and CONFIG.AdaptiveEnabled == true
    -- PerformanceController remains the sole authority for quality scaling.
end

-- RESOURCE WATCHDOG ---------------------------------------------------------------

-- Which controller's own object count grew most since the last resource check.
local function advFootprintGrowth()
    local name, delta = nil, 0
    for _, info in ipairs(ADV.registry.infos) do
        local current = info.entry.footprint
        if current then
            local growth = current - (info.footprintAt or current)
            info.footprintAt = current
            if growth > delta then
                name, delta = info.name, growth
            end
        end
    end
    return name, delta
end

local function advResourceCheck(now)
    local current = advResourceSnapshot()
    if not current then
        return
    end

    local previous = ADV.latestResources
    ADV.latestResources = current
    local grower, growth = advFootprintGrowth()

    -- Absolute checks: these need no baseline.
    local absolute = nil
    if current.renderBinds > ADV.expectedRenderBinds then
        absolute = "unexpected render bindings: " .. current.renderBinds
    elseif current.subscribers > ADV.subscriberLimit then
        absolute = "scene subscribers: " .. current.subscribers
    end
    if absolute and now - (ADV.lastWarning.absolute or -math.huge) >= ADV.reportInterval then
        ADV.lastWarning.absolute = now
        ADV.resourceWarnings = ADV.resourceWarnings + 1
        advLog("WARN", "resource-watchdog", absolute)
    end
    if not ADV.baselineResources or not previous then
        ADV.baselineResources = ADV.baselineResources or current
        return
    end

    -- Warm-up: wait for startup object creation to settle before judging.
    if not ADV.baselineStable then
        local calm = math.abs(current.instances - previous.instances)
                <= math.max(10, previous.instances * 0.05)
            and math.abs(current.connections - previous.connections)
                <= math.max(2, previous.connections * 0.05)
            and math.abs(current.threads - previous.threads) <= 1
            and current.renderBinds == previous.renderBinds
        ADV.calmSamples = calm and ADV.calmSamples + 1 or 0
        if ADV.calmSamples >= 2 or now - ADV.startedAt >= ADV.baselineDeadline then
            ADV.baselineResources = current
            ADV.baselineStable = true
        end
        return
    end

    local baseline = ADV.baselineResources
    local exceeded = nil
    for key, value in pairs(current) do
        local limit
        if key == "connections" then
            limit = math.max(20, baseline.connections * 0.75)
        elseif key == "instances" then
            limit = math.max(100, baseline.instances * 0.90)
        elseif key == "threads" then
            limit = 12
        elseif key == "subscribers" then
            limit = 8
        else
            limit = 3
        end

        local delta = value - baseline[key]
        local streak = ADV.resourceStreak[key]
        if not streak then
            streak = { high = 0, flat = 0 }
            ADV.resourceStreak[key] = streak
        end

        if delta <= limit then
            streak.high, streak.flat = 0, 0
            ADV.resourceWarned[key] = false
        else
            local rising = value > previous[key]
            -- Instances must keep rising; other kinds only need to stay high.
            if key ~= "instances" or rising then
                streak.high = streak.high + 1
                streak.flat = 0
            elseif value < previous[key] then
                streak.high, streak.flat = 0, 0
            else
                streak.flat = streak.flat + 1
            end

            if streak.high >= 3 then
                if not ADV.resourceWarned[key] then
                    ADV.resourceWarned[key] = true
                    ADV.resourceWarnings = ADV.resourceWarnings + 1
                    ADV.lastWarning.resources = -math.huge
                end
                if key ~= "instances" or rising then
                    exceeded = exceeded or {}
                    exceeded[#exceeded + 1] = key .. " +" .. tostring(delta)
                end
            elseif key == "instances" and streak.flat >= 5 then
                advLog("INFO", "resource-watchdog",
                    "instance level held steady; new baseline " .. tostring(value))
                baseline = advCopy(baseline)
                baseline.instances = value
                ADV.baselineResources = baseline
                streak.high, streak.flat = 0, 0
                ADV.resourceWarned[key] = false
            end
        end
    end

    if exceeded and now - (ADV.lastWarning.resources or -math.huge) >= ADV.reportInterval then
        ADV.lastWarning.resources = now
        advLog("WARN", "resource-watchdog",
            "sustained growth above baseline: " .. table.concat(exceeded, ", ")
            .. (grower and ("; largest controller growth: " .. grower .. " +" .. growth) or ""))
    end
end

-- REPORTING -----------------------------------------------------------------------

local function advRefreshMetricWindows(now)
    for _, metric in pairs(ADV.metrics) do
        local elapsed = math.max(0.001, now - metric.windowStart)
        metric.callsPerSecond = metric.windowCalls / elapsed
        if metric.windowCalls > 0 then
            metric.windowAverageMs = metric.windowMs / metric.windowCalls
            metric.slowStreak = metric.windowAverageMs > ADV.slowMs
                and metric.slowStreak + 1 or 0
            metric.failureRate = metric.windowFailures / metric.windowCalls
            local base = metric.baselineMs
            if base <= 0 then
                base = metric.windowAverageMs
            end
            -- 0.1 ms floor keeps clock noise on tiny functions from "trending".
            metric.trend = metric.windowAverageMs > base * 1.5 + 0.1 and "RISING"
                or (metric.windowAverageMs < base * 0.67 - 0.1 and "FALLING" or "STEADY")
            metric.baselineMs = base + (metric.windowAverageMs - base) * 0.15
        end
        metric.windowFailures = 0
        metric.windowCalls = 0
        metric.windowMs = 0
        metric.windowStart = now
    end
end

local function advPeriodicReport(now)
    if now - ADV.lastReport < ADV.reportInterval then
        return
    end
    ADV.lastReport = now

    local totalCost = 0
    local hottestName, hottestMs = nil, 0
    for name, metric in pairs(ADV.metrics) do
        totalCost = totalCost + metric.averageMs
        if metric.lastMs > hottestMs then
            hottestMs = metric.lastMs
            hottestName = name
        end
    end

    ADV.profileSummary = {
        trackedFunctions = #ADV.wrappers,
        totalAverageMs = totalCost,
        hottestFunction = hottestName,
        hottestLastMs = hottestMs,
    }

    advLog("INFO", "health-report", string.format(
        "engine=%s controllers=%d/%d healthy warnings=%d workload=%s profiled=%d",
        tostring(ADV.engineHealth), ADV.healthyCount, ADV.controllerCount,
        ADV.warningCount, tostring(ADV.workload), #ADV.wrappers))
end

-- LIFECYCLE / PUBLIC API ----------------------------------------------------------

function Advanced.Init(self)
    if ADV.active then
        return
    end

    local now = advNow()
    ADV.monitoring = true
    ADV.visualsSuspended = false
    ADV.startedAt = now
    ADV.lastTick = now
    ADV.stallEpoch = now
    ADV.lastHealthCheck = -math.huge
    ADV.lastResourceCheck = now
    ADV.lastReport = now
    ADV.baselineResources = advResourceSnapshot()
    ADV.latestResources = ADV.baselineResources
    ADV.baselineStable = false
    ADV.calmSamples = 0
    ADV.resourceStreak = {}
    ADV.resourceWarned = {}
    ADV.lastWarning = {}
    ADV.recovery = {}
    ADV.ticking = false
    ADV.lastError = nil

    -- Each step is isolated so one failure cannot leave the rest uninstalled.
    local steps = {
        advRefreshRegistry,
        advInstallProfilers,
        advEngineCheck,
        function() advClassifyWorkload(true) end,
        function() advHealthCheck(now) end,
    }
    ADV.active = true
    for _, step in ipairs(steps) do
        local ok, err = pcall(step)
        if not ok then
            ADV.lastError = tostring(err)
            advLog("ERROR", "init", err)
        end
    end

    advLog("INFO", "init", "supervisor online; monitoring "
        .. tostring(ADV.controllerCount) .. " existing controllers")
end

local function advTick(now)
    -- Time gate: extra calls in the same frame or window do nothing.
    local scale = ADV.workload == "CONSTRAINED" and 4
        or (ADV.workload == "BALANCED" and 2 or 1)
    if now - ADV.lastHealthCheck < ADV.interval * scale then
        return
    end
    ADV.lastHealthCheck = now

    advClassifyWorkload()
    advEngineCheck()
    advHealthCheck(now)
    advRefreshMetricWindows(now)

    local resourceScale = scale == 4 and 2 or (scale == 2 and 1.5 or 1)
    if now - ADV.lastResourceCheck >= ADV.resourceInterval * resourceScale then
        ADV.lastResourceCheck = now
        advResourceCheck(now)
    end

    advPeriodicReport(now)
end

function Advanced.Update(self, dt)
    if not ADV.active or not ADV.monitoring or not Res.alive or ADV.ticking then
        return
    end

    local now = advNow()
    if now - ADV.lastTick > ADV.pauseGap then
        ADV.stallEpoch = now
    end
    ADV.lastTick = now

    ADV.ticking = true -- re-entrancy guard; always released below
    local ok, err = pcall(advTick, now)
    ADV.ticking = false
    if not ok then
        ADV.lastError = advText(err)
        advLog("ERROR", "tick", ADV.lastError)
    end
end

function Advanced.GetWorkload(self)
    return ADV.workload
end

function Advanced.GetStatus(self)
    local now = advNow()
    local engineStatus, checks = advEngineCheck()
    -- After Shutdown, report the last data instead of rebuilding references.
    if ADV.active and (advRefreshRegistry() or now - ADV.lastHealthRun >= ADV.statusMaxAge) then
        advHealthCheck(now)
    end

    -- Callers get copies; the supervisor reuses its own tables.
    local engineChecks = {}
    for key, value in pairs(checks) do
        engineChecks[key] = value
    end
    local controllers = {}
    for name, entry in pairs(ADV.controllers) do
        local copy = {}
        for key, value in pairs(entry) do
            copy[key] = value
        end
        local missing = {}
        for i, depName in ipairs(entry.missingDependencies) do
            missing[i] = depName
        end
        copy.missingDependencies = missing
        controllers[name] = copy
    end

    return {
        version = ADV.version,
        active = ADV.active,
        monitoring = ADV.monitoring,
        engine = engineStatus,
        engineChecks = engineChecks,
        workload = ADV.workload,
        controllerCount = ADV.controllerCount,
        healthyCount = ADV.healthyCount,
        failedCount = ADV.failedCount,
        stateCounts = advCopy(ADV.stateCounts),
        registryIssues = advCopy(ADV.registryIssues),
        warningCount = ADV.warningCount,
        resourceWarnings = ADV.resourceWarnings,
        resources = advResourceSnapshot(),
        baselineResources = advCopy(ADV.baselineResources),
        baselineStable = ADV.baselineStable,
        controllers = controllers,
        metrics = advCopy(ADV.metrics),
        profileSummary = advCopy(ADV.profileSummary),
        lastError = ADV.lastError,
    }
end

function Advanced.SetMonitoring(self, enabled)
    if type(enabled) ~= "boolean" then
        return false
    end
    if enabled and not ADV.monitoring then
        local now = advNow()
        ADV.stallEpoch = now
        ADV.lastTick = now
    end
    ADV.monitoring = enabled
    advLog("INFO", "monitoring", enabled and "enabled" or "paused")
    return true
end

function Advanced.GetControllerStats(self, name)
    if type(name) ~= "string" then
        return nil
    end
    local result = {}
    local prefix = name .. "."
    for metricName, metric in pairs(ADV.metrics) do
        if string.sub(metricName, 1, #prefix) == prefix then
            result[metricName] = advCopy(metric)
        end
    end
    return result
end

function Advanced.RequestResume(self, name)
    if type(name) ~= "string" then
        return false, "controller name required"
    end
    if not ADV.active then
        return false, "supervisor inactive"
    end

    if ADV.visualsSuspended or CONFIG.VisualsEnabled == false then
        return false, "visuals are disabled; resuming would re-apply effects"
    end

    local now = advNow()
    advHealthCheck(now)
    local info = ADV.registry.byName[name]
    if not info then
        return false, "unknown controller"
    end

    local ctrl, entry = info.ctrl, info.entry
    if ctrl.ok ~= true then
        return false, "controller is inactive; automatic Init recovery is disabled"
    end
    if type(ctrl.Resume) ~= "function" then
        return false, "controller has no Resume method"
    end
    if not entry.dependenciesReady then
        return false, "dependency unavailable: "
            .. table.concat(entry.missingDependencies, ", ")
    end
    if ADV.refuseHealthyResume and entry.status == "HEALTHY"
        and ctrl.suspended ~= true and not ADV.visualsSuspended then
        return false, "controller is healthy; resume not needed"
    end

    local state = ADV.recovery[name]
    if not state then
        state = { last = -math.huge, attempts = 0 }
        ADV.recovery[name] = state
    end
    if now - state.last < ADV.recoveryCooldown then
        return false, "recovery cooldown active"
    end
    if state.attempts >= ADV.maxRecoveryAttempts then
        return false, "recovery attempt limit reached"
    end

    state.last = now
    state.attempts = state.attempts + 1
    state.errors = advNumber(ctrl.errors, 0)
    local metric = ADV.metrics[info.updateLabel]
    state.calls = metric and metric.calls or 0
    state.failures = advNumber(ctrl.softFailures, 0) -- same basis as health checks
    for _, label in ipairs(info.labels) do
        local tracked = ADV.metrics[label]
        state.failures = state.failures + (tracked and tracked.failures or 0)
    end
    local ok, result = pcall(ctrl.Resume, ctrl)
    if not ok or result == false then
        local reason = ok and "Resume returned false" or tostring(result)
        state.pending = false
        state.outcome = "FAILED"
        ADV.lastError = reason
        advLog("ERROR", "recovery", name .. ": " .. reason)
        return false, reason
    end
    state.pending = true
    state.outcome = "PENDING"
    advLog("INFO", "recovery", "Resume requested for " .. name)
    return true
end

function Advanced.ResetProfile(self)
    ADV.metrics = {}
    ADV.profileSummary = nil
    for _, info in ipairs(ADV.registry.infos) do
        -- Self-reported counters survive a reset and must not look new.
        info.failuresSeen = advNumber(info.ctrl.softFailures, 0)
        info.recentErrors = 0
    end
    advLog("INFO", "profiler", "profiling counters reset")
    return true
end

function Advanced.Suspend(self)
    -- Monitoring is intentionally retained while visual controllers suspend.
    -- The supervisor itself has no visual objects to restore.
    ADV.visualsSuspended = true
end

function Advanced.OnSettings(self)
    -- A tier change can alter call cadence: restart stall timing.
    ADV.stallEpoch = advNow()
end

function Advanced.Resume(self)
    local now = advNow()
    ADV.visualsSuspended = false
    ADV.stallEpoch = now
    ADV.lastHealthCheck = -math.huge
end

function Advanced.Shutdown(self)
    local wasActive = ADV.active
    ADV.active = false
    ADV.monitoring = false
    ADV.ticking = false
    advRestoreProfilers()
    ADV.recovery = {}
    ADV.dependencyState = {}
    if wasActive then
        advLog("INFO", "shutdown", "profilers restored; supervisor stopped")
    end
end

-- Wrap the existing main update once. The original frame loop remains the
-- rendering authority; supervisor monitoring runs after it and is isolated.
local _ON27_MainUpdate = mainUpdate
mainUpdate = function(dt)
    local mainOk, mainErr = pcall(_ON27_MainUpdate, dt)

    if C.Advanced and C.Advanced.ok and type(C.Advanced.Update) == "function" then
        local advOk, advErr = pcall(C.Advanced.Update, C.Advanced, dt)
        if not advOk then
            ADV.lastError = tostring(advErr)
            advLog("ERROR", "update", advErr)
        end
    end

    if not mainOk then
        error(mainErr, 0)
    end
end

-- Extra read-only API; existing API methods and Config/Tune tables are unchanged.
function API.GetAdvancedStatus()
    if not C.Advanced then
        return nil
    end
    return C.Advanced:GetStatus()
end

function API.SetAdvancedMonitoring(enabled)
    if not C.Advanced then
        return false
    end
    return C.Advanced:SetMonitoring(enabled)
end

function API.GetControllerStats(name)
    if not C.Advanced then
        return nil
    end
    return C.Advanced:GetControllerStats(name)
end

function API.RequestControllerResume(name)
    if not C.Advanced then
        return false, "Advanced Controller unavailable"
    end
    return C.Advanced:RequestResume(name)
end

end) -- AdvancedController definition
-- #27 END ---------------------------------------------------------------------------

Boot.try("SceneIntelligence definition", function()
-- #28 SCENE INTELLIGENCE CONTROLLER -----------------------------------------------
-- ON SHADER V26.1 APEX
--
-- Shared environmental intelligence layer.
-- It does not perform its own world scans or raycasts. It consumes information
-- already produced by SceneAnalyzer, ScanController, WaterController,
-- WeatherController, PerformanceController and AdvancedController.
--
-- Design goals:
--   * Analyze once, publish a compact shared snapshot.
--   * Avoid repeated expensive environment queries in individual controllers.
--   * Detect meaningful scene changes and notify subscribers only when needed.
--   * Keep monitoring lightweight and safe while visuals are suspended.
--   * Never mutate Lighting, Workspace, materials, camera or controller settings.

local SceneIntel = register({ name = "SceneIntelligenceController" })
C.SceneIntel = SceneIntel

local SI = {
    version = "1.2.0",
    enabled = true,
    active = false,
    interval = 0.50,
    maxSubscribers = 32,
    maxStrikes = 10,
    strikes = {},
    environment = nil,
    candidate = nil,
    candidateCount = 0,
    lastUpdate = 0,
    sequence = 0,
    changeCount = 0,
    errorCount = 0,
    lastError = nil,
    subscribers = {},
    nextSubscriberId = 0,
    snapshot = {},
    previousKey = "",
    notified = nil,
    suspended = false,
}

local function siNumber(value, fallback, minimum, maximum)
    local n = tonumber(value)
    if not n or n ~= n or n == math.huge or n == -math.huge then
        n = fallback
    end
    if minimum ~= nil then n = math.max(minimum, n) end
    if maximum ~= nil then n = math.min(maximum, n) end
    return n
end

local function siCountMap(map, limit)
    if type(map) ~= "table" then return 0 end
    local count = 0
    for key, value in pairs(map) do
        if value ~= nil and key ~= nil then
            count = count + 1
            if count >= (limit or 512) then break end
        end
    end
    return count
end

local function siReadCamera(camera)
    local cf = camera.CFrame
    return cf.Position, cf.LookVector, camera.FieldOfView
end

local function siGetCameraData()
    local camera = Workspace.CurrentCamera
    if not camera then
        return nil, nil, nil
    end
    local ok, position, look, fov = pcall(siReadCamera, camera)
    if not ok then return nil, nil, nil end
    return position, look, fov
end

local function siReadLighting()
    local atmosphere = Lighting:FindFirstChildOfClass("Atmosphere")
    return Lighting.ClockTime, Lighting.Brightness, Lighting.ExposureCompensation,
        Lighting:GetSunDirection().Y,
        atmosphere and atmosphere.Density, atmosphere and atmosphere.Haze
end

-- Coverage comes from SceneAnalyzer's ceiling rays (State.IndoorTarget), which
-- only run when eye adaptation or bounce lighting is on. Without them, look
-- distance is a weak hint and never reports ENCLOSED.
local function siClassify(openness, sceneLive)
    local known = sceneLive and (E.eye or E.bounce) and true or false
    local cover = known and siNumber(State.IndoorTarget, 0, 0, 1) or 0
    local sample
    if known then
        sample = cover >= 0.75 and "ENCLOSED" or (cover >= 0.2 and "PARTIAL_COVER" or "OPEN")
    else
        sample = openness < 0.35 and "PARTIAL_COVER" or "OPEN"
    end

    -- A new class needs two consecutive samples, so doorways do not flicker.
    if SI.environment == nil or sample == SI.environment then
        SI.environment, SI.candidate, SI.candidateCount = sample, nil, 0
    else
        if sample ~= SI.candidate then
            SI.candidate, SI.candidateCount = sample, 0
        end
        SI.candidateCount = SI.candidateCount + 1
        if SI.candidateCount >= 2 then
            SI.environment, SI.candidate, SI.candidateCount = sample, nil, 0
        end
    end
    return SI.environment, cover, known
end

local function siWaterData(water, cameraPosition)
    local cache = water and water.cache
    if type(cache) ~= "table" then return 0, false end
    local count = math.min(#cache, 512)
    local nearby = false
    if cameraPosition then
        -- The cache is sorted by distance when rebuilt; a short prefix is enough.
        for i = 1, math.min(count, 12) do
            local part = cache[i]
            local ok, near = pcall(function()
                return part.Parent ~= nil and (part.Position - cameraPosition).Magnitude <= 180
            end)
            if ok and near then nearby = true; break end
        end
    end
    return count, nearby
end

-- Setting traits from evidence other controllers already gathered: scan
-- material counts, SceneAnalyzer's voxel fractions and the water cache.
-- MOUNTAIN and CAVE are never reported: nothing measures elevation or rock.
local SI_UNSUPPORTED = { "MOUNTAIN", "CAVE" }
local SI_MIN_PARTS = 50
local SI_TRAIT_FLOOR = 0.4
local SI_TRAIT_ORDER = { "COASTAL", "WATER_DOMINATED", "FOREST", "URBAN", "SNOW", "DESERT", "VOLCANIC" }

local function siVoxels(scene)
    local out = {}
    local list = scene and scene.biomes
    if type(list) == "table" then
        for _, biome in ipairs(list) do
            out[biome.name] = siNumber(biome.target, 0, 0, 1)
        end
    end
    return out
end

local function siTraits(scene, counts, waterNearby)
    local voxels = siVoxels(scene)
    local total = siNumber(counts.total, 0, 0, 10000000)
    local function share(key, gain)
        if total < SI_MIN_PARTS then return 0 end
        return siNumber((siNumber(counts[key], 0, 0, 10000000) / total) * gain, 0, 0, 1)
    end

    local water = voxels.water or 0
    local shore = math.max(share("sand", 2), voxels.desert or 0)
    local traits = {
        FOREST = math.max(voxels.forest or 0, share("foliage", 3)),
        URBAN = share("urban", 1.6),
        SNOW = math.max(voxels.snow or 0, share("snow", 2)),
        VOLCANIC = voxels.lava or 0,
        WATER_DOMINATED = water,
        DESERT = shore * (1 - math.max(water, waterNearby and 0.5 or 0)),
        COASTAL = math.min(math.max(water, waterNearby and 0.6 or 0), shore * 2),
    }

    local setting, confidence = "UNCLASSIFIED", 0
    for _, name in ipairs(SI_TRAIT_ORDER) do
        local value = traits[name]
        if value >= SI_TRAIT_FLOOR and value > confidence then
            setting, confidence = name, value
        end
    end
    return traits, setting, confidence
end

local function siBuildSnapshot(now)
    local scene = C.Scene
    local scan = C.Scan
    local perf = C.Perf
    local weather = C.Weather
    local advanced = C.Advanced

    local cameraPosition, cameraLook, cameraFov = siGetCameraData()
    local visualsEnabled = CONFIG.VisualsEnabled ~= false
    local sceneLive = visualsEnabled and scene ~= nil and scene.ok == true

    local counts = scene and type(scene.counts) == "table" and scene.counts or {}
    local scanStats = scan and type(scan.stats) == "table" and scan.stats or {}

    -- scene.biome already includes the user's manual override.
    local biome = scene and (scene.biome or scene.biomeAuto) or "Unknown"
    if type(biome) ~= "string" or biome == "" then biome = "Unknown" end
    local biomeAuto = scene and type(scene.biomeAuto) == "string" and scene.biomeAuto or "Unknown"

    local openness = siNumber(scene and scene.openness, 0.5, 0, 1)
    local lookDistance = siNumber(scene and scene.lookDist, 120, 0, 5000)
    local totalParts = siNumber(counts.total, 0, 0, 10000000)

    local environment, coverage, coverageKnown = siClassify(openness, sceneLive)

    local density = "SPARSE"
    if totalParts >= 900 then
        density = "DENSE"
    elseif totalParts >= 300 then
        density = "MODERATE"
    end

    local litOk, rawClock, rawBright, rawExposure, rawSun, rawDensity, rawHaze =
        pcall(siReadLighting)
    if not litOk then
        rawClock, rawBright, rawExposure, rawSun, rawDensity, rawHaze = nil, nil, nil, nil, nil, nil
    end
    local clockTime = siNumber(rawClock, 12, 0, 24)
    local brightness = siNumber(rawBright, 1, 0, 20)
    local exposure = siNumber(rawExposure, 0, -10, 10)
    local sunY = siNumber(rawSun, 0, -1, 1)

    local weatherIndex = math.floor(siNumber(CONFIG.WeatherIndex, 1, 1, 64))
    local weatherName = type(WEATHER_NAMES) == "table" and WEATHER_NAMES[weatherIndex] or "Unknown"
    local current = weather and type(weather.cur) == "table" and weather.cur or {}

    local waterCount, waterNearby = siWaterData(C.Water, cameraPosition)
    local workload = "UNKNOWN"
    if advanced and advanced.ok == true then
        local ok, value = pcall(advanced.GetWorkload, advanced)
        if ok and type(value) == "string" then workload = value end
    end

    local traits, setting, confidence = {}, "UNCLASSIFIED", 0
    if sceneLive then
        traits, setting, confidence = siTraits(scene, counts, waterNearby)
    end
    -- The sun ray only runs with eye adaptation or bounce lighting enabled.
    local shadowKnown = sceneLive and (E.eye or E.bounce) and sunY > -0.02 and true or false

    local cameraKey = "none"
    if cameraPosition then
        -- 24-stud cells: walking does not count as a scene change every sample.
        cameraKey = string.format("%d,%d,%d",
            math.floor(cameraPosition.X / 24),
            math.floor(cameraPosition.Y / 24),
            math.floor(cameraPosition.Z / 24))
    end

    local underwater = siNumber(State.Underwater, 0, 0, 1)

    return {
        version = SI.version,
        sequence = SI.sequence,
        sampledAt = now,
        biome = biome,
        biomeAuto = biomeAuto,
        environment = environment,
        setting = setting,
        settingConfidence = confidence,
        traits = traits,
        coverage = coverage,
        coverageKnown = coverageKnown,
        openness = openness,
        lookDistance = lookDistance,
        density = density,
        parts = {
            total = totalParts,
            foliage = siNumber(counts.foliage, 0, 0, 10000000),
            urban = siNumber(counts.urban, 0, 0, 10000000),
            sand = siNumber(counts.sand, 0, 0, 10000000),
            snow = siNumber(counts.snow, 0, 0, 10000000),
            waterCandidates = waterCount,
        },
        scene = {
            scanJobs = siNumber(scanStats.jobs, 0, 0, 10000000),
            lastScanParts = siNumber(scanStats.lastParts, 0, 0, 10000000),
            lastScanMs = siNumber(scanStats.lastMs, 0, 0, 100000),
        },
        water = { nearby = waterNearby, underwaterAmount = underwater },
        lighting = {
            clockTime = clockTime,
            brightness = brightness,
            exposure = exposure,
            sunElevation = sunY,
            phase = (clockTime >= 6 and clockTime < 18) and "DAY" or "NIGHT",
            twilight = math.abs(sunY) < 0.15,
            sunBlockedKnown = shadowKnown,
            sunBlocked = shadowKnown and State.SunBlocked == true,
        },
        atmosphere = {
            present = rawDensity ~= nil,
            density = siNumber(rawDensity, 0, 0, 1),
            haze = siNumber(rawHaze, 0, 0, 10),
        },
        weather = {
            index = weatherIndex,
            name = tostring(weatherName),
            rain = siNumber(current.rain, 0, 0, 1),
            wet = siNumber(current.wet, 0, 0, 1),
        },
        performance = {
            fps = siNumber(perf and perf.fps, 0, 0, 1000),
            frameMs = siNumber(perf and perf.frameMs, 0, 0, 1000),
            adaptiveLevel = siNumber(perf and perf.level, 0, 0, 4),
            workload = workload,
        },
        camera = {
            position = cameraPosition,
            lookVector = cameraLook,
            fieldOfView = cameraFov,
            positionKey = cameraKey,
        },
        flags = {
            visualsEnabled = visualsEnabled,
            adaptiveEnabled = CONFIG.AdaptiveEnabled == true,
            underwater = underwater > 0.5,
            indoor = environment == "ENCLOSED",
            sceneStale = not sceneLive,
        },
    }
end

-- Exact fields: any difference is a change.
local SI_EXACT = {
    "biome", "environment", "setting", "density", "water.nearby", "lighting.phase",
    "lighting.twilight", "lighting.sunBlocked", "weather.index", "performance.workload",
    "performance.adaptiveLevel", "camera.positionKey", "flags.underwater",
    "flags.visualsEnabled", "flags.sceneStale",
}
-- Numeric fields: must move this far from the last NOTIFIED value, so a value
-- hovering on a boundary cannot fire again and again.
local SI_STEP = {
    { "parts.total", 100 }, { "parts.foliage", 50 }, { "parts.urban", 50 },
    { "parts.waterCandidates", 4 }, { "lighting.clockTime", 1 },
    { "weather.rain", 0.25 }, { "weather.wet", 0.25 }, { "atmosphere.density", 0.1 },
}
for _, step in ipairs(SI_STEP) do step[3], step[4] = step[1]:match("^(%a+)%.(%a+)$") end
local SI_PATHS = {}
for i, path in ipairs(SI_EXACT) do
    local group, field = path:match("^(%a+)%.(%a+)$")
    SI_PATHS[i] = { group, field or path }
end

local function siChanged(previous, nextSnapshot)
    if previous == nil then return true end
    for _, path in ipairs(SI_PATHS) do
        local group, field = path[1], path[2]
        local a = group and previous[group][field] or (not group and previous[field])
        local b = group and nextSnapshot[group][field] or (not group and nextSnapshot[field])
        if a ~= b then return true end
    end
    for _, step in ipairs(SI_STEP) do
        if math.abs(nextSnapshot[step[3]][step[4]] - previous[step[3]][step[4]]) >= step[2] then
            return true
        end
    end
    return false
end

-- Readable key passed to subscribers, as before.
local function siMakeChangeKey(s)
    return table.concat({ tostring(s.biome), s.environment, s.setting, s.density,
        s.lighting.phase, tostring(s.weather.index), s.camera.positionKey }, "|")
end

local function siCopySnapshot(source, depth)
    local copy = {}
    for key, value in pairs(source) do
        if type(value) == "table" and (depth or 0) < 4 then
            copy[key] = siCopySnapshot(value, (depth or 0) + 1)
        else
            copy[key] = value
        end
    end
    return copy
end

local function siNotify(snapshot, changeKey)
    -- Fix the id list first: callbacks may subscribe or unsubscribe.
    local ids = {}
    for id in pairs(SI.subscribers) do ids[#ids + 1] = id end
    table.sort(ids)

    for _, id in ipairs(ids) do
        local callback = SI.subscribers[id]
        if callback then
            -- A coroutine keeps a yielding callback from yielding the render step.
            local thread = coroutine.create(callback)
            local ok, err = coroutine.resume(thread, siCopySnapshot(snapshot), changeKey)
            local yielded = ok and coroutine.status(thread) == "suspended"
            if ok and not yielded then
                SI.strikes[id] = nil
            else
                local strikes = (SI.strikes[id] or 0) + 1
                SI.strikes[id] = strikes
                SI.errorCount = SI.errorCount + 1
                SI.lastError = yielded and "subscriber yielded" or tostring(err)
                if strikes == 1 or strikes >= SI.maxStrikes then
                    pcall(function()
                        Diag.log("WARN", "SceneIntelligence", "subscriber " .. id .. ": " .. SI.lastError
                            .. (strikes >= SI.maxStrikes and " (removed)" or ""))
                    end)
                end
                if strikes >= SI.maxStrikes then
                    SI.subscribers[id], SI.strikes[id] = nil, nil
                end
            end
        end
    end
end

function SceneIntel.Init(self)
    if SI.active then return end
    SI.active = true
    SI.enabled = true
    SI.suspended = false
    SI.lastUpdate = -math.huge
    SI.previousKey = ""
    SI.notified = nil
    SI.snapshot = {}
    SI.sequence = 0
    SI.environment, SI.candidate, SI.candidateCount = nil, nil, 0
    self.ok = true

    -- A failed first sample is not fatal; the next Update retries.
    local ok, initial = pcall(siBuildSnapshot, os.clock())
    if ok then
        SI.sequence = 1
        initial.sequence = 1
        SI.snapshot = initial
        SI.notified = initial
        SI.previousKey = siMakeChangeKey(initial)
    else
        SI.errorCount = SI.errorCount + 1
        SI.lastError = tostring(initial)
    end

    pcall(function()
        Diag.log("INFO", "SceneIntelligence", "shared scene intelligence online")
    end)
end

function SceneIntel.Update(self, dt)
    if not SI.active or not SI.enabled or SI.notifying or not Res.alive then return end

    local now = os.clock()
    local level = siNumber(C.Perf and C.Perf.level, 0, 0, 4)
    if now - SI.lastUpdate < SI.interval * (level >= 2 and 2 or 1) then return end
    SI.lastUpdate = now

    local ok, nextSnapshot = pcall(siBuildSnapshot, now)
    if not ok then
        SI.errorCount = SI.errorCount + 1
        SI.lastError = tostring(nextSnapshot)
        return
    end

    SI.sequence = SI.sequence + 1
    nextSnapshot.sequence = SI.sequence
    SI.snapshot = nextSnapshot -- published tables are never mutated afterwards

    local checked, changed = pcall(siChanged, SI.notified, nextSnapshot)
    if not checked or changed then
        local changeKey = siMakeChangeKey(nextSnapshot)
        SI.notified = nextSnapshot
        SI.previousKey = changeKey
        SI.changeCount = SI.changeCount + 1
        SI.notifying = true
        local notified, err = pcall(siNotify, nextSnapshot, changeKey)
        SI.notifying = false
        if not notified then
            SI.errorCount = SI.errorCount + 1
            SI.lastError = tostring(err)
        end
    end
end

function SceneIntel.GetSnapshot(self)
    if type(SI.snapshot) ~= "table" then return nil end
    return siCopySnapshot(SI.snapshot)
end

function SceneIntel.GetValue(self, path, fallback)
    if type(path) ~= "string" or path == "" then return fallback end
    local current = SI.snapshot
    for segment in string.gmatch(path, "[^%.]+") do
        if type(current) ~= "table" then return fallback end
        current = current[segment]
        if current == nil then return fallback end
    end
    if type(current) == "table" then return siCopySnapshot(current) end
    return current
end

function SceneIntel.Subscribe(self, callback)
    if type(callback) ~= "function" then
        return nil, "callback must be a function"
    end
    for id, existing in pairs(SI.subscribers) do
        if existing == callback then return id end
    end
    if siCountMap(SI.subscribers, SI.maxSubscribers) >= SI.maxSubscribers then
        return nil, "subscriber limit reached"
    end
    SI.nextSubscriberId = SI.nextSubscriberId + 1
    local id = SI.nextSubscriberId
    SI.subscribers[id] = callback
    return id
end

function SceneIntel.SubscriberCount(self)
    return siCountMap(SI.subscribers, 10000)
end

function SceneIntel.Unsubscribe(self, id)
    if id == nil or SI.subscribers[id] == nil then return false end
    SI.subscribers[id] = nil
    SI.strikes[id] = nil
    return true
end

function SceneIntel.SetEnabled(self, enabled)
    if type(enabled) ~= "boolean" then return false end
    SI.enabled = enabled
    if enabled then SI.lastUpdate = -math.huge end
    return true
end

function SceneIntel.GetStatus(self)
    return {
        version = SI.version,
        active = SI.active,
        enabled = SI.enabled,
        suspended = SI.suspended,
        sequence = SI.sequence,
        changeCount = SI.changeCount,
        errorCount = SI.errorCount,
        subscriberCount = siCountMap(SI.subscribers, 10000),
        lastError = SI.lastError,
        unsupportedSettings = { SI_UNSUPPORTED[1], SI_UNSUPPORTED[2] },
        snapshot = self:GetSnapshot(),
    }
end

function SceneIntel.OnSettings(self)
    SI.lastUpdate = -math.huge
end

function SceneIntel.Suspend(self)
    -- Scene intelligence is non-visual and continues monitoring by design.
    SI.suspended = true
end

function SceneIntel.Resume(self)
    SI.suspended = false
    SI.lastUpdate = -math.huge
end

function SceneIntel.Shutdown(self)
    SI.active = false
    SI.enabled = false
    SI.suspended = false
    for id in pairs(SI.subscribers) do
        SI.subscribers[id] = nil
    end
    SI.strikes = {}
    SI.notifying = false
    SI.environment, SI.candidate, SI.candidateCount = nil, nil, 0
    SI.snapshot = {}
    SI.previousKey = ""
    SI.notified = nil
end

-- Public API: shared scene snapshot for other controllers and user scripts.
function API.GetSceneIntelligence()
    if not C.SceneIntel then return nil end
    return C.SceneIntel:GetSnapshot()
end

function API.GetSceneIntelligenceStatus()
    if not C.SceneIntel then return nil end
    return C.SceneIntel:GetStatus()
end

function API.SetSceneIntelligence(enabled)
    if not C.SceneIntel then return false end
    return C.SceneIntel:SetEnabled(enabled)
end

function API.SubscribeSceneIntelligence(callback)
    if not C.SceneIntel then return nil, "Scene Intelligence unavailable" end
    return C.SceneIntel:Subscribe(callback)
end

function API.UnsubscribeSceneIntelligence(id)
    if not C.SceneIntel then return false end
    return C.SceneIntel:Unsubscribe(id)
end

-- Run after the existing engine update so SceneAnalyzer and ScanController
-- have already published their latest data. Keep the original frame loop intact.
local _ON28_MainUpdate = mainUpdate
mainUpdate = function(dt)
    local ok, err = pcall(_ON28_MainUpdate, dt)
    if C.SceneIntel and C.SceneIntel.ok and type(C.SceneIntel.Update) == "function" then
        local intelOk, intelErr = pcall(C.SceneIntel.Update, C.SceneIntel, dt)
        if not intelOk then
            SI.errorCount = SI.errorCount + 1
            SI.lastError = tostring(intelErr)
            pcall(function()
                Diag.log("ERROR", "SceneIntelligence", intelErr)
            end)
        end
    end
    if not ok then error(err, 0) end
end

end) -- SceneIntelligence definition
-- #28 END ---------------------------------------------------------------------------


local okStart, errStart = pcall(startup)

if not okStart then
	Diag.log("ERROR", "init", "start-up failed at " .. Boot.stage .. ": " .. tostring(errStart))
	Boot.notify("Start-up failed at " .. Boot.stage .. ": " .. tostring(errStart))

	-- Prevent a half-initialized engine from remaining active.
	pcall(cleanup)
end

-- Publish only after successful initialization.
if okStart and Res.alive and not Res.cleaned then
	_G.ONShader = API

	pcall(function()
		if type(EXEC_ENV) == "table" then
			EXEC_ENV.ONShader = API
		end
	end)
end
