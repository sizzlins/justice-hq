--@ module=true

--[====[
gui/glyph-toggle
================

Tags: fort | interface

Pick a classic glyph font set, apply it, or restore the original font.
Switching a font requires a restart of Dwarf Fortress.

Usage
-----

    gui/glyph-toggle
]====]

local gui = require('gui')
local widgets = require('gui.widgets')
local dialogs = require('gui.dialogs')
local overlay = require('plugins.overlay')

local FS = dfhack.filesystem
local CONFIG = dfhack.getConfigPath():gsub('/+$', '')
local INSTALL = FS.getInstallDir():gsub('/+$', '')
local BASE = FS.getBaseDir():gsub('/+$', '')

local function read_file(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local data = f:read('*a')
    f:close()
    return data
end

local function parse_kv(path)
    local out = {}
    local txt = read_file(path)
    if not txt then return out end
    txt = txt:gsub('^\239\187\191', '')
    for line in txt:gmatch('[^\r\n]+') do
        local k, v = line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
        if k then out[k:lower()] = v end
    end
    return out
end

local function parse_init(path, out)
    local txt = read_file(path)
    if not txt then return end
    for line in txt:gmatch('[^\r\n]+') do
        local k, v = line:match('^%[([%u_]+):([^%]]+)%]')
        if k then out[k] = v end
    end
end

local function get_classic()
    local s = {}
    parse_init(INSTALL .. '/data/init/init_default.txt', s)
    parse_init(BASE .. '/prefs/init.txt', s)
    return s.USE_CLASSIC_ASCII or 'NO'
end

local function get_active()
    local txt = read_file(CONFIG .. '/glyph-toggle/state.txt')
    return txt and txt:match('set=([^\r\n]+)') or 'vanilla'
end

local function image_cells(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local d = f:read(24)
    f:close()
    if not d or #d < 24 then return nil end
    if d:sub(1, 8) == '\137PNG\r\n\26\n' then
        local w, h = string.unpack('>I4I4', d, 17)
        if w % 16 == 0 and h % 16 == 0 then
            return string.format('%dx%d', w / 16, h / 16)
        end
    end
    return nil
end

local function first_image(dir)
    local names = FS.listdir(dir) or {}
    table.sort(names)
    for _, name in ipairs(names) do
        local lower = name:lower()
        if lower:match('%.png$') or lower:match('%.bmp$') then return name end
    end
    return nil
end

local function set_dirs()
    local dirs, seen = {}, {}
    local function add(dir)
        if dir and not seen[dir] then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end

    add(CONFIG .. '/glyph-sets')

    local src = debug.getinfo(1, 'S').source
    if src:sub(1, 1) == '@' then
        local script = src:sub(2):gsub('\\', '/')
        local dir = script:match('^(.*)/[^/]+$')
        if dir then
            add(dir .. '/../../glyph-sets')
            add(dir .. '/../glyph-sets')
            add(dir .. '/glyph-sets')
        end
    end

    add(INSTALL .. '/data/glyph-sets')
    return dirs
end

local function get_sets()
    local sets, seen = {}, {}
    for _, dir in ipairs(set_dirs()) do
        if FS.isdir(dir) then
            for _, name in ipairs(FS.listdir(dir) or {}) do
                if name:lower() ~= 'vanilla' and FS.isdir(dir .. '/' .. name) then
                    local path = dir .. '/' .. name
                    local meta = parse_kv(path .. '/set.txt')
                    local font = meta.font or first_image(path)
                    if font and FS.exists(path .. '/' .. font) then
                        local key = name:lower()
                        if not seen[key] then
                            seen[key] = true
                            sets[#sets + 1] = {
                                name = meta.name or name,
                                font = font,
                                cells = meta.cells or image_cells(path .. '/' .. font),
                            }
                        end
                    end
                end
            end
        end
    end
    table.sort(sets, function(a, b)
        return a.name:lower() < b.name:lower()
    end)
    return sets
end

local function cell_width(cells)
    local w, h = (cells or ''):match('^(%d+)x(%d+)$')
    return math.max(tonumber(w) or 8, tonumber(h) or 8)
end

local function window_warning(cells)
    if cell_width(cells) < 20 then return nil end
    local w = df.global.gps.screen_pixel_x or 0
    local h = df.global.gps.screen_pixel_y or 0
    if w >= 1920 and h >= 1080 then return nil end
    return string.format(
        'This set uses %s cells. At %dx%d the interface will be very large, and the Settings button may become unreachable. Use 1920x1080 or fullscreen.',
        cells or '?', w, h)
end

local function apply_set(set)
    local ok, err = pcall(dfhack.run_script, 'toggle-glyphs', set.name)
    if not ok then
        dialogs.showMessage('Apply failed', tostring(err))
        return
    end

    local msg = 'Applied ' .. set.name .. '. Restart Dwarf Fortress to see it.'
    local warning = window_warning(set.cells)
    if warning then msg = msg .. '\n\n' .. warning end
    msg = msg .. '\n\nIf the interface becomes unusable, close DF and run restore-font.bat in the mod folder.'
    dialogs.showMessage('Restart required', msg)
end

local function restore_vanilla()
    local ok, err = pcall(dfhack.run_script, 'toggle-glyphs', 'vanilla')
    if not ok then
        dialogs.showMessage('Restore failed', tostring(err))
        return
    end
    dialogs.showMessage('Restored', 'The original font has been restored. Restart Dwarf Fortress to see it.')
end

local function show_picker()
    local sets = get_sets()
    local active = get_active()
    local classic = get_classic()

    local choices = { 'Restore vanilla (original font)' }
    for _, set in ipairs(sets) do
        local mark = active:lower() == set.name:lower() and '*' or ' '
        choices[#choices + 1] = string.format('%s %-18s %-7s', mark, set.name, set.cells or '?')
    end

    local text = string.format(
        'Active: %s   Classic ASCII: %s   Sets: %d\nSelect a set. Restart DF after applying.',
        active, classic, #sets)
    if classic ~= 'YES' then
        text = text .. '\nClassic ASCII is off: the map uses sprites. The font changes interface text and glyphs, not map tiles.'
    end

    dialogs.showListPrompt('Classic Glyph Toggle', text, nil, choices,
        function(idx)
            if idx == 1 then
                restore_vanilla()
                return
            end

            local set = sets[idx - 1]
            if not set then return end

            local warning = window_warning(set.cells)
            if warning then
                dialogs.showYesNoPrompt('Large tileset', warning .. '\n\nApply anyway?', nil,
                    function() apply_set(set) end, nil)
            else
                apply_set(set)
            end
        end)
end

--
-- Overlay button
--
GlyphToggleOverlay = defclass(GlyphToggleOverlay, overlay.OverlayWidget)
GlyphToggleOverlay.ATTRS = {
    desc = 'Opens the classic glyph set picker.',
    default_pos = {x = 1, y = 1},
    default_enabled = true,
    viewscreens = 'dwarfmode/Default',
    frame = {w = 9, h = 1},
}

function GlyphToggleOverlay:init()
    self:addviews{
        widgets.HotkeyLabel{
            frame = {t = 0, l = 0},
            key = 'CUSTOM_G',
            label = 'GLYPH',
            on_activate = show_picker,
            on_click = show_picker,
            text_pen = COLOR_LIGHTGREEN,
        },
    }
end

function GlyphToggleOverlay:onInput(keys)
    if GlyphToggleOverlay.super.onInput(self, keys) then return true end
    if keys._MOUSE_L or keys._MOUSE_R then
        if self:getMouseFramePos() then return true end
    end
    return false
end

OVERLAY_WIDGETS = {
    button = GlyphToggleOverlay,
}

if dfhack_flags and dfhack_flags.module then
    return
end

show_picker()
