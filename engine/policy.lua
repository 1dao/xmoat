-- Public directory dates have day precision. First observation, not a guessed
-- publication hour, determines when an event can enter a morning watchlist.
local feeds = {
    { name='中国政府网', url='https://www.gov.cn/zhengce/zuixin/ZUIXINZHENGCE.json' },
    { name='国家发展改革委', url='https://www.ndrc.gov.cn/xxgk/zcfb/tz/' },
}
-- Literal title matches only. The third column is an indirect link (web only).
local themes = {
    {'人工智能|算力|数据产业|数据基础设施|数据标注','软件开发 IT服务Ⅱ 计算机设备','通信设备 元件 半导体'},
    {'机器人|智能制造|机械工业','自动化设备 通用设备 专用设备','电机Ⅱ'},
    {'电网|电力系统|虚拟电厂|煤电|绿电直连','电网设备 电力','电池 工业金属'},
    {'储能|充电设施','电池 电网设备 其他电源设备Ⅱ','工业金属'},
    {'可再生能源|新能源发电','光伏设备 风电设备 电力','电网设备'},
    {'新能源汽车|汽车以旧换新','乘用车 汽车零部件','电池'},
    {'电子信息制造|集成电路|半导体','半导体 元件 消费电子','电子化学品Ⅱ'},
    {'有色金属','工业金属 能源金属 小金属','金属新材料'},
    {'钢铁','普钢 特钢Ⅱ','冶钢原料'},
    {'煤炭','煤炭开采','电力'},
    {'石油天然气|天然气管道','油气开采Ⅱ 油服工程 燃气Ⅱ'},
    {'中医药|中药','中药Ⅱ','种植业'},
    {'药品|生物医药|医药工业','化学制药 生物制品','医药商业'},
    {'医疗器械','医疗器械','医疗服务'},
    {'养老服务','医疗服务','医疗器械'},
    {'旅游|文旅','旅游及景区 酒店餐饮','航空机场'},
    {'数字消费|电子商务','互联网电商','物流'},
    {'物流网','物流'}, {'铁路','轨交设备Ⅱ 基础建设'}, {'基础教育','教育'},
    {'热泵|家电以旧换新','白色家电 家电零部件Ⅱ'},
    {'节能降碳|零碳园区|海水淡化','环保设备Ⅱ 环境治理'},
}
local function key(title)
    local core = title:match('《(.-)》') or title:match('关于(.+)') or title
    if core=='' then core=title end
    return (core:gsub('%(发改.*',''):gsub('%s+',''):gsub('的通知$',''))
end

function g_exports.policy_parse(index, body)
    local rows = {}
    local function add(date,title,url)
        if type(date)~='string' or #date~=10 or not util_date_valid(date) or type(title)~='string'
            or #title>600 or title:find('[<>%c]') or type(url)~='string' then return end
        if not (url:match('^https://www%.gov%.cn/zhengce/[%w_./%-]+$')
            or url:match('^https://www%.ndrc%.gov%.cn/xxgk/zcfb/tz/[%w_./%-]+$')) then return end
        rows[#rows+1] = {date=date,title=title,url=url,source=feeds[index].name,id=key(title)}
    end
    if index==1 then
        local list = util_json_decode(body)
        if type(list)=='table' then
            for _,v in ipairs(list) do
                if type(v)=='table' then add(v.DOCRELPUBTIME,v.TITLE,v.URL) end
            end
        end
    else
        for path,y,m,d,title in body:gmatch('href="%./(%d+/t(%d%d%d%d)(%d%d)(%d%d)_%d+%.html)"[^>]-title="([^"]+)"') do
            add(y..'-'..m..'-'..d,title,feeds[index].url..path)
        end
    end
    return rows
end

local function targets(title)
    local map = {}
    for _, stop in ipairs({'废止','取消','处罚','征求意见','解读','公示','名单','监管','通报','撤销'}) do
        if title:find(stop,1,true) then return map end
    end
    if not (title:find('发展') or title:find('促进') or title:find('行动') or title:find('建设')
        or title:find('支持') or title:find('规划') or title:find('实施') or title:find('提升')
        or title:find('增长') or title:find('推进') or title:find('补贴')) then return map end
    for _, t in ipairs(themes) do
        for token in t[1]:gmatch('[^|]+') do
            if title:find(token,1,true) then
                for i=2,#t do
                    for name in t[i]:gmatch('%S+') do
                        if i==2 or not map[name] then map[name]={reason=token, indirect=i==3} end
                    end
                end
            end
        end
    end
    return map
end

local function load()
    local doc, err = store_load('policy')
    if err then error(err) end
    return doc or {items=util_json_array({}), queue={}, slots={}}
end

function g_exports.policy_list()
    local doc = load()
    for _,item in ipairs(doc.items) do
        for _,h in ipairs(item.hits) do
            util_json_array(h.gainers)
            util_json_array(h.low_pe)
        end
    end
    return {items=util_json_array(doc.items), last_check=doc.checked, warning=doc.warning,
        enabled=cfg_bool('POLICY_ENABLED',true) and cfg_bool('SCHEDULE_ENABLED',true)
            and cfg_bool('ROTATION_DAILY',true) and signals_daily(),
        filters=rotation_rules().filters}
end

function g_exports.policy_track(items, boards, dates)
    for _, item in ipairs(items) do
        local after = {}
        for _,d in ipairs(dates) do if d>=item.signal_day then after[#after+1]=d end end
        if dates[1] and dates[1] <= item.signal_day and after[1] then
            for _, h in ipairs(item.hits) do
                local b = boards[h.industry]
                if b then
                    for k, field in pairs({[1]='rank',[2]='r2',[5]='r5'}) do
                        local m = b.moves[after[k]]
                        if m and m[field] and not h[field] then h[field]=m[field] end
                    end
                end
            end
        end
    end
end

function g_exports.policy_capture(day, boards, dates)
    if not cfg_bool('POLICY_ENABLED',true) or not dates or not next(boards) then return end
    local doc = load()
    policy_track(doc.items,boards,dates)
    for _,b in pairs(boards) do
        local rank=b.moves[day] and b.moves[day].rank
        b.hot=(rank and rank<=10) or b.change_pct>2
        b.moves=nil
    end
    assert(store_save('policy_boards',{day=day,boards=boards}))
    assert(store_save('policy',doc))
end

local priority = {S=1,A=2,B=3,C=4}
function g_exports.policy_build(row, snapshot, today, valuations, supplement)
    local boards = snapshot.boards
    local hits, screen = {}, {}
    for industry, link in pairs(targets(row.title)) do
        local b = boards[industry]
        if b then
            local grade = link.indirect and 'C' or b.count>=2 and 'S'
                or (b.recent>0 or b.c1) and 'A' or 'B'
            local h = {industry=industry,grade=grade,reason=link.reason,count=b.count,last=b.last,
                hot=b.hot,c1=b.c1,coverage=b.coverage,change_pct=b.change_pct}
            hits[#hits+1] = h
            if grade=='S' or grade=='A' then screen[#screen+1]=h end
        end
    end
    if #hits==0 then return end
    table.sort(hits,function(a,b)
        if a.grade~=b.grade then return priority[a.grade]<priority[b.grade] end
        if a.count~=b.count then return a.count>b.count end
        return a.industry<b.industry
    end)
    local extra = #screen>0 and rotation_prepare(snapshot.day,boards,screen,valuations,supplement) or {}
    local lines = {row.source..' '..row.date..' · 行情 '..snapshot.day, row.url}
    for _,h in ipairs(hits) do
        if h.grade~='C' then
            lines[#lines+1]=string.format('%s级 %s · %s · 潜伏%d次%s%s · 三日%+.2f%%',
                h.grade,h.industry,h.reason..(h.hot and '（偏热）' or ''),h.count,h.last and ' 最近'..h.last or '',h.c1 and ' C1' or '',h.change_pct)
            if h.grade~='B' then
                local gain, low, missing = rotation_lists(h,boards[h.industry].members,extra)
                h.skipped=missing
                lines[#lines+1]='规则3 强势股：'..gain
                lines[#lines+1]='规则4 低估值股：'..low
            end
        end
    end
    row.hits,row.grade,row.signal_day,row.market_day=hits,hits[1].grade,today,snapshot.day
    local event
    if row.grade~='C' then
        event={id='policy:'..row.id,kind='policy',code='policy',grade=row.grade,name='国家政策',date=today,
            title='规则5 · '..row.grade..'级 '..row.title,detail=table.concat(lines,'\n')}
    end
    return row,event
end

local function ingest(doc, clock)
    local errors, seen = {}, {}
    for _,item in ipairs(doc.items) do seen[item.id]=true end
    for i,feed in ipairs(feeds) do
        local resp, err = net_get(feed.url,{timeout_ms=10000,retries=1})
        local rows = resp and policy_parse(i,resp.body) or {}
        if #rows==0 then errors[#errors+1]=feed.name..' '..tostring(err or '目录格式异常') end
        for _,r in ipairs(rows) do
            local age=util_date_diff_days(r.date,clock.date)
            if age>=0 and age<=3 and not seen[r.id] and not doc.queue[r.id] and next(targets(r.title)) then
                r.first_seen=clock.date..' '..clock.hm
                doc.queue[r.id]=r
            end
        end
    end
    doc.warning=#errors>0 and table.concat(errors,'、') or nil
    doc.checked=clock.date..' '..clock.hm
end

function g_exports.policy_run(clock,slot)
    local doc=load()
    if doc.slots[slot]==clock.date then return end
    ingest(doc,clock) -- include releases between the morning scan and the digest
    local pending={}
    if slot=='09:00' and next(doc.queue) then
        local snapshot,err=store_load('policy_boards')
        if err then error(err) end
        local latest=calendar_last_trading_day()
        local ready=snapshot and snapshot.day<clock.date and (not latest or snapshot.day>=latest)
            and util_date_diff_days(snapshot.day,clock.date)<=4
        local values, value_day
        local function valuations(day)
            if not values then values,value_day=market_rotation_pe(day) end
            return values,value_day
        end
        local added={}
        for id,r in pairs(doc.queue) do
            if util_date_diff_days(r.date,clock.date)>3 or (ready and r.date<snapshot.day) then
                doc.queue[id]=nil
            elseif ready then
                local item,event=policy_build(r,snapshot,clock.date,valuations,snapshot_rotation)
                if item then
                    added[#added+1]=item
                    doc.queue[id]=nil
                    if event then pending[#pending+1]=event end
                end
            else
                doc.warning='缺少近期有效的收盘板块快照，暂缓规则5'
            end
        end
        table.sort(added,function(a,b)
            if a.grade~=b.grade then return priority[a.grade]>priority[b.grade] end
            return a.id>b.id
        end)
        for _,a in ipairs(added) do table.insert(doc.items,1,a) end
        while #doc.items>500 do table.remove(doc.items) end
        table.sort(pending,function(a,b)
            return priority[a.grade]<priority[b.grade]
        end)
    end
    if #pending>0 then alerts_record(pending) end
    doc.slots[slot]=clock.date
    assert(store_save('policy',doc))
    if #pending>0 then
        sched_wait_until(function() return not alerts_running() end,60000)
        alerts_flush()
    end
end

local busy, done = false, {}
function g_exports.policy_tick(clock)
    if busy or not cfg_bool('POLICY_ENABLED',true) or not cfg_bool('ROTATION_DAILY',true)
        or not signals_daily() or alerts_running() then return end
    local slot
    if clock.hm>='20:00' then slot='20:00'
    elseif clock.iso_wday<=5 and clock.hm>='08:30' and clock.hm<'09:15' then
        slot=clock.hm<'09:00' and '08:30' or '09:00'
    end
    if not slot or done[slot]==clock.date then return end
    if slot=='09:00' and calendar_is_trading_day(clock.date)==false then
        done[slot]=clock.date
        return
    end
    busy=true
    sched_spawn('policy',function()
        local ok,err=pcall(policy_run,clock,slot)
        busy=false
        done[slot]=clock.date
        if not ok then cfg_log_error('policy: %s',tostring(err)) end
    end)
end
