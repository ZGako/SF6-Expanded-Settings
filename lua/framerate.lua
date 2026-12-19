-- High-FPS decoupled rendering & timing fixes for Street Fighter 6.
-- Keeps battle logic at 60Hz (app.bFixedUpdate) while rendering up to 240 FPS with
-- sub-frame interpolation, 60Hz camera pursuit gating, shader/audio/VFX fixes, and input trigger synthesis.

local TARGET_MACHINE_PC = 1      -- via.Application.RuntimeTargetType.TargetMachine_PC
local SCN_BATTLE_MAIN = 14       -- app.constant.scn.Index.eBattleMain
local EMPTY_MOTION_ID = 4294967295
local TRAINING_SPEED_100 = 5     -- app.training.GameSpeed.SPEED_100

local auto_unlock_fps = true
local target_fps = 120
local applied_fps = 120
local fr_settings_patched = false
local in_battle_main = false
local high_fps_hooks_enabled = false
local training_speed_60_mode = false
local battle_pause_60_mode = false
local battle_fps_applied = false
local materials_ready = false

-- Feature toggles (UI)
local enabled = true
local interp_fighters = true
local interp_projectiles = true
local interp_parts = true
local interp_camera = true
local freeze_aware = true
local fix_audio = true
local fix_afterimage = true
local fix_player_vfx = true
local fix_vfx_material = true
local fix_super_lighting = true
local fix_input_triggers = true
local auto_60_on_training_speed = true
local fix_havok_fps = true
local fix_cloth_wave_hold = true
local fix_workrate_shader_smooth = true

-- 60Hz clock & Chronos cache state
local tick_id = 0
local frames_since_last_tick = 0
local is_in_update_frame = false
local alpha = 1.0
local last_updater_rem = -1.0
local last_frame_delta = -1.0
local fallback_accum = 0.0
local vis_tick = -1
local vis_alpha = 1.0
local chronos_tick_id = -1
local chronos_cache = {
    stop = false,
    demo_world = false,
    p0d = 1.0,
    p1d = 1.0,
}

-- Per-entity / per-system caches
local players = {}               -- [addr] = { pid, last_tick, prev_pos, curr_pos, prev_rot, curr_rot, layers = {} }
local cam = {
    last_tick = -1,
    history = {},
    curr = nil,
    joint = nil,
    update_addr = nil,
    update_tick = -1,
}
local projectiles = {}           -- [addr] = { last_tick, prev_pos, curr_pos, prev_rot, curr_rot }
local shots = {}                 -- [addr] = { last_tick, layers = {} }
local parts = {}                 -- [addr] = { last_tick, mot_layers = { [idx] = {} } }

local last_sound_tick = -1
local afterimage_last_tick = {}
local player_vfx_last_tick = {}
local vfx_material_last_tick = {}

local in_update_pause_menu = false
local in_our_input_call = false
local prev_tick_down = {}
local curr_tick_down = {}

local cloth_wave_cache = {}      -- [pb_addr] = { scanned = bool, entries = { ... } }
local wr_in_our_call = false
local wr_seen_user_this_rf = {}
local wr_seen_global_this_rf = false
local wr_user_full = {}
local wr_user_rem = {}
local wr_user_tick = {}
local wr_global_full = 0.0
local wr_global_rem = 0.0
local wr_global_tick = -1

local function is_mod_active()
    return enabled and high_fps_hooks_enabled
end

local function safe_hook(type_name, method_sig, pre_fn, post_fn)
    local td = sdk.find_type_definition(type_name)
    if not td then
        log.warn("[HighFPS] Type not found: " .. tostring(type_name))
        return false
    end
    local method = td:get_method(method_sig)
    if not method then
        log.warn(string.format("[HighFPS] Method not found: %s:%s", type_name, tostring(method_sig)))
        return false
    end
    sdk.hook(method, pre_fn, post_fn)
    return true
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function to_s32(ptr)
    local v = sdk.to_int64(ptr) % 4294967296
    return v >= 2147483648 and (v - 4294967296) or v
end

local function copy_vec3(v)
    return Vector3f.new(v.x, v.y, v.z)
end

local function make_quat(x, y, z, w)
    local q = Quaternion.new(w, x, y, z)
    q.x = x
    q.y = y
    q.z = z
    q.w = w
    return q
end

local function copy_quat(q)
    return make_quat(q.x, q.y, q.z, q.w)
end

local function quat_dot(a, b)
    return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
end

local function lerp(a, b, t)
    return a + (b - a) * t
end

local function nlerp_quat(a, b, t)
    local dot = quat_dot(a, b)
    local sign = dot < 0.0 and -1.0 or 1.0
    local x = a.x + (b.x * sign - a.x) * t
    local y = a.y + (b.y * sign - a.y) * t
    local z = a.z + (b.z * sign - a.z) * t
    local w = a.w + (b.w * sign - a.w) * t
    local len = math.sqrt(x * x + y * y + z * z + w * w)
    if len > 0.0 then
        return make_quat(x / len, y / len, z / len, w / len)
    end
    return copy_quat(b)
end

local function count_table(t)
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
end

local function reset_cam_state()
    cam.last_tick = -1
    cam.history = {}
    cam.curr = nil
    cam.joint = nil
    cam.update_addr = nil
    cam.update_tick = -1
end

local function reset_all_state()
    players = {}
    reset_cam_state()
    projectiles = {}
    shots = {}
    parts = {}

    last_sound_tick = -1
    afterimage_last_tick = {}
    player_vfx_last_tick = {}
    vfx_material_last_tick = {}

    in_update_pause_menu = false
    in_our_input_call = false
    prev_tick_down = {}
    curr_tick_down = {}

    cloth_wave_cache = {}
    wr_in_our_call = false
    wr_seen_user_this_rf = {}
    wr_seen_global_this_rf = false
    wr_user_full = {}
    wr_user_rem = {}
    wr_user_tick = {}
    wr_global_full = 0.0
    wr_global_rem = 0.0
    wr_global_tick = -1

    tick_id = 0
    frames_since_last_tick = 0
    is_in_update_frame = false
    alpha = 1.0
    last_updater_rem = -1.0
    last_frame_delta = -1.0
    fallback_accum = 0.0
    vis_tick = -1
    vis_alpha = 1.0
    chronos_tick_id = -1
    chronos_cache.stop = false
    chronos_cache.demo_world = false
    chronos_cache.p0d = 1.0
    chronos_cache.p1d = 1.0
end

-- Shared skeletal TreeLayer interpolation (PlayerBehavior.mpMot, ShotBehavior.mpMot, PartsBehavior.mpMotCompInfos).
-- Interpolates both Frame progression and multi-tick BlendRate cross-fades across 0-tick render frames.
local function snapshot_motion(mot, layers)
    if not mot or not layers then return end
    local count = mot:call("getLayerCount")
    if not count or count <= 0 then return end

    for i = 0, count - 1 do
        local layer = mot:call("getLayer", i)
        if layer then
            local bank = layer:call("get_MotionBankID")
            local mid = layer:call("get_MotionID")
            local f = layer:call("get_Frame")
            local br = layer:call("get_BlendRate") or 0.0
            local valid = mid ~= EMPTY_MOTION_ID
            local lst = layers[i]

            if lst and lst.has_state and lst.bank == bank and lst.id == mid and valid then
                lst.prev_f = lst.curr_f
                lst.curr_f = f
                lst.prev_br = lst.curr_br
                lst.curr_br = br
            else
                layers[i] = {
                    bank = bank,
                    id = mid,
                    prev_f = f,
                    curr_f = f,
                    prev_br = br,
                    curr_br = br,
                    has_state = valid,
                }
            end
        end
    end
end

local function apply_motion(mot, layers, t)
    if not mot or not layers then return end
    for i, lst in pairs(layers) do
        if lst.has_state then
            local layer = mot:call("getLayer", i)
            if layer then
                local df = lst.curr_f - lst.prev_f
                if df > 0.0 and df < 3.0 then
                    layer:call("set_Frame", lerp(lst.prev_f, lst.curr_f, t))
                end

                local dbr = lst.curr_br - lst.prev_br
                if math.abs(dbr) > 0.0001 and math.abs(dbr) < 0.99 then
                    layer:call("set_BlendRate", lerp(lst.prev_br, lst.curr_br, t))
                end
            end
        end
    end
end

-- BattleChronos per-tick freeze/demo reader (hitstop, Super freeze, DI slow-mo, cinematic cameras)
local gbattle_td = sdk.find_type_definition("gBattle")
local chronos_field = gbattle_td and gbattle_td:get_field("Chronos")

local function ensure_chronos_updated()
    if chronos_tick_id == tick_id then return chronos_cache end
    chronos_tick_id = tick_id

    local ch = chronos_field and chronos_field:get_data() or nil
    if not ch then
        chronos_cache.demo_world = false
        chronos_cache.stop = false
        chronos_cache.p0d = 1.0
        chronos_cache.p1d = 1.0
        return chronos_cache
    end

    local demo = (ch:call("IsDemoWorld") or ch:call("IsDemoLowWorld")) and true or false
    chronos_cache.demo_world = demo
    if demo then
        chronos_cache.stop = false
        chronos_cache.p0d = 1.0
        chronos_cache.p1d = 1.0
        return chronos_cache
    end

    local stop = ch:call("IsSystemStop") and true or false
    chronos_cache.stop = stop
    if stop then
        chronos_cache.p0d = 0.0
        chronos_cache.p1d = 0.0
        return chronos_cache
    end

    chronos_cache.p0d = ch:call("GetDelta", 0) or 1.0
    chronos_cache.p1d = ch:call("GetDelta", 1) or 1.0
    return chronos_cache
end

local function is_player_frozen(pid)
    if not freeze_aware or chronos_cache.demo_world then return false end
    if chronos_cache.stop then return true end
    if pid == 0 then return chronos_cache.p0d <= 0.0 end
    if pid == 1 then return chronos_cache.p1d <= 0.0 end
    return false
end

local function is_camera_frozen()
    return freeze_aware and (not chronos_cache.demo_world) and chronos_cache.stop
end

-- 0. Target FPS unlock, FixedFrameRate decoupling, Havok cloth rate sync, & match resets
local via_app_td = sdk.find_type_definition("via.Application")
local via_havok_td = sdk.find_type_definition("via.havok.System")

local function get_app_prop(getter_name)
    local appc = sdk.get_native_singleton("via.Application")
    via_app_td = via_app_td or sdk.find_type_definition("via.Application")
    if not appc or not via_app_td then return nil end
    return sdk.call_native_func(appc, via_app_td, getter_name)
end

local function set_app_fixed_framerate(value)
    local appc = sdk.get_native_singleton("via.Application")
    via_app_td = via_app_td or sdk.find_type_definition("via.Application")
    if not appc or not via_app_td then return end
    if sdk.call_native_func(appc, via_app_td, "get_FixedFrameRate") ~= value then
        sdk.call_native_func(appc, via_app_td, "set_FixedFrameRate", value)
    end
end

local function get_havok_fps()
    local hs = sdk.get_native_singleton("via.havok.System")
    via_havok_td = via_havok_td or sdk.find_type_definition("via.havok.System")
    if not hs or not via_havok_td then return nil end
    return sdk.call_native_func(hs, via_havok_td, "get_Fps")
end

local function set_havok_fps(fps)
    local hs = sdk.get_native_singleton("via.havok.System")
    via_havok_td = via_havok_td or sdk.find_type_definition("via.havok.System")
    if not hs or not via_havok_td then return end
    if sdk.call_native_func(hs, via_havok_td, "get_Fps") ~= fps then
        sdk.call_native_func(hs, via_havok_td, "set_Fps", fps)
    end
end

local function set_high_fps_hooks_enabled(on)
    if high_fps_hooks_enabled == on then return end
    high_fps_hooks_enabled = on
    if not on then
        set_havok_fps(60)
        reset_all_state()
    end
end

local function get_effective_target_fps()
    return (training_speed_60_mode or battle_pause_60_mode) and 60 or target_fps
end

local function patch_flow_manager_fps(override_fps, skip_apply)
    local fm = sdk.get_managed_singleton("app.bFlowManager")
    if not fm then return false end

    local settings = fm:get_field("m_fr_settings")
    if not settings then return false end

    local count = settings:call("get_Count") or 0
    if count <= 0 then return false end

    local want_fps = override_fps or get_effective_target_fps()
    local fps = want_fps * 1.0
    local patched = false

    for i = 0, count - 1 do
        local item = settings:call("get_Item", i)
        if item then
            local pt = item:get_field("PlatformType")
            if pt ~= nil and (pt == TARGET_MACHINE_PC or (pt % 16) == TARGET_MACHINE_PC) then
                item:set_field("FrameRateFGBattle", fps)
                patched = true
            end
        end
    end

    if patched then
        fr_settings_patched = true
        applied_fps = math.floor(fps + 0.5)
        if not skip_apply and fm:call("get_MainFlowID") == SCN_BATTLE_MAIN then
            in_battle_main = true
            fm:call("applyFrameRate")
            set_app_fixed_framerate(applied_fps == 60)
            local max_fps = get_app_prop("get_MaxFps") or 60.0
            local is_high = battle_fps_applied and (max_fps > 60.0) and (not training_speed_60_mode) and (not battle_pause_60_mode)
            set_high_fps_hooks_enabled(is_high)
            set_havok_fps((is_high and fix_havok_fps) and math.floor(max_fps + 0.5) or 60)
        end
    end
    return patched
end

local function apply_effective_battle_fps()
    if not auto_unlock_fps or not in_battle_main then return end

    local want = get_effective_target_fps()
    local want_applied = (want ~= 60)
    if not want_applied and not battle_fps_applied then return end

    local fm = sdk.get_managed_singleton("app.bFlowManager")
    if not fm or fm:call("get_MainFlowID") ~= SCN_BATTLE_MAIN then return end

    battle_fps_applied = want_applied
    patch_flow_manager_fps(want, false)
end

-- Keep FrameRateFGBattle = 60 and FixedFrameRate = true during battle/costume loads
-- until uBattleCore.isMaterialReady() confirms fighter assets have finished loading.
safe_hook(
    "app.bFlowManager.FlowWork",
    "applyFrameRate(app.constant.scn.Index)",
    function(args)
        local scn_id = to_s32(args[3])
        local is_bm = (scn_id == SCN_BATTLE_MAIN)
        local st = thread.get_hook_storage()
        st["fr_is_bm"] = is_bm
        in_battle_main = is_bm

        if not is_bm then
            battle_fps_applied = false
            materials_ready = false
            if training_speed_60_mode then
                training_speed_60_mode = false
            end
            if battle_pause_60_mode then
                battle_pause_60_mode = false
            end
            if auto_unlock_fps and (not fr_settings_patched or applied_fps ~= 60) then
                patch_flow_manager_fps(60, true)
            end
            st["fr_disable_fixed"] = false
            set_high_fps_hooks_enabled(false)
        else
            local want = battle_fps_applied and get_effective_target_fps() or 60
            if auto_unlock_fps and (not fr_settings_patched or applied_fps ~= want) then
                patch_flow_manager_fps(want, true)
            end
            st["fr_disable_fixed"] = (want ~= 60)
        end
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local is_bm = st["fr_is_bm"]
        local disable_fixed = st["fr_disable_fixed"]
        st["fr_is_bm"] = nil
        st["fr_disable_fixed"] = nil
        in_battle_main = is_bm

        if disable_fixed and auto_unlock_fps then
            set_app_fixed_framerate(false)
        elseif is_bm and auto_unlock_fps then
            set_app_fixed_framerate(true)
        end

        local max_fps = get_app_prop("get_MaxFps") or 60.0
        local is_high = is_bm and battle_fps_applied and (max_fps > 60.0) and (not training_speed_60_mode) and (not battle_pause_60_mode)
        set_high_fps_hooks_enabled(is_high)
        set_havok_fps((is_high and fix_havok_fps) and math.floor(max_fps + 0.5) or 60)
        return retval
    end
)

safe_hook(
    "app.bFlowManager.FlowWork",
    "resetFrameRate",
    nil,
    function(retval)
        in_battle_main = false
        battle_fps_applied = false
        materials_ready = false
        training_speed_60_mode = false
        battle_pause_60_mode = false
        set_high_fps_hooks_enabled(false)
        if auto_unlock_fps then
            patch_flow_manager_fps(60, true)
            set_havok_fps(60)
        end
        return retval
    end
)

-- Unlock non-60 battle FPS only after fighter costume meshes and materials finish loading.
safe_hook(
    "app.battle.uBattleCore",
    "isMaterialReady",
    nil,
    function(retval)
        if auto_unlock_fps and in_battle_main and not materials_ready and (sdk.to_int64(retval) % 256) ~= 0 then
            materials_ready = true
            apply_effective_battle_fps()
        end
        return retval
    end
)

local function init_flow_manager_fps()
    local fm = sdk.get_managed_singleton("app.bFlowManager")
    if not fm then return end
    if fm:call("get_MainFlowID") == SCN_BATTLE_MAIN then
        in_battle_main = true
        materials_ready = true
        apply_effective_battle_fps()
    else
        patch_flow_manager_fps(60, true)
    end
end

if auto_unlock_fps then
    init_flow_manager_fps()
end

re.on_frame(function()
    if auto_unlock_fps and not fr_settings_patched then
        init_flow_manager_fps()
    end
end)

-- Clear cached history whenever a match, round, or Training Mode reset occurs
safe_hook("app.battle.uBattleCore", "resetBattle", function() if is_mod_active() then reset_all_state() end end, nil)
safe_hook("app.battle.uBattleCore", "endBattle(System.Boolean)", function() if is_mod_active() then reset_all_state() end end, nil)
safe_hook("app.battle.uBattleCore", "startTrainingRound", function() if is_mod_active() then reset_all_state() end end, nil)

-- 1. Single 60Hz battle clock (app.bFixedUpdate.updateFrame)
safe_hook(
    "app.bFixedUpdate",
    "updateFrame(System.Int32)",
    function(args)
        if not is_mod_active() then return end

        local flow = sdk.to_managed_object(args[2])
        if not flow then return end

        local count = to_s32(args[3])

        is_in_update_frame = count > 0
        if count > 0 then
            tick_id = tick_id + 1
            frames_since_last_tick = 0
        else
            frames_since_last_tick = frames_since_last_tick + 1
        end

        local dt = get_app_prop("get_ElapsedSecond")
        if type(dt) == "number" and dt > 0.0001 and dt < 0.05 then
            fallback_accum = fallback_accum + dt * 60.0
        end
        fallback_accum = count > 0 and clamp(fallback_accum - count, 0.0, 1.0) or clamp(fallback_accum, 0.0, 1.0)

        local updated = false
        if flow:get_field("IsEnableBattleInputUpdater") then
            local updater = flow:get_field("updater")
            local rem = updater and updater:get_field("RemainderTime") or 0.0
            local sec = updater and updater:get_field("FrameSec") or 0.0
            if sec > 0.0 and math.abs(rem - last_updater_rem) > 1e-6 then
                last_updater_rem = rem
                alpha = clamp(rem / sec, 0.0, 1.0)
                fallback_accum = alpha
                updated = true
            end
        end

        if not updated then
            local delta = flow:get_field("_FrameDelta") or 0.0
            if math.abs(delta - last_frame_delta) > 1e-6 then
                last_frame_delta = delta
                alpha = clamp(delta >= 1.0 and (delta - count) or delta, 0.0, 1.0)
                fallback_accum = alpha
                updated = true
            end
        end

        if not updated then
            alpha = fallback_accum
        end
    end,
    function(retval)
        if not is_in_update_frame then return retval end
        is_in_update_frame = false
        -- Rotate input edge-tracking tables once per completed 60Hz tick
        prev_tick_down = curr_tick_down
        curr_tick_down = {}
        return retval
    end
)

-- 2. Fighter position, rotation, and skeletal motion interpolation
safe_hook(
    "app.PlayerBehavior",
    "update",
    function(args)
        thread.get_hook_storage()["pb_this"] = is_mod_active() and sdk.to_managed_object(args[2]) or nil
    end,
    function(retval)
        local st_hs = thread.get_hook_storage()
        local pb = st_hs["pb_this"]
        st_hs["pb_this"] = nil
        if not pb or not is_mod_active() then return retval end

        local go = pb:call("get_GameObject")
        local tf = go and go:call("get_Transform")
        if not tf then return retval end

        local mot = pb:get_field("mpMot")
        local addr = pb:get_address()
        local st = players[addr]
        if not st then
            st = {
                pid = pb:get_field("_PlayerID"),
                last_tick = -1,
                layers = {},
            }
            players[addr] = st
        end

        vis_tick = tick_id
        vis_alpha = alpha
        ensure_chronos_updated()

        if st.last_tick ~= tick_id then
            st.last_tick = tick_id
            local pos = copy_vec3(tf:call("get_Position"))
            local rot = copy_quat(tf:call("get_Rotation"))
            st.prev_pos = st.curr_pos or pos
            st.curr_pos = pos
            st.prev_rot = st.curr_rot or rot
            st.curr_rot = rot
            snapshot_motion(mot, st.layers)
        end

        if is_player_frozen(st.pid) then return retval end

        if interp_fighters then
            if st.prev_pos and st.curr_pos and (st.curr_pos - st.prev_pos):length() < 2.0 then
                tf:call("set_Position", st.prev_pos:lerp(st.curr_pos, alpha))
            end
            if st.prev_rot and st.curr_rot and math.abs(quat_dot(st.prev_rot, st.curr_rot)) > 0.90 then
                tf:call("set_Rotation", nlerp_quat(st.prev_rot, st.curr_rot, alpha))
            end
            if mot then
                apply_motion(mot, st.layers, alpha)
            end
        end

        return retval
    end
)

safe_hook(
    "app.PlayerBehavior",
    "onDestroy",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        if pb then
            local addr = pb:get_address()
            players[addr] = nil
            player_vfx_last_tick[addr] = nil
            cloth_wave_cache[addr] = nil
        end
    end,
    nil
)

-- Compensate for fighter poses being interpolated up to 1 tick behind (1 - alpha) so fast downward
-- impacts (e.g. Akuma's round-win fist slam) don't miss EPVStandard.checkLanding's terrain raycast
safe_hook(
    "via.effect.script.EPVStandard",
    "checkLanding",
    function(args)
        if not interp_fighters or not is_mod_active() then return end
        local rewind = 1.0 - alpha
        if rewind <= 0.01 then return end
        local dist = sdk.to_float(args[5])
        if dist > 0.0 and dist < 5.0 then
            args[5] = sdk.float_to_ptr(dist + 1.2 * rewind)
        end
    end,
    nil
)

-- 3. Battle camera: gate UpdateBattle pursuit smoothing to 60Hz and interpolate OnLateUpdate phase-synced to fighters
safe_hook(
    "app.CameraBehavior",
    "UpdateBattle",
    function(args)
        if not is_mod_active() then return end
        local cb = sdk.to_managed_object(args[2])
        if not cb then return end

        local addr = cb:get_address()
        if addr == cam.update_addr and cam.update_tick == tick_id then
            return sdk.PreHookResult.SKIP_ORIGINAL
        end
        cam.update_addr = addr
        cam.update_tick = tick_id
    end,
    nil
)

local function resolve_cam_joint(tf)
    if not tf then return nil end
    local joints = tf:call("get_Joints")
    if not joints then return nil end
    if joints.get_size and joints:get_size() > 0 then
        return joints:get_element(0)
    end
    return nil
end

safe_hook(
    "app.CameraBehavior",
    "OnLateUpdate",
    function(args)
        thread.get_hook_storage()["cb_this"] = is_mod_active() and sdk.to_managed_object(args[2]) or nil
    end,
    function(retval)
        local hs = thread.get_hook_storage()
        local cb = hs["cb_this"]
        hs["cb_this"] = nil
        if not cb or not is_mod_active() then return retval end

        local cam_obj = cb:get_field("CameraObject")
        local cam_comp = cb:get_field("CameraComp")
        if not cam_obj or not cam_comp then return retval end
        local tf = cam_obj:call("get_Transform")
        if not tf then return retval end
        if not cam.joint or not cam.joint:call("get_Valid") then
            cam.joint = resolve_cam_joint(tf)
        end

        ensure_chronos_updated()

        if cam.last_tick ~= tick_id then
            cam.last_tick = tick_id
            local has_joint = cam.joint ~= nil and cam.joint:call("get_Valid")
            local entry = {
                tick = tick_id,
                pos = copy_vec3(tf:call("get_Position")),
                rot = copy_quat(tf:call("get_Rotation")),
                fov = cam_comp:call("get_FOV"),
                has_joint = has_joint,
                j_lpos = has_joint and copy_vec3(cam.joint:call("get_LocalPosition")) or nil,
                j_lrot = has_joint and copy_quat(cam.joint:call("get_LocalRotation")) or nil,
            }
            cam.history[tick_id] = entry
            cam.curr = entry
            for k, _ in pairs(cam.history) do
                if k < tick_id - 4 then
                    cam.history[k] = nil
                end
            end
        end

        if not cam.curr then return retval end

        local has_vis = vis_tick >= 0
        local target_tick = has_vis and vis_tick or tick_id
        local target_alpha = has_vis and vis_alpha or alpha

        local curr_entry = cam.history[target_tick] or cam.curr
        local prev_entry = cam.history[target_tick - 1] or curr_entry

        local root_cut = ((curr_entry.pos - prev_entry.pos):length() >= 2.5)
            or (math.abs(quat_dot(prev_entry.rot, curr_entry.rot)) < 0.90)
        local joint_cut = (prev_entry.has_joint ~= curr_entry.has_joint)
            or (curr_entry.has_joint and (((curr_entry.j_lpos - prev_entry.j_lpos):length() >= 2.5)
                or (math.abs(quat_dot(prev_entry.j_lrot, curr_entry.j_lrot)) < 0.90)))
        local is_cut = root_cut or joint_cut

        if interp_camera and not is_cut and not is_camera_frozen() and prev_entry.tick ~= curr_entry.tick then
            tf:call("set_Position", prev_entry.pos:lerp(curr_entry.pos, target_alpha))
            tf:call("set_Rotation", nlerp_quat(prev_entry.rot, curr_entry.rot, target_alpha))
            cam_comp:call("set_FOV", lerp(prev_entry.fov, curr_entry.fov, target_alpha))
            if curr_entry.has_joint and prev_entry.has_joint and cam.joint and cam.joint:call("get_Valid") then
                cam.joint:call("set_LocalPosition", prev_entry.j_lpos:lerp(curr_entry.j_lpos, target_alpha))
                cam.joint:call("set_LocalRotation", nlerp_quat(prev_entry.j_lrot, curr_entry.j_lrot, target_alpha))
            end
        else
            tf:call("set_Position", curr_entry.pos)
            tf:call("set_Rotation", curr_entry.rot)
            cam_comp:call("set_FOV", curr_entry.fov)
            if curr_entry.has_joint and cam.joint and cam.joint:call("get_Valid") then
                cam.joint:call("set_LocalPosition", curr_entry.j_lpos)
                cam.joint:call("set_LocalRotation", curr_entry.j_lrot)
            end
        end

        return retval
    end
)

safe_hook("app.CameraBehavior", "onDestroy", function() reset_cam_state() end, nil)

-- 4. Projectiles, animated shots, & character parts/weapons interpolation
safe_hook(
    "app.ProjectileBehavior",
    "update",
    function(args)
        thread.get_hook_storage()["proj_this"] = is_mod_active() and sdk.to_managed_object(args[2]) or nil
    end,
    function(retval)
        local hs = thread.get_hook_storage()
        local pb = hs["proj_this"]
        hs["proj_this"] = nil
        if not pb or not is_mod_active() then return retval end

        local addr = pb:get_address()
        if not pb:get_field("m_Is_Active") then
            projectiles[addr] = nil
            return retval
        end

        local go = pb:call("get_GameObject")
        local tf = go and go:call("get_Transform")
        if not tf then return retval end

        ensure_chronos_updated()

        local st = projectiles[addr]
        if not st then
            st = { last_tick = -1 }
            projectiles[addr] = st
        end

        if st.last_tick ~= tick_id then
            st.last_tick = tick_id
            local pos = copy_vec3(tf:call("get_Position"))
            local rot = copy_quat(tf:call("get_Rotation"))
            st.prev_pos = st.curr_pos or pos
            st.curr_pos = pos
            st.prev_rot = st.curr_rot or rot
            st.curr_rot = rot
        end

        if interp_projectiles and not is_camera_frozen() and st.prev_pos and st.curr_pos then
            if (st.curr_pos - st.prev_pos):length() < 2.5 then
                tf:call("set_Position", st.prev_pos:lerp(st.curr_pos, alpha))
                tf:call("set_Rotation", nlerp_quat(st.prev_rot, st.curr_rot, alpha))
            end
        end

        return retval
    end
)

safe_hook(
    "app.ProjectileBehavior",
    "onDestroy",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        if pb then projectiles[pb:get_address()] = nil end
    end,
    nil
)

safe_hook(
    "app.ShotBehavior",
    "update",
    function(args)
        thread.get_hook_storage()["shot_this"] = is_mod_active() and sdk.to_managed_object(args[2]) or nil
    end,
    function(retval)
        local hs = thread.get_hook_storage()
        local sb = hs["shot_this"]
        hs["shot_this"] = nil
        if not sb or not is_mod_active() then return retval end

        local mot = sb:get_field("mpMot")
        if not mot then return retval end

        ensure_chronos_updated()

        local addr = sb:get_address()
        local st = shots[addr]
        if not st then
            st = { last_tick = -1, layers = {} }
            shots[addr] = st
        end

        if st.last_tick ~= tick_id then
            st.last_tick = tick_id
            snapshot_motion(mot, st.layers)
        end

        if interp_projectiles and not is_camera_frozen() then
            apply_motion(mot, st.layers, alpha)
        end

        return retval
    end
)

safe_hook(
    "app.ShotBehavior",
    "onDestroy",
    function(args)
        local sb = sdk.to_managed_object(args[2])
        if sb then shots[sb:get_address()] = nil end
    end,
    nil
)

safe_hook(
    "app.PartsBehavior",
    "update",
    function(args)
        thread.get_hook_storage()["parts_this"] = is_mod_active() and sdk.to_managed_object(args[2]) or nil
    end,
    function(retval)
        local hs = thread.get_hook_storage()
        local pb = hs["parts_this"]
        hs["parts_this"] = nil
        if not pb or not is_mod_active() or not pb:get_field("_IsActive") then return retval end

        local infos = pb:get_field("mpMotCompInfos")
        if not infos then return retval end
        local count = infos:call("get_Count") or 0
        if count <= 0 then return retval end

        ensure_chronos_updated()

        local addr = pb:get_address()
        local st = parts[addr]
        if not st then
            st = { last_tick = -1, mot_layers = {} }
            parts[addr] = st
        end

        local is_tick = (st.last_tick ~= tick_id)
        if is_tick then
            st.last_tick = tick_id
        end

        local frozen = is_camera_frozen()
        for idx = 0, count - 1 do
            local info = infos:call("get_Item", idx)
            local mot = info and info:get_field("pMotComp")
            if mot then
                local layers = st.mot_layers[idx]
                if not layers then
                    layers = {}
                    st.mot_layers[idx] = layers
                end
                if is_tick then
                    snapshot_motion(mot, layers)
                end
                if interp_parts and not frozen then
                    apply_motion(mot, layers, alpha)
                end
            end
        end

        return retval
    end
)

safe_hook(
    "app.PartsBehavior",
    "onDestroy",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        if pb then parts[pb:get_address()] = nil end
    end,
    nil
)

-- 5. Zero-tick gating: skip duplicate audio, DR/DI afterimages, player VFX, material glow clears, and super timeline lighting on 0-tick frames
safe_hook(
    "app.sound.SoundBattleManager",
    "updateBattleSound",
    function(args)
        if fix_audio and is_mod_active() then
            if last_sound_tick == tick_id then
                return sdk.PreHookResult.SKIP_ORIGINAL
            end
            last_sound_tick = tick_id
        end
    end,
    nil
)

safe_hook(
    "app.esports.bBattleAfterImageControl",
    "UpdateBuffer",
    function(args)
        if fix_afterimage and is_mod_active() then
            local obj = sdk.to_managed_object(args[2])
            if obj then
                local addr = obj:get_address()
                if afterimage_last_tick[addr] == tick_id then
                    return sdk.PreHookResult.SKIP_ORIGINAL
                end
                afterimage_last_tick[addr] = tick_id
            end
        end
    end,
    nil
)

safe_hook(
    "app.esports.bBattleAfterImageControl",
    "onDestroy",
    function(args)
        local obj = sdk.to_managed_object(args[2])
        if obj then afterimage_last_tick[obj:get_address()] = nil end
    end,
    nil
)

safe_hook(
    "app.PlayerBehavior",
    "updateEffect",
    function(args)
        if fix_player_vfx and is_mod_active() then
            local pb = sdk.to_managed_object(args[2])
            if pb then
                local addr = pb:get_address()
                if player_vfx_last_tick[addr] == tick_id then
                    return sdk.PreHookResult.SKIP_ORIGINAL
                end
                player_vfx_last_tick[addr] = tick_id
            end
        end
    end,
    nil
)

-- Fixes Drive, OD, and Burnout character glow flickering on 0-tick frames
safe_hook(
    "app.vfx.VfxActorEffectManager",
    "updateMaterialEffects",
    function(args)
        if fix_vfx_material and is_mod_active() then
            local mgr = sdk.to_managed_object(args[2])
            if mgr then
                local addr = mgr:get_address()
                if vfx_material_last_tick[addr] == tick_id then
                    return sdk.PreHookResult.SKIP_ORIGINAL
                end
                vfx_material_last_tick[addr] = tick_id
            end
        end
    end,
    nil
)

safe_hook(
    "app.vfx.VfxActorEffectManager",
    "onDestroy",
    function(args)
        local mgr = sdk.to_managed_object(args[2])
        if mgr then vfx_material_last_tick[mgr:get_address()] = nil end
    end,
    nil
)

-- Prevent SF6 from disabling UIBattleAnnounceHud updates on 0-tick render subframes (fixes Round/Fight/KO running slow)
safe_hook(
    "app.UIBattleAnnounceHud",
    "SetUpdateSelf(System.Boolean)",
    function(args)
        if not is_mod_active() then return end
        if (sdk.to_int64(args[3]) % 256) == 0 and frames_since_last_tick <= 8 then
            args[3] = sdk.to_ptr(1)
        end
    end,
    nil
)

-- Prevent BattleTimeLineManager.TimeLineUpdate from turning directional/follow lights OFF
-- on 0-tick render subframes while a cinematic super's light blend is ramping at 60Hz
safe_hook(
    "app.esports.BattleTimeLineManager",
    "TimeLineUpdate",
    function(args)
        if fix_super_lighting and is_mod_active() and frames_since_last_tick > 0 and frames_since_last_tick <= 8 then
            return sdk.PreHookResult.SKIP_ORIGINAL
        end
    end,
    nil
)

-- 6. Shader timer dt-scaling (WorkRateSystem) & ClothWave_Offset_Rate 0-tick hold
local function get_shader_step_ratio()
    local dt = get_app_prop("get_ElapsedSecond")
    if type(dt) == "number" and dt > 0.0001 and dt < 0.05 then
        local r = dt * 60.0
        return r < 1.0 and r or 1.0
    end
    local max_fps = get_app_prop("get_MaxFps") or applied_fps
    return math.min(1.0, 60.0 / math.max(60.0, max_fps))
end

local function clamp_budget_step(rem, want)
    if rem > 0.0 then
        return (want > rem) and rem or want
    else
        return (want < rem) and rem or want
    end
end

safe_hook(
    "app.WorkRateSystem",
    "setUserShaderTimerDelta(app.WorkRateSystem.UserShaderTimerIndex, System.Single)",
    function(args)
        if wr_in_our_call or not is_mod_active() or not fix_workrate_shader_smooth or tick_id <= 0 then return end

        local idx = to_s32(args[3])
        if idx < 1 or idx > 6 then return end

        local delta = sdk.to_float(args[4])
        local ratio = get_shader_step_ratio()
        local step = delta * ratio

        wr_seen_user_this_rf[idx] = true
        wr_user_full[idx] = delta
        wr_user_rem[idx] = delta - step
        wr_user_tick[idx] = tick_id
        args[4] = sdk.float_to_ptr(step)
    end,
    nil
)

safe_hook(
    "app.WorkRateSystem",
    "setShaderTimerDelta(System.Single)",
    function(args)
        if wr_in_our_call or not is_mod_active() or not fix_workrate_shader_smooth or tick_id <= 0 then return end

        local delta = sdk.to_float(args[3])
        local ratio = get_shader_step_ratio()
        local step = delta * ratio

        wr_seen_global_this_rf = true
        wr_global_full = delta
        wr_global_rem = delta - step
        wr_global_tick = tick_id
        args[3] = sdk.float_to_ptr(step)
    end,
    nil
)

safe_hook(
    "app.WorkRateSystem",
    "updateShaderTimer",
    function(args)
        local st = thread.get_hook_storage()
        st["wr_active"] = false
        st["wr_this"] = nil
        if not is_mod_active() or not fix_workrate_shader_smooth then return end

        local wr = sdk.to_managed_object(args[2])
        if not wr then return end

        local ratio = get_shader_step_ratio()
        st["wr_this"] = wr
        st["wr_ratio"] = ratio
        st["wr_prev_g"] = wr:get_field("_CurrentShaderTimer")
        st["wr_had_g_delta"] = wr_seen_global_this_rf
        st["wr_active"] = true

        if tick_id <= 0 then return end

        wr_in_our_call = true
        for idx, rem in pairs(wr_user_rem) do
            if not wr_seen_user_this_rf[idx] and wr_user_tick[idx] == tick_id and math.abs(rem) > 1e-6 then
                local step = clamp_budget_step(rem, (wr_user_full[idx] or 0.0) * ratio)
                if math.abs(step) > 1e-6 then
                    wr_user_rem[idx] = rem - step
                    pcall(function() wr:call("setUserShaderTimerDelta", idx, step) end)
                end
            end
        end
        if not wr_seen_global_this_rf and wr_global_tick == tick_id and math.abs(wr_global_rem) > 1e-6 then
            local step = clamp_budget_step(wr_global_rem, wr_global_full * ratio)
            if math.abs(step) > 1e-6 then
                wr_global_rem = wr_global_rem - step
                pcall(function() wr:call("setShaderTimerDelta", step) end)
            end
        end
        wr_in_our_call = false
    end,
    function(retval)
        wr_seen_user_this_rf = {}
        wr_seen_global_this_rf = false

        local st = thread.get_hook_storage()
        local active = st["wr_active"]
        local wr = st["wr_this"]
        local prev_g = st["wr_prev_g"]
        local had_g_delta = st["wr_had_g_delta"]
        local ratio = st["wr_ratio"] or 1.0
        st["wr_active"] = nil
        st["wr_this"] = nil
        if not active or not is_mod_active() or tick_id <= 0 then return retval end

        if wr and prev_g and not had_g_delta then
            local cur_g = wr:get_field("_CurrentShaderTimer")
            local dg = cur_g and (cur_g - prev_g) or 0.0
            if dg > 0.0 and dg < 1.0 then
                wr:set_field("_CurrentShaderTimer", prev_g + dg * ratio)
            end
        end
        return retval
    end
)

local function are_meshes_ready(mesh_list)
    local count = mesh_list:call("get_Count") or 0
    for i = 0, count - 1 do
        local m = mesh_list:call("get_Item", i)
        if m and not m:call("get_MaterialReady") then
            return false
        end
    end
    return true
end

local function collect_cloth_wave_entries(mesh_list, out_entries)
    local count = mesh_list:call("get_Count") or 0
    for i = 0, count - 1 do
        local mesh = mesh_list:call("get_Item", i)
        if mesh then
            local mcnt = mesh:call("get_MaterialNum") or 0
            for mi = 0, mcnt - 1 do
                local vcnt = mesh:call("getMaterialVariableNum", mi) or 0
                for vi = 0, vcnt - 1 do
                    if mesh:call("getMaterialVariableName", mi, vi) == "ClothWave_Offset_Rate" then
                        out_entries[#out_entries + 1] = {
                            mesh = mesh,
                            mi = mi,
                            vi = vi,
                            last_nz = 0.0,
                            zero_ticks = 0,
                            last_zero_tick = -1,
                        }
                    end
                end
            end
        end
    end
end

local function get_or_scan_cloth_wave(pb)
    local pb_addr = pb:get_address()
    local rec = cloth_wave_cache[pb_addr]
    if not rec then
        rec = { scanned = false, entries = {} }
        cloth_wave_cache[pb_addr] = rec
    end
    if rec.scanned then return rec end

    local primary = pb:get_field("mpMeshes")
    if not primary or (primary:call("get_Count") or 0) == 0 then return rec end
    local extra = pb:get_field("mpExtraBodyMeshes")

    if not are_meshes_ready(primary) or (extra and not are_meshes_ready(extra)) then
        return rec
    end

    collect_cloth_wave_entries(primary, rec.entries)
    if extra then
        collect_cloth_wave_entries(extra, rec.entries)
    end
    rec.scanned = true
    return rec
end

safe_hook(
    "app.PlayerBehavior",
    "lateUpdate",
    function(args)
        thread.get_hook_storage()["pbl_this"] = (is_mod_active() and fix_cloth_wave_hold) and sdk.to_managed_object(args[2]) or nil
    end,
    function(retval)
        local hs = thread.get_hook_storage()
        local pb = hs["pbl_this"]
        hs["pbl_this"] = nil
        if not pb or tick_id <= 0 or not is_mod_active() or not fix_cloth_wave_hold then return retval end

        local rec = get_or_scan_cloth_wave(pb)
        for _, e in ipairs(rec.entries) do
            local v = e.mesh:call("getMaterialFloat", e.mi, e.vi)
            if v ~= nil then
                if v > 0.0001 then
                    e.last_nz = v
                    e.zero_ticks = 0
                    e.last_zero_tick = -1
                else
                    if e.last_zero_tick ~= tick_id then
                        e.last_zero_tick = tick_id
                        e.zero_ticks = e.zero_ticks + 1
                    end
                    if e.zero_ticks < 2 and e.last_nz > 0.0001 then
                        e.mesh:call("setMaterialFloat", e.mi, e.vi, e.last_nz)
                    elseif e.zero_ticks >= 2 then
                        e.last_nz = 0.0
                    end
                end
            end
        end
        return retval
    end
)

-- 7. Auto-revert to 60 FPS while Training Mode Game Speed (< 100%) is active
local function sync_training_speed_from_obj(obj)
    if not obj then return end
    local tdata = obj:get_field("_tData")
    local os = tdata and tdata:get_field("OtherSetting")
    if not os then return end

    local is_on = os:get_field("Is_Speed_Setting") and true or false
    local spd = os:get_field("OS_Game_Speed")
    local want_60 = auto_60_on_training_speed and is_on and spd ~= nil and (spd < TRAINING_SPEED_100)

    if training_speed_60_mode == want_60 then return end
    training_speed_60_mode = want_60
    reset_all_state()
    if auto_unlock_fps and in_battle_main and materials_ready then
        apply_effective_battle_fps()
    end
end

safe_hook(
    "app.training.tf_OtherSetting",
    "ApplyGameSpeed",
    function(args) thread.get_hook_storage()["ts_this"] = sdk.to_managed_object(args[2]) end,
    function(retval)
        local hs = thread.get_hook_storage()
        local obj = hs["ts_this"]
        hs["ts_this"] = nil
        sync_training_speed_from_obj(obj)
        return retval
    end
)

safe_hook(
    "app.training.tf_OtherSetting",
    "bBattleStart",
    function(args) thread.get_hook_storage()["ts_this"] = sdk.to_managed_object(args[2]) end,
    function(retval)
        local hs = thread.get_hook_storage()
        local obj = hs["ts_this"]
        hs["ts_this"] = nil
        sync_training_speed_from_obj(obj)
        return retval
    end
)

safe_hook(
    "app.training.tf_OtherSetting",
    "bDispose",
    nil,
    function(retval)
        if training_speed_60_mode or battle_pause_60_mode then
            training_speed_60_mode = false
            battle_pause_60_mode = false
            reset_all_state()
            if auto_unlock_fps and in_battle_main and materials_ready then
                apply_effective_battle_fps()
            end
        end
        return retval
    end
)

safe_hook(
    "app.training.tf_OtherSetting.FuncData",
    "SetPause(System.Boolean, System.Boolean, System.Int32, System.Boolean, System.Boolean)",
    function(args)
        local is_active = (sdk.to_int64(args[3]) % 256) ~= 0
        local is_menu_opened = (sdk.to_int64(args[7]) % 256) ~= 0
        local want_60
        if not is_active then
            want_60 = false
        elseif not is_menu_opened then
            want_60 = true
        else
            return
        end

        if battle_pause_60_mode == want_60 then return end
        battle_pause_60_mode = want_60
        reset_all_state()
        if auto_unlock_fps and in_battle_main and materials_ready then
            apply_effective_battle_fps()
        end
    end,
    nil
)

-- 8. Pause/battle rising-edge trigger synthesis scoped to 60Hz battle ticks & UpdatePauseMenu
local function has_trigger_bit(flags)
    return flags ~= nil and (math.floor(flags / 2) % 2) == 1
end

local function should_track_input()
    return fix_input_triggers and is_mod_active() and (is_in_update_frame or in_update_pause_menu) and not in_our_input_call
end

local function make_input_slot(id, pidx)
    if id >= 0 and id < 512 and pidx >= 0 and pidx < 4 then
        return id * 4 + pidx
    end
    return -1
end

local function record_and_should_synth(slot, down, trig)
    curr_tick_down[slot] = down and 2 or 1
    if down and not trig and prev_tick_down[slot] == 1 then
        prev_tick_down[slot] = 2
        return true
    end
    return false
end

safe_hook(
    "app.battle.bBattleFlow",
    "UpdatePauseMenu",
    function(args)
        in_update_pause_menu = is_mod_active()
    end,
    function(retval)
        in_update_pause_menu = false
        return retval
    end
)

safe_hook(
    "app.InputLayer",
    "GetFlags(app.InputAssign.Digital.Id, System.Int32)",
    function(args)
        thread.get_hook_storage()["gf_slot"] = should_track_input()
            and make_input_slot(to_s32(args[3]), to_s32(args[4]))
            or -1
    end,
    function(retval)
        local hs = thread.get_hook_storage()
        local slot = hs["gf_slot"]
        hs["gf_slot"] = -1
        if slot == nil or slot < 0 then return retval end

        local flags = sdk.to_int64(retval) % 256
        local down = (flags % 2) == 1
        local trig = has_trigger_bit(flags)
        if record_and_should_synth(slot, down, trig) then
            return sdk.to_ptr(flags + 2)
        end
        return retval
    end
)

safe_hook(
    "app.InputLayer",
    "CheckTrigger(app.InputAssign.Digital.Id, System.Int32)",
    function(args)
        local st = thread.get_hook_storage()
        st["ct_slot"] = -1
        st["ct_layer"] = nil
        if not should_track_input() then return end
        local id = to_s32(args[3])
        local pidx = to_s32(args[4])
        local slot = make_input_slot(id, pidx)
        if slot < 0 then return end

        st["ct_layer"] = sdk.to_managed_object(args[2])
        st["ct_slot"] = slot
        st["ct_id"] = id
        st["ct_pidx"] = pidx
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local layer = st["ct_layer"]
        local slot = st["ct_slot"]
        local id = st["ct_id"]
        local pidx = st["ct_pidx"]
        st["ct_slot"] = -1
        st["ct_layer"] = nil
        if not layer or slot == nil or slot < 0 then return retval end

        local trig = (sdk.to_int64(retval) % 2) == 1
        in_our_input_call = true
        local down = layer:call("CheckDown", id, pidx) and true or false
        in_our_input_call = false

        if record_and_should_synth(slot, down, trig) then
            return sdk.to_ptr(1)
        end
        return retval
    end
)

safe_hook(
    "app.InputLayer",
    "Check(app.InputAssign.Digital.Id, app.InputDigitalFlag, System.Int32)",
    function(args)
        local st = thread.get_hook_storage()
        st["ck_slot"] = -1
        st["ck_layer"] = nil
        if not should_track_input() then return end
        local req_flags = to_s32(args[4])
        if not has_trigger_bit(req_flags) then return end

        local id = to_s32(args[3])
        local pidx = to_s32(args[5])
        local slot = make_input_slot(id, pidx)
        if slot < 0 then return end

        st["ck_layer"] = sdk.to_managed_object(args[2])
        st["ck_slot"] = slot
        st["ck_id"] = id
        st["ck_pidx"] = pidx
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local layer = st["ck_layer"]
        local slot = st["ck_slot"]
        local id = st["ck_id"]
        local pidx = st["ck_pidx"]
        st["ck_slot"] = -1
        st["ck_layer"] = nil
        if not layer or slot == nil or slot < 0 then return retval end

        local trig = (sdk.to_int64(retval) % 2) == 1
        in_our_input_call = true
        local down = layer:call("CheckDown", id, pidx) and true or false
        in_our_input_call = false

        if record_and_should_synth(slot, down, trig) then
            return sdk.to_ptr(1)
        end
        return retval
    end
)

-- 9. REFramework Debug UI
re.on_draw_ui(function()
    if imgui.tree_node("High-FPS Battle") then
        _, target_fps = imgui.slider_int("Target FPS", target_fps, 30, 240)
        if imgui.button("Apply FPS") then
            fr_settings_patched = false
            reset_all_state()
            if in_battle_main and materials_ready then
                apply_effective_battle_fps()
            else
                patch_flow_manager_fps(60, true)
            end
        end
        imgui.same_line()
        if imgui.button("Reset Caches") then
            reset_all_state()
        end

        if imgui.tree_node("Settings & Fixes") then
            _, auto_unlock_fps = imgui.checkbox("Auto Unlock Battle FPS", auto_unlock_fps)
            _, enabled = imgui.checkbox("High-FPS Fixes Enabled", enabled)
            _, interp_fighters = imgui.checkbox("Interpolate Fighters & Motion Blends", interp_fighters)
            _, interp_camera = imgui.checkbox("Interpolate Camera & Gate Pursuit (60Hz)", interp_camera)
            _, interp_projectiles = imgui.checkbox("Interpolate Projectiles & Shots", interp_projectiles)
            _, interp_parts = imgui.checkbox("Interpolate Character Parts / Weapons", interp_parts)
            _, freeze_aware = imgui.checkbox("Freeze-Aware (Chronos)", freeze_aware)
            _, fix_audio = imgui.checkbox("Fix Doubled Battle Audio", fix_audio)
            _, fix_afterimage = imgui.checkbox("Fix DR/DI Afterimages", fix_afterimage)
            _, fix_player_vfx = imgui.checkbox("Fix Player VFX Requests", fix_player_vfx)
            _, fix_vfx_material = imgui.checkbox("Fix Drive/OD/Burnout Glow Flicker", fix_vfx_material)
            _, fix_super_lighting = imgui.checkbox("Fix Super Lighting / Smoke Flicker", fix_super_lighting)
            _, fix_workrate_shader_smooth = imgui.checkbox("Scale WorkRateSystem Shader Timers", fix_workrate_shader_smooth)
            _, fix_cloth_wave_hold = imgui.checkbox("Hold ClothWave_Offset_Rate on 0-Tick", fix_cloth_wave_hold)
            _, fix_havok_fps = imgui.checkbox("Sync Havok Cloth FPS", fix_havok_fps)
            _, fix_input_triggers = imgui.checkbox("Fix Pause Menu Trigger Drops", fix_input_triggers)
            _, auto_60_on_training_speed = imgui.checkbox("Auto 60 FPS on Training Game Speed < 100%", auto_60_on_training_speed)
            imgui.tree_pop()
        end

        imgui.text(string.format(
            "Active=%s (BattleMain=%s, TrainSpeed60=%s) | Target=%d Applied=%d | MaxFps=%s Fixed=%s Havok=%s",
            tostring(is_mod_active()), tostring(in_battle_main), tostring(training_speed_60_mode),
            target_fps, applied_fps, tostring(get_app_prop("get_MaxFps")),
            tostring(get_app_prop("get_FixedFrameRate")), tostring(get_havok_fps())
        ))
        imgui.text(string.format(
            "Tick=%d Alpha=%.3f VisTick=%d VisAlpha=%.3f | Tracked: P=%d Proj=%d Shot=%d Parts=%d",
            tick_id, alpha, vis_tick, vis_alpha,
            count_table(players), count_table(projectiles), count_table(shots), count_table(parts)
        ))
        imgui.tree_pop()
    end
end)
