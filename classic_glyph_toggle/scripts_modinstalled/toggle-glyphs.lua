-- Toggle classic glyph font sets for Dwarf Fortress.
-- Usage:
--   toggle-glyphs <set>       Apply a set by folder name (case-insensitive)
--   toggle-glyphs vanilla     Restore the original font(s)
--   toggle-glyphs status      Show the active set, available sets, and targets
--   toggle-glyphs list        List available set names
--
-- Sets live in:
--   <Dwarf Fortress>/dfhack-config/glyph-sets/<Name>/
--   or <mod>/glyph-sets/<Name>/ (when installed in a mod)
-- Each set folder needs an image (PNG/BMP) and optionally set.txt:
--   name=Vettlingr
--   font=Jecobus_10x16.png
--   cells=10x16
--   source=https://github.com/DFgraphics/Vettlingr
--
-- The font is loaded by DF at startup, so a restart is required after
-- applying or restoring a set.

local FS = dfhack.filesystem
local INSTALL = FS.getInstallDir():gsub('/+$', '')
local BASE = FS.getBaseDir():gsub('/+$', '')
local CONFIG = dfhack.getConfigPath():gsub('/+$', '')
local ART = INSTALL .. '/data/art'
local BACKUP_DIR = CONFIG .. '/glyph-toggle/original'
local STATE_FILE = CONFIG .. '/glyph-toggle/state.txt'

local FONT_KEYS = { 'FONT', 'FULLFONT', 'BASIC_FONT' }
local DEFAULT_FONTS = {
    FONT = 'curses_640x300.png',
    FULLFONT = 'curses_640x300.png',
    BASIC_FONT = 'curses_640x300.png',
}

local function basename(p)
    return (p:gsub('\\', '/'):match('([^/]+)$')) or p
end

local function script_root()
    local source = debug.getinfo(1, 'S').source
    if source:sub(1, 1) ~= '@' then return nil end
    local dir = source:sub(2):gsub('\\', '/'):match('^(.*)/[^/]+$')
    if not dir then return nil end
    local root = dir:gsub('/scripts_modinstalled.*$', '')
    if root ~= dir then return root end
    return nil
end

local function write_restore_batch()
    local root = script_root()
    local path = root and (root .. '/restore-font.bat')
        or (CONFIG .. '/glyph-toggle/restore-font.bat')
    local backup = BACKUP_DIR:gsub('/', '\\')
    local art = ART:gsub('/', '\\')
    local text = table.concat({
        '@echo off',
        'if not exist "' .. backup .. '" (',
        '    echo Backup folder not found:',
        '    echo   ' .. backup,
        '    pause',
        '    exit /b 1',
        ')',
        'xcopy /Y "' .. backup .. '\\*" "' .. art .. '\\"',
        'echo.',
        'echo Restored the original font files.',
        'echo Restart Dwarf Fortress to apply.',
        'pause',
        '',
    }, '\r\n')
    local f = io.open(path, 'wb')
    if f then
        f:write(text)
        f:close()
    end
end

local function read_file(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local data = f:read('*a')
    f:close()
    return data
end

local function write_file(path, data)
    local dir = path:match('^(.*)[/\\][^/\\]+$')
    if dir and not FS.exists(dir) then
        FS.mkdir_recursive(dir)
    end
    local f = io.open(path, 'wb')
    if not f then return false end
    local ok = f:write(data)
    f:close()
    return ok and true or false
end

local function copy_file(src, dst)
    local data = read_file(src)
    if not data then return false, 'cannot read ' .. src end
    local ok = write_file(dst, data)
    if not ok then return false, 'cannot write ' .. dst end
    return true
end

local function norm(s)
    return (s or ''):lower():gsub('[%s%-_%.]', '')
end

local function parse_init(path, out)
    local txt = read_file(path)
    if not txt then return end
    txt = txt:gsub('^\239\187\191', '')
    for line in txt:gmatch('[^\r\n]+') do
        local key, val = line:match('^%[([%u_]+):([^%]]+)%]')
        if key then
            out[key] = val
        end
    end
end

local function read_font_settings()
    local settings = {}
    parse_init(INSTALL .. '/data/init/init_default.txt', settings)
    parse_init(BASE .. '/prefs/init.txt', settings)
    for _, key in ipairs(FONT_KEYS) do
        settings[key] = settings[key] or DEFAULT_FONTS[key]
    end
    return settings
end

local function read_classic_mode()
    local settings = {}
    parse_init(INSTALL .. '/data/init/init_default.txt', settings)
    parse_init(BASE .. '/prefs/init.txt', settings)
    return settings.USE_CLASSIC_ASCII or 'NO'
end

local function font_targets()
    local settings = read_font_settings()
    local seen, targets = {}, {}
    for _, key in ipairs(FONT_KEYS) do
        local file = settings[key]:gsub('\\', '/')
        if file ~= '' and not seen[file] then
            seen[file] = true
            targets[#targets + 1] = {
                key = key,
                file = file,
                path = ART .. '/' .. file,
            }
        end
    end
    return targets
end

local function image_size(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local data = f:read(32)
    f:close()
    if not data then return nil end
    if #data >= 24 and data:sub(1, 8) == '\137PNG\r\n\26\n' then
        local w, h = string.unpack('>I4I4', data, 17)
        return w, h
    end
    if #data >= 26 and data:sub(1, 2) == 'BM' then
        local w, h = string.unpack('<i4i4', data, 19)
        return w, math.abs(h)
    end
    return nil
end

local function cell_label(w, h)
    if not w or not h then return 'unknown' end
    local cw, ch = w / 16, h / 16
    if w % 16 == 0 and h % 16 == 0 then
        return string.format('%dx%d px, cells %gx%g', w, h, cw, ch)
    end
    return string.format('%dx%d px, NOT a 16x16 grid', w, h)
end

local function read_manifest(dir)
    local meta = {}
    local txt = read_file(dir .. '/set.txt')
    if not txt then return meta end
    txt = txt:gsub('^\239\187\191', '')
    for line in txt:gmatch('[^\r\n]+') do
        local key, val = line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
        if key then meta[key:lower()] = val end
    end
    return meta
end

local function first_image(dir)
    local names = FS.listdir(dir) or {}
    table.sort(names)
    for _, name in ipairs(names) do
        local lower = name:lower()
        if lower:match('%.png$') or lower:match('%.bmp$') then
            return name
        end
    end
    return nil
end

local function set_search_dirs()
    local dirs, seen = {}, {}
    local function add(dir)
        if dir and not seen[dir] then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end
    add(CONFIG .. '/glyph-sets')
    local source = debug.getinfo(1, 'S').source
    if source:sub(1, 1) == '@' then
        local script = source:sub(2):gsub('\\', '/')
        local dir = script:match('^(.*)/[^/]+$')
        if dir then
            add(dir .. '/glyph-sets')
            add(dir .. '/../glyph-sets')
            add(dir .. '/../../glyph-sets')
        end
    end
    add(INSTALL .. '/data/glyph-sets')
    return dirs
end

local function scan_sets()
    local sets, by_norm = {}, {}
    for _, dir in ipairs(set_search_dirs()) do
        if FS.isdir(dir) then
            for _, name in ipairs(FS.listdir(dir) or {}) do
                if name:lower() ~= 'vanilla' then
                    local path = dir .. '/' .. name
                    if FS.isdir(path) then
                        local meta = read_manifest(path)
                        local font = meta.font or first_image(path)
                        if font and FS.exists(path .. '/' .. font) then
                            local key = norm(name)
                            if not by_norm[key] then
                                local set = {
                                    name = name,
                                    dir = path,
                                    font = font,
                                    font_path = path .. '/' .. font,
                                    cells = meta.cells,
                                    source = meta.source,
                                    license = meta.license,
                                }
                                sets[#sets + 1] = set
                                by_norm[key] = set
                            end
                        end
                    end
                end
            end
        end
    end
    table.sort(sets, function(a, b)
        return a.name:lower() < b.name:lower()
    end)
    return sets, by_norm
end

local function set_names(sets)
    local names = {}
    for _, set in ipairs(sets) do names[#names + 1] = set.name end
    return names
end

local function find_set(arg, sets, by_norm)
    local key = norm(arg)
    if key == 'vanilla' then return 'vanilla' end
    if by_norm[key] then return by_norm[key] end

    local matches = {}
    for _, set in ipairs(sets) do
        if norm(set.name):find(key, 1, true) then
            matches[#matches + 1] = set
        end
    end
    if #matches == 1 then return matches[1] end
    if #matches > 1 then
        return nil, 'Ambiguous set "' .. arg .. '". Matches: ' ..
            table.concat(set_names(matches), ', ')
    end
    return nil, 'No set named "' .. arg .. '".'
end

local function read_state()
    local txt = read_file(STATE_FILE)
    if not txt then return 'vanilla' end
    local name = txt:match('set=([^\r\n]+)')
    return name or 'vanilla'
end

local function backup_name(file)
    return basename(file):gsub('[^%w%._%-]', '_')
end

local function ensure_backup(targets)
    if not FS.exists(BACKUP_DIR) then
        FS.mkdir_recursive(BACKUP_DIR)
    end
    write_restore_batch()
    for _, target in ipairs(targets) do
        local backup = BACKUP_DIR .. '/' .. backup_name(target.file)
        if not FS.exists(backup) and FS.exists(target.path) then
            copy_file(target.path, backup)
        end
    end
end

local function apply_set(set)
    local targets = font_targets()
    if #targets == 0 then
        return false, 'No FONT settings found in init files.'
    end

    ensure_backup(targets)

    for _, target in ipairs(targets) do
        local ok, err = copy_file(set.font_path, target.path)
        if not ok then
            return false, err
        end
    end

    write_file(STATE_FILE, 'set=' .. set.name .. '\n')

    local w, h = image_size(set.font_path)
    return true, string.format(
        'Applied glyph set: %s (%s, %s)',
        set.name, set.font, cell_label(w, h))
end

local function restore_vanilla()
    local targets = font_targets()
    local restored, missing = 0, 0
    for _, target in ipairs(targets) do
        local backup = BACKUP_DIR .. '/' .. backup_name(target.file)
        if FS.exists(backup) then
            local ok, err = copy_file(backup, target.path)
            if not ok then return false, err end
            restored = restored + 1
        else
            missing = missing + 1
        end
    end
    write_file(STATE_FILE, 'set=vanilla\n')
    return true, restored, missing
end

local function print_usage()
    print('Usage:')
    print('  toggle-glyphs <set>    Apply a classic glyph set (case-insensitive)')
    print('  toggle-glyphs vanilla  Restore the original font(s)')
    print('  toggle-glyphs status   Show active set and available sets')
    print('  toggle-glyphs list     List set names')
    print('')
    print('A restart is required after applying or restoring a set.')
end

local function print_status(sets)
    local active = read_state()
    local classic = read_classic_mode()
    local targets = font_targets()

    print('Classic glyph sets')
    print('  Classic ASCII: ' .. classic)
    print('  Active set:    ' .. active)

    local folders, seen_folders = {}, {}
    for _, set in ipairs(sets) do
        local folder = set.dir:match('^(.*)/[^/]+$') or set.dir
        folder = FS.canonicalize(folder) or folder
        if not seen_folders[folder] then
            seen_folders[folder] = true
            folders[#folders + 1] = folder
        end
    end
    print('  Set folders:   ' .. (#folders > 0 and table.concat(folders, ', ') or (CONFIG .. '/glyph-sets')))
    print('  Available (' .. #sets .. '): ' .. table.concat(set_names(sets), ', '))
    print('  Targets:')

    for _, target in ipairs(targets) do
        if FS.exists(target.path) then
            local w, h = image_size(target.path)
            print(string.format('    %-12s %s (%s)', target.key, target.file,
                cell_label(w, h)))
        else
            print(string.format('    %-12s %s (MISSING)', target.key, target.file))
        end
    end

    if classic ~= 'YES' then
        print('  Warning: Classic ASCII is off, so the map uses sprites.')
        print('           This font changes interface text and glyphs, not map tiles.')
        print('           Set Use Classic ASCII Glyphs to YES for the map.')
    end
end

local function main(...)
    local args = { ... }
    local command = args[1]
    local sets, by_norm = scan_sets()

    if not command or command == 'status' or command == '?' then
        print_status(sets)
        return
    end

    if command == 'help' or command == '--help' or command == '-h' then
        print_usage()
        return
    end

    if command == 'list' then
        print(table.concat(set_names(sets), '\n'))
        return
    end

    local set, err = find_set(command, sets, by_norm)
    if not set then
        print(err)
        print('Available: ' .. table.concat(set_names(sets), ', '))
        return
    end

    if set == 'vanilla' then
        local ok, restored, missing = restore_vanilla()
        if not ok then
            print('Restore failed: ' .. tostring(restored))
            return
        end
        print(string.format('Restored original font(s): %d.', restored))
        if missing > 0 then
            print(string.format('No backup found for %d target(s).', missing))
        end
        print('Restart Dwarf Fortress to apply.')
        return
    end

    local ok, msg = apply_set(set)
    if not ok then
        print('Apply failed: ' .. tostring(msg))
        return
    end
    print(msg)
    print('Restart Dwarf Fortress to apply.')
    print('Run "toggle-glyphs vanilla" to restore the original font.')
end

main(...)
