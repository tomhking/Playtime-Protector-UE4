-- ============================================================
-- PlaytimeProtector (UE4 SAFE)
--
-- Recommended for Chapters 1 and 2 (UE4 builds).
--
-- F1  Toggle God Mode
-- F2  Toggle No Attack (pacify enemy pawns)
-- F3  Toggle Block Damage (damage hooks)
-- F7  Dump likely enemy pawns to UE4SS.log
-- F8  Dump AI pawns to UE4SS.log
-- F9  Toggle Aggressive No Attack (can break scripted sequences)
-- ============================================================

print("[PlaytimeProtector] loaded (UE4 SAFE)\n")
-- Notes
-- This UE4 SAFE build intentionally avoids "wide" actions that often crash UE4 Chapter 1:
--   * no Actor-wide spawn hook
--   * no world scans of all Actors or all Components
--   * no touching helper Actors (TriggerVolume, Sequence, Track, Light, etc.)
--
-- What it can and cannot do
--   * God Mode and Block Damage only help when the game uses Unreal damage events.
--   * Scripted fail states (cutscene kills, forced game over triggers) can still kill you.
--   * No Attack is best effort. It disables collision and overlaps on enemy pawns.
--
-- Where this file goes
--   Mods/PlaytimeProtector/scripts/main.lua   (UE4SS uses "scripts" lowercase)


-- Feature toggles
-- GOD_MODE_ENABLED: flips SetCanBeDamaged on your current pawn
-- NO_ATTACK_ENABLED: pacifies detected enemy pawns (collision and overlaps off)
-- BLOCK_DAMAGE_ENABLED: zeros damage values in Receive*Damage hooks (damage pipeline only)
-- AGGRESSIVE_NO_ATTACK: treats most AI-controlled pawns as enemies (higher risk)
local GOD_MODE_ENABLED         = true
local NO_ATTACK_ENABLED        = true
local BLOCK_DAMAGE_ENABLED     = true
local AGGRESSIVE_NO_ATTACK     = false

-- Optional stronger suppression
-- HARD_DISABLE_ENEMIES: disables Tick on enemy pawns/controllers (stronger, more breakage risk)
-- HIDE_ENEMIES: hides enemy pawns (visual only)

local HARD_DISABLE_ENEMIES     = false
local HIDE_ENEMIES             = false

-- Runtime state
-- CURRENT_PAWN: the pawn you currently possess (set by Possess/ClientRestart hooks)
-- PACIFIED: set of enemies already handled, keyed by address/name
local CURRENT_PAWN             = nil
local CURRENT_PAWN_KEY         = nil
local PACIFIED                 = {}

-- Safety: never touch helper Actors.
-- In Chapter 1, many scripted helpers contain enemy names. Touching them can crash the game.
local IGNORE_KEYWORDS = {
    "Trigger",
    "Volume",
    "Sequence",
    "Track",
    "Light",
    "Scare",
    "Reveal",
    "Cine",
    "Cutscene",
    "Timeline",
    "Spline",
    "Door",
}

-- Allies / non-hostiles to never pacify
local FRIENDLY_KEYWORDS = {
    "Poppy",
    "Kissy",
    "KissyMissy",
    "Kissy_Missy",
    "Ally",
    "Friendly",
}

-- Enemy identification is substring based.
-- Keep this tight for UE4 builds. Expand using F8 dumps as you confirm real pawn class names.
local ENEMY_KEYWORDS = {
    -- Chapter 1
    "Huggy",
    "Wuggy",

    -- Chapter 2
    "Mommy",
    "MommyLongLegs",
    "PJ",
    "Pug",
    "Bunzo",
    "Boxy",

    -- Generic
    "Monster",
    "Chaser",
    "Enemy",
}

-- Returns UObject full name safely.
-- pcall keeps the mod from hard-failing if a reflected call breaks on a given chapter/build.
local function safe_full_name(obj)
    local ok, name = pcall(function() return obj:GetFullName() end)
    if ok and name then return name end
    return ""
end

-- Stable-ish key for an object.
-- Address is best when available; fallback to full name; last resort tostring(obj).
local function key_for(obj)
    local ok, addr = pcall(function() return obj:GetAddress() end)
    if ok and addr then return tostring(addr) end

    local name = safe_full_name(obj)
    if name ~= "" then return name end

    return tostring(obj)
end

-- True if the object is your current pawn.
-- We never want to pacify or damage-block the player pawn.
local function is_player_actor(actor)
    if not actor or not actor:IsValid() then return false end
    if CURRENT_PAWN and actor == CURRENT_PAWN then return true end
    if CURRENT_PAWN_KEY and key_for(actor) == CURRENT_PAWN_KEY then return true end
    return false
end

-- Log to UE4SS.log and attempt an on-screen message.
-- On-screen messages may not appear in shipping builds; the log output is the reliable signal.
local function notify(msg)
    print("[PlaytimeProtector] " .. msg .. "\n")

    local pc = FindFirstOf and FindFirstOf("PlayerController") or nil
    if pc and pc:IsValid() then
        pcall(function()
            pc:ClientMessage(msg, FName("PlaytimeProtector"), 4.0)
        end)
    end
end

-- Simple substring matcher (case sensitive).
-- Keywords are intentionally substring based so you can paste partial pawn names from F8 dumps.
local function string_contains_any(haystack, keywords)
    for _, kw in ipairs(keywords) do
        if string.find(haystack, kw, 1, true) then
            return true
        end
    end
    return false
end

-- UE4SS sometimes passes "Param" userdata wrappers for function params.
-- If param has a Set() method, we can write back into it.
local function safe_set_param(param, value)
    if param == nil then return end
    if type(param) == "userdata" and param.Set then
        pcall(function() param:Set(value) end)
    end
end

-- Detects whether a pawn appears to be AI-controlled.
-- Used only for Aggressive No Attack mode.
local function has_ai_controller(pawn)
    if not pawn or not pawn:IsValid() then return false end
    if is_player_actor(pawn) then return false end

    local controller = nil
    pcall(function() controller = pawn:GetController() end)

    if not controller or (controller.IsValid and not controller:IsValid()) then
        return false
    end

    local cname = safe_full_name(controller)
    if cname == "" then return false end

    if string.find(cname, "PlayerController", 1, true) then
        return false
    end

    if string.find(cname, "AIController", 1, true) then
        return true
    end

    if string.find(cname, "Controller", 1, true) then
        return true
    end

    return false
end

-- Enemy filter.
-- This UE4 SAFE build tries hard to avoid false positives that could break scripted helpers.
local function looks_like_enemy(obj)
    if not obj or not obj:IsValid() then return false end
    if is_player_actor(obj) then return false end

    local full = safe_full_name(obj)
    if full == "" then return false end

    if string_contains_any(full, FRIENDLY_KEYWORDS) then return false end
    if string_contains_any(full, IGNORE_KEYWORDS) then return false end

    -- UE4 SAFE: only treat pawn-like objects as enemies
    -- (We only call this from Pawn/Character hooks anyway, but keep this guard.)
    if (not obj.GetController) and (not string.find(full, "Pawn", 1, true)) and (not string.find(full, "Character", 1, true)) then
        return false
    end

    if string_contains_any(full, ENEMY_KEYWORDS) then
        return true
    end

    if AGGRESSIVE_NO_ATTACK and has_ai_controller(obj) then
        return true
    end

    return false
end

-- Applies current GOD_MODE_ENABLED state to the provided pawn.
-- Uses SetCanBeDamaged when available.
local function apply_god_mode(pawn)
    if not pawn or not pawn:IsValid() then return end

    pcall(function()
        pawn:SetCanBeDamaged(not GOD_MODE_ENABLED)
    end)

    notify("God Mode " .. (GOD_MODE_ENABLED and "ON" or "OFF"))
end

-- Best effort enemy pacify.
-- UE4 SAFE rules:
--   * never touch helper Actors (IGNORE_KEYWORDS)
--   * disable Actor collision, and overlaps on root/capsule only
--   * attempt to stop AI controller movement / unpossess
-- This is intentionally minimal to avoid Chapter 1 crashes.
local function pacify_enemy(enemy)
    if not NO_ATTACK_ENABLED then return end
    if not enemy or not enemy:IsValid() then return end
    if is_player_actor(enemy) then return end

    local full = safe_full_name(enemy)
    if full == "" then return end
    if string_contains_any(full, FRIENDLY_KEYWORDS) then return end
    if string_contains_any(full, IGNORE_KEYWORDS) then return end

    local k = key_for(enemy)
    if PACIFIED[k] then return end
    PACIFIED[k] = true

    -- UE4 SAFE: keep pacify minimal
    pcall(function() enemy:SetActorEnableCollision(false) end)

    pcall(function()
        local root = enemy:K2_GetRootComponent()
        if root and root:IsValid() and root.SetGenerateOverlapEvents then
            root:SetGenerateOverlapEvents(false)
        end
    end)

    pcall(function()
        if enemy.GetCapsuleComponent then
            local cap = enemy:GetCapsuleComponent()
            if cap and cap:IsValid() and cap.SetGenerateOverlapEvents then
                cap:SetGenerateOverlapEvents(false)
            end
        end
    end)

    if HIDE_ENEMIES then
        pcall(function() enemy:SetActorHiddenInGame(true) end)
    end

    if HARD_DISABLE_ENEMIES then
        pcall(function() enemy:SetActorTickEnabled(false) end)
    end

    pcall(function()
        local controller = enemy:GetController()
        if controller and controller:IsValid() then
            if controller.StopMovement then controller:StopMovement() end
            if controller.UnPossess then controller:UnPossess() end
            if HARD_DISABLE_ENEMIES and controller.SetActorTickEnabled then
                controller:SetActorTickEnabled(false)
            end
        end
    end)

    print("[PlaytimeProtector] Pacified: " .. full .. "\n")
end

-- Scan currently loaded Pawns/Characters and pacify anything that matches looks_like_enemy().
-- Useful when enemies already exist before our spawn watchers see them.
local function scan_existing_enemies()
    local pawns = FindAllOf and FindAllOf("Pawn") or nil
    if pawns then
        for _, p in pairs(pawns) do
            if looks_like_enemy(p) then pacify_enemy(p) end
        end
    end

    local chars = FindAllOf and FindAllOf("Character") or nil
    if chars then
        for _, c in pairs(chars) do
            if looks_like_enemy(c) then pacify_enemy(c) end
        end
    end
end

-- Damage interception (install after player possession)
local DAMAGE_HOOKS_INSTALLED = false
-- Hooks damage events and zeros damage for the player pawn.
-- Important: this only helps if the chapter uses the damage pipeline.
-- Scripted fail states can still kill you.
local function install_damage_hooks()
    if DAMAGE_HOOKS_INSTALLED then return end
    DAMAGE_HOOKS_INSTALLED = true

    local function block_if_player(self, damage_param)
        if not (GOD_MODE_ENABLED or BLOCK_DAMAGE_ENABLED) then return end
        if not is_player_actor(self) then return end
        safe_set_param(damage_param, 0.0)
    end

    pcall(function()
        RegisterHook("/Script/Engine.Actor:ReceiveAnyDamage", function(self, Damage)
            block_if_player(self, Damage)
        end)
        print("[PlaytimeProtector] Hooked: ReceiveAnyDamage\n")
    end)

    pcall(function()
        RegisterHook("/Script/Engine.Actor:ReceivePointDamage", function(self, Damage)
            block_if_player(self, Damage)
        end)
        print("[PlaytimeProtector] Hooked: ReceivePointDamage\n")
    end)

    pcall(function()
        RegisterHook("/Script/Engine.Actor:ReceiveRadialDamage", function(self, DamageReceived)
            block_if_player(self, DamageReceived)
        end)
        print("[PlaytimeProtector] Hooked: ReceiveRadialDamage\n")
    end)
end

-- Dumps Pawn instances and controller info to UE4SS.log.
-- Use this to discover real enemy pawn names for ENEMY_KEYWORDS.
local function dump_ai_pawns()
    print("[PlaytimeProtector] ===== AI Pawns Dump =====\n")

    local pawns = FindAllOf and FindAllOf("Pawn") or nil
    if not pawns then
        notify("No Pawn instances found")
        return
    end

    for _, p in pairs(pawns) do
        if p and p:IsValid() and (not is_player_actor(p)) then
            local full = safe_full_name(p)
            if full ~= "" and (not string_contains_any(full, IGNORE_KEYWORDS)) then
                local controller = nil
                pcall(function() controller = p:GetController() end)
                local cname = (controller and controller:IsValid()) and safe_full_name(controller) or "(no controller)"
                local ai = has_ai_controller(p) and "AI" or "NO-AI"
                print(string.format("[%s] %s\n    Controller: %s\n", ai, full, cname))
            end
        end
    end

    print("[PlaytimeProtector] =========================\n")
    notify("Dumped AI pawns to log")
end

-- Keybinds
-- If a keybind doesn't seem to do anything, check UE4SS.log first. Some builds suppress on-screen ClientMessage.
if RegisterKeyBind then
    RegisterKeyBind(Key.F1, function()
        GOD_MODE_ENABLED = not GOD_MODE_ENABLED
        apply_god_mode(CURRENT_PAWN)
    end)

    RegisterKeyBind(Key.F2, function()
        NO_ATTACK_ENABLED = not NO_ATTACK_ENABLED
        notify("No Attack " .. (NO_ATTACK_ENABLED and "ON" or "OFF"))
        if NO_ATTACK_ENABLED then
            scan_existing_enemies()
        end
    end)

    RegisterKeyBind(Key.F3, function()
        BLOCK_DAMAGE_ENABLED = not BLOCK_DAMAGE_ENABLED
        notify("Block Damage " .. (BLOCK_DAMAGE_ENABLED and "ON" or "OFF"))
    end)

    RegisterKeyBind(Key.F7, function()
        notify("Dumping likely enemy pawns (see UE4SS.log)")
        scan_existing_enemies()
    end)

    RegisterKeyBind(Key.F8, function()
        dump_ai_pawns()
    end)

    RegisterKeyBind(Key.F9, function()
        AGGRESSIVE_NO_ATTACK = not AGGRESSIVE_NO_ATTACK
        notify("Aggressive No Attack " .. (AGGRESSIVE_NO_ATTACK and "ON" or "OFF"))
        if NO_ATTACK_ENABLED then
            scan_existing_enemies()
        end
    end)
end

-- Player possession hooks
-- These are where we learn your current pawn and apply God Mode / install damage hooks.
-- UE4 SAFE does not auto-scan enemies here to reduce the chance of breaking scripted sequences.
if RegisterHook then
    RegisterHook("/Script/Engine.PlayerController:ClientRestart", function(Context, NewPawn)
        local pawn = NewPawn and NewPawn.get and NewPawn:get() or nil
        if pawn and pawn:IsValid() then
            CURRENT_PAWN     = pawn
            CURRENT_PAWN_KEY = key_for(pawn)

            install_damage_hooks()
            apply_god_mode(CURRENT_PAWN)
        end
    end)

    RegisterHook("/Script/Engine.Controller:Possess", function(Context, NewPawn)
        local pawn = NewPawn and NewPawn.get and NewPawn:get() or nil
        if pawn and pawn:IsValid() then
            CURRENT_PAWN     = pawn
            CURRENT_PAWN_KEY = key_for(pawn)

            install_damage_hooks()
            apply_god_mode(CURRENT_PAWN)
        end
    end)
end

-- Spawn watchers (UE4 SAFE)
-- We only listen for new Pawns/Characters. We intentionally do not hook Actor globally in UE4.
if NotifyOnNewObject then
    NotifyOnNewObject("/Script/Engine.Pawn", function(obj)
        if NO_ATTACK_ENABLED and looks_like_enemy(obj) then
            pacify_enemy(obj)
        end
    end)

    NotifyOnNewObject("/Script/Engine.Character", function(obj)
        if NO_ATTACK_ENABLED and looks_like_enemy(obj) then
            pacify_enemy(obj)
        end
    end)
end