-- Twenty overlapping three-session returns require 23 closes per stock.
-- These rules consume completed rotation alerts, not strategy.scan parameters.
function g_exports.rotation_rules()
    return {
        gainers = {
            summary = '观察板块活跃后，已经领涨的个股能否延续强势。先筛板块，再从每个板块的合格股票中选三日涨幅最高的 3 只。',
            ranking = '用当日收盘价与 3 个交易日前的收盘价计算涨跌幅，从高到低排列。没有最低涨幅要求，板块普跌时跌幅较小的股票也可能入选。',
        },
        low_pe = {
            summary = '观察板块活跃后，估值较低的个股能否跟涨。先筛板块，再从每个板块的合格股票中选滚动市盈率最低的 3 只。',
            ranking = '按当日滚动市盈率（PE TTM）从低到高排列，不要求股价已经上涨。低 PE 仅表示相对当前盈利的价格较低，不能单独证明低估。',
        },
        signals = util_json_array({
            { label = 'A · 放量横盘', text = '行业最近 3 个交易日的成交额逐日增加，行业三日涨跌幅在 −1% 到 +1% 之间。观察交易变活跃、价格尚未明显变化的行业。' },
            { label = 'B · 逆势放量', text = '同样要求行业成交额连续两次增加，同时全市场成交额连续两次下降。行业三日涨跌幅放宽到 −2% 至 +2%。' },
            { label = 'C1 · 首次异动', text = '此前 5 个交易日行业成交额的标准差不超过均值的 20%，昨日增幅低于 10%。今日成交额比昨日增加至少 50%，占全市场成交额的比例相对增加至少 30%（例如从 1% 升至 1.3%），上涨家数比昨日多。今日涨跌幅在 ±2% 内，昨日和今日的单日涨幅排名都在前 10 名之外。' },
        }),
        coverage = '行业涨跌幅取成分股涨跌幅的中位数。全市场和行业的同期数据覆盖率均须达到 95%，每个行业至少有 10 只有效股票。A/B 用 4 日数据，C1 用 6 日数据。成交额反映交易活跃度，不能据此确认资金净流入。',
        filters = '滚动市盈率大于 0 且小于 40，三日涨幅不超过 15%，收盘价不超过近 20 日收盘均价的 1.2 倍，当日换手率在 0% 至 20% 之间。缺少必要数据的股票跳过。',
        selection = '近20个交易日（含当日）A/B 命中至少两天标记反复潜伏，同日 A+B 只计一次，C1 单独命中不计。若20日数据完整，今天恰好第二次命中，且距首次命中 2～7 个交易日，额外标记 C2 间隔潜伏。C2 仅供观察，不改变名单或排序。同分时股票代码小的优先，不足 3 只不补齐。两条规则分别排序，同一只股票可同时入选。行业按成交额增幅排序，相关性分组只影响展示。',
        basis = '收盘后生成观察名单。研究时从次日开盘算到第 2 个交易日收盘，按板块内个股等权、再按板块等权计算。两日胜率指组合收益为正的信号日占比，不代表单只股票的上涨概率。历史测试未扣交易成本，部分时期缺少换手率，结果仅供参考。',
    }
end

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


-- C1 uses the five sessions before the signal as its volume baseline.
-- Keep the original four-close vote independent of this longer window.
local function first_moves(stocks, groups, dates)
    local totals, by_name = {0,0,0,0,0,0}, {}
    for _, s in ipairs(stocks) do
        local g = groups[s.industry]
        local b
        if g then
            b = by_name[s.industry] or { amount = {0,0,0,0,0,0}, count = 0,
                                         moves = {{},{}}, up = {0,0} }
            by_name[s.industry] = b
        end
        local complete = true
        for i, date in ipairs(dates) do
            local row = s[date]
            if row then
                totals[i] = totals[i] + row.amount
                if b then b.amount[i] = b.amount[i] + row.amount end
            else
                complete = false
            end
        end
        if b and complete then
            b.count = b.count + 1
            for j = 1, 2 do
                local ret = s[dates[j+4]].close / s[dates[j+3]].close - 1
                table.insert(b.moves[j], ret)
                if ret > 0 then b.up[j] = b.up[j] + 1 end
            end
        end
    end
    local names = {}
    for name, b in pairs(by_name) do
        if b.count >= 10 and b.count >= groups[name].total * .95 then
            names[#names+1] = name
            b.ret = {median(b.moves[1]), median(b.moves[2])}
        end
    end
    if #names <= 10 then return end
    for j = 1, 2 do
        table.sort(names, function(a, b)
            local x, y = by_name[a].ret[j], by_name[b].ret[j]
            if x == y then return a < b end
            return x > y
        end)
        for i = 1, 10 do by_name[names[i]].hot = true end
    end
    for _, name in ipairs(names) do
        local b = by_name[name]
        local v = b.amount
        if not b.hot and math.abs(b.ret[2]) <= .02 + 1e-12 and b.up[2] > b.up[1]
            and v[5] < 1.1*v[4] and v[6] >= 1.5*v[5]
            and v[6]*totals[5] >= 1.3*v[5]*totals[6] then
            local mean, variance = 0, 0
            for i = 1, 5 do mean = mean + v[i]/5 end
            for i = 1, 5 do variance = variance + (v[i]-mean)^2/5 end
            if variance <= (.2*mean)^2 then groups[name].c1 = true end
        end
    end
end

local function hit(name, group, market)
    local v, r = group.amount, group.returns
    if #r < 10 or #r < group.total * 0.95 then return end
    local change = median(r)
    -- A rising numerator and falling positive denominator also imply a
    -- rising share. Check both intervals, not just the two endpoints.
    local a = rising(v) and math.abs(change) <= 1 + 1e-9
    local b = rising(v) and math.abs(change) <= 2 + 1e-9 and market[1] > market[2] and market[2] > market[3]
    if not (a or b or group.c1) then return end
    return { industry = name, rule = a and (b and 'A+B' or 'A') or (b and 'B' or 'C1'), c1 = group.c1,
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

function g_exports.rotation_prepare(day, groups, hits, valuations, supplement)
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
    return extra
end

function g_exports.rotation_lists(h, members, extra)
    local skipped = 0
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
    return gain, low, skipped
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
    local long_votes, six, coverage = {}, nil, 0
    local function observe(item, bars)
        local tail = { industry = item.industry, code = item.code, name = item.name }
        stocks[#stocks + 1] = tail
        if not bars then return end
        collect_history(history, item.industry, bars, day, days)
        for i = math.max(1, #bars - 22), #bars do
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
            if n >= 6 and tail[bars[n-5].date] and tail[bars[n-4].date] then
                local all = {bars[n-5].date, bars[n-4].date, table.unpack(dates)}
                local id = table.concat(all, ',')
                long_votes[id] = (long_votes[id] or 0) + 1
                if long_votes[id] > coverage then coverage, six = long_votes[id], all end
            end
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
        if coverage >= total * .95 then first_moves(stocks, groups, six) end
        local hits = {}
        for name, g in pairs(groups) do
            local h = hit(name, g, market)
            if h then hits[#hits + 1] = h end
        end
        local summary, sessions = rotation_history(stocks, groups, day, total)
        for _, h in ipairs(hits) do
            local b = summary[h.industry]
            if b then h.latent_count, h.latent_last = b.count, b.last end
            if b and b.c2 then h.c2 = b.c2 end
        end
        if opts.capture then
            local ok, err = pcall(opts.capture, day, summary, sessions)
            if not ok then cfg_log_error('policy snapshot: %s', tostring(err)) end
        end
        if opts.capture_only or #hits == 0 then return end
        table.sort(hits, function(x, y)
            if x.amount_pct == y.amount_pct then return x.industry < y.industry end
            return x.amount_pct > y.amount_pct
        end)
        local grouping = group_hits(history, hits, day, days, cut, relative, cap)
        history = {}
        local extra = rotation_prepare(day, groups, hits, valuations, supplement)
        local lines = { '规则3/4：0<PE<40，三日涨幅≤15%，MA20正乖离≤20%，换手率≤20%' }
        lines[#lines+1] = string.format('%d日%s相关 ≥ %.2f：%d 组，无法分组 %d 个%s',
            days, relative and '相对收益' or '原始收益', cut, grouping.groups, grouping.unknown,
            grouping.concentrated and '，注意同向集中' or '')
        local skipped = 0
        for rank, h in ipairs(hits) do
            local gain, low, missing = rotation_lists(h, groups[h.industry].members, extra)
            skipped = skipped + missing
            local label = h.group_id and ('组' .. h.group_id) or '未分组'
            if h.correlation then label = label .. string.format(' 同%s %.2f', h.group_leader, h.correlation) end
            lines[#lines + 1] = string.format('%d. %s %s 涨跌%+.2f%% 额%+.1f%% [%s]',
                rank, h.rule .. (h.c1 and ' 首次异动' or ''), h.industry, h.change_pct, h.amount_pct, label)
            if h.c2 then
                lines[#lines+1] = string.format('C2 间隔潜伏 · %s → %s，间隔%d个交易日',
                    h.c2.first, h.latent_last, h.c2.gap)
            elseif h.latent_count and h.latent_count >= 2 then
                lines[#lines+1] = string.format('近20日潜伏%d次，最近 %s', h.latent_count, h.latent_last)
            end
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
                 title = string.format('%s 板块信号 %d 个行业（A 普通 / B 逆势 / C1 首次异动）', day, #hits),
                 detail = table.concat(lines, '\n') }
    end
    return observe, finish
end
-- Rebuild the window from the same scan, so restarting the host or missing a
-- daily push cannot manufacture an extra occurrence or hide a quiet session.
function g_exports.rotation_history(stocks, groups, day, total)
    local dates, seen, boards = {}, {}, {}
    for _, s in ipairs(stocks) do
        for date, row in pairs(s) do
            if type(row) == 'table' and date <= day and date:match('^%d%d%d%d%-') then
                seen[date] = (seen[date] or 0) + 1
            end
        end
    end
    for date, n in pairs(seen) do if n > total/2 then dates[#dates+1] = date end end
    table.sort(dates)
    while #dates > 23 do table.remove(dates, 1) end
    local n = #dates
    if n < 4 or dates[n] ~= day then return boards end
    local buckets, market, horizons, first = {}, {}, {2,5}, {}
    for name, g in pairs(groups) do
        if #g.returns >= 10 and #g.returns >= g.total*.95 then
            buckets[name] = {}
            boards[name] = { members = g.members, c1 = g.c1, count = 0, recent = 0,
                change_pct = median(g.returns), coverage = 0, moves = {} }
        end
    end
    for i = 1, n do
        local date, prev = dates[i], dates[i-1]
        market[i] = 0
        for name, series in pairs(buckets) do
            series[i] = { volume = 0, returns = {}, daily = {}, total = groups[name].total }
        end
        for _, s in ipairs(stocks) do
            local row = s[date]
            if row then
                market[i] = market[i] + row.amount
                local series = buckets[s.industry]
                if series then
                    local b = series[i]
                    b.volume = b.volume + row.amount
                    local base = s[dates[i-3]]
                    if base then b.returns[#b.returns+1] = 100*(row.close/base.close-1) end
                    if s[prev] then b.daily[#b.daily+1] = row.close/s[prev].close-1 end
                    for _, k in ipairs(horizons) do
                        local start = s[dates[i-k+1]]
                        if start and (util_num(start.open) or 0)>0 and i>n-6 then
                            local key = 'r'..k
                            b[key] = (b[key] or 0) + 100*(row.close/start.open-1)
                            b[key..'n'] = (b[key..'n'] or 0)+1
                        end
                    end
                end
            end
        end
        if i >= math.max(4,n-19) then
            local ranks = {}
            for name, series in pairs(buckets) do
                local b, board = series[i], boards[name]
                if #b.daily >= 10 and #b.daily >= b.total*.95 then
                    ranks[#ranks+1] = {name=name, value=median(b.daily)}
                end
                if math.min(seen[date],seen[prev],seen[dates[i-2]],seen[dates[i-3]]) >= total*.95
                    and #b.returns >= 10 and #b.returns >= b.total*.95 then
                    board.coverage = board.coverage+1
                    b.amount = {series[i-2].volume,series[i-1].volume,b.volume}
                    if hit(name,b,{market[i-2],market[i-1],market[i]}) then
                        board.count, board.last = board.count+1, date
                        -- A partial window could conceal a third hit. Count sessions,
                        -- including neither weekend gaps nor a second vote for A+B.
                        if board.count == 1 then first[name] = i end
                        if i == n and board.coverage == 20 and board.count == 2 then
                            local gap = i - first[name]
                            if gap >= 2 and gap <= 7 then
                                board.c2 = { first = dates[first[name]], gap = gap }
                            end
                        end
                        if i>n-10 then board.recent = board.recent+1 end
                    end
                end
                if i>n-6 then
                    local move = {}
                    for _, k in ipairs({'r2','r5'}) do
                        if (b[k..'n'] or 0) >= math.max(10,b.total*.95) then move[k]=b[k]/b[k..'n'] end
                    end
                    board.moves[date] = move
                end
            end
            if i>n-6 then
                table.sort(ranks,function(a,b)
                    if a.value==b.value then return a.name<b.name end
                    return a.value>b.value
                end)
                for rank,x in ipairs(ranks) do boards[x.name].moves[date].rank = rank end
            end
        end
    end
    return boards, dates
end
