--@ module=true

-- Interspecies Marriage
-- Removes the same-species requirement from DF's three relationship gates.
-- Each gate is `CMP race_a, race_b / JNZ reject`; the JNZ becomes six NOPs.
-- Age gap, orientation, relatedness, existing spouse/lover, captivity and the
-- child/baby (profession 103/104) exclusion are untouched.
--
--   gate C  func_1414cea60 @ 1414cebcf  can-become-lovers (worldgen lover pass)
--   gate B  func_1414cee90 @ 1414cefe6  lovers -> marriage (worldgen)
--   gate A  func_1414cf2b0 @ 1414cf449  end-of-history marriage pairing
--
-- Worldgen relationship pass (func_14097e2a0) runs once per year per civ entity
-- over entity.hist_figures: random pairs -> gate C -> current_lover; lovers
-- then marry with 1/8 chance per year via gate B. So mixed couples form
-- wherever an entity has members of more than one race.
--
-- The seven per-site candidate-list clears in the scheduler are NOPed too
-- (helped experiments pair; effect on vanilla races unproven).
--
-- Truth table, read from DF's own lists:
--   * loading a save: viewscreen_loadgamest.rod.mod_ids, checked before the
--     world is loaded
--   * generating a world: viewscreen_new_regionst.object_load_order_id
--   * loaded world: script-manager.get_active_mods()
--   patch on iff this mod is in the list; otherwise off.
--
-- No startup patch. The patch is memory-only; restarting DF clears it.
--
-- Pinned to: v0.53.16 win64 STEAM

local utils = require('utils')

local GLOBAL_KEY = 'interspecies_marriage'
local MOD_ID = 'interspecies_marriage'

local SUPPORTED_VERSION = 'v0.53.16 win64 STEAM'

local NOP6 = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90}
local NOP7 = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90}

local function hex(s)
    local t = {}
    for b in s:gmatch('%x%x') do
        t[#t + 1] = tonumber(b, 16)
    end
    return t
end

-- off: RVA fast path. sig: bytes immediately after the patch site, used to
-- relocate it when the fixed offset no longer holds. anchor_off: distance from
-- the site to the first sig byte.
local PATCHES = {
    -- gate C: lover eligibility, func_1414cea60
    {name = 'gate C', off = 0x14cebcf, anchor_off = 6,
     orig = {0x0F, 0x85, 0x37, 0x02, 0x00, 0x00}, new = NOP6,
     sig = hex('41 0f b7 07 66 83 e8 67 66 83 f8 01 0f 86 25 02 00 00')},
    -- gate B: worldgen marriage, func_1414cee90
    {name = 'gate B', off = 0x14cefe6, anchor_off = 6,
     orig = {0x0F, 0x85, 0x3F, 0x02, 0x00, 0x00}, new = NOP6,
     sig = hex('41 0f b7 07 66 83 e8 67 66 83 f8 01 0f 86 2d 02 00 00')},
    -- gate A: end-of-history marriage, func_1414cf2b0
    {name = 'gate A', off = 0x14cf449, anchor_off = 6,
     orig = {0x0F, 0x85, 0x3C, 0x02, 0x00, 0x00}, new = NOP6,
     sig = hex('41 0f b7 06 66 83 e8 67 66 83 f8 01 0f 86 2a 02 00 00')},
    -- gate E: live-unit lover eligibility, func_1414cf700
    {name = 'gate E', off = 0x14cf828, anchor_off = 6,
     orig = {0x0F, 0x85, 0x3D, 0x02, 0x00, 0x00}, new = NOP6,
     sig = hex('41 0f b7 06 66 83 e8 67 66 83 f8 01 0f 86 2b 02 00 00')},
    -- gate D: worldgen childbirth race check, func_14097e2a0
    {name = 'gate D', off = 0x97fd05, anchor_off = 6,
     orig = {0x0F, 0x85, 0x07, 0x07, 0x00, 0x00}, new = NOP6,
     sig = hex('e8 90 cf 1d 00 48 89 45 b0 0f b7 4f 02 66 89 48 02 48')},
    -- child gene safety: inherit mother's species appearance, func_140beb520
    {name = 'appearance', off = 0xbeb5b6, anchor_off = 2,
     orig = {0x74, 0x0E}, new = {0xEB, 0x0E},
     sig = hex('48 8b 96 58 01 00 00 44 0f b7 46 04 eb 06 49 8b d1 44 8b c1 48 85')},
    -- worldgen cross-civ site migration race gate, func_140f706f0
    {name = 'migration', off = 0xf73bbb, anchor_off = 2,
     orig = {0x74, 0x4B}, new = {0xEB, 0x4B},
     sig = hex('41 b8 59 00 00 00 48 8d 0d 7e 8e 57 01 e8 f1 f9 16 ff 84 c0 75 35')},
    -- worldgen frame time slice (100ms -> 8ms) so per-frame poll catches every year
    {name = 'frame-slice', off = 0xf5564f, anchor_off = 3,
     orig = {0x83, 0xF9, 0x64}, new = {0x83, 0xF9, 0x08},
     sig = hex('72 de 3b c7 72 da eb 16 80 7c 24 48 00 74 07 b0 02 e9 6a 01 00')},
    -- clear 1 is byte-identical for 38 bytes with another struct-clear table
    -- (rva 0x487f6d), so it is found by stride from clear 2 instead.
    {name = 'clear 1', off = 0x150f064, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0x48, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('48 8b 81 58 01 00 00 48 3b 81 60 01 00 00 74 07 48 89 81 60 01 00 00'),
     anchor2_off = -16, sig2 = hex('48 8b 81 40 01 00 00 48 3b 81 48 01 00 00 74 07'),
     rel = {name = 'clear 2', delta = -0x17}},
    {name = 'clear 2', off = 0x150f07b, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0x60, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('48 8b 81 70 01 00 00 48 3b 81 78 01 00 00 74 07 48 89 81 78 01 00 00'),
     anchor2_off = -16, sig2 = hex('48 8b 81 58 01 00 00 48 3b 81 60 01 00 00 74 07')},
    {name = 'clear 3', off = 0x150f092, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0x78, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('48 8b 81 88 01 00 00 48 3b 81 90 01 00 00 74 07 48 89 81 90 01 00 00'),
     anchor2_off = -16, sig2 = hex('48 8b 81 70 01 00 00 48 3b 81 78 01 00 00 74 07')},
    -- clear 4 shares the same 38-byte duplicate as clear 1; stride from clear 3.
    {name = 'clear 4', off = 0x150f0a9, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0x90, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('48 8b 81 a0 01 00 00 48 3b 81 a8 01 00 00 74 07 48 89 81 a8 01 00 00'),
     anchor2_off = -16, sig2 = hex('48 8b 81 88 01 00 00 48 3b 81 90 01 00 00 74 07'),
     rel = {name = 'clear 3', delta = 0x17}},
    {name = 'clear 5', off = 0x150f0c0, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0xa8, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('48 8b 81 b8 01 00 00 48 3b 81 c0 01 00 00 74 07 48 89 81 c0 01 00 00'),
     anchor2_off = -16, sig2 = hex('48 8b 81 a0 01 00 00 48 3b 81 a8 01 00 00 74 07')},
    {name = 'clear 6', off = 0x150f0d7, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0xc0, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('48 8b 81 d0 01 00 00 48 3b 81 d8 01 00 00 74 07 48 89 81 d8 01 00 00'),
     anchor2_off = -16, sig2 = hex('48 8b 81 b8 01 00 00 48 3b 81 c0 01 00 00 74 07')},
    {name = 'clear 7', off = 0x150f0ee, anchor_off = 7, orig = {0x48, 0x89, 0x81, 0xd8, 0x01, 0x00, 0x00}, new = NOP7,
     sig = hex('85 f6 0f 84 aa 00 00 00 b8 1f 85 eb 51 f7 a9 30 02'),
     anchor2_off = -16, sig2 = hex('48 8b 81 d0 01 00 00 48 3b 81 d8 01 00 00 74 07')},
}

local state = {
    applied = false,
    sites = nil,
    error_printed = false,
    last_seeded_year = -1,
    seeded = {},
}

--------------------------------------------------------------------------
-- worldgen cross-civ visitor exposure
--------------------------------------------------------------------------

local function cleanup_visitors()
    if #state.seeded == 0 then
        return
    end
    for _, pair in ipairs(state.seeded) do
        pcall(function()
            local civ = df.historical_entity.find(pair[2])
            if civ then
                utils.erase_sorted(civ.histfig_ids, pair[1])
                utils.erase_sorted_key(civ.hist_figures, pair[1], 'id')
            end
        end)
    end
    state.seeded = {}
end

local function is_eligible_single(hf, cur_year)
    if hf.died_year ~= -1 then
        return false
    end
    if hf.profession == 103 or hf.profession == 104 then
        return false
    end
    if hf.sex ~= 0 and hf.sex ~= 1 then
        return false
    end
    if cur_year - hf.born_year < 16 then
        return false
    end
    for _, l in ipairs(hf.histfig_links) do
        local lt = l._type
        if lt == df.histfig_hf_link_spousest or lt == df.histfig_hf_link_loverst then
            return false
        end
    end
    return true
end

local function seed_cross_civ_visitors(cur_year)
    cleanup_visitors()
    local ok, ents = pcall(function() return df.global.world.entities.all end)
    if not ok or not ents then
        return
    end
    local civs = {}
    local singles_by_civ = {}
    for _, ent in ipairs(ents) do
        if ent.type == df.historical_entity_type.Civilization and ent.race >= 0 and #ent.hist_figures > 0 then
            local list = {}
            local n = #ent.hist_figures
            local step = math.max(1, math.floor(n / 24))
            local start = (cur_year % step)
            for i = start, n - 1, step do
                local hf = ent.hist_figures[i]
                if hf.race == ent.race and is_eligible_single(hf, cur_year) then
                    list[#list + 1] = hf
                    if #list >= 16 then
                        break
                    end
                end
            end
            if #list > 0 then
                civs[#civs + 1] = ent
                singles_by_civ[ent.id] = list
            end
        end
    end
    if #civs < 2 then
        return
    end
    for _, civ in ipairs(civs) do
        local added = 0
        for _, other in ipairs(civs) do
            if other.race ~= civ.race then
                local pool = singles_by_civ[other.id]
                local pick = math.min(#pool, 4)
                for i = 1, pick do
                    local hf = pool[((cur_year + i - 1) % #pool) + 1]
                    local ok_fig = utils.insert_sorted(civ.hist_figures, hf, 'id')
                    if ok_fig then
                        utils.insert_sorted(civ.histfig_ids, hf.id)
                        state.seeded[#state.seeded + 1] = {hf.id, civ.id}
                        added = added + 1
                    end
                end
                if added >= 12 then
                    break
                end
            end
        end
    end
end

--------------------------------------------------------------------------
-- patch helpers
--------------------------------------------------------------------------

local text_scan

local function rd16(a)
    local b0 = df.reinterpret_cast('uint8_t', a)[0]
    local b1 = df.reinterpret_cast('uint8_t', a + 1)[0]
    return (b0 or 0) + (b1 or 0) * 256
end

local function get_text_range()
    local base = dfhack.internal.getImageBase()
    local ok, e_lfanew = pcall(function()
        return df.reinterpret_cast('uint32_t', base + 0x3C)[0]
    end)
    if not ok or not e_lfanew or e_lfanew == 0 then
        return nil
    end
    local pe = base + e_lfanew
    local nsec = rd16(pe + 6)
    local optsize = rd16(pe + 20)
    local sec = pe + 24 + optsize
    for i = 0, nsec - 1 do
        local o = sec + i * 40
        local name = {}
        for j = 0, 7 do
            local b = df.reinterpret_cast('uint8_t', o + j)[0]
            if b == 0 then break end
            name[#name + 1] = string.char(b)
        end
        if table.concat(name) == '.text' then
            local vsize = df.reinterpret_cast('uint32_t', o + 8)[0]
            local va = df.reinterpret_cast('uint32_t', o + 12)[0]
            local rawsize = df.reinterpret_cast('uint32_t', o + 16)[0]
            local size = (vsize and vsize > 0) and vsize or rawsize
            return base + va, base + va + size
        end
    end
    return nil
end

local function scan_array()
    if text_scan then
        return text_scan
    end
    local s, e = get_text_range()
    if not s or not e then
        return nil
    end
    text_scan = require('memscan').CheckedArray.new('uint8_t', s, e)
    return text_scan
end

local function matches_at(addr, bytes)
    local t = {}
    for i, b in ipairs(bytes) do
        t[addr + i - 1] = b
    end
    return dfhack.internal.patchBytes({}, t)
end

local function sig_ok(site, patch)
    if not patch.sig then
        return true
    end
    if not matches_at(site + patch.anchor_off, patch.sig) then
        return false
    end
    if patch.sig2 and not matches_at(site + patch.anchor2_off, patch.sig2) then
        return false
    end
    return true
end

local function resolve_site(patch)
    local base = dfhack.internal.getImageBase()
    local a = base + patch.off

    -- fast path: fixed offset, but require the signature to agree when present
    if (matches_at(a, patch.orig) or matches_at(a, patch.new)) and sig_ok(a, patch) then
        return a
    end

    -- signature scan over .text; refuse if more than one site matches
    if not patch.sig then
        return nil
    end
    local arr = scan_array()
    if not arr then
        return nil
    end
    local found = nil
    local sidx = 0
    while true do
        local idx, hit = arr:find(patch.sig, sidx)
        if not hit then
            break
        end
        local site = hit - patch.anchor_off
        if (matches_at(site, patch.orig) or matches_at(site, patch.new)) and sig_ok(site, patch) then
            if found then
                return nil
            end
            found = site
        end
        sidx = idx + 1
    end
    return found
end

-- Resolve every site before anything is written. Patches carrying rel are
-- placed at a fixed stride from an already-resolved neighbour: clears 1 and 4
-- are byte-identical with unrelated struct-clear tables and cannot be told
-- apart by signature alone.
local function resolve_all()
    local sites, by_name = {}, {}
    for i, patch in ipairs(PATCHES) do
        if not patch.rel then
            local site = resolve_site(patch)
            if not site then
                return nil, string.format('%s not found', patch.name or 'patch')
            end
            sites[i] = site
            by_name[patch.name] = site
        end
    end
    for i, patch in ipairs(PATCHES) do
        if patch.rel then
            local anchor = by_name[patch.rel.name]
            if not anchor then
                return nil, string.format('%s anchor %s unresolved', patch.name, patch.rel.name)
            end
            local site = anchor + patch.rel.delta
            if not (matches_at(site, patch.orig) or matches_at(site, patch.new)) or not sig_ok(site, patch) then
                return nil, string.format('%s mismatch at %s%+d', patch.name, patch.rel.name, patch.rel.delta)
            end
            sites[i] = site
            by_name[patch.name] = site
        end
    end
    return sites
end

local function apply_at(site, patch)
    if matches_at(site, patch.new) then
        return true
    end
    local t_new, t_orig = {}, {}
    for i, b in ipairs(patch.new) do t_new[site + i - 1] = b end
    for i, b in ipairs(patch.orig) do t_orig[site + i - 1] = b end
    return dfhack.internal.patchBytes(t_new, t_orig)
end

local function revert_at(site, patch)
    if matches_at(site, patch.orig) then
        return true
    end
    local t_new, t_orig = {}, {}
    for i, b in ipairs(patch.new) do t_new[site + i - 1] = b end
    for i, b in ipairs(patch.orig) do t_orig[site + i - 1] = b end
    return dfhack.internal.patchBytes(t_orig, t_new)
end

local function fixed_offsets()
    local base = dfhack.internal.getImageBase()
    local sites = {}
    for i, patch in ipairs(PATCHES) do
        sites[i] = base + patch.off
    end
    return sites
end

-- True when every fixed offset already holds our replacement bytes. Used so a
-- script reload (or a second apply) does not fail on the clears: their
-- signatures overlap each other's patch sites and do not survive patching.
local function already_applied(sites)
    for i, patch in ipairs(PATCHES) do
        if not matches_at(sites[i], patch.new) then
            return false
        end
    end
    return true
end

local function do_apply()
    local version = dfhack.getDFVersion()

    local fixed = fixed_offsets()
    if already_applied(fixed) then
        state.sites = fixed
        state.applied = true
        return true, 'already applied'
    end

    -- resolve every site first, so a partial build is never left patched
    local sites, why = resolve_all()
    if not sites then
        return false, why
    end

    for i, patch in ipairs(PATCHES) do
        local ok, err = apply_at(sites[i], patch)
        if not ok then
            for j = 1, i - 1 do
                revert_at(sites[j], PATCHES[j])
            end
            return false, err or ('patch failed: ' .. (patch.name or '?'))
        end
    end

    state.sites = sites
    state.applied = true
    if version ~= SUPPORTED_VERSION then
        dfhack.printerr('interspecies-marriage: applied by signature on untested version ' ..
            tostring(version))
    end
    return true, 'applied'
end

local function do_revert()
    cleanup_visitors()
    state.last_seeded_year = -1

    -- Signatures must not be rescanned here: the clears overlap each other,
    -- so their patterns no longer exist once the block is patched. Reuse the
    -- addresses this session resolved, or fall back to the fixed offsets.
    local sites = state.sites
    for i, patch in ipairs(PATCHES) do
        local site = sites and sites[i] or (dfhack.internal.getImageBase() + patch.off)
        local ok, err = revert_at(site, patch)
        if not ok then
            return false, err or ('revert failed: ' .. (patch.name or '?'))
        end
    end
    state.sites = nil
    state.applied = false
    return true, 'reverted'
end

local function set_patch_enabled(want)
    if want == state.applied then
        return
    end
    local ok, msg
    if want then
        ok, msg = do_apply()
    else
        ok, msg = do_revert()
    end
    if not ok and not state.error_printed then
        dfhack.printerr('interspecies-marriage: ' .. msg)
        state.error_printed = true
    end
end

--------------------------------------------------------------------------
-- mod selection
--------------------------------------------------------------------------

local function str_of(v)
    -- object_load_order_id / rod.mod_ids are vectors of stl-string pointers
    local ok, val = pcall(function() return v.value end)
    if ok and val ~= nil then
        return tostring(val)
    end
    return tostring(v)
end

local function list_has(list, want)
    for _, v in ipairs(list) do
        if str_of(v) == want then
            return true
        end
    end
    return false
end

local function is_mod_active()
    local sm = require('script-manager')
    for _, m in ipairs(sm.get_active_mods()) do
        if m.id == MOD_ID then
            return true
        end
    end
    return false
end

local function sync()
    if dfhack.isWorldLoaded() then
        if not dfhack.isMapLoaded() then
            -- worldgen: the New Region screen already decided whether this mod
            -- is selected, so do not re-evaluate the mod list mid-generation
            return
        end
        set_patch_enabled(is_mod_active())
        return
    end

    -- save being loaded: the mod list is available once raw data is processed,
    -- i.e. before the world is actually loaded
    local load = dfhack.gui.getViewscreenByType(df.viewscreen_loadgamest)
    if load and load.cur_step >= df.load_game_stage_type.ProcessingRawData then
        set_patch_enabled(list_has(load.rod.mod_ids, MOD_ID))
        return
    end

    -- world being generated: the New Region screen holds the live mod list
    local nr = dfhack.gui.getViewscreenByType(df.viewscreen_new_regionst)
    if nr then
        set_patch_enabled(list_has(nr.object_load_order_id, MOD_ID))
    end
end

dfhack.onStateChange[GLOBAL_KEY] = function(sc)
    if sc == SC_WORLD_LOADED or sc == SC_VIEWSCREEN_CHANGED then
        sync()
    end
end

-- DFHack has no "mod list changed" or "worldgen started" event, so sample the
-- authoritative lists once per frame while no world is loaded. This is a read,
-- not a guess: the patch changes only when the list changes.
local function poll()
    if not dfhack.isWorldLoaded() or not dfhack.isMapLoaded() then
        sync()
    end
    if state.applied then
        local nr = dfhack.gui.getViewscreenByType(df.viewscreen_new_regionst)
        local cy = df.global.cur_year
        if nr and cy > 0 then
            if cy ~= state.last_seeded_year then
                state.last_seeded_year = cy
                seed_cross_civ_visitors(cy)
            end
        elseif #state.seeded > 0 then
            cleanup_visitors()
            state.last_seeded_year = -1
        end
    end
    dfhack.timeout(1, 'frames', poll)
end
dfhack.timeout(1, 'frames', poll)
