--@ module=true
--@ enable=true

-- Version guard: bail early if key DF structures are missing
if not df.global.plotinfo or not df.global.plotinfo.punishments then
    qerror('CI-HQ needs Dwarf Fortress v50+ and DFHack. This version is not supported.')
end

-- Embedded version tracking (must match info.txt NUMERIC_VERSION)
-- If a user reports a bug, check this number against the latest release.
CIHQ_VERSION = 45
CIHQ_DISPLAY_VERSION = '1.3.9'
CIHQ_SHOW_VERSION = false
-- CIHQ_SHOW_VERSION = true
-- false → Title shows: "Counter-Intelligence HQ"
-- true → Title shows: "Counter-Intelligence HQ v1.2.6"

--[====[
gui/justice-hq
==============

Tags: fort | interface

Useful DFHack overlay to help you with the Justice mechanic. Alerts you about villains entering your fort, looping interrogations until they concede, pardon or execute convicts by the hands of your Captain of the guard/Sherrif, and maps villain networks on your fort.

Usage
-----

    gui/justice-hq

]====]

local gui = require('gui')
local widgets = require('gui.widgets')
local dialogs = require('gui.dialogs')
local utils = require('utils')

-- Persistent watchlist: tracks suspects under relentless interrogation
-- Key = unit.id, Value = {name, retries, max_retries, status, unit_id, hf_id}
interrogation_watchlist = interrogation_watchlist or {}

-- Key = unit.id, Value = {name, timestamp}
execution_watchlist = execution_watchlist or {}

-- Persistent UI state (survives close/reopen within same session)
PERSISTENT_UI = PERSISTENT_UI or {
    filter_level = 1,
    case_filter_level = 1,
    convict_filter_level = 1,
    suspect_sort = 1,
    cases_sort = 1,
    convicts_sort = 1,
    network_sort = 1,
    intel_filter_level = 4,
    intel_sort = 1,
    hide_convicts = false,
    search_text = {},
    active_tab = 1,
}

-- CI-HQ Notification overlay queue (survives close/reopen)
CIHQ_NOTIFICATIONS = CIHQ_NOTIFICATIONS or {}
local CIHQ_MAX_NOTIFICATIONS = 6
local CIHQ_NOTIFICATION_LIFETIME_MS = 6000  -- 6 seconds real-time

-- Wrapper: pushes to the colored overlay queue AND fires the native announcement
local function cihq_announce(text, color, show_popup, ui_only)
    table.insert(CIHQ_NOTIFICATIONS, 1, {
        text = text,
        color = color or COLOR_GREY,
        time = dfhack.getTickCount(),   -- real-time ms (works even when paused)
    })
    while #CIHQ_NOTIFICATIONS > CIHQ_MAX_NOTIFICATIONS do
        table.remove(CIHQ_NOTIFICATIONS)
    end
    
    if ui_only then return end
    
    -- The v50 vanilla UI ignores LIGHT colors (8-15) for generic announcements,
    -- defaulting them to dark gray/black. We must map them to base colors (0-7).
    local native_color = color or COLOR_GREY
    if native_color == COLOR_LIGHTGREEN then native_color = COLOR_GREEN
    elseif native_color == COLOR_LIGHTRED then native_color = COLOR_RED
    elseif native_color == COLOR_LIGHTCYAN then native_color = COLOR_CYAN
    elseif native_color == COLOR_LIGHTMAGENTA then native_color = COLOR_MAGENTA
    elseif native_color == COLOR_YELLOW then native_color = COLOR_BROWN
    elseif native_color == COLOR_WHITE then native_color = COLOR_GREY
    elseif native_color == COLOR_LIGHTBLUE then native_color = COLOR_BLUE
    end
    
    dfhack.gui.showAnnouncement(text, native_color, show_popup)
end

local MAX_RETRIES = 15
local MAX_CONSECUTIVE_DUDS = 15  -- stop after this many failed attempts in a row
local GLOBAL_KEY = 'gui/justice-hq'

enabled = enabled or false

function isEnabled()
    return enabled
end

local function utf_safe(s)
    if type(s) == 'string' and dfhack.df2utf then
        local ok, converted = pcall(dfhack.df2utf, s)
        if ok then return converted end
    end
    return s
end

local function utf_back(s)
    if type(s) == 'string' and dfhack.utf2df then
        local ok, converted = pcall(dfhack.utf2df, s)
        if ok then return converted end
    end
    return s
end

local function persist_state()
    -- Convert numeric keys to strings for JSON compatibility
    local watchlist_data = {}
    for uid, watch in pairs(interrogation_watchlist) do
        watchlist_data[tostring(uid)] = {
            name = utf_safe(watch.name),
            full_name = utf_safe(watch.full_name),
            retries = watch.retries,
            max_retries = watch.max_retries,
            consecutive_duds = watch.consecutive_duds,
            status = watch.status,
            unit_id = watch.unit_id,
            hf_id = watch.hf_id,
        }
    end
    
    local exec_data = {}
    for uid, data in pairs(execution_watchlist) do
        exec_data[tostring(uid)] = {
            name = utf_safe(data.name),
            timestamp = data.timestamp
        }
    end
    
    dfhack.persistent.saveSiteData(GLOBAL_KEY, {
        enabled = enabled,
        watchlist = watchlist_data,
        exec_watchlist = exec_data,
        ui_state = PERSISTENT_UI,
    })
end

local INTERRUPTABLE_JOBS = {}
for _, name in ipairs({
    'StoreItemInStockpile', 'StoreItemInArchive', 'StoreItemInBag',
    'StoreItemInBarrel', 'StoreItemInBin', 'StoreItemInChest',
    'StoreOwnedItem', 'StoreItemInHospital', 'StoreItemOnDisplay',
    'StoreItemInTomb', 'StoreItemInVehicles', 'CleanItems',
    'CleanSelf', 'CollectSand', 'CollectClay'
}) do
    if df.job_type[name] then
        INTERRUPTABLE_JOBS[df.job_type[name]] = true
    end
end

local function load_state()
    local ok, persisted_data = pcall(dfhack.persistent.getSiteData, GLOBAL_KEY, {enabled=true})
    if not ok or not persisted_data then
        return -- leave defaults if saved data is missing or unreadable (e.g. legacy non-UTF8 names)
    end
    enabled = persisted_data.enabled
    -- Restore watchlist, converting string keys back to numbers
    if persisted_data.watchlist then
        interrogation_watchlist = {}
        for uid_str, watch in pairs(persisted_data.watchlist) do
            local uid = tonumber(uid_str)
            if uid then
                watch.name = utf_back(watch.name)
                watch.full_name = utf_back(watch.full_name)
                -- Reset transient per-session state
                if watch.status == 'dispatched' then
                    watch.status = 'active'
                end
                watch.dispatched_tick = nil
                watch.seen_interrogating = nil
                interrogation_watchlist[uid] = watch
            end
        end
    end
    if persisted_data.exec_watchlist then
        execution_watchlist = {}
        for uid_str, data in pairs(persisted_data.exec_watchlist) do
            local uid = tonumber(uid_str)
            if uid then
                data.name = utf_back(data.name)
                execution_watchlist[uid] = data
            end
        end
    end
    if persisted_data.ui_state then
        for k, v in pairs(persisted_data.ui_state) do
            if type(v) == 'table' then
                PERSISTENT_UI[k] = {}
                for idx, val in pairs(v) do
                    local num_idx = tonumber(idx)
                    if num_idx then PERSISTENT_UI[k][num_idx] = val else PERSISTENT_UI[k][idx] = val end
                end
            else
                PERSISTENT_UI[k] = v
            end
        end
    end
end

-- ===========================
-- Date Formatting
-- ===========================

local DF_MONTHS = {
    'Granite', 'Slate', 'Felsite',
    'Hematite', 'Malachite', 'Galena',
    'Limestone', 'Sandstone', 'Timber',
    'Moonstone', 'Opal', 'Obsidian'
}

-- Terminology Tooltips
-- ===========================
-- Plain-English descriptions of DF's internal enum names,
-- sourced from live probe of df.intrigue_plot_type, df.plot_role_type, df.plot_strategy_type.

local PLOT_TOOLTIPS = {
    Grow_Funding_Network = "Raises money for the network.",
    Grow_Asset_Network = "Recruits agents for the network.",
    Acquire_Artifact = "Plans to steal an artifact. Dangerous only if the artifact is here.",
    Grow_Corruption_Network = "Plans to recruit officials through bribery and blackmail. Watch it if they are your nobles.",
    Attain_Rank = "Wants a title or office.",
    Assassinate_Actor = "Plot to kill someone. It plays out off-screen.",
    Corruptly_Punish_Actor = "Uses office to punish someone. Can hit your dwarves.",
    Frame_Actor = "Plants evidence to frame someone. Can hit your dwarves.",
    Kidnap_Actor = "Abduction plot. It plays out off-screen.",
    Sabotage_Actor = "Sabotage plot. It plays out off-screen.",
    Direct_War_To_Actor = "Redirects a war. It plays out off-screen.",
    Corrupt_Actors_Government = "Corrupts a government. Check whose.",
    Counterintelligence = "Counter-spy work. Defensive.",
    Become_Immortal = "Seeks immortality. No direct effect on the fort.",
    Undead_World_Conquest = "Builds an undead army. A world-level threat.",
    Infiltrate_Society = "Plants agents in a government. Dangerous if it is yours.",
}

-- Semantic colors: violent/lethal = red, espionage/stealth = magenta,
-- corruption/political = yellow, resource/economic = brown, defensive = cyan
local PLOT_COLORS = {
    Grow_Funding_Network = COLOR_BROWN,
    Grow_Asset_Network = COLOR_BROWN,
    Acquire_Artifact = COLOR_LIGHTRED,
    Grow_Corruption_Network = COLOR_YELLOW,
    Attain_Rank = COLOR_BROWN,
    Assassinate_Actor = COLOR_LIGHTRED,
    Corruptly_Punish_Actor = COLOR_RED,
    Frame_Actor = COLOR_LIGHTMAGENTA,
    Kidnap_Actor = COLOR_LIGHTRED,
    Sabotage_Actor = COLOR_RED,
    Direct_War_To_Actor = COLOR_LIGHTRED,
    Corrupt_Actors_Government = COLOR_YELLOW,
    Counterintelligence = COLOR_LIGHTCYAN,
    Become_Immortal = COLOR_LIGHTMAGENTA,
    Undead_World_Conquest = COLOR_LIGHTRED,
    Infiltrate_Society = COLOR_LIGHTMAGENTA,
}

local ROLE_TOOLTIPS = {
    Possible_Threat = "In the way of the mastermind's plans.",
    Rebuffed = "Refused to help. May become a target.",
    Source_Of_Funds = "Puts money into the network.",
    Source_Of_Funds_For_Master = "Passes money up to the mastermind's boss.",
    Master = "Runs the conspiracy.",
    Suspected_Criminal = "Thought to be involved in a crime.",
    Asset = "Recruited agent.",
    Lieutenant = "Trusted second in command.",
    Usable_Thief = "Can be used for theft.",
    Potential_Employer = "Could hire the mastermind.",
    Indirect_Director = "Runs operations through other people.",
    Corrupt_Position_Holder = "Holds office and has been corrupted.",
    Delivery_Target = "Takes stolen goods or captives.",
    Handler = "Runs field agents.",
    Usable_Assassin = "Can be used for murder.",
    Director = "Commands operations.",
    Enemy = "Actively hostile to the mastermind.",
    Usable_Snatcher = "Can be used for kidnapping.",
    Plot_Snatcher = "Assigned to a kidnapping plot.",
    Plot_Saboteur = "Assigned to a sabotage plot.",
    Underworld_Contact = "Criminal contact.",
    Possibly_Unknown_Director = "Suspected leader. Identity unconfirmed.",
    None = "No role.",
}

-- Roles colored by function: leadership = white, operatives = lightred,
-- logistics/support = brown, targets/victims = yellow, passive = grey
local ROLE_COLORS = {
    Master = COLOR_WHITE,
    Director = COLOR_WHITE,
    Indirect_Director = COLOR_WHITE,
    Possibly_Unknown_Director = COLOR_WHITE,
    Lieutenant = COLOR_LIGHTCYAN,
    Handler = COLOR_LIGHTCYAN,
    Asset = COLOR_LIGHTGREEN,
    Usable_Assassin = COLOR_LIGHTRED,
    Usable_Thief = COLOR_LIGHTRED,
    Usable_Snatcher = COLOR_LIGHTRED,
    Plot_Snatcher = COLOR_LIGHTRED,
    Plot_Saboteur = COLOR_RED,
    Source_Of_Funds = COLOR_BROWN,
    Source_Of_Funds_For_Master = COLOR_BROWN,
    Corrupt_Position_Holder = COLOR_YELLOW,
    Delivery_Target = COLOR_LIGHTMAGENTA,
    Underworld_Contact = COLOR_LIGHTMAGENTA,
    Possible_Threat = COLOR_YELLOW,
    Rebuffed = COLOR_GREY,
    Suspected_Criminal = COLOR_YELLOW,
    Potential_Employer = COLOR_GREY,
    Enemy = COLOR_RED,
    None = COLOR_DARKGREY,
}

local STRATEGY_TOOLTIPS = {
    Corrupt_And_Pacify = "Bribe or threaten them into staying out of the way.",
    Obey = "Do as they say.",
    Avoid = "Stay away from them.",
    Use = "Use them for the mastermind's gain.",
    Tax = "Take money from them.",
    Neutralize = "Remove them.",
    Monitor = "Watch them.",
    Work_If_Suited = "Work with them when it helps.",
    Torment = "Hurt them to punish or frighten them.",
    None = "No strategy.",
}

-- Strategies colored by hostility: lethal = red, exploitative = yellow,
-- passive = grey, cooperative = cyan
local STRATEGY_COLORS = {
    Neutralize = COLOR_LIGHTRED,
    Torment = COLOR_RED,
    Corrupt_And_Pacify = COLOR_YELLOW,
    Use = COLOR_YELLOW,
    Tax = COLOR_BROWN,
    Obey = COLOR_LIGHTCYAN,
    Monitor = COLOR_CYAN,
    Avoid = COLOR_GREY,
    Work_If_Suited = COLOR_LIGHTGREEN,
    None = COLOR_DARKGREY,
}

local function dfDateString(year, year_tick)
    if not year or year < 0 then return 'Unknown' end
    if not year_tick or year_tick < 0 then return 'Year ' .. year end
    local month_idx = math.floor(year_tick / 33600)
    if month_idx > 11 then month_idx = 11 end
    local day = math.floor((year_tick % 33600) / 1200) + 1
    return string.format('%d %s, %d', day, DF_MONTHS[month_idx + 1], year)
end

local function dfDateTokens(year, year_tick)
    if not year or year < 0 then return {{text = 'Unknown', pen = COLOR_DARKGREY}} end
    if not year_tick or year_tick < 0 then return {{text = 'Year ', pen = COLOR_DARKGREY}, {text = tostring(year), pen = COLOR_YELLOW}} end
    local month_idx = math.floor(year_tick / 33600)
    if month_idx > 11 then month_idx = 11 end
    local day = math.floor((year_tick % 33600) / 1200) + 1
    return {
        {text = tostring(day), pen = COLOR_LIGHTGREEN},
        {text = " " .. DF_MONTHS[month_idx + 1] .. ", ", pen = COLOR_LIGHTCYAN},
        {text = tostring(year), pen = COLOR_YELLOW}
    }
end

-- Helper: Crime Data Lookup
-- ===========================

CRIME_CACHE = CRIME_CACHE or nil
INTERROGATION_HISTORY_CACHE = INTERROGATION_HISTORY_CACHE or nil

function initCrimeCache()
    CRIME_CACHE = {}
    CRIME_CACHE_HFID = {}
    INTERROGATION_HISTORY_CACHE = {}
    for _, crime in ipairs(df.global.world.crimes.all) do
        local function add_to_cache(uid)
            if uid ~= -1 then
                CRIME_CACHE[uid] = CRIME_CACHE[uid] or {
                    times_accused = 0,
                    times_convicted = 0,
                    crimes_list = {},
                }
                CRIME_CACHE[uid].times_accused = CRIME_CACHE[uid].times_accused + 1
                if crime.flags.sentenced then
                    CRIME_CACHE[uid].times_convicted = CRIME_CACHE[uid].times_convicted + 1
                end
                table.insert(CRIME_CACHE[uid].crimes_list, crime)
            end
        end
        local function add_to_hf_cache(hfid)
            if hfid ~= -1 then
                CRIME_CACHE_HFID[hfid] = CRIME_CACHE_HFID[hfid] or {}
                table.insert(CRIME_CACHE_HFID[hfid], crime)
            end
        end
        
        add_to_cache(crime.accused)
        if crime.criminal ~= crime.accused then
            add_to_cache(crime.criminal)
        end
        
        if crime.accused_hf and crime.accused_hf.hfid ~= -1 then
            add_to_hf_cache(crime.accused_hf.hfid)
        end
        if crime.criminal_hf and crime.criminal_hf.hfid ~= -1 and crime.criminal_hf.hfid ~= crime.accused_hf.hfid then
            add_to_hf_cache(crime.criminal_hf.hfid)
        end
    end

    local events = df.global.world.history.events
    for i = #events - 1, 0, -1 do
        local event = events[i]
        if event and df.history_event_hf_interrogatedst:is_instance(event) then
            pcall(function()
                local thf = event.target_hf or event.subject_hf
                if thf then
                    INTERROGATION_HISTORY_CACHE[thf] = (INTERROGATION_HISTORY_CACHE[thf] or 0) + 1
                end
            end)
        end
        -- Stop scanning once we're too far back (performance)
        if event.year < df.global.cur_year - 5 then break end
    end
end

function getUnitCrimeData(unit)
    if not CRIME_CACHE then initCrimeCache() end
    
    local cdata = CRIME_CACHE[unit.id]
    
    local data = {
        times_accused = cdata and cdata.times_accused or 0,
        times_convicted = cdata and cdata.times_convicted or 0,
        crimes_list = cdata and cdata.crimes_list or {},
        is_caged = false,
        is_chained = false,
    }
    
    -- Check caged/chained via unit flags
    pcall(function()
        if unit.flags1.caged then data.is_caged = true end
        if unit.flags1.chained then data.is_chained = true end
    end)
    
    return data
end

-- ===========================
-- Helper: Find Captain of Guard
-- ===========================

function findCaptainOfGuard()
    local entity = df.historical_entity.find(df.global.plotinfo.group_id)
    if not entity then return nil end
    for _, assignment in ipairs(entity.positions.assignments) do
        local hf_id = assignment.histfig
        if hf_id >= 0 then
            for _, pos in ipairs(entity.positions.own) do
                if pos.id == assignment.position_id then
                    if pos.code == 'CAPTAIN_OF_THE_GUARD' or pos.code == 'SHERIFF' then
                        local hf = df.historical_figure.find(hf_id)
                        if hf and hf.unit_id >= 0 then
                            local unit = df.unit.find(hf.unit_id)
                            if unit and dfhack.units.isAlive(unit) then return unit end
                        end
                    end
                    break
                end
            end
        end
    end
    return nil
end

-- Returns a status table describing the law enforcement readiness:
-- { captain, captain_name, captain_job, title, squad_id, squad_size, members_filled, members_idle, members }
function getGuardSquadStatus()
    local result = {
        captain = nil,
        captain_name = nil,
        captain_job = nil,
        title = nil,
        is_sheriff = false,
        squad_id = -1,
        squad_size = 0,
        members_filled = 0,
        members_idle = 0,
        members = {},
    }
    
    local entity = df.historical_entity.find(df.global.plotinfo.group_id)
    if not entity then return result end
    
    -- Find the law enforcement noble and their title
    for _, assignment in ipairs(entity.positions.assignments) do
        local hf_id = assignment.histfig
        if hf_id >= 0 then
            for _, pos in ipairs(entity.positions.own) do
                if pos.id == assignment.position_id then
                    if pos.code == 'CAPTAIN_OF_THE_GUARD' or pos.code == 'SHERIFF' then
                        local hf = df.historical_figure.find(hf_id)
                        if hf and hf.unit_id >= 0 then
                            local unit = df.unit.find(hf.unit_id)
                            if unit and dfhack.units.isAlive(unit) then
                                result.captain = unit
                                result.is_sheriff = (pos.code == 'SHERIFF')
                                result.captain_name = dfhack.units.getReadableName(unit):match("([^,]+)") or dfhack.units.getReadableName(unit)
                                result.title = pos.name[0] or pos.code:lower():gsub("_", " ")
                                -- Get captain's current job
                                if unit.job.current_job then
                                    result.captain_job = df.job_type[unit.job.current_job.job_type] or "Working"
                                else
                                    result.captain_job = "IDLE"
                                end
                                -- Get squad info
                                if unit.military.squad_id >= 0 then
                                    result.squad_id = unit.military.squad_id
                                    local sq = df.squad.find(unit.military.squad_id)
                                    if sq then
                                        result.squad_size = #sq.positions
                                        for i, p in ipairs(sq.positions) do
                                            if p.occupant >= 0 then
                                                result.members_filled = result.members_filled + 1
                                                local mhf = df.historical_figure.find(p.occupant)
                                                local mu = mhf and df.unit.find(mhf.unit_id)
                                                if mu then
                                                    local is_idle = not mu.job.current_job
                                                    if is_idle then result.members_idle = result.members_idle + 1 end
                                                    table.insert(result.members, {
                                                        unit = mu,
                                                        name = dfhack.units.getReadableName(mu):match("([^,]+)") or "?",
                                                        job = mu.job.current_job and (df.job_type[mu.job.current_job.job_type] or "Working") or "IDLE",
                                                        is_captain = (mu.id == unit.id),
                                                    })
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                    break
                end
            end
        end
    end
    
    return result
end

function findHammerer()
    local entity = df.historical_entity.find(df.global.plotinfo.group_id)
    if not entity then return nil end
    for _, assignment in ipairs(entity.positions.assignments) do
        local hf_id = assignment.histfig
        if hf_id >= 0 then
            for _, pos in ipairs(entity.positions.own) do
                if pos.id == assignment.position_id then
                    if pos.code == 'HAMMERER' then
                        local hf = df.historical_figure.find(hf_id)
                        if hf and hf.unit_id >= 0 then
                            local unit = df.unit.find(hf.unit_id)
                            if unit and dfhack.units.isAlive(unit) then return unit end
                        end
                    end
                    break
                end
            end
        end
    end
    return nil
end

function hasUsableHammer()
    -- ponytail: O(n) item scan on Execute click only; vanilla picks the hammer, we only warn. Exclude foreign/trader/owned so a bad maul doesn't count.
    for _, it in ipairs(df.global.world.items.all) do
        if it:getType() == df.item_type.WEAPON then
            local ok, sid = pcall(function() return it.subtype.id end)
            if ok and (sid == 'ITEM_WEAPON_HAMMER_WAR' or sid == 'ITEM_WEAPON_MAUL') then
                local f = it.flags
                if not (f.forbid or f.dump or f.melt or f.foreign or f.trader or f.hostile or f.owned or f.removed) then return true end
            end
        end
    end
    return false
end

-- ===========================
-- Helper: Find Available Jail Restraint
-- ===========================

function findAvailableJailRestraint()
    for _, bld in ipairs(df.global.world.buildings.other.CHAIN) do
        -- Must be assigned to a jail zone
        local is_jail = false
        if bld.relations then
            for _, zone in ipairs(bld.relations) do
                if zone and zone:getType() == df.building_type.Civzone and zone.type == df.civzone_type.Dungeon then
                    is_jail = true
                    break
                end
            end
        end
        
        -- Must be empty and fully built
        if is_jail and not bld.chained and bld.flags.exists then
            return bld
        end
    end
    return nil
end

-- ===========================
-- Helper: Detain Unit
-- ===========================

function detainUnit(unit)
    -- Step 1: Try to use the punishment's pre-assigned chain first
    local restraint = nil
    for _, punishment in ipairs(df.global.plotinfo.punishments) do
        if punishment.criminal == unit.id and punishment.chain ~= -1 then
            local assigned = df.building.find(punishment.chain)
            if assigned and not assigned.chained then
                restraint = assigned
                break
            end
        end
    end
    
    -- Step 2: Fall back to any empty jail chain
    if not restraint then
        restraint = findAvailableJailRestraint()
    end
    
    if not restraint then
        return false, "No empty jail chains or ropes."
    end
    
    local ok, err = pcall(function()
        -- Teleport unit to restraint safely to update map occupancy
        local xyz = xyz2pos(restraint.centerx, restraint.centery, restraint.z)
        dfhack.units.teleport(unit, xyz)
        
        -- Link building -> unit
        restraint.chained = unit
        
        -- Link unit -> building via general_ref
        local has_chain_ref = false
        for _, ref in ipairs(unit.general_refs) do
            if ref:getType() == df.general_ref_type.BUILDING_CHAIN then
                ref.building_id = restraint.id
                has_chain_ref = true
                break
            end
        end
        if not has_chain_ref then
            local new_ref = df.general_ref_building_chainst:new()
            new_ref.building_id = restraint.id
            unit.general_refs:insert('#', new_ref)
        end
        
        -- Set flags
        unit.flags1.chained = true
        unit.flags1.caged = false
        
        -- Stop their current pathing/job
        unit.path.dest.x = -30000
        unit.path.dest.y = -30000
        unit.path.dest.z = -30000
        unit.path.path.x:resize(0)
        unit.path.path.y:resize(0)
        unit.path.path.z:resize(0)
    end)
    
    if not ok then return false, tostring(err) end
    return true
end

function releaseUnit(unit)
    local ok, err = pcall(function()
        -- Use the true position (a caged unit's unit.pos may be stale) and find a free tile.
        local px, py, pz = dfhack.units.getPosition(unit)
        if not px then px, py, pz = unit.pos.x, unit.pos.y, unit.pos.z end

        local target
        for r = 0, 6 do
            for dx = -r, r do
                for dy = -r, r do
                    local x, y = px + dx, py + dy
                    local blk = dfhack.maps.getTileBlock(x, y, pz)
                    if blk and blk.walkable[x % 16][y % 16] > 0 then
                        local occ = blk.occupancy[x % 16][y % 16]
                        if not occ.unit and not occ.building then
                            target = xyz2pos(x, y, pz)
                            goto found_free_tile
                        end
                    end
                end
            end
        end
        ::found_free_tile::

        -- Teleport first, while the flags are still set: DFHack removes both sides
        -- of the cage/chain link. Clearing the refs first leaves a dangling cage ref.
        if target then dfhack.units.teleport(unit, target) end

        -- Chains (fallback for links teleport did not clear)
        for _, bld in ipairs(df.global.world.buildings.other.CHAIN) do
            if bld.chained and bld.chained.id == unit.id then
                bld.chained = nil
            end
            if bld.assigned and bld.assigned.id == unit.id then
                bld.assigned = nil
            end
        end

        -- Cages (vanilla also uses metal cages in dungeons)
        for _, bld in ipairs(df.global.world.buildings.other.CAGE) do
            for i = #bld.assigned_units - 1, 0, -1 do
                if bld.assigned_units[i] == unit.id then
                    bld.assigned_units:erase(i)
                end
            end
        end

        -- Remove any reciprocal cage refs for this unit; a dangling ref can crash
        -- the game when the cage is deconstructed.
        for _, item in ipairs(df.global.world.items.all) do
            if item:getType() == df.item_type.CAGE then
                for i = #item.general_refs - 1, 0, -1 do
                    local ref = item.general_refs[i]
                    if ref:getType() == df.general_ref_type.CONTAINS_UNIT
                        and ref.unit_id == unit.id then
                        item.general_refs:erase(i)
                    end
                end
            end
        end

        unit.flags1.chained = false
        unit.flags1.caged = false

        for i = #unit.general_refs - 1, 0, -1 do
            local ref_type = unit.general_refs[i]:getType()
            if ref_type == df.general_ref_type.BUILDING_CHAIN
                or ref_type == df.general_ref_type.CONTAINED_IN_ITEM then
                unit.general_refs:erase(i)
            end
        end
    end)
    
    if not ok then return false, tostring(err) end
    return true
end

-- ===========================
-- Helper: Confiscate Stolen Item from Unit
-- ===========================

function confiscateStolenItem(unit, crime)
    local confiscated = {}
    local ok, err = pcall(function()
        if not crime or crime.item_id == -1 then return end
        local target_item_id = crime.item_id
        
        -- Search unit inventory for the stolen item
        for i = #unit.inventory - 1, 0, -1 do
            local inv_item = unit.inventory[i]
            if inv_item and inv_item.item and inv_item.item.id == target_item_id then
                local item = inv_item.item
                local item_name = dfhack.items.getDescription(item, 0, true)
                
                -- Drop item on the ground at unit's current position
                if dfhack.items.moveToGround(item, unit.pos) then
                    -- Mark as forbidden so dwarves don't immediately grab it during chaos
                    item.flags.forbid = false
                    item.flags.dump = false
                    table.insert(confiscated, item_name)
                end
                break
            end
        end
        
        -- Also check if the unit is carrying the item via general_refs (artifact holder)
        if #confiscated == 0 then
            for i = #unit.general_refs - 1, 0, -1 do
                local ref = unit.general_refs[i]
                if df.general_ref_contains_itemst:is_instance(ref) and ref.item_id == target_item_id then
                    local item = df.item.find(ref.item_id)
                    if item then
                        local item_name = dfhack.items.getDescription(item, 0, true)
                        if dfhack.items.moveToGround(item, unit.pos) then
                            item.flags.forbid = false
                            table.insert(confiscated, item_name)
                        end
                    end
                    break
                end
            end
        end
    end)
    
    if not ok then
        dfhack.printerr("CI-HQ: Error confiscating item: " .. tostring(err))
    end
    return confiscated
end

-- ===========================
-- Helper: Create Interrogation Job
-- ===========================

function tryCreateInterrogationJob(suspect_unit)
    local guard = findCaptainOfGuard()
    if not guard then
        return false, "No Captain of the Guard assigned."
    end
    
    if guard.id == suspect_unit.id then
        return false, "The Captain of the Guard cannot interrogate themselves."
    end
    
    -- Don't interrupt if the Captain is already busy
    if guard.job.current_job then
        return false, "Captain is busy (" .. tostring(df.job_type[guard.job.current_job.job_type]) .. ")"
    end
    
    local ok, err = pcall(function()
        local job = df.job:new()
        job.job_type = df.job_type.InterrogateSubject
        
        -- Set position to suspect's location
        job.pos.x = suspect_unit.pos.x
        job.pos.y = suspect_unit.pos.y
        job.pos.z = suspect_unit.pos.z
        
        -- Link target suspect (the person being interrogated)
        local target_ref = df.general_ref_unit_interrogateest:new()
        target_ref.unit_id = suspect_unit.id
        job.general_refs:insert('#', target_ref)
        
        -- InterrogateSubject jobs live strictly on the unit, do not linkIntoWorld
        local worker_ref = df.general_ref_unit_workerst:new()
        worker_ref.unit_id = guard.id
        job.general_refs:insert('#', worker_ref)
        
        guard.job.current_job = job
    end)
    
    if not ok then
        return false, tostring(err)
    end
    return true
end
local MONITOR_INTERVAL = 50 -- game ticks between checks (~2 seconds)
local CONFESSION_KNOCKOUT_TICKS = 1200 -- ~6-12 seconds depending on game speed; enough time to react

local function isParalyzeConfessorsEnabled()
    local ok, plugins_overlay = pcall(require, 'plugins.overlay')
    if ok and plugins_overlay and plugins_overlay.isOverlayEnabled then
        return plugins_overlay.isOverlayEnabled('gui/justice-hq.paralyze_confessors')
    end
    return false
end

local function paralyzeConfessor(unit)
    if not unit or not dfhack.units.isActive(unit) then return false end
    local ok = pcall(function()
        -- counters2.paralysis is a speed modifier, not a timer; unconsciousness
        -- is the engine's timed "cannot act" counter and reliably stops fleeing.
        unit.counters.unconscious = math.max(unit.counters.unconscious or 0, CONFESSION_KNOCKOUT_TICKS)
        -- NOSTUN creatures (undead, vampires, zombies) have unconsciousness zeroed
        -- by the engine each tick; webbing is the counter they still respect.
        if unit.uwss_add_caste_flag.NOSTUN then
            unit.counters.webbed = math.max(unit.counters.webbed or 0, CONFESSION_KNOCKOUT_TICKS)
        end
    end)
    return ok
end

-- ===========================
-- Helper: Fix Ghost Cases (Vanilla Bug)
-- ===========================
function fixGhostCases()
    if not df.global.world.crimes then return end
    local fixed_count = 0
    for _, crime in ipairs(df.global.world.crimes.all) do
        -- If it's an Open Case but the accused unit has left the map / been garbage collected
        if crime.flags.needs_trial and crime.accused ~= -1 then
            local accused_unit = df.unit.find(crime.accused)
            if not accused_unit or not dfhack.units.isActive(accused_unit) then
                crime.flags.needs_trial = false
                crime.flags.sentenced = true
                fixed_count = fixed_count + 1
            end
        end
    end
    if fixed_count > 0 then
        dfhack.color(COLOR_GREEN)
        dfhack.println("CI-HQ: Closed " .. fixed_count .. " case(s) whose convict left the map.")
        dfhack.color(COLOR_RESET)
    end
end

-- ===========================
-- Helper: Fog of War check
-- ===========================
local GLOBAL_CONFESSED_CACHE = {}
local GLOBAL_CONFESSED_CACHE_COUNT = -1

local function updateConfessedCache()
    if not df.global.world.status.interrogation_reports then return end
    local reports = df.global.world.status.interrogation_reports
    local num_reports = #reports
    
    if num_reports == GLOBAL_CONFESSED_CACHE_COUNT then return end
    
    GLOBAL_CONFESSED_CACHE = {}
    GLOBAL_CONFESSED_CACHE_COUNT = num_reports
    
    for i = 0, num_reports - 1 do
        local report = reports[i]
        if report then
            local hf_id = report.subject_hf
            if hf_id >= 0 and not GLOBAL_CONFESSED_CACHE[hf_id] then
                local ok, succ = pcall(function() return report.intcr.flags.successful end)
                local has_reveals = false
                pcall(function()
                    if #report.confessed_target_crime_id > 0 or #report.revealed_agreement_id > 0 then
                        has_reveals = true
                    end
                end)
                if has_reveals then
                    GLOBAL_CONFESSED_CACHE[hf_id] = true
                end
            end
        end
    end
end

function hasConfessedToIntrigue(hf_id)
    updateConfessedCache()
    return GLOBAL_CONFESSED_CACHE[hf_id] or false
end

-- ===========================
-- Helper: Get Intrigue Data from Historical Figure
-- Reads the ACTUAL Fort Mode espionage structures from hf.info.relationships.intrigues
-- ===========================
function getHfIntrigueData(hf, opt_no_armok_active)
    local data = {
        has_intrigues = false,
        plot_count = 0,
        counterintel_count = 0, -- Defensive counter-spy plots (not villain activity)
        actor_count = 0,
        plots = {},        -- list of {type, on_hold, actor_count}
        actors = {},       -- list of {hf_id, role, strategy}
        is_villain = false,
        no_armok_locked = false,
    }
    if not hf or not hf.info or not hf.info.relationships then return data end
    local intrigues = hf.info.relationships.intrigues
    if not intrigues then return data end

    data.has_intrigues = true
    
    local no_armok_active = false
    if opt_no_armok_active ~= nil then
        no_armok_active = opt_no_armok_active
    else
        pcall(function()
            no_armok_active = require('plugins.overlay').isOverlayEnabled('gui/justice-hq.no_armok')
        end)
    end
    
    if no_armok_active and not hasConfessedToIntrigue(hf.id) then
        data.no_armok_locked = true
        data.is_villain = false
        return data
    end

    -- Gather plots
    if intrigues.plots then
        for _, plot in ipairs(intrigues.plots) do
            if plot then
                local plot_type_name = df.intrigue_plot_type[plot.plot_type] or "Unknown"
                local actor_ids = {}
                if plot.plot_agreements then
                    for _, pa in ipairs(plot.plot_agreements) do
                        if pa then table.insert(actor_ids, pa.actor_id) end
                    end
                end
                
                table.insert(data.plots, {
                    type_name = plot_type_name,
                    on_hold = plot.flags.on_hold,
                    actor_ids = actor_ids,
                    parameter = plot.parameter or -1,
                    actor_nemesis_id = plot.actor_nemesis_id or -1,
                    agreement = plot.agreement or -1,
                    parent_plot = plot.parent_plot or -1,
                })
                -- Counterintelligence is a defensive plot (counter-spy ops defending your civ)
                -- Don't count it as villain activity
                if plot_type_name == "Counterintelligence" then
                    data.counterintel_count = data.counterintel_count + 1
                else
                    data.plot_count = data.plot_count + 1
                end
            end
        end
    end

    -- Gather intrigue actors (the villain's perspective on other people)
    if intrigues.intrigue then
        for _, actor in ipairs(intrigues.intrigue) do
            if actor then
                table.insert(data.actors, {
                    hf_1 = actor.hf_1,
                    hf_2 = actor.hf_2,
                    role_name = df.plot_role_type[actor.role] or "Unknown",
                    strategy_name = df.plot_strategy_type[actor.strategy] or "Unknown",
                    handle_actor_id = actor.handle_actor_id,
                    active_plot_ids = actor.active_plot_id,
                })
                data.actor_count = data.actor_count + 1
            end
        end
    end

    data.is_villain = (data.plot_count > 0 or data.actor_count > 0)
    return data
end

IntelReportScreen = defclass(IntelReportScreen, gui.FramedScreen)
IntelReportScreen.ATTRS = {
    frame_style = gui.FRAME_MEDIUM,
    frame_title = "Intel Report",
    frame_width = 85,
    frame_height = 35,
    frame_inset = 1,
    report_text = "",
}

function IntelReportScreen:init()
    self:addviews{
        widgets.WrappedLabel{
            frame = {t = 0, l = 0, r = 0, b = 2},
            text_to_wrap = self.report_text,
            auto_height = false,
            scroll_keys = {
                UP = -1, DOWN = 1,
                PAGE_UP = -10, PAGE_DOWN = 10,
            },
        },
        widgets.HotkeyLabel{
            frame = {b = 0, l = 0, w = 12},
            key = 'LEAVESCREEN',
            label = 'Close',
            on_activate = function() self:dismiss() end,
        },
        widgets.HotkeyLabel{
            frame = {b = 0, l = 15, w = 14},
            key = 'CUSTOM_CTRL_C',
            label = 'Copy',
            on_activate = self:callback('copyReport'),
        },
        widgets.HotkeyLabel{
            frame = {b = 0, l = 32, w = 11},
            key = 'CUSTOM_C',
            label = 'Export',
            on_activate = self:callback('exportReport'),
        },
    }
end

function IntelReportScreen:copyReport()
    local clipboard_text = self.report_text:gsub('\226\128\148', '--')
    dfhack.internal.setClipboardTextCp437Multiline(clipboard_text)
    cihq_announce("CI-HQ: Intel Report copied to clipboard.", COLOR_LIGHTGREEN, true)
end

function IntelReportScreen:exportReport()
    local export_path = dfhack.getHackPath() .. '/ci-hq-report.txt'
    local f = io.open(export_path, 'wb')
    if f then
        f:write('\239\187\191')
        f:write(self.report_text)
        f:close()
        cihq_announce("CI-HQ: Report exported to " .. export_path, COLOR_LIGHTGREEN, true)
    else
        cihq_announce("CI-HQ: Could not export report.", COLOR_RED, true)
    end
end

function IntelReportScreen:onInput(keys)
    if keys.LEAVESCREEN or keys._MOUSE_R then
        self:dismiss()
        return true
    end
    self.super.onInput(self, keys)
end

local function getUnitCategoryAndOrg(unit)
    local category = 'citizen'
    if dfhack.units.isCitizen(unit) then
        category = 'citizen'
    elseif dfhack.units.isResident(unit) then
        category = 'resident'
    else
        -- It's a visitor. Is it local or foreign?
        if unit.civ_id == df.global.plotinfo.civ_id then
            category = 'visitor_local'
        else
            category = 'visitor_foreign'
        end
    end

    -- Check criminal organization
    local is_criminal_org = false
    pcall(function()
        local hf = df.historical_figure.find(unit.hist_figure_id)
        if hf and hf.entity_links then
            for _, link in ipairs(hf.entity_links) do
                local ent = df.historical_entity.find(link.target)
                if ent and ent.type == df.historical_entity_type.Outcast then
                    is_criminal_org = true
                    break
                end
            end
        end
    end)
    return category, is_criminal_org
end

local function wrapInCard(text_arr, width, color)
    local new_arr = {}
    for _, token in ipairs(text_arr) do
        table.insert(new_arr, token)
    end
    table.insert(new_arr, {text = string.rep(string.char(196), width), pen = COLOR_DARKGREY})
    table.insert(new_arr, NEWLINE)
    return new_arr
end

JusticeHQ = defclass(JusticeHQ, gui.ZScreen)
JusticeHQ.ATTRS = {
    focus_path = 'justice-hq',
    pass_movement_keys = false,
    pass_mouse_clicks = false,
}

function JusticeHQ:init()
    fixGhostCases()
    self.filter_level = PERSISTENT_UI.filter_level or 1
    self.case_filter_level = PERSISTENT_UI.case_filter_level or 1
    self.convict_filter_level = PERSISTENT_UI.convict_filter_level or 1
    self.suspects = self:gatherSuspects(self.filter_level == 6)
    self.selected_suspect = nil
    GLOBAL_SELECTED_SUSPECT_ID = nil
    self.init_complete = false
    
    if GLOBAL_SELECTED_SUSPECT_ID then
        for _, s in ipairs(self.suspects) do
            if s.unit.id == GLOBAL_SELECTED_SUSPECT_ID then
                self.selected_suspect = s
                break
            end
        end
        if not self.selected_suspect then
            local u = df.unit.find(GLOBAL_SELECTED_SUSPECT_ID)
            if u and not dfhack.units.isDead(u) and dfhack.units.isActive(u) then
                local race_name = "unknown"
                pcall(function()
                    local raw = df.creature_raw.find(u.race)
                    if raw then race_name = raw.name[0] end
                end)
                local gender = ""
                if u.sex == 0 then gender = string.char(12)
                elseif u.sex == 1 then gender = string.char(11)
                end
                local full_name = dfhack.units.getReadableName(u)
                local first_name = full_name:match("^(%S+)") or full_name
                
                local c_category, c_is_criminal_org = getUnitCategoryAndOrg(u)
                local s = {
                    unit = u,
                    category = c_category,
                    is_criminal_org = c_is_criminal_org,
                    name = full_name,
                    first_name = first_name,
                    short_name = first_name .. " (" .. race_name .. ")",
                    prof = dfhack.units.getProfessionName(u),
                    race = race_name,
                    gender = gender,
                    threat = "Low",
                    reason_lines = {"Not an active threat."},
                    crime_data = getUnitCrimeData(u)
                }
                table.insert(self.suspects, s)
                self.selected_suspect = s
            end
        end
    end

    self:addviews{
        widgets.Window{
            frame = {w = 110, h = 50},
            frame_title = CIHQ_SHOW_VERSION and ('Counter-Intelligence HQ  v' .. CIHQ_DISPLAY_VERSION) or 'Counter-Intelligence HQ',
            resizable = true,
            subviews = {
                -- Tab Bar
                widgets.TabBar{
                    frame = {t = 0, l = 0},
                    labels = {'Suspects', 'Cases', 'Warrants', 'Prisoners', 'Network', 'Dossier', 'Intel'},
                    on_select = function(idx)
                        PERSISTENT_UI.active_tab = idx
                        self.subviews.pages:setSelected(idx)
                        self:rebuildActiveTab()
                    end,
                    get_cur_page = function()
                        return self.subviews.pages:getSelected()
                    end,
                    key = 'CUSTOM_CTRL_T',
                },
                -- Pages
                widgets.Pages{
                    view_id = 'pages',
                    frame = {t = 3, l = 0, r = 0, b = 5},
                    subviews = {
                        -- PAGE 1: Suspect List (FilteredList, cards)
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Ranked Suspects',
                            subviews = {
                                widgets.FilteredList{
                                    view_id = 'suspect_list',
                                    frame = {t = 0, l = 0, r = 0, b = 0},
                                    row_height = 6,
                                    choices = self:buildChoices(),
                                    edit_on_change = function(text) PERSISTENT_UI.search_text[1] = text end,
                                    on_select = self:callback('onSelectSuspect'),
                                    on_submit = self:callback('onOpenCaseFile'),
                                },
                            },
                        },
                        -- PAGE 2: Fortress Cases (FilteredList, cards)
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Fortress Cases',
                            subviews = {
                                widgets.Label{
                                    frame = {t = 0, l = 1, r = 1, h = 1},
                                    text = {{text = 'Select a case and press Enter for the dossier. The actions below use i, p, and k.', pen = COLOR_DARKGREY}},
                                },
                                widgets.FilteredList{
                                    view_id = 'cases_list',
                                    frame = {t = 1, l = 0, r = 0, b = 0},
                                    row_height = 5,
                                    choices = self:buildCaseChoices(),
                                    edit_on_change = function(text) PERSISTENT_UI.search_text[2] = text end,
                                    on_select = self:callback('onSelectCase'),
                                    on_submit = self:callback('onSubmitCase'),
                                },
                            },
                        },
                        -- PAGE 3: Warrants (FilteredList, cards)
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Pending Warrants',
                            subviews = {
                                widgets.FilteredList{
                                    view_id = 'warrants_list',
                                    frame = {t = 0, l = 0, r = 0, b = 0},
                                    row_height = 4,
                                    choices = self:buildWarrantsChoices(),
                                    edit_on_change = function(text) PERSISTENT_UI.search_text[3] = text end,
                                    on_select = self:callback('onSelectWarrant'),
                                    on_submit = self:callback('onSubmitWarrant'),
                                },
                            },
                        },
                        -- PAGE 4: Active Prisoners (FilteredList, cards)
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Active Prisoners',
                            subviews = {
                                widgets.FilteredList{
                                    view_id = 'convicts_list',
                                    frame = {t = 0, l = 0, r = 0, b = 0},
                                    row_height = 4,
                                    choices = self:buildConvictChoices(),
                                    edit_on_change = function(text) PERSISTENT_UI.search_text[4] = text end,
                                    on_select = self:callback('onSelectConvict'),
                                    on_submit = self:callback('onSubmitConvict'),
                                },
                            },
                        },
                        -- PAGE 5: Network Map (grouped list)
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Villain Networks & Cells',
                            subviews = {
                                widgets.Label{
                                    view_id = 'network_guidance',
                                    frame = {t = 0, l = 1, r = 1, h = 2},
                                    text = {{text = 'Select an actor and press Enter for the dossier, or use the actions below.', pen = COLOR_DARKGREY}},
                                    auto_height = false,
                                },
                                widgets.List{
                                    view_id = 'network_list',
                                    frame = {t = 2, l = 0, r = 0, b = 0},
                                    choices = self:buildNetworkChoices(),
                                    on_select = self:callback('onSelectNetwork'),
                                    on_submit = self:callback('onSubmitNetwork'),
                                },
                            },
                        },
                        -- PAGE 6: Case File (Profile)
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Case File',
                            subviews = {
                                widgets.Label{
                                    view_id = 'case_file',
                                    frame = {t = 0, l = 1, r = 1},
                                    text = {{text = 'Select a suspect to view their dossier.', pen = COLOR_GREY}},
                                    auto_height = false,
                                },
                            },
                        },
                        -- PAGE 7: Intel Reports
                        widgets.Panel{
                            frame = {t = 0, l = 0, r = 0, b = 0},
                            frame_style = gui.FRAME_INTERIOR,
                            frame_title = 'Intel Reports',
                            subviews = {
                                widgets.FilteredList{
                                    view_id = 'intel_list',
                                    frame = {t = 0, l = 0, r = 0, b = 0},
                                    row_height = 6,
                                    choices = {},
                                    edit_on_change = function(text) PERSISTENT_UI.search_text[7] = text end,
                                    on_submit = self:callback('onSubmitIntelReport'),
                                },
                            },
                        },
                    },
                },
                -- Bottom Controls
                widgets.Panel{
                    frame = {b = 0, l = 0, r = 0, h = 5},
                    frame_background = gui.CLEAR_PEN,
                    frame_style = gui.FRAME_MEDIUM,
                    subviews = {
                        widgets.CycleHotkeyLabel{
                            view_id = 'filter_cycle',
                            frame = {l = 0, t = 0, w = 31, h = 1},
                            key = 'CUSTOM_CTRL_F',
                            label = 'Show:',
                            options = {
                                {label = 'High threats', value = 1, pen = COLOR_RED},
                                {label = 'High + Medium', value = 2, pen = COLOR_YELLOW},
                                {label = 'All + Detained', value = 3, pen = COLOR_CYAN},
                                {label = 'Everyone', value = 4, pen = COLOR_GREEN},
                                {label = 'Convictable', value = 5, pen = COLOR_LIGHTMAGENTA},
                                {label = 'All Citizens', value = 6, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.filter_level or 1,
                            on_change = self:callback('onFilterChange'),
                            visible = function() return self.subviews.pages:getSelected() == 1 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'cases_filter_cycle',
                            frame = {l = 0, t = 0, w = 31, h = 1},
                            key = 'CUSTOM_CTRL_F',
                            label = 'Show:',
                            options = {
                                {label = 'Open Cases', value = 1, pen = COLOR_LIGHTRED},
                                {label = 'Cold Cases', value = 2, pen = COLOR_CYAN},
                                {label = 'Closed Cases', value = 3, pen = COLOR_DARKGREY},
                                {label = 'All Cases', value = 4, pen = COLOR_GREEN},
                            },
                            initial_option = PERSISTENT_UI.case_filter_level or 1,
                            on_change = self:callback('onCasesFilterChange'),
                            visible = function() return self.subviews.pages:getSelected() == 2 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'convicts_filter',
                            frame = {l = 0, t = 0, w = 38, h = 1},
                            key = 'CUSTOM_CTRL_F',
                            label = 'Show:',
                            options = {
                                {label = 'All Sentences', value = 1, pen = COLOR_WHITE},
                                {label = 'Prison Only', value = 2, pen = COLOR_CYAN},
                                {label = 'Beatings / Executions', value = 3, pen = COLOR_LIGHTRED},
                            },
                            initial_option = PERSISTENT_UI.convict_filter_level or 1,
                            on_change = self:callback('onConvictsFilterChange'),
                            visible = function() return self.subviews.pages:getSelected() == 4 end,
                        },
                        -- SORTS
                        widgets.CycleHotkeyLabel{
                            view_id = 'suspect_sort',
                            frame = {l = 32, t = 0, w = 30, h = 1},
                            key = 'CUSTOM_CTRL_S',
                            label = 'Sort:',
                            options = {
                                {label = 'Threat Level', value = 1, pen = COLOR_WHITE},
                                {label = 'Name', value = 2, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.suspect_sort or 1,
                            on_change = self:callback('onFilterChange'),
                            visible = function() return self.subviews.pages:getSelected() == 1 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'hide_convicts',
                            frame = {l = 62, t = 0, w = 30, h = 1},
                            key = 'CUSTOM_CTRL_H',
                            label = 'Hide jailed:',
                            options = {
                                {label = 'Off', value = false, pen = COLOR_WHITE},
                                {label = 'On', value = true, pen = COLOR_LIGHTGREEN},
                            },
                            initial_option = PERSISTENT_UI.hide_convicts,
                            on_change = function(val)
                                PERSISTENT_UI.hide_convicts = val
                                self:onFilterChange()
                            end,
                            visible = function() return self.subviews.pages:getSelected() == 1 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'cases_sort',
                            frame = {l = 32, t = 0, w = 30, h = 1},
                            key = 'CUSTOM_CTRL_S',
                            label = 'Sort:',
                            options = {
                                {label = 'Newest Cases', value = 1, pen = COLOR_WHITE},
                                {label = 'Crime Type', value = 2, pen = COLOR_WHITE},
                                {label = 'Accused Name', value = 3, pen = COLOR_WHITE},
                                {label = 'Victim Name', value = 4, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.cases_sort or 1,
                            on_change = self:callback('onCasesFilterChange'),
                            visible = function() return self.subviews.pages:getSelected() == 2 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'convicts_sort',
                            frame = {l = 39, t = 0, w = 26, h = 1},
                            key = 'CUSTOM_CTRL_S',
                            label = 'Sort:',
                            options = {
                                {label = 'Time Left', value = 1, pen = COLOR_WHITE},
                                {label = 'Name', value = 2, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.convicts_sort or 1,
                            on_change = self:callback('onConvictsFilterChange'),
                            visible = function() return self.subviews.pages:getSelected() == 4 end,
                        },
                        -- Network filter
                        widgets.CycleHotkeyLabel{
                            view_id = 'network_filter_cycle',
                            frame = {l = 0, t = 0, w = 33, h = 1},
                            key = 'CUSTOM_CTRL_F',
                            label = 'Show:',
                            options = {
                                {label = 'Active Plots Only', value = 1, pen = COLOR_WHITE},
                                {label = 'Large Networks', value = 2, pen = COLOR_WHITE},
                                {label = 'All Networks', value = 3, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.network_filter or 1,
                            on_change = function(val)
                                PERSISTENT_UI.network_filter = val
                                self:rebuildActiveTab()
                            end,
                            visible = function() return self.subviews.pages:getSelected() == 5 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'network_sort_cycle',
                            frame = {l = 34, t = 0, w = 30, h = 1},
                            key = 'CUSTOM_CTRL_S',
                            label = 'Sort:',
                            options = {
                                {label = 'Network Size', value = 1, pen = COLOR_WHITE},
                                {label = 'Mastermind Name', value = 2, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.network_sort or 1,
                            on_change = function(val)
                                PERSISTENT_UI.network_sort = val
                                self:rebuildActiveTab()
                            end,
                            visible = function() return self.subviews.pages:getSelected() == 5 end,
                        },
                        -- Intel Reports filter
                        widgets.CycleHotkeyLabel{
                            view_id = 'intel_filter_cycle',
                            frame = {l = 0, t = 0, w = 35, h = 1},
                            key = 'CUSTOM_CTRL_F',
                            label = 'Show:',
                            options = {
                                {label = 'Actionable Intel', value = 1, pen = COLOR_RED},
                                {label = 'New Confessions', value = 2, pen = COLOR_YELLOW},
                                {label = 'Refused / No Info', value = 3, pen = COLOR_DARKGREY},
                                {label = 'All Reports', value = 4, pen = COLOR_GREEN},
                            },
                            initial_option = PERSISTENT_UI.intel_filter_level or 1,
                            on_change = function(val)
                                PERSISTENT_UI.intel_filter_level = val
                                self:rebuildActiveTab()
                            end,
                            visible = function() return self.subviews.pages:getSelected() == 7 end,
                        },
                        widgets.CycleHotkeyLabel{
                            view_id = 'intel_sort_cycle',
                            frame = {l = 36, t = 0, w = 30, h = 1},
                            key = 'CUSTOM_CTRL_S',
                            label = 'Sort:',
                            options = {
                                {label = 'Newest First', value = 1, pen = COLOR_WHITE},
                                {label = 'Oldest First', value = 2, pen = COLOR_WHITE},
                                {label = 'Subject Name', value = 3, pen = COLOR_WHITE},
                                {label = 'Officer Name', value = 4, pen = COLOR_WHITE},
                                {label = 'Most Intel', value = 5, pen = COLOR_WHITE},
                            },
                            initial_option = PERSISTENT_UI.intel_sort or 1,
                            on_change = function(val)
                                PERSISTENT_UI.intel_sort = val
                                self:rebuildActiveTab()
                            end,
                            visible = function() return self.subviews.pages:getSelected() == 7 end,
                        },
                        -- ACTIONS
                        widgets.HotkeyLabel{
                            frame = {l = 0, t = 1, w = 15},
                            key = 'CUSTOM_I',
                            label = 'Interrogate',
                            text_pen = COLOR_LIGHTGREEN,
                            disabled_pen = COLOR_DARKGREY,
                            disabled = false,
                            visible = function()
                                if self.selected_suspect and self.selected_suspect.unit then
                                    local watch = interrogation_watchlist[self.selected_suspect.unit.id]
                                    return not watch or (watch.status ~= 'active' and watch.status ~= 'dispatched')
                                end
                                return true
                            end,
                            on_activate = self:callback('onInterrogate'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 0, t = 1, w = 15},
                            key = 'CUSTOM_I',
                            label = 'Cancel',
                            text_pen = COLOR_YELLOW,
                            visible = function()
                                if self.selected_suspect and self.selected_suspect.unit then
                                    local watch = interrogation_watchlist[self.selected_suspect.unit.id]
                                    return watch and (watch.status == 'active' or watch.status == 'dispatched')
                                end
                                return false
                            end,
                            on_activate = self:callback('onInterrogate'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 0, t = 2, w = 15},
                            key = 'SELECT',
                            label = 'Convict',
                            text_pen = COLOR_LIGHTRED,
                            visible = function()
                                return self.selected_suspect and isConvictable(self.selected_suspect)
                            end,
                            on_activate = self:callback('onConvict'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 16, t = 1, w = 11},
                            key = 'CUSTOM_P',
                            label = 'Pardon',
                            text_pen = COLOR_LIGHTCYAN,
                            visible = true,
                            on_activate = self:callback('onPardon'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 65, t = 0, w = 15},
                            key = 'CUSTOM_N',
                            label = 'Next POI',
                            visible = function() return self.subviews.pages:getSelected() == 5 and self.poi_total and self.poi_total > 1 end,
                            on_activate = function()
                                PERSISTENT_UI.poi_index = (PERSISTENT_UI.poi_index or 1) + 1
                                self:rebuildActiveTab()
                            end,
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 28, t = 1, w = 12},
                            key = 'CUSTOM_K',
                            label = 'Execute',
                            text_pen = COLOR_RED,
                            visible = function()
                                if self.selected_suspect and self.selected_suspect.unit then
                                    return execution_watchlist[self.selected_suspect.unit.id] == nil
                                end
                                return true
                            end,
                            on_activate = self:callback('onExecute'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 28, t = 1, w = 12},
                            key = 'CUSTOM_K',
                            label = 'Cancel',
                            text_pen = COLOR_YELLOW,
                            visible = function()
                                if self.selected_suspect and self.selected_suspect.unit then
                                    return execution_watchlist[self.selected_suspect.unit.id] ~= nil
                                end
                                return false
                            end,
                            on_activate = self:callback('onCancelExecute'),
                        },

                        widgets.HotkeyLabel{
                            frame = {l = 41, t = 1, w = 11},
                            key = 'CUSTOM_D',
                            label = 'Detain',
                            text_pen = COLOR_LIGHTMAGENTA,
                            visible = function()
                                if self.selected_suspect and self.selected_suspect.unit then
                                    return not (self.selected_suspect.unit.flags1.chained
                                        or self.selected_suspect.unit.flags1.caged)
                                end
                                return true
                            end,
                            on_activate = self:callback('onDetain'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 41, t = 1, w = 12},
                            key = 'CUSTOM_U',
                            label = 'Release',
                            text_pen = COLOR_LIGHTGREEN,
                            visible = function()
                                if self.selected_suspect and self.selected_suspect.unit then
                                    return self.selected_suspect.unit.flags1.chained
                                        or self.selected_suspect.unit.flags1.caged
                                end
                                return false
                            end,
                            on_activate = self:callback('onRelease'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 53, t = 1, w = 11},
                            key = 'CUSTOM_C',
                            label = 'Export',
                            text_pen = COLOR_GREY,
                            visible = true,
                            on_activate = self:callback('exportTabToFile'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 65, t = 1, w = 15},
                            key = 'CUSTOM_CTRL_C',
                            label = 'Copy',
                            text_pen = COLOR_GREY,
                            visible = true,
                            on_activate = self:callback('copyTabToClipboard'),
                        },
                        widgets.HotkeyLabel{
                            frame = {l = 81, t = 1, w = 12},
                            key = 'CUSTOM_R',
                            label = 'Refresh',
                            text_pen = COLOR_CYAN,
                            visible = true,
                            on_activate = self:callback('onRefresh'),
                        },
                    },
                },
            },
        },
    }
    
    self.subviews.pages:setSelected(PERSISTENT_UI.active_tab or 1)
    if PERSISTENT_UI.active_tab == 6 and self.selected_suspect then
        self:onOpenCaseFile(nil, {data = self.selected_suspect})
    else
        self:rebuildActiveTab()
    end
    self.init_complete = true
    
    -- Inject "Search:" label into all FilteredLists to make them discoverable
    for _, list_id in ipairs({'suspect_list', 'cases_list', 'warrants_list', 'convicts_list', 'network_list', 'intel_list'}) do
        local list = self.subviews[list_id]
        if list and list.edit then
            list.edit.frame.l = 9
            list:addviews{
                require('gui.widgets').Label{
                    frame = {t = 0, l = 1},
                    text = {{text = "Search:", pen = COLOR_LIGHTCYAN}}
                }
            }
        end
    end
end

-- ===========================
-- Evidence Scoring
-- ===========================

local function getCategoryBadge(category)
    local badge = string.upper(category or "")
    local color = COLOR_DARKGREY
    if category == 'visitor_foreign' then color = COLOR_LIGHTCYAN
    elseif category == 'visitor_local' then color = COLOR_CYAN
    elseif category == 'resident' then color = COLOR_CYAN end
    return badge, color
end

function getCrimeName(mode)
    -- Try the enum first (most accurate)
    local raw = df.crime_type and df.crime_type[mode]
    if raw then
        -- Provide readable names for common crime types
        local readable = {
            ProductionOrderViolation = "Production Mandate Violation",
            ExportViolation = "Export Mandate Violation",
            JobOrderViolation = "Job Order Violation",
            ConspiracyToSlowLabor = "Conspiracy to Slow Labor",
            DisorderlyBehavior = "Disorderly Conduct",
            BuildingDestruction = "Building Destruction",
            BloodDrinking = "Blood Drinking",
            AttemptedMurder = "Attempted Murder",
            AttemptedKidnapping = "Attempted Kidnapping",
            AttemptedTheft = "Attempted Theft",
            Treason = "Treason / Artifact Theft",
        }
        return readable[raw] or raw
    end
    
    return "Unknown Crime (Type " .. tostring(mode) .. ")"
end

-- DF's fortress-mode plots are infiltration, corruption of officials, and artifact
-- theft. Network-building plots are only steps toward those; world-level plots
-- resolve off-screen. Only direct plots should drive the threat level.
local PLOT_TIER = {
    Acquire_Artifact = 'direct',
    Infiltrate_Society = 'direct',
    Grow_Corruption_Network = 'corruption',
    Frame_Actor = 'potential',
    Corruptly_Punish_Actor = 'potential',
    Corrupt_Actors_Government = 'potential',
    Grow_Asset_Network = 'support',
    Attain_Rank = 'support',
    Grow_Funding_Network = 'support',
    Assassinate_Actor = 'world',
    Kidnap_Actor = 'world',
    Direct_War_To_Actor = 'world',
    Sabotage_Actor = 'world',
    Counterintelligence = 'defensive',
    Become_Immortal = 'world',
    Undead_World_Conquest = 'world',
}

local PLOT_SCORE = {
    -- Direct fortress threats; refined by target checks below
    Acquire_Artifact = 120,
    Infiltrate_Society = 60,
    -- Corruption / potential (needs a target check to become direct)
    Grow_Corruption_Network = 15,
    Frame_Actor = 10,
    Corruptly_Punish_Actor = 8,
    Corrupt_Actors_Government = 8,
    -- Network building (not a direct threat by itself)
    Grow_Asset_Network = 3,
    Attain_Rank = 4,
    Grow_Funding_Network = 2,
    -- World-level / defensive
    Assassinate_Actor = 2,
    Kidnap_Actor = 2,
    Direct_War_To_Actor = 2,
    Sabotage_Actor = 2,
    Counterintelligence = 0,
    Become_Immortal = 2,
    Undead_World_Conquest = 2,
}

local PLOT_DESC = {
    Acquire_Artifact = "Plans to steal an artifact. It matters only if the artifact is here.",
    Infiltrate_Society = "Plants agents in a government. It matters if the government is yours.",
    Grow_Corruption_Network = "Plans to recruit officials through bribery and blackmail. It matters if they are your nobles.",
    Grow_Asset_Network = "Recruits agents for the network.",
    Attain_Rank = "Wants a title or office.",
    Frame_Actor = "Plants false evidence. Can target your dwarves.",
    Corruptly_Punish_Actor = "Uses office to punish someone. Can target your dwarves.",
    Corrupt_Actors_Government = "Corrupts a government. Check whose.",
    Grow_Funding_Network = "Raises money for the network.",
    Assassinate_Actor = "World-level assassination. It does not play out in the fort.",
    Kidnap_Actor = "World-level abduction. It does not play out in the fort.",
    Direct_War_To_Actor = "World-level war plot. It does not affect fort defense.",
    Sabotage_Actor = "World-level sabotage. It does not destroy fort buildings.",
    Counterintelligence = "Counter-spy work. Defensive, not an attack.",
    Become_Immortal = "Seeks immortality. No direct effect on the fort.",
    Undead_World_Conquest = "Builds an undead army. A world-level threat.",
}

local PLOT_COLOR = {
    Acquire_Artifact = COLOR_LIGHTRED,
    Infiltrate_Society = COLOR_LIGHTMAGENTA,
    Grow_Corruption_Network = COLOR_YELLOW,
    Grow_Asset_Network = COLOR_BROWN,
    Attain_Rank = COLOR_BROWN,
    Frame_Actor = COLOR_YELLOW,
    Corruptly_Punish_Actor = COLOR_YELLOW,
    Corrupt_Actors_Government = COLOR_YELLOW,
    Grow_Funding_Network = COLOR_BROWN,
    Assassinate_Actor = COLOR_DARKGREY,
    Kidnap_Actor = COLOR_DARKGREY,
    Direct_War_To_Actor = COLOR_DARKGREY,
    Sabotage_Actor = COLOR_DARKGREY,
    Counterintelligence = COLOR_DARKGREY,
    Become_Immortal = COLOR_DARKGREY,
    Undead_World_Conquest = COLOR_DARKGREY,
}

local function getArtifactDetails(plot_param, player_site)
    local art_name = "unknown artifact"
    local at_our_site = false
    
    pcall(function()
        local artifact = df.artifact_record.find(plot_param)
        if not artifact then return end
        
        at_our_site = (artifact.site == player_site)
        local t_name = dfhack.translation.translateName(artifact.name, true)
        local u_name = dfhack.translation.translateName(artifact.name, false)
        
        if t_name ~= "" and u_name ~= "" and t_name ~= u_name then
            art_name = t_name .. " '" .. u_name .. "'"
        elseif t_name ~= "" then
            art_name = t_name
        elseif u_name ~= "" then
            art_name = u_name
        end
        
        local item = artifact.item or (artifact.item_id and artifact.item_id >= 0 and df.item.find(artifact.item_id))
        if item then
            art_name = art_name .. " (" .. dfhack.items.getDescription(item, 0, true) .. ")"
        end
    end)
    return art_name, at_our_site
end

local function plotTargetsFort(plot, player_site, player_entity)
    if plot.on_hold then return false end
    if plot.type_name == 'Acquire_Artifact' then
        local _, at_our_site = getArtifactDetails(plot.parameter, player_site)
        return at_our_site
    elseif plot.type_name == 'Infiltrate_Society' then
        local targets_us = false
        pcall(function()
            local target_ent = df.historical_entity.find(plot.parameter)
            if target_ent and target_ent.entity_links then
                for _, link in ipairs(target_ent.entity_links) do
                    if link.target == player_entity then
                        targets_us = true
                        break
                    end
                end
            end
        end)
        return targets_us
    end
    return false
end

function JusticeHQ:buildEvidence(s)
    local evidence = {}
    local score = 0

    -- 1. Intrigue perspective (Fort Mode espionage data)
    local hf = df.historical_figure.find(s.unit.hist_figure_id)
    local idata = hf and getHfIntrigueData(hf)
    local player_site = -1
    local player_entity = -1
    pcall(function() player_site = df.global.plotinfo.site_id end)
    pcall(function() player_entity = df.global.plotinfo.civ_id end)

    if hf then
        if idata and idata.is_villain then
            -- Score plots with tiered system
            for _, plot in ipairs(idata.plots) do
                local type_key = plot.type_name
                local tier = PLOT_TIER[type_key]
                local base_pts = PLOT_SCORE[type_key] or 10
                local desc = PLOT_DESC[type_key] or "Unknown plot type."
                local color = PLOT_COLOR[type_key] or COLOR_YELLOW
                local label_prefix = "Active plot: "
                if tier == 'support' then
                    label_prefix = "Network activity: "
                elseif tier == 'corruption' then
                    label_prefix = "Corruption plot: "
                elseif tier == 'potential' then
                    label_prefix = "Potential plot: "
                elseif tier == 'world' then
                    label_prefix = "World plot: "
                elseif tier == 'defensive' then
                    label_prefix = "Defensive plot: "
                end

                if plot.on_hold then
                    -- On-hold plots get reduced scoring
                    base_pts = math.max(math.floor(base_pts * 0.2), 5)
                    label_prefix = "Plot on hold: "
                    color = COLOR_DARKGREY
                end

                local op_notes = {}
                local targets_fort = false
                -- Tier 1 verification: Acquire_Artifact — check if artifact is at our site
                if type_key == "Acquire_Artifact" and plot.parameter >= 0 and not plot.on_hold then
                    local art_name, at_our_site = getArtifactDetails(plot.parameter, player_site)
                    targets_fort = at_our_site
                    
                    if at_our_site then
                        base_pts = 120
                        desc = "After '" .. art_name .. "', which is in your fort. Stop it before it leaves."
                        color = COLOR_LIGHTRED
                        table.insert(op_notes, "Direct Threat: Targeting an artifact currently at your fortress.")
                    else
                        base_pts = 30
                        desc = "After '" .. art_name .. "', which is somewhere else. Not a threat to the fort."
                        color = COLOR_GREY
                        label_prefix = "External plot: "
                    end
                end

                -- Tier 1 verification: Infiltrate_Society — check if targeting our site government
                if type_key == "Infiltrate_Society" and plot.parameter >= 0 and not plot.on_hold then
                    local targets_us = false
                    local ent_name = "unknown"
                    pcall(function()
                        local target_ent = df.historical_entity.find(plot.parameter)
                        if target_ent then
                            pcall(function() ent_name = dfhack.translation.translateName(target_ent.name, true) end)
                            if target_ent.entity_links then
                                for _, link in ipairs(target_ent.entity_links) do
                                    if link.target == player_entity then
                                        targets_us = true
                                        break
                                    end
                                end
                            end
                        end
                    end)
                    targets_fort = targets_us
                    if targets_us then
                        base_pts = 60
                        desc = "Has agents inside '" .. ent_name .. "', your site government."
                        color = COLOR_LIGHTMAGENTA
                    else
                        base_pts = 15
                        desc = "Plants agents in '" .. ent_name .. "', another government."
                        color = COLOR_GREY
                        label_prefix = "External plot: "
                    end
                end

                -- Context bonuses only for plots that can threaten the fort
                local context_bonus = 0
                if not plot.on_hold and (tier == 'corruption' or tier == 'potential'
                    or (tier == 'direct' and targets_fort)) then
                    if plot.actor_nemesis_id > 0 then
                        context_bonus = context_bonus + 20
                        local agent_name = "an operative"
                        pcall(function()
                            local nem = df.nemesis_record.find(plot.actor_nemesis_id)
                            if nem and nem.figure then
                                local translated = dfhack.translation.translateName(nem.figure.name, true)
                                if translated ~= "" then agent_name = "'" .. translated .. "'" end
                            end
                        end)
                        table.insert(op_notes, "Operative Deployed: " .. agent_name .. " is actively executing this plot.")
                    end
                    if plot.agreement > 0 then
                        context_bonus = context_bonus + 15
                        table.insert(op_notes, "Deal Finalized: A concrete agreement is in place.")
                    end
                    if plot.parent_plot > 0 then
                        context_bonus = context_bonus + 10
                        table.insert(op_notes, "Conspiracy Chain: Linked to a larger master operation.")
                    end
                end

                local pts = base_pts + context_bonus
                score = score + pts
                
                table.insert(evidence, {
                    text = label_prefix .. plot.type_name:gsub("_", " "),
                    detail = desc,
                    op_notes = op_notes,
                    pts = pts, color = color,
                })
            end
            -- Score network size
            if idata.actor_count > 0 then
                local pts = math.min(idata.actor_count * 3, 15)
                score = score + pts
                table.insert(evidence, {
                    text = "Runs a network of " .. idata.actor_count .. " agents",
                    detail = "A network, not an attack.",
                    op_notes = {},
                    pts = pts, color = COLOR_BROWN,
                })
            end
        end
    end

    -- 2. Crime accusations
    if s.crime_data and s.crime_data.times_accused > 0 then
        for _, crime in ipairs(s.crime_data.crimes_list) do
            local crime_name = getCrimeName(crime.mode)
            local pts = 0
            local color = COLOR_YELLOW
            local status_text = ""
            
            -- High severity crimes
            if crime_name == "Murder" or crime_name == "Treason" or crime_name == "Espionage" or crime_name == "Theft" then
                pts = 50
                color = COLOR_LIGHTRED
            else
                -- Vandalism, Production Order, etc.
                pts = 5
                color = COLOR_YELLOW
            end
            
            -- Case Status Modifiers
            if crime.flags.sentenced then
                status_text = " [Closed/Sentenced]"
                pts = 0
                color = COLOR_DARKGREY
            elseif crime.flags.needs_trial then
                status_text = " [Open Case]"
                pts = pts + 50
                color = COLOR_LIGHTRED
            elseif crime.flags.discovered then
                status_text = " [Cold Case]"
                pts = pts + 20
            end
            
            score = score + pts
            local detail = nil
            if crime.flags.needs_trial then
                detail = "Open case. They are a suspect."
            elseif crime.flags.sentenced then
                detail = "Case closed. The sentence is being served or already done."
            end
            table.insert(evidence, {
                text = crime_name .. status_text,
                detail = detail,
                pts = pts, color = color,
            })
        end
    end
    if s.crime_data and s.crime_data.times_convicted > 0 then
        local pts = s.crime_data.times_convicted * 5
        score = score + pts
        local crime_word = s.crime_data.times_convicted == 1 and "crime" or "crimes"
        table.insert(evidence, {
            text = "Convicted of " .. s.crime_data.times_convicted .. " " .. crime_word,
            pts = pts, color = COLOR_LIGHTRED,
        })
    end

    -- 3. Non-citizen & Organization status
    if s.is_criminal_org then
        local pts = 30
        score = score + pts
        table.insert(evidence, {
            text = "Member of a criminal group",
            detail = "Confirmed member of a criminal or bandit group.",
            pts = pts, color = COLOR_LIGHTRED,
        })
    end

    if s.category == 'visitor_foreign' then
        local pts = 15
        score = score + pts
        table.insert(evidence, {
            text = "Foreign visitor",
            detail = "From another civilization.",
            pts = pts, color = COLOR_LIGHTCYAN,
        })
    elseif s.category == 'visitor_local' then
        local pts = 5
        score = score + pts
        table.insert(evidence, {
            text = "Local visitor",
            detail = "From your civilization.",
            pts = pts, color = COLOR_CYAN,
        })
    elseif s.category == 'resident' then
        local pts = 5
        score = score + pts
        table.insert(evidence, {
            text = "Resident",
            detail = "Long-term foreign resident. The justice system can handle them.",
            pts = pts, color = COLOR_CYAN,
        })
    end

    -- 4. Risky profession
    local risky_profs = {THIEF=true, MASTER_THIEF=true, CRIMINAL=true}
    pcall(function()
        local prof_name = df.profession[s.unit.profession]
        if prof_name and risky_profs[prof_name] then
            local pts = 20
            score = score + pts
            table.insert(evidence, {
                text = "Risky profession: " .. s.prof,
                pts = pts, color = COLOR_LIGHTRED,
            })
        end
    end)

    -- ===========================
    -- MITIGATING FACTORS (negative points)
    -- ===========================

    -- 5. Long-term resident / citizen loyalty (Elder Citizen)
    if s.category == 'citizen' then
        local age = 0
        pcall(function()
            if s.unit.birth_year > 0 then
                age = df.global.cur_year - s.unit.birth_year
            end
        end)
        if age > 100 then
            local pts = -15
            score = score + pts
            table.insert(evidence, {
                text = "Elder Citizen (" .. age .. " years old)",
                pts = pts, color = COLOR_GREEN,
            })
        end
    end

    -- 6. No active plots (intrigue perspective exists but all plots on hold or none)
    if idata then
        if idata.has_intrigues and idata.plot_count == 0 and idata.actor_count == 0 then
            local pts = -20
            score = score + pts
            table.insert(evidence, {
                text = "No active plots detected",
                pts = pts, color = COLOR_GREEN,
            })
        end
    end

    -- 7. Custody status (reduces urgency)
    if s.crime_data then
        if s.crime_data.is_caged then
            local pts = -30
            score = score + pts
            table.insert(evidence, {
                text = "Caged",
                detail = "In a cage. They cannot get out.",
                pts = pts, color = COLOR_GREEN,
            })
        elseif s.crime_data.is_chained then
            local pts = -20
            score = score + pts
            table.insert(evidence, {
                text = "Chained",
                detail = "On a chain. They can only move a little.",
                pts = pts, color = COLOR_GREEN,
            })
        end
    end

    -- 8. Currently serving sentence (already being punished)
    local serving_sentence = false
    for _, punishment in ipairs(df.global.plotinfo.punishments) do
        if punishment.criminal == s.unit.id then
            if punishment.prison_counter > 0 or punishment.beating > 0 or punishment.hammer_strikes > 0 then
                serving_sentence = true
                break
            end
        end
    end
    if serving_sentence then
        local pts = -25
        score = score + pts
        table.insert(evidence, {
            text = "Serving a sentence. Contained.",
            pts = pts, color = COLOR_GREEN,
        })
    end

    -- 9. Interrogation outcome modifiers
    local watch = interrogation_watchlist[s.unit.id]
    if watch then
        if watch.status == 'active' or watch.status == 'dispatched' then
            table.insert(evidence, {
                text = "Interrogation ordered. Waiting for the report.",
                detail = "The captain is on the way or asking questions now.",
                pts = 0, color = COLOR_LIGHTGREEN,
            })
        elseif watch.status == 'confessed' then
            local pts = -50
            score = score + pts
            table.insert(evidence, {
                text = "Confessed",
                detail = "They gave up information under questioning.",
                pts = pts, color = COLOR_GREEN,
            })
        elseif watch.status == 'concluded' then
            local pts = 10
            score = score + pts
            table.insert(evidence, {
                text = "Held out for " .. (watch.retries or '?') .. " interrogation(s)",
                detail = "They did not give up anything.",
                pts = pts, color = COLOR_YELLOW,
            })
        end
    end

    -- 10. Game-native interrogation history (from Justice > Intelligence tab)
    if hf then
        local interrogation_count = INTERROGATION_HISTORY_CACHE and INTERROGATION_HISTORY_CACHE[hf.id] or 0
        if interrogation_count > 0 then
            local pts = -10 * interrogation_count
            score = score + pts
            table.insert(evidence, {
                text = "Interrogated " .. interrogation_count .. "x by fortress guard",
                pts = pts, color = COLOR_GREEN,
            })
        end
    end

    -- Sort evidence by points (highest first)
    table.sort(evidence, function(a, b) return a.pts > b.pts end)

    return evidence, score
end

-- ===========================
-- Build ranked suspect list
-- ===========================

function JusticeHQ:buildChoices()
    local list_choices = {}

    -- Score and rank all suspects
    local scored = {}
    for _, s in ipairs(self.suspects) do
        if PERSISTENT_UI.hide_convicts and s.crime_data then
            if s.crime_data.times_convicted > 0 and (s.crime_data.is_caged or s.crime_data.is_chained) then
                goto skip_suspect
            end
        end
        if not s.evidence then
            local evidence, score = self:buildEvidence(s)
            s.evidence = evidence
            s.score = score
        end
        table.insert(scored, s)
        ::skip_suspect::
    end

    -- Sort
    local sort_mode = self.subviews.suspect_sort and self.subviews.suspect_sort:getOptionValue() or 1
    if sort_mode == 1 then
        table.sort(scored, function(a, b) return a.score > b.score end)
    elseif sort_mode == 2 then
        table.sort(scored, function(a, b) return a.first_name < b.first_name end)
    end

    local rank = 0
    for _, s in ipairs(scored) do
        -- Apply filter
        local show = false
        local detained = s.crime_data and (s.crime_data.is_caged or s.crime_data.is_chained)
        if self.filter_level == 1 and s.threat == 'High' and not detained then show = true end
        if self.filter_level == 2 and (s.threat == 'High' or s.threat == 'Medium') and not detained then show = true end
        if self.filter_level == 3 and (s.threat == 'High' or s.threat == 'Medium') then show = true end
        if self.filter_level == 4 then show = true end
        if self.filter_level == 5 and isConvictable(s) then show = true end
        if self.filter_level == 6 then show = true end

        if show then
            rank = rank + 1

            local threat_color = COLOR_DARKGREY
            if s.threat == 'High' then threat_color = COLOR_LIGHTRED
            elseif s.threat == 'Medium' then threat_color = COLOR_YELLOW end
            
            local cat_badge, badge_color = getCategoryBadge(s.category)
            
            -- Network info
            local hf = df.historical_figure.find(s.unit.hist_figure_id)
            local cell_str = ""
            local idata = hf and getHfIntrigueData(hf)
            if idata and idata.is_villain then
                if idata.plot_count > 0 then
                    cell_str = "Plots: " .. idata.plot_count
                elseif idata.actor_count > 0 then
                    cell_str = "Actors: " .. idata.actor_count
                end
            end
            
            -- Extract most dangerous strategy against any target
            local top_strategy = ""
            if idata and idata.is_villain and #idata.actors > 0 then
                local priority = {Assassinate=3, Corrupt=2, Obey=1}
                local best = 0
                for _, actor in ipairs(idata.actors) do
                    local strat = actor.strategy_name:gsub("_", " ")
                    if (priority[strat] or 0) > best then
                        best = priority[strat] or 0
                        top_strategy = strat
                    end
                end
            end
            
            -- Crimes summary
            local crimes_summary = "No crimes on file"
            if s.crime_data and #s.crime_data.crimes_list > 0 then
                local t = {}
                for i, c in ipairs(s.crime_data.crimes_list) do
                    if i <= 2 then table.insert(t, getCrimeName(c.mode)) end
                end
                crimes_summary = table.concat(t, ", ")
                if #s.crime_data.crimes_list > 2 then crimes_summary = crimes_summary .. " (+" .. (#s.crime_data.crimes_list - 2) .. ")" end
            end
            
            -- Append earliest crime date if available
            local earliest_year = nil
            if s.crime_data and s.crime_data.crimes_list then
                for _, crime in ipairs(s.crime_data.crimes_list) do
                    if crime.event_year > 0 then
                        if not earliest_year or crime.event_year < earliest_year then
                            earliest_year = crime.event_year
                        end
                    end
                end
            end

            local text_arr = {
                {text = " " .. string.char(30) .. " ", pen = threat_color},
                {text = string.format("%-40s", s.first_name .. ", " .. s.prof), pen = COLOR_WHITE},
                {text = string.format("%2s  ", s.gender), pen = COLOR_GREY},
                {text = cat_badge, pen = badge_color},
            }
            if isConvictable(s) then
                table.insert(text_arr, {text = "  [CONVICTABLE]", pen = COLOR_LIGHTRED})
            end
            table.insert(text_arr, NEWLINE)
            table.insert(text_arr, {text = "   Threat: ", pen = COLOR_DARKGREY})
            table.insert(text_arr, {text = string.upper(s.threat), pen = threat_color})
            table.insert(text_arr, {text = string.format(" [%d pts]                     ", s.score), pen = COLOR_DARKGREY})
            table.insert(text_arr, {text = (earliest_year and ("Y." .. earliest_year) or ""), pen = COLOR_BROWN})
            table.insert(text_arr, NEWLINE)
            table.insert(text_arr, {text = string.format("   %-35s", crimes_summary), pen = COLOR_GREY})
            table.insert(text_arr, {text = top_strategy ~= "" and top_strategy or "", pen = STRATEGY_COLORS[top_strategy and top_strategy:gsub(" ", "_") or ""] or COLOR_YELLOW})
            table.insert(text_arr, {text = cell_str ~= "" and ("  " .. cell_str) or "", pen = COLOR_CYAN})
            local searchable = string.lower(s.name .. " " .. s.prof .. " " .. crimes_summary)
            table.insert(list_choices, {
                text = wrapInCard(text_arr, 104, COLOR_DARKGREY),
                search_key = searchable,
                data = s,
            })
        end
    end

    if #list_choices == 0 then
        table.insert(list_choices, {
            text = {{text = "  No threats at this filter level.", pen = COLOR_GREY}},
            search_key = "",
            data = nil,
        })
    end
    return list_choices
end

function JusticeHQ:onFilterChange(new_val)
    local old_filter = self.filter_level
    if self.subviews.filter_cycle then
        PERSISTENT_UI.filter_level = self.subviews.filter_cycle:getOptionValue()
        self.filter_level = PERSISTENT_UI.filter_level
    end
    if self.subviews.suspect_sort then
        PERSISTENT_UI.suspect_sort = self.subviews.suspect_sort:getOptionValue()
    end
    -- Re-gather suspects when switching to/from 'All Citizens' since
    -- gatherSuspects normally only includes units with crime/intrigue data
    if (self.filter_level == 6) ~= (old_filter == 6) then
        self.suspects = self:gatherSuspects(self.filter_level == 6)
        self:invalidateEvidenceCache()
    end
    local list = self.subviews.suspect_list
    list:setChoices(self:buildChoices())
    local choices = list:getChoices()
    if #choices > 0 then
        self:onSelectSuspect(list:getSelected(), choices[list:getSelected()])
    end
end

function JusticeHQ:onCasesFilterChange(new_val)
    if self.subviews.cases_filter_cycle then
        PERSISTENT_UI.case_filter_level = self.subviews.cases_filter_cycle:getOptionValue()
        self.case_filter_level = PERSISTENT_UI.case_filter_level
    end
    if self.subviews.cases_sort then
        PERSISTENT_UI.cases_sort = self.subviews.cases_sort:getOptionValue()
    end
    local list = self.subviews.cases_list
    list:setChoices(self:buildCaseChoices())
end

function JusticeHQ:onConvictsFilterChange(new_val)
    if self.subviews.convicts_filter then
        PERSISTENT_UI.convict_filter_level = self.subviews.convicts_filter:getOptionValue()
        self.convict_filter_level = PERSISTENT_UI.convict_filter_level
    end
    if self.subviews.convicts_sort then
        PERSISTENT_UI.convicts_sort = self.subviews.convicts_sort:getOptionValue()
    end
    local list = self.subviews.convicts_list
    if list then
        list:setChoices(self:buildConvictChoices())
    end
end

function JusticeHQ:onSearchChange(text)
    -- Remove manual search logic; FilteredList handles it natively.
end

function JusticeHQ:setListChoices(list_view, choices, id_func)
    local selected_idx = 1
    if GLOBAL_SELECTED_SUSPECT_ID then
        for i, choice in ipairs(choices) do
            local uid
            if id_func then 
                uid = id_func(choice)
            elseif choice.data then
                if type(choice.data) == 'table' then
                    if choice.data.unit then uid = choice.data.unit.id
                    elseif choice.data.accused then uid = choice.data.accused
                    end
                elseif type(choice.data) == 'userdata' then
                    pcall(function()
                        if tostring(choice.data._type):find('crime') then
                            uid = choice.data.accused
                        end
                    end)
                end
            end
            if uid == GLOBAL_SELECTED_SUSPECT_ID then
                selected_idx = i
                break
            end
        end
    end
    self.rebuilding_tab = true
    list_view:setChoices(choices, selected_idx)
    self.rebuilding_tab = false
end

function JusticeHQ:rebuildActiveTab()
    local page = self.subviews.pages:getSelected()
    if page == 1 then
        local search = PERSISTENT_UI.search_text[1]
        self:setListChoices(self.subviews.suspect_list, self:buildChoices())
        if search and search ~= "" then 
            self.subviews.suspect_list:setFilter(search)
            PERSISTENT_UI.search_text[1] = search
        end
    elseif page == 2 then
        initCrimeCache()  -- Refresh crime cache so new crimes appear
        local search = PERSISTENT_UI.search_text[2]
        self:setListChoices(self.subviews.cases_list, self:buildCaseChoices())
        if search and search ~= "" then 
            self.subviews.cases_list:setFilter(search)
            PERSISTENT_UI.search_text[2] = search
        end
    elseif page == 3 then
        initCrimeCache()  -- Refresh crime cache so new warrants appear
        local search = PERSISTENT_UI.search_text[3]
        self:setListChoices(self.subviews.warrants_list, self:buildWarrantsChoices())
        if search and search ~= "" then 
            self.subviews.warrants_list:setFilter(search)
            PERSISTENT_UI.search_text[3] = search
        end
    elseif page == 4 then
        local search = PERSISTENT_UI.search_text[4]
        self:setListChoices(self.subviews.convicts_list, self:buildConvictChoices())
        if search and search ~= "" then 
            self.subviews.convicts_list:setFilter(search)
            PERSISTENT_UI.search_text[4] = search
        end
    elseif page == 5 then
        local search = PERSISTENT_UI.search_text[5]
        self:setListChoices(self.subviews.network_list, self:buildNetworkChoices())
        if search and search ~= "" then 
            self.subviews.network_list:setFilter(search)
            PERSISTENT_UI.search_text[5] = search
        end
    elseif page == 6 then
        -- Case File tab: content is populated by onOpenCaseFile, not rebuilt on tab switch.
        -- If no suspect is selected, show guidance.
        if not self.selected_suspect then
            local case_file = self.subviews.case_file
            if case_file then
                case_file:setText({{text = '  Select a suspect and press Enter to open their dossier.', pen = COLOR_GREY}})
                if case_file.frame_body then case_file:updateLayout() end
            end
        else
            self:refreshCurrentDossier()
        end
    elseif page == 7 then
        local ok, result = pcall(function() return self:buildIntelChoices() end)
        if not ok then
            dfhack.printerr("Error in buildIntelChoices: " .. tostring(result))
            self.subviews.intel_list:setChoices({{text = "ERROR: " .. tostring(result)}})
        else
            local search = PERSISTENT_UI.search_text[7]
            self.subviews.intel_list:setChoices(result)
            if search and search ~= "" then 
                self.subviews.intel_list:setFilter(search)
                PERSISTENT_UI.search_text[7] = search
            end
        end
    end
end

-- ===========================
-- Intel Reports Tab
-- ===========================

local INTEL_SEASONS = {'Spring', 'Summer', 'Autumn', 'Winter'}
local INTEL_METHOD_NAMES = {}
do
    local ok, imt = pcall(function() return df.interrogation_method_type end)
    if ok and imt then
        INTEL_METHOD_NAMES[imt.INTIMIDATE] = 'Intimidation'
        INTEL_METHOD_NAMES[imt.FLATTER] = 'Flattery'
        INTEL_METHOD_NAMES[imt.RELIGIOUS_SYMPATHY] = 'Religious Sympathy'
        INTEL_METHOD_NAMES[imt.APPEAL_TO_VALUE] = 'Appeal to Values'
        INTEL_METHOD_NAMES[imt.BUILD_RAPPORT] = 'Build Rapport'
        INTEL_METHOD_NAMES[imt.LIE] = 'Deception'
    else
        -- Fallback: numeric enum values (from df.d_basics.xml)
        INTEL_METHOD_NAMES[0] = 'Intimidation'
        INTEL_METHOD_NAMES[1] = 'Flattery'
        INTEL_METHOD_NAMES[2] = 'Religious Sympathy'
        INTEL_METHOD_NAMES[3] = 'Appeal to Values'
        INTEL_METHOD_NAMES[4] = 'Build Rapport'
        INTEL_METHOD_NAMES[5] = 'Deception'
    end
end

local function intelTickToSeason(tick)
    if not tick or tick < 0 then return '???' end
    return INTEL_SEASONS[math.floor(tick / 100800) % 4 + 1] or '???'
end

local function resolveHFName(hf_id)
    local name = 'Unknown'
    local hf = df.historical_figure.find(hf_id)
    if not hf then return name, '' end
    
    pcall(function()
        name = dfhack.translation.translateName(hf.name, false)
        if name == '' then name = dfhack.translation.translateName(hf.name, true) end
    end)
    
    local race_name = ''
    if hf.race >= 0 then
        local raw = df.creature_raw.find(hf.race)
        if raw then
            race_name = raw.name[0]
            race_name = race_name:gsub("^%l", string.upper)
        end
    end
    
    if race_name ~= '' then
        name = name .. ', ' .. race_name
    end

    local unit = hf.unit_id >= 0 and df.unit.find(hf.unit_id) or nil
    local occ = unit and dfhack.units.getProfessionName(unit) or ''
    
    if occ == '' and hf.profession >= 0 and df.profession[hf.profession] then
        occ = df.profession[hf.profession]:lower()
        occ = occ:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
        occ = occ:gsub("_", " ")
        if occ == 'Standard' then occ = 'Peasant' end
    end

    return name, occ
end

local function computeIntelOutcome(report)
    local has_confessions = #report.confessed_target_crime_id > 0
    local has_identities = #report.confessed_identity_id > 0
    local has_agreements = #report.revealed_agreement_id > 0
    local has_events = #report.revealed_event_id > 0
    local successful = false
    pcall(function() successful = report.intcr.flags.successful end)

    if successful and (has_confessions or has_identities) then
        return 'CONFESSED', COLOR_GREEN
    elseif successful and (has_agreements or has_events) then
        return 'NEW INTEL', COLOR_CYAN
    elseif not successful then
        return 'REFUSED', COLOR_LIGHTRED
    else
        return 'NO NEW INFO', COLOR_DARKGREY
    end
end

function JusticeHQ:buildIntelChoices()
    local list_choices = {}
    local filter = PERSISTENT_UI.intel_filter_level or 1
    local sort_mode = PERSISTENT_UI.intel_sort or 1

    -- Read the global interrogation reports store
    local reports = df.global.world.status.interrogation_reports
    -- (debug line removed for release)

    -- Build raw entries
    local entries = {}
    if reports then
        for i = 0, #reports - 1 do
        local report = reports[i]
        if report then
            local subject_name, subject_occ = resolveHFName(report.subject_hf)
            local outcome_label, outcome_color = computeIntelOutcome(report)
            local is_unread = not report.flags.viewed
            local has_confessions = #report.confessed_target_crime_id > 0
            local has_identities = #report.confessed_identity_id > 0
            local has_agreements = #report.revealed_agreement_id > 0
            local has_events = #report.revealed_event_id > 0
            local intel_count = #report.confessed_target_crime_id + #report.confessed_identity_id + #report.revealed_agreement_id + #report.revealed_event_id
            local method_name = 'Unknown'
            pcall(function() method_name = INTEL_METHOD_NAMES[report.intcr.method] or 'Unknown' end)
            local season_str = intelTickToSeason(report.tick)
            local officer_str = report.officer_name or 'Unknown'

            -- Filter logic
            local include = false
            if filter == 4 then
                include = true
            elseif filter == 1 then
                -- Actionable Intel: unread OR has confessions/identities/agreements
                include = is_unread or has_confessions or has_identities or has_agreements
            elseif filter == 2 then
                -- New Confessions only
                include = has_confessions or has_identities or has_agreements
            elseif filter == 3 then
                -- Refused / No Info
                local intcr_ok, intcr_succ = pcall(function() return report.intcr.flags.successful end)
                include = (intcr_ok and not intcr_succ) or (intcr_ok and intcr_succ and intel_count == 0)
            end

            if include then
                table.insert(entries, {
                    report = report,
                    subject_name = subject_name,
                    subject_occ = subject_occ,
                    officer_str = officer_str,
                    outcome_label = outcome_label,
                    outcome_color = outcome_color,
                    is_unread = is_unread,
                    method_name = method_name,
                    season_str = season_str,
                    year = report.year or 0,
                    tick = report.tick or 0,
                    intel_count = intel_count,
                    has_confessions = has_confessions,
                    has_identities = has_identities,
                    has_agreements = has_agreements,
                })
            end
        end
        end
    end

    -- Sort
    if sort_mode == 1 then
        -- Newest First
        table.sort(entries, function(a, b)
            if a.year ~= b.year then return a.year > b.year end
            return a.tick > b.tick
        end)
    elseif sort_mode == 2 then
        -- Oldest First
        table.sort(entries, function(a, b)
            if a.year ~= b.year then return a.year < b.year end
            return a.tick < b.tick
        end)
    elseif sort_mode == 3 then
        -- Subject Name
        table.sort(entries, function(a, b) return a.subject_name < b.subject_name end)
    elseif sort_mode == 4 then
        -- Officer Name
        table.sort(entries, function(a, b) return a.officer_str < b.officer_str end)
    elseif sort_mode == 5 then
        -- Most Intel
        table.sort(entries, function(a, b) return a.intel_count > b.intel_count end)
    end

    -- Build choices
    for _, e in ipairs(entries) do
        local line1_parts = {}
        if e.is_unread then
            table.insert(line1_parts, {text = string.char(15) .. ' UNREAD  ', pen = COLOR_YELLOW})
        else
            table.insert(line1_parts, {text = '          ', pen = COLOR_BLACK})
        end

        table.insert(line1_parts, {text = e.subject_name, pen = COLOR_WHITE})
        local name_len = utf8.len(e.subject_name) or #e.subject_name
        local occ_pad = math.max(1, 30 - name_len)
        table.insert(line1_parts, {text = string.rep(' ', occ_pad), pen = COLOR_BLACK})

        local occ_str = e.subject_occ
        if occ_str == '' then
            table.insert(line1_parts, {text = string.rep(' ', 20), pen = COLOR_BLACK})
        else
            table.insert(line1_parts, {text = occ_str, pen = COLOR_LIGHTMAGENTA})
            local occ_len = utf8.len(occ_str) or #occ_str
            local date_pad = math.max(1, 20 - occ_len)
            table.insert(line1_parts, {text = string.rep(' ', date_pad), pen = COLOR_BLACK})
        end

        table.insert(line1_parts, {text = '[', pen = COLOR_DARKGREY})
        local SEASON_COLORS = {['Spring'] = COLOR_LIGHTGREEN, ['Summer'] = COLOR_YELLOW, ['Autumn'] = COLOR_BROWN, ['Winter'] = COLOR_LIGHTCYAN, ['???'] = COLOR_GREY}
        table.insert(line1_parts, {text = e.season_str, pen = SEASON_COLORS[e.season_str] or COLOR_LIGHTCYAN})
        table.insert(line1_parts, {text = ' ', pen = COLOR_DARKGREY})
        table.insert(line1_parts, {text = tostring(e.year), pen = COLOR_YELLOW})
        table.insert(line1_parts, {text = ']', pen = COLOR_DARKGREY})

        local confession_summary = ''
        if e.has_confessions then
            confession_summary = confession_summary .. #e.report.confessed_target_crime_id .. ' crimes'
        end
        if e.has_identities then
            if confession_summary ~= '' then confession_summary = confession_summary .. ', ' end
            confession_summary = confession_summary .. #e.report.confessed_identity_id .. ' identities'
        end
        if e.has_agreements then
            if confession_summary ~= '' then confession_summary = confession_summary .. ', ' end
            confession_summary = confession_summary .. #e.report.revealed_agreement_id .. ' plots'
        end
        if e.has_events then
            if confession_summary ~= '' then confession_summary = confession_summary .. ', ' end
            confession_summary = confession_summary .. #e.report.revealed_event_id .. ' events'
        end
        if confession_summary == '' then
            confession_summary = 'No new information'
        end

        local text_arr = {}
        for _, p in ipairs(line1_parts) do table.insert(text_arr, p) end
        table.insert(text_arr, NEWLINE)
        table.insert(text_arr, {text = '   Officer: ', pen = COLOR_DARKGREY})
        table.insert(text_arr, {text = e.officer_str, pen = COLOR_CYAN})
        table.insert(text_arr, NEWLINE)
        table.insert(text_arr, {text = '   ', pen = COLOR_GREY})
        table.insert(text_arr, {text = e.outcome_label, pen = e.outcome_color})
        local out_len = utf8.len(e.outcome_label) or #e.outcome_label
        local out_pad = math.max(1, 12 - out_len)
        table.insert(text_arr, {text = string.rep(' ', out_pad), pen = COLOR_BLACK})

        local METHOD_COLORS = {
            ['Intimidation'] = COLOR_LIGHTRED,
            ['Flattery'] = COLOR_LIGHTMAGENTA,
            ['Logic'] = COLOR_LIGHTCYAN,
            ['Small Talk'] = COLOR_LIGHTGREEN,
            ['Religious Sympathy'] = COLOR_CYAN,
            ['Appeal to Values'] = COLOR_YELLOW,
            ['Build Rapport'] = COLOR_GREEN,
            ['Deception'] = COLOR_MAGENTA,
            ['Unknown'] = COLOR_GREY
        }
        table.insert(text_arr, {text = e.method_name, pen = METHOD_COLORS[e.method_name] or COLOR_GREY})
        local meth_len = utf8.len(e.method_name) or #e.method_name
        local meth_pad = math.max(1, 20 - meth_len)
        table.insert(text_arr, {text = string.rep(' ', meth_pad), pen = COLOR_BLACK})
        
        table.insert(text_arr, {text = '|  ', pen = COLOR_DARKGREY})
        -- Colorize confession summary items individually
        if e.intel_count > 0 then
            local parts = {}
            if e.has_confessions then
                table.insert(parts, {text = #e.report.confessed_target_crime_id .. ' crimes', pen = COLOR_LIGHTRED})
            end
            if e.has_identities then
                table.insert(parts, {text = #e.report.confessed_identity_id .. ' identities', pen = COLOR_LIGHTMAGENTA})
            end
            if e.has_agreements then
                table.insert(parts, {text = #e.report.revealed_agreement_id .. ' plots', pen = COLOR_YELLOW})
            end
            if e.has_events then
                table.insert(parts, {text = #e.report.revealed_event_id .. ' events', pen = COLOR_LIGHTCYAN})
            end
            for i, p in ipairs(parts) do
                table.insert(text_arr, p)
                if i < #parts then
                    table.insert(text_arr, {text = ', ', pen = COLOR_DARKGREY})
                end
            end
        else
            table.insert(text_arr, {text = 'No new information', pen = COLOR_DARKGREY})
        end
        local searchable = string.lower(e.subject_name .. ' ' .. e.subject_occ .. ' ' .. e.officer_str .. ' ' .. e.outcome_label)
        table.insert(list_choices, {
            text = wrapInCard(text_arr, 104, COLOR_DARKGREY),
            search_key = searchable,
            data = e,
        })
    end

    if #list_choices == 0 then
        local empty_msg = 'No intel reports at this filter level.'
        if filter == 1 then
            empty_msg = 'No actionable intel. Interrogate a suspect to get a report.'
        end
        table.insert(list_choices, {
            text = {{text = '  ' .. empty_msg, pen = COLOR_GREY}},
            search_key = '',
            data = nil,
        })
    end

    return list_choices
end



function JusticeHQ:onSubmitIntelReport(idx, choice)
    if not choice or not choice.data then return end
    local e = choice.data
    local report = e.report
    if not report then return end

    -- Gather full detail text
    local detail_lines = {}
    table.insert(detail_lines, "    " .. (report.title or 'Interrogation Report'))
    table.insert(detail_lines, "    " .. (report.officer_name or ''))
    table.insert(detail_lines, "")

    if report.details then
        for i = 0, #report.details - 1 do
            local str_ptr = report.details[i]
            if str_ptr then
                local line = type(str_ptr) == 'string' and str_ptr or tostring(str_ptr.value or str_ptr)
                table.insert(detail_lines, "    " .. line)
                if i < #report.details - 1 then
                    table.insert(detail_lines, "")
                end
            end
        end
    end

    if #detail_lines <= 3 then
        table.insert(detail_lines, "    Outcome: " .. e.outcome_label)
        table.insert(detail_lines, "    Method: " .. e.method_name)
        if e.has_confessions then
            local n = #report.confessed_target_crime_id
            table.insert(detail_lines, "    Confessed to " .. n .. " " .. (n == 1 and "crime" or "crimes"))
        end
        if e.has_identities then
            local n = #report.confessed_identity_id
            table.insert(detail_lines, "    Revealed " .. n .. " " .. (n == 1 and "identity" or "identities"))
        end
        if e.has_agreements then
            local n = #report.revealed_agreement_id
            table.insert(detail_lines, "    Exposed " .. n .. " " .. (n == 1 and "plot" or "plots"))
        end
        if e.has_events then
            local n = #report.revealed_event_id
            table.insert(detail_lines, "    Revealed " .. n .. " " .. (n == 1 and "event" or "events"))
        end
    end

    local wrapped_text = table.concat(detail_lines, '\n')

    -- Mark as read
    report.flags.viewed = true

    IntelReportScreen{
        frame_title = 'Intel Report: ' .. e.subject_name,
        report_text = wrapped_text,
    }:show()
    
    -- Rebuild the tab behind the scenes so the unread counter updates
    self:rebuildActiveTab()
end

-- ===========================
-- Build Warrants List
-- ===========================

function JusticeHQ:buildWarrantsChoices()
    local list_choices = {}

    local scored = {}
    for _, s in ipairs(self.suspects) do
        if isConvictable(s) then
            if not s.evidence then
                local evidence, score = self:buildEvidence(s)
                s.evidence = evidence
                s.score = score
            end
            table.insert(scored, s)
        end
    end

    table.sort(scored, function(a, b) return a.score > b.score end)

    local rank = 0
    for _, s in ipairs(scored) do
        rank = rank + 1

        local threat_color = COLOR_DARKGREY
        if s.threat == 'High' then threat_color = COLOR_LIGHTRED
        elseif s.threat == 'Medium' then threat_color = COLOR_YELLOW end
        
        local cat_badge, badge_color = getCategoryBadge(s.category)

        local open_crimes = getOpenCrimes(s.unit.hist_figure_id)
        local crime_names = {}
        local added_crimes = {}
        for _, c in ipairs(open_crimes) do
            local cname = getCrimeName(c.mode)
            if not added_crimes[cname] then
                table.insert(crime_names, cname)
                added_crimes[cname] = true
            end
        end
        local crime_str = table.concat(crime_names, ", ")
        if crime_str == "" then crime_str = "Unknown" end
        if #crime_str > 26 then crime_str = string.sub(crime_str, 1, 23) .. "..." end

        local text_blocks = {
            {text = string.format("%3d ", rank), pen = COLOR_DARKGREY},
            {text = string.format("%-22s", string.sub(s.short_name, 1, 22)), pen = COLOR_WHITE},
            {text = " [", pen = COLOR_DARKGREY},
            {text = string.format("%-8s", cat_badge), pen = badge_color},
            {text = "] ", pen = COLOR_DARKGREY},
            {text = "Wanted: ", pen = COLOR_LIGHTRED},
            {text = string.format("%-26s", crime_str), pen = COLOR_YELLOW},
            {text = string.format(" [%d pts]", s.score), pen = COLOR_GREY},
        }

        table.insert(list_choices, {
            text = wrapInCard(text_blocks, 104, COLOR_DARKGREY),
            search_key = s.name:lower() .. ' ' .. s.prof:lower() .. ' ' .. s.category:lower(),
            data = s,
        })
    end

    if #list_choices == 0 then
        table.insert(list_choices, {
            text = {{text = '  No pending warrants.', pen = COLOR_GREY}},
            search_key = '',
            data = nil,
        })
    end

    return list_choices
end

-- ===========================
-- Build Fortress Cases List
-- ===========================

function JusticeHQ:buildCaseChoices()
    local list_choices = {}
    local filter = self.case_filter_level or 1
    
    local cases_data = {}
    
    for _, crime in ipairs(df.global.world.crimes.all) do
        local is_open = crime.flags.needs_trial
        local is_cold = crime.flags.discovered and not crime.flags.needs_trial and not crime.flags.sentenced
        local is_closed = crime.flags.sentenced
        
        local show = false
        if filter == 1 and is_open then show = true end
        if filter == 2 and is_cold then show = true end
        if filter == 3 and is_closed then show = true end
        if filter == 4 then show = true end
        
        if show then
            local crime_name = getCrimeName(crime.mode)
            
            local status = ""
            local color = COLOR_WHITE
            if is_open then status = "[OPEN]"; color = COLOR_LIGHTRED
            elseif is_cold then status = "[COLD]"; color = COLOR_CYAN
            elseif is_closed then status = "[CLOSED]"; color = COLOR_DARKGREY
            end
            
            local details = {}
            local accused_name = "Unknown"
            if crime.accused_hf and crime.accused_hf.hfid ~= -1 then
                local hf = df.historical_figure.find(crime.accused_hf.hfid)
                if hf then
                    local aunit = hf.unit_id >= 0 and df.unit.find(hf.unit_id) or nil
                    accused_name = aunit and dfhack.units.getReadableName(aunit) or dfhack.translation.translateName(hf.name)
                    if accused_name == '' then accused_name = dfhack.translation.translateName(hf.name, true) end
                    table.insert(details, "Accused: " .. accused_name)
                end
            end
            
            local victim_name = "Unknown"
            if crime.victim_hf and crime.victim_hf.hfid ~= -1 then
                local hf = df.historical_figure.find(crime.victim_hf.hfid)
                if hf then
                    local vunit = hf.unit_id >= 0 and df.unit.find(hf.unit_id) or nil
                    victim_name = vunit and dfhack.units.getReadableName(vunit) or dfhack.translation.translateName(hf.name)
                    if victim_name == '' then victim_name = dfhack.translation.translateName(hf.name, true) end
                    table.insert(details, "Victim: " .. victim_name)
                end
            end
            
            local detail_str = ""
            if #details > 0 then
                detail_str = table.concat(details, "   ")
            end
            
            local date_tokens = dfDateTokens(crime.event_year, crime.event_time)
            
            local text_arr = {
                {text = " " .. string.format("%-8s", status), pen = color},
                {text = string.format("%-45s", crime_name), pen = COLOR_WHITE},
            }
            for _, tok in ipairs(date_tokens) do table.insert(text_arr, tok) end
            table.insert(text_arr, NEWLINE)
            table.insert(text_arr, {text = "         Accused: ", pen = COLOR_DARKGREY})
            table.insert(text_arr, {text = accused_name, pen = COLOR_YELLOW})
            table.insert(text_arr, {text = victim_name ~= "Unknown" and ("   Victim: ") or "", pen = COLOR_DARKGREY})
            table.insert(text_arr, {text = victim_name ~= "Unknown" and victim_name or "", pen = COLOR_LIGHTCYAN})
            local searchable = string.lower(crime_name .. " " .. accused_name .. " " .. victim_name)
            
            table.insert(cases_data, {
                crime = crime,
                crime_name = crime_name,
                accused_name = accused_name,
                victim_name = victim_name,
                display_arr = wrapInCard(text_arr, 104, COLOR_DARKGREY),
                searchable = searchable,
            })
        end
    end
    
    -- Sort
    local sort_mode = self.subviews.cases_sort and self.subviews.cases_sort:getOptionValue() or 1
    if sort_mode == 1 then
        -- Newest Cases (descending id)
        table.sort(cases_data, function(a, b) return a.crime.id > b.crime.id end)
    elseif sort_mode == 2 then
        table.sort(cases_data, function(a, b) return a.crime_name < b.crime_name end)
    elseif sort_mode == 3 then
        table.sort(cases_data, function(a, b) return a.accused_name < b.accused_name end)
    elseif sort_mode == 4 then
        table.sort(cases_data, function(a, b) return a.victim_name < b.victim_name end)
    end
    
    for _, c in ipairs(cases_data) do
        table.insert(list_choices, {
            text = c.display_arr,
            search_key = c.searchable,
            data = c.crime,
        })
    end
    
    if #list_choices == 0 then
        table.insert(list_choices, {
            text = {{text = "  No cases at this filter level.", pen = COLOR_GREY}},
            search_key = "",
            data = nil,
        })
    end
    return list_choices
end

-- ===========================
-- Build Active Convicts List
-- ===========================

function JusticeHQ:buildConvictChoices()
    local list_choices = {}
    
    local TICKS_PER_SEASON_TICK = 10
    local TICKS_PER_DAY = 1200
    local filter = self.convict_filter_level or 1
    
    local convicts_data = {}
    local convict_map = {}
    
    for _, punishment in ipairs(df.global.plotinfo.punishments) do
        local is_active = (punishment.prison_counter > 0) or (punishment.beating > 0) or (punishment.hammer_strikes > 0)
        if is_active then
            if not convict_map[punishment.criminal] then
                convict_map[punishment.criminal] = {
                    prison = 0,
                    beating = 0,
                    hammer = 0,
                    raw = punishment
                }
            end
            convict_map[punishment.criminal].prison = convict_map[punishment.criminal].prison + punishment.prison_counter
            convict_map[punishment.criminal].beating = convict_map[punishment.criminal].beating + punishment.beating
            convict_map[punishment.criminal].hammer = convict_map[punishment.criminal].hammer + punishment.hammer_strikes
        end
    end

    -- Vanilla can leave a unit caged/chained with no active sentence (release bug).
    -- Surface those units on the Prisoners tab so Pardon/Release can reach them.
    for _, u in ipairs(df.global.world.units.active) do
        if (u.flags1.caged or u.flags1.chained) and not convict_map[u.id]
            and not dfhack.units.isDead(u)
            and not dfhack.units.isInvader(u)
            and (dfhack.units.isCitizen(u) or dfhack.units.isResident(u) or dfhack.units.isVisiting(u)) then
            convict_map[u.id] = { prison = 0, beating = 0, hammer = 0, detained_only = true }
        end
    end
    
    for criminal_id, p_data in pairs(convict_map) do
        local unit = df.unit.find(criminal_id)
        if unit then
            -- Filter logic
            local show = false
            if filter == 1 then show = true end
            if filter == 2 and p_data.prison > 0 then show = true end
            if filter == 3 and (p_data.beating > 0 or p_data.hammer > 0) then show = true end
            
            if show then
                local days = math.ceil((p_data.prison * TICKS_PER_SEASON_TICK) / TICKS_PER_DAY)
                local name = dfhack.translation.translateName(dfhack.units.getVisibleName(unit))
                if not name or name == "" then name = dfhack.units.getReadableName(unit) end
                
                local sentence_str = ""
                if p_data.prison > 0 then sentence_str = sentence_str .. days .. " days in prison. " end
                if p_data.beating > 0 then sentence_str = sentence_str .. p_data.beating .. " beatings pending. " end
                if p_data.hammer > 0 then sentence_str = sentence_str .. p_data.hammer .. " hammer strikes pending. " end
                if sentence_str == "" and p_data.detained_only then
                    sentence_str = "In custody (no active sentence). "
                end
                
                -- Find most recent crime date for this convict using the cache
                local crime_date_str = ""
                local cdata = getUnitCrimeData(unit)
                if cdata and cdata.crimes_list and #cdata.crimes_list > 0 then
                    -- The crimes_list is chronological, so the last element is the most recent
                    local last_crime = cdata.crimes_list[#cdata.crimes_list]
                    crime_date_str = dfDateString(last_crime.event_year, last_crime.event_time)
                end
                if crime_date_str ~= "" then
                    crime_date_str = " [" .. crime_date_str .. "]"
                end
                
                local display = string.format("%-25s | %s%s", name, sentence_str, crime_date_str)
                
                local race_name = "unknown"
                pcall(function()
                    local raw = df.creature_raw.find(unit.race)
                    if raw then race_name = raw.name[0] end
                end)
                local gender = ""
                if unit.sex == 0 then gender = string.char(12)
                elseif unit.sex == 1 then gender = string.char(11)
                end
                
                -- Fake suspect wrapper so 'onSelectSuspect' handles it properly
                local c_category, c_is_criminal_org = getUnitCategoryAndOrg(unit)
                local reason_lines = {"Serving a sentence."}
                local evidence = {{text = "Serving Sentence: " .. sentence_str, pts = 0, color = COLOR_LIGHTRED}}
                if p_data.detained_only then
                    reason_lines = {"In custody with no active sentence."}
                    evidence = {{text = "In custody with no active sentence.", pts = 0, color = COLOR_LIGHTMAGENTA}}
                end
                local suspect_data = {
                    unit = unit,
                    first_name = name,
                    name = name,
                    short_name = name,
                    prof = dfhack.units.getProfessionName(unit),
                    race = race_name,
                    gender = gender,
                    threat = "Medium",
                    reason_lines = reason_lines,
                    category = c_category,
                    is_criminal_org = c_is_criminal_org,
                    evidence = evidence,
                    score = 0,
                    crime_data = getUnitCrimeData(unit)
                }
                
                local cat_badge, badge_color = getCategoryBadge(suspect_data.category)
                
                local text_arr = {
                    {text = string.format(" %-40s", name), pen = COLOR_WHITE},
                    {text = "  ", pen = COLOR_GREY},
                    {text = cat_badge, pen = badge_color},
                    NEWLINE,
                    {text = " " .. string.char(23) .. " ", pen = COLOR_YELLOW},
                }
                -- Colorize sentence components individually
                if p_data.prison > 0 then
                    table.insert(text_arr, {text = days .. " days in prison", pen = COLOR_LIGHTCYAN})
                    if p_data.beating > 0 or p_data.hammer > 0 then
                        table.insert(text_arr, {text = ", ", pen = COLOR_DARKGREY})
                    else
                        table.insert(text_arr, {text = " ", pen = COLOR_DARKGREY})
                    end
                end
                if p_data.beating > 0 then
                    table.insert(text_arr, {text = p_data.beating .. " beatings", pen = COLOR_YELLOW})
                    if p_data.hammer > 0 then
                        table.insert(text_arr, {text = ", ", pen = COLOR_DARKGREY})
                    else
                        table.insert(text_arr, {text = " ", pen = COLOR_DARKGREY})
                    end
                end
                if p_data.hammer > 0 then
                    table.insert(text_arr, {text = p_data.hammer .. " hammer strikes", pen = COLOR_LIGHTRED})
                    table.insert(text_arr, {text = " ", pen = COLOR_DARKGREY})
                end
                if p_data.detained_only then
                    table.insert(text_arr, {text = "IN CUSTODY (no active sentence) ", pen = COLOR_LIGHTMAGENTA})
                end
                table.insert(text_arr, {text = crime_date_str, pen = COLOR_BROWN})
                local searchable = string.lower(name .. " " .. suspect_data.prof)

                table.insert(convicts_data, {
                    display_arr = wrapInCard(text_arr, 104, COLOR_DARKGREY),
                    searchable = searchable,
                    suspect_data = suspect_data,
                    raw_punishment = p_data.raw,
                    days = days,
                    name = name,
                })
            end
        end
    end
    
    -- Sort
    local sort_mode = self.subviews.convicts_sort and self.subviews.convicts_sort:getOptionValue() or 1
    if sort_mode == 1 then
        -- Time Left descending
        table.sort(convicts_data, function(a, b) return a.days > b.days end)
    elseif sort_mode == 2 then
        table.sort(convicts_data, function(a, b) return a.name < b.name end)
    end
    
    for _, c in ipairs(convicts_data) do
        table.insert(list_choices, {
            text = c.display_arr,
            search_key = c.searchable,
            data = c.suspect_data,
            raw_punishment = c.raw_punishment
        })
    end
    
    if #list_choices == 0 then
        table.insert(list_choices, {
            text = {{text = "  No convicts currently serving sentences.", pen = COLOR_GREY}},
            search_key = "",
            data = nil,
        })
    end
    return list_choices
end

-- ===========================
-- Person of Interest: Algorithm
-- Uses only verified data: suspect.score, interrogation_watchlist, INTERROGATION_HISTORY_CACHE
-- ===========================

function JusticeHQ:calculatePOI()
    if not self.suspects or #self.suspects == 0 then return nil end
    
    -- Build hf_id -> suspect lookup for cross-referencing
    local hf_to_suspect = {}
    for _, s in ipairs(self.suspects) do
        if s.unit.hist_figure_id ~= -1 then
            hf_to_suspect[s.unit.hist_figure_id] = s
        end
    end
    
    -- Phase 1: Score all active suspects
    local guard = findCaptainOfGuard and findCaptainOfGuard()
    local sheriff = findSheriff and findSheriff() or (findHammerer and findHammerer())
    local poi_scores = {}  -- suspect -> adjusted score
    for _, s in ipairs(self.suspects) do
        if dfhack.units.isDead(s.unit) then goto skip_poi end
        -- POI ignores the investigating officers
        if guard and s.unit.id == guard.id then goto skip_poi end
        if sheriff and s.unit.id == sheriff.id then goto skip_poi end
        
        local score = s.score or 0
        
        -- Penalize already confessed (from CI-HQ watchlist)
        local watch = interrogation_watchlist[s.unit.id]
        if watch then
            if watch.status == 'confessed' then
                score = score - 500
            elseif watch.status == 'active' or watch.status == 'dispatched' then
                score = score - 100
            elseif watch.status == 'concluded' then
                score = score - 200
            end
        end
        
        -- Penalize already-interrogated by game history
        local hf = df.historical_figure.find(s.unit.hist_figure_id)
        if hf and INTERROGATION_HISTORY_CACHE and INTERROGATION_HISTORY_CACHE[hf.id] then
            score = score - (INTERROGATION_HISTORY_CACHE[hf.id] * 50)
        end
        
        poi_scores[s] = score
        ::skip_poi::
    end
    
    -- Phase 2: Scan convicted villain networks
    -- Find masterminds who are sentenced but whose actors are still active suspects
    local seen_criminals = {}
    for _, crime in ipairs(df.global.world.crimes.all) do
        if crime.flags.sentenced and crime.criminal ~= -1 and not seen_criminals[crime.criminal] then
            seen_criminals[crime.criminal] = true
            local cunit = df.unit.find(crime.criminal)
            if cunit and cunit.hist_figure_id ~= -1 then
                local chf = df.historical_figure.find(cunit.hist_figure_id)
                if chf then
                    local cidata = getHfIntrigueData(chf)
                    if cidata.is_villain and cidata.actor_count > 0 then
                        local mname = dfhack.units.getReadableName(cunit)
                        -- Determine mastermind status
                        local mstatus = "CONVICTED"
                        if dfhack.units.isDead(cunit) then
                            mstatus = "DEAD"
                        elseif cunit.flags1.caged then
                            mstatus = "CONVICTED/CAGED"
                        end
                        -- Check if any of this mastermind's actors are active suspects
                        for _, actor in ipairs(cidata.actors) do
                            local actor_suspect = hf_to_suspect[actor.hf_1]
                            if actor_suspect and poi_scores[actor_suspect] then
                                -- Boost this suspect: they're part of a convicted villain's network
                                poi_scores[actor_suspect] = poi_scores[actor_suspect] + 200
                                -- Tag with mastermind context (keep the highest-scoring mastermind)
                                if not actor_suspect.mastermind_name or not actor_suspect._mastermind_score
                                   or cidata.plot_count > (actor_suspect._mastermind_score or 0) then
                                    actor_suspect.mastermind_name = mname
                                    actor_suspect.mastermind_status = mstatus
                                    actor_suspect._mastermind_score = cidata.plot_count
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    
    -- Phase 3: Sort valid POIs
    local valid_pois = {}
    for s, score in pairs(poi_scores) do
        s.poi_score = score
        if score > 0 then
            table.insert(valid_pois, s)
        end
    end
    table.sort(valid_pois, function(a, b)
        if a.poi_score ~= b.poi_score then
            return a.poi_score > b.poi_score
        else
            return a.first_name < b.first_name
        end
    end)
    
    local total_pois = #valid_pois
    if total_pois == 0 then return nil, 0 end
    
    local idx = PERSISTENT_UI.poi_index or 1
    if idx > total_pois then idx = 1 end
    PERSISTENT_UI.poi_index = idx
    
    return valid_pois[idx], total_pois
end

-- ===========================
-- Person of Interest: Card Builder
-- Renders the POI section at the top of the Network tab
-- ===========================

function JusticeHQ:buildPOICard(poi, total_pois)
    local choices = {}
    if not poi then return choices end
    
    -- Investigation status from CI-HQ watchlist
    local watch = interrogation_watchlist[poi.unit.id]
    local status_text = "NOT YET INVESTIGATED"
    local status_color = COLOR_YELLOW
    local rec_text = "Press [i] to begin interrogation"
    local rec_color = COLOR_LIGHTGREEN
    
    if watch then
        if watch.status == 'active' or watch.status == 'dispatched' then
            status_text = "INTERROGATION IN PROGRESS"
            status_color = COLOR_LIGHTGREEN
            rec_text = "Captain on the way."
            rec_color = COLOR_DARKGREY
        elseif watch.status == 'confessed' then
            status_text = "CONFESSED"
            status_color = COLOR_GREEN
            rec_text = "Intel extracted. Press [k] to execute or [p] to pardon."
            rec_color = COLOR_CYAN
        elseif watch.status == 'concluded' then
            status_text = "CONCLUDED"
            status_color = COLOR_CYAN
            rec_text = "Investigation complete."
            rec_color = COLOR_DARKGREY
        end
    end
    
    -- Check implicated count from game history events
    local hf = df.historical_figure.find(poi.unit.hist_figure_id)
    local implicated_count = 0
    if hf then
        local events = df.global.world.history.events
        for i = #events - 1, 0, -1 do
            local event = events[i]
            if event.year < df.global.cur_year - 5 then break end
            if df.history_event_hf_interrogatedst:is_instance(event) then
                pcall(function()
                    local evt_hf = event.target_hf or event.subject_hf
                    if evt_hf == hf.id then
                        implicated_count = implicated_count + #event.implicated_hfs
                    end
                end)
            end
        end
    end
    if implicated_count > 0 and watch and watch.status == 'confessed' then
        rec_text = "Implicated " .. implicated_count .. " associate(s). Keep digging."
        rec_color = COLOR_LIGHTRED
    end
    
    -- Intrigue summary
    local idata = hf and getHfIntrigueData(hf)
    local strategy_text = ""
    if idata and idata.is_villain then
        -- Find the most dangerous strategy among actors
        local danger_map = {assassinate=3, corrupt=2, obey=1}
        local worst_strategy = ""
        local worst_rank = 0
        for _, actor in ipairs(idata.actors) do
            local sname = actor.strategy_name:lower()
            if danger_map[sname] and danger_map[sname] > worst_rank then
                worst_rank = danger_map[sname]
                worst_strategy = actor.strategy_name:gsub("_", " ")
            end
        end
        if worst_strategy ~= "" then
            strategy_text = "Strategy: " .. worst_strategy
        end
    end
    
    -- Category badge
    local cat_badge, badge_color = getCategoryBadge(poi.category)
    
    -- Threat display (use boosted score if available to reflect actual priority)
    local effective_score = poi.poi_score or poi.score or 0
    local threat_color = COLOR_DARKGREY
    if poi.threat == 'High' or effective_score >= 300 then threat_color = COLOR_LIGHTRED
    elseif poi.threat == 'Medium' or effective_score >= 100 then threat_color = COLOR_YELLOW end
    
    -- Clean up verbose names by stripping professions
    local clean_name = (poi.name or ""):match("([^,]+)") or poi.name
    local clean_mname = poi.mastermind_name and poi.mastermind_name:match("([^,]+)") or poi.mastermind_name
    
    local profession = (poi.name or ""):match(",%s*(.+)")
    if profession then
        -- Capitalize words
        profession = profession:gsub("(%a)([%w_']*)", function(first, rest)
            return first:upper() .. rest:lower()
        end)
    end

    -- Build the card rows
    local border = string.char(205):rep(100)
    local title_label = " PERSON OF INTEREST"
    if total_pois and total_pois > 1 then
        title_label = title_label .. string.format(" (%d/%d)", PERSISTENT_UI.poi_index or 1, total_pois)
    end
    
    -- Top border
    table.insert(choices, {
        text = {{text = border, pen = COLOR_YELLOW}},
        data = poi,  -- Selectable: sets selected_suspect
    })
    
    -- Name row
    table.insert(choices, {
        text = {
            {text = " " .. string.char(15) .. title_label .. ": ", pen = COLOR_YELLOW},
            {text = clean_name, pen = COLOR_WHITE},
            {text = "  ", pen = COLOR_DARKGREY},
            {text = cat_badge, pen = badge_color},
        },
        data = poi,
    })
    
    if profession then
        table.insert(choices, {
            text = {
                {text = "   Profession: ", pen = COLOR_GREY},
                {text = profession, pen = COLOR_LIGHTCYAN},
            },
            data = poi,
        })
    end
    
    -- Mastermind context row (Option C: convicted network link)
    if poi.mastermind_name then
        local mstatus = poi.mastermind_status or "CONVICTED"
        local mstatus_display = mstatus == "DEAD" and "[DEAD]" or ("[" .. mstatus .. "]")
        local mstatus_color = (mstatus == "DEAD") and COLOR_RED or COLOR_LIGHTRED
        table.insert(choices, {
            text = {
                {text = "   Part of: ", pen = COLOR_GREY},
                {text = clean_mname .. "'s network", pen = COLOR_LIGHTMAGENTA},
                {text = "  " .. mstatus_display, pen = mstatus_color},
            },
            data = poi,
        })
    end
    
    -- Threat + Strategy row
    local threat_str = string.upper(poi.threat or "Unknown")
    local threat_display_score = poi.poi_score or poi.score or 0
    if poi.mastermind_name then
        threat_str = threat_str .. " (NETWORK SUSPECT)"
    end
    local threat_row = {
        {text = "   Threat: ", pen = COLOR_GREY},
        {text = threat_str, pen = threat_color},
        {text = "  [" .. threat_display_score .. " pts]", pen = COLOR_BROWN},
    }
    if strategy_text ~= "" then
        table.insert(threat_row, {text = "  |  ", pen = COLOR_GREY})
        table.insert(threat_row, {text = strategy_text, pen = COLOR_YELLOW})
    end
    table.insert(choices, {text = threat_row, data = poi})
    
    -- Status row
    table.insert(choices, {
        text = {
            {text = "   Status: ", pen = COLOR_GREY},
            {text = status_text, pen = status_color},
        },
        data = poi,
    })
    
    -- Override recommendation for network-linked POI
    if poi.mastermind_name and (not watch or watch.status ~= 'confessed') then
        local target_name = clean_mname or poi.mastermind_name
        local mstatus = poi.mastermind_status or "CONVICTED"
        local status_phrase = (mstatus == "DEAD") and "the remnants of " or ""
        rec_text = "Interrogate " .. poi.first_name .. " to dismantle " .. status_phrase .. target_name .. "'s network. Press [i]."
        rec_color = COLOR_LIGHTGREEN
    end
    
    -- Recommendation row
    table.insert(choices, {
        text = {
            {text = "   " .. string.char(16) .. " ", pen = COLOR_YELLOW},
            {text = rec_text, pen = rec_color},
        },
        data = poi,
    })
    
    -- Bottom border
    table.insert(choices, {
        text = {{text = border, pen = COLOR_YELLOW}},
        data = poi,
    })
    
    -- Spacer
    table.insert(choices, {text = NEWLINE, data = nil})
    
    return choices
end

-- ===========================
-- Build Network List
-- ===========================


function JusticeHQ:buildNetworkChoices()
    local list_choices = {}
    
    -- Law Enforcement Status Bar
    local show_guard_warnings = true
    pcall(function() show_guard_warnings = require('plugins.overlay').isOverlayEnabled('gui/justice-hq.guard_warnings') end)
    if show_guard_warnings then
        local gs = getGuardSquadStatus()
    if gs.captain then
        -- Captain job display
        local job_display = gs.captain_job
        local job_color = COLOR_LIGHTGREEN
        if job_display == "IDLE" then
            job_display = "AVAILABLE"
            job_color = COLOR_LIGHTGREEN
        elseif job_display == "InterrogateSubject" then
            job_display = "INTERROGATING"
            job_color = COLOR_LIGHTCYAN
        elseif job_display == "Sleep" or job_display == "Rest" then
            job_display = "SLEEPING"
            job_color = COLOR_YELLOW
        elseif job_display == "Eat" or job_display == "Drink" then
            job_display = "EATING"
            job_color = COLOR_YELLOW
        elseif job_display == "AttackBuilding" or job_display == "AttackUnit" or job_display == "CombatTraining" then
            job_display = "IN COMBAT"
            job_color = COLOR_LIGHTRED
        else
            job_display = job_display:gsub("(%u)", " %1"):gsub("^%s+", ""):upper()
            job_color = COLOR_BROWN
        end
        
        -- Title (capitalize first letter of each word)
        local title = (gs.title or "captain of the guard"):gsub("(%a)([%w_']*)", function(f, r) return f:upper() .. r end)
        
        -- Squad strength (Sheriff is solo by design; Captain can have a squad)
        local squad_text, squad_color, squad_hint
        if gs.is_sheriff then
            squad_text = "SOLO LAW ENFORCEMENT"
            squad_color = COLOR_CYAN
            squad_hint = "  Promotes to Captain of the Guard at 50 pop"
        elseif gs.squad_id < 0 then
            squad_text = "NO SQUAD"
            squad_color = COLOR_LIGHTRED
            squad_hint = "  " .. string.char(16) .. " Assign a squad via Military screen"
        elseif gs.members_filled <= 1 then
            squad_text = "UNDERSTAFFED (" .. gs.members_filled .. "/" .. gs.squad_size .. ")"
            squad_color = COLOR_YELLOW
            squad_hint = nil
        else
            squad_text = gs.members_filled .. "/" .. gs.squad_size .. " (" .. gs.members_idle .. " idle)"
            squad_color = COLOR_LIGHTGREEN
            squad_hint = nil
        end
        
        table.insert(list_choices, {
            text = {
                {text = " " .. string.char(15) .. " ", pen = COLOR_LIGHTCYAN},
                {text = title .. ": ", pen = COLOR_GREY},
                {text = gs.captain_name, pen = COLOR_WHITE},
                {text = "  [", pen = COLOR_GREY},
                {text = job_display, pen = job_color},
                {text = "]", pen = COLOR_GREY},
            },
            data = nil,
            search_key = "",
        })
        local guard_row = {
            {text = "   Fortress Guard: ", pen = COLOR_GREY},
            {text = squad_text, pen = squad_color},
        }
        if squad_hint then
            table.insert(guard_row, {text = squad_hint, pen = COLOR_YELLOW})
        end
        table.insert(list_choices, {
            text = guard_row,
            data = nil,
            search_key = "",
        })
        -- Warning if Captain has a squad but it's understaffed
        if not gs.is_sheriff and gs.squad_id >= 0 and gs.members_filled <= 1 then
            table.insert(list_choices, {
                text = {
                    {text = "   " .. string.char(16) .. " ", pen = COLOR_YELLOW},
                    {text = "Arrests will stall. Assign guards to enforce warrants.", pen = COLOR_YELLOW},
                },
                data = nil,
                search_key = "",
            })
        end
        table.insert(list_choices, {
            text = {{text = string.char(196):rep(100), pen = COLOR_GREY}},
            data = nil,
            search_key = "",
        })
    else
        table.insert(list_choices, {
            text = {
                {text = " " .. string.char(15) .. " ", pen = COLOR_LIGHTRED},
                {text = "NO LAW ENFORCEMENT", pen = COLOR_LIGHTRED},
                {text = "  " .. string.char(16) .. " Appoint a Captain of the Guard or Sheriff (n)", pen = COLOR_YELLOW},
            },
            data = nil,
            search_key = "",
        })
        table.insert(list_choices, {
            text = {{text = string.char(196):rep(100), pen = COLOR_GREY}},
            data = nil,
            search_key = "",
        })
    end
    end
    
    -- Person of Interest card at the top
    local show_poi = true
    pcall(function() show_poi = require('plugins.overlay').isOverlayEnabled('gui/justice-hq.person_of_interest') end)
    if show_poi then
        local poi, poi_count = self:calculatePOI()
        self.poi_total = poi_count or 0
        local poi_card = self:buildPOICard(poi, poi_count)
        for _, c in ipairs(poi_card) do
            table.insert(list_choices, c)
        end
    end
    
    local villain_networks = {}  -- keyed by villain hf_id
    local unaffiliated = {}
    
    -- Build a lookup: hf_id -> suspect data
    local hf_to_suspect = {}
    for _, s in ipairs(self.suspects) do
        if s.unit.hist_figure_id ~= -1 then
            hf_to_suspect[s.unit.hist_figure_id] = s
        end
    end
    
    -- For each suspect, check if they have an intrigue perspective (meaning they ARE a villain/mastermind)
    local all_network_actors = {}
    local non_villain_suspects = {}
    
    for _, s in ipairs(self.suspects) do
        local hf = df.historical_figure.find(s.unit.hist_figure_id)
        if hf then
            local idata = getHfIntrigueData(hf)
            if idata.is_villain and (idata.plot_count > 0 or idata.actor_count > 0) then
                -- This suspect IS a villain mastermind with their own perspective
                local network = {
                    mastermind = s,
                    plots = idata.plots,
                    actors = idata.actors,
                    plot_count = idata.plot_count,
                }
                villain_networks[s.unit.hist_figure_id] = network
                
                -- Record all actors in this network for O(1) lookup
                for _, actor in ipairs(idata.actors) do
                    if actor.hf_1 ~= -1 then all_network_actors[actor.hf_1] = true end
                    if actor.hf_2 ~= -1 then all_network_actors[actor.hf_2] = true end
                end
            else
                table.insert(non_villain_suspects, s)
            end
        end
    end
    
    -- Check if non-villains appear as a target in any villain's network
    for _, s in ipairs(non_villain_suspects) do
        if not all_network_actors[s.unit.hist_figure_id] then
            table.insert(unaffiliated, s)
        end
    end
    
    -- Sort and filter villain networks
    local sorted_networks = {}
    local filter_mode = PERSISTENT_UI.network_filter or 1
    for hf_id, network in pairs(villain_networks) do
        local include = false
        if filter_mode == 3 then
            include = true
        elseif filter_mode == 1 then
            include = network.plot_count > 0
        elseif filter_mode == 2 then
            include = #network.actors >= 3
        end
        if include then
            table.insert(sorted_networks, network)
        end
    end
    local sort_mode = self.subviews.network_sort_cycle and self.subviews.network_sort_cycle:getOptionValue() or 1
    if sort_mode == 1 then
        table.sort(sorted_networks, function(a, b) return #a.actors > #b.actors end)
    elseif sort_mode == 2 then
        table.sort(sorted_networks, function(a, b) return a.mastermind.first_name < b.mastermind.first_name end)
    end
    
    -- Render villain networks
    local net_idx = 0
    for _, network in ipairs(sorted_networks) do
        net_idx = net_idx + 1
        local plot_summary = network.plot_count > 0 and (network.plot_count .. " Active Plot(s)") or "No Active Plots"
        local part1 = string.format(" %s NETWORK #%d: ", string.char(196):rep(3), net_idx)
        local part2 = network.mastermind.first_name
        local part3 = string.format(" %s %s ", string.char(196):rep(3), plot_summary)
        
        local total_len = #part1 + #part2 + #part3
        if total_len < 100 then
            part3 = part3 .. string.char(196):rep(100 - total_len)
        end
        
        table.insert(list_choices, {
            text = {
                {text = part1, pen = COLOR_LIGHTBLUE},
                {text = part2, pen = COLOR_WHITE},
                {text = part3, pen = COLOR_LIGHTBLUE}
            },
            data = network.mastermind,
            tooltip_info = {type = 'mastermind', name = network.mastermind.first_name}
        })
        
        -- Show plots
        for _, plot in ipairs(network.plots) do
            local status = plot.on_hold and " [ON HOLD]" or " [ACTIVE]"
            local status_color = plot.on_hold and COLOR_DARKGREY or COLOR_LIGHTRED
            local plot_text = {
                {text = "   " .. string.char(16) .. " Plot: ", pen = COLOR_DARKGREY},
                {text = plot.type_name:gsub("_", " "), pen = PLOT_COLORS[plot.type_name] or COLOR_YELLOW},
                {text = status, pen = status_color},
            }
            table.insert(list_choices, {text = plot_text, data = nil, tooltip_info = {type = 'plot', plot_type = plot.type_name, on_hold = plot.on_hold}})
        end
        
        -- Show actors in this network
        for _, actor in ipairs(network.actors) do
            local target_name = "Unknown"
            local target_s = nil
            -- Try to resolve the actor to a known suspect
            if hf_to_suspect[actor.hf_1] then
                target_name = hf_to_suspect[actor.hf_1].first_name
                target_s = hf_to_suspect[actor.hf_1]
            elseif actor.hf_1 ~= -1 then
                local target_hf = df.historical_figure.find(actor.hf_1)
                if target_hf then
                    pcall(function() 
                        target_name = dfhack.translation.translateName(target_hf.name)
                        if target_name == "" then target_name = dfhack.translation.translateName(target_hf.name, true) end
                    end)
                    if not target_name or target_name == "" then target_name = "Unknown" end
                end
            end
            
            local role_display = actor.role_name:gsub("_", " ")
            local strategy_display = actor.strategy_name:gsub("_", " ")
            
            local cat_badge = ""
            local badge_color = COLOR_DARKGREY
            local name_color = COLOR_WHITE
            if target_s then
                cat_badge, badge_color = getCategoryBadge(target_s.category)
                name_color = (badge_color == COLOR_DARKGREY) and COLOR_WHITE or badge_color
            end
            
            local text_arr = {
                {text = string.format("   %s %-32s ", string.char(16), target_name), pen = name_color},
                {text = string.format("%-22s ", role_display), pen = ROLE_COLORS[actor.role_name] or COLOR_LIGHTRED},
                {text = cat_badge, pen = badge_color},
                NEWLINE,
                {text = "       Strategy: ", pen = COLOR_DARKGREY},
                {text = strategy_display, pen = STRATEGY_COLORS[actor.strategy_name] or COLOR_GREY},
            }
            -- Investigation progress markers
            local marker_added = false
            if target_s then
                if isConvictable(target_s) then
                    table.insert(text_arr, {text = "  [CONVICTABLE]", pen = COLOR_LIGHTRED})
                    marker_added = true
                end
                
                local watch = interrogation_watchlist[target_s.unit.id]
                if watch then
                    local status_tag = ""
                    local status_color = COLOR_DARKGREY
                    if watch.status == 'active' or watch.status == 'dispatched' then
                        status_tag = "  [INTERROGATING]"
                        status_color = COLOR_LIGHTGREEN
                    elseif watch.status == 'confessed' then
                        status_tag = "  [CONFESSED]"
                        status_color = COLOR_GREEN
                    elseif watch.status == 'concluded' then
                        status_tag = "  [CONCLUDED]"
                        status_color = COLOR_CYAN
                    end
                    if status_tag ~= "" then
                        table.insert(text_arr, {text = status_tag, pen = status_color})
                        marker_added = true
                    end
                elseif dfhack.units.isDead(target_s.unit) then
                    table.insert(text_arr, {text = "  [DEAD]", pen = COLOR_RED})
                    marker_added = true
                end
            end
            -- Fallback: check game-native interrogation history for actors not in watchlist
            if not marker_added then
                local check_hf_id = actor.hf_1 ~= -1 and actor.hf_1 or actor.hf_2
                if check_hf_id and check_hf_id ~= -1 and INTERROGATION_HISTORY_CACHE then
                    local icount = INTERROGATION_HISTORY_CACHE[check_hf_id]
                    if icount and icount > 0 then
                        table.insert(text_arr, {text = "  [INTERROGATED x" .. icount .. "]", pen = COLOR_GREY})
                    end
                end
            end
            table.insert(list_choices, {text = text_arr, data = target_s, tooltip_info = {type = 'actor', role = actor.role_name, strategy = actor.strategy_name}})
        end
        table.insert(list_choices, {text = NEWLINE, data = nil})
    end
    
    if #unaffiliated > 0 then
        local header = string.format(" %s UNAFFILIATED SUSPECTS %s", string.char(196):rep(3), string.char(196):rep(72))
        table.insert(list_choices, {text = {{text = header, pen = COLOR_LIGHTBLUE}}, data = nil})
        for _, s in ipairs(unaffiliated) do
            local cat_badge, badge_color = getCategoryBadge(s.category)
            
            local crimes_summary = "No crimes on file"
            if s.crime_data and #s.crime_data.crimes_list > 0 then
                local t = {}
                for i, c in ipairs(s.crime_data.crimes_list) do
                    if i <= 2 then table.insert(t, getCrimeName(c.mode)) end
                end
                crimes_summary = table.concat(t, ", ")
                if #s.crime_data.crimes_list > 2 then crimes_summary = crimes_summary .. " (+" .. (#s.crime_data.crimes_list - 2) .. ")" end
            end
            
            local text_arr = {
                {text = string.format("   %-40s", s.first_name .. ", " .. s.prof), pen = COLOR_WHITE},
                {text = "           "},
                {text = cat_badge, pen = badge_color},
                NEWLINE,
                {text = string.format("       Crimes: %s", crimes_summary), pen = COLOR_DARKGREY},
            }
            table.insert(list_choices, {text = text_arr, data = s})
        end
    end
    
    if #list_choices == 0 then
        table.insert(list_choices, {
            text = {{text = "  No networks detected.", pen = COLOR_GREY}},
            data = nil,
        })
    end
    
    return list_choices
end

function JusticeHQ:onSelectSuspect(idx, choice)
    -- Don't let auto-select during init overwrite the saved suspect
    if (not self.init_complete or self.rebuilding_tab) and GLOBAL_SELECTED_SUSPECT_ID then return end
    if not choice or not choice.data then
        self.selected_suspect = nil
        GLOBAL_SELECTED_SUSPECT_ID = nil
        return
    end
    self.selected_suspect = choice.data
    GLOBAL_SELECTED_SUSPECT_ID = choice.data.unit.id
end

function JusticeHQ:onSubmitSuspect(idx, choice)
    self:onSelectSuspect(idx, choice)
    if self.selected_suspect then
        self:onOpenCaseFile(idx, choice)
    end
end

function JusticeHQ:onSelectWarrant(idx, choice)
    self:onSelectSuspect(idx, choice)
end

function JusticeHQ:onSubmitWarrant(idx, choice)
    self:onSelectSuspect(idx, choice)
    if self.selected_suspect then
        self:onOpenCaseFile(idx, choice)
    end
end

function JusticeHQ:onSelectCase(idx, choice)
    -- Don't let auto-select during init overwrite the saved suspect
    if (not self.init_complete or self.rebuilding_tab) and GLOBAL_SELECTED_SUSPECT_ID then return end
    
    -- Cases store a crime object in choice.data
    -- We try to find the accused unit and set them as selected_suspect
    if not choice or not choice.data then return end
    local crime = choice.data
    if crime.accused ~= -1 then
        -- Try to find the unit directly by unit ID first
        local unit = df.unit.find(crime.accused)
        -- Fallback: find via HF ID
        if not unit and crime.accused_hf and crime.accused_hf.hfid ~= -1 then
            local hf = df.historical_figure.find(crime.accused_hf.hfid)
            if hf and hf.unit_id >= 0 then
                unit = df.unit.find(hf.unit_id)
            end
        end
        if unit and dfhack.units.isActive(unit) then
            local race_name = 'unknown'
            pcall(function()
                local raw = df.creature_raw.find(unit.race)
                if raw then race_name = raw.name[0] end
            end)
            local gender = ''
            if unit.sex == 0 then gender = string.char(12)
            elseif unit.sex == 1 then gender = string.char(11) end
            local full_name = dfhack.translation.translateName(dfhack.units.getVisibleName(unit))
            if not full_name or full_name == "" then full_name = dfhack.units.getReadableName(unit) end
            local first_name = full_name -- full untranslated name used everywhere
            local c_category, c_is_criminal_org = getUnitCategoryAndOrg(unit)
            self.selected_suspect = {
                unit = unit,
                first_name = first_name,
                name = full_name,
                short_name = first_name .. ' (' .. race_name .. ')',
                prof = dfhack.units.getProfessionName(unit),
                race = race_name,
                gender = gender,
                threat = 'Medium',
                reason_lines = {'Accused of a crime.'},
                category = c_category,
                is_criminal_org = c_is_criminal_org,
                score = 0,
                crime_data = getUnitCrimeData(unit),
            }
            local evidence, score = self:buildEvidence(self.selected_suspect)
            self.selected_suspect.evidence = evidence
            self.selected_suspect.score = score
            GLOBAL_SELECTED_SUSPECT_ID = self.selected_suspect.unit.id
            return
        end
    end
end

function JusticeHQ:onSubmitCase(idx, choice)
    self:onSelectCase(idx, choice)
    if self.selected_suspect then
        self:onOpenCaseFile(idx, {data = self.selected_suspect})
    else
        cihq_announce("CI-HQ: No accused found for this case. The suspect may have left the map.", COLOR_YELLOW, true)
    end
end

function JusticeHQ:onSelectConvict(idx, choice)
    if (not self.init_complete or self.rebuilding_tab) and GLOBAL_SELECTED_SUSPECT_ID then return end
    if not choice or not choice.data then
        self.selected_suspect = nil
        GLOBAL_SELECTED_SUSPECT_ID = nil
        return
    end
    self.selected_suspect = choice.data
    GLOBAL_SELECTED_SUSPECT_ID = choice.data.unit.id
end

function JusticeHQ:onSubmitConvict(idx, choice)
    self:onSelectConvict(idx, choice)
    if self.selected_suspect then
        self:onOpenCaseFile(idx, choice)
    end
end

function JusticeHQ:onSelectNetwork(idx, choice)
    if (not self.init_complete or self.rebuilding_tab) and GLOBAL_SELECTED_SUSPECT_ID then return end
    if not choice or not choice.data then
        self.selected_suspect = nil
        GLOBAL_SELECTED_SUSPECT_ID = nil
    else
        self.selected_suspect = choice.data
        GLOBAL_SELECTED_SUSPECT_ID = choice.data.unit.id
    end
    -- Dynamic tooltip: update guidance header based on selected row
    local guidance = self.subviews.network_guidance
    if guidance then
        local default_text = 'Select an actor and press Enter for the dossier, or use the actions below.'
        if choice and choice.tooltip_info then
            local info = choice.tooltip_info
            if info.type == 'plot' then
                local desc = PLOT_TOOLTIPS[info.plot_type]
                if desc then
                    local plot_color = PLOT_COLORS[info.plot_type] or COLOR_YELLOW
                    guidance:setText({
                        {text = info.plot_type:gsub('_', ' ') .. ':', pen = plot_color},
                        NEWLINE,
                        {text = desc, pen = COLOR_GREY},
                    })
                    return
                end
            elseif info.type == 'actor' then
                local role_desc = ROLE_TOOLTIPS[info.role]
                if role_desc then
                    local role_color = ROLE_COLORS[info.role] or COLOR_LIGHTRED
                    guidance:setText({
                        {text = info.role:gsub('_', ' ') .. ':', pen = role_color},
                        NEWLINE,
                        {text = role_desc, pen = COLOR_GREY},
                    })
                    return
                end
            end
        end
        guidance:setText({{text = default_text, pen = COLOR_DARKGREY}})
    end
end

function JusticeHQ:onSubmitNetwork(idx, choice)
    if not choice or not choice.data then
        return
    end
    self.selected_suspect = choice.data
    self:onOpenCaseFile(idx, choice)
end

function JusticeHQ:onOpenCaseFile(idx, choice)
    if not choice or not choice.data then return end
    local s = choice.data

    -- Build case file text
    local lines = {}

    -- Header
    table.insert(lines, {text = "CASE FILE: ", pen = COLOR_LIGHTBLUE})
    table.insert(lines, {text = s.name, pen = COLOR_WHITE})
    table.insert(lines, NEWLINE)
    table.insert(lines, {text = s.prof, pen = COLOR_CYAN})
    table.insert(lines, {text = " | ", pen = COLOR_DARKGREY})
    table.insert(lines, {text = s.race, pen = COLOR_GREY})
    table.insert(lines, {text = " ", pen = COLOR_GREY})
    table.insert(lines, {text = s.gender, pen = COLOR_GREY})
    if s.category ~= 'citizen' then
        table.insert(lines, {text = " | ", pen = COLOR_DARKGREY})
        table.insert(lines, {text = string.upper(s.category), pen = COLOR_LIGHTCYAN})
    end
    table.insert(lines, NEWLINE)
--    if s.category and s.category ~= 'citizen' then
--        table.insert(lines, {text = string.char(16) .. " Foreign national - cannot be sentenced through normal justice.", pen = COLOR_YELLOW})
--        table.insert(lines, NEWLINE)
--        table.insert(lines, {text = "  Use [p] Pardon to release, or [k] Execute for permanent removal.", pen = COLOR_DARKGREY})
--        table.insert(lines, NEWLINE)
--    end

    -- Check for pending sentences
    local pending_sentences = {}
    for _, p in ipairs(df.global.plotinfo.punishments) do
        if p.criminal == s.unit.id then
            table.insert(pending_sentences, p)
        end
    end
    
    if #pending_sentences > 0 then
        table.insert(lines, NEWLINE)
        table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
        table.insert(lines, NEWLINE)
        table.insert(lines, {text = "PENDING SENTENCES:", pen = COLOR_LIGHTRED})
        table.insert(lines, NEWLINE)
        
        local total_beatings = 0
        local total_strikes = 0
        local total_prison = 0
        
        for _, p in ipairs(pending_sentences) do
            if p.beating > 0 then total_beatings = total_beatings + 1 end
            if p.hammer_strikes > 0 then total_strikes = total_strikes + p.hammer_strikes end
            if p.prison_counter > 0 then total_prison = total_prison + math.ceil(p.prison_counter / 3360) end
        end
        
        if total_beatings > 0 then
            local word = total_beatings == 1 and "scheduled beating" or "scheduled beatings"
            table.insert(lines, {text = "  " .. string.char(16) .. " " .. total_beatings .. " " .. word, pen = COLOR_LIGHTRED})
            table.insert(lines, NEWLINE)
        end
        if total_strikes > 0 then
            local word = total_strikes == 1 and "hammer strike" or "hammer strikes"
            table.insert(lines, {text = "  " .. string.char(16) .. " " .. total_strikes .. " " .. word, pen = COLOR_RED})
            table.insert(lines, NEWLINE)
        end
        if total_prison > 0 then
            local word = total_prison == 1 and "month in jail" or "months in jail"
            table.insert(lines, {text = "  " .. string.char(16) .. " " .. total_prison .. " " .. word, pen = COLOR_YELLOW})
            table.insert(lines, NEWLINE)
        end
    end

    -- Detention state (vanilla cage/chain)
    if s.unit.flags1.caged or s.unit.flags1.chained then
        table.insert(lines, {text = "Detention: ", pen = COLOR_GREY})
        table.insert(lines, {text = s.unit.flags1.caged and "CAGED" or "CHAINED", pen = COLOR_LIGHTMAGENTA})
        if #pending_sentences == 0 then
            table.insert(lines, {text = " (no active sentence)", pen = COLOR_DARKGREY})
        end
        table.insert(lines, NEWLINE)
    end

    -- Threat score
    table.insert(lines, NEWLINE)
    local threat_color = COLOR_DARKGREY
    if s.threat == 'High' then threat_color = COLOR_LIGHTRED
    elseif s.threat == 'Medium' then threat_color = COLOR_YELLOW end
    table.insert(lines, {text = "Threat Level: ", pen = COLOR_GREY})
    table.insert(lines, {text = string.upper(s.threat), pen = threat_color})
    table.insert(lines, {text = "  (Score: " .. s.score .. ")", pen = COLOR_GREY})
    table.insert(lines, NEWLINE)

    -- Network Connections (Intrigue Data)
    local hf = df.historical_figure.find(s.unit.hist_figure_id)
    if hf then
        local idata = getHfIntrigueData(hf)
        if idata.no_armok_locked then
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "INTELLIGENCE NETWORK:", pen = COLOR_LIGHTBLUE})
            table.insert(lines, NEWLINE)
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "  [ CLASSIFIED ]", pen = COLOR_LIGHTRED})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "  Subject has not confessed to espionage.", pen = COLOR_DARKGREY})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "  Interrogate them to reveal the network.", pen = COLOR_DARKGREY})
            table.insert(lines, NEWLINE)
        elseif idata.is_villain then
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "INTELLIGENCE NETWORK:", pen = COLOR_LIGHTBLUE})
            table.insert(lines, NEWLINE)
            
            -- Show plots
            if idata.plot_count > 0 then
                table.insert(lines, NEWLINE)
                table.insert(lines, {text = " Active Plots:", pen = COLOR_CYAN})
                table.insert(lines, NEWLINE)
                for _, plot in ipairs(idata.plots) do
                    local status = plot.on_hold and " [ON HOLD]" or " [ACTIVE]"
                    local status_color = plot.on_hold and COLOR_DARKGREY or COLOR_LIGHTRED
                    table.insert(lines, {text = " " .. string.char(16) .. " ", pen = COLOR_DARKGREY})
                    table.insert(lines, {text = plot.type_name:gsub("_", " "), pen = PLOT_COLORS[plot.type_name] or COLOR_YELLOW})
                    table.insert(lines, {text = status, pen = status_color})
                    table.insert(lines, NEWLINE)
                end
            end
            
            -- Show known actors
            if idata.actor_count > 0 then
                table.insert(lines, NEWLINE)
                table.insert(lines, {text = " Known Actors (" .. idata.actor_count .. "):", pen = COLOR_CYAN})
                table.insert(lines, NEWLINE)
                for _, actor in ipairs(idata.actors) do
                    local target_name = "Unknown"
                    if actor.hf_1 ~= -1 then
                        local target_hf = df.historical_figure.find(actor.hf_1)
                        if target_hf then
                            local target_unit = df.unit.find(target_hf.unit_id)
                            if target_unit then
                                pcall(function() target_name = dfhack.units.getReadableName(target_unit) end)
                            end
                            if target_name == "Unknown" then
                                pcall(function() target_name = dfhack.translation.translateName(target_hf.name) end)
                            end
                        end
                    end
                    local role_display = actor.role_name:gsub("_", " ")
                    local strategy_display = actor.strategy_name:gsub("_", " ")
                    table.insert(lines, {text = " " .. string.char(16) .. " ", pen = COLOR_DARKGREY})
                    table.insert(lines, {text = target_name, pen = COLOR_WHITE})
                    table.insert(lines, {text = " <" .. role_display .. ">", pen = ROLE_COLORS[actor.role_name] or COLOR_LIGHTRED})
                    table.insert(lines, NEWLINE)
                    table.insert(lines, {text = "   Strategy: ", pen = COLOR_DARKGREY})
                    table.insert(lines, {text = strategy_display, pen = STRATEGY_COLORS[actor.strategy_name] or COLOR_GREY})
                    table.insert(lines, NEWLINE)
                end
            end
        end
    end

    -- Chronological summary from crime records
    if s.crime_data and #s.crime_data.crimes_list > 0 then
        table.insert(lines, NEWLINE)
        table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
        table.insert(lines, NEWLINE)
        table.insert(lines, {text = "CHRONOLOGY:", pen = COLOR_LIGHTBLUE})
        table.insert(lines, NEWLINE)
        table.insert(lines, NEWLINE)
        for _, crime in ipairs(s.crime_data.crimes_list) do
            local crime_name = getCrimeName(crime.mode)
            local committed = dfDateString(crime.event_year, crime.event_time)
            local discovered = dfDateString(crime.discovered_year, crime.discovered_time)
            table.insert(lines, {text = " " .. string.char(16) .. " ", pen = COLOR_DARKGREY})
            table.insert(lines, {text = crime_name, pen = COLOR_WHITE})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "   Committed: ", pen = COLOR_DARKGREY})
            table.insert(lines, {text = committed, pen = COLOR_YELLOW})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "   Discovered: ", pen = COLOR_DARKGREY})
            table.insert(lines, {text = discovered, pen = COLOR_CYAN})
            table.insert(lines, NEWLINE)
        end
    end

    -- Evidence
    table.insert(lines, NEWLINE)
    table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
    table.insert(lines, NEWLINE)
    table.insert(lines, {text = "EVIDENCE:", pen = COLOR_LIGHTBLUE})
    table.insert(lines, NEWLINE)
    table.insert(lines, NEWLINE)

    if s.evidence and #s.evidence > 0 then
        for i, ev in ipairs(s.evidence) do
            -- Fixed-width point prefix for alignment
            local pts_str
            if ev.pts > 0 then
                pts_str = string.format("+%d", ev.pts)
            elseif ev.pts < 0 then
                pts_str = string.format("%d", ev.pts)
            else
                pts_str = "---"
            end
            local prefix = " " .. string.char(16) .. " [" .. string.format("%-4s", pts_str) .. "] "
            -- Color the point bracket by severity
            local pts_color = COLOR_DARKGREY
            if ev.pts >= 100 then pts_color = COLOR_LIGHTRED
            elseif ev.pts >= 50 then pts_color = COLOR_YELLOW
            elseif ev.pts >= 15 then pts_color = COLOR_CYAN
            elseif ev.pts < 0 then pts_color = COLOR_GREEN
            end
            table.insert(lines, {text = prefix, pen = pts_color})
            table.insert(lines, {text = ev.text, pen = ev.color})
            table.insert(lines, NEWLINE)
            if ev.detail then
                -- Word-wrap detail text at ~68 chars to fit window
                local indent = "       "
                local max_w = 68
                local words = {}
                for w in ev.detail:gmatch("%S+") do table.insert(words, w) end
                local cur_line = indent
                for _, w in ipairs(words) do
                    if #cur_line + 1 + #w > max_w and cur_line ~= indent then
                        table.insert(lines, {text = cur_line, pen = COLOR_GREY})
                        table.insert(lines, NEWLINE)
                        cur_line = indent .. w
                    else
                        if cur_line == indent then
                            cur_line = cur_line .. w
                        else
                            cur_line = cur_line .. " " .. w
                        end
                    end
                end
                if cur_line ~= indent then
                    table.insert(lines, {text = cur_line, pen = COLOR_GREY})
                    table.insert(lines, NEWLINE)
                end
            end
            
            if ev.op_notes and #ev.op_notes > 0 then
                for _, note in ipairs(ev.op_notes) do
                    local indent = "         " -- 9 spaces for bullet
                    local max_w = 68
                    local words = {}
                    for w in note:gmatch("%S+") do table.insert(words, w) end
                    local cur_line = "       * " -- starting bullet
                    for _, w in ipairs(words) do
                        if #cur_line + 1 + #w > max_w and cur_line ~= "       * " and cur_line ~= indent then
                            table.insert(lines, {text = cur_line, pen = COLOR_LIGHTGREEN})
                            table.insert(lines, NEWLINE)
                            cur_line = indent .. w
                        else
                            if cur_line == "       * " or cur_line == indent then
                                cur_line = cur_line .. w
                            else
                                cur_line = cur_line .. " " .. w
                            end
                        end
                    end
                    if cur_line ~= "       * " and cur_line ~= indent then
                        table.insert(lines, {text = cur_line, pen = COLOR_LIGHTGREEN})
                        table.insert(lines, NEWLINE)
                    end
                end
            end
            -- Blank line between evidence entries
            table.insert(lines, NEWLINE)
        end
    else
        table.insert(lines, {text = "  No evidence on file.", pen = COLOR_DARKGREY})
        table.insert(lines, NEWLINE)
    end

    -- Witnesses
    local has_witnesses = false
    if s.crime_data and #s.crime_data.crimes_list > 0 then
        for _, crime in ipairs(s.crime_data.crimes_list) do
            pcall(function()
                if crime.witnesses and #crime.witnesses > 0 then
                    if not has_witnesses then
                        table.insert(lines, NEWLINE)
                        table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
                        table.insert(lines, NEWLINE)
                        table.insert(lines, {text = "WITNESSES:", pen = COLOR_LIGHTBLUE})
                        table.insert(lines, NEWLINE)
                        has_witnesses = true
                    end
                    local crime_name = getCrimeName(crime.mode)
                    table.insert(lines, {text = " " .. string.char(16) .. " For " .. crime_name .. " (Y." .. crime.event_year .. "):", pen = COLOR_CYAN})
                    table.insert(lines, NEWLINE)
                    for _, w in ipairs(crime.witnesses) do
                        local w_name = "Witness report filed"
                        pcall(function()
                            if w.witness_id and w.witness_id ~= -1 then
                                local whf = df.historical_figure.find(w.witness_id)
                                if whf then w_name = dfhack.units.getReadableName(whf) end
                            elseif w.reporter and w.reporter ~= -1 then
                                local whf = df.historical_figure.find(w.reporter)
                                if whf then w_name = dfhack.units.getReadableName(whf) end
                            end
                        end)
                        table.insert(lines, {text = "     - ", pen = COLOR_DARKGREY})
                        table.insert(lines, {text = w_name, pen = COLOR_WHITE})
                        table.insert(lines, NEWLINE)
                    end
                end
            end)
        end
    end

    -- Sentence / Conviction status
    local has_sentence = false
    for _, punishment in ipairs(df.global.plotinfo.punishments) do
        if punishment.criminal == s.unit.id then
            local is_active = (punishment.prison_counter > 0) or (punishment.beating > 0) or (punishment.hammer_strikes > 0)
            if is_active then
                if not has_sentence then
                    table.insert(lines, NEWLINE)
                    table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
                    table.insert(lines, NEWLINE)
                    table.insert(lines, {text = "SENTENCE STATUS:", pen = COLOR_LIGHTBLUE})
                    table.insert(lines, NEWLINE)
                    has_sentence = true
                end
                local TICKS_PER_SEASON_TICK = 10
                local TICKS_PER_DAY = 1200
                if punishment.prison_counter > 0 then
                    local days = math.ceil((punishment.prison_counter * TICKS_PER_SEASON_TICK) / TICKS_PER_DAY)
                    local word = days == 1 and "day" or "days"
                    table.insert(lines, {text = "  " .. string.char(16) .. " Prison: " .. days .. " " .. word .. " left", pen = COLOR_YELLOW})
                    table.insert(lines, NEWLINE)
                end
                if punishment.beating > 0 then
                    table.insert(lines, {text = "  " .. string.char(16) .. " Beatings pending: " .. punishment.beating, pen = COLOR_LIGHTRED})
                    table.insert(lines, NEWLINE)
                end
                if punishment.hammer_strikes > 0 then
                    table.insert(lines, {text = "  " .. string.char(16) .. " Hammer strikes pending: " .. punishment.hammer_strikes, pen = COLOR_RED})
                    table.insert(lines, NEWLINE)
                end
            end
        end
    end

    -- Interrogation Log (combines CI-HQ watchlist status + game history)
    local hf = df.historical_figure.find(s.unit.hist_figure_id)
    local has_log = false
    
    -- CI-HQ dispatch status
    local watch = interrogation_watchlist[s.unit.id]
    if watch and watch.status then
        if not has_log then
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
            table.insert(lines, NEWLINE)
            table.insert(lines, {text = "INTERROGATION LOG:", pen = COLOR_LIGHTBLUE})
            table.insert(lines, NEWLINE)
            has_log = true
        end
        if watch.status == 'active' or watch.status == 'dispatched' then
            table.insert(lines, {text = "  Status: ACTIVE. Captain on the way.", pen = COLOR_LIGHTGREEN})
            table.insert(lines, NEWLINE)
        elseif watch.status == 'confessed' then
            table.insert(lines, {text = "  Status: RESOLVED. The subject confessed.", pen = COLOR_LIGHTGREEN})
            table.insert(lines, NEWLINE)
        elseif watch.status == 'concluded' then
            table.insert(lines, {text = "  Status: CONCLUDED", pen = COLOR_CYAN})
            table.insert(lines, NEWLINE)
        end
    end
    
    -- Game-native interrogation reports from history events
    if hf then
        local events = df.global.world.history.events
        local reports = {}
        for i = #events - 1, 0, -1 do
            local event = events[i]
            if event.year < df.global.cur_year - 5 then break end
            if df.history_event_hf_interrogatedst:is_instance(event) then
                local evt_hf = nil
                pcall(function() evt_hf = event.target_hf or event.subject_hf end)
                if evt_hf == hf.id then
                    table.insert(reports, event)
                end
            end
        end
        if #reports > 0 then
            if not has_log then
                table.insert(lines, NEWLINE)
                table.insert(lines, {text = string.char(196):rep(40), pen = COLOR_DARKGREY})
                table.insert(lines, NEWLINE)
                table.insert(lines, {text = "INTERROGATION LOG:", pen = COLOR_LIGHTBLUE})
                table.insert(lines, NEWLINE)
                has_log = true
            end
            for _, report in ipairs(reports) do
                local interrogator_name = "Unknown"
                pcall(function()
                    local int_hf = df.historical_figure.find(report.officer_hf)
                    if int_hf then interrogator_name = dfhack.translation.translateName(int_hf.name) end
                end)
                local season = ""
                local ticks = report.seconds or 0
                if ticks < 100800 then season = "Spring"
                elseif ticks < 201600 then season = "Summer"
                elseif ticks < 302400 then season = "Autumn"
                else season = "Winter" end
                
                local implicated = #report.implicated_hfs
                local result_text = "No new intel."
                local result_color = COLOR_DARKGREY
                if implicated > 0 then
                    result_text = "Implicated " .. implicated .. " associate(s)."
                    result_color = COLOR_LIGHTRED
                end
                
                table.insert(lines, {text = "  " .. string.char(16) .. " ", pen = COLOR_DARKGREY})
                table.insert(lines, {text = season .. " " .. report.year, pen = COLOR_WHITE})
                table.insert(lines, {text = " by ", pen = COLOR_DARKGREY})
                table.insert(lines, {text = interrogator_name, pen = COLOR_CYAN})
                table.insert(lines, NEWLINE)
                table.insert(lines, {text = "    Result: ", pen = COLOR_DARKGREY})
                table.insert(lines, {text = result_text, pen = result_color})
                table.insert(lines, NEWLINE)
            end
        end
    end

    -- Set text and switch to Case File tab
    local case_file = self.subviews.case_file
    if case_file then
        case_file:setText(lines)
        -- Only updateLayout if widget is already part of view hierarchy
        if case_file.frame_body then
            case_file:updateLayout()
        end
    end
    self.subviews.pages:setSelected(6)
end

function JusticeHQ:gatherSuspects(include_all_citizens)
    initCrimeCache() -- Rebuild cache to avoid O(N*M) lag
    local suspects = {}
    local player_site = -1
    local player_entity = -1
    pcall(function() player_site = df.global.plotinfo.site_id end)
    pcall(function() player_entity = df.global.plotinfo.civ_id end)
    
    local no_armok_active = false
    pcall(function() no_armok_active = require('plugins.overlay').isOverlayEnabled('gui/justice-hq.no_armok') end)
    
    for _, unit in ipairs(df.global.world.units.active) do
        if dfhack.units.isDead(unit) or not dfhack.units.isActive(unit) then goto skip_unit end
        
        -- Scan citizens, visitors, AND residents - spies can be any of these
        local dominated = dfhack.units.isCitizen(unit)
            or dfhack.units.isVisiting(unit)
            or (dfhack.units.isOwnCiv(unit) and dfhack.units.isAlive(unit))
        if dominated and not dfhack.units.isInvader(unit) then
            local hf = df.historical_figure.find(unit.hist_figure_id)
            local is_suspect = false
            local intrigue_data = nil
            
            -- Check intrigue perspective (Fort Mode espionage data)
            if hf then
                intrigue_data = getHfIntrigueData(hf, no_armok_active)
                if intrigue_data.is_villain then
                    is_suspect = true
                end
            end
            
            -- Check crime records
            local unit_crimes = getUnitCrimeData(unit)
            if unit_crimes.times_accused > 0 then
                is_suspect = true
            end
            
            -- 'All Citizens' filter: include everyone regardless of crime/intrigue
            if include_all_citizens then
                is_suspect = true
            end
            
            if is_suspect then
                local is_child = dfhack.units.isBaby(unit) or dfhack.units.isChild(unit)
                
                local threat = "Low"
                local reason_lines = {
                    "Has a criminal record.",
                    "Check the case file."
                }
                local next_plot = "None"
                
                if intrigue_data and intrigue_data.is_villain then
                    if intrigue_data.plot_count > 0 then
                        local direct_plots = 0
                        local corruption_plots = 0
                        local potential_plots = 0
                        local support_plots = 0
                        local on_hold_direct = 0
                        local on_hold_other = 0

                        for _, p in ipairs(intrigue_data.plots) do
                            local tier = PLOT_TIER[p.type_name]
                            if tier == 'defensive' then
                                -- Counterintelligence is defensive, not a threat
                            elseif p.on_hold then
                                if tier == 'direct' then
                                    on_hold_direct = on_hold_direct + 1
                                else
                                    on_hold_other = on_hold_other + 1
                                end
                            elseif tier == 'direct' then
                                if plotTargetsFort(p, player_site, player_entity) then
                                    direct_plots = direct_plots + 1
                                else
                                    support_plots = support_plots + 1
                                end
                            elseif tier == 'corruption' then
                                corruption_plots = corruption_plots + 1
                            elseif tier == 'potential' then
                                potential_plots = potential_plots + 1
                            else
                                support_plots = support_plots + 1
                            end
                        end

                        if direct_plots > 0 then
                            threat = "High"
                            reason_lines = {
                                "Has " .. direct_plots .. " active plot(s) aimed at the fort.",
                                "Check the case file for details."
                            }
                            next_plot = "Active"
                        elseif corruption_plots > 0 or potential_plots > 0 then
                            threat = "Medium"
                            reason_lines = {
                                "Has " .. (corruption_plots + potential_plots) .. " active corruption or influence plot(s).",
                                "Nothing aimed directly at the fort yet."
                            }
                            next_plot = "Active"
                        elseif on_hold_direct > 0 then
                            threat = "Medium"
                            reason_lines = {
                                "Has " .. on_hold_direct .. " direct plot(s) on hold.",
                                "They can start again."
                            }
                            next_plot = "Dormant"
                        elseif support_plots > 0 or on_hold_other > 0 then
                            threat = "Low"
                            reason_lines = {
                                "Building a network. No attack plot active.",
                                "Check the Network tab."
                            }
                            next_plot = support_plots > 0 and "Network" or "Dormant"
                        end
                    elseif intrigue_data.actor_count > 0 then
                        threat = "Medium"
                        reason_lines = {
                            "Runs a network of " .. intrigue_data.actor_count .. " agents.",
                            "No active plots. Watch the network."
                        }
                    end
                end

                -- Low-threat suspects with no plots or crimes are just notable figures
                if threat == "Low" and not is_child and unit_crimes.times_accused == 0
                    and (not intrigue_data or not intrigue_data.is_villain or intrigue_data.plot_count == 0) then
                    reason_lines = {
                        "Flagged by intelligence, but nothing on file.",
                        "Probably just a local figure."
                    }
                end
                
                -- Get species and gender
                local race_name = "unknown"
                pcall(function()
                    local raw = df.creature_raw.find(unit.race)
                    if raw then race_name = raw.name[0] end
                end)
                local gender = ""
                if unit.sex == 0 then gender = string.char(12)
                elseif unit.sex == 1 then gender = string.char(11)
                end
                
                -- Category label
                local c_category, c_is_criminal_org = getUnitCategoryAndOrg(unit)
                
                local full_name = dfhack.translation.translateName(dfhack.units.getVisibleName(unit))
                if not full_name or full_name == "" then full_name = dfhack.units.getReadableName(unit) end
                local first_name = full_name -- full untranslated name used everywhere
                local short_name = first_name .. " (" .. race_name .. ")"
                
                table.insert(suspects, {
                    unit = unit,
                    name = full_name,
                    short_name = short_name,
                    first_name = first_name,
                    prof = dfhack.units.getProfessionName(unit),
                    race = race_name,
                    gender = gender,
                    category = c_category,
                    is_criminal_org = c_is_criminal_org,
                    threat = threat,
                    reason_lines = reason_lines,
                    next_plot = next_plot,
                    crime_data = getUnitCrimeData(unit),
                })
            end
        end
        ::skip_unit::
    end
    
    -- Sort High -> Medium -> Low
    local threat_val = {High = 3, Medium = 2, Low = 1}
    table.sort(suspects, function(a, b)
        if threat_val[a.threat] ~= threat_val[b.threat] then
            return threat_val[a.threat] > threat_val[b.threat]
        end
        return a.name < b.name
    end)
    
    return suspects
end

function JusticeHQ:invalidateEvidenceCache()
    for _, s in ipairs(self.suspects) do
        s.evidence = nil
        s.score = nil
    end
end

function JusticeHQ:refreshCurrentDossier()
    if not self.selected_suspect then return end
    local uid = self.selected_suspect.unit.id
    self:invalidateEvidenceCache()
    
    -- Refresh lists to get updated evidence/status data
    local list = self.subviews.suspect_list
    if list then
        list:setChoices(self:buildChoices())
        for idx, choice in ipairs(list:getChoices()) do
            if choice.data and choice.data.unit.id == uid then
                self.selected_suspect = choice.data
                if self.subviews.pages:getSelected() == 6 then
                    self:onOpenCaseFile(idx, choice)
                end
                return
            end
        end
    end
    
    local clist = self.subviews.convicts_list
    if clist then
        clist:setChoices(self:buildConvictChoices())
        for idx, choice in ipairs(clist:getChoices()) do
            if choice.data and choice.data.unit.id == uid then
                self.selected_suspect = choice.data
                if self.subviews.pages:getSelected() == 6 then
                    self:onOpenCaseFile(idx, choice)
                end
                return
            end
        end
    end
end

-- ===========================
-- CP437→UTF-8 converter (mixed-encoding aware)
-- DF names use CP437 single bytes; our Lua literals use UTF-8 multi-byte.
-- Scans bytes: valid UTF-8 sequences pass through, standalone high bytes → CP437 lookup.
-- ===========================



-- ===========================
-- Clipboard Export: O(n) serialization
-- Tokens on the same line are concatenated; NEWLINE creates line breaks.
-- Uses table.concat (single allocation) to avoid O(n^2) string concat.
-- ===========================

function JusticeHQ:serializeChoiceToLine(text_tokens)
    -- Serialize a choice's text tokens into a single line string.
    -- NEWLINE tokens within a choice become " | " separators (sub-rows).
    if text_tokens == NEWLINE then return '' end
    if type(text_tokens) ~= 'table' then return '' end
    
    local parts = {}
    for _, token in ipairs(text_tokens) do
        if type(token) == 'table' and token.text then
            local t = tostring(token.text)
            if t ~= '' then table.insert(parts, t) end
        elseif token == NEWLINE then
            table.insert(parts, ' | ')
        end
    end
    -- Trim trailing whitespace from each part, then join
    local line = table.concat(parts)
    return line:match('^(.-)%s*$') or line
end

function JusticeHQ:serializeLabelTokens(token_list)
    -- Serialize a Label's flat token array into clean lines.
    -- Consecutive tokens are concatenated; NEWLINE creates a line break.
    local lines = {}
    local current = {}
    
    for _, token in ipairs(token_list) do
        if token == NEWLINE then
            local line = table.concat(current)
            -- Skip empty lines that would create double-spacing
            if line:match('%S') then
                table.insert(lines, line)
            end
            current = {}
        elseif type(token) == 'table' and token.text then
            table.insert(current, tostring(token.text))
        end
    end
    -- Flush remaining
    if #current > 0 then
        local line = table.concat(current)
        if line:match('%S') then
            table.insert(lines, line)
        end
    end
    
    return lines
end

-- Shared: serialize current tab to a UTF-8 string
function JusticeHQ:serializeCurrentTab()
    local page = self.subviews.pages:getSelected()
    local lines = {}
    local tab_name = "Unknown"
    
    local list_map = {
        [1] = {name = "Suspects", view = 'suspect_list'},
        [2] = {name = "Cases", view = 'cases_list'},
        [3] = {name = "Warrants", view = 'warrants_list'},
        [4] = {name = "Prisoners", view = 'convicts_list'},
        [5] = {name = "Network", view = 'network_list'},
    }
    
    if list_map[page] then
        tab_name = list_map[page].name
        local list = self.subviews[list_map[page].view]
        if list then
            for _, choice in ipairs(list:getChoices()) do
                if choice.text then
                    local line = self:serializeChoiceToLine(choice.text)
                    if line ~= '' then
                        table.insert(lines, line)
                    end
                end
            end
        end
    elseif page == 6 then
        tab_name = "Case File"
        local case_file = self.subviews.case_file
        if case_file and case_file.text then
            lines = self:serializeLabelTokens(case_file.text)
        end
    elseif page == 7 then
        tab_name = "Intel Reports"
        local list = self.subviews.intel_list and self.subviews.intel_list.list
        if list then
            for _, choice in ipairs(list:getChoices()) do
                local e = choice.data
                if e then
                    table.insert(lines, "Subject: " .. e.subject_name .. (e.subject_occ ~= '' and (", " .. e.subject_occ) or ""))
                    table.insert(lines, "Date:    " .. e.season_str .. " " .. e.year)
                    table.insert(lines, "Officer: " .. e.officer_str)
                    table.insert(lines, "Outcome: " .. e.outcome_label .. " (" .. e.method_name .. ")")
                    
                    local conf = {}
                    if e.has_confessions then table.insert(conf, #e.report.confessed_target_crime_id .. " crimes") end
                    if e.has_identities then table.insert(conf, #e.report.confessed_identity_id .. " identities") end
                    if e.has_agreements then table.insert(conf, #e.report.revealed_agreement_id .. " plots") end
                    if e.has_events then table.insert(conf, #e.report.revealed_event_id .. " events") end
                    
                    local conf_str = #conf > 0 and table.concat(conf, ", ") or "No new information"
                    table.insert(lines, "Result:  " .. conf_str)
                    table.insert(lines, "")
                end
            end
        end
    end
    
    if #lines == 0 then
        return nil, nil, "Nothing to copy."
    end
    
    -- O(n) join: single allocation
    local raw = "=== CI-HQ: " .. tab_name .. " ===\n" .. table.concat(lines, '\n')
    local output = dfhack.df2utf(raw)
    return output, tab_name, nil, raw  -- raw = original CP437 mixed for clipboard API
end

-- Export to file (c key)
function JusticeHQ:exportTabToFile()
    local output, tab_name, err = self:serializeCurrentTab()
    if not output then
        cihq_announce("CI-HQ: " .. err, COLOR_GREY, true)
        return
    end
    
    local export_path = dfhack.getHackPath() .. '/ci-hq-export.txt'
    local f = io.open(export_path, 'wb')
    if f then
        f:write('\239\187\191')  -- UTF-8 BOM
        f:write(output)
        f:close()
        dialogs.showMessage(
            'CI-HQ: Export Complete',
            tab_name .. ' tab exported successfully.\n\n' ..
            'File: ' .. export_path,
            COLOR_LIGHTGREEN
        )
    else
        dialogs.showMessage(
            'CI-HQ: Export Failed',
            'Could not write to ' .. export_path,
            COLOR_RED
        )
    end
end

-- Copy to clipboard (Ctrl+C key) - uses DFHack's native clipboard API
-- NOTE: May freeze briefly on very large exports due to CP437 conversion
function JusticeHQ:copyTabToClipboard()
    local output, tab_name, err, raw = self:serializeCurrentTab()
    if not output then
        cihq_announce("CI-HQ: " .. err, COLOR_GREY, true)
        return
    end
    
    -- All text is now pure ASCII (no UTF-8 em dashes), safe for CP437 clipboard
    dfhack.internal.setClipboardTextCp437Multiline(raw)
    dialogs.showMessage(
        'CI-HQ: Copied',
        tab_name .. ' tab copied to clipboard.\n\n' ..
        'Note: For large exports, use [c] Export for instant file output.',
        COLOR_LIGHTGREEN
    )
end

function JusticeHQ:onRefresh()
    cihq_announce("CI-HQ: Refreshing data...", COLOR_CYAN, false, true)
    if self.filter_level == 6 then
        self.suspects = self:gatherSuspects(true)
    else
        self.suspects = self:gatherSuspects(false)
    end
    initCrimeCache()
    self:rebuildActiveTab()
end

function JusticeHQ:onInput(keys)
    if keys.LEAVESCREEN or keys._MOUSE_R then
        self:dismiss()
        return true
    end
    if keys.CUSTOM_CTRL_C then
        self:copyTabToClipboard()
        return true
    end
    return self:inputToSubviews(keys)
end

function JusticeHQ:onDetain()
    if not self.selected_suspect then
        cihq_announce("CI-HQ: Select a suspect first.", COLOR_YELLOW, false, true)
        return
    end
    
    local unit = self.selected_suspect.unit
    if not unit then return end
    
    if unit.flags1.chained or unit.flags1.caged then
        cihq_announce("CI-HQ: " .. dfhack.units.getReadableName(unit) .. " is already detained.", COLOR_YELLOW, true)
        return
    end
    local name = dfhack.units.getReadableName(unit)
    local self_ref = self
    dialogs.showYesNoPrompt(
        'CI-HQ: Detain Suspect',
        'Detain ' .. name .. '?\n\n' ..
        'This skips the normal job queue. ' .. name .. ' will be moved to a dungeon chain and restrained.\n\n' ..
        'Detain them?',
        COLOR_LIGHTMAGENTA,
        function()
            local ok, err = detainUnit(unit)
            if ok then
                cihq_announce("CI-HQ: " .. name .. " is in the dungeon.", COLOR_LIGHTMAGENTA, true)
                self_ref:refreshCurrentDossier()
            else
                cihq_announce("CI-HQ: Could not detain them. " .. tostring(err), COLOR_RED, true)
            end
        end
    )
end

function JusticeHQ:onRelease()
    if not self.selected_suspect then return end
    local unit = self.selected_suspect.unit
    if not unit or not (unit.flags1.chained or unit.flags1.caged) then return end

    local name = dfhack.units.getReadableName(unit)
    local self_ref = self
    dialogs.showYesNoPrompt(
        'CI-HQ: Release Suspect',
        'Release ' .. name .. '?\n\n' ..
        'This skips the normal job queue. ' .. name .. ' will be let out of their chain or cage.\n\n' ..
        'Release them?',
        COLOR_LIGHTGREEN,
        function()
            local ok, err = releaseUnit(unit)
            if ok then
                cihq_announce("CI-HQ: " .. name .. " is free.", COLOR_LIGHTGREEN, true)
                self_ref:refreshCurrentDossier()
            else
                cihq_announce("CI-HQ: Could not release them. " .. tostring(err), COLOR_RED, true)
            end
        end
    )
end

function JusticeHQ:onConvict()
    if not self.selected_suspect then return end
    if not isConvictable(self.selected_suspect) then return end
    local suspect = self.selected_suspect
    local unit = suspect.unit
    
    local open_crimes = getOpenCrimes(unit.hist_figure_id)
    if #open_crimes == 0 then return end
    
    local self_ref = self
    local choices = {}
    
    table.insert(choices, {
        text = "All open crimes (" .. #open_crimes .. ")",
        search_key = "all",
        data = {action = 'all'}
    })
    
    for _, crime in ipairs(open_crimes) do
        local cname = getCrimeName(crime.mode)
        local pstr = ""
        pcall(function()
            if crime.punishment.hammerstrikes > 0 then
                pstr = crime.punishment.hammerstrikes .. " strikes"
            end
            if crime.punishment.prison_time > 0 then
                if pstr ~= "" then pstr = pstr .. ", " end
                pstr = pstr .. crime.punishment.prison_time .. "mo prison"
            end
        end)
        if pstr == "" then
            pstr = "no extra penalty"
        end
        
        table.insert(choices, {
            text = "[" .. cname .. "] (Penalty: " .. pstr .. ")",
            search_key = string.lower(cname),
            data = {action = 'single', crime = crime}
        })
    end
    
    dialogs.showListPrompt(
        "Convict Suspect",
        "Which crimes should " .. suspect.first_name .. " be convicted of?",
        COLOR_LIGHTRED,
        choices,
        function(idx, choice)
            -- Gather the crimes being convicted
            local selected_crimes = {}
            if choice.data.action == 'all' then
                for _, crime in ipairs(open_crimes) do
                    table.insert(selected_crimes, crime)
                end
            else
                table.insert(selected_crimes, choice.data.crime)
            end

            -- Tally up total sentences
            local total_beatings = 0
            local total_strikes = 0
            local total_prison_months = 0
            local crime_names = {}
            for _, crime in ipairs(selected_crimes) do
                table.insert(crime_names, getCrimeName(crime.mode))
                pcall(function()
                    if crime.punishment.flags.beating then total_beatings = total_beatings + 1 end
                    total_strikes = total_strikes + crime.punishment.hammerstrikes
                    total_prison_months = total_prison_months + crime.punishment.prison_time
                end)
            end

            -- Build sentence summary lines
            local sentence_lines = {}
            if total_beatings > 0 then
                local word = total_beatings == 1 and "beating" or "beatings"
                table.insert(sentence_lines, "  - " .. total_beatings .. " " .. word .. " by the Captain of the Guard")
            end
            if total_strikes > 0 then
                local word = total_strikes == 1 and "hammer strike" or "hammer strikes"
                table.insert(sentence_lines, "  - " .. total_strikes .. " " .. word)
            end
            if total_prison_months > 0 then
                local days = total_prison_months * 28
                local word = total_prison_months == 1 and "month" or "months"
                table.insert(sentence_lines, "  - " .. total_prison_months .. " " .. word .. " in prison (" .. days .. " days)")
            end
            if #sentence_lines == 0 then
                table.insert(sentence_lines, "  - No extra penalty")
            end

            local charges_str = ""
            for i, cname in ipairs(crime_names) do
                charges_str = charges_str .. "  " .. i .. ". " .. cname .. "\n"
            end
            local sentence_str = table.concat(sentence_lines, "\n") .. "\n"

            local dialog_title = "CI-HQ: Convict Suspect"
            local dialog_color = COLOR_LIGHTRED
            local text = {
                {text=suspect.name, pen=COLOR_CYAN},
                "\n\n",
                "Charges (" .. #selected_crimes .. "):\n" .. charges_str,
                "\nSentence:\n" .. sentence_str,
                "\nConvict them?"
            }

            local function execute_conviction()
                local convicted_count = 0
                
                local function applyPunishment(c, u)
                    local p = df.punishment:new()
                    p.criminal = u.id
                    p.officer = -1
                    p.beating = c.punishment.flags.beating and 50 or 0
                    p.hammer_strikes = c.punishment.hammerstrikes
                    p.prison_counter = c.punishment.prison_time * 3360
                    p.time_to_assign = 0
                    p.chain = -1
                    if c.victim ~= -1 then
                        p.victims:insert('#', c.victim)
                    end
                    df.global.plotinfo.punishments:insert('#', p)
                end

                if choice.data.action == 'all' then
                    for _, crime in ipairs(open_crimes) do
                        crime.accused = unit.id
                        crime.accused_hf.hfid = unit.hist_figure_id
                        crime.flags.needs_trial = false
                        crime.flags.sentenced = true
                        applyPunishment(crime, unit)
                        convicted_count = convicted_count + 1
                    end
                else
                    local crime = choice.data.crime
                    crime.accused = unit.id
                    crime.accused_hf.hfid = unit.hist_figure_id
                    crime.flags.needs_trial = false
                    crime.flags.sentenced = true
                    applyPunishment(crime, unit)
                    convicted_count = 1
                end
                
                local crime_word = convicted_count == 1 and "crime" or "crimes"
                cihq_announce("CI-HQ: " .. suspect.first_name .. " convicted of " .. convicted_count .. " " .. crime_word .. ".", COLOR_LIGHTGREEN, true)
                
                local watch = interrogation_watchlist[unit.id]
                if watch and (watch.status == 'active' or watch.status == 'dispatched') then
                    watch.status = 'concluded'
                    cihq_announce("CI-HQ: Stopped interrogating " .. watch.name .. ". They were convicted.", COLOR_GREEN, true)
                    persist_state()
                end
                
                initCrimeCache()
                self_ref:refreshCurrentDossier()
                if self_ref.subviews.suspect_list then
                    self_ref.subviews.suspect_list:setChoices(self_ref:buildChoices())
                end
                if self_ref.subviews.network_list then
                    self_ref.subviews.network_list:setChoices(self_ref:buildNetworkChoices())
                end
            end

            dialogs.showYesNoPrompt(
                dialog_title,
                text,
                dialog_color,
                execute_conviction
            )
        end
    )
end

function JusticeHQ:onPardon()
    if not self.selected_suspect then
        cihq_announce("CI-HQ: Select a suspect first.", COLOR_YELLOW, false, true)
        return
    end
    
    local unit = self.selected_suspect.unit
    local name = dfhack.units.getReadableName(unit)
    local unit_id = unit.id
    local self_ref = self
    
    local dialog
    dialog = dialogs.DialogScreen{
        title = 'CI-HQ: Pardon Suspect',
        message_label_attrs = {
            frame = {t=0, l=0, b=4},
            text = 'Pardon ' .. name .. '?\n\n' ..
                   'This clears every sentence: prison time, beatings, and hammer strikes. If they are chained or caged, they will be let out.\n\n' ..
                   'You cannot undo this.',
            text_pen = COLOR_LIGHTCYAN,
        },
        accept_hotkey_label_attrs = {
            label = 'Yes, pardon',
            frame = {b=0, l=0},
        },
        on_accept = function()
            local target = df.unit.find(unit_id)
            if not target then return end
            
            -- Remove the sentence entries entirely. Leaving zeroed entries behind keeps
            -- vanilla's justice jobs re-assigning the prisoner and cancelling forever.
            local punishments = df.global.plotinfo.punishments
            local pardoned = false
            for i = #punishments - 1, 0, -1 do
                if punishments[i].criminal == target.id then
                    punishments:erase(i)
                    pardoned = true
                end
            end

            local detained = target.flags1.chained or target.flags1.caged
            if detained then
                releaseUnit(target)
            end

            if pardoned or detained then
                local target_name = dfhack.units.getReadableName(target)
                if pardoned then
                    cihq_announce("CI-HQ: " .. target_name .. " pardoned" .. (detained and " and released." or "."), COLOR_LIGHTCYAN, true)
                else
                    cihq_announce("CI-HQ: " .. target_name .. " released.", COLOR_LIGHTCYAN, true)
                end
                self_ref:refreshCurrentDossier()
            else
                cihq_announce("CI-HQ: They are not serving a sentence.", COLOR_GREY, true)
            end
        end,
        on_cancel = function() end,
        subviews = {
            widgets.HotkeyLabel{
                frame = {b=0, r=0},
                label = 'No, abort',
                key = 'LEAVESCREEN',
                auto_width = true,
                on_activate = function() dialog:dismiss() end,
            }
        }
    }
    dialog:show()
end

function JusticeHQ:onExecute()
    if not self.selected_suspect then
        cihq_announce("CI-HQ: Select a suspect first.", COLOR_YELLOW, false, true)
        return
    end
    local unit = self.selected_suspect.unit
    
    if dfhack.units.isDead(unit) or not dfhack.units.isActive(unit) then
        cihq_announce("CI-HQ: They are dead or gone.", COLOR_RED, true)
        for idx, s in ipairs(self.suspects) do
            if s.unit.id == unit.id then
                table.remove(self.suspects, idx)
                break
            end
        end
        self:rebuildActiveTab()
        return
    end
    
    local executor_name = "Hammerer"
    local hammer_strikes = 50
    local beatings = 0
    
    if not findHammerer() then
        hammer_strikes = 0
        beatings = 100
        executor_name = "Captain of the Guard"
    end
    local no_hammer_warn = hammer_strikes > 0 and not hasUsableHammer()
    
    local self_ref = self
    local function do_execute(target_unit)
        local p = df.punishment:new()
        p.criminal = target_unit.id
        p.officer = -1
        p.beating = beatings
        p.hammer_strikes = hammer_strikes
        p.prison_counter = 0
        p.time_to_assign = 10
        p.chain = -1
        df.global.plotinfo.punishments:insert('#', p)
        
        -- Add to execution watchlist for fallback monitoring
        execution_watchlist[target_unit.id] = {
            name = dfhack.units.getReadableName(target_unit),
            timestamp = df.global.cur_year_tick
        }
        persist_state()
        
        cihq_announce("CI-HQ: Execution ordered for " .. dfhack.units.getReadableName(target_unit) .. ". " .. executor_name .. " is on the way.", COLOR_RED, true)
        if no_hammer_warn then cihq_announce("CI-HQ: No usable war hammer. The Hammerer may stall (vanilla bug). Provide one or forbid the target.", COLOR_YELLOW, true) end
        self_ref:refreshCurrentDossier()
    end
    
    if dfhack.units.isCitizen(unit) and no_hammer_warn then
        -- Same punishment on confirm; stop sign only (reuses foreign-dialog pattern below)
        local name = dfhack.units.getReadableName(unit)
        local unit_id = unit.id
        local dialog
        dialog = dialogs.DialogScreen{
            title = 'CI-HQ: No Usable Hammer',
            message_label_attrs = {
                frame = {t=0, l=0, b=4},
                text = name .. '\n\n' ..
                       'No usable war hammer found. The Hammerer may stall (vanilla bug) until you provide one or forbid the target.\n\n' ..
                       'Execute anyway?',
                text_pen = COLOR_YELLOW,
            },
            accept_hotkey_label_attrs = {
                label = 'Yes, execute',
                frame = {b=0, l=0},
            },
            on_accept = function()
                local target = df.unit.find(unit_id)
                if not target or not dfhack.units.isActive(target) then
                    cihq_announce("CI-HQ: They left the map. Execution cancelled.", COLOR_RED, true)
                    return
                end
                do_execute(target)
            end,
            on_cancel = function() end,
            subviews = {
                widgets.HotkeyLabel{
                    frame = {b=0, r=0},
                    label = 'No, abort',
                    key = 'LEAVESCREEN',
                    auto_width = true,
                    on_activate = function() dialog:dismiss() end,
                }
            }
        }
        dialog:show()
        return
    end

    if dfhack.units.isCitizen(unit) then
        -- Citizens go through the vanilla punishment queue natively
        do_execute(unit)
    else
        -- Non-citizens: the vanilla punishment queue often ignores foreign visitors.
        local name = dfhack.units.getReadableName(unit)
        local unit_id = unit.id
        local dialog
        dialog = dialogs.DialogScreen{
            title = 'CI-HQ: Foreign Execution',
            message_label_attrs = {
                frame = {t=0, l=0, b=4},
                text = name .. '\n\n' ..
                       'This suspect is a foreign visitor. CI-HQ will try to hand the execution to the ' .. executor_name .. '.\n' ..
                       'If they are still alive after 7 days, CI-HQ will kill them itself.\n' ..
                       (no_hammer_warn and '\nNo usable war hammer found. The Hammerer may stall until you provide one.\n' or '') ..
                       '\nExecute them?',
                text_pen = COLOR_LIGHTRED,
            },
            accept_hotkey_label_attrs = {
                label = 'Yes, execute',
                frame = {b=0, l=0},
            },
            on_accept = function()
                local target = df.unit.find(unit_id)
                if not target or not dfhack.units.isActive(target) then
                    cihq_announce("CI-HQ: They left the map. Execution cancelled.", COLOR_RED, true)
                    return
                end
                do_execute(target)
            end,
            on_cancel = function() end,
            subviews = {
                widgets.HotkeyLabel{
                    frame = {b=0, r=0},
                    label = 'No, abort',
                    key = 'LEAVESCREEN',
                    auto_width = true,
                    on_activate = function() dialog:dismiss() end,
                }
            }
        }
        dialog:show()
    end
end

function JusticeHQ:onCancelExecute()
    if not self.selected_suspect then return end
    local uid = self.selected_suspect.unit.id
    
    if execution_watchlist[uid] then
        -- Find pending punishment and zero it out
        for _, punishment in ipairs(df.global.plotinfo.punishments) do
            if punishment.criminal == uid and (punishment.hammer_strikes > 0 or punishment.beating > 0) then
                punishment.hammer_strikes = 0
                punishment.beating = 0
            end
        end
        execution_watchlist[uid] = nil
        persist_state()
        cihq_announce("CI-HQ: Execution cancelled for " .. dfhack.units.getReadableName(self.selected_suspect.unit) .. ".", COLOR_YELLOW, true)
        self:refreshCurrentDossier()
    end
end

function JusticeHQ:onInterrogate()
    local suspect = self.selected_suspect
    if not suspect then
        -- Try to get from list selection
        local list = self.subviews.suspect_list
        if list then
            local choice = list:getChoices()[list:getSelected()]
            if choice and choice.data then
                suspect = choice.data
            end
        end
    end
    if not suspect then
        cihq_announce("CI-HQ: No suspect selected.", COLOR_YELLOW, false, true)
        return
    end
    
    local uid = suspect.unit.id
    
    if dfhack.units.isDead(suspect.unit) or not dfhack.units.isActive(suspect.unit) then
        -- Allow cancelling even if they left the map or died
        if interrogation_watchlist[uid] then
            local watch = interrogation_watchlist[uid]
            if watch.status == 'active' or watch.status == 'dispatched' then
                watch.status = not dfhack.units.isDead(suspect.unit) and 'escaped' or 'dead'
                cihq_announce("CI-HQ: Interrogation stopped. They are no longer available.", COLOR_RED, true)
                persist_state()
                self:refreshCurrentDossier()
            end
        end
        cihq_announce("CI-HQ: " .. suspect.first_name .. " is dead or gone.", COLOR_RED, true)
        for idx, s in ipairs(self.suspects) do
            if s.unit.id == uid then
                table.remove(self.suspects, idx)
                break
            end
        end
        self:rebuildActiveTab()
        return
    end
    
    -- If already on watchlist and active/dispatched, treat as CANCEL (bypass guard check)
    if interrogation_watchlist[uid] then
        local watch = interrogation_watchlist[uid]
        if watch.status == 'active' or watch.status == 'dispatched' then
            local dialog
            dialog = dialogs.DialogScreen{
                title = 'Cancel Interrogation?',
                message_label_attrs = {
                    frame = {t=0, l=0, b=4},
                    text = 'Stop interrogating ' .. suspect.first_name .. '?\n\n' ..
                           'Status: ' .. watch.status:upper() .. '\n' ..
                           'Attempts: ' .. (watch.retries or 0) .. '/' .. watch.max_retries .. '\n\n' ..
                           'The captain will stop going back to them.',
                    text_pen = COLOR_YELLOW,
                },
                accept_hotkey_label_attrs = {
                    label = 'Yes, cancel',
                    frame = {b=0, l=0},
                },
                on_accept = function()
                    watch.status = 'cancelled'
                    cihq_announce("CI-HQ: Interrogation of " .. suspect.first_name .. " cancelled.", COLOR_YELLOW, true)
                    persist_state()
                    self:refreshCurrentDossier()
                end,
                on_cancel = function() end,
                subviews = {
                    widgets.HotkeyLabel{
                        frame = {b=0, r=0},
                        label = 'No, abort',
                        key = 'LEAVESCREEN',
                        auto_width = true,
                        on_activate = function() dialog:dismiss() end,
                    }
                }
            }
            dialog:show()
            return
        end
    end
    
    -- Early guard check with actionable guidance
    local guard = findCaptainOfGuard()
    if not guard then
        cihq_announce(
            "CI-HQ: No Captain of the Guard or Sheriff. Appoint one from the Nobles screen (n).", COLOR_LIGHTRED, false, true)
        return
    end
    
    -- Prevent interrogating the Captain themselves
    if guard.id == uid then
        cihq_announce("CI-HQ: The captain cannot interrogate themselves.", COLOR_LIGHTRED, false, true)
        return
    end
    
    -- Start or Resume interrogation
    if interrogation_watchlist[uid] then
        local watch = interrogation_watchlist[uid]
        -- Resume from terminal states
        watch.retries = 0
        watch.consecutive_duds = 0
        watch.status = 'active'
        watch.last_global_report_count = #df.global.world.status.interrogation_reports
        cihq_announce("CI-HQ: Interrogating " .. suspect.first_name .. " again.", COLOR_LIGHTGREEN, true)
    else
        interrogation_watchlist[uid] = {
            name = suspect.first_name,
            full_name = suspect.name,
            retries = 0,
            max_retries = MAX_RETRIES,
            status = 'active',
            unit_id = uid,
            hf_id = suspect.unit.hist_figure_id,
            last_global_report_count = #df.global.world.status.interrogation_reports,
        }
    end
    persist_state()
    
    -- Try to create a real interrogation job
    local ok, err = tryCreateInterrogationJob(suspect.unit)
    if ok then
        local watch = interrogation_watchlist[uid]
        watch.status = 'dispatched'
        watch.dispatched_tick = df.global.cur_year_tick
        cihq_announce("CI-HQ: Captain is on the way to question " .. suspect.first_name .. ".", COLOR_LIGHTGREEN, true)
    else
        cihq_announce("CI-HQ: Could not auto-dispatch (" .. tostring(err) .. ")", COLOR_YELLOW, false, true)
        cihq_announce("CI-HQ: Use Justice tab to manually order interrogation.", COLOR_CYAN, false, true)
    end
    
    startInterrogationMonitor()
    
    -- Refresh the dossier to show updated status
    self:refreshCurrentDossier()
end

-- ===========================
-- Interrogation Monitor Loop
-- ===========================

monitor_running = monitor_running or false
monitor_last_scheduled_tick = monitor_last_scheduled_tick or nil



function hasOpenCrimes(hfid)
    if not CRIME_CACHE_HFID then return false end
    local hf_crimes = CRIME_CACHE_HFID[hfid]
    if not hf_crimes then return false end
    
    for _, crime in ipairs(hf_crimes) do
        -- also exclude sentenced crimes—vanilla DF leaves needs_trial=true after sentencing
        if crime.flags.needs_trial and not crime.flags.sentenced and crime.flags.discovered and crime.criminal_hf and crime.criminal_hf.hfid == hfid then
            return true
        end
    end
    return false
end

function getOpenCrimes(hfid)
    local open_crimes = {}
    if not CRIME_CACHE_HFID then return open_crimes end
    local hf_crimes = CRIME_CACHE_HFID[hfid]
    if not hf_crimes then return open_crimes end
    
    for _, crime in ipairs(hf_crimes) do
        -- also exclude sentenced crimes—vanilla DF leaves needs_trial=true after sentencing
        if crime.flags.needs_trial and not crime.flags.sentenced and crime.flags.discovered and crime.criminal_hf and crime.criminal_hf.hfid == hfid then
            table.insert(open_crimes, crime)
        end
    end
    return open_crimes
end

function isConvictable(suspect)
    if not suspect or not suspect.unit then return false end
    return hasOpenCrimes(suspect.unit.hist_figure_id)
end

function isSuspectStillThreat(uid)
    local unit = df.unit.find(uid)
    if not unit or not dfhack.units.isAlive(unit) then return false end
    
    -- Check intrigue perspective (primary indicator)
    local hf = df.historical_figure.find(unit.hist_figure_id)
    if not hf then return false end
    
    local idata = getHfIntrigueData(hf)
    local has_intrigue_threat = idata.is_villain
    
    -- Also check crime data: if ALL crimes are sentenced, they're fully processed
    local cd = getUnitCrimeData(unit)
    local has_unsolved = cd.times_accused > cd.times_convicted
    
    if has_unsolved or has_intrigue_threat then
        return true
    end
    
    return false
end

function dispatchGuardToSuspect(uid)
    local unit = df.unit.find(uid)
    if not unit then return false end
    
    local guard = findCaptainOfGuard()
    if not guard then return false end
    
    if guard.id == uid then return false end
    
    -- Check if guard is already interrogating someone - don't interrupt
    if guard.job.current_job then
        if guard.job.current_job.job_type == df.job_type.InterrogateSubject then
            -- Already interrogating someone - don't interrupt
            return false
        end
        
        -- Cancel interruptable civilian jobs to prioritize interrogation
        if INTERRUPTABLE_JOBS[guard.job.current_job.job_type] then
            local ok = pcall(function()
                dfhack.job.removeJob(guard.job.current_job)
            end)
            if not ok then return false end
        else
            -- Non-interruptable job (eating, sleeping, etc.) - wait
            return false
        end
    end
    
    -- Dispatch using proper engine linkage (same pattern as tryCreateInterrogationJob)
    local ok, err = pcall(function()
        local job = df.job:new()
        job.job_type = df.job_type.InterrogateSubject
        
        job.pos.x = unit.pos.x
        job.pos.y = unit.pos.y
        job.pos.z = unit.pos.z
        
        local target_ref = df.general_ref_unit_interrogateest:new()
        target_ref.unit_id = unit.id
        job.general_refs:insert('#', target_ref)
        
        local worker_ref = df.general_ref_unit_workerst:new()
        worker_ref.unit_id = guard.id
        job.general_refs:insert('#', worker_ref)
        
        guard.job.current_job = job
    end)
    
    return ok
end

-- Optimized out: replaced with O(1) global array length check

function interrogationMonitorTick()
    local ok, err = pcall(function()
        local any_active = false
        
        for uid, watch in pairs(interrogation_watchlist) do
            if watch.status ~= 'active' and watch.status ~= 'dispatched' then goto continue end
            
            local unit = df.unit.find(uid)
            if not unit or dfhack.units.isDead(unit) or not dfhack.units.isActive(unit) then
                watch.status = (unit and not dfhack.units.isDead(unit)) and 'escaped' or 'dead'
                local reason = watch.status == 'escaped' and "left the map" or "died"
                cihq_announce("CI-HQ: " .. watch.name .. " " .. reason .. ". Interrogation stopped.", COLOR_RED, true)
                persist_state()
                goto continue
            end
            
            any_active = true
            
            -- Check if Captain is currently interrogating
            local guard = findCaptainOfGuard()
            local guard_is_interrogating = false
            local guard_is_busy_justice = false
            if guard and guard.job.current_job then
                local jt = guard.job.current_job.job_type
                if jt == df.job_type.InterrogateSubject then
                    guard_is_interrogating = true
                    guard_is_busy_justice = true
                elseif jt == df.job_type.BeatCriminal or jt == df.job_type.ExecuteCriminal then
                    guard_is_busy_justice = true
                end
            end
            
            -- 1. Check for new interrogation reports (catches vanilla UI interrogations too)
            local global_report_count = #df.global.world.status.interrogation_reports
            local reports_found = false
            local is_dud = true
            local latest_report = nil
            local latest_outcome = nil
            
            if global_report_count > (watch.last_global_report_count or 0) then
                for i = #df.global.world.status.interrogation_reports - 1, (watch.last_global_report_count or 0), -1 do
                    local r = df.global.world.status.interrogation_reports[i]
                    if r.subject_hf == unit.hist_figure_id then
                        latest_report = r
                        reports_found = true
                        break
                    end
                end
                
                if latest_report then
                    latest_outcome = computeIntelOutcome(latest_report)
                    if latest_outcome == 'CONFESSED' or latest_outcome == 'NEW INTEL' then
                        is_dud = false
                    end
                end
                watch.last_global_report_count = global_report_count
            end

            if reports_found then
                watch.retries = (watch.retries or 0) + 1
                if not is_dud then
                    watch.consecutive_duds = 0
                    if latest_outcome == 'CONFESSED' then
                        watch.status = 'confessed'
                        local msg = "CI-HQ: " .. watch.name .. " confessed. The case is closed."
                        if isParalyzeConfessorsEnabled() and paralyzeConfessor(unit) then
                            msg = msg .. " They are out cold for a moment."
                        end
                        cihq_announce(msg, COLOR_LIGHTGREEN, true)
                        CRIME_CACHE = nil
                        INTERROGATION_HISTORY_CACHE = nil
                        persist_state()
                    elseif watch.retries >= watch.max_retries then
                        watch.status = 'concluded'
                        cihq_announce("CI-HQ: " .. watch.name .. " reached the attempt limit (" .. watch.retries .. "). Stopping.", COLOR_YELLOW, true)
                        persist_state()
                    else
                        watch.status = 'active'
                        watch.dispatched_tick = nil
                        cihq_announce("CI-HQ: " .. watch.name .. " gave up new intel. Sending the captain back (" .. watch.retries .. "/" .. watch.max_retries .. ").", COLOR_LIGHTGREEN, true)
                        persist_state()
                    end
                else
                    watch.consecutive_duds = (watch.consecutive_duds or 0) + 1
                    local dud_msg = latest_outcome == 'REFUSED' and "refused to talk" or "had nothing new"
                    
                    if watch.consecutive_duds >= MAX_CONSECUTIVE_DUDS then
                        watch.status = 'concluded'
                        cihq_announce("CI-HQ: " .. watch.name .. " " .. dud_msg .. " after " .. watch.consecutive_duds .. " tries. Stopping.", COLOR_YELLOW, true)
                        persist_state()
                    elseif watch.retries >= watch.max_retries then
                        watch.status = 'concluded'
                        cihq_announce("CI-HQ: " .. watch.name .. " reached the attempt limit (" .. watch.retries .. "). Stopping.", COLOR_YELLOW, true)
                        persist_state()
                    else
                        watch.status = 'active'
                        watch.dispatched_tick = nil
                        cihq_announce("CI-HQ: " .. watch.name .. " " .. dud_msg .. " (" .. watch.consecutive_duds .. "/" .. MAX_CONSECUTIVE_DUDS .. "). Trying again (" .. watch.retries .. "/" .. watch.max_retries .. ").", COLOR_CYAN, true)
                        persist_state()
                    end
                end
            end

            -- 2. Prune stale watchlist entries (e.g. suspect died or left)
            local suspect_unit = df.unit.find(tonumber(uid))
            if (watch.status == 'active' or watch.status == 'dispatched') and (not suspect_unit or not dfhack.units.isActive(suspect_unit)) then
                watch.status = 'concluded'
                cihq_announce("CI-HQ: " .. watch.name .. " is dead or missing. Interrogation stopped.", COLOR_GREEN, true)
                persist_state()
            end

            -- 3. Handle dispatching
            if watch.status == 'active' then
                if not guard_is_busy_justice then
                    watch.last_global_report_count = #df.global.world.status.interrogation_reports
                    if dispatchGuardToSuspect(uid) then
                        watch.status = 'dispatched'
                        watch.dispatched_tick = df.global.cur_year_tick
                        cihq_announce("CI-HQ: Captain is on the way to question " .. watch.name .. ".", COLOR_LIGHTGREEN, true)
                    end
                end
            elseif watch.status == 'dispatched' then
                local elapsed = df.global.cur_year_tick - (watch.dispatched_tick or 0)
                if elapsed < 0 then elapsed = elapsed + 403200 end -- handle year wrap
                if not guard_is_busy_justice and elapsed >= 100 then
                    -- Guard is idle, enough time passed, but NO report appeared. Job interrupted.
                    watch.job_failures = (watch.job_failures or 0) + 1
                    if watch.job_failures >= 5 then
                        watch.status = 'concluded'
                        cihq_announce("CI-HQ: Could not interrogate " .. watch.name .. ". They are unreachable or the captain is busy.", COLOR_RED, true)
                        persist_state()
                    else
                        watch.status = 'active'
                        watch.dispatched_tick = nil
                    end
                end
            end
            ::continue::
        end
        
        -- Execution Monitor Logic
        local any_exec_active = false
        for uid, exec_data in pairs(execution_watchlist) do
            any_exec_active = true
            local unit = df.unit.find(uid)
            
            -- Condition A: Unit is dead -> Execution successful!
            if not unit or dfhack.units.isDead(unit) then
                execution_watchlist[uid] = nil
                persist_state()
            else
                -- Condition B: Unit is still alive. Check if punishment still exists.
                local punishment_found = false
                for _, p in ipairs(df.global.plotinfo.punishments) do
                    if p.criminal == uid and (p.hammer_strikes > 0 or p.beating > 0) then
                        punishment_found = true
                        break
                    end
                end
                
                local elapsed = df.global.cur_year_tick - exec_data.timestamp
                if elapsed < 0 then elapsed = elapsed + 403200 end -- handle year wrap
                
                -- 8400 ticks = 7 days (1200 ticks per day)
                if not punishment_found or elapsed > 8400 then
                    -- Trigger Fallback
                    local exterminate = reqscript('exterminate')
                    exterminate.killUnit(unit, exterminate.killMethod.INSTANT)
                    cihq_announce("CI-HQ: The justice system did not execute " .. exec_data.name .. ". CI-HQ killed them instead.", COLOR_LIGHTRED, true)
                    
                    execution_watchlist[uid] = nil
                    CRIME_CACHE = nil
                    persist_state()
                    
                    -- Trigger a UI refresh if the dossier is open
                    if JusticeHQ and JusticeHQ.instance then
                        JusticeHQ.instance:refreshCurrentDossier()
                    end
                end
            end
        end
        
        if any_active or any_exec_active then
            monitor_last_scheduled_tick = df.global.cur_year_tick
            monitor_timeout_id = dfhack.timeout(MONITOR_INTERVAL, 'ticks', interrogationMonitorTick)
        else
            monitor_running = false
            monitor_last_scheduled_tick = nil
            monitor_timeout_id = nil
        end
    end)
    
    if not ok then
        -- Catch and report any error, then keep the monitor alive
        cihq_announce("CI-HQ: Monitor error: " .. tostring(err), COLOR_LIGHTRED, true)
        print("CI-HQ MONITOR ERROR: " .. tostring(err))
        -- Reschedule even on error so monitoring doesn't die silently
        monitor_last_scheduled_tick = df.global.cur_year_tick
        dfhack.timeout(MONITOR_INTERVAL, 'ticks', interrogationMonitorTick)
    end
end


local monitor_timeout_id = nil

function startInterrogationMonitor()
    if monitor_timeout_id and dfhack.timeout_active(monitor_timeout_id) then
        return
    end
    monitor_running = true
    monitor_last_scheduled_tick = df.global.cur_year_tick
    monitor_timeout_id = dfhack.timeout(MONITOR_INTERVAL, 'ticks', interrogationMonitorTick)
end

--
-- JusticeHQOverlay
--
local overlay = require('plugins.overlay')
local repeatUtil = require('repeat-util')

GLOBAL_ALERTED_UNITS = GLOBAL_ALERTED_UNITS or {}
GLOBAL_ALERTED_CRIMES = GLOBAL_ALERTED_CRIMES or {}

JusticeHQOverlay = defclass(JusticeHQOverlay, overlay.OverlayWidget)
JusticeHQOverlay.ATTRS = {
    desc='Adds a button to launch Counter-Intelligence HQ from the Justice tab.',
    default_pos={x=58, y=5},
    default_enabled=true,
    viewscreens='dwarfmode/Info/JUSTICE',
    frame={w=22, h=3},
    frame_style=gui.GREY_LINE_FRAME,
    frame_background=gui.CLEAR_PEN,
}

function JusticeHQOverlay:init()
    self:addviews{
        widgets.HotkeyLabel{
            frame={t=0, l=0},
            key='CUSTOM_J',
            label='Launch CI-HQ',
            on_activate=function() dfhack.run_script('gui/justice-hq') end,
            text_pen=COLOR_LIGHTGREEN,
        }
    }
end

function JusticeHQOverlay:onInput(keys)
    if JusticeHQOverlay.super.onInput(self, keys) then
        return true
    end
    -- Consume mouse clicks within our frame to prevent passthrough
    if keys._MOUSE_L or keys._MOUSE_R then
        if self:getMouseFramePos() then return true end
    end
    return false
end

--
-- CIHQNotifyOverlay: vivid colored notification toasts
--
CIHQNotifyOverlay = defclass(CIHQNotifyOverlay, overlay.OverlayWidget)
CIHQNotifyOverlay.ATTRS = {
    desc='Shows CI-HQ action notifications with vivid colors on the game screen.',
    default_pos={x=1, y=1},
    default_enabled=false,
    fullscreen=true,
    viewscreens='dwarfmode/Default',
}

function CIHQNotifyOverlay:init()
    CIHQNotifyOverlay.super.init(self)
    self.frame = {w=0, h=0}
end

function CIHQNotifyOverlay:preUpdateLayout(parent_rect)
    self.frame.w = parent_rect.width
    self.frame.h = parent_rect.height
end

-- local CIHQ_NOTIFICATION_LIFETIME_MS = 10000  -- 10 seconds real-time

function CIHQNotifyOverlay:render(dc)
    -- Expire old notifications
    local now = dfhack.getTickCount()
    local i = #CIHQ_NOTIFICATIONS
    while i >= 1 do
        if (now - CIHQ_NOTIFICATIONS[i].time) > CIHQ_NOTIFICATION_LIFETIME_MS then
            table.remove(CIHQ_NOTIFICATIONS, i)
        end
        i = i - 1
    end

    if #CIHQ_NOTIFICATIONS == 0 then return end

    -- Render position: top-left, just below the top menu bar
    local sw, sh = dfhack.screen.getWindowSize()
    local base_y = 6  -- Start drawing at line 6 (below top toolbars)

    for idx, notif in ipairs(CIHQ_NOTIFICATIONS) do
        local y = base_y + idx - 1
        if y >= 0 and y < sh then
            -- Age-based fade: full brightness first, then dim
            local age = now - notif.time
            local color = notif.color
            if age > (CIHQ_NOTIFICATION_LIFETIME_MS * 0.75) then
                color = COLOR_LIGHTRED
            end

            -- Draw the colored text with an explicit black background strip for readability
            local text = notif.text
            local padded_text = " " .. text .. " "
            if sw > 0 and #padded_text > sw then
                padded_text = padded_text:sub(1, sw)
            end
            local text_pen = dfhack.pen.parse{fg=color, bg=COLOR_BLACK}
            dc:seek(0, y):pen(text_pen):string(padded_text)
        end
    end
end

NoArmokToggleOverlay = defclass(NoArmokToggleOverlay, overlay.OverlayWidget)
NoArmokToggleOverlay.ATTRS = {
    desc = 'Hides intrigue data until a suspect confesses under interrogation.',
    default_enabled = false,
    default_pos = {x=1, y=1},
    viewscreens = 'dwarfmode', -- Safe fallback viewscreen to prevent C++ overlay crashes
}

function NoArmokToggleOverlay:init()
    NoArmokToggleOverlay.super.init(self)
    self.frame = {w=0,h=0}
end
function NoArmokToggleOverlay:render(dc) end

RealisticArrestsToggleOverlay = defclass(RealisticArrestsToggleOverlay, overlay.OverlayWidget)
RealisticArrestsToggleOverlay.ATTRS = {
    desc = 'Only shows the detain popup when a military guard can see the thief.',
    default_enabled = false,
    default_pos = {x=1, y=1},
    viewscreens = 'dwarfmode',
}

function RealisticArrestsToggleOverlay:init()
    RealisticArrestsToggleOverlay.super.init(self)
    self.frame = {w=0,h=0}
end
function RealisticArrestsToggleOverlay:render(dc) end

VillainEntryAlertsToggleOverlay = defclass(VillainEntryAlertsToggleOverlay, overlay.OverlayWidget)
VillainEntryAlertsToggleOverlay.ATTRS = {
    desc = 'Shows a popup when a known villain or criminal enters the map.',
    default_enabled = true,
    default_pos = {x=1, y=1},
    viewscreens = 'dwarfmode',
}

function VillainEntryAlertsToggleOverlay:init()
    VillainEntryAlertsToggleOverlay.super.init(self)
    self.frame = {w=0,h=0}
end
function VillainEntryAlertsToggleOverlay:render(dc) end

PersonOfInterestToggleOverlay = defclass(PersonOfInterestToggleOverlay, overlay.OverlayWidget)
PersonOfInterestToggleOverlay.ATTRS = { desc = 'Shows the Person of Interest card.', default_enabled = true, default_pos = {x=1, y=1}, viewscreens = 'dwarfmode' }
function PersonOfInterestToggleOverlay:init() self.frame = {w=0,h=0} end
function PersonOfInterestToggleOverlay:render(dc) end

GuardWarningsToggleOverlay = defclass(GuardWarningsToggleOverlay, overlay.OverlayWidget)
GuardWarningsToggleOverlay.ATTRS = { desc = 'Warns when law enforcement is missing or understaffed.', default_enabled = true, default_pos = {x=1, y=1}, viewscreens = 'dwarfmode' }
function GuardWarningsToggleOverlay:init() self.frame = {w=0,h=0} end
function GuardWarningsToggleOverlay:render(dc) end

ParalyzeConfessorsToggleOverlay = defclass(ParalyzeConfessorsToggleOverlay, overlay.OverlayWidget)
ParalyzeConfessorsToggleOverlay.ATTRS = { desc = 'Knocks out a suspect briefly when they confess, so they do not run before you convict them.', default_enabled = false, default_pos = {x=1, y=1}, viewscreens = 'dwarfmode' }
function ParalyzeConfessorsToggleOverlay:init() self.frame = {w=0,h=0} end
function ParalyzeConfessorsToggleOverlay:render(dc) end

OVERLAY_WIDGETS = {
    hq_button = JusticeHQOverlay,
    notifications = CIHQNotifyOverlay,
    no_armok = NoArmokToggleOverlay,
    realistic_arrests = RealisticArrestsToggleOverlay,
    villain_entry_alerts = VillainEntryAlertsToggleOverlay,
    person_of_interest = PersonOfInterestToggleOverlay,
    guard_warnings = GuardWarningsToggleOverlay,
    paralyze_confessors = ParalyzeConfessorsToggleOverlay,
}

-- Print version on script load so it appears in stderr.log for diagnostics
print('CI-HQ v' .. CIHQ_DISPLAY_VERSION .. ' (build ' .. CIHQ_VERSION .. ') loaded.')

local function isRealisticArrestsEnabled()
    local ok, plugins_overlay = pcall(require, 'plugins.overlay')
    if ok and plugins_overlay and plugins_overlay.isOverlayEnabled then
        return plugins_overlay.isOverlayEnabled('gui/justice-hq.realistic_arrests')
    end
    return false -- fallback default
end

local function isVillainEntryAlertsEnabled()
    local ok, plugins_overlay = pcall(require, 'plugins.overlay')
    if ok and plugins_overlay and plugins_overlay.isOverlayEnabled then
        return plugins_overlay.isOverlayEnabled('gui/justice-hq.villain_entry_alerts')
    end
    return true -- fallback default
end

--
-- Military Line-of-Sight Check (module-level)
--
local function isNearMilitary(thief_unit, max_distance)
    if not thief_unit or not thief_unit.pos then return false, nil end
    local max_d = max_distance or 20
    for _, u in ipairs(df.global.world.units.active) do
        if dfhack.units.isCitizen(u) and dfhack.units.isActive(u) and not dfhack.units.isDead(u) then
            if u.military.squad_id >= 0 then
                local dx = math.abs(u.pos.x - thief_unit.pos.x)
                local dy = math.abs(u.pos.y - thief_unit.pos.y)
                local dz = math.abs(u.pos.z - thief_unit.pos.z)
                if dz <= 1 and dx <= max_d and dy <= max_d then
                    if dfhack.maps.canWalkBetween(u.pos, thief_unit.pos) then
                        return true, dfhack.units.getReadableName(u)
                    end
                end
            end
        end
    end
    return false, nil
end

--
-- Crime Processing (shared by poll and event hook)
--
local function processNewCrimes(is_initial_scan)
    local showed_popup_this_loop = false
    for _, crime in ipairs(df.global.world.crimes.all) do
        if not GLOBAL_ALERTED_CRIMES[crime.id] then
            local m = crime.mode
            local is_theft = (m == df.crime_type.Theft
                           or m == df.crime_type.AttemptedTheft
                           or m == df.crime_type.Treason
                           or m == df.crime_type.Espionage
                           or m == df.crime_type.Robbery
                           or m == 3 or m == 17)
            
            if is_theft then
                GLOBAL_ALERTED_CRIMES[crime.id] = true
                CRIME_CACHE = nil
                
                if not is_initial_scan and not showed_popup_this_loop then
                    local crime_name = getCrimeName(crime.mode)
                    
                    local accused_unit = nil
                    if crime.accused >= 0 then
                        accused_unit = df.unit.find(crime.accused)
                    end
                    if not accused_unit and crime.criminal >= 0 then
                        accused_unit = df.unit.find(crime.criminal)
                    end
                    
                    local caught = false
                    local guard_name = ""
                    if accused_unit and dfhack.units.isActive(accused_unit) and not dfhack.units.isDead(accused_unit) then
                        if isRealisticArrestsEnabled() then
                            caught, guard_name = isNearMilitary(accused_unit, 20)
                        else
                            caught = true
                            guard_name = "an alert citizen"
                        end
                    end
                    
                    if caught then
                        local thief_name = dfhack.units.getReadableName(accused_unit)
                        
                        local item_desc = ""
                        if crime.item_id >= 0 then
                            pcall(function()
                                local item = df.item.find(crime.item_id)
                                if item then
                                    item_desc = "\nStolen item: " .. dfhack.items.getDescription(item, 0, true)
                                end
                            end)
                        end
                        
                        df.global.pause_state = true
                        pcall(function()
                            if dfhack.gui.revealInDwarfmodeMap then
                                dfhack.gui.revealInDwarfmodeMap(accused_unit.pos, true)
                            elseif dfhack.gui.pauseRecenter then
                                dfhack.gui.pauseRecenter(accused_unit.pos)
                            elseif dfhack.gui.recenterCamera then
                                dfhack.gui.recenterCamera(accused_unit.pos)
                            end
                        end)
                        
                        pcall(function()
                            dfhack.gui.makeAnnouncement(
                                df.announcement_type.MEGABEAST_ARRIVAL,
                                {D_DISPLAY=true}, accused_unit.pos,
                                "JUSTICE HQ: " .. thief_name .. " caught committing " .. crime_name .. " by " .. guard_name .. ".",
                                COLOR_LIGHTRED, true)
                        end)
                        
                        local crime_ref = crime
                        local unit_ref = accused_unit
                        
                        local dialog
                        dialog = dialogs.DialogScreen{
                            title = 'CI-HQ: Crime Discovered',
                            message_label_attrs = {
                                frame = {t=0, l=0, b=4},
                                text = thief_name .. ' was caught committing ' .. crime_name .. ' by ' .. guard_name .. '.' ..
                                    item_desc ..
                                    '\n\nThey are in the Justice-HQ case list. Review the case or detain them yourself.',
                                text_pen = COLOR_LIGHTRED,
                            },
                            accept_hotkey_label_attrs = {
                                label = 'OK',
                                frame = {b=0, l=0},
                            },
                            on_accept = function()
                                dialog:dismiss()
                                cihq_announce("CI-HQ: " .. thief_name .. " committed " .. crime_name .. ". Handle it from the case list.", COLOR_YELLOW, true)
                            end,
                            on_cancel = function()
                                dialog:dismiss()
                                cihq_announce("CI-HQ: " .. thief_name .. " committed " .. crime_name .. ". Handle it from the case list.", COLOR_YELLOW, true)
                            end,
                        }
                        dialog:show()
                        showed_popup_this_loop = true
                    elseif accused_unit and dfhack.units.isActive(accused_unit) and not dfhack.units.isDead(accused_unit) then
                        -- If Realistic Arrests is ON, this means the thief was NOT caught. The crime is completely silent.
                        if not isRealisticArrestsEnabled() then
                            local thief_name = dfhack.units.getReadableName(accused_unit)
                            cihq_announce(
                                "CI-HQ: " .. thief_name .. " committed " .. crime_name .. ". No guards were nearby. Handle it from the case list.", COLOR_YELLOW, true)
                        end
                    else
                        if not isRealisticArrestsEnabled() then
                            cihq_announce(
                                "CI-HQ: " .. crime_name .. " reported. The suspect is not on the map. Check the Cases tab.", COLOR_LIGHTRED, true)
                        end
                    end
                end
            end
        end
    end
end

--
-- Background Monitor Daemon
--

GLOBAL_INITIAL_SCAN_DONE = GLOBAL_INITIAL_SCAN_DONE or false

function ci_alert_monitor_tick()
    -- Restart the interrogation monitor if any watches are active/dispatched
    for _, watch in pairs(interrogation_watchlist) do
        if watch.status == 'active' or watch.status == 'dispatched' then
            startInterrogationMonitor()
            break
        end
    end
    
    local is_initial_scan = not GLOBAL_INITIAL_SCAN_DONE
    
    -- Cache configuration states once per tick to prevent redundant pcall/string parsing in the hot loop
    local no_armok_active = false
    pcall(function() no_armok_active = require('plugins.overlay').isOverlayEnabled('gui/justice-hq.no_armok') end)
    local villain_alerts_active = isVillainEntryAlertsEnabled()
    
    -- Abort completely if the fortress has no justice system (Captain of the Guard or Sheriff/Hammerer)
    -- You cannot run an intelligence network without law enforcement.
    local guard = findCaptainOfGuard()
    local sheriff = findHammerer()
    if not guard and not sheriff then
        if not GLOBAL_INITIAL_SCAN_DONE then
            cihq_announce("CI-HQ: Suspect alerts are off. Appoint a Captain of the Guard or Sheriff to turn them on.", COLOR_LIGHTRED, true)
            GLOBAL_INITIAL_SCAN_DONE = true
        end
        return
    end
    
    -- Pre-build the crime cache only if new crimes were added or cache is missing, to prevent O(N^2) freezing
    local current_crime_count = #df.global.world.crimes.all
    if not CRIME_CACHE or GLOBAL_LAST_CRIME_COUNT ~= current_crime_count then
        initCrimeCache()
        GLOBAL_LAST_CRIME_COUNT = current_crime_count
    end
    
    for _, unit in ipairs(df.global.world.units.active) do
        if dfhack.units.isDead(unit) or not dfhack.units.isActive(unit) then goto skip_mon end
        if GLOBAL_ALERTED_UNITS[unit.id] then goto skip_mon end
        
        local dominated = dfhack.units.isCitizen(unit)
            or dfhack.units.isResident(unit)
            or dfhack.units.isVisiting(unit)
            
        if dominated and not dfhack.units.isInvader(unit) then
            if unit.profession == df.profession.BABY or unit.profession == df.profession.CHILD then goto skip_mon end
            if unit.flags1.tame then goto skip_mon end

            local is_suspect = false
            local hfid = unit.hist_figure_id
            
            if hfid ~= -1 then
                local hf = df.historical_figure.find(hfid)
                if hf then
                    local intrigue_data = getHfIntrigueData(hf, no_armok_active)
                    if intrigue_data.is_villain then is_suspect = true end
                end
                
                local open_crimes = getOpenCrimes(hfid)
                
                if #open_crimes > 0 then
                    if not is_initial_scan and villain_alerts_active then
                        local name = dfhack.units.getReadableName(unit)
                        local crime_names = {}
                        for _, c in ipairs(open_crimes) do
                            local cname = getCrimeName(c.mode)
                            table.insert(crime_names, cname)
                        end
                        
                        df.global.pause_state = true
                        pcall(function()
                            if dfhack.gui.revealInDwarfmodeMap then
                                dfhack.gui.revealInDwarfmodeMap(unit.pos, true)
                            elseif dfhack.gui.pauseRecenter then
                                dfhack.gui.pauseRecenter(unit.pos)
                            elseif dfhack.gui.recenterCamera then
                                dfhack.gui.recenterCamera(unit.pos)
                            end
                        end)
                        
                        local text = "Wanted criminal in the fort: " .. name .. "\n\nWanted for: " .. table.concat(crime_names, ", ") .. "\n\nArrest them before they leave."
                        require('gui.dialogs').showMessage("Justice HQ Alert", text, COLOR_LIGHTRED)
                        pcall(function() dfhack.gui.makeAnnouncement(df.announcement_type.MEGABEAST_ARRIVAL, {D_DISPLAY=true}, unit.pos, "JUSTICE HQ: Wanted criminal " .. name .. " is in the fort.", COLOR_LIGHTRED, true) end)
                    end
                    GLOBAL_ALERTED_UNITS[unit.id] = true
                    goto skip_mon
                end
            end
            
            if not is_suspect then
                local crimes = getUnitCrimeData(unit)
                if crimes.times_accused > 0 then
                    is_suspect = true
                end
            end
            
            if is_suspect then
                if not is_initial_scan and villain_alerts_active then
                    local name = dfhack.units.getReadableName(unit)
                    cihq_announce("CI-HQ: Suspect spotted: " .. name .. ".", COLOR_LIGHTRED, true)
                end
                GLOBAL_ALERTED_UNITS[unit.id] = true
            end
        end
        ::skip_mon::
    end
    
    -- Also poll crimes as fallback
    processNewCrimes(is_initial_scan)
    
    GLOBAL_INITIAL_SCAN_DONE = true
end

-- ===========================
-- State Change Handler
-- ===========================

dfhack.onStateChange[GLOBAL_KEY] = function(sc)
    if sc == SC_MAP_UNLOADED then
        enabled = false
        return
    end

    if sc == SC_PAUSED and enabled and GLOBAL_INITIAL_SCAN_DONE then
        -- Trigger crime scan instantly when the game pauses (e.g., from vanilla theft announcements)
        processNewCrimes(false)
    end

    if sc ~= SC_MAP_LOADED or df.global.gamemode ~= df.game_mode.DWARF then
        return
    end

    load_state()
    if enabled then
        repeatUtil.scheduleUnlessAlreadyScheduled('ci-hq-monitor', 1200, 'ticks', ci_alert_monitor_tick)
    end
end

-- ===========================

if dfhack_flags.module then
    return
end

local function handle_enable_disable(action)
    if action == 'enable' or action == '1' then
        enabled = true
        persist_state()
        repeatUtil.scheduleUnlessAlreadyScheduled('ci-hq-monitor', 1200, 'ticks', ci_alert_monitor_tick)
        print("CI-HQ: Background suspect alerts on.")
        return true
    elseif action == 'disable' or action == '0' then
        enabled = false
        persist_state()
        repeatUtil.cancel('ci-hq-monitor')
        GLOBAL_INITIAL_SCAN_DONE = false
        GLOBAL_ALERTED_UNITS = {}
        GLOBAL_ALERTED_CRIMES = {}
        print("CI-HQ: Background suspect alerts off.")
        return true
    end
    return false
end

-- Handle enable/disable from gui/control-panel or dfhack_flags
if dfhack_flags and dfhack_flags.enable then
    local action = dfhack_flags.enable_state and 'enable' or 'disable'
    if handle_enable_disable(action) then
        return
    end
end

-- For manual arguments passed to the script via console, we just use the global `args` if available, or just ignore since we use dfhack_flags
if _G.args and type(_G.args) == 'table' and #_G.args > 0 then
    if handle_enable_disable(_G.args[1]) then
        return
    end
end

local screen = JusticeHQ()
screen:show()
