-- Classic ZIP only. Never extract paths from the network. The full archive
-- is hundreds of MB, so keep the directory and read one member per worker.
local function read_at(path, offset, size)
    local f = assert(io.open(path, 'rb'))
    local pos = f:seek('set', offset)
    local data = pos and f:read(size)
    f:close()
    assert(data and #data == size, 'short ZIP read')
    return data
end

local function length(path)
    local f = io.open(path, 'rb')
    if not f then return 0 end
    local n = f:seek('end')
    f:close()
    return n
end

local function directory(path)
    local size = length(path)
    local tail = read_at(path, size - 22, 22)
    local magic, disk, start, count, total, bytes, offset, comment =
        string.unpack('<I4I2I2I2I2I4I4I2', tail)
    assert(magic == 0x06054b50 and disk == 0 and start == 0 and count == total
        and comment == 0 and bytes <= 16777216 and offset + bytes == size - 22, 'invalid ZIP directory')
    local data = read_at(path, offset, bytes)
    local files, pos = {}, 1
    for _ = 1, count do
        local sig, flags, method, crc, packed, raw, n, extra, note, at =
            string.unpack('<I4xxxxI2I2xxxxI4I4I4I2I2I2xxxxxxxxI4', data, pos)
        assert(sig == 0x02014b50 and flags & 1 == 0 and at + packed <= offset, 'invalid ZIP entry')
        local name = data:sub(pos + 46, pos + 45 + n):lower():gsub('\\', '/')
        assert(not files[name], 'duplicate ZIP entry')
        files[name] = { at = at, packed = packed, raw = raw, method = method, crc = crc }
        pos = pos + 46 + n + extra + note
    end
    assert(pos == bytes + 1, 'invalid ZIP size')
    return function(name)
        local e = assert(files[name], 'missing ' .. name)
        assert(e.raw > 0 and e.raw <= 33554432 and e.packed <= 33554432, 'oversized ZIP entry')
        local h = read_at(path, e.at, 30)
        local n, extra = string.unpack('<I2I2', h, 27)
        assert(h:sub(1,4) == 'PK\3\4' and (e.method == 8 or e.method == 0), 'unsupported ZIP')
        local body = read_at(path, e.at + 30 + n + extra, e.packed)
        if e.method == 8 then body = assert(xcompress.inflate(body, e.raw)) end
        assert(#body == e.raw and xcompress.crc32(body) == e.crc, 'ZIP checksum: ' .. name)
        return body
    end
end

local function bar(date, o, h, l, c, shares, amount)
    assert(util_num(o) and util_num(h) and util_num(l) and util_num(c) and util_num(amount)
        and l > 0 and l <= math.min(o,c) and h >= math.max(o,c)
        and shares >= 0 and amount >= 0, 'invalid OHLCV')
    return { date = date, open = o, high = h, low = l, close = c,
             volume = shares / 100, amount = amount }
end

-- Millions of records in a scan share the same few thousand dates.
local dates = {}
function g_exports.tdx_file_days(data, limit)
    assert(#data > 0 and #data % 32 == 0, 'invalid .day length')
    local rows = {}
    for p = math.max(1, #data - limit * 32 + 1), #data, 32 do
        local d,o,h,l,c,amount,v,res = string.unpack('<I4I4I4I4I4fI4I4', data, p)
        local date = dates[d]
        if not date then
            date = tdx_date(d)
            assert(date and util_date_valid(date), 'invalid .day date')
            dates[d] = date
        end
        assert(#rows == 0 or date > rows[#rows].date, 'unordered .day records')
        if res & 0xffffff00 == 0xc3640000 then v = v * 100 + (res & 255) end
        rows[#rows+1] = bar(date, o/100, h/100, l/100, c/100, v, amount)
    end
    return rows
end

local market = { [0]='sz', [1]='sh', [2]='bj' }
function g_exports.tdx_file_increment(cod, md, exchange, date, wanted)
    assert(#cod % 150 == 0 and #md % 512 == 0, 'invalid COD/MD1 length')
    local found = {}
    for p = 1, #cod, 150 do
        local code = cod:sub(p,p+5)
        if wanted[code] and market[tdx_market_of(code)] == exchange then
            local at = string.unpack('<I2', cod, p+32) * 512
            assert(at + 512 <= #md, 'invalid MD1 offset')
            local o,h,l,c = string.unpack('<dddd', md, at+13)
            local v,amount = string.unpack('<I8xxxxxxxxd', md, at+57)
            if o > 0 and c > 0 and (v > 0 or amount > 0) then
                found[code] = bar(date,o,h,l,c,v,amount)
            end
        end
    end
    return found
end

local function daily(path, day, wanted)
    local read = directory(path)
    local result = {}
    for _, ex in ipairs({'sh','sz','bj'}) do
        local prefix = ex .. day:gsub('-', ''):sub(3)
        local rows = tdx_file_increment(read(prefix..'.cod'), read(prefix..'.md1'), ex, day, wanted)
        for code,r in pairs(rows) do result[code] = r end
        sched_sleep(1)
    end
    return result
end

-- Pin every range to one publication. A new daily build can replace the
-- download while the host is offline, even when its size is unchanged.
local function bootstrap(path)
    local part, meta = path..'.part', path..'.validator'
    local at, tag = length(part), util_file_read(meta)
    if not tag then at = 0 end
    local total, restarts = nil, 0
    repeat
        local headers = { Range = ('bytes=%d-%d'):format(at, at+4194303), ['Accept-Encoding']='identity' }
        local r = assert(net_request('GET','https://data.tdx.com.cn/vipdoc/hsjday.zip',
            {headers=headers, timeout_ms=150000}))
        local h = r.headers or {}
        local id = h.etag or h['last-modified']
        if at > 0 and (r.status == 416 or (id and id ~= tag)) then
            restarts = restarts + 1
            assert(restarts <= 2, 'TDX archive changed repeatedly')
            at, total = 0, nil
        else
            local first,last,n = (h['content-range'] or ''):match('^bytes (%d+)%-(%d+)/(%d+)$')
            assert(r.status == 206 and tonumber(first) == at and tonumber(last) == at+#r.body-1
                and id and n and tonumber(n) <= 2147483648 and #r.body > 0
                and tonumber(last) < tonumber(n) and (not total or total == tonumber(n)), 'invalid TDX range')
            if at == 0 then
                assert(util_file_write_atomic(part, ''))
                assert(util_file_write_atomic(meta, id))
                tag = id
            end
            local f = assert(io.open(part,'ab'))
            local ok = f:write(r.body)
            assert(f:close() and ok, 'cannot write TDX archive')
            at, total = at+#r.body, tonumber(n)
        end
    until total and at == total
    local ok, why = pcall(directory,part)
    if not ok then util_file_remove(meta); error(why) end
    assert(os.rename(part,path))
    util_file_remove(meta)
end

local function prepare(codes, target)
    local dir = util_path_join(store_dir(),'tdx')
    assert(util_dir_make(dir))
    local path = util_path_join(dir,'hsjday.zip')
    if not util_file_exists(path) then bootstrap(path) end
    local read = directory(path)
    local idx = read('sh/lday/sh000001.day')
    assert(#idx >= 32 and #idx % 32 == 0, 'invalid index .day')
    local base = assert(tdx_date(string.unpack('<I4',idx,#idx-31)))
    assert(util_date_valid(base), 'invalid TDX base date')
    assert(base <= target, 'TDX archive newer than requested day')
    local wanted, extra = {}, {}
    for _,code in ipairs(codes) do wanted[code] = true end
    local calendar = calendar_trading_days()
    local day = calendar_next_weekday(base)
    while day <= target do
        if not calendar or day < calendar.from or day > calendar.to or calendar.set[day] then
            local key = day:gsub('-', '')
            local file = util_path_join(dir,key..'.zip')
            if not util_file_exists(file) then
                local r = assert(net_get('https://www.tdx.com.cn/products/data/data/g4day/'..key..'.zip',
                    {timeout_ms=120000}))
                assert(util_file_write_atomic(file,r.body))
            end
            local ok, found = pcall(daily,file,day,wanted)
            if not ok then util_file_remove(file); error(found) end
            for code,row in pairs(found) do
                local list = extra[code] or {}
                list[#list+1] = row
                extra[code] = list
            end
        end
        day = calendar_next_weekday(day)
    end
    return function(code, limit)
        local ex = market[tdx_market_of(code)]
        local tail = extra[code] or {}
        local rows = {}
        if limit <= 0 or limit > #tail then
            local data = read(ex..'/lday/'..ex..code..'.day')
            rows = tdx_file_days(data, limit > 0 and limit-#tail or #data//32)
            assert(rows[#rows].date <= base, 'inconsistent .day date')
        end
        for i = limit > 0 and math.max(1,#tail-limit+1) or 1, #tail do rows[#rows+1] = tail[i] end
        if not rows[#rows] or rows[#rows].date ~= target then
            error('通达信文件缺少 ' .. target .. ' 日线', 0)
        end
        return rows
    end
end

local busy
function g_exports.tdx_file_prepare(codes, target)
    if busy then return nil, 'TDX download in progress' end
    busy = true
    local ok, result = pcall(prepare,codes,target)
    busy = false
    if ok then return result end
    return nil,tostring(result)
end
