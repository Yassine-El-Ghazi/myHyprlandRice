#!/usr/bin/env bash
set -Eeuo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
HYPR_CONFIG="$REPO_ROOT/dotfiles/.config/hypr"
TEST_HOME=$(mktemp -d "${TMPDIR:-/tmp}/myhypr-autostart.XXXXXXXX")
trap 'rm -rf -- "$TEST_HOME"' EXIT
mkdir -p "$TEST_HOME/.cache" "$TEST_HOME/.config/myhypr/settings" "$TEST_HOME/.config/hypr"
printf 'legacy\n' > "$TEST_HOME/.cache/gamemode"
touch "$TEST_HOME/.config/hypr/local.lua"

HOME="$TEST_HOME" lua - "$HYPR_CONFIG" <<'LUA'
local config = arg[1]
local settings = os.getenv("HOME") .. "/.config/myhypr/settings/"
local login = "~/.config/myhypr/scripts/start-session-services.sh --login"
local callbacks, commands, profile, applied, local_loaded

-- Exercise the actual entrypoint and selector without running desktop commands.
function require(module)
    if module == "conf.autostart" or module == "conf.cursor" or
       module == "conf.keybinding" or module == "conf.gamemode_state" then
        return dofile(config .. "/" .. module:gsub("%.", "/") .. ".lua")
    elseif module:match("^conf%.keybindings%.") then
        profile = module:match("([^.]+)$")
    elseif module == "local" then
        local_loaded = true
    end
end

hl = {
    on = function(event, callback)
        if event == "hyprland.start" then table.insert(callbacks, callback) end
    end,
    exec_cmd = function(command) table.insert(commands, command) end,
    config = function(value)
        assert(local_loaded and value.animations.enabled == false)
        applied = applied + 1
    end,
}

local function check_startup(lines, expected)
    local count = 0
    for _, command in ipairs(lines) do
        if command == expected then count = count + 1
        else
            for _, name in ipairs({"waybar", "nwg-dock", "wallpaper", "cleanup.sh",
                                   "start-session-services", "myhypr-session.target"}) do
                assert(not command:find(name, 1, true), "unexpected startup command: " .. command)
            end
        end
    end
    assert(count == 1, "expected one session login")
end

for _, enabled in ipairs({false, true, false}) do
    local marker = settings .. "gamemode-enabled"
    if enabled then assert(io.open(marker, "w")):close() else os.remove(marker) end
    for _, selected in ipairs({"default", "fr"}) do
        assert(io.open(settings .. "keybinding-profile", "w")):write(selected):close()
        for _, startup in ipairs({true, false}) do
            callbacks, commands, profile, applied, local_loaded = {}, {}, nil, 0, false
            dofile(config .. "/hyprland.lua")
            assert(profile == selected and applied == (enabled and 1 or 0))
            assert(#commands == 0, "a reload ran startup commands")
            if startup then
                for _, callback in ipairs(callbacks) do callback() end
                check_startup(commands, "/usr/bin/bash " .. login)
            end
        end
    end
end

local legacy = {}
for line in io.lines(config .. "/conf/autostart.conf") do
    if line:match("^exec%-once") then table.insert(legacy, line) end
end
check_startup(legacy, "exec-once = " .. login)
LUA
[[ $(<"$TEST_HOME/.cache/gamemode") == legacy ]]
printf 'Login uses one session helper and persisted game mode survives profile reloads.\n'
