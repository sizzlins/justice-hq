-- ============================================================
-- mandate-fulfill test suite 2: matcher semantics + daemon resilience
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
    m.amount_remaining = amount
    m.timeout_counter = 0
    m.timeout_limit = MARK
    W.mandates.all:insert('#', m)
    return m
end

local function setup_order(job_name, amount, opts)
    opts = opts or {}
    local o = df.manager_order:new()
    o.job_type = df.job_type[job_name]
    o.amount_left = amount
    o.amount_total = (opts.total ~= nil) and opts.total or amount
    o.frequency = df.workquota_frequency_type.OneTime
    o.item_subtype = (opts.subtype ~= nil) and opts.subtype or -1
    o.mat_type = (opts.mat_type ~= nil) and opts.mat_type or -1
    o.mat_index = (opts.mat_index ~= nil) and opts.mat_index or -1
    if opts.conditional then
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

local M = find_issuer()
check('issuer unit still present', M ~= nil)
local granite = dfhack.matinfo.find('INORGANIC:GRANITE')

-- ---------- matcher: subtype wildcard ----------
run_case('wildcard subtype counts any existing subtype', function()
    setup_order('MakeWeapon', 5, { subtype = 6 })
    add_mandate(M, df.item_type.WEAPON, 2)          -- subtype -1
    local a = run_mod()
    check('nothing queued (any weapon satisfies)', a == 0, 'added=' .. a)
end)

run_case('different specific subtype does not match', function()
    setup_order('MakeWeapon', 5, { subtype = 6 })
    add_mandate(M, df.item_type.WEAPON, 2, { subtype = 2 })
    local a = run_mod()
    check('one order queued', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('queued subtype 2', df.job_type[o.job_type] == 'MakeWeapon' and o.item_subtype == 2,
        tostring(df.job_type[o.job_type]) .. ' subtype=' .. tostring(o.item_subtype))
end)

run_case('same specific subtype matches', function()
    setup_order('MakeWeapon', 5, { subtype = 6 })
    add_mandate(M, df.item_type.WEAPON, 2, { subtype = 6 })
    local a = run_mod()
    check('nothing queued', a == 0, 'added=' .. a)
end)

-- ---------- matcher: material ----------
run_case('same material matches', function()
    setup_order('MakeGoblet', 5, { mat_type = granite.type, mat_index = granite.index })
    add_mandate(M, df.item_type.GOBLET, 2, { mat_type = granite.type, mat_index = granite.index })
    local a = run_mod()
    check('nothing queued', a == 0, 'added=' .. a)
end)

run_case('different material does not match', function()
    setup_order('MakeGoblet', 5, { mat_type = granite.type, mat_index = -1 })
    add_mandate(M, df.item_type.GOBLET, 2, { mat_type = granite.type, mat_index = granite.index })
    local a = run_mod()
    check('one order queued', a == 1, 'added=' .. a)
    local o = W.manager_orders.all[0]
    check('queued granite', o.mat_type == granite.type and o.mat_index == granite.index,
        tostring(o.mat_type) .. '/' .. tostring(o.mat_index))
end)

-- ---------- matcher: infinite/standing order ----------
run_case('infinite standing order does not count', function()
    setup_order('MakeAmulet', 0, { total = 0 })   -- amount_total 0 = infinite
    add_mandate(M, df.item_type.AMULET, 2)
    local a = run_mod()
    check('one order queued', a == 1, 'added=' .. a)
    check('queued for 2', W.manager_orders.all[0].amount_left == 2,
        'amount=' .. tostring(W.manager_orders.all[0].amount_left))
end)

-- ---------- queue position ----------
run_case('new orders go to the front of the queue', function()
    local top_before = W.manager_orders.all[0]
    local top_id = top_before.id
    add_mandate(M, df.item_type.CROWN, 1)
    add_mandate(M, df.item_type.TOY, 1)
    local a = run_mod()
    check('two orders queued', a == 2, 'added=' .. a)
    local jobs = {}
    for i = 0, 1 do jobs[df.job_type[W.manager_orders.all[i].job_type]] = true end
    check('both at indices 0-1', jobs.MakeCrown and jobs.MakeToy)
    check('previous top pushed down by 2', W.manager_orders.all[2].id == top_id,
        'id=' .. tostring(W.manager_orders.all[2].id))
end)

-- ---------- daemon entrypoint ----------
run_case('enable runs the daemon and queues immediately', function()
    add_mandate(M, df.item_type.CROWN, 1)
    local a = run_mod('enable')
    check('one order queued by enable', a == 1, 'added=' .. a)
    local ru = require('repeat-util')
    check('daemon scheduled', ru.isScheduled('mandate-fulfill'))
    local a2 = run_mod('enable')
    check('second enable does not duplicate', a2 == 0, 'added=' .. a2)
end)

-- ---------- resilience: forced order-creation error ----------
run_case('daemon survives an order-creation error', function(ctx)
    local wo = reqscript('workorder')
    local orig = wo.create_orders
    wo.create_orders = function() error('forced test error') end
    add_mandate(M, df.item_type.CROWN, 1)
    local ok, err = pcall(function() return run_mod('enable') end)
    wo.create_orders = orig
    check('enable call survived', ok, tostring(err))
    check('no order was created', norders() == ctx.n0, 'orders=' .. norders() .. ' base=' .. ctx.n0)
    local ru = require('repeat-util')
    check('daemon rescheduled after error', ru.isScheduled('mandate-fulfill'))
end)

-- ---------- disable/enable ----------
run_case('disable cancels and enable restores the daemon', function()
    dfhack.run_script('mandate-fulfill', 'disable')
    local ru = require('repeat-util')
    check('disable cancels schedule', not ru.isScheduled('mandate-fulfill'))
    dfhack.run_script('mandate-fulfill', 'enable')
    check('enable restores schedule', ru.isScheduled('mandate-fulfill'))
end)

cleanup_mandates()
print('\n================ SUMMARY ================')
print(string.format('PASS: %d   FAIL: %d', PASS, FAIL))
if FAIL > 0 then
    for _, f in ipairs(FAILURES) do print('  - ' .. f) end
end
print('orders now=' .. norders() .. ' mandates now=' .. #W.mandates.all)
