obs = obslua

-- ============================================================
-- OBS-MuteScene
-- https://github.com/tiagoluv/OBS-MuteScene
--
-- Scene-based Audio Mixer Mute Script
--
-- UI workflow:
--   1. Pick a scene from the "Scene" dropdown.
--   2. Checkboxes appear below, grouped as Desktop Audio/Mic-Aux,
--      then Application Audio Capture sources, then (if enabled)
--      everything else.
--   3. Tick the sources you want MUTED whenever that scene becomes
--      active - every checkbox change saves immediately.
--   4. Repeat for other scenes.
--
-- The gear button toggles a per-scene settings view with two
-- checkboxes: "Show other/all sources" (reveals the catch-all group) and
-- "Show hidden audio sources" (reveals sources hidden from the
-- Audio Mixer). Both are saved per scene, not globally.
--
-- At runtime: switching to a scene mutes the sources saved for it.
-- Switching away unmutes any source that isn't also required by
-- the newly active scene (sources needed by both stay muted, no
-- flicker). The mute/unmute state is recomputed from scratch every
-- time (not just tracked in memory), including once when OBS
-- finishes loading - so if OBS was closed while on a muted scene
-- and reopens on a different one, leftover mutes get cleared too.
-- ============================================================

local g_settings = nil
local scene_rules = {}          -- [scene_name] = { [source_name] = true, ... }
local scene_opts = {}           -- [scene_name] = { show_all = true, show_hidden = true, ... }
local current_editor_scene = "" -- scene currently shown in the properties dialog
local current_editor_sources = {} -- source names currently rendered as checkboxes
local settings_mode_open = false  -- gear-icon toggle: source checkboxes vs. per-scene options

local function log(msg)
    obs.script_log(obs.LOG_INFO, msg)
end

-- ------------------------------------------------------------
-- Serialization: internal rule table <-> plain-text settings blob
-- (stored in the "rules_data" settings key, not shown in the UI)
-- ------------------------------------------------------------

local function parse_rules(text)
    local rules = {}
    if not text then return rules end

    for line in text:gmatch("[^\r\n]+") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" then
            local scene_part, sources_part = trimmed:match("^(.-)=(.*)$")
            if scene_part and sources_part then
                local scene_name = scene_part:match("^%s*(.-)%s*$")
                local src_set = {}
                for src in sources_part:gmatch("[^\1]+") do
                    local src_name = src:match("^%s*(.-)%s*$")
                    if src_name ~= "" then
                        src_set[src_name] = true
                    end
                end
                if scene_name ~= "" then
                    rules[scene_name] = src_set
                end
            end
        end
    end

    return rules
end

local function serialize_rules(rules)
    local lines = {}
    for scene_name, set in pairs(rules) do
        local names = {}
        for src_name in pairs(set) do
            table.insert(names, src_name)
        end
        if #names > 0 then
            table.insert(lines, scene_name .. " = " .. table.concat(names, "\1"))
        end
    end
    return table.concat(lines, "\n")
end

local function save_rules_to_settings(settings)
    if settings == nil then return end
    obs.obs_data_set_string(settings, "rules_data", serialize_rules(scene_rules))
end

-- scene_opts reuses the same "SceneName = flag1, flag2" format as
-- scene_rules, just under a different settings key, to store the
-- per-scene "show all / show hidden" view options.
local function save_scene_opts_to_settings(settings)
    if settings == nil then return end
    obs.obs_data_set_string(settings, "scene_opts_data", serialize_rules(scene_opts))
end

-- ------------------------------------------------------------
-- OBS helpers
-- ------------------------------------------------------------

local function set_source_muted(name, muted)
    local src = obs.obs_get_source_by_name(name)
    if src == nil then
        log("Scene Mute: source not found: '" .. name .. "'")
        return false
    end
    obs.obs_source_set_muted(src, muted)
    obs.obs_source_release(src)
    return true
end

local function get_current_scene_name()
    local current = obs.obs_frontend_get_current_scene()
    if current == nil then return nil end
    local name = obs.obs_source_get_name(current)
    obs.obs_source_release(current)
    return name
end

-- Names of the sources currently assigned to OBS's 4 global audio
-- channels (the "Desktop Audio" / "Mic/Aux" devices configured in
-- Settings > Audio). Checked by channel assignment rather than by
-- name, so it still works if the user renamed them.
local function get_global_channel_names()
    local names = {}
    for ch = 1, 4 do
        local src = obs.obs_get_output_source(ch)
        if src ~= nil then
            local name = obs.obs_source_get_name(src)
            if name ~= nil and name ~= "" then
                names[name] = true
            end
            obs.obs_source_release(src)
        end
    end
    return names
end

-- True if the source was marked "Hide" from the Audio Mixer panel
-- (the context-menu option on a mixer strip), which OBS stores in
-- the source's private settings, not its regular settings.
local function is_mixer_hidden(src)
    local hidden = false
    local priv = obs.obs_source_get_private_settings(src)
    if priv ~= nil then
        hidden = obs.obs_data_get_bool(priv, "mixer_hidden")
        obs.obs_data_release(priv)
    end
    return hidden
end

-- Ordered, de-duplicated list of audio-capable source names that
-- are actually placed as items inside scene_name (recurses into
-- groups). Unlike the global channels, these only "exist" for a
-- scene that actually contains them - matching how the real Audio
-- Mixer only shows a scene-local source while that scene is live.
-- NOTE: obs_scene_enum_items/obs_sceneitem_group_enum_items in this
-- obslua build do NOT invoke a Lua callback (confirmed via debug
-- logging - always 0 items with the callback form). They return a
-- plain array instead, released afterwards like obs_enum_sources,
-- so that's the form used here.
local function get_scene_item_audio_source_names(scene_name)
    local result = {}
    local seen_sources = {}
    local visited_scenes = {}  -- guards against circular scene nesting

    local scan_scene -- forward declaration (mutually recursive with collect_from_items)

    local function collect_from_items(items)
        if items == nil then return end
        for _, item in ipairs(items) do
            local src = obs.obs_sceneitem_get_source(item)
            if src ~= nil then
                local flags = obs.obs_source_get_output_flags(src)
                if bit.band(flags, obs.OBS_SOURCE_AUDIO) ~= 0 then
                    local src_name = obs.obs_source_get_name(src)
                    if src_name ~= nil and src_name ~= "" and not seen_sources[src_name] then
                        seen_sources[src_name] = true
                        table.insert(result, src_name)
                    end
                end

                if obs.obs_sceneitem_is_group(item) then
                    -- group: its items are a separate list
                    local group_items = obs.obs_sceneitem_group_enum_items(item)
                    collect_from_items(group_items)
                    if group_items ~= nil then
                        obs.sceneitem_list_release(group_items)
                    end
                elseif obs.obs_scene_from_source(src) ~= nil then
                    -- a whole other scene nested as an item (e.g. a
                    -- shared "Sources" scene reused across several
                    -- output scenes) - recurse into it too
                    local nested_name = obs.obs_source_get_name(src)
                    if nested_name ~= nil and nested_name ~= "" then
                        scan_scene(nested_name)
                    end
                end
            end
        end
    end

    scan_scene = function(name)
        if visited_scenes[name] then return end
        visited_scenes[name] = true

        local scene_source = obs.obs_get_source_by_name(name)
        if scene_source == nil then return end

        local scene = obs.obs_scene_from_source(scene_source)
        if scene == nil then
            obs.obs_source_release(scene_source)
            return
        end

        local items = obs.obs_scene_enum_items(scene)
        log("Scene Mute [debug]: scene '" .. name .. "' total items enumerated: "
            .. (items ~= nil and #items or 0))
        collect_from_items(items)
        if items ~= nil then
            obs.sceneitem_list_release(items)
        end

        obs.obs_source_release(scene_source)
    end

    scan_scene(scene_name)
    return result
end

-- Splits the sources relevant to scene_name into three ordered,
-- de-duplicated groups:
--   1. global  - the Desktop Audio / Mic-Aux channels (collection-
--      wide, since these are live for every scene, not just one)
--   2. app     - "Application Audio Capture" sources placed in
--      this scene (per-app audio)
--   3. other   - everything else placed in this scene (browser/
--      media/game sources, ...)
-- A source hidden from the Audio Mixer is left out entirely unless
-- want_hidden is true.
local function classify_audio_sources(scene_name, want_hidden)
    local global_set = get_global_channel_names()
    local global_list, app_list, other_list = {}, {}, {}
    local seen = {}

    for name in pairs(global_set) do
        local src = obs.obs_get_source_by_name(name)
        if src ~= nil then
            if want_hidden or not is_mixer_hidden(src) then
                seen[name] = true
                table.insert(global_list, name)
            end
            obs.obs_source_release(src)
        end
    end

    local scene_item_names = get_scene_item_audio_source_names(scene_name)
    for _, name in ipairs(scene_item_names) do
        if not seen[name] then
            local src = obs.obs_get_source_by_name(name)
            if src ~= nil then
                if want_hidden or not is_mixer_hidden(src) then
                    seen[name] = true
                    local id = obs.obs_source_get_id(src) or ""
                    if id:find("process_output_capture", 1, true) then
                        table.insert(app_list, name)
                    else
                        table.insert(other_list, name)
                    end
                end
                obs.obs_source_release(src)
            end
        end
    end

    local function ci_sort(t)
        table.sort(t, function(a, b) return a:lower() < b:lower() end)
    end
    ci_sort(global_list)
    ci_sort(app_list)
    ci_sort(other_list)

    return global_list, app_list, other_list
end

-- Every source name referenced by ANY scene's rule, across the
-- whole config (not just the active scene).
local function get_all_managed_source_names()
    local all_managed = {}
    for _, set in pairs(scene_rules) do
        for name in pairs(set) do
            all_managed[name] = true
        end
    end
    return all_managed
end

-- Stateless reconciliation: for every source mentioned in ANY
-- rule, mute it if the given scene's rule requires it, otherwise
-- unmute it. Recomputing from scratch (instead of tracking what we
-- muted earlier in this session) means it also fixes sources left
-- muted from a previous OBS run/scene, e.g. when OBS is closed on
-- a muted scene and reopens on a different one.
local function apply_rules_for_scene(scene_name)
    local new_set = scene_rules[scene_name] or {}
    local all_managed = get_all_managed_source_names()

    for src_name in pairs(all_managed) do
        set_source_muted(src_name, new_set[src_name] == true)
    end
end

local function on_frontend_event(event)
    if event == obs.OBS_FRONTEND_EVENT_SCENE_CHANGED
        or event == obs.OBS_FRONTEND_EVENT_FINISHED_LOADING
        or event == obs.OBS_FRONTEND_EVENT_SCENE_COLLECTION_CHANGED then
        local scene_name = get_current_scene_name()
        if scene_name ~= nil then
            apply_rules_for_scene(scene_name)
        end
    end
end

-- ------------------------------------------------------------
-- Properties dialog
-- ------------------------------------------------------------

-- Reads the current checkbox states for current_editor_scene out
-- of `settings` and saves them as that scene's rule immediately -
-- called on every checkbox toggle, so there's nothing to manually
-- save.
local function autosave_current_scene(settings)
    if current_editor_scene == "" or settings == nil then return end

    local rule = {}
    for _, name in ipairs(current_editor_sources) do
        if obs.obs_data_get_bool(settings, "src__" .. name) then
            rule[name] = true
        end
    end

    local has_any = false
    for _ in pairs(rule) do has_any = true break end

    if has_any then
        scene_rules[current_editor_scene] = rule
    else
        scene_rules[current_editor_scene] = nil
    end
    save_rules_to_settings(settings)

    local current_program = get_current_scene_name()
    if current_program == current_editor_scene then
        apply_rules_for_scene(current_program)
    end
end

-- If the checkbox that just changed was unticked, force an
-- immediate unmute of that one source if it's currently muted -
-- regardless of whether the scene being edited is the live one.
-- (Ticking a box doesn't force an immediate mute here: muting stays
-- deferred to when that scene actually becomes active, same as
-- before - only the "I just unticked this" case is instant.)
local function checkbox_changed(props, property, settings)
    local prop_name = obs.obs_property_name(property)
    if prop_name:sub(1, 5) == "src__" then
        local is_checked = obs.obs_data_get_bool(settings, prop_name)
        if not is_checked then
            local src_name = prop_name:sub(6)
            local src = obs.obs_get_source_by_name(src_name)
            if src ~= nil then
                if obs.obs_source_muted(src) then
                    obs.obs_source_set_muted(src, false)
                end
                obs.obs_source_release(src)
            end
        end
    end

    autosave_current_scene(settings)
    return false
end

-- Reads the two per-scene view-option checkboxes out of `settings`
-- and saves them for current_editor_scene immediately.
local function autosave_current_opts(settings)
    if current_editor_scene == "" or settings == nil then return end

    local opts = {}
    if obs.obs_data_get_bool(settings, "opt_show_all") then opts.show_all = true end
    if obs.obs_data_get_bool(settings, "opt_show_hidden") then opts.show_hidden = true end

    local has_any = false
    for _ in pairs(opts) do has_any = true break end

    if has_any then
        scene_opts[current_editor_scene] = opts
    else
        scene_opts[current_editor_scene] = nil
    end
    save_scene_opts_to_settings(settings)
end

local function option_changed(props, property, settings)
    autosave_current_opts(settings)
    return false
end

local SEPARATOR_PROPS = { "sep_settings", "sep_global_audio", "sep_app_audio", "sep_other_audio", "no_sources_info" }
local OPTION_PROPS = { "opt_show_all", "opt_show_hidden" }

local function add_info_label(props, prop_name, label)
    local p = obs.obs_properties_add_text(props, prop_name, "", obs.OBS_TEXT_INFO)
    obs.obs_property_set_long_description(p, label)
end

local function add_checkbox_group(props, settings, rule, names)
    for _, name in ipairs(names) do
        local prop = obs.obs_properties_add_bool(props, "src__" .. name, "Mute: " .. name)
        obs.obs_property_set_modified_callback(prop, checkbox_changed)
        table.insert(current_editor_sources, name)
        if settings ~= nil then
            obs.obs_data_set_bool(settings, "src__" .. name, rule[name] == true)
        end
    end
end

-- Removes everything dynamic (checkboxes, separators, option
-- checkboxes) currently shown for the properties dialog.
local function clear_dynamic_props(props)
    for _, old_name in ipairs(current_editor_sources) do
        obs.obs_properties_remove_by_name(props, "src__" .. old_name)
    end
    for _, sep_name in ipairs(SEPARATOR_PROPS) do
        obs.obs_properties_remove_by_name(props, sep_name)
    end
    for _, opt_name in ipairs(OPTION_PROPS) do
        obs.obs_properties_remove_by_name(props, opt_name)
    end
    current_editor_sources = {}
end

-- Rebuilds the dynamic part of the properties dialog for scene_name.
--
-- Normal mode: checkboxes grouped as global mixer channels (Desktop
-- Audio / Mic-Aux), a subtle separator, application audio capture
-- sources, another separator, then everything else - pre-checked
-- according to the saved mute rule for that scene. The "other"
-- group only appears when that scene's "Show all sources" option is
-- on, and a source hidden from the Audio Mixer is left out unless
-- "Show hidden audio sources" is on for that scene.
--
-- Settings mode (gear icon toggled on): the checkboxes are replaced
-- by those two per-scene view options instead.
local function build_source_props(props, scene_name, settings)
    clear_dynamic_props(props)

    if settings_mode_open then
        local opts = scene_opts[scene_name] or {}
        add_info_label(props, "sep_settings", "——— Scene Settings ———")
        local p1 = obs.obs_properties_add_bool(props, "opt_show_all", "Show other/all sources")
        obs.obs_property_set_modified_callback(p1, option_changed)
        local p2 = obs.obs_properties_add_bool(props, "opt_show_hidden", "Show hidden audio sources")
        obs.obs_property_set_modified_callback(p2, option_changed)
        if settings ~= nil then
            obs.obs_data_set_bool(settings, "opt_show_all", opts.show_all == true)
            obs.obs_data_set_bool(settings, "opt_show_hidden", opts.show_hidden == true)
        end
        return
    end

    local opts = scene_opts[scene_name] or {}
    local show_all = opts.show_all == true
    local show_hidden = opts.show_hidden == true

    local global_list, app_list, other_list = classify_audio_sources(scene_name, show_hidden)
    if not show_all then other_list = {} end

    local rule = scene_rules[scene_name] or {}

    if #global_list == 0 and #app_list == 0 and #other_list == 0 then
        add_info_label(props, "no_sources_info", "No audio-capable sources found.")
        return
    end

    if #global_list > 0 then
        add_info_label(props, "sep_global_audio", "——— Desktop Audio | Mic/Aux ———")
    end
    add_checkbox_group(props, settings, rule, global_list)

    if #app_list > 0 then
        add_info_label(props, "sep_app_audio", "——— Application Audio Capture (BETA) ———")
    end
    add_checkbox_group(props, settings, rule, app_list)

    if #other_list > 0 then
        add_info_label(props, "sep_other_audio", "——— Other Sources ———")
    end
    add_checkbox_group(props, settings, rule, other_list)
end

local function scene_selected(props, property, settings)
    local scene_name = obs.obs_data_get_string(settings, "scene")
    current_editor_scene = scene_name
    build_source_props(props, scene_name, settings)
    return true
end

-- QPushButton sizes itself to its text and centers that text, so
-- padding both sides equally makes the button visually wider while
-- keeping the gear + "Settings" label centered inside it. This is a
-- hack (no real width control is exposed to scripts) and won't
-- pixel-match the Scene dropdown exactly - tweak PAD_SPACES if it
-- looks too narrow/wide for your theme/resolution.
local PAD_SPACES = string.rep(" ", 71)
local function gear_button_label()
    return PAD_SPACES .. "\xe2\x9a\x99 Settings" .. PAD_SPACES -- gear icon (U+2699) + label
end

local function gear_clicked(props, property)
    settings_mode_open = not settings_mode_open
    obs.obs_property_set_description(property, gear_button_label())
    build_source_props(props, current_editor_scene, g_settings)
    return true
end

function script_description()
    return [[Mutes chosen Audio Mixer sources whenever you switch to a configured scene, and unmutes them when you switch away to a scene that doesn't need them muted.]]
end

function script_properties()
    local props = obs.obs_properties_create()

    obs.obs_properties_add_button(props, "gear_btn", gear_button_label(), gear_clicked)

    local scene_list = obs.obs_properties_add_list(props, "scene", "Scene",
        obs.OBS_COMBO_TYPE_LIST, obs.OBS_COMBO_FORMAT_STRING)

    local scenes = obs.obs_frontend_get_scenes()
    local first_scene_name = nil
    for _, s in ipairs(scenes) do
        local name = obs.obs_source_get_name(s)
        obs.obs_property_list_add_string(scene_list, name, name)
        if first_scene_name == nil then first_scene_name = name end
    end
    obs.source_list_release(scenes)

    obs.obs_property_set_modified_callback(scene_list, scene_selected)

    local initial_scene = ""
    if g_settings ~= nil then
        initial_scene = obs.obs_data_get_string(g_settings, "scene")
    end
    if initial_scene == "" then
        initial_scene = first_scene_name or ""
    end

    if initial_scene ~= "" and g_settings ~= nil then
        obs.obs_data_set_string(g_settings, "scene", initial_scene)
        current_editor_scene = initial_scene
        build_source_props(props, initial_scene, g_settings)
    end

    return props
end

function script_defaults(settings)
    obs.obs_data_set_default_string(settings, "scene", "")
    obs.obs_data_set_default_string(settings, "rules_data", "")
    obs.obs_data_set_default_string(settings, "scene_opts_data", "")
end

function script_update(settings)
    g_settings = settings
    scene_rules = parse_rules(obs.obs_data_get_string(settings, "rules_data"))
    scene_opts = parse_rules(obs.obs_data_get_string(settings, "scene_opts_data"))

    local current = get_current_scene_name()
    if current ~= nil then
        apply_rules_for_scene(current)
    end
end

function script_load(settings)
    g_settings = settings
    obs.obs_frontend_add_event_callback(on_frontend_event)
end

function script_unload()
    for src_name in pairs(get_all_managed_source_names()) do
        set_source_muted(src_name, false)
    end
end
