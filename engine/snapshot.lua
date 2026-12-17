-- Both feeds are dated snapshots. Never manufacture minute bars from a
-- cumulative volume or use the request time as the exchange timestamp.
local utils = require('xutils')
local feeds = {
    sina = { url='https://hq.sinajs.cn/list=', prefix='hq_str_', sep=',',
             headers={ Referer='http://finance.sina.com.cn/' } },
    tencent = { url='https://qt.gtimg.cn/q=', prefix='v_', sep='~' },
}

local function parse_fields(source, sec, f, index)
    local name, stamp, o, prev, price, hi, lo, volume, amount
    if source == 'sina' then
        name, stamp = f[1], (f[31] or '') .. 'T' .. (f[32] or '')
        o, prev, price = tonumber(f[2]), tonumber(f[3]), tonumber(f[4])
        hi, lo, volume, amount = tonumber(f[5]), tonumber(f[6]), tonumber(f[9]), tonumber(f[10])
    else
        if f[3] ~= sec.code then return nil, '证券代码不匹配' end
        name = f[2]
        local t = f[31] or ''
        if not t:match('^%d+$') or #t ~= 14 then return nil, '报价时间无效' end
        stamp = t:sub(1,4)..'-'..t:sub(5,6)..'-'..t:sub(7,8)..'T'..t:sub(9,10)..':'..t:sub(11,12)..':'..t:sub(13)
        price, prev, o = tonumber(f[4]), tonumber(f[5]), tonumber(f[6])
        hi, lo, volume = tonumber(f[34]), tonumber(f[35]), tonumber(f[7])
        amount = tonumber((f[36] or ''):match('^[^/]+/[^/]+/([%d.]+)$') or '')
    end
    local day, hh, mm, ss = stamp:match('^(%d%d%d%d%-%d%d%-%d%d)T(%d%d):(%d%d):(%d%d)$')
    if not day or not util_date_valid(day) or tonumber(hh)>23 or tonumber(mm)>59 or tonumber(ss)>59 then
        return nil, '报价时间无效'
    end
    for _,v in pairs({o or 0,prev or 0,price or 0,hi or 0,lo or 0,volume or 0,amount or 0}) do
        if not util_num(v) or v <= 0 then return nil, '缺少有效成交数据' end
    end
    if hi < math.max(o,price) or lo > math.min(o,price) then return nil, '报价超出当日区间' end
    -- Sina reports shares. Tencent can report either shares (e.g. STAR)
    -- or rounded lots. Accept only a unit consistent with the traded range.
    local avg = amount / volume
    -- Index points are unrelated to the average share price of constituents.
    if source == 'tencent' and (index or avg > hi + 0.02) then
        volume, avg = volume * 100, avg / 100
    end
    if not index and (avg < lo - 0.02 or avg > hi + 0.02) then return nil, '成交均价超出当日区间' end
    return { source=source, code=sec.code, name=name, date=day, updated_at=stamp..'+08:00',
        price=price, pre_close=prev, open=o, high=hi, low=lo, volume=volume/100,
        amount=amount, avg_price=avg,
        turnover=source == 'tencent' and tonumber(f[39]) or nil,
        pe_ttm=source == 'tencent' and tonumber(f[40]) or nil, change_pct=(price/prev-1)*100 }
end

function g_exports.snapshot_parse(source, code, body)
    local t = quote_resolve(code)
    local feed, sec = feeds[source], t and t.sec
    if not feed or not sec or type(body) ~= 'string' then return nil, '无效行情请求' end
    local key = feed.prefix .. sec.market:lower() .. sec.code
    local data = body:match('%f[%w_]'..key..'="([^"]*)"')
    if not data or data == '' then return nil, '没有该股票的快照' end
    local fields = {}
    for value in (data..feed.sep):gmatch('([^'..feed.sep..']*)'..feed.sep) do
        fields[#fields+1] = value
    end
    return parse_fields(source, sec, fields, t.kind == 'index')
end

function g_exports.snapshot_fetch(code, source)
    local t = quote_resolve(code)
    local feed, sec = feeds[source], t and t.sec
    if not feed or not sec then return nil, '无效行情请求' end
    local r, err = net_get(feed.url..sec.market:lower()..sec.code,
        {headers=feed.headers, timeout_ms=5000, retries=0})
    if not r then return nil, err end
    -- Older embedded runtimes have no GBK converter. Only the name
    -- needs decoding, and raw GBK must never reach a JSON response.
    local q, why = snapshot_parse(source, code, r.body)
    if not q then return nil, why end
    if q.name:find('[\128-\255]') then
        local ok, name = pcall(utils.to_utf8, q.name, 'gbk')
        q.name = ok and name or nil
    end
    return q
end

-- TDX bars have no turnover. Only request the missing fields for stocks
-- that passed the price screen, and never substitute an intraday quote.
function g_exports.snapshot_rotation(codes, day)
    local out = {}
    for i = 1, #codes, 60 do
        local keys = {}
        local last = math.min(i + 59, #codes)
        for j = i, last do
            local sec = source_em_security(codes[j])
            if sec then keys[#keys+1] = sec.market:lower() .. sec.code end
        end
        if #keys > 0 then
            local ok, r = pcall(net_get, feeds.tencent.url .. table.concat(keys, ','),
                {timeout_ms=5000, retries=0})
            if not ok or not r then break end
            for j = i, last do
                local q = snapshot_parse('tencent', codes[j], r.body)
                if q and q.date == day and q.updated_at:sub(12,16) >= '15:00' then
                    out[codes[j]] = { turnover=q.turnover, pe_ttm=q.pe_ttm }
                end
            end
        end
    end
    return out
end
