-- A three-session return needs four closes. Keep only the tail while the
-- stock rules read the market, never a second copy of the full histories.
local function rising(v)
    return v[1] > 0 and v[1] < v[2] and v[2] < v[3]
end

local function median(values)
    table.sort(values)
    local n = #values
    return (values[(n + 1) // 2] + values[n // 2 + 1]) / 2
end

-- Match consecutive dates, not row offsets: a suspended stock's multi-day
-- move must not enter a one-session industry return.
local function collect_history(history, industry, bars, day, days)
    if type(industry) ~= 'string' or industry == '' then return end
    for i = #bars, math.max(2, #bars - days + 1), -1 do
        local a, b = bars[i-1], bars[i]
        if b.date and a.date and b.date <= day and a.date < b.date
            and (util_num(a.close) or 0) > 0 and (util_num(b.close) or 0) > 0 then
            local dates = history[b.date] or {}
            history[b.date] = dates
            local bucket = dates[a.date] or { count = 0, industries = {} }
            dates[a.date] = bucket
            bucket.count = bucket.count + 1
            local returns = bucket.industries[industry] or {}
            bucket.industries[industry] = returns
            returns[#returns+1] = b.close / a.close - 1
        end
    end
end

local function series_for(history, hits, day, days, relative)
    local series = {}
    for _, h in ipairs(hits) do series[h.industry] = {} end
    for i = 1, days do
        local prev, bucket
        for date, v in pairs(history[day] or {}) do
            if not bucket or v.count > bucket.count or (v.count == bucket.count and date > prev) then
                prev, bucket = date, v
            end
        end
        if not bucket then break end
        local market = {}
        for name, values in pairs(bucket.industries) do
            if #values >= 10 and (relative or series[name]) then
                local r = median(values)
                market[#market+1] = r
                if series[name] then series[name][i] = r end
            end
        end
        if relative and #market > 0 then
            local center = median(market)
            for _, v in pairs(series) do if v[i] then v[i] = v[i] - center end end
        end
        day = prev
    end
    return series
end

local function correlation(a, b, days)
    local x, y, xx, yy, xy = 0, 0, 0, 0, 0
    for i = 1, days do
        if not a[i] or not b[i] then return end
        local dx, dy = a[i] - x, b[i] - y
        x, y = x + dx/i, y + dy/i
        xx, yy = xx + dx*(a[i]-x), yy + dy*(b[i]-y)
        xy = xy + dx*(b[i]-y)
    end
    if xx > 0 and yy > 0 then return math.max(-1, math.min(1, xy/math.sqrt(xx*yy))) end
end

-- Only compare to group leaders. A-B and B-C need not imply A-C.
local function group_hits(history, hits, day, days, cut, relative, cap)
    local series = series_for(history, hits, day, days, relative)
    local groups, unknown, shown, largest = {}, 0, 0, 0
    for _, h in ipairs(hits) do
        local v = series[h.industry]
        if not correlation(v, v, days) then
            unknown = unknown + 1
        else
            local best, score
            for _, g in ipairs(groups) do
                local r = correlation(v, series[g.leader], days)
                if r and r >= cut and (not score or r > score) then best, score = g, r end
            end
            if not best then
                best = { leader = h.industry, id = #groups+1, size = 0 }
                groups[#groups+1] = best
            end
            best.size = best.size + 1
            largest = math.max(largest, best.size)
            h.group_id, h.group_leader, h.correlation = best.id, best.leader, score
            h.folded = cap > 0 and best.size > cap or nil
        end
        if not h.folded then shown = shown + 1 end
    end
    return { days = days, threshold = cut, relative = relative, cap = cap, groups = #groups,
             unknown = unknown, shown = shown, concentrated = largest >= 2 and 2*largest >= #hits }
end


local function hit(name, group, market)
    local v, r = group.amount, group.returns
    if #r < 10 or #r < group.total * 0.95 or not rising(v) then return end
    local change = median(r)
    -- A rising numerator and falling positive denominator also imply a
    -- rising share. Check both intervals, not just the two endpoints.
    local a = math.abs(change) <= 1 + 1e-9
    local b = math.abs(change) <= 2 + 1e-9 and market[1] > market[2] and market[2] > market[3]
    if not (a or b) then return end
    return { industry = name, rule = a and (b and 'A+B' or 'A') or 'B',
             change_pct = change, amount_pct = (v[3] / v[1] - 1) * 100, stocks = #r }
end

-- Missing data is not a passing screen. Check known exclusions first so
-- a disqualified stock never needs a supplementary quote.
local function eligible(s)
    if s.change_pct > 15 + 1e-9 or (s.bias and s.bias > 20 + 1e-9)
        or (s.pe_ttm and (s.pe_ttm <= 0 or s.pe_ttm >= 40))
        or (s.turnover and (s.turnover < 0 or s.turnover > 20)) then return false end
    if s.bias and s.pe_ttm and s.turnover then return true end
    return nil
end

local function shortlist(members, field)
    local list = {}
    for _, s in ipairs(members) do
        if s.eligible then list[#list + 1] = s end
    end
    table.sort(list, function(a, b)
        if a[field] == b[field] then return a.code < b.code end
        if field == 'pe_ttm' then return a[field] < b[field] end
        return a[field] > b[field]
    end)
    local result, labels = {}, {}
    for i = 1, math.min(3, #list) do
        local s = list[i]
        result[i] = { code = s.code, name = s.name, change_pct = s.change_pct,
                      pe_ttm = s.pe_ttm, ma20_bias_pct = s.bias, turnover = s.turnover }
        labels[i] = string.format('%s %s %+.2f%% PE %.2f', s.name, s.code, s.change_pct, s.pe_ttm)
    end
    return util_json_array(result), #labels > 0 and table.concat(labels, '、') or '无符合条件的股票'
end

function g_exports.rotation_collect(day, opts)
    opts = opts or {}
    local days = math.max(20, math.min(120, opts.days or cfg_int('ROTATION_CORR_DAYS', 60)))
    local cut = math.max(0, math.min(1, opts.threshold or cfg_num('ROTATION_CORR_THRESHOLD', 0.7)))
    local cap = math.max(0, opts.cap or cfg_int('ROTATION_GROUP_LIMIT', 0))
    local relative = opts.relative
    if relative == nil then relative = cfg_bool('ROTATION_CORR_RELATIVE', true) end
    local history = {}
    local stocks, votes, window, best = {}, {}, nil, 0
    local function observe(item, bars)
        local tail = { industry = item.industry, code = item.code, name = item.name }
        stocks[#stocks + 1] = tail
        if not bars then return end
        collect_history(history, item.industry, bars, day, days)
        for i = math.max(1, #bars - 3), #bars do
            local row = bars[i]
            if row.date and (util_num(row.amount) or 0) > 0 and (util_num(row.close) or 0) > 0 then
                tail[row.date] = row
            end
        end
        -- A suspension must not shift one stock's comparison dates. A
        -- majority window also works when no index was fetched for review.
        local n = #bars
        if n >= 20 and bars[n].date == day then
            local sum = 0
            for i = n-19, n do
                local close = util_num(bars[i].close)
                if not close or close <= 0 then sum = 0; break end
                sum = sum + close
            end
            if sum > 0 then tail.bias = (bars[n].close * 20 / sum - 1) * 100 end
        end
        if n >= 4 and bars[n].date == day then
            local dates = { bars[n-3].date, bars[n-2].date, bars[n-1].date, day }
            for i = 1, 4 do if not tail[dates[i]] then return end end
            local key = table.concat(dates, ',')
            votes[key] = (votes[key] or 0) + 1
            if votes[key] > best then best, window = votes[key], dates end
        end
    end

    local function finish(total, valuations, supplement)
        if total < 10 then return end
        -- Missing files can mimic market contraction. Suppress a partial
        -- scan instead of publishing a signal based on a different universe.
        if #stocks ~= total or best < total * 0.95 then
            return nil, string.format('%s 同期有效日线 %d/%d，覆盖不足，跳过板块判断', day, best, total)
        end
        local market, groups = {0, 0, 0}, {}
        for _, stock in ipairs(stocks) do
            local name = stock.industry
            local g
            if type(name) == 'string' and name ~= '' then
                g = groups[name] or { amount = {0, 0, 0}, returns = {}, members = {}, total = 0 }
                groups[name], g.total = g, g.total + 1
                local base, last = stock[window[1]], stock[day]
                if base and last then
                    local change = (last.close / base.close - 1) * 100
                    g.returns[#g.returns + 1] = change
                    if stock.code then
                        g.members[#g.members + 1] = { code = stock.code, name = stock.name or stock.code,
                                                     change_pct = change, bias = stock.bias, turnover = util_num(last.turnover) }
                    end
                end
            end
            for i = 1, 3 do
                local row = stock[window[i+1]]
                if row then
                    market[i] = market[i] + row.amount
                    if g then g.amount[i] = g.amount[i] + row.amount end
                end
            end
        end
        local hits = {}
        for name, g in pairs(groups) do
            local h = hit(name, g, market)
            if h then hits[#hits + 1] = h end
        end
        if #hits == 0 then return end
        table.sort(hits, function(x, y)
            if x.amount_pct == y.amount_pct then return x.industry < y.industry end
            return x.amount_pct > y.amount_pct
        end)
        local grouping = group_hits(history, hits, day, days, cut, relative, cap)
        history = {}
        local rows, pe_date = valuations(day)
        local missing = {}
        for _, h in ipairs(hits) do
            for _, s in ipairs(groups[h.industry].members) do
                local row = rows[s.code]
                if pe_date == day and row then s.pe_ttm = util_num(row.pe_ttm) end
                if s.bias and eligible(s) == nil then
                    missing[#missing+1] = s.code
                end
            end
        end
        local extra = {}
        if #missing > 0 and supplement then extra = supplement(missing, day) end
        local lines = { '规则3/4：0<PE<40，三日涨幅≤15%，MA20正乖离≤20%，换手率≤20%' }
        lines[#lines+1] = string.format('%d日%s相关 ≥ %.2f：%d 组，无法分组 %d 个%s',
            days, relative and '相对收益' or '原始收益', cut, grouping.groups, grouping.unknown,
            grouping.concentrated and '，注意同向集中' or '')
        local skipped = 0
        for rank, h in ipairs(hits) do
            local members = groups[h.industry].members
            for _, s in ipairs(members) do
                local q = extra[s.code] or {}
                s.pe_ttm = s.pe_ttm or util_num(q.pe_ttm)
                s.turnover = s.turnover or util_num(q.turnover)
                s.eligible = eligible(s)
                if s.eligible == nil then skipped = skipped + 1 end
            end
            local gain, low
            h.gainers, gain = shortlist(members, 'change_pct')
            h.low_pe, low = shortlist(members, 'pe_ttm')
            local label = h.group_id and ('组' .. h.group_id) or '未分组'
            if h.correlation then label = label .. string.format(' 同%s %.2f', h.group_leader, h.correlation) end
            lines[#lines + 1] = string.format('%d. %s %s 涨跌%+.2f%% 额%+.1f%% [%s]',
                rank, h.rule, h.industry, h.change_pct, h.amount_pct, label)
            if h.folded then
                lines[#lines+1] = '同组名单已折叠，详见网页'
            else
                lines[#lines+1] = '规则3 强势股：' .. gain
                lines[#lines+1] = '规则4 低估值股：' .. low
            end
        end
        if skipped > 0 then
            lines[#lines+1] = string.format('缺少当日估值、换手率或均线，跳过 %d 只', skipped)
        end
        return { id = 'rotation:' .. day, kind = 'rotation', code = 'rotation', name = '资金潜伏',
                 date = day, hits = hits, grouping = grouping, pe_date = day, candidate_rules = true, skipped = skipped,
                 title = string.format('%s 放量横盘 %d 个行业（A 普通 / B 逆势）', day, #hits),
                 detail = table.concat(lines, '\n') }
    end
    return observe, finish
end
