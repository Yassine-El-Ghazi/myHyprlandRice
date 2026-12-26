local source = debug.getinfo(1, "S").source:sub(2)
if source:sub(1, 1) ~= "/" then
    source = assert(os.getenv("PWD"), "PWD is unavailable") .. "/" .. source
end
local repo_root = assert(source:match("^(.*)/tests/test%-keybindings%.lua$"))
local expected_counts = { default = 111, fr = 106 }
local required = {
    default = {
        "SUPER + SHIFT + T", "SUPER + SHIFT + A", "SUPER + ALT + G",
        "CTRL + Tab", "SUPER + CTRL + 0", "XF86AudioRaiseVolume",
        "XF86KbdBrightnessUp", "XF86KbdBrightnessDown",
    },
    fr = {
        "SUPER + SHIFT + T", "SUPER + SHIFT + A", "SUPER + ALT + G",
        "CTRL + Tab", "SUPER + CTRL + agrave", "XF86AudioRaiseVolume",
        "XF86KbdBrightnessUp", "XF86KbdBrightnessDown",
    },
}
local approved_external = {
    brightnessctl = true, hyprctl = true, hyprlock = true, hyprshot = true,
    pactl = true, playerctl = true, wpctl = true,
}

local doctor_file = assert(io.open(repo_root .. "/scripts/doctor.sh", "r"))
local doctor_source = doctor_file:read("*a")
doctor_file:close()

local function namespace(prefix)
    return setmetatable({}, {
        __index = function(table_value, name)
            local factory = function(...)
                return { kind = prefix .. name, args = { ... } }
            end
            rawset(table_value, name, factory)
            return factory
        end,
    })
end

local runtime_actions = {
    toggle_all_float = function() return { ok = true } end,
}

local function shell_quote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function load_variant(name)
    local bindings = {}
    local submap = ""
    local dsp = namespace("hl.dsp.")
    dsp.window = namespace("hl.dsp.window.")
    dsp.group = namespace("hl.dsp.group.")
    dsp.cursor = namespace("hl.dsp.cursor.")
    dsp.workspace = namespace("hl.dsp.workspace.")
    local mock_hl = {
        dsp = dsp,
        define_submap = function(map, callback)
            local previous = submap
            submap = map
            callback()
            submap = previous
        end,
        bind = function(key, action, flags)
            assert(type(key) == "string" and action ~= nil)
            bindings[#bindings + 1] = {
                key = key,
                submap = submap,
                action = action,
                flags = flags or {},
            }
        end,
    }
    local environment = setmetatable({
        hl = mock_hl,
        require = function(module)
            assert(module == "conf.runtime_actions")
            return runtime_actions
        end,
    }, { __index = _G })
    local path = repo_root .. "/dotfiles/.config/hypr/conf/keybindings/" .. name .. ".lua"
    assert(loadfile(path, "t", environment))()
    return bindings
end

local function trigger(key, flags, submap)
    local parts = {}
    for part in key:upper():gmatch("[^%s+]+") do
        parts[#parts + 1] = part
    end
    local symbol = table.remove(parts)
    table.sort(parts)
    parts[#parts + 1] = symbol

    -- Repeating and locked binds still fire on an ordinary press.
    local event = flags.drag and "drag" or flags.click and "click" or
        flags.long_press and "long_press" or flags.release and "release" or "press"
    return table.concat({ submap, event, table.concat(parts, "+") }, ":")
end

local function check_combinations(name, bindings)
    local groups = {}
    local alt_tab = trigger("ALT + Tab", {}, "")
    for _, binding in ipairs(bindings) do
        local id = trigger(binding.key, binding.flags, binding.submap)
        local group = groups[id] or {}
        group[#group + 1] = binding
        groups[id] = group
        assert(#group == 1 or (id == alt_tab and #group == 2),
            name .. " duplicate binding: " .. binding.key)
    end

    local pair = groups[alt_tab] or {}
    assert(#pair == 2 and pair[1].flags.repeating and pair[2].flags.repeating and
        pair[1].action.kind == "hl.dsp.window.cycle_next" and
        pair[1].action.args[1].next == true and
        pair[2].action.kind == "hl.dsp.window.bring_to_top",
        name .. " Alt+Tab must cycle then raise the active window")

    for key, command in pairs({
        ["SUPER + SHIFT + S"] = "~/.config/myhypr/scripts/sidepad.sh --select",
        ["SUPER + PRINT"] = "~/.config/hypr/scripts/screenshot.sh",
    }) do
        local group = groups[trigger(key, {}, "")]
        assert(group and group[1].action.kind == "hl.dsp.exec_cmd" and
            group[1].action.args[1] == command, name .. " wrong command for " .. key)
    end
end

for _, name in ipairs({ "default", "fr" }) do
    local legacy = io.open(
        repo_root .. "/dotfiles/.config/hypr/conf/keybindings/" .. name .. ".conf",
        "r"
    )
    assert(legacy == nil, name .. " still has a legacy Hyprlang shortcut source")
end

for _, name in ipairs({ "default", "fr" }) do
    local bindings = load_variant(name)
    check_combinations(name, bindings)
    assert(#bindings == expected_counts[name], name .. " binding count changed")
    local keys = {}
    local direct_all_float = false
    for _, binding in ipairs(bindings) do
        keys[binding.key] = true
        assert(
            type(binding.flags.description) == "string" and
                binding.flags.description:match("%S"),
            name .. " binding has no description: " .. binding.key
        )
        if binding.key == "SUPER + SHIFT + T" then
            direct_all_float = binding.action == runtime_actions.toggle_all_float
        end
        if type(binding.action) == "table" and binding.action.kind == "hl.dsp.exec_cmd" then
            local command = assert(binding.action.args[1])
            local executable = assert(command:match("^([^%s]+)"))
            if executable:sub(1, 10) == "~/.config/" then
                local managed = repo_root .. "/dotfiles" .. executable:sub(2)
                local file = assert(io.open(managed, "r"), "missing managed command: " .. managed)
                file:close()
                assert(os.execute("test -x " .. shell_quote(managed)), "managed command is not executable: " .. managed)
            else
                assert(approved_external[executable], "unapproved external command: " .. executable)
                assert(doctor_source:find(executable, 1, true), "doctor does not check: " .. executable)
            end
        end
    end
    for _, key in ipairs(required[name]) do
        assert(keys[key], name .. " lost required key " .. key)
    end
    assert(direct_all_float, name .. " all-float bind still spawns a shell helper")
end

print("Lua-only keybinding variants are described and resolve every command.")
