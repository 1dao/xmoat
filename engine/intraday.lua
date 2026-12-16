-- Beijing session time and a dated trade are both required. A cached close
-- or a request timestamp is not evidence that the market is open.
local function session(clock)
    local hm = clock.hm
    return clock.iso_wday <= 5 and
        ((hm >= '09:30' and hm <= '11:30') or (hm >= '13:00' and hm <= '15:00'))
end

local function minutes(hm)
    return tonumber(hm:sub(1, 2)) * 60 + tonumber(hm:sub(4, 5))
end

local function valid(q, clock)
    if not q or not session(clock) then return false end
    for _, k in ipairs({'price','pre_close','open','high','low','volume','amount','avg_price'}) do
        if not util_num(q[k]) or q[k] <= 0 then return false end
    end
    if q.high < math.max(q.price, q.open) or q.low > math.min(q.price, q.open)
        or q.avg_price > q.high + 0.02 or q.avg_price < q.low - 0.02 then return false end
    if q.source == 'sina' or q.source == 'tencent' then
        if q.date ~= clock.date then return false end
        local hm = q.updated_at:sub(12,16)
        local age = minutes(clock.hm) - minutes(hm)
        return session({hm=hm, iso_wday=clock.iso_wday}) and age >= 0 and age <= 2
    end
    local last
    for _, bar in ipairs(q.minutes or {}) do
        if bar.date == clock.date and bar.volume > 0 then last = bar end
    end
    if not last or not last.hm:match('^%d%d:%d%d$') or tonumber(last.hm:sub(4)) >= 60 then return false end
    local age = minutes(clock.hm) - minutes(last.hm)
    -- One-minute bars may be labelled with the end of the current minute.
    if age < (q.source == 'tdx' and -1 or 0) or age > 2 then return false end
    q.updated_at = clock.date .. 'T' .. last.hm .. ':00+08:00'
    return true
end

-- Only a complete 10:05-10:30 window can confirm failure to set a new high.
local function stalled(q, clock)
    if not q.minutes or clock.hm < '10:30' or clock.hm > '11:30' then return false end
    local before, after, seen = 0, 0, {}
    for _, b in ipairs(q.minutes) do
        if b.date == clock.date and b.volume > 0 then
            if b.hm < '10:05' then before = math.max(before, b.high)
            elseif b.hm <= '10:30' then
                seen[b.hm] = true
                after = math.max(after, b.high)
            end
        end
    end
    for i = 5, 30 do if not seen[string.format('10:%02d', i)] then return false end end
    return before > 0 and after <= before and q.high <= before
end

function g_exports.intraday_judge(q, rows, days, clock)
    if not valid(q, clock) then return nil, '行情无效或过期' end
    local sum, n = 0, 0
    for i = #rows, 1, -1 do
        local b = rows[i]
        local hi, lo, c = util_num(b.high), util_num(b.low), util_num(b.close)
        if b.date < clock.date and hi and lo and c and hi >= c and c >= lo and lo > 0 then
            sum, n = sum + (hi - lo) / c * 100, n + 1
            if n == days then break end
        end
    end
    if n < days or sum <= 0 then return nil, '有效历史振幅不足，请刷新日线' end
    local avg = sum / n
    local weak, pull = avg * 0.10, avg * 0.25
    local change = (q.price / q.pre_close - 1) * 100
    local opening = (q.price / q.open - 1) * 100
    local retreat = (1 - q.price / q.high) * 100
    local signals = util_json_array({})
    local function add(rule, value, threshold, title)
        table.insert(signals, { rule = rule, value = value, threshold = threshold,
            title = string.format('%s %.2f%%（阈值 %.2f%%）', title, value, threshold) })
    end
    if clock.hm <= '10:30' then
        if change <= -weak then add('weak_vs_prev_close', change, -weak, '早盘较昨收') end
        if opening <= -weak then add('weak_vs_open', opening, -weak, '早盘较开盘') end
    end
    if retreat > pull and q.price < q.avg_price then
        add('intraday_pullback', retreat, pull, '跌破均价，高点回撤')
    end
    if change > 7 and stalled(q, clock) then
        add('rapid_rise_stall', change, 7, '10:05–10:30 未创新高，较昨收')
    end
    return { code = q.code, price = q.price, pre_close = q.pre_close, open = q.open,
        high = q.high, low = q.low, avg_price = q.avg_price, source = q.source,
        change_pct = change, avg_amp = avg, weak_thresh = weak, pullback_thresh = pull,
        triggered = #signals > 0, signals = signals, updated_at = q.updated_at, date = clock.date }
end

-- Check the clock again after each potentially slow network operation.
function g_exports.intraday_quote(code, clock_fn)
    local now = clock_fn or schedule_clock
    for _, fetch in ipairs({tdx_intraday, source_em_fetch_intraday,
        function(c) return snapshot_fetch(c, 'sina') end,
        function(c) return snapshot_fetch(c, 'tencent') end}) do
        local q = fetch(code)
        local clock = now(8)
        if not session(clock) then return nil, '非交易时段' end
        if valid(q, clock) then return q end
    end
    return nil, '通达信、东方财富、新浪和腾讯均无有效盘中行情'
end

function g_exports.intraday_check(code, days)
    local clock = schedule_clock(8)
    if not session(clock) or calendar_is_trading_day(clock.date) == false then
        return nil, 'unavailable', '非交易时段'
    end
    local doc = quote_load(code)
    if not doc or not doc.rows then return nil, 'not_fetched', '请先刷新日线' end
    local q, why = intraday_quote(code)
    if not q then
        if why == '非交易时段' then return nil, 'unavailable', why end
        return nil, 'upstream', why, clock.date
    end
    local result, err = intraday_judge(q, doc.rows, days or 21, schedule_clock(8))
    if not result then return nil, 'upstream', err end
    return result
end

function g_exports.intraday_record(result)
    -- Recheck after network yields: a holding might have been cleared.
    local entry = watch_get(result.code)
    if not entry or not entry.position then return 0 end
    if not result.triggered then return 0 end
    local stock = stock_load(result.code)
    local events = {}
    for _, signal in ipairs(result.signals) do
        table.insert(events, { id = table.concat({'intraday_t', result.code, result.date, signal.rule}, ':'),
            kind = 'intraday_t', code = result.code, name = stock and stock.name or result.code,
            date = result.date, rule = signal.rule, title = signal.title,
            detail = result.updated_at .. ' · ' .. result.source })
    end
    return alerts_record(events)
end

-- Keep data failures separate from trading signals. A persistent outage
-- should not send the same message every thirty seconds.
function g_exports.intraday_record_failure(code, date, why)
    local entry = watch_get(code)
    if not entry or not entry.position then return 0 end
    local stock = stock_load(code)
    return alerts_record({ {
        id = table.concat({ 'intraday_data', code, date }, ':'),
        kind = 'intraday_data', code = code, name = stock and stock.name or code,
        date = date, title = '盘中行情获取失败', detail = why .. '，本次跳过持仓检查',
    } })
end

local running, next_run = false, 0
function g_exports.intraday_tick()
    local seconds = cfg_int('INTRADAY_INTERVAL_SEC', 0)
    if seconds <= 0 or running or alerts_running() or util_now_ms() < next_run then return end
    if not session(schedule_clock(8)) then return end
    next_run = util_now_ms() + math.max(30, seconds) * 1000
    running = true
    sched_spawn('intraday', function()
        local ok, err = pcall(function()
            local codes, added = {}, 0
            for _, entry in ipairs(watch_list()) do
                if entry.position then codes[#codes + 1] = entry.code end
            end
            for _, code in ipairs(codes) do
                local result, reason, msg, failed_date = intraday_check(code)
                if result then added = added + intraday_record(result)
                elseif reason ~= 'unavailable' then
                    cfg_log_warn('%s intraday: %s', code, msg)
                    if failed_date then added = added + intraday_record_failure(code, failed_date, msg) end
                end
            end
            if added > 0 then alerts_flush_later() end
        end)
        running = false
        if not ok then cfg_log_error('intraday: %s', tostring(err)) end
    end)
end
