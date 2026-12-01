-- High-FPS sub-frame visual interpolation & timing fixes for SF6 (offline / Training Mode)
local auto_unlock_fps = true
local target_fps = 120
local applied_fps = 120
local fr_settings_patched = false
local TARGET_MACHINE_PC = 1 -- via.Application.RuntimeTargetType.TargetMachine_PC
local SCN_BATTLE_MAIN = 14  -- app.constant.scn.Index.eBattleMain

local enabled = true
local interp_pos = true
local interp_motion = true
local interp_face = true
local interp_projectiles = true
local interp_parts = true
local interp_camera = true
local interp_cam_rot = true
local sync_cam_phase = true
local freeze_aware = true

local fix_audio = true
local fix_afterimage = true
local fix_player_vfx = true
local fix_vfx_mgr = false
local fix_input_triggers = true
local auto_60_on_training_speed = true
local fix_havok_fps = true
local fix_cloth_wave_hold = true
local fix_workrate_shader_smooth = true
local fix_workrate_env_ui = true
local log_pause_debug = false

local log_enabled = false
local log_burst_remaining = 10
local render_frame = 0
local logged_hooks = {}

local tick_id = 0
local last_sound_tick = -1
local skipped_sound_frames = 0
local replayed_trigger_count = 0
local pause_check_calls = 0
local tick_ran_this_rf = false
local in_update_pause_menu = false
local in_our_input_call = false
local alpha = 1.0
local last_rem = 0.0
local last_sec = 0.0
local used_updater = false

-- Phase sync: PlayerBehavior.update() runs before bFixedUpdate.update(), CameraBehavior.OnLateUpdate() runs after
local vis_tick = -1
local vis_alpha = 1.0

local players = {}          -- [player_id] = { last_tick, prev_pos, curr_pos, applied_pos, prev_rot, curr_rot, active_layer, active_prev_f, active_curr_f, applied_f, layers = {}, face_layers = {} }
local cam = { last_tick = -1, history = {}, curr = nil, prev_pos = nil, curr_pos = nil, applied_pos = nil, curr_rot = nil, mot_last_tick = -1, mot_late_tick = -1, mot_layers = {}, add_mot_layers = {}, using_mot_cam = false, last_cut = false, last_wk = false, last_hc = false }
local projectiles = {}      -- [addr] = { last_tick, prev_pos, curr_pos, prev_rot, curr_rot }
local shots = {}            -- [addr] = { last_tick, layers = {} }
local parts = {}            -- [addr] = { last_tick, mot_layers = { [idx] = {} } }

local afterimage_last_tick = {}
local player_vfx_last_tick = {}
local vfx_mgr_last_tick = {}
local prev_tick_down = {}
local curr_tick_down = {}
local prev_tm_down = {}
local curr_tm_down = {}

-- ClothWave & WorkRateSystem shader timer state
local cloth_wave_cache = {} -- [pb_addr] = { entries = { { mesh, mi, vi, last_nz, zero_ticks, last_zero_tick } } }
local cloth_wave_fixes = 0
local cloth_wave_last_val = -1.0

local wr_in_our_call = false
local wr_user_calls = 0
local wr_global_calls = 0
local wr_injected_0tick = 0
local wr_seen_user_this_rf = {}
local wr_seen_global_this_rf = false
local wr_user_full = {}
local wr_user_rem = {}
local wr_user_tick = {}
local wr_global_full = 0.0
local wr_global_rem = 0.0
local wr_global_tick = -1
local wr_last_dg = 0.0
local wr_last_dui = 0.0

-- Training Mode GameSpeed auto-60fps state (SPEED_100 = 5 in app.training.GameSpeed)
local TRAINING_SPEED_100 = 5
local training_speed_60_mode = false
local tr_speed_enabled = false
local tr_game_speed = TRAINING_SPEED_100

local function is_mod_active()
    return (not training_speed_60_mode) and (applied_fps > 60)
end

local chronos_cache = {
    stop = false,
    slow = false,
    slow_world = false,
    demo_world = false,
    wkind = 0,
    wtimer = 0,
    dt = 1.0,
    wdelta = 1.0,
    p0d = 1.0,
    p1d = 1.0,
}

local function log_once(name, msg)
    if not logged_hooks[name] then
        logged_hooks[name] = true
        log.info(string.format("[120fps] Hook fired: %s%s", name, msg and (" | " .. msg) or ""))
    end
end

local function safe_hook(type_name, method_sig, pre_fn, post_fn)
    local td = sdk.find_type_definition(type_name)
    if not td then
        log.warn("[120fps] Type not found: " .. tostring(type_name))
        return false
    end
    local method = td:get_method(method_sig)
    if not method then
        log.warn(string.format("[120fps] Method not found: %s:%s", type_name, tostring(method_sig)))
        return false
    end
    sdk.hook(method, pre_fn, post_fn)
    return true
end

local function count_table(t)
    local n = 0
    for _ in pairs(t) do
        n = n + 1
    end
    return n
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

local function fmt_vec3(v)
    if not v then return "nil" end
    return string.format("(%.3f, %.3f, %.3f)", v.x, v.y, v.z)
end

local function fmt_quat(q)
    if not q then return "nil" end
    return string.format("(%.3f, %.3f, %.3f, %.3f)", q.x, q.y, q.z, q.w)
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

local function reset_cam_state()
    cam.last_tick = -1
    cam.history = {}
    cam.curr = nil
    cam.prev_pos = nil
    cam.curr_pos = nil
    cam.applied_pos = nil
    cam.curr_rot = nil
    cam.mot_last_tick = -1
    cam.mot_late_tick = -1
    cam.mot_layers = {}
    cam.add_mot_layers = {}
    cam.using_mot_cam = false
    cam.last_cut = false
    cam.last_wk = false
    cam.last_hc = false
end

local function reset_all_state(reason)
    players = {}
    reset_cam_state()
    projectiles = {}
    shots = {}
    parts = {}
    afterimage_last_tick = {}
    player_vfx_last_tick = {}
    vfx_mgr_last_tick = {}
    prev_tick_down = {}
    curr_tick_down = {}
    prev_tm_down = {}
    curr_tm_down = {}
    cloth_wave_cache = {}
    wr_seen_user_this_rf = {}
    wr_seen_global_this_rf = false
    wr_user_full = {}
    wr_user_rem = {}
    wr_user_tick = {}
    wr_global_full = 0.0
    wr_global_rem = 0.0
    wr_global_tick = -1
    vis_tick = -1
    last_sound_tick = -1
    log.info("[120fps] Reset state: " .. tostring(reason))
end

-- Shared motion layer helpers (PlayerBehavior.mpMot/mpFace, ShotBehavior.mpMot, PartsBehavior.mpMotCompInfos)
local function restore_motion(mot, layers)
    if not mot or not layers then return end
    for i, lst in pairs(layers) do
        local layer = mot:call("getLayer", i)
        if layer and lst.curr_f then
            layer:call("set_Frame", lst.curr_f)
        end
    end
end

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
            local lst = layers[i]
            if lst and lst.bank == bank and lst.id == mid then
                lst.prev_f = lst.curr_f
                lst.curr_f = f
            else
                layers[i] = { bank = bank, id = mid, prev_f = f, curr_f = f }
            end
        end
    end
end

local function apply_motion(mot, layers, t, frozen)
    if not mot or not layers then return nil, nil, nil, nil end
    local active_layer, active_prev_f, active_curr_f, applied_f_out = nil, nil, nil, nil
    for i, lst in pairs(layers) do
        local df = lst.curr_f - lst.prev_f
        if df > 0.0 and df < 3.0 then
            local layer = mot:call("getLayer", i)
            if layer then
                local f = frozen and lst.curr_f or lerp(lst.prev_f, lst.curr_f, t)
                layer:call("set_Frame", f)
                active_layer = i
                active_prev_f = lst.prev_f
                active_curr_f = lst.curr_f
                applied_f_out = f
            end
        end
    end
    return active_layer, active_prev_f, active_curr_f, applied_f_out
end

-- BattleChronos freeze/slowdown reader (Drive Impact slow-mo, Drive Rush / hitstop freeze)
local gbattle_td = sdk.find_type_definition("gBattle")
local chronos_field = gbattle_td and gbattle_td:get_field("Chronos")

local function read_chronos()
    local ch = chronos_field and chronos_field:get_data() or nil
    if not ch then
        chronos_cache.stop = false
        chronos_cache.slow = false
        chronos_cache.slow_world = false
        chronos_cache.demo_world = false
        chronos_cache.wkind = 0
        chronos_cache.wtimer = 0
        chronos_cache.dt = 1.0
        chronos_cache.wdelta = 1.0
        chronos_cache.p0d = 1.0
        chronos_cache.p1d = 1.0
        return chronos_cache
    end

    chronos_cache.stop = ch:call("IsSystemStop") or false
    chronos_cache.slow = ch:call("IsSystemSlow") or false
    chronos_cache.slow_world = ch:call("IsSlowWorld") or false
    chronos_cache.demo_world = (ch:call("IsDemoWorld") or ch:call("IsDemoLowWorld")) and true or false
    chronos_cache.wkind = ch:call("get_WorldKind") or 0
    chronos_cache.wtimer = ch:call("get_WorldTimer") or 0
    chronos_cache.dt = ch:get_field("DeltaTime") or 1.0
    chronos_cache.wdelta = ch:get_field("WorldDelta") or 1.0
    chronos_cache.p0d = ch:call("GetDelta", 0) or 1.0
    chronos_cache.p1d = ch:call("GetDelta", 1) or 1.0
    return chronos_cache
end

local function is_player_frozen(ch, pid)
    if not freeze_aware or ch.demo_world then return false end
    if ch.stop then return true end
    if pid == 0 then return ch.p0d <= 0.0 end
    if pid == 1 then return ch.p1d <= 0.0 end
    return false
end

log.info("[120fps] Script loaded, registering hooks...")

-- 0. Auto-unlock 120fps in bFlowManager.m_fr_settings, disable FixedFrameRate on eBattleMain (14), & set Havok Fps=120
local via_app_td = sdk.find_type_definition("via.Application")

local function get_app_prop(getter_name)
    local appc = sdk.get_native_singleton("via.Application")
    via_app_td = via_app_td or sdk.find_type_definition("via.Application")
    if not appc or not via_app_td then
        return nil
    end
    return sdk.call_native_func(appc, via_app_td, getter_name)
end

local function set_app_fixed_framerate(value)
    local appc = sdk.get_native_singleton("via.Application")
    via_app_td = via_app_td or sdk.find_type_definition("via.Application")
    if not appc or not via_app_td then
        log.warn("[120fps] via.Application singleton or typedef unavailable")
        return false
    end

    local before = sdk.call_native_func(appc, via_app_td, "get_FixedFrameRate")
    sdk.call_native_func(appc, via_app_td, "set_FixedFrameRate", value)
    local after = sdk.call_native_func(appc, via_app_td, "get_FixedFrameRate")

    log.info(string.format(
        "[120fps] via.Application.FixedFrameRate: %s -> %s (target=%s)",
        tostring(before), tostring(after), tostring(value)
    ))
    return after == value
end

local via_havok_td = sdk.find_type_definition("via.havok.System")
local havok_warned_missing = false

local function get_havok_fps()
    local hs = sdk.get_native_singleton("via.havok.System")
    via_havok_td = via_havok_td or sdk.find_type_definition("via.havok.System")
    if not hs or not via_havok_td then
        return nil
    end
    return sdk.call_native_func(hs, via_havok_td, "get_Fps")
end

local function set_havok_fps(fps)
    local hs = sdk.get_native_singleton("via.havok.System")
    via_havok_td = via_havok_td or sdk.find_type_definition("via.havok.System")
    if not hs or not via_havok_td then
        if not havok_warned_missing then
            havok_warned_missing = true
            log.warn("[120fps] via.havok.System singleton or typedef unavailable")
        end
        return false
    end

    local before = sdk.call_native_func(hs, via_havok_td, "get_Fps")
    if before == fps then
        return true
    end

    sdk.call_native_func(hs, via_havok_td, "set_Fps", fps)
    local after = sdk.call_native_func(hs, via_havok_td, "get_Fps")
    log.info(string.format(
        "[120fps] via.havok.System.Fps: %s -> %s (target=%d)",
        tostring(before), tostring(after), fps
    ))
    return after == fps
end

local function patch_flow_manager_fps(override_fps, skip_apply)
    local fm = sdk.get_managed_singleton("app.bFlowManager")
    if not fm then return false end

    local settings = fm:get_field("m_fr_settings")
    if not settings then return false end

    local count = settings:call("get_Count") or 0
    if count <= 0 then return false end

    local want_fps = override_fps or (training_speed_60_mode and 60 or target_fps)
    local fps = want_fps * 1.0
    local patched_any = false
    for i = 0, count - 1 do
        local item = settings:call("get_Item", i)
        if item then
            local pt = item:get_field("PlatformType")
            if pt ~= nil and (pt == TARGET_MACHINE_PC or (pt % 16) == TARGET_MACHINE_PC) then
                -- item:set_field("FrameRate", fps)
                item:set_field("FrameRateFGBattle", fps)
                -- item:set_field("FrameRateWTBattle", fps)
                patched_any = true
                log.info(string.format(
                    "[120fps] Patched m_fr_settings[%d] (PlatformType=%s) -> %.1f",
                    i, tostring(pt), fps
                ))
            end
        end
    end

    if patched_any then
        fr_settings_patched = true
        applied_fps = math.floor(fps + 0.5)
        if not skip_apply and fm:call("get_MainFlowID") == SCN_BATTLE_MAIN then
            fm:call("applyFrameRate")
            if not is_mod_active() then
                set_app_fixed_framerate(true)
                set_havok_fps(60)
            else
                set_app_fixed_framerate(false)
                if fix_havok_fps then
                    set_havok_fps(applied_fps)
                end
            end
        end
    end
    return patched_any
end

local function set_training_speed_60_mode(want_60, reason)
    want_60 = want_60 and true or false
    if training_speed_60_mode == want_60 then return end
    training_speed_60_mode = want_60
    log.info(string.format(
        "[120fps] Training GameSpeed mode -> %s (%s | active=%s speed=%s)",
        want_60 and "60fps (mod paused)" or (tostring(target_fps) .. "fps (mod active)"),
        tostring(reason), tostring(tr_speed_enabled), tostring(tr_game_speed)
    ))
    reset_all_state(want_60 and "training_speed_60fps" or "training_speed_highfps")
    if auto_unlock_fps then
        patch_flow_manager_fps(want_60 and 60 or target_fps)
    else
        local high = (not want_60) and (applied_fps > 60)
        set_app_fixed_framerate(not high)
        set_havok_fps((high and fix_havok_fps) and applied_fps or 60)
    end
end

local function sync_training_speed_from_tdata(tdata, reason)
    if not tdata then return end
    local os = tdata:get_field("OtherSetting")
    if not os then return end
    local is_on = os:get_field("Is_Speed_Setting") and true or false
    local spd = os:get_field("OS_Game_Speed")
    tr_speed_enabled = is_on
    tr_game_speed = spd ~= nil and spd or TRAINING_SPEED_100
    local want_60 = auto_60_on_training_speed and tr_speed_enabled and (tr_game_speed < TRAINING_SPEED_100)
    set_training_speed_60_mode(want_60, reason)
end

safe_hook(
    "app.bFlowManager.FlowWork",
    "applyFrameRate(app.constant.scn.Index)",
    function(args)
        local scn_id = to_s32(args[3])
        thread.get_hook_storage()["scn_id"] = scn_id
        if auto_unlock_fps then
            local want = training_speed_60_mode and 60 or target_fps
            if not fr_settings_patched or applied_fps ~= want then
                patch_flow_manager_fps(want, true)
            end
        end
    end,
    function(retval)
        local scn_id = thread.get_hook_storage()["scn_id"]
        log_once("bFlowManager.FlowWork.applyFrameRate", string.format("scn_id=%s", tostring(scn_id)))
        if scn_id == SCN_BATTLE_MAIN then
            if not is_mod_active() then
                log.info("[120fps] FlowWork.applyFrameRate(eBattleMain=14) -> keeping 60fps")
                set_app_fixed_framerate(true)
                set_havok_fps(60)
            elseif auto_unlock_fps then
                log.info(string.format("[120fps] FlowWork.applyFrameRate(eBattleMain=14) -> forcing FixedFrameRate = false (%dfps)", applied_fps))
                set_app_fixed_framerate(false)
                if fix_havok_fps then
                    set_havok_fps(applied_fps)
                end
            end
        else
            if training_speed_60_mode then
                training_speed_60_mode = false
                if auto_unlock_fps then
                    patch_flow_manager_fps(target_fps, true)
                end
            end
            set_havok_fps(60)
        end
        return retval
    end
)

if auto_unlock_fps then
    patch_flow_manager_fps(target_fps)
    if is_mod_active() and fix_havok_fps then
        set_havok_fps(applied_fps)
    end
end

re.on_frame(function()
    if auto_unlock_fps and not fr_settings_patched then
        patch_flow_manager_fps(target_fps)
    end
end)

-- 1. Count 60Hz battle ticks
safe_hook(
    "app.battle.bBattleFlow",
    "updateFrame(System.Int32, System.Int32)",
    function(args)
        tick_ran_this_rf = true
    end,
    function(retval)
        tick_id = tick_id + 1
        log_once("bBattleFlow.updateFrame", string.format("tick_id=%d", tick_id))
        return retval
    end
)

-- 2. Read sub-frame remainder alpha after fixed-update accumulator runs
safe_hook(
    "app.bFixedUpdate",
    "update",
    function(args)
        tick_ran_this_rf = false
        thread.get_hook_storage()["this"] = sdk.to_managed_object(args[2])
    end,
    function(retval)
        if tick_ran_this_rf then
            prev_tick_down = curr_tick_down
            curr_tick_down = {}
            prev_tm_down = curr_tm_down
            curr_tm_down = {}
            tick_ran_this_rf = false
        end
        render_frame = render_frame + 1
        local flow = thread.get_hook_storage()["this"]
        local updater = flow and flow:get_field("updater")
        if updater and flow:get_field("IsEnableBattleInputUpdater") then
            used_updater = true
            last_rem = updater:get_field("RemainderTime") or 0.0
            last_sec = updater:get_field("FrameSec") or 0.0
            if last_sec > 0.0 then
                alpha = math.max(0.0, math.min(1.0, last_rem / last_sec))
            end
        else
            used_updater = false
            last_rem = flow and flow:get_field("_FrameDelta") or 0.0
            last_sec = 1.0
            alpha = math.max(0.0, math.min(1.0, last_rem))
        end

        local ch = read_chronos()
        log_once("bFixedUpdate.update", string.format("used_updater=%s rem=%.5f sec=%.5f alpha=%.3f", tostring(used_updater), last_rem, last_sec, alpha))

        if log_burst_remaining > 0 or (log_enabled and (render_frame % 60 == 0)) then
            local p1 = players[0]
            local p1_info
            if p1 then
                local layer_str = p1.active_layer and string.format(
                    "L%d:%.2f->%.2f@%.2f",
                    p1.active_layer, p1.active_prev_f or -1.0, p1.active_curr_f or -1.0, p1.applied_f or -1.0
                ) or "L-:static"
                p1_info = string.format(
                    "p1_pos=%s->%s@%s %s",
                    fmt_vec3(p1.prev_pos), fmt_vec3(p1.curr_pos), fmt_vec3(p1.applied_pos), layer_str
                )
            else
                p1_info = "p1=nil"
            end
            local alpha_src = used_updater and string.format("upd %.5f/%.5f", last_rem, last_sec) or string.format("fdelta %.4f", last_rem)
            log.info(string.format(
                "[120fps] rf=%d tick=%d alpha=%.3f (%s) | ch(stop=%s slow=%s demo=%s wk=%d wt=%d p0=%.2f p1=%.2f) | %s | cam_pos=%s->%s@%s cam_rot=%s motCam=%s cut=%s(wk=%s hc=%s)",
                render_frame, tick_id, alpha, alpha_src,
                tostring(ch.stop), tostring(ch.slow), tostring(ch.demo_world), ch.wkind, ch.wtimer, ch.p0d, ch.p1d,
                p1_info, fmt_vec3(cam.prev_pos), fmt_vec3(cam.curr_pos), fmt_vec3(cam.applied_pos), fmt_quat(cam.curr_rot),
                tostring(cam.using_mot_cam), tostring(cam.last_cut), tostring(cam.last_wk), tostring(cam.last_hc)
            ))
            if log_burst_remaining > 0 then
                log_burst_remaining = log_burst_remaining - 1
            end
        end

        return retval
    end
)

-- 3. Fighter position + skeleton + face motion interpolation & Havok cloth 120Hz rate
safe_hook(
    "app.PlayerBehavior",
    "update",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        thread.get_hook_storage()["this"] = pb

        -- Restore true 60Hz state before SF6's update runs
        -- local pid = pb:get_field("_PlayerID")
        -- local st = players[pid]
        -- if st then
        --     local tf = pb:call("get_GameObject"):call("get_Transform")
        --     if st.curr_pos then
        --         tf:call("set_Position", st.curr_pos)
        --     end
        --     if st.curr_rot then
        --         tf:call("set_Rotation", st.curr_rot)
        --     end
        --     restore_motion(pb:get_field("mpMot"), st.layers)
        --     restore_motion(pb:get_field("mpFace"), st.face_layers)
        -- end
    end,
    function(retval)
        local pb = thread.get_hook_storage()["this"]
        if not pb then return retval end
        local pid = pb:get_field("_PlayerID")
        log_once("PlayerBehavior.update", string.format("pid=%s", tostring(pid)))

        if pid == 0 then
            local want_havok = (is_mod_active() and fix_havok_fps) and applied_fps or 60
            set_havok_fps(want_havok)
        end

        vis_tick = tick_id
        vis_alpha = alpha

        local st = players[pid]
        if not st then
            st = { last_tick = -1, layers = {}, face_layers = {} }
            players[pid] = st
        end

        local tf = pb:call("get_GameObject"):call("get_Transform")
        local mot = pb:get_field("mpMot")
        -- local face = pb:get_field("mpFace")

        -- Snapshot newly-computed 60Hz state on tick frames
        if st.last_tick ~= tick_id then
            st.last_tick = tick_id
            local pos = copy_vec3(tf:call("get_Position"))
            local rot = copy_quat(tf:call("get_Rotation"))
            st.prev_pos = st.curr_pos or pos
            st.curr_pos = pos
            st.prev_rot = st.curr_rot or rot
            st.curr_rot = rot

            snapshot_motion(mot, st.layers)
            -- snapshot_motion(face, st.face_layers)
        end

        local ch = read_chronos()
        local frozen = is_player_frozen(ch, pid)

        if not enabled or not is_mod_active() then
            st.applied_pos = st.curr_pos
            st.applied_f = nil
            return retval
        end

        -- Apply sub-frame position & rotation lerp (skip on big teleports/resets, flips, or freeze)
        local applied_pos = st.curr_pos
        if interp_pos and not frozen then
            if st.prev_pos and st.curr_pos and (st.curr_pos - st.prev_pos):length() < 2.0 then
                applied_pos = st.prev_pos:lerp(st.curr_pos, alpha)
                tf:call("set_Position", applied_pos)
            end
            if st.prev_rot and st.curr_rot and math.abs(quat_dot(st.prev_rot, st.curr_rot)) > 0.90 then
                tf:call("set_Rotation", nlerp_quat(st.prev_rot, st.curr_rot, alpha))
            end
        end
        st.applied_pos = applied_pos

        -- Apply sub-frame skeleton & face animation frame lerp
        st.applied_f = nil
        if interp_motion and mot then
            local al, apf, acf, af = apply_motion(mot, st.layers, alpha, frozen)
            if al ~= nil then
                st.active_layer = al
                st.active_prev_f = apf
                st.active_curr_f = acf
                st.applied_f = af
            end
        end
        -- if interp_face and face then
        --     apply_motion(face, st.face_layers, alpha, frozen)
        -- end

        return retval
    end
)

safe_hook(
    "app.PlayerBehavior",
    "onDestroy",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        local pid = pb and pb:get_field("_PlayerID")
        if pid ~= nil then
            players[pid] = nil
        end
        if pb then
            local addr = pb:get_address()
            player_vfx_last_tick[addr] = nil
            cloth_wave_cache[addr] = nil
        end
    end,
    nil
)

-- 4. Battle camera interpolation (with phase sync + cut detection + SA3 MotionCamera)
-- safe_hook(
--     "app.CameraBehavior",
--     "update",
--     function(args)
--         local cb = sdk.to_managed_object(args[2])
--         thread.get_hook_storage()["this"] = cb
--         if cb then
--             restore_motion(cb:get_field("MotionComp"), cam.mot_layers)
--             restore_motion(cb:get_field("AddMotion"), cam.add_mot_layers)
--             if cam.curr then
--                 local cam_obj = cb:get_field("CameraObject")
--                 local cam_comp = cb:get_field("CameraComp")
--                 if cam_obj and cam_comp then
--                     local tf = cam_obj:call("get_Transform")
--                     tf:call("set_Position", cam.curr.pos)
--                     tf:call("set_Rotation", cam.curr.rot)
--                     cam_comp:call("set_FOV", cam.curr.fov)
--                 end
--             end
--         end
--     end,
--     function(retval)
--         local cb = thread.get_hook_storage()["this"]
--         if not cb then return retval end
--         local mot_cam = cb:get_field("MotionComp")
--         local add_mot = cb:get_field("AddMotion")

--         if cam.mot_last_tick ~= tick_id then
--             cam.mot_last_tick = tick_id
--             snapshot_motion(mot_cam, cam.mot_layers)
--             snapshot_motion(add_mot, cam.add_mot_layers)
--         end

--         cam.using_mot_cam = false
--         if enabled and interp_camera and is_mod_active() then
--             local ch = read_chronos()
--             local frozen = freeze_aware and ch.stop and not ch.demo_world
--             local t = (sync_cam_phase and vis_tick >= 0 and vis_tick == tick_id) and vis_alpha or alpha
--             local al = apply_motion(mot_cam, cam.mot_layers, t, frozen)
--             local al2 = apply_motion(add_mot, cam.add_mot_layers, t, frozen)
--             cam.using_mot_cam = (al ~= nil) or (al2 ~= nil)
--         end

--         return retval
--     end
-- )

safe_hook(
    "app.CameraBehavior",
    "OnLateUpdate",
    function(args)
        local cb = sdk.to_managed_object(args[2])
        thread.get_hook_storage()["this"] = cb
        -- if cb and not cam.using_mot_cam and cam.mot_late_tick >= 0 then
        --     restore_motion(cb:get_field("MotionComp"), cam.mot_layers)
        --     restore_motion(cb:get_field("AddMotion"), cam.add_mot_layers)
        -- end
    end,
    function(retval)
        local cb = thread.get_hook_storage()["this"]
        if not cb then return retval end
        local cam_obj = cb:get_field("CameraObject")
        local cam_comp = cb:get_field("CameraComp")
        if not cam_obj or not cam_comp then return retval end
        local tf = cam_obj:call("get_Transform")

        if cam.last_tick ~= tick_id then
            cam.last_tick = tick_id
            local pos = copy_vec3(tf:call("get_Position"))
            local rot = copy_quat(tf:call("get_Rotation"))
            local fov = cam_comp:call("get_FOV")

            local entry = { pos = pos, rot = rot, fov = fov }
            cam.history[tick_id] = entry
            cam.curr = entry
            cam.curr_rot = rot

            for k, _ in pairs(cam.history) do
                if k < tick_id - 4 then
                    cam.history[k] = nil
                end
            end

            log_once("CameraBehavior.OnLateUpdate", string.format("pos=%s rot=%s fov=%.2f", fmt_vec3(pos), fmt_quat(rot), fov))
        end

        local target_tick = (sync_cam_phase and vis_tick >= 0) and vis_tick or tick_id
        local target_alpha = (sync_cam_phase and vis_tick >= 0) and vis_alpha or alpha

        local curr_entry = cam.history[target_tick] or cam.curr
        local prev_entry = cam.history[target_tick - 1] or curr_entry
        if not curr_entry then return retval end

        cam.prev_pos = prev_entry.pos
        cam.curr_pos = curr_entry.pos
        cam.curr_rot = curr_entry.rot

        if not enabled or not interp_camera or not is_mod_active() then
            cam.applied_pos = curr_entry.pos
            cam.last_cut = false
            return retval
        end

        local ch = read_chronos()
        local frozen = freeze_aware and ch.stop and not ch.demo_world

        -- if not cam.using_mot_cam then
        --     local mot_cam = cb:get_field("MotionComp")
        --     local add_mot = cb:get_field("AddMotion")
        --     if cam.mot_late_tick ~= tick_id then
        --         cam.mot_late_tick = tick_id
        --         snapshot_motion(mot_cam, cam.mot_layers)
        --         snapshot_motion(add_mot, cam.add_mot_layers)
        --     end
        --     local al = apply_motion(mot_cam, cam.mot_layers, target_alpha, frozen)
        --     local al2 = apply_motion(add_mot, cam.add_mot_layers, target_alpha, frozen)
        --     if al ~= nil or al2 ~= nil then
        --         cam.using_mot_cam = true
        --     end
        -- end

        -- local warp_keep = cb:get_field("WarpFlagKeep")
        -- local hokan_cancel = cb:get_field("HokanCancel")
        -- local geom_cut = ((curr_entry.pos - prev_entry.pos):length() >= 2.5)
        --     or (math.abs(quat_dot(prev_entry.rot, curr_entry.rot)) < 0.90)
        -- local is_cut = geom_cut or ((not ch.demo_world) and (warp_keep or hokan_cancel))
        -- cam.last_cut = is_cut and true or false
        -- cam.last_wk = warp_keep and true or false
        -- cam.last_hc = hokan_cancel and true or false

        local applied_cam_pos = curr_entry.pos
        if not is_cut and not frozen and prev_entry ~= curr_entry then
            applied_cam_pos = prev_entry.pos:lerp(curr_entry.pos, target_alpha)
            tf:call("set_Position", applied_cam_pos)
            if interp_cam_rot then
                tf:call("set_Rotation", nlerp_quat(prev_entry.rot, curr_entry.rot, target_alpha))
            end
            cam_comp:call("set_FOV", lerp(prev_entry.fov, curr_entry.fov, target_alpha))
        else
            tf:call("set_Position", curr_entry.pos)
            if interp_cam_rot then
                tf:call("set_Rotation", curr_entry.rot)
            end
            cam_comp:call("set_FOV", curr_entry.fov)
        end
        cam.applied_pos = applied_cam_pos

        return retval
    end
)

safe_hook(
    "app.CameraBehavior",
    "onDestroy",
    function(args)
        reset_cam_state()
    end,
    nil
)

-- 5. Projectiles & animated shots interpolation
local function clear_proj_entry(args)
    local pb = sdk.to_managed_object(args[2])
    if pb then
        projectiles[pb:get_address()] = nil
    end
end

safe_hook(
    "app.ProjectileBehavior",
    "update",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        thread.get_hook_storage()["this"] = pb
        -- if not pb then return end
        -- local st = projectiles[pb:get_address()]
        -- if st and st.curr_pos and pb:get_field("m_Is_Active") then
        --     local tf = pb:call("get_GameObject"):call("get_Transform")
        --     tf:call("set_Position", st.curr_pos)
        --     tf:call("set_Rotation", st.curr_rot)
        -- end
    end,
    function(retval)
        local pb = thread.get_hook_storage()["this"]
        if not pb then return retval end
        local addr = pb:get_address()
        if not pb:get_field("m_Is_Active") then
            projectiles[addr] = nil
            return retval
        end

        log_once("ProjectileBehavior.update")
        local st = projectiles[addr]
        if not st then
            st = { last_tick = -1 }
            projectiles[addr] = st
        end

        local tf = pb:call("get_GameObject"):call("get_Transform")
        if st.last_tick ~= tick_id then
            st.last_tick = tick_id
            local pos = copy_vec3(tf:call("get_Position"))
            local rot = copy_quat(tf:call("get_Rotation"))
            st.prev_pos = st.curr_pos or pos
            st.curr_pos = pos
            st.prev_rot = st.curr_rot or rot
            st.curr_rot = rot
        end

        if enabled and interp_projectiles and is_mod_active() and st.prev_pos and st.curr_pos then
            local ch = read_chronos()
            local frozen = freeze_aware and ch.stop
            if not frozen and (st.curr_pos - st.prev_pos):length() < 2.5 then
                tf:call("set_Position", st.prev_pos:lerp(st.curr_pos, alpha))
                tf:call("set_Rotation", nlerp_quat(st.prev_rot, st.curr_rot, alpha))
            end
        end

        return retval
    end
)

-- safe_hook("app.ProjectileBehavior", "Activate(System.Boolean)", clear_proj_entry, nil)
-- safe_hook("app.ProjectileBehavior", "Deactivate(System.Boolean, System.Boolean)", clear_proj_entry, nil)
safe_hook("app.ProjectileBehavior", "onDestroy", clear_proj_entry, nil)

local function clear_shot_entry(args)
    local sb = sdk.to_managed_object(args[2])
    if sb then
        shots[sb:get_address()] = nil
    end
end

safe_hook(
    "app.ShotBehavior",
    "update",
    function(args)
        local sb = sdk.to_managed_object(args[2])
        thread.get_hook_storage()["this"] = sb
        -- if not sb then return end
        -- local st = shots[sb:get_address()]
        -- if st then
        --     restore_motion(sb:get_field("mpMot"), st.layers)
        -- end
    end,
    function(retval)
        local sb = thread.get_hook_storage()["this"]
        if not sb then return retval end
        local mot = sb:get_field("mpMot")
        if not mot then return retval end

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

        if enabled and interp_projectiles and is_mod_active() then
            local ch = read_chronos()
            apply_motion(mot, st.layers, alpha, freeze_aware and ch.stop)
        end

        return retval
    end
)

-- safe_hook("app.ShotBehavior", "Activate(System.Int32, System.Boolean, System.UInt32)", clear_shot_entry, nil)
-- safe_hook("app.ShotBehavior", "Deactivate", clear_shot_entry, nil)
safe_hook("app.ShotBehavior", "onDestroy", clear_shot_entry, nil)

-- 6. Character parts / weapons motion interpolation
safe_hook(
    "app.PartsBehavior",
    "update",
    function(args)
        local pb = sdk.to_managed_object(args[2])
        thread.get_hook_storage()["this"] = pb
        if not pb then return end
        -- local st = parts[pb:get_address()]
        -- if not st then return end
        -- local infos = pb:get_field("mpMotCompInfos")
        -- if not infos then return end
        -- local count = infos:call("get_Count") or 0
        -- for idx = 0, count - 1 do
        --     local info = infos:call("get_Item", idx)
        --     local mot = info and info:get_field("pMotComp")
        --     if mot and st.mot_layers[idx] then
        --         restore_motion(mot, st.mot_layers[idx])
        --     end
        -- end
    end,
    function(retval)
        local pb = thread.get_hook_storage()["this"]
        if not pb then return retval end
        local infos = pb:get_field("mpMotCompInfos")
        if not infos then return retval end

        local addr = pb:get_address()
        local st = parts[addr]
        if not st then
            st = { last_tick = -1, mot_layers = {} }
            parts[addr] = st
        end

        local count = infos:call("get_Count") or 0
        local is_tick = (st.last_tick ~= tick_id)
        if is_tick then
            st.last_tick = tick_id
        end

        local ch = read_chronos()
        local frozen = freeze_aware and ch.stop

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
                if enabled and interp_parts and is_mod_active() then
                    apply_motion(mot, layers, alpha, frozen)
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
        if pb then
            parts[pb:get_address()] = nil
        end
    end,
    nil
)

-- 7. Drive Rush / Drive Impact & 0-tick gating (Audio, Afterimages, VFX)
safe_hook(
    "app.sound.SoundBattleManager",
    "updateBattleSound",
    function(args)
        log_once("SoundBattleManager.updateBattleSound")
        if fix_audio and is_mod_active() then
            if last_sound_tick == tick_id then
                skipped_sound_frames = skipped_sound_frames + 1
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
        log_once("bBattleAfterImageControl.UpdateBuffer")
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
    "app.PlayerBehavior",
    "updateEffect",
    function(args)
        log_once("PlayerBehavior.updateEffect")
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

safe_hook(
    "app.vfx.VfxActorEffectManager",
    "update",
    function(args)
        log_once("VfxActorEffectManager.update")
        if fix_vfx_mgr and is_mod_active() then
            local mgr = sdk.to_managed_object(args[2])
            if mgr then
                local addr = mgr:get_address()
                if vfx_mgr_last_tick[addr] == tick_id then
                    return sdk.PreHookResult.SKIP_ORIGINAL
                end
                vfx_mgr_last_tick[addr] = tick_id
            end
        end
    end,
    nil
)

-- 7b. ClothWave 0-tick Offset_Rate hold & WorkRateSystem smooth arbitrary-FPS shader timer scaling
local function get_shader_step_ratio()
    local dt = get_app_prop("get_ElapsedSecond")
    if type(dt) == "number" and dt > 0.0001 and dt < 0.05 then
        local r = dt * 60.0
        return r < 1.0 and r or 1.0
    end
    return math.min(1.0, 60.0 / math.max(60, applied_fps))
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
        local idx = to_s32(args[3])
        local delta = sdk.to_float(args[4])
        log_once("WorkRateSystem.setUserShaderTimerDelta", string.format("idx=%d delta=%.5f", idx, delta))
        if wr_in_our_call or not is_mod_active() then return end
        wr_user_calls = wr_user_calls + 1
        wr_seen_user_this_rf[idx] = true
        if fix_workrate_shader_smooth and tick_id > 0 then
            local ratio = get_shader_step_ratio()
            local step = delta * ratio
            wr_user_full[idx] = delta
            wr_user_rem[idx] = delta - step
            wr_user_tick[idx] = tick_id
            args[4] = sdk.float_to_ptr(step)
        end
    end,
    nil
)

safe_hook(
    "app.WorkRateSystem",
    "setShaderTimerDelta(System.Single)",
    function(args)
        local delta = sdk.to_float(args[3])
        log_once("WorkRateSystem.setShaderTimerDelta", string.format("delta=%.5f", delta))
        if wr_in_our_call or not is_mod_active() then return end
        wr_global_calls = wr_global_calls + 1
        wr_seen_global_this_rf = true
        if fix_workrate_shader_smooth and tick_id > 0 then
            local ratio = get_shader_step_ratio()
            local step = delta * ratio
            wr_global_full = delta
            wr_global_rem = delta - step
            wr_global_tick = tick_id
            args[3] = sdk.float_to_ptr(step)
        end
    end,
    nil
)

safe_hook(
    "app.WorkRateSystem",
    "updateShaderTimer",
    function(args)
        local wr = sdk.to_managed_object(args[2])
        local st = thread.get_hook_storage()
        st["this"] = wr
        log_once("WorkRateSystem.updateShaderTimer")

        local ratio = get_shader_step_ratio()
        st["ratio"] = ratio
        st["had_g_delta"] = wr_seen_global_this_rf
        if wr then
            st["prev_g"] = wr:get_field("_CurrentShaderTimer")
            st["prev_ui"] = wr:get_field("_CurrentUIShaderTimer")
        end

        if wr and fix_workrate_shader_smooth and is_mod_active() and tick_id > 0 then
            wr_in_our_call = true
            for idx, rem in pairs(wr_user_rem) do
                if not wr_seen_user_this_rf[idx] and wr_user_tick[idx] == tick_id and math.abs(rem) > 1e-6 then
                    local step = clamp_budget_step(rem, (wr_user_full[idx] or 0.0) * ratio)
                    if math.abs(step) > 1e-6 then
                        pcall(function() wr:call("setUserShaderTimerDelta", idx, step) end)
                        wr_user_rem[idx] = rem - step
                        wr_injected_0tick = wr_injected_0tick + 1
                    end
                end
            end
            if not wr_seen_global_this_rf and wr_global_tick == tick_id and math.abs(wr_global_rem) > 1e-6 then
                local step = clamp_budget_step(wr_global_rem, wr_global_full * ratio)
                if math.abs(step) > 1e-6 then
                    pcall(function() wr:call("setShaderTimerDelta", step) end)
                    wr_global_rem = wr_global_rem - step
                    wr_injected_0tick = wr_injected_0tick + 1
                end
            end
            wr_in_our_call = false
        end
    end,
    function(retval)
        wr_seen_user_this_rf = {}
        wr_seen_global_this_rf = false
        local st = thread.get_hook_storage()
        local wr = st["this"]
        if wr then
            local cur_g = wr:get_field("_CurrentShaderTimer")
            local cur_ui = wr:get_field("_CurrentUIShaderTimer")
            local prev_g = st["prev_g"]
            local prev_ui = st["prev_ui"]
            local ratio = st["ratio"] or 1.0
            local dg = (cur_g and prev_g) and (cur_g - prev_g) or 0.0
            local dui = (cur_ui and prev_ui) and (cur_ui - prev_ui) or 0.0
            wr_last_dg = dg
            wr_last_dui = dui

            if fix_workrate_env_ui and is_mod_active() and tick_id > 0 then
                if not st["had_g_delta"] and dg > 0.0 and dg < 1.0 then
                    wr:set_field("_CurrentShaderTimer", prev_g + dg * ratio)
                end
                if dui > 0.0 and dui < 1.0 then
                    wr:set_field("_CurrentUIShaderTimer", prev_ui + dui * ratio)
                end
            end
        end
        return retval
    end
)

local function get_cloth_wave_rec(pb)
    local pb_addr = pb:get_address()
    local rec = cloth_wave_cache[pb_addr]
    if rec then return rec end

    rec = { entries = {} }
    local root = pb:call("get_GameObject")
    if root then
        local visited = {}
        local function scan_meshes(go, depth)
            if not go or depth > 5 then return end
            local a = go:get_address()
            if visited[a] then return end
            visited[a] = true
            local comps = go:call("get_Components")
            if comps then
                local n = comps:get_size() or 0
                for i = 0, n - 1 do
                    local c = comps:get_element(i)
                    local td = c and c:get_type_definition()
                    if td and td:get_full_name() == "via.render.Mesh" then
                        local mcnt = c:call("get_MaterialNum") or 0
                        for mi = 0, mcnt - 1 do
                            local vcnt = c:call("getMaterialVariableNum", mi) or 0
                            for vi = 0, vcnt - 1 do
                                if c:call("getMaterialVariableName", mi, vi) == "ClothWave_Offset_Rate" then
                                    rec.entries[#rec.entries + 1] = {
                                        mesh = c,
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
            local tf = go:call("get_Transform")
            local ch = tf and tf:call("get_Child")
            while ch do
                scan_meshes(ch:call("get_GameObject"), depth + 1)
                ch = ch:call("get_Next")
            end
        end
        scan_meshes(root, 0)
    end
    cloth_wave_cache[pb_addr] = rec
    log_once("cloth_wave_scan_" .. tostring(pb_addr), string.format("found %d Offset_Rate vars", #rec.entries))
    return rec
end

safe_hook(
    "app.PlayerBehavior",
    "lateUpdate",
    function(args)
        thread.get_hook_storage()["this"] = sdk.to_managed_object(args[2])
    end,
    function(retval)
        local pb = thread.get_hook_storage()["this"]
        if not pb or tick_id <= 0 or not is_mod_active() then return retval end
        log_once("PlayerBehavior.lateUpdate")
        local pid = pb:get_field("_PlayerID")
        local rec = get_cloth_wave_rec(pb)
        for idx, e in ipairs(rec.entries) do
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
                    if fix_cloth_wave_hold and e.zero_ticks < 2 and e.last_nz > 0.0001 then
                        e.mesh:call("setMaterialFloat", e.mi, e.vi, e.last_nz)
                        cloth_wave_fixes = cloth_wave_fixes + 1
                        v = e.last_nz
                    elseif e.zero_ticks >= 2 then
                        e.last_nz = 0.0
                    end
                end
                if pid == 0 and idx == 1 then
                    cloth_wave_last_val = v
                end
            end
        end
        return retval
    end
)

-- 7c. Auto-disable 120fps mod when Training Mode Game Speed is active (< 100%)
local function hook_training_speed_sync(type_name, method_sig, tag)
    safe_hook(
        type_name,
        method_sig,
        function(args)
            thread.get_hook_storage()["this"] = sdk.to_managed_object(args[2])
        end,
        function(retval)
            local obj = thread.get_hook_storage()["this"]
            if obj then
                sync_training_speed_from_tdata(obj:get_field("_tData"), tag)
            end
            return retval
        end
    )
end

hook_training_speed_sync("app.training.tf_OtherSetting.FuncData", "SetActiveGameSpeed(System.Boolean)", "SetActiveGameSpeed")
hook_training_speed_sync("app.training.tf_OtherSetting.FuncData", "SetGameSpeed(app.training.GameSpeed)", "SetGameSpeed")
hook_training_speed_sync("app.training.tf_OtherSetting", "ApplyGameSpeed", "ApplyGameSpeed")
hook_training_speed_sync("app.training.tf_OtherSetting", "bBattleStart", "bBattleStart")
hook_training_speed_sync("app.training.tf_OtherSetting", "UpdateGameSpeed", "UpdateGameSpeed")

safe_hook(
    "app.training.tf_OtherSetting",
    "bDispose",
    nil,
    function(retval)
        tr_speed_enabled = false
        tr_game_speed = TRAINING_SPEED_100
        set_training_speed_60_mode(false, "tf_OtherSetting.bDispose")
        return retval
    end
)

-- 8. Match / Training round reset cleanup
safe_hook("app.battle.uBattleCore", "resetBattle", function() reset_all_state("resetBattle") end, nil)
safe_hook("app.battle.uBattleCore", "endBattle(System.Boolean)", function() reset_all_state("endBattle") end, nil)
safe_hook("app.battle.uBattleCore", "startTrainingRound", function() reset_all_state("startTrainingRound") end, nil)

-- 9. Synthesize missed 60Hz rising-edge triggers directly inside bBattleFlow.updateFrame
local function has_trigger_bit(flags)
    return flags ~= nil and (math.floor(flags / 2) % 2) == 1
end

safe_hook(
    "app.battle.bBattleFlow",
    "UpdatePauseMenu",
    function(args)
        pause_check_calls = pause_check_calls + 1
        in_update_pause_menu = true
        log_once("bBattleFlow.UpdatePauseMenu")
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
        if (tick_ran_this_rf or in_update_pause_menu) and not in_our_input_call then
            local st = thread.get_hook_storage()
            st["id"] = to_s32(args[3])
            st["pidx"] = to_s32(args[4])
        end
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local id = st["id"]
        if id ~= nil then
            local pidx = st["pidx"]
            local flags = sdk.to_int64(retval) % 256
            local down = (flags % 2) == 1
            local trig = has_trigger_bit(flags)
            local key = id * 16 + pidx
            curr_tick_down[key] = down

            if fix_input_triggers and is_mod_active() and down and not trig and prev_tick_down[key] == false then
                prev_tick_down[key] = true
                flags = flags + 2
                replayed_trigger_count = replayed_trigger_count + 1
                if log_pause_debug and in_update_pause_menu then
                    log.info(string.format(
                        "[120fps] PauseMenu GetFlags(id=%d, p=%d) SYNTH flags=%d (rf=%d tick=%d pause_calls=%d)",
                        id, pidx, flags, render_frame, tick_id, pause_check_calls
                    ))
                end
                return sdk.to_ptr(flags)
            end

            if log_pause_debug and in_update_pause_menu and flags ~= 0 then
                log.info(string.format(
                    "[120fps] PauseMenu GetFlags(id=%d, p=%d) flags=%d (rf=%d tick=%d pause_calls=%d)",
                    id, pidx, flags, render_frame, tick_id, pause_check_calls
                ))
            end
        end
        return retval
    end
)

safe_hook(
    "app.InputLayer",
    "CheckTrigger(app.InputAssign.Digital.Id, System.Int32)",
    function(args)
        if (tick_ran_this_rf or in_update_pause_menu) and not in_our_input_call then
            local st = thread.get_hook_storage()
            st["layer"] = sdk.to_managed_object(args[2])
            st["id"] = to_s32(args[3])
            st["pidx"] = to_s32(args[4])
        end
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local layer = st["layer"]
        if layer then
            local id = st["id"]
            local pidx = st["pidx"]
            local trig = (sdk.to_int64(retval) % 2) == 1
            in_our_input_call = true
            local down = layer:call("CheckDown", id, pidx) and true or false
            in_our_input_call = false

            local key = id * 16 + pidx
            curr_tick_down[key] = down

            if fix_input_triggers and is_mod_active() and down and not trig and prev_tick_down[key] == false then
                prev_tick_down[key] = true
                replayed_trigger_count = replayed_trigger_count + 1
                if log_pause_debug and in_update_pause_menu then
                    log.info(string.format(
                        "[120fps] PauseMenu CheckTrigger(id=%d, p=%d) SYNTH trig=true down=true (rf=%d tick=%d pause_calls=%d)",
                        id, pidx, render_frame, tick_id, pause_check_calls
                    ))
                end
                return sdk.to_ptr(1)
            end

            if log_pause_debug and in_update_pause_menu and (trig or down) then
                log.info(string.format(
                    "[120fps] PauseMenu CheckTrigger(id=%d, p=%d) trig=%s down=%s (rf=%d tick=%d pause_calls=%d)",
                    id, pidx, tostring(trig), tostring(down),
                    render_frame, tick_id, pause_check_calls
                ))
            end
        end
        return retval
    end
)

safe_hook(
    "app.InputLayer",
    "Check(app.InputAssign.Digital.Id, app.InputDigitalFlag, System.Int32)",
    function(args)
        if (tick_ran_this_rf or in_update_pause_menu) and not in_our_input_call then
            local st = thread.get_hook_storage()
            st["layer"] = sdk.to_managed_object(args[2])
            st["id"] = to_s32(args[3])
            st["req_flags"] = to_s32(args[4])
            st["pidx"] = to_s32(args[5])
        end
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local layer = st["layer"]
        if layer and has_trigger_bit(st["req_flags"]) then
            local id = st["id"]
            local pidx = st["pidx"]
            local res = (sdk.to_int64(retval) % 2) == 1
            in_our_input_call = true
            local down = layer:call("CheckDown", id, pidx) and true or false
            in_our_input_call = false

            local key = id * 16 + pidx
            curr_tick_down[key] = down

            if fix_input_triggers and is_mod_active() and down and not res and prev_tick_down[key] == false then
                prev_tick_down[key] = true
                replayed_trigger_count = replayed_trigger_count + 1
                return sdk.to_ptr(1)
            end
        end
        return retval
    end
)

safe_hook(
    "app.BattleInputLayer",
    "GetTMState(app.InputAssign.Digital.ConfigId, System.Int32)",
    function(args)
        if (tick_ran_this_rf or in_update_pause_menu) and not in_our_input_call then
            local st = thread.get_hook_storage()
            st["cid"] = to_s32(args[3])
            st["dev_idx"] = to_s32(args[4])
        end
    end,
    function(retval)
        local st = thread.get_hook_storage()
        local cid = st["cid"]
        if cid ~= nil then
            local state = sdk.to_managed_object(retval)
            if state then
                local flags = state:get_field("DigitalFlags") or 0
                local down = (flags % 2) == 1
                local trig = has_trigger_bit(flags)
                local key = cid * 16 + st["dev_idx"]
                curr_tm_down[key] = down
                if fix_input_triggers and is_mod_active() and down and not trig and prev_tm_down[key] == false then
                    prev_tm_down[key] = true
                    state:set_field("DigitalFlags", flags + 2)
                    replayed_trigger_count = replayed_trigger_count + 1
                end
            end
        end
        return retval
    end
)

safe_hook(
    "app.training.TrainingManager",
    "OpenMenu(app.training.TrainingManager.MenuType, app.training.BaseParam)",
    function(args)
        thread.get_hook_storage()["menu_type"] = to_s32(args[3])
    end,
    function(retval)
        local mtype = thread.get_hook_storage()["menu_type"]
        local ok = (sdk.to_int64(retval) % 2) == 1
        if log_pause_debug then
            log.info(string.format("[120fps] TrainingManager.OpenMenu(type=%s) -> %s (rf=%d tick=%d)",
                tostring(mtype), tostring(ok), render_frame, tick_id))
        end
        return retval
    end
)

re.on_draw_ui(function()
    if imgui.tree_node("High-FPS Interp") then
        _, auto_unlock_fps = imgui.checkbox("Auto Unlock FPS (m_fr_settings + FixedFrameRate)", auto_unlock_fps)
        _, target_fps = imgui.slider_int("Target FPS (applies on refresh / Apply FPS)", target_fps, 60, 360)
        _, enabled = imgui.checkbox("Enabled", enabled)
        _, interp_pos = imgui.checkbox("Fighter Position", interp_pos)
        _, interp_motion = imgui.checkbox("Fighter Motion (TreeLayer.Frame)", interp_motion)
        _, interp_face = imgui.checkbox("Fighter Face (mpFace)", interp_face)
        _, interp_projectiles = imgui.checkbox("Projectiles & Shots", interp_projectiles)
        _, interp_parts = imgui.checkbox("Parts / Weapons", interp_parts)
        _, interp_camera = imgui.checkbox("Camera Position/FOV", interp_camera)
        _, interp_cam_rot = imgui.checkbox("Camera Rotation", interp_cam_rot)
        _, sync_cam_phase = imgui.checkbox("Sync Camera Phase", sync_cam_phase)
        _, freeze_aware = imgui.checkbox("Freeze-Aware (Chronos)", freeze_aware)
        _, fix_audio = imgui.checkbox("Fix Doubled Audio (skip 0-tick sound)", fix_audio)
        _, fix_afterimage = imgui.checkbox("Fix Afterimage Spacing (DR/DI)", fix_afterimage)
        _, fix_player_vfx = imgui.checkbox("Fix Player VFX Dedup", fix_player_vfx)
        _, fix_vfx_mgr = imgui.checkbox("Gate VfxActorEffectManager (experimental)", fix_vfx_mgr)
        _, fix_input_triggers = imgui.checkbox("Fix Dropped Menu/Shortcut Triggers", fix_input_triggers)
        _, auto_60_on_training_speed = imgui.checkbox("Auto-Disable on Training Game Speed (<100%)", auto_60_on_training_speed)
        _, fix_havok_fps = imgui.checkbox("Sync Havok Cloth Fps to Target FPS", fix_havok_fps)
        _, fix_cloth_wave_hold = imgui.checkbox("Fix ClothWave: Hold Offset_Rate on 0-tick", fix_cloth_wave_hold)
        _, fix_workrate_shader_smooth = imgui.checkbox("Fix ShaderTimer Smooth (WorkRateSystem dt-scaled)", fix_workrate_shader_smooth)
        _, fix_workrate_env_ui = imgui.checkbox("Fix Env/UI Shader Timers (WorkRateSystem)", fix_workrate_env_ui)
        _, log_pause_debug = imgui.checkbox("Log Pause/Menu Input Debug", log_pause_debug)
        _, log_enabled = imgui.checkbox("Periodic Log (every 60f)", log_enabled)

        if imgui.button("Apply FPS") then
            fr_settings_patched = false
            reset_all_state("apply_fps")
            patch_flow_manager_fps()
        end
        imgui.same_line()
        if imgui.button("Log next 10 frames") then
            log_burst_remaining = 10
        end
        imgui.same_line()
        if imgui.button("Reset Caches") then
            reset_all_state("manual")
        end

        local app_fixed = get_app_prop("get_FixedFrameRate")
        local app_max_fps = get_app_prop("get_MaxFps")
        local app_base_fps = get_app_prop("get_BaseFps")
        imgui.text(string.format("FPS -> target=%d applied=%d | FixedFrameRate=%s MaxFps=%s BaseFps=%s | Havok.Fps=%s",
            target_fps, applied_fps, tostring(app_fixed), tostring(app_max_fps), tostring(app_base_fps), tostring(get_havok_fps())))
        imgui.text(string.format("ClothWave -> rate=%.4f fixes=%d | ShaderTimer u=%d g=%d inj0=%d dg=%.5f dui=%.5f",
            cloth_wave_last_val, cloth_wave_fixes, wr_user_calls, wr_global_calls, wr_injected_0tick,
            wr_last_dg, wr_last_dui))
        imgui.text(string.format("TrainSpeed -> active=%s speed=%d%% | auto60=%s",
            tostring(tr_speed_enabled), (tr_game_speed + 5) * 10, tostring(training_speed_60_mode)))

        local alpha_src = used_updater and string.format("upd %.5f/%.5f", last_rem, last_sec) or string.format("fdelta %.4f", last_rem)
        imgui.text(string.format("m_fr_settings patched: %s | rf: %d | tick_id: %d | pause_calls: %d | alpha: %.3f (%s)",
            tostring(fr_settings_patched), render_frame, tick_id, pause_check_calls, alpha, alpha_src))
        imgui.text(string.format("vis_tick: %d | vis_alpha: %.3f | Skipped audio: %d | Replayed triggers: %d",
            vis_tick, vis_alpha, skipped_sound_frames, replayed_trigger_count))
        imgui.text(string.format("Chronos: stop=%s slow=%s sw=%s demo=%s wkind=%d wtimer=%d dt=%.2f p0=%.2f p1=%.2f",
            tostring(chronos_cache.stop), tostring(chronos_cache.slow), tostring(chronos_cache.slow_world),
            tostring(chronos_cache.demo_world),
            chronos_cache.wkind, chronos_cache.wtimer, chronos_cache.dt, chronos_cache.p0d, chronos_cache.p1d))
        imgui.text(string.format("Tracked -> projectiles: %d | shots: %d | parts: %d",
            count_table(projectiles), count_table(shots), count_table(parts)))

        local p1 = players[0]
        if p1 and p1.active_layer then
            imgui.text(string.format("P1 L%d Frame: %.2f -> %.2f (applied: %s)",
                p1.active_layer, p1.active_prev_f or -1.0, p1.active_curr_f or -1.0,
                p1.applied_f and string.format("%.2f", p1.applied_f) or "none"))
        end
        imgui.text("Cam Pos: " .. fmt_vec3(cam.curr_pos) .. " | Applied: " .. fmt_vec3(cam.applied_pos) .. " | motCam=" .. tostring(cam.using_mot_cam))
        imgui.text("Cam Rot: " .. fmt_quat(cam.curr_rot))
        imgui.tree_pop()
    end
end)
