-- engine/quote.lua — daily prices, kept locally and extended from the last day
-- already held.
--
-- Exports: quote_load, quote_refresh, quote_series, quote_status, quote_view,
--          quote_resolve, quote_merge, quote_is_stale, quote_prefetch
--
-- WHY A CACHE AT ALL. Everything technical — moving averages, a chip
-- distribution, a backtest — reads years of daily bars. Fetching those again
-- for every report would be a megabyte per stock per look, which is rude to
-- the data source and unusable on a phone. So a series is fetched once and
-- afterwards only extended: a refresh asks for the days after the last one
-- kept, a few hundred bytes.
--
-- WHY IT CAN STILL REFETCH EVERYTHING. The series is forward-adjusted, so a
-- dividend or a split rewrites every past price in it. That is what the
-- overlap is for: an incremental fetch starts a little before the last day
-- kept, and if a day present in both copies now has a different close, the two
-- halves cannot be spliced and the whole history is fetched again. Without
-- that check a chart would quietly develop a step at the last ex-dividend
-- date, and every indicator reading across it would be wrong.
--
-- An INDEX is the same data under another name: 'idx:000001' is the Shanghai
-- Composite. It is cached the same way, which is what the market review reads.
--
-- TWO SOURCES, and a cache remembers which one filled it.
--   em   Eastmoney's JSON: forward-adjusted by the source, and the only one
--        that carries the turnover rate, which the chip distribution needs.
--        Half a megabyte per stock, and the server starts refusing after a
--        couple of dozen in a row.
--   tdx  the 通达信 protocol (engine/tdx.lua): 14 KB of binary per stock over
--        a connection that stays open, adjusted by us from the ex-rights
--        records, no turnover rate.
-- A watched stock is therefore asked of Eastmoney, and a wide scan of TDX.
-- Asking for a source the cache was not filled with refetches the whole series
-- rather than splicing two of them together.
--
-- Try the other source once, including failures during a full adjustment
-- refetch. A batch shares one paced Eastmoney lane even with 32 TDX workers.
local OVERLAP_DAYS = 10
local FALLBACK = { em = 'tdx', tdx = 'em' }
local LABEL = { em = '东方财富', tdx = '通达信' }
local DRIFT = 0.002              -- 0.2%: rounding differs, an adjustment does not

local inflight = {}
local em_busy, em_ready = false, 0

local function batch_em(sec, from, deadline)
    local function available() return not em_busy and util_now_ms() >= em_ready end
    -- Several waiters can wake on one tick. Only the first can take the lane.
    while not available() do
        local left = deadline - util_now_ms()
        if left <= 0 then return nil, '预取超时' end
        sched_wait_until(available, left)
    end
    if util_now_ms() >= deadline then return nil, '预取超时' end
    em_busy = true
    local ok, res, err = pcall(source_em_fetch_kline, sec, from)
    em_busy = false
    em_ready = util_now_ms() + cfg_int('STRATEGY_PACE_MS', 1500)
    if not ok then return nil, tostring(res) end
    return res, err
end

-- 'idx:000001' is an index, a bare code is a stock. Returns
--   { key, kind, sec = { code, market } }
-- or nil plus a message.
function g_exports.quote_resolve(code)
    local idx = tostring(code or ''):match('^idx:(%d%d%d%d%d%d)$')
    if idx then
        -- Shenzhen's indices are 399xxx and Beijing's 899xxx; everything else
        -- quoted this way (000001, 000300, 000688) is Shanghai's.
        local p3 = idx:sub(1, 3)
        local market = (p3 == '399' or p3 == '899') and 'SZ' or 'SH'
        return { key = 'quote:idx:' .. idx, kind = 'index', sec = { code = idx, market = market } }
    end
    local sec, err = source_em_security(code)
    if not sec then return nil, err end
    return { key = 'quote:' .. sec.code, kind = 'stock', sec = sec }
end

-- The cached series, or nil. Returns nil plus a message only when the file
-- exists and cannot be read — a caller must not then overwrite it.
function g_exports.quote_load(code)
    local t, err = quote_resolve(code)
    if not t then return nil, err end
    return store_load(t.key)
end

-- Splice `fresh` (oldest first) onto `old`. Returns the merged rows and
-- whether the overlap disagreed, which means the adjustment changed and the
-- old rows are no longer comparable with the new ones.
function g_exports.quote_merge(old, fresh)
    local drifted = false
    local by_date = {}
    for _, r in ipairs(old or {}) do by_date[r.date] = r end
    for _, r in ipairs(fresh or {}) do
        local prev = by_date[r.date]
        if prev and prev.close and r.close and prev.close > 0 then
            if math.abs(r.close - prev.close) / prev.close > DRIFT then drifted = true end
        end
        by_date[r.date] = r
    end
    if drifted then return fresh, true end
    local out = {}
    for _, r in pairs(by_date) do out[#out + 1] = r end
    table.sort(out, function(a, b) return a.date < b.date end)
    return out, false
end

-- Whether a cached series should be fetched again.
--
-- Two questions, in this order. First, could anything newer exist at all —
-- engine/calendar.lua answers that from the last bar held and when it was
-- taken, and says no all weekend, all evening and all through a holiday.
-- Only when it might does the age limit decide, because the last bar of a
-- day that is still trading keeps moving.
function g_exports.quote_is_stale(doc, max_age_min)
    if not doc or type(doc.rows) ~= 'table' or #doc.rows == 0 then return true end
    max_age_min = max_age_min or cfg_int('QUOTE_TTL_MIN', 180)
    if max_age_min <= 0 then return true end
    local fetched = doc.fetched_at
    if type(fetched) ~= 'string' then return true end
    if calendar_quiet(doc.last_date, fetched) then return false end
    -- Both sides are util_now_iso, which is UTC: comparing against a local
    -- date here would make a cache look eight hours older or younger than it
    -- is, depending on the machine's timezone.
    local now = util_now_iso()
    local days = util_date_diff_days(fetched:sub(1, 10), now:sub(1, 10))
    if days == nil then return true end
    local function minutes(s)
        local h, m = s:match('T(%d%d):(%d%d)')
        return (tonumber(h) or 0) * 60 + (tonumber(m) or 0)
    end
    local age = days * 24 * 60 + minutes(now) - minutes(fetched)
    return age >= max_age_min
end

-- A snapshot can finish a session, but cannot repair a gap or rebase history.
local function closing_snapshot(code, old, opts)
    local function skip(reason)
        if opts.after_tdx then return nil, nil, '跳过收盘快照：' .. reason end
    end
    if opts.full then return skip('全量重建') end
    if not old or old.adjust ~= 'qfq' or not old.rows then return skip('无前复权缓存') end
    local day = calendar_archive_day(opts.now)
    if not day or (opts.target and day ~= opts.target) then return skip('无匹配收盘日') end
    local n = #old.rows
    if n > 0 and old.rows[n].date == day then n = n - 1 end
    local prev = old.rows[n]
    if not prev or not util_num(prev.close) or prev.close <= 0
        or not util_date_valid(prev.date) or prev.date >= day then return skip('无有效昨收') end
    local next_day = calendar_next_weekday(prev.date)
    while next_day and next_day < day and calendar_is_trading_day(next_day) == false do
        next_day = calendar_next_weekday(next_day)
    end
    if next_day ~= day then return skip('缓存不连续，末日 ' .. prev.date) end
    local errors = {}
    for _, source in ipairs({'sina', 'tencent'}) do
        if opts.deadline and util_now_ms() >= opts.deadline then
            errors[#errors+1] = '收盘快照预取超时'
            break
        end
        local q, why = snapshot_fetch(code, source)
        if q then
            if q.date ~= day or q.updated_at:sub(12,19) < '15:00:00' then
                why = '缺少 ' .. day .. ' 收盘快照'
            elseif math.abs(q.pre_close - prev.close) > 0.0005 then
                why = '昨收与缓存不符，需重新复权'
            else
                local rows = {}
                for i = 1, n do rows[i] = old.rows[i] end
                rows[n+1] = { date=day, open=q.open, high=q.high, low=q.low, close=q.price,
                    volume=q.volume, amount=q.amount, change_pct=q.change_pct,
                    turnover=old.kind ~= 'index' and util_num(q.turnover) or nil }
                return { rows=rows, name=old.name or q.name }, source
            end
        end
        errors[#errors+1] = (source == 'sina' and '新浪 ' or '腾讯 ') .. tostring(why)
    end
    return nil, nil, table.concat(errors, '；')
end

-- COROUTINE-ONLY. Fetch the days that are missing and store the result.
-- Returns the document, or nil plus (error code, message).
--
-- opts = { full = true } forces the whole history rather than an extension,
-- opts.source ('em' or 'tdx') picks which source to ask (the default is
-- PRICE_SOURCE; a cache filled by the other one is replaced, not extended),
-- opts.max_days overrides QUOTE_MAX_DAYS — a scan of the whole market
-- keeps a few hundred days per stock rather than five years of them — and
-- opts.fallback = false stays with the source asked for even when it fails.
function g_exports.quote_refresh(code, opts)
    opts = opts or {}
    local t, terr = quote_resolve(code)
    if not t then return nil, 'bad_request', terr end

    -- A waiter must observe the owner's failure too, even with an old cache.
    local job = inflight[t.key]
    if job then
        if not sched_wait_until(function() return job.done end, 120000) then
            return nil, 'upstream', '等待并发行情刷新超时'
        end
        if job.doc and opts.target then
            local last = job.doc.rows[#job.doc.rows]
            if last.date ~= opts.target or (opts.expected_close and math.abs(last.close - opts.expected_close) >= 0.005) then
                return nil, 'upstream', '并发刷新结果与快照不一致'
            end
        end
        return job.doc, job.ecode, job.emsg
    end
    job = {}
    inflight[t.key] = job
    local ok, doc, ecode, emsg = pcall(function()
        local old, lerr = store_load(t.key)
        if lerr then cfg_log_warn('%s: cached prices unreadable, refetching all: %s', t.key, lerr) end
        local source = opts.source or (t.kind == 'index' and 'em' or cfg_get('PRICE_SOURCE', 'em'))

        -- What a source may extend: the cached rows if it filled them.
        local function held(src)
            if opts.full or not old or (old.source or 'em') ~= src
                or type(old.rows) ~= 'table' then return {} end
            return old.rows
        end
        local function fetch(src, rows)
            local last = rows[#rows] and rows[#rows].date
            if src == 'tdx' then
                -- TDX serves N bars back from the newest, so an extension asks
                -- for the gap plus a little: there is no "since this date" form.
                local want = opts.max_days or cfg_int('QUOTE_MAX_DAYS', 1200)
                if opts.archive and t.kind == 'stock' then
                    return source_tdx_fetch_kline(t.sec, want, { archive = opts.archive })
                end
                if last then
                    local gap = util_date_diff_days(last, util_today()) or 0
                    want = math.min(want, math.max(20, math.floor(gap * 0.75) + OVERLAP_DAYS))
                end
                return source_tdx_fetch_kline(t.sec, want, { index = t.kind == 'index' })
            end
            local from = last and util_date_add_days(last, -OVERLAP_DAYS) or nil
            if opts.deadline then return batch_em(t.sec, from, opts.deadline) end
            return source_em_fetch_kline(t.sec, from)
        end

        local function attempt(src)
            -- A file batch rebuilds the whole adjusted window from raw prices.
            local rows = src == 'tdx' and opts.archive and {} or held(src)
            local res, err = fetch(src, rows)
            if not res then return nil, tostring(err) end
            if #res.rows == 0 then return nil, '没有行情数据', true end
            local merged, drifted = quote_merge(rows, res.rows)
            if drifted then
                -- A changed adjustment invalidates every cached close.
                local all, why = fetch(src, {})
                if not all or #all.rows == 0 then
                    return nil, '重新抓取全部行情失败：' .. tostring(why or '没有数据')
                end
                merged = all.rows
                res.name = all.name or res.name
            end
            if opts.target and merged[#merged].date ~= opts.target then
                return nil, '行情未更新至 ' .. opts.target .. '，最新 ' .. merged[#merged].date
            end
            if opts.expected_close and math.abs(merged[#merged].close - opts.expected_close) >= 0.005 then
                return nil, '收盘价与估值快照不一致'
            end
            return { rows = merged, name = res.name, drifted = drifted }
        end

        local res, err, empty = attempt(source)
        local other = opts.fallback ~= false and FALLBACK[source]
        if not res and other then
            cfg_log_warn('%s: %s failed (%s), trying %s', t.key, source, err, other)
            local second, why, also_empty = attempt(other)
            if second then
                source, res = other, second
            else
                empty = empty and also_empty
                err = string.format('%s %s；%s %s', LABEL[source], err, LABEL[other], why)
            end
        end
        if not res and (other or opts.after_tdx) then
            local closing, feed, why = closing_snapshot(code, old, opts)
            if closing then
                res, source = closing, feed
            elseif why and why ~= '' then
                err, empty = err .. '；' .. why, false
            end
        end
        if not res then
            if empty then return nil, 'not_found', tostring(code) .. ' 没有行情数据' end
            return nil, 'upstream', '行情获取失败：' .. err
        end
        local merged, drifted = res.rows, res.drifted

        local last = merged[#merged]
        if opts.target and (last.date ~= opts.target or (old and old.last_date and old.last_date > last.date)) then
            return nil, 'upstream', '行情日期不匹配，保留缓存'
        end
        if opts.expected_close and math.abs(last.close - opts.expected_close) >= 0.005 then
            return nil, 'upstream', '收盘价与估值快照不一致'
        end

        -- Keep the newest QUOTE_MAX_DAYS. Four years covers a 250-day average,
        -- a chip distribution and a backtest over several cycles; the whole
        -- history would be six times that for a stock listed in the nineties.
        local max_days = opts.max_days or cfg_int('QUOTE_MAX_DAYS', 1200)
        if max_days > 0 and #merged > max_days then
            local cut = {}
            for i = #merged - max_days + 1, #merged do cut[#cut + 1] = merged[i] end
            merged = cut
        end

        local doc2 = {
            version = 1,
            code = t.sec.code, kind = t.kind,
            name = res.name or (old and old.name),
            adjust = 'qfq', source = source,
            fetched_at = util_now_iso(),
            first_date = merged[1] and merged[1].date,
            last_date = merged[#merged] and merged[#merged].date,
            rows = util_json_array(merged),
        }
        local sok, swerr = store_save(t.key, doc2)
        if not sok then return nil, 'internal', '保存行情失败：' .. tostring(swerr) end
        cfg_log_info('%s %s prices from %s: %d days to %s%s', t.key, tostring(doc2.name),
            source, #merged, tostring(doc2.last_date), drifted and ' (refetched)' or '')
        return doc2
    end)
    inflight[t.key] = nil
    if not ok then
        cfg_log_error('%s price refresh raised: %s', tostring(code), tostring(doc))
        doc, ecode, emsg = nil, 'internal', '刷新行情时出错'
    end
    job.doc, job.ecode, job.emsg, job.done = doc, ecode, emsg, true
    return doc, ecode, emsg
end

-- COROUTINE-ONLY. The series every other module reads: cached when it is
-- recent enough, fetched or extended when it is not. A fetch that fails while
-- something usable is cached returns the cached copy and logs — a stale close
-- is worth more than no technical section at all — and says so as the second
-- and third values ('stale', why), for a caller that must tell its reader.
--
-- opts = { force = true, max_age_min = n, offline = true }
function g_exports.quote_series(code, opts)
    opts = opts or {}
    local doc, lerr = quote_load(code)
    if lerr then cfg_log_warn('%s', lerr) end
    if opts.offline then return doc end
    if not opts.force and not quote_is_stale(doc, opts.max_age_min) then return doc end
    local fresh, ecode, emsg = quote_refresh(code, opts)
    if fresh then return fresh end
    if doc then
        cfg_log_warn('%s: using the cached prices (%s): %s', tostring(code),
            tostring(doc.last_date), tostring(emsg))
        return doc, 'stale', emsg
    end
    return nil, ecode, emsg
end

-- COROUTINE-ONLY. Fill the cache for many stocks at once.
--
-- The point of the TDX source: several connections, each pulling the next
-- code off one list, so a hundred stocks take the time of a hundred divided
-- by the pool rather than a hundred round trips in a row. Codes that are
-- already cached and fresh cost nothing at all.
--
-- opts = { source, workers, force, max_days, on_progress }
-- max_days is passed through: bars kept per stock, for when the universe is
-- the whole market and five years of every one of them is not worth the disk.
-- Returns { total, fetched, recovered, cached, failed = { {code, error} } }.
function g_exports.quote_prefetch(codes, opts)
    opts = opts or {}
    local source = opts.source or cfg_get('PRICE_SOURCE', 'em')
    -- Eastmoney is fetched one at a time whatever the caller asks: parallel
    -- HTTPS is exactly what makes it start refusing.
    -- One worker per connection. The ceiling is the connection pool's own:
    -- more workers than sockets would just queue inside tdx_acquire.
    local workers = source == 'tdx' and math.max(1, math.min(opts.workers
        or cfg_int('TDX_CONNECTIONS', 32), 64)) or 1

    local queue, next_index = {}, 1
    for _, c in ipairs(codes or {}) do queue[#queue + 1] = c end
    local out = { total = #queue, fetched = 0, cached = 0, recovered = 0, failed = util_json_array({}) }
    if #queue == 0 then return out end

    -- A paced market-wide retry can take hours. Bound a stalled source,
    -- not the total duration of a batch that keeps making progress.
    local timeout = cfg_int('PREFETCH_TIMEOUT_MS', 600000)
    local archive, target = nil, opts.target
    local function fresh(doc, expected)
        local last = doc and doc.rows and doc.rows[#doc.rows]
        local mismatch = expected and (not last or not last.close or math.abs(last.close - expected) >= 0.005)
        return last and not mismatch and not opts.force and not quote_is_stale(doc)
            and (not target or (doc.last_date == target and last.date == target)), mismatch
    end
    local threshold = cfg_int('TDX_FILE_MIN_CODES', 500)
    if source == 'tdx' and threshold > 0 and #queue >= threshold then
        target = target or calendar_archive_day(opts.now)
        -- On restart a handful of suspended stocks should not trigger a
        -- full archive download. Stop probing as soon as a bulk fetch wins.
        if opts.target and not opts.force then
            local missing = {}
            for i, code in ipairs(queue) do
                if i % 200 == 0 then sched_sleep(1) end
                if fresh(quote_load(code), opts.closes and opts.closes[code]) then
                    out.cached = out.cached + 1
                else
                    missing[#missing + 1] = code
                    if #missing >= threshold then
                        for j = i + 1, #queue do missing[#missing + 1] = queue[j] end
                        break
                    end
                end
            end
            queue = missing
        end
        if target and #queue >= threshold then
            local why
            archive, why = tdx_file_prepare(queue, target)
            if not archive then cfg_log_warn('TDX archive unavailable: %s', why) end
        end
    end
    local deadline = util_now_ms() + timeout
    -- Queue TDX misses separately so a slow HTTPS retry cannot occupy
    -- every TDX worker and prevent the remaining stocks from being tried.
    local retry = {}
    local function complete(code, got, err)
        if got then
            deadline = util_now_ms() + timeout
            out.fetched = out.fetched + 1
            if got.source ~= source then out.recovered = out.recovered + 1 end
        elseif err then
            cfg_log_warn('prefetch: %s skipped: %s', code, tostring(err))
            out.failed[#out.failed + 1] = { code = code, error = tostring(err) }
        else
            out.cached = out.cached + 1
        end
        if opts.on_progress and (out.fetched + out.cached + #out.failed) % 25 == 0 then
            opts.on_progress(out)
        end
    end
    local running = 0
    local function work()
        while true do
            local i = next_index
            if i > #queue then break end
            next_index = i + 1
            if i % 200 == 0 then sched_sleep(1) end
            local code = queue[i]
            local doc = quote_load(code)
            -- Fresh is fresh, whichever source filled it: bars are bars to a
            -- scan. Replacing a watched stock's Eastmoney series with TDX's
            -- would cost it the turnover (so the chips) and cost the next
            -- check a whole refetch from the source that blocks addresses.
            local expected = opts.closes and opts.closes[code]
            local cached, mismatch = fresh(doc, expected)
            if cached then
                complete(code)
            elseif util_now_ms() >= deadline then
                if source == 'tdx' then
                    retry[#retry + 1] = { code = code, error = '预取超时' }
                else
                    complete(code, nil, '预取超时')
                end
            else
                local got, kind, err = quote_refresh(code, {
                    source = source, expected_close = expected, full = opts.force or (mismatch and doc and doc.last_date == target), max_days = opts.max_days,
                    deadline = deadline, fallback = source ~= 'tdx', archive = archive, target = target, now = opts.now,
                })
                if source == 'tdx' and not got and (kind == 'upstream' or kind == 'not_found') then
                    retry[#retry + 1] = { code = code, error = err }
                else
                    complete(code, got, err)
                end
            end
        end
    end

    local worker_error
    local function worker()
        local ok, err = pcall(work)
        if not ok then worker_error = tostring(err) end
        running = running - 1
    end

    for _ = 1, workers do
        running = running + 1
        sched_spawn('quote prefetch', worker)
    end
    -- Let the last bounded network calls finish. Returning early here would
    -- leave the failure list changing while the scanner reads stale bars.
    sched_wait_until(function() return running <= 0 end)
    if worker_error then error(worker_error) end
    deadline = util_now_ms() + timeout
    if #retry > 0 then
        cfg_log_warn('prefetch: %d TDX misses, retrying on Eastmoney', #retry)
    end
    for i, item in ipairs(retry) do
        if i % 200 == 0 then sched_sleep(1) end
        local got, _, err
        if util_now_ms() >= deadline then
            err = '预取超时'
        else
            got, _, err = quote_refresh(item.code, {
                source = 'em', expected_close = opts.closes and opts.closes[item.code], full = opts.force, max_days = opts.max_days,
                deadline = deadline, fallback = false, after_tdx = true, target = target, now = opts.now,
            })
        end
        complete(item.code, got, not got and
            string.format('通达信 %s；东方财富 %s', item.error, err) or nil)
    end
    out.coverage_pct = 100 * (out.cached + out.fetched) / out.total
    cfg_log_info('prefetch: %d cached, %d fetched, %d failed (%s, %d worker(s), %d recovered)',
        out.cached, out.fetched, #out.failed, source, workers, out.recovered)
    return out
end

-- What is cached, without the rows: for a status line and for deciding
-- whether a refresh is worth asking for.
function g_exports.quote_status(code)
    local doc = quote_load(code)
    if not doc then return nil end
    return { code = doc.code, kind = doc.kind, name = doc.name, adjust = doc.adjust,
             source = doc.source or 'em',
             fetched_at = doc.fetched_at, first_date = doc.first_date,
             last_date = doc.last_date, days = #(doc.rows or {}),
             stale = quote_is_stale(doc) }
end

-- The document as a client sees it: the newest `days` rows, or none when days
-- is 0, which is all a status panel needs.
function g_exports.quote_view(doc, days)
    local rows = doc.rows or {}
    local out = {}
    if days and days > 0 then
        for i = math.max(1, #rows - days + 1), #rows do out[#out + 1] = rows[i] end
    end
    return { code = doc.code, kind = doc.kind, name = doc.name, adjust = doc.adjust,
             source = doc.source or 'em',
             fetched_at = doc.fetched_at, first_date = doc.first_date,
             last_date = doc.last_date, days = #rows, rows = util_json_array(out) }
end
