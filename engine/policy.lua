-- Public directory dates have day precision. First observation, not a guessed
-- publication hour, determines when an event can enter a morning watchlist.
local feeds = {
    { name='中国政府网', url='https://www.gov.cn/zhengce/zuixin/ZUIXINZHENGCE.json' },
    { name='国家发展改革委', url='https://www.ndrc.gov.cn/xxgk/zcfb/tz/' },
    {name='工信部',domain='miit.gov.cn',fallback='https://www.miit.gov.cn/',url='https://www.miit.gov.cn/zwgk/zcwj/wjfb/tz/index.html'},
    {name='财政部',domain='mof.gov.cn',url='https://www.mof.gov.cn/zhengwuxinxi/zhengcefabu/'},
    {name='商务部',domain='mofcom.gov.cn',fallback='https://www.mofcom.gov.cn/',url='https://www.mofcom.gov.cn/zwgk/zcfb/index.html'},
    {name='国家能源局',domain='nea.gov.cn',fallback='https://www.nea.gov.cn/',url='https://zfxxgk.nea.gov.cn/'},
    {name='交通运输部',domain='mot.gov.cn',url='https://xxgk.mot.gov.cn/zhengce/qtwjlist.html'},
    {name='科技部',domain='most.gov.cn',url='https://www.most.gov.cn/xxgk/xinxifenlei/fdzdgknr/fgzc/gfxwj/'},
    {name='住建部',domain='mohurd.gov.cn',fallback='https://www.mohurd.gov.cn/',url='https://www.mohurd.gov.cn/gongkai/zc/wjk/'},
    {name='人民银行',domain='pbc.gov.cn',url='https://www.pbc.gov.cn/goutongjiaoliu/113456/113469/index.html'},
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
    {'铁水联运|多式联运|港口|集装箱运输|水运工程','航运港口 物流','铁路公路'},
    {'重大项目建设|基础设施建设|公路桥梁|水利建设|防洪规划','基础建设 专业工程','工程机械 水泥'},
    {'数据赋能|数字化转型|云计算|数据中心|数字经济','软件开发 IT服务Ⅱ 计算机设备','通信设备'},
    {'具身智能','自动化设备','通用设备'},
    {'商业航天|卫星互联网|低空经济|无人机','航空装备Ⅱ 通信设备','军工电子Ⅱ'},
    {'国防装备|军工产业','军工电子Ⅱ 航空装备Ⅱ 地面兵装Ⅱ'},
    {'核电|核聚变','电力 专用设备'},
    {'城市更新|房地产|保障性住房','房地产开发 房地产服务','装修建材'},
    {'粮食安全|高标准农田|农业现代化','种植业','农化制品'},
    {'扩大内需|提振消费|消费品以旧换新','一般零售','互联网电商'},
    {'存款准备金率|再贷款|贷款市场报价利率','银行Ⅱ'},
    {'物流网|现代物流','物流'}, {'铁路','轨交设备Ⅱ 基础建设'}, {'基础教育','教育'},
    {'热泵|家电以旧换新','白色家电 家电零部件Ⅱ'},
    {'节能降碳|零碳园区|海水淡化','环保设备Ⅱ 环境治理'},
}
local function key(title)
    local core = title:match('《(.-)》') or title:match('关于(.+)') or title
    if core=='' then core=title end
    return (core:gsub('%(发改.*',''):gsub('%s+',''):gsub('的通知$',''))
end

-- A directory link may become a network request. Restrict both the host and
-- the path before keeping it, including absolute links to ministry sub-sites.
local function resolve(feed,href)
    if type(href)~='string' then return end
    local root=feed.url:match('^https://[^/]+')
    local url=href:gsub('^http:','https:')
    if url:sub(1,2)=='//' then url='https:'..url
    elseif url:sub(1,1)=='/' then url=root..url
    elseif not url:match('^https://') then
        local dir=feed.url:match('^(.*/)')
        while url:sub(1,3)=='../' do
            if #dir<=#root+1 then return end
            dir=dir:match('^(.*/)[^/]+/$')
            url=url:sub(4)
        end
        url=dir..url:gsub('^%./','')
    end
    local host,path=url:match('^https://([%w.%-]+)(/[%w_./%-]+)$')
    if not host or path:find('..',1,true) then return end
    if feed.domain then
        if host~=feed.domain and host:sub(-#feed.domain-1)~='.'..feed.domain then return end
    elseif url:sub(1,#root)~=root or host~=root:sub(9) or
        not path:match(feed==feeds[1] and '^/zhengce/' or '^/xxgk/zcfb/tz/') then return end
    return url
end

local function plain(text)
    return (text:gsub('<[^>]*>',' '):gsub('&nbsp;',' '):gsub('%s+',' '):match('^%s*(.-)%s*$'))
end

function g_exports.policy_parse(index,body,homepage)
    local rows,feed={},feeds[index]
    homepage=homepage==true and feed and feed.fallback~=nil
    if not feed or type(body)~='string' then return rows end
    local function add(date,title,href)
        if type(date)~='string' or #date~=10 or not util_date_valid(date) or type(title)~='string'
            or #title<6 or #title>600 or title:find('[<>%c]') then return end
        if homepage and not (title:find('通知') or title:find('印发') or title:find('方案')
            or title:find('公告') or title:find('意见') or title:find('办法')) then return end
        local url=resolve(homepage and {url=feed.fallback,domain=feed.domain} or feed,href)
        if url then rows[#rows+1]={date=date,title=title,url=url,source=feed.name,id=key(title)} end
    end
    if index==1 then
        local list=util_json_decode(body)
        if type(list)=='table' then
            for _,v in ipairs(list) do
                if type(v)=='table' then add(v.DOCRELPUBTIME,v.TITLE,v.URL) end
            end
        end
    else
        local function attr(tag,name)
            return tag:match(name..[=[%s*=%s*["']([^"']+)["']]=])
        end
        for pos,tag,after in body:gmatch('()<[aA]%s+([^>]-)>()') do
            local href=attr(tag,'href')
            if href then
                local tail=body:sub(after,after+1600)
                local title=attr(tag,'title') or plain(tail:match('^(.-)</[aA]>') or '')
                local y,m,d=href:match('[t/](20%d%d)(%d%d)(%d%d)[_/%.]')
                if not y then
                    -- Do not borrow the date of the next news item.
                    local part=tail:find('</[aA]>')
                    local suffix=tail:match('</[aA]>(.*)') or ''
                    suffix=suffix:match('^(.-)<[aA]%s') or suffix
                    suffix=suffix:match('^(.-)</li>') or suffix
                    suffix=suffix:match('^(.-)</tr>') or suffix
                    local function date(text)
                        return plain(text):gsub('年','-'):gsub('月','-'):match('(20%d%d)[%./%-](%d%d?)[%./%-](%d%d?)')
                    end
                    y,m,d=date(suffix)
                    if not y and part then
                        local prefix=body:sub(math.max(1,pos-250),pos-1)
                        y,m,d=date(prefix:match('.*<li[^>]*>(.*)$') or '')
                    end
                end
                if y then add(string.format('%s-%02d-%02d',y,tonumber(m),tonumber(d)),title,href) end
            end
        end
    end
    return rows
end

local function targets(title,body)
    local map = {}
    for _, stop in ipairs({'废止','取消','处罚','征求意见','解读','公示','名单','监管','通报','撤销'}) do
        if title:find(stop,1,true) then return map end
    end
    if not (title:find('发展') or title:find('促进') or title:find('行动') or title:find('建设')
        or title:find('支持') or title:find('规划') or title:find('实施') or title:find('提升')
        or title:find('增长') or title:find('推进') or title:find('补贴') or title:find('印发') or title:find('调整')
        or title:find('发布') or title:find('核发') or title:find('降低')) then return map,false end
    title=body or title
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
    return map,true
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
    local queued, grades, delivery = 0, {S=0,A=0,B=0,C=0}, {sent=0,pending=0,failed=0,skipped=0}
    for _ in pairs(doc.queue) do queued=queued+1 end
    for _,item in ipairs(doc.items) do grades[item.grade]=(grades[item.grade] or 0)+1 end
    for _,e in ipairs(alerts_list({code='policy',limit=10000})) do
        local state=e.pushed==true and 'sent' or e.pushed or 'pending'
        delivery[state]=(delivery[state] or 0)+1
    end
    return {daily=doc.daily,queued=queued,grades=grades,delivery=delivery,stats=doc.stats, sources=util_json_array(doc.sources or {}),
        last_grade=doc.last_grade,items=util_json_array(doc.items), last_check=doc.checked, warning=doc.warning,
        enabled=cfg_bool('POLICY_ENABLED',true) and cfg_bool('SCHEDULE_ENABLED',true)
            and cfg_bool('ROTATION_DAILY',true) and signals_daily(),
        filters=rotation_rules().filters}
end

function g_exports.policy_track(items, boards, dates)
    for _, item in ipairs(items) do
        local after = {}
        for _,d in ipairs(dates) do if d>=(item.track_from or item.signal_day) then after[#after+1]=d end end
        if dates[1] and dates[1] <= (item.track_from or item.signal_day) and after[1] then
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
    for industry, link in pairs(row.body_targets or targets(row.title)) do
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
    local lines = {row.source..(row.body_targets and '（正文匹配）' or '')..' '..row.date..' · 行情 '..snapshot.day, row.url}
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

-- Count completed sessions after publication, including today's session
-- when grading. Outside index coverage use weekdays, never natural days.
function g_exports.policy_fresh(date,today,days)
    if date>today then return false end
    if util_date_diff_days(date,today)<=3 then return true end
    local n,d=0,today
    while d>date do
        local traded
        if days and d>=days.from and d<=days.to then traded=days.set[d]==true
        else traded=util_date_diff_days('2000-01-03',d)%7<5 end
        if traded then n=n+1 end
        if n>3 then return false end
        d=util_date_add_days(d,-1)
    end
    return true
end

local function article(row)
    local resp=net_get(row.url,{timeout_ms=5000,retries=0})
    if not resp or type(resp.body)~='string' then return end
    local html=resp.body:sub(1,600000)
    local text=html:match('<article[^>]*>(.-)</article>') or html:match('<!%-%-contentstart%-%->(.-)<!%-%-contentend%-%->')
    if not text then
        local paragraphs={}
        for para in html:gmatch('<p[^>]*>(.-)</p>') do
            local t=plain(para)
            if #t>=60 then paragraphs[#paragraphs+1]=t end
        end
        text=table.concat(paragraphs,' ')
    end
    if #text>0 then return plain(text):sub(1,24000) end
end

local function ingest(doc,clock,days,retry)
    local errors,seen={},{}
    local stats={parsed=0,duplicate=0,expired=0,excluded=0,unmatched=0,matched=0,body=0,body_errors=0,body_deferred=0}
    local stamp=clock.date..' '..clock.hm
    for _,item in ipairs(doc.items) do seen[item.id]=true end
    local budget=math.max(0,cfg_int('POLICY_BODY_LIMIT',6))
    doc.read=doc.read or {}
    for id,date in pairs(doc.read) do if not policy_fresh(date,clock.date,days) then doc.read[id]=nil end end
    doc.sources=doc.sources or {}
    for i,feed in ipairs(feeds) do
        local previous=doc.sources[i]
        if not retry or not previous or previous.error then
            local ok,rows,err,fallback=pcall(function()
                local resp,why=net_get(feed.url,{timeout_ms=5000,retries=0})
                local parsed=resp and policy_parse(i,resp.body) or {}
                if #parsed==0 and feed.fallback then
                    local home,reason=net_get(feed.fallback,{timeout_ms=5000,retries=0})
                    return home and policy_parse(i,home.body,true) or {},reason,true
                end
                return parsed,why
            end)
            if not ok then err,rows='目录解析失败',{} end
            if #rows==0 then err=err or '目录无可解析条目' end
            doc.sources[i]={name=feed.name,checked=stamp,parsed=#rows,error=err,fallback=fallback}
            if err then errors[#errors+1]=feed.name..' '..tostring(err) end
            for _,r in ipairs(rows) do
                stats.parsed=stats.parsed+1
                if not policy_fresh(r.date,clock.date,days) then stats.expired=stats.expired+1
                elseif seen[r.id] or doc.queue[r.id] then stats.duplicate=stats.duplicate+1
                else
                    local map,eligible=targets(r.title)
                    if eligible and not next(map) and not doc.read[r.id] then
                        if budget>0 then
                            budget=budget-1
                            local text=article(r)
                            if text then
                                doc.read[r.id]=r.date
                                map=targets(r.title,text)
                                if next(map) then r.body_targets=map; stats.body=stats.body+1 end
                            else stats.body_errors=stats.body_errors+1 end
                        else stats.body_deferred=stats.body_deferred+1 end
                    end
                    if next(map) then
                        r.first_seen=stamp
                        doc.queue[r.id]=r
                        stats.matched=stats.matched+1
                    elseif eligible then stats.unmatched=stats.unmatched+1
                    else stats.excluded=stats.excluded+1 end
                end
            end
        end
    end
    -- A retry may probe just one failed directory. Keep a daily view as
    -- well, so it cannot hide the successful morning collection.
    if not doc.daily or doc.daily.date~=clock.date then
        doc.daily={date=clock.date,batches=0,parsed=0,matched=0,body=0,graded=0}
    end
    local daily=doc.daily
    daily.batches=daily.batches+1
    for _,k in ipairs({'parsed','matched','body'}) do daily[k]=daily[k]+stats[k] end
    doc.stats,doc.checked=stats,stamp
    doc.warning=#errors>0 and table.concat(errors,'、') or nil
    doc.source_warning=doc.warning
    return #errors>0
end

local function save_run(doc)
    -- A close scan can update tracking while a directory request yields.
    local latest=load()
    local tracked={}
    for _,r in ipairs(latest.items) do tracked[r.id]=r end
    for i,r in ipairs(doc.items) do doc.items[i]=tracked[r.id] or r end
    assert(store_save('policy',doc))
end

local function grade(doc,clock,days)
    local snapshot,err=store_load('policy_boards')
    if err then error(err) end
    local latest=days and days.to
    if latest and latest>=clock.date then
        latest=nil
        for i=#days.list,1,-1 do
            if days.list[i]<clock.date then latest=days.list[i]; break end
        end
    end
    local ready=snapshot and snapshot.day<clock.date and (not latest or snapshot.day>=latest)
        and policy_fresh(snapshot.day,clock.date,days)
    local values,value_day
    local function valuations(day)
        if not values then values,value_day=market_rotation_pe(day) end
        return values,value_day
    end
    local added,pending={},{}
    local blocked=false
    for id,r in pairs(doc.queue) do
        if not policy_fresh(r.date,clock.date,days) then
            doc.queue[id]=nil
        elseif ready then
            local item,event=policy_build(r,snapshot,clock.date,valuations,snapshot_rotation)
            if item then
                -- A catch-up after the open cannot use that open as its entry.
                item.confirmed_at=clock.date..' '..clock.hm
                if clock.hm>='09:30' then item.track_from=util_date_add_days(clock.date,1) end
                added[#added+1]=item
                doc.queue[id]=nil
                if event then pending[#pending+1]=event end
            else blocked=true end
        else blocked=true end
    end
    if blocked then
        local why=ready and '行业快照未覆盖匹配行业' or '等待有效的上一交易日板块快照'
        doc.warning=doc.warning and doc.warning..'、'..why or why
    else doc.last_grade=clock.date..' '..clock.hm end
    if doc.daily and doc.daily.date==clock.date then doc.daily.graded=doc.daily.graded+#added end
    table.sort(added,function(a,b)
        if a.grade~=b.grade then return priority[a.grade]>priority[b.grade] end
        return a.id>b.id
    end)
    for _,a in ipairs(added) do table.insert(doc.items,1,a) end
    while #doc.items>500 do table.remove(doc.items) end
    table.sort(pending,function(a,b) return priority[a.grade]<priority[b.grade] end)
    alerts_record(pending)
    return blocked
end

local busy, next_at, last_slot, retry_feeds, retry_grade = false,0,nil,false,false
local function enabled()
    return cfg_bool('POLICY_ENABLED',true) and cfg_bool('ROTATION_DAILY',true) and signals_daily()
end

local function due(clock)
    local slot=clock.hm:sub(1,2)..':00'
    if clock.hm>='08:30' and clock.hm<'09:00' then slot='08:30' end
    local morning=clock.iso_wday<=5 and clock.hm>='09:00' and clock.hm<'15:00'
        and calendar_is_trading_day(clock.date)~=false
    return slot,morning
end

function g_exports.policy_run(clock,slot,opts)
    opts=opts or {}
    local doc=load()
    if not opts.force and doc.slots[slot]==clock.date then return end
    local started=os.time()
    local days=calendar_trading_days()
    local failed=false
    if not opts.grade_only then
        for id,r in pairs(doc.queue) do
            if not policy_fresh(r.date,clock.date,days) then doc.queue[id]=nil end
        end
        failed=ingest(doc,clock,days,opts.retry)
        save_run(doc)
    end
    local blocked=false
    local morning=opts.morning or (opts.morning==nil and slot=='09:00')
    -- A slow feed may cross the opening bell. Use elapsed wall time
    -- without changing the caller's calendar in historical replays.
    local elapsed=os.time()-started
    if morning and elapsed>0 then
        local minute=tonumber(clock.hm:sub(1,2))*60+tonumber(clock.hm:sub(4,5))
        minute=minute+((started%60+elapsed)//60)
        clock=util_copy(clock)
        clock.hm=string.format('%02d:%02d',minute//60,minute%60)
        morning=clock.hm<'15:00'
    end
    if morning then
        if opts.grade_only then doc.warning=doc.source_warning end
        blocked=grade(doc,clock,days)
    end
    if not failed and not blocked and not doc.source_warning then doc.slots[slot]=clock.date end
    save_run(doc)
    if not opts.digest and morning then
        for _,e in ipairs(alerts_pending()) do
            if e.kind=='policy' then
                if not alerts_running() then alerts_flush() end
                break
            end
        end
    end
    return failed,blocked
end

-- The hourly slot is also the startup catch-up key. Failed sources alone
-- retry after five minutes, then wait for the next scheduled collection.
local function run(clock,digest)
    local slot,morning=due(clock)
    local key=clock.date..slot
    local retry=last_slot==key
    busy=true
    local ok,failed,blocked=pcall(policy_run,clock,slot,{
        force=true,morning=morning,digest=digest,retry=retry and retry_feeds,
        grade_only=retry and retry_grade and not retry_feeds})
    busy=false
    if not ok then
        cfg_log_error('policy: %s',tostring(failed))
        pcall(function()
            local doc=load()
            doc.warning='采集或评级异常，五分钟后重试，请检查主机日志'
            assert(store_save('policy',doc))
        end)
        next_at=clock.epoch+300
        last_slot=key
        retry_grade,retry_feeds=false,false
        return nil,tostring(failed)
    end
    last_slot=key
    retry_grade=blocked
    retry_feeds=failed and not retry
    next_at=(retry_grade or retry_feeds) and clock.epoch+300 or math.huge
    return true
end

function g_exports.policy_check()
    if busy or not enabled() then return true end
    local clock=schedule_clock(8)
    local slot=due(clock)
    if last_slot==clock.date..slot and clock.epoch<next_at then return true end
    return run(clock,true)
end

function g_exports.policy_tick(clock)
    if busy or not enabled() or alerts_running() then return end
    local slot=due(clock)
    if last_slot==clock.date..slot and clock.epoch<next_at then return end
    sched_spawn('policy',function() run(clock,false) end)
end
