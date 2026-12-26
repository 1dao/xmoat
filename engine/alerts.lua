-- engine/alerts.lua — the alert log, pushing it, and the check that fills it.
--
-- Exports: alerts_load, alerts_record, alerts_list, alerts_pending,
--          alerts_flush, alerts_flush_later, alerts_fetch_problem, alerts_run, alerts_running
--
-- Events are recorded wherever a refresh happens — a scheduled run, the
-- "refresh" button, the CLI — because the comparison that finds them is
-- between the stored copy and the new one. A refresh that recorded nothing
-- would consume the difference, and the next scheduled run would find none.
-- Recording and pushing are therefore separate: every event lands here with
-- pushed = false, and a flush sends whatever is pending.
--
-- An event's `pushed` is one of:
--   false      waiting
--   true       delivered to at least one channel
--   'skipped'  no channel was configured when it was flushed — so configuring
--              one later does not replay months of old alerts at once
--   'failed'   every channel refused it MAX_ATTEMPTS times
--
-- Stored as data/alerts.json, newest first, capped at MAX_ITEMS.

local MAX_ITEMS = 500
local MAX_ATTEMPTS = 3
local REGIME_WORD = { bull = '多头', bear = '空头', range = '震荡', unknown = '指数数据不足' }

local doc = nil           -- { version = 1, seq = n, items = { event, ... } }
local flushing = false
local running = false

local function save()
    util_json_array(doc.items)
    local ok, err = store_save('alerts', doc)
    if not ok then cfg_log_error('alerts: save failed: %s', tostring(err)) end
    return ok, err
end

-- Returns true, or nil plus a message. An unreadable file is an error rather
-- than an empty log, for the same reason as the watchlist.
function g_exports.alerts_load()
    local loaded, err = store_load('alerts')
    if err then return nil, err end
    if loaded == nil then
        doc = { version = 1, seq = 0, items = {} }
        return true
    end
    if type(loaded) ~= 'table' or type(loaded.items) ~= 'table' then
        return nil, 'alerts.json has no items list'
    end
    doc = loaded
    doc.seq = tonumber(doc.seq) or #doc.items
    return true
end

-- Add events not already present (by id). Returns how many were added.
function g_exports.alerts_record(events)
    if not events or #events == 0 then return 0 end
    local known = {}
    for _, e in ipairs(doc.items) do known[e.id] = true end
    local now = util_now_iso()
    local added = {}
    for _, e in ipairs(events) do
        if not known[e.id] then
            known[e.id] = true
            doc.seq = doc.seq + 1
            e.seq, e.created_at, e.pushed = doc.seq, now, false
            added[#added + 1] = e
        end
    end
    if #added == 0 then return 0 end
    -- Newest first by seq, within a batch too: the last one added leads.
    for i = 1, #added do table.insert(doc.items, 1, added[i]) end
    while #doc.items > MAX_ITEMS do table.remove(doc.items) end
    save()
    for _, e in ipairs(added) do
        cfg_log_info('alert %s %s: %s', tostring(e.code), e.kind, e.title)
    end
    return #added
end

-- opts: { code?, limit? (default 50), after_seq? }. Newest first.
function g_exports.alerts_list(opts)
    opts = opts or {}
    local out, limit = {}, opts.limit or 50
    for _, e in ipairs(doc.items) do
        if (not opts.code or e.code == opts.code) and (not opts.after_seq or e.seq > opts.after_seq) then
            out[#out + 1] = e
            if #out >= limit then break end
        end
    end
    return out
end

-- Waiting events, OLDEST first: the order a digest reads in.
function g_exports.alerts_pending()
    local out = {}
    for i = #doc.items, 1, -1 do
        if doc.items[i].pushed == false then out[#out + 1] = doc.items[i] end
    end
    return out
end

-- COROUTINE-ONLY. Send everything pending as one digest. Returns
--   { sent = n, channels = { {kind, name, ok, error}, ... }, skipped = bool }
-- A flush already in progress makes this a no-op that says so; the running one
-- will not see events recorded after it started, and the next flush will.
--
-- opts = { review, review_alone, problems }: the daily check hands in the
-- market review so it rides along at the end of the digest rather than
-- arriving as a second message. `review_alone` sends it even when nothing is
-- pending, which is the difference between "tell me when something happened"
-- and "tell me every trading day" — PUSH_REVIEW picks between them.
--
-- `problems` is what the check could not fetch. It is sent even when nothing
-- is pending: "no alerts" from a check that could not see is not the same
-- news as "no alerts", and on a quiet day nothing else would say so.
--
-- The built-in rule's new finds (engine/signals.lua) go out the same way as
-- events: whatever is waiting, once, in whichever digest leaves next.
function g_exports.alerts_flush(opts)
    opts = opts or {}
    if flushing then return { sent = 0, busy = true, channels = util_json_array({}) } end
    local brief = opts.review and report_review_brief(opts.review) or nil
    local trouble = report_problems_brief(opts.problems)
    local fresh = signals_pending()
    local found = report_signals_brief(fresh, { max = cfg_int('SIGNALS_PUSH_MAX', 10) })
    local pending = alerts_pending()
    local priority = {}
    for _, e in ipairs(pending) do if e.kind == 'policy' then priority[#priority+1] = e end end
    if #priority > 0 then
        for _, e in ipairs(pending) do if e.kind ~= 'policy' then priority[#priority+1] = e end end
        pending = priority
    end
    if #pending == 0 and not trouble and not found and not (brief and opts.review_alone) then
        return { sent = 0, channels = util_json_array({}) }
    end

    if #notify_channels() == 0 then
        for _, e in ipairs(pending) do e.pushed = 'skipped' end
        if #pending > 0 then save() end
        signals_mark(fresh, 'skipped')
        return { sent = 0, skipped = true, channels = util_json_array({}) }
    end

    flushing = true
    local ok, result = pcall(function()
        -- The problems before the review: when a message is cut to fit, the
        -- review is the part to lose. And the review goes along whenever it
        -- was asked for at all, since the message is going out anyway.
        local tail = {}
        if trouble then tail[#tail + 1] = trouble end
        if found then tail[#tail + 1] = found end
        -- What the market switch held back rides along when a message goes out
        -- anyway, and never sends one of its own: through a long bear market
        -- that would be the same line every day.
        local held = opts.signals_held
        if held and (held.count or 0) > 0 then
            tail[#tail + 1] = string.format('内置规则另有 %d 只新突破，沪深300 不在多头（%s），按设置没有推送；见网页。',
                held.count, REGIME_WORD[held.state] or tostring(held.state))
        end
        if brief then tail[#tail + 1] = brief end
        local msg
        if #pending > 0 then
            msg = {
                title = string.format('xmoat 提醒（%d 条）', #pending),
                markdown = report_events_markdown(pending, { max = #pending }),
                text = report_events_text(pending, { max = #pending }),
                events = pending,
            }
            for _, part in ipairs(tail) do
                msg.markdown = msg.markdown .. '\n\n' .. part
                msg.text = msg.text .. '\n\n' .. part
            end
        else
            -- Nothing changed about the watchlist, but the rule found
            -- something, or something could not be fetched, or the review was
            -- asked for every trading day.
            local body = table.concat(tail, '\n\n')
            msg = { title = found and string.format('xmoat 新信号 %d 只', #fresh)
                        or trouble and 'xmoat 检查：数据源异常'
                        or 'xmoat 收盘复盘 ' .. tostring(opts.review.as_of or util_today()),
                    markdown = body, text = body, events = {} }
        end
        local results = notify_send(msg)
        local delivered = false
        for _, r in ipairs(results) do delivered = delivered or r.ok end
        local now = util_now_iso()
        for _, e in ipairs(pending) do
            if delivered then
                e.pushed, e.pushed_at = true, now
            else
                e.push_attempts = (e.push_attempts or 0) + 1
                if e.push_attempts >= MAX_ATTEMPTS then e.pushed = 'failed' end
            end
        end
        if #pending > 0 then save() end
        signals_mark(fresh, delivered)
        return { sent = delivered and #pending or 0, review = brief ~= nil or nil,
                 problems = trouble ~= nil or nil,
                 signals = (delivered and #fresh > 0) and #fresh or nil,
                 channels = util_json_array(results) }
    end)
    flushing = false
    if not ok then
        cfg_log_error('alerts flush raised: %s', tostring(result))
        return { sent = 0, error = '推送时出错', channels = util_json_array({}) }
    end
    return result
end

-- One summary per market fetch, even if no rule fired. Keep the full list
-- in fetch.failed for the caller, never in a size-limited push.
function g_exports.alerts_fetch_problem(fetch)
    if not fetch then return end
    local failed, recovered = fetch.failed or {}, fetch.recovered or 0
    if #failed == 0 and recovered == 0 then return end
    local msg = string.format('共 %d 只，换源成功 %d 只，失败跳过 %d 只',
        fetch.total, recovered, #failed)
    if failed[1] then
        local used = fetch.total - #failed
        msg = string.format('覆盖 %.2f%%（%d/%d），选股不完整。换源成功 %d 只，失败跳过 %d 只',
            fetch.coverage_pct or 100 * used / math.max(1, fetch.total), used, fetch.total, recovered, #failed)
        local codes = {}
        for i = 1, math.min(5, #failed) do codes[i] = failed[i].code end
        msg = msg .. '。' .. table.concat(codes, '、') .. (#failed > 5 and '等' or '')
            .. (#failed > 1 and '。首只原因：' or ' ') .. failed[1].error
    end
    return { kind = 'scan_prices', error = msg }
end

-- Flush on a coroutine of its own, so a refresh answers its caller without
-- waiting on WeCom. Safe from any coroutine.
function g_exports.alerts_flush_later(problems)
    sched_spawn('alerts flush', alerts_flush, { problems = problems })
end

function g_exports.alerts_running()
    return running
end

-- COROUTINE-ONLY. Refresh every watched stock (recording events as each
-- refresh does), then push what is pending. The scheduled check and the
-- "check now" command are both this. Returns
--   { refreshed = { {code, ok, error?} }, new_events = n, push = <flush result>,
--     problems = { {kind, code?, name?, error} }, signals? = <signals_run result> }
function g_exports.alerts_run()
    if running then return nil, 'conflict', '已有一次检查正在进行' end
    running = true
    local ok, result = pcall(function()
        local seq_before = doc.seq
        local refreshed, problems = {}, {}
        for _, e in ipairs(watch_list()) do
            local rec, ecode, emsg, warn = stock_refresh(e.code)
            refreshed[#refreshed + 1] = rec and { code = e.code, ok = true }
                or { code = e.code, ok = false, error = { code = ecode, message = emsg } }
            if not rec then
                local kept = stock_load(e.code)
                problems[#problems + 1] = { kind = 'refresh', code = e.code,
                                            name = kept and kept.name, error = tostring(emsg) }
            elseif warn and warn.prices then
                problems[#problems + 1] = { kind = 'prices', code = e.code, name = rec.name,
                                            error = warn.prices }
            end
        end
        -- A new annual report is the moment a reading is worth paying for.
        -- Generated before the flush so it goes out in the same digest.
        if cfg_bool('INSIGHT_ON_ANNUAL_REPORT', true) and llm_config() then
            local codes, seen = {}, {}
            for _, e in ipairs(doc.items) do
                if e.seq <= seq_before then break end
                if e.kind == 'report' and tostring(e.period):sub(6) == '12-31' and not seen[e.code] then
                    seen[e.code] = true
                    codes[#codes + 1] = e.code
                end
            end
            for _, code in ipairs(codes) do
                local ins, _, ierr = insight_generate(code)
                if ins then
                    alerts_record({ {
                        id = events_id(code, 'insight|' .. tostring(ins.report_period)),
                        code = code, name = ins.name, kind = 'insight', period = ins.report_period,
                        title = '年报解读（大模型）', detail = insight_summary_line(ins),
                    } })
                else
                    cfg_log_warn('%s: annual report insight failed: %s', code, tostring(ierr))
                end
            end
        end

        -- The watched commodities, judged with the rest so a host whose
        -- intraday watch is switched off still judges them once a day. What
        -- they find goes out in this digest, and what could not be fetched
        -- is a problem like any other.
        local cok, cres = pcall(commodity_run, { source = 'daily' })
        if cok and type(cres) == 'table' then
            for _, p in ipairs(cres.problems or {}) do problems[#problems + 1] = p end
        elseif not cok then
            cfg_log_warn('commodity check in the daily run failed: %s', tostring(cres))
        end

        -- The market review, so the check answers "what happened today" and
        -- not only "what changed about your stocks". Never allowed to break
        -- the push: a failed review is a missing tail, not a missing digest.
        local mode = cfg_get('PUSH_REVIEW', 'digest')
        local review
        if mode == 'digest' or mode == 'always' then
            local rok, r = pcall(review_build, {})
            if rok and type(r) == 'table' then
                review = r
                for _, ix in ipairs(r.market and r.market.indexes or {}) do
                    if ix.error then
                        problems[#problems + 1] = { kind = 'index', code = ix.code, name = ix.name,
                                                    error = ix.error }
                    end
                end
            else
                cfg_log_warn('review for the digest failed: %s', tostring(r))
                problems[#problems + 1] = { kind = 'review', error = tostring(r) }
            end
        end

        -- Every built-in rule over the whole market, after the close like the
        -- rest of the check. What each finds is new once; only the new ones
        -- go into this push. One rule's failure is a missing section for that
        -- rule, not a missing check — the others still run.
        local signals, signals_held = {}, nil
        if signals_daily() then
            local day = calendar_archive_day()
            local batch, warning = signals_sync_batch(day)
            if warning then
                problems[#problems + 1] = { kind = 'market', error = warning }
            end
            local reported
            if not cfg_bool('ROTATION_DAILY', true) then day = nil end
            local finish
            if day then batch.observe, finish = rotation_collect(day, { capture = policy_capture }) end
            for _, rule in ipairs(signals_rule_ids()) do
                local sok, sres, _, serr = pcall(signals_run, rule, 'daily', batch)
                if sok and sres then
                    signals[rule] = sres
                    if sres.fetch ~= reported then
                        reported = sres.fetch
                        local problem = alerts_fetch_problem(reported)
                        if problem then table.insert(problems, 1, problem) end
                    end
                    -- Only breakout has a market-switch hold-back today; the
                    -- tail line in alerts_flush is written for one rule's
                    -- worth, so only the one that can produce it sets this.
                    if rule == 'breakout' then
                        signals_held = { count = sres.held or 0, state = sres.regime }
                    end
                else
                    local why = sok and serr or sres
                    cfg_log_warn('built-in rule (%s) failed: %s', rule, tostring(why))
                    problems[#problems + 1] = { kind = 'signals', rule = rule, error = tostring(why) }
                end
            end
            if finish and reported then
                local ok, event, why = pcall(finish, reported.total, market_rotation_pe, snapshot_rotation)
                if not ok or why then
                    problems[#problems + 1] = { kind = 'rotation', error = tostring(why or event) }
                elseif event then
                    alerts_record({ event })
                end
            end
        end

        if signals_daily() and cfg_bool('ROTATION_DAILY',true) then
            local checked,why=policy_check()
            if not checked then problems[#problems+1]={kind='policy',error=why} end
        end

        -- A background flush started by an earlier refresh may still be
        -- sending; it cannot see what this run recorded, and flushing now
        -- would only report busy and leave those alerts for tomorrow's check.
        sched_wait_until(function() return not flushing end, 120000)
        local push = alerts_flush({ review = review, review_alone = mode == 'always',
                                    problems = problems, signals_held = signals_held })
        return { refreshed = util_json_array(refreshed), new_events = doc.seq - seq_before,
                 problems = util_json_array(problems), signals = signals, push = push }
    end)
    running = false
    if not ok then
        cfg_log_error('alerts run raised: %s', tostring(result))
        return nil, 'internal', '检查时出错'
    end
    local rule_summary = {}
    for _, rule in ipairs(signals_rule_ids()) do
        local r = result.signals[rule]
        if r then rule_summary[#rule_summary + 1] = string.format('%s: %d found, %d new', rule, r.found, r.added) end
    end
    cfg_log_system('check finished: %d stock(s), %d new alert(s), %d pushed, %d data problem(s)%s',
        #result.refreshed, result.new_events, result.push.sent or 0, #result.problems,
        #rule_summary > 0 and (', ' .. table.concat(rule_summary, '; ')) or '')
    return result
end
