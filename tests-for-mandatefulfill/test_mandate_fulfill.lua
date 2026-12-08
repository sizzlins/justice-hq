-- ============================================================
-- mandate-fulfill test suite
-- Runs inside DF via: dfhack-run lua -f <this file>
-- Mutates the live save (test mandates/orders/items are cleaned up;
-- the crowned monarch is intentionally left in place).
-- ============================================================
local W = df.global.world
local MARK = 999777

local PASS, FAIL = 0, 0
local FAILURES = {}

local function check(name, cond, detail)
    if cond then
        PASS = PASS + 1
        print('  PASS | ' .. name)
    else
        FAIL = FAIL + 1
        FAILURES[#FAILURES + 1] = name .. (detail and (' -- ' .. tostring(detail)) or '')
        print('  FAIL | ' .. name .. (detail and (' -- ' .. tostring(detail)) or ''))
    end
end

local function norders() return #W.manager_orders.all end

local function cleanup_mandates()
    for i = #W.mandates.all - 1, 0, -1 do
        local m = W.mandates.all[i]
        if m.timeout_limit == MARK then
            W.mandates.all:erase(i)
            m:delete()
        end
    end
end

local function cleanup_old_probes()
    for i = #W.mandates.all - 1, 0, -1 do
        local m = W.mandates.all[i]
        if m.timeout_limit == 999999 then
            W.mandates.all:erase(i)
            m:delete()
        end
    end
end

local function delete_first_orders(n)
    for _ = 1, n do
        if #W.manager_orders.all == 0 then return end
        local o = W.manager_orders.all[0]
        W.manager_orders.all:erase(0)
        o:delete()
    end
end

local function add_mandate(unit, item_type, amount, opts)
    opts = opts or {}
    local m = df.mandate:new()
    m.unit = unit
    m.mode = (opts.mode ~= nil) and opts.mode or df.mandate_type.Make
    m.item_type = item_type
    m.item_subtype = (opts.subtype ~= nil) and opts.subtype or -1
    m.mat_type = (opts.mat_type ~= nil) and opts.mat_type or -1
    m.mat_index = (opts.mat_index ~= nil) and opts.mat_index or -1
    m.amount_total = amount
    m.amount_remaining = (opts.remaining ~= nil) and opts.remaining or amount
    m.timeout_counter = 0
    m.timeout_limit = MARK
    W.mandates.all:insert('#', m)
    return m
end

local function setup_order(job_name, amount, conditional)
    local o = df.manager_order:new()
    o.job_type = df.job_type[job_name]
    o.amount_left = amount
    o.amount_total = amount
    o.frequency = df.workquota_frequency_type.OneTime
    o.item_subtype = -1
    o.mat_type = -1
    o.mat_index = -1
    if conditional then
        o.item_conditions:insert('#', df.manager_order_condition_item:new())
    end
    W.manager_orders.all:insert(0, o)
    return o
end

local function run_mod(...)
    local before = norders()
    dfhack.run_script('mandate-fulfill', ...)
    return norders() - before
end

local function match_orders(actual, expected)
    local used, missing = {}, {}
    for _, e in ipairs(expected) do
        local found = false
        for i, o in ipairs(actual) do
            if not used[i]
                and df.job_type[o.job_type] == e.job
                and o.amount_left == e.amount
                and (e.mat_type == nil or o.mat_type == e.mat_type)
                and (e.mat_index == nil or o.mat_index == e.mat_index)
                and (e.subtype == nil or o.item_subtype == e.subtype)
            then
                used[i] = true; found = true; break
            end
        end
        if not found then missing[#missing + 1] = string.format('%s x%d', e.job, e.amount) end
    end
    return #missing == 0, table.concat(missing, ', ')
end

local function front_orders(n)
    local t = {}
    for i = 0, n - 1 do t[#t + 1] = W.manager_orders.all[i] end
    return t
end

local function find_issuer()
    local fallback
    for _, u in ipairs(W.units.active) do
        local ok, np = pcall(dfhack.units.getNoblePositions, u)
        if ok and np then
            for _, p in ipairs(np) do
                if p.position and p.position.code == 'MONARCH' then return u end
                if p.position and p.position.code == 'MAYOR' then fallback = fallback or u end
            end
        end
    end
    return fallback
end

local function run_case(name, fn)
    cleanup_mandates()
    local ctx = { n0 = norders() }
    print('\n== ' .. name .. ' ==')
    local ok, err = pcall(fn, ctx)
    local added = norders() - ctx.n0
    if added > 0 then delete_first_orders(added) end
    cleanup_mandates()
    if not ok then check(name .. ': completed without error', false, err) end
end

-- ============================================================
-- Setup
-- ============================================================
cleanup_old_probes()
cleanup_mandates()

local M = find_issuer()
print('issuer unit: ' .. tostring(M and dfhack.units.getReadableName(M)))
check('an issuer unit exists in the fort', M ~= nil)

-- ============================================================
-- Cases
-- ============================================================
run_case('single mandate, clean item', function()
    add_mandate(M, df.item_type.CROWN, 3)
    local a = run_mod()
    check('one order queued', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('job is MakeCrown', df.job_type[o.job_type] == 'MakeCrown')
    check('amount is 3', o.amount_left == 3 and o.amount_total == 3,
        tostring(o.amount_left) .. '/' .. tostring(o.amount_total))
    check('order is unconditional', #o.item_conditions == 0 and #o.order_conditions == 0)
    check('stone material (INORGANIC)', o.mat_type == 0, 'mat_type=' .. tostring(o.mat_type))
    check('frequency OneTime', o.frequency == df.workquota_frequency_type.OneTime)
    local a2 = run_mod()
    check('second run queues nothing', a2 == 0, 'added=' .. a2)
end)

run_case('partial existing order -> shortfall only', function()
    setup_order('MakeRing', 2)
    add_mandate(M, df.item_type.RING, 5)
    local a = run_mod()
    check('one shortfall order', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('shortfall amount is 3', df.job_type[o.job_type] == 'MakeRing' and o.amount_left == 3,
        tostring(df.job_type[o.job_type]) .. ' x' .. tostring(o.amount_left))
end)

run_case('existing order already covers demand', function()
    setup_order('MakeScepter', 5)
    add_mandate(M, df.item_type.SCEPTER, 3)
    local a = run_mod()
    check('nothing queued', a == 0, 'added=' .. a)
end)

run_case('duplicate mandates are combined', function()
    add_mandate(M, df.item_type.AMULET, 3)
    add_mandate(M, df.item_type.AMULET, 3)
    local a = run_mod()
    check('one combined order', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('combined amount is 6', df.job_type[o.job_type] == 'MakeAmulet' and o.amount_left == 6,
        tostring(df.job_type[o.job_type]) .. ' x' .. tostring(o.amount_left))
end)

run_case('five simultaneous mandates (monarch max)', function()
    local items = {
        { df.item_type.CROWN, 'MakeCrown' },
        { df.item_type.TOY, 'MakeToy' },
        { df.item_type.RING, 'MakeRing' },
        { df.item_type.SCEPTER, 'MakeScepter' },
        { df.item_type.AMULET, 'MakeAmulet' },
    }
    for _, it in ipairs(items) do add_mandate(M, it[1], 1) end
    local a = run_mod()
    check('five orders queued', a == 5, 'added=' .. a)
    local ok, missing = match_orders(front_orders(a), {
        { job = 'MakeCrown', amount = 1 },
        { job = 'MakeToy', amount = 1 },
        { job = 'MakeRing', amount = 1 },
        { job = 'MakeScepter', amount = 1 },
        { job = 'MakeAmulet', amount = 1 },
    })
    check('all five jobs/amounts present', ok, missing)
end)

run_case('mixed duplicates plus existing order', function()
    setup_order('MakeEarring', 2)
    add_mandate(M, df.item_type.EARRING, 3)
    add_mandate(M, df.item_type.EARRING, 4)
    local a = run_mod()
    check('one combined shortfall order', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('needed 7 - existing 2 = 5', df.job_type[o.job_type] == 'MakeEarring' and o.amount_left == 5,
        tostring(df.job_type[o.job_type]) .. ' x' .. tostring(o.amount_left))
end)

run_case('unmapped item is skipped, loop continues', function()
    add_mandate(M, df.item_type.INSTRUMENT, 2)
    add_mandate(M, df.item_type.CROWN, 1)
    local a = run_mod()
    check('only the mapped mandate queued', a == 1, 'added=' .. a)
    check('queued job is MakeCrown', df.job_type[W.manager_orders.all[0].job_type] == 'MakeCrown')
end)

run_case('nil issuer does not crash', function()
    add_mandate(nil, df.item_type.CROWN, 1)
    local a = run_mod()
    check('queued despite nil issuer', a == 1, 'added=' .. a)
end)

run_case('conditional existing order is ignored', function()
    local o = setup_order('MakeFigurine', 5, true)
    check('setup order really has a condition', #o.item_conditions == 1, 'conds=' .. #o.item_conditions)
    add_mandate(M, df.item_type.FIGURINE, 2)
    local a = run_mod()
    check('full amount queued', a == 1, 'added=' .. a)
    local n = W.manager_orders.all[0]
    check('queued MakeFigurine x2', df.job_type[n.job_type] == 'MakeFigurine' and n.amount_left == 2,
        tostring(df.job_type[n.job_type]) .. ' x' .. tostring(n.amount_left))
end)

run_case('material-specific mandate', function()
    local granite = dfhack.matinfo.find('INORGANIC:GRANITE')
    add_mandate(M, df.item_type.GOBLET, 2, { mat_type = granite.type, mat_index = granite.index })
    local a = run_mod()
    check('one order queued', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('material is granite', o.mat_type == granite.type and o.mat_index == granite.index,
        tostring(o.mat_type) .. '/' .. tostring(o.mat_index))
end)

run_case('subtype-specific mandate', function()
    add_mandate(M, df.item_type.WEAPON, 2, { subtype = 6 })
    local a = run_mod()
    check('one order queued', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('job MakeWeapon', df.job_type[o.job_type] == 'MakeWeapon')
    check('subtype is 6', o.item_subtype == 6, 'subtype=' .. tostring(o.item_subtype))
end)

run_case('export mandate is ignored', function()
    add_mandate(M, df.item_type.BRACELET, 1, { mode = df.mandate_type.Export })
    local a = run_mod()
    check('nothing queued', a == 0, 'added=' .. a)
end)

run_case('zero timeout limit does not crash', function()
    local m = add_mandate(M, df.item_type.CROWN, 1)
    m.timeout_limit = 0
    local ok, err = pcall(function() return run_mod() end)
    m.timeout_limit = MARK
    check('run survived timeout_limit=0', ok, tostring(err))
    check('order still queued', ok and err == 1, 'added=' .. tostring(err))
end)

run_case('mandate with zero remaining is ignored', function()
    add_mandate(M, df.item_type.CROWN, 3, { remaining = 0 })
    local a = run_mod()
    check('nothing queued', a == 0, 'added=' .. a)
end)

run_case('king scenario: 5 mandates incl. duplicates + existing', function()
    setup_order('MakeCrown', 1)
    add_mandate(M, df.item_type.CROWN, 3)
    add_mandate(M, df.item_type.CROWN, 2)
    add_mandate(M, df.item_type.TOY, 1)
    add_mandate(M, df.item_type.RING, 1)
    add_mandate(M, df.item_type.SCEPTER, 1)
    local a = run_mod()
    check('four orders queued', a == 4, 'added=' .. a)
    local ok, missing = match_orders(front_orders(a), {
        { job = 'MakeCrown', amount = 4 },   -- (3+2) needed - 1 existing
        { job = 'MakeToy', amount = 1 },
        { job = 'MakeRing', amount = 1 },
        { job = 'MakeScepter', amount = 1 },
    })
    check('grouped amounts correct', ok, missing)
end)

run_case('list and dry modes never queue', function()
    add_mandate(M, df.item_type.CROWN, 2)
    local l = run_mod('--list')
    local d = run_mod('--dry')
    local r = run_mod()
    check('--list queues nothing', l == 0, 'added=' .. l)
    check('--dry queues nothing', d == 0, 'added=' .. d)
    check('real run queues one', r == 1, 'added=' .. r)
end)

run_case('end-to-end: queued order then production clears mandate', function()
    local m = add_mandate(M, df.item_type.CROWN, 3)
    local a = run_mod()
    check('order queued for 3', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('order is MakeCrown x3', df.job_type[o.job_type] == 'MakeCrown' and o.amount_left == 3)

    local ok, items = pcall(dfhack.items.createItem, M, df.item_type.CROWN, -1, -1, -1, false, 3)
    check('created 3 produced crowns', ok and #items == 3,
        ok and ('count=' .. #items) or tostring(items))
    local okr, rem = pcall(function() return m.amount_remaining end)
    check('mandate counted production (remaining 0 or removed)', (not okr) or rem == 0,
        okr and ('remaining=' .. tostring(rem)) or 'mandate removed')

    local a2 = run_mod()
    check('no re-queue after fulfilment', a2 == 0, 'added=' .. a2)

    if ok then
        for _, it in ipairs(items) do
            local iid = it.id
            for i = #W.items.all - 1, 0, -1 do
                if W.items.all[i].id == iid then
                    local x = W.items.all[i]
                    W.items.all:erase(i)
                    x:delete()
                    break
                end
            end
        end
    end
end)

run_case('status does not queue', function()
    add_mandate(M, df.item_type.CROWN, 1)
    local a = run_mod('status')
    check('nothing queued', a == 0, 'added=' .. a)
end)

-- ============================================================
-- Summary
-- ============================================================
cleanup_mandates()
local ok, ru = pcall(require, 'repeat-util')
check('daemon still scheduled', ok and ru.isScheduled('mandate-fulfill') == true)

print('\n================ SUMMARY ================')
print(string.format('PASS: %d   FAIL: %d', PASS, FAIL))
if FAIL > 0 then
    print('Failures:')
    for _, f in ipairs(FAILURES) do print('  - ' .. f) end
end
print('orders now=' .. norders() .. ' mandates now=' .. #W.mandates.all)
