-- engine/source_em.lua — Eastmoney (东方财富) as a data source.
--
-- Exports: source_em_security,
--          source_em_parse_reports, source_em_parse_valuation,
--          source_em_parse_balance, source_em_parse_dividends, source_em_parse_business,
--          source_em_parse_kline,
--          source_em_fetch_reports, source_em_fetch_valuation,
--          source_em_fetch_balance, source_em_fetch_dividends, source_em_fetch_business,
--          source_em_fetch_kline, source_em_secid,
--          source_em_parse_sectors, source_em_fetch_sectors,
--          source_em_fetch_board_members,
--          source_em_valid_secid, source_em_fetch_kline_secid,
--          source_em_parse_search, source_em_search
--
-- Everything this file returns is in xmoat's own field names. Nothing outside
-- it knows that Eastmoney calls weighted ROE `ROEJQ`, so a second source
-- (Tushare, SEC EDGAR) only has to produce the same records, and the analysis
-- modules never change for it.
--
-- WHAT THESE ENDPOINTS ARE. Public JSON endpoints behind Eastmoney's own F10
-- and data-centre pages — the same ones AkShare reads. There is no documented
-- contract: fields can be renamed or an endpoint withdrawn without notice. The
-- parse_* functions are therefore separate from fetching, fed by recorded
-- responses in test/unit.lua, so a change in shape shows up as a failing test
-- rather than as silently empty analysis.
--
-- UNITS, which are not uniform and are easy to get wrong:
--   * money: yuan (元), as sent
--   * ROE, margins, debt ratio, growth rates: percent (15.2 means 15.2%)
--   * ocf_to_np, ocf_to_revenue: plain ratios (1.53 means 153%)
--   * per-share dividend: yuan per share. Eastmoney sends it per TEN shares
--     (PRETAX_BONUS_RMB, from "10派280.2423元"), divided here.
--   * flow items in a Q1/H1/Q3 report are year-to-date cumulative, not the
--     quarter alone. engine/fin.lua is where that is accounted for.

local DATACENTER = 'https://datacenter.eastmoney.com/securities/api/data/get'
local DATACENTER_WEB = 'https://datacenter-web.eastmoney.com/api/data/v1/get'
local F10 = 'https://emweb.securities.eastmoney.com/PC_HSF10/NewFinanceAnalysis/'

local num = util_num

local function str(v)
    if type(v) == 'string' and v ~= '' then return v end
    return nil
end

local function day(v)
    local s = str(v)
    return s and s:sub(1, 10) or nil
end

-- ---------------------------------------------------------------------------
-- Securities
-- ---------------------------------------------------------------------------

-- Accepts 600519, SH600519, sh600519, 600519.SH. Returns
--   { code = '600519', market = 'SH', secucode = '600519.SH', f10 = 'SH600519' }
-- or nil plus a message.
--
-- The exchange is derived from the code rather than looked up. That is exact
-- for A-share common stock, which is all this accepts: Shanghai 60/68, Shenzhen
-- 00/30, Beijing 43/83/87/88/92. Funds, bonds and B shares share those prefixes
-- with nothing and are refused rather than guessed at.
function g_exports.source_em_security(input)
    local s = util_str_trim(input):upper()
    local digits, mkt = s:match('^(%d%d%d%d%d%d)%.(%a%a)$')
    if not digits then
        mkt, digits = s:match('^(%a%a)(%d%d%d%d%d%d)$')
    end
    if not digits then digits = s:match('^(%d%d%d%d%d%d)$') end
    if not digits then return nil, '股票代码应为 6 位数字，例如 600519' end

    local p2 = digits:sub(1, 2)
    local derived
    if p2 == '60' or p2 == '68' then derived = 'SH'
    elseif p2 == '00' or p2 == '30' then derived = 'SZ'
    elseif p2 == '43' or p2 == '83' or p2 == '87' or p2 == '88' or p2 == '92' then derived = 'BJ'
    else
        return nil, '目前只支持 A 股个股（沪市 60/68、深市 00/30、北交所 43/83/87/88/92 开头）'
    end
    if mkt and mkt ~= derived then
        return nil, string.format('%s 属于 %s，不是 %s', digits, derived, mkt)
    end
    return { code = digits, market = derived,
             secucode = digits .. '.' .. derived, f10 = derived .. digits }
end

-- ---------------------------------------------------------------------------
-- Periodic reports: RPT_F10_FINANCE_MAINFINADATA ("主要指标", 按报告期)
-- ---------------------------------------------------------------------------

local ORG_TYPES = { ['通用'] = 'general', ['银行'] = 'bank',
                    ['保险'] = 'insurance', ['证券'] = 'broker' }

local PERIOD_TYPES = { ['03-31'] = 'Q1', ['06-30'] = 'H1', ['09-30'] = 'Q3', ['12-31'] = 'FY' }

-- em field -> xmoat field. Only numbers are copied; see UNITS above.
local REPORT_FIELDS = {
    EPSJB = 'eps', BPS = 'bps', MGJYXJJE = 'ocfps',
    TOTALOPERATEREVE = 'revenue', MLR = 'gross_profit',
    PARENTNETPROFIT = 'np_parent', KCFJCXSYJLR = 'np_deducted',
    TOTALOPERATEREVETZ = 'revenue_yoy', PARENTNETPROFITTZ = 'np_parent_yoy',
    KCFJCXSYJLRTZ = 'np_deducted_yoy',
    ROEJQ = 'roe', ROEKCJQ = 'roe_deducted', ZZCJLL = 'roa', ROIC = 'roic',
    XSMLL = 'gross_margin', XSJLL = 'net_margin',
    JYXJLYYSR = 'ocf_to_revenue', NCO_NETPROFIT = 'ocf_to_np',
    ZCFZL = 'debt_ratio', LD = 'current_ratio', SD = 'quick_ratio',
    YSZKZZTS = 'receivable_days', CHZZTS = 'inventory_days',
    -- banks
    NONPERLOAN = 'npl_ratio', BLDKBBL = 'provision_coverage',
    NET_INTEREST_MARGIN = 'nim', NEWCAPITALADER = 'car', HXYJBCZL = 'core_t1',
    LOAN_PROVISION_RATIO = 'loan_provision_ratio',
    -- insurers. Solvency and embedded value are point-in-time; the premium,
    -- the new business value and the yields are flows, cumulative in an
    -- interim report like every other flow item here.
    SOLVENCY_AR = 'solvency_ratio', NHJZ_CURRENT_AMT = 'embedded_value',
    NBV_LIFE = 'nbv', NBV_RATE = 'nbv_rate',
    EARNED_PREMIUM = 'earned_premium', COMPENSATE_EXPENSE = 'claims_expense',
    SURRENDER_RATE_LIFE = 'surrender_rate',
    NET_ROI = 'net_investment_yield', TOTAL_ROI = 'total_investment_yield',
    -- brokers. All of these are the regulator's own risk-control ratios
    -- (《证券公司风险控制指标管理办法》), reported point-in-time.
    JZB = 'net_capital', JZC = 'net_assets', JZBJZC = 'net_capital_ratio',
    RISK_COVERAGE = 'risk_coverage', CAPITAL_LEVERAGE_RATIO = 'capital_leverage',
    LIQUIDITY_COVERAGE_RATIO = 'liquidity_coverage', NET_FUNDING_RATIO = 'net_funding_ratio',
    NET_CAPITAL_LIABILITIES = 'net_capital_to_liabilities',
    NET_ASSETS_LIABILITIES = 'net_assets_to_liabilities',
    PROPRIETARY_CAPITAL = 'proprietary_equity_ratio',
    ZYGDSYLZQJZB = 'proprietary_fixed_income_ratio',
}

-- Parse one response document. Returns
--   { name, org_type, reports = { newest first } }
-- or nil plus a message.
function g_exports.source_em_parse_reports(doc)
    -- A code with no data answers {"result": null}, not an error status.
    if type(doc) == 'table' and doc.result == util_null then return { reports = {} } end
    local rows = type(doc) == 'table' and type(doc.result) == 'table' and doc.result.data
    if type(rows) ~= 'table' then
        return nil, 'unexpected response shape (no result.data)'
    end
    local out, name, org_type = {}, nil, nil
    for _, row in ipairs(rows) do
        local period = day(row.REPORT_DATE)
        local ptype = period and PERIOD_TYPES[period:sub(6, 10)]
        if ptype then
            local rec = {
                period = period,
                period_type = ptype,
                notice_date = day(row.NOTICE_DATE),
                update_date = day(row.UPDATE_DATE),
                report_name = str(row.REPORT_DATE_NAME),
                currency = str(row.CURRENCY),
            }
            for from, to in pairs(REPORT_FIELDS) do rec[to] = num(row[from]) end
            out[#out + 1] = rec
            name = name or str(row.SECURITY_NAME_ABBR)
            org_type = org_type or ORG_TYPES[str(row.ORG_TYPE) or ''] or
                       (str(row.ORG_TYPE) and 'other') or nil
        end
    end
    table.sort(out, function(a, b) return a.period > b.period end)
    return { name = name, org_type = org_type, reports = out }
end

function g_exports.source_em_fetch_reports(sec, limit)
    local url = DATACENTER .. '?type=RPT_F10_FINANCE_MAINFINADATA&sty=APP_F10_MAINFINADATA' ..
        '&quoteColumns=&filter=(SECUCODE=%22' .. sec.secucode .. '%22)' ..
        '&p=1&ps=' .. tostring(limit or 200) .. '&sr=-1&st=REPORT_DATE&source=HSF10&client=PC'
    local doc, err = net_get_json(url, { timeout_ms = (limit or 200) > 20 and 60000 or nil })
    if not doc then return nil, err end
    return source_em_parse_reports(doc)
end

-- ---------------------------------------------------------------------------
-- Daily valuation: RPT_VALUEANALYSIS_DET ("估值分析")
--
-- Eastmoney computes PE(TTM), PB(MRQ), PS(TTM) and PCF(TTM) itself. Using
-- theirs rather than recomputing from price and reports is deliberate for the
-- history: recomputing needs every report as it stood on each past day, and a
-- single restatement would otherwise leak future numbers into old dates.
-- ---------------------------------------------------------------------------

function g_exports.source_em_parse_valuation(doc)
    if type(doc) == 'table' and doc.result == util_null then return { rows = {} } end
    local rows = type(doc) == 'table' and type(doc.result) == 'table' and doc.result.data
    if type(rows) ~= 'table' then
        return nil, 'unexpected response shape (no result.data)'
    end
    local out, name, industry = {}, nil, nil
    for _, row in ipairs(rows) do
        local date = day(row.TRADE_DATE)
        if date then
            out[#out + 1] = {
                date = date,
                close = num(row.CLOSE_PRICE),
                pe_ttm = num(row.PE_TTM),
                pe_static = num(row.PE_LAR),
                pb = num(row.PB_MRQ),
                ps_ttm = num(row.PS_TTM),
                pcf_ttm = num(row.PCF_OCF_TTM),
                market_cap = num(row.TOTAL_MARKET_CAP),
                shares = num(row.TOTAL_SHARES),
            }
            name = name or str(row.SECURITY_NAME_ABBR)
            industry = industry or str(row.BOARD_NAME)
        end
    end
    table.sort(out, function(a, b) return a.date < b.date end)
    return { name = name, industry = industry, rows = out }
end

-- `limit` trading days, newest first on the wire, returned oldest first.
function g_exports.source_em_fetch_valuation(sec, limit)
    local url = DATACENTER_WEB .. '?sortColumns=TRADE_DATE&sortTypes=-1' ..
        '&pageSize=' .. tostring(limit or 5000) .. '&pageNumber=1' ..
        '&reportName=RPT_VALUEANALYSIS_DET&columns=ALL&quoteColumns=&source=WEB&client=WEB' ..
        '&filter=(SECURITY_CODE=%22' .. sec.code .. '%22)'
    -- The full history is over a megabyte, and this endpoint has been measured
    -- taking most of a minute to send it when busy. A first fetch gets the time
    -- it needs; an incremental one keeps the default.
    local doc, err = net_get_json(url, { timeout_ms = (limit or 5000) > 500 and 120000 or nil })
    if not doc then return nil, err end
    return source_em_parse_valuation(doc)
end

-- ---------------------------------------------------------------------------
-- Balance sheet: F10 zcfzbAjaxNew ("资产负债表", 按报告期)
--
-- Only for general companies (companyType=4). A bank's balance sheet is a
-- different statement with different items, and asking with the wrong type
-- answers a stub object rather than an error — see parse below.
-- ---------------------------------------------------------------------------

local BALANCE_FIELDS = {
    MONETARYFUNDS = 'cash', ACCOUNTS_RECE = 'receivables',
    NOTE_ACCOUNTS_RECE = 'notes_and_receivables', INVENTORY = 'inventory',
    GOODWILL = 'goodwill', TOTAL_ASSETS = 'total_assets',
    TOTAL_LIABILITIES = 'total_liabilities', TOTAL_PARENT_EQUITY = 'equity_parent',
    SHORT_LOAN = 'short_loan', LONG_LOAN = 'long_loan', BOND_PAYABLE = 'bonds_payable',
    NONCURRENT_LIAB_1YEAR = 'noncurrent_liab_1y', LEASE_LIAB = 'lease_liab',
    CONTRACT_LIAB = 'contract_liab', ADVANCE_RECEIVABLES = 'advance_receipts',
}

function g_exports.source_em_parse_balance(doc)
    if type(doc) ~= 'table' or type(doc.data) ~= 'table' then
        return nil, 'unexpected response shape (no data)'
    end
    local out = {}
    for _, row in ipairs(doc.data) do
        local period = day(row.REPORT_DATE)
        if period then
            local rec = { period = period, notice_date = day(row.NOTICE_DATE) }
            for from, to in pairs(BALANCE_FIELDS) do rec[to] = num(row[from]) end
            out[#out + 1] = rec
        end
    end
    table.sort(out, function(a, b) return a.period > b.period end)
    return out
end

-- `periods` is a list of 'YYYY-MM-DD'. The endpoint takes at most five dates
-- per call, so a longer list is split.
function g_exports.source_em_fetch_balance(sec, periods)
    local out = {}
    for i = 1, #periods, 5 do
        local batch = {}
        for j = i, math.min(i + 4, #periods) do batch[#batch + 1] = periods[j] end
        local url = F10 .. 'zcfzbAjaxNew?companyType=4&reportDateType=0&reportType=1' ..
            '&dates=' .. table.concat(batch, ',') .. '&code=' .. sec.f10
        local doc, err = net_get_json(url)
        if not doc then return nil, err end
        local rows, perr = source_em_parse_balance(doc)
        if not rows then return nil, perr end
        for _, r in ipairs(rows) do out[#out + 1] = r end
    end
    table.sort(out, function(a, b) return a.period > b.period end)
    return out
end

-- ---------------------------------------------------------------------------
-- The whole market, in two snapshots
--
-- A screener cannot fetch five and a half thousand stocks one at a time, so it
-- reads two market-wide tables instead:
--
--   RPT_VALUEANALYSIS_DET filtered by one TRADE_DATE — the same daily valuation
--       table a single stock's history comes from, sliced across the market
--       instead of across time. 2000 rows per page.
--   RPT_LICO_FN_CPD filtered by one REPORTDATE — every A-share's headline
--       figures for that period (ROE, revenue, profit, their growth, gross
--       margin, per-share cash flow). 500 rows per page, whatever is asked.
--
-- Both are paged by the caller; engine/market.lua does the paging and the
-- pacing. What is NOT here: dividends, which have no market-wide table, so a
-- screen cannot filter on yield.
-- ---------------------------------------------------------------------------

local MARKET_VAL_COLUMNS = 'SECURITY_CODE,SECURITY_NAME_ABBR,BOARD_NAME,TOTAL_MARKET_CAP,' ..
    'CLOSE_PRICE,PE_TTM,PB_MRQ,PS_TTM,PCF_OCF_TTM'

local function paged(doc)
    local result = type(doc) == 'table' and type(doc.result) == 'table' and doc.result
    if not result or type(result.data) ~= 'table' then return nil end
    return result
end

-- Returns { rows, count, pages } or nil plus a message.
function g_exports.source_em_parse_market_valuation(doc)
    if type(doc) == 'table' and doc.result == util_null then
        return { rows = {}, count = 0, pages = 0 }
    end
    local result = paged(doc)
    if not result then return nil, 'unexpected response shape (no result.data)' end
    local rows = {}
    for _, row in ipairs(result.data) do
        local code = str(row.SECURITY_CODE)
        if code then
            rows[#rows + 1] = {
                code = code, name = str(row.SECURITY_NAME_ABBR), industry = str(row.BOARD_NAME),
                market_cap = num(row.TOTAL_MARKET_CAP), close = num(row.CLOSE_PRICE),
                pe_ttm = num(row.PE_TTM), pb = num(row.PB_MRQ),
                ps_ttm = num(row.PS_TTM), pcf_ttm = num(row.PCF_OCF_TTM),
            }
        end
    end
    return { rows = rows, count = num(result.count) or #rows, pages = num(result.pages) or 1 }
end

-- The newest trading day the valuation table carries, as 'YYYY-MM-DD'.
function g_exports.source_em_fetch_trade_date()
    local url = DATACENTER_WEB .. '?sortColumns=TRADE_DATE&sortTypes=-1&pageSize=1&pageNumber=1' ..
        '&reportName=RPT_VALUEANALYSIS_DET&columns=TRADE_DATE&source=WEB&client=WEB'
    local doc, err = net_get_json(url)
    if not doc then return nil, err end
    local result = paged(doc)
    local row = result and result.data[1]
    local date = row and day(row.TRADE_DATE)
    if not date then return nil, '无法确定最新交易日' end
    return date
end

function g_exports.source_em_fetch_market_valuation(date, page, page_size)
    local url = DATACENTER_WEB .. '?sortColumns=SECURITY_CODE&sortTypes=1' ..
        '&pageSize=' .. tostring(page_size or 2000) .. '&pageNumber=' .. tostring(page or 1) ..
        '&reportName=RPT_VALUEANALYSIS_DET&columns=' .. MARKET_VAL_COLUMNS ..
        '&quoteColumns=&source=WEB&client=WEB&filter=(TRADE_DATE%3D%27' .. date .. '%27)'
    local doc, err = net_get_json(url, { timeout_ms = 60000 })
    if not doc then return nil, err end
    return source_em_parse_market_valuation(doc)
end

local MARKET_FIN_COLUMNS = 'SECURITY_CODE,SECURITY_NAME_ABBR,WEIGHTAVG_ROE,TOTAL_OPERATE_INCOME,' ..
    'PARENT_NETPROFIT,YSTZ,SJLTZ,XSMLL,BASIC_EPS,DEDUCT_BASIC_EPS,BPS,MGJYXJJE,NOTICE_DATE'

function g_exports.source_em_parse_market_reports(doc)
    if type(doc) == 'table' and doc.result == util_null then
        return { rows = {}, count = 0, pages = 0 }
    end
    local result = paged(doc)
    if not result then return nil, 'unexpected response shape (no result.data)' end
    local rows = {}
    for _, row in ipairs(result.data) do
        local code = str(row.SECURITY_CODE)
        if code then
            rows[#rows + 1] = {
                code = code, name = str(row.SECURITY_NAME_ABBR),
                roe = num(row.WEIGHTAVG_ROE),                 -- weighted, as everywhere else
                revenue = num(row.TOTAL_OPERATE_INCOME), np_parent = num(row.PARENT_NETPROFIT),
                revenue_yoy = num(row.YSTZ), np_parent_yoy = num(row.SJLTZ),
                gross_margin = num(row.XSMLL),
                eps = num(row.BASIC_EPS), eps_deducted = num(row.DEDUCT_BASIC_EPS),
                bps = num(row.BPS), ocfps = num(row.MGJYXJJE),
                notice_date = day(row.NOTICE_DATE),
            }
        end
    end
    return { rows = rows, count = num(result.count) or #rows, pages = num(result.pages) or 1 }
end

-- `period` is a report date, 'YYYY-12-31' for an annual one. A shares only
-- (SECURITY_TYPE_CODE 058001001); the table also carries B shares.
function g_exports.source_em_fetch_market_reports(period, page, page_size)
    local url = DATACENTER_WEB .. '?sortColumns=SECURITY_CODE&sortTypes=1' ..
        '&pageSize=' .. tostring(page_size or 500) .. '&pageNumber=' .. tostring(page or 1) ..
        '&reportName=RPT_LICO_FN_CPD&columns=' .. MARKET_FIN_COLUMNS ..
        '&filter=(REPORTDATE%3D%27' .. period .. '%27)(SECURITY_TYPE_CODE%3D%22058001001%22)' ..
        '&source=DataCenter&client=WEB'
    local doc, err = net_get_json(url, { timeout_ms = 60000 })
    if not doc then return nil, err end
    return source_em_parse_market_reports(doc)
end

-- ---------------------------------------------------------------------------
-- Business: F10 BusinessAnalysis/PageAjax ("经营分析")
--
-- Three things in one response:
--   zyfw    business scope, as registered
--   zygcfx  revenue, cost, profit and gross margin by industry / product /
--           region, per report period. Numbers arrive as STRINGS here, and the
--           ratios as fractions (0.8569), unlike the percent everywhere else.
--   jyps    the management's business review for the latest report only: the
--           text the model reads. Older ones are kept by engine/stock.lua as
--           they are fetched, since this endpoint forgets them.
-- ---------------------------------------------------------------------------

local SEGMENT_KINDS = { ['1'] = 'industry', ['2'] = 'product', ['3'] = 'region' }

local function strnum(v)
    if type(v) == 'number' then return num(v) end
    if type(v) == 'string' and v ~= '' then return num(tonumber(v)) end
    return nil
end

local function pct_of(v)
    local x = strnum(v)
    return x and x * 100 or nil
end

-- Returns { scope, review = {period, text} | nil, segments = { ... } } or nil
-- plus a message.
function g_exports.source_em_parse_business(doc)
    if type(doc) ~= 'table' or (doc.zygcfx == nil and doc.jyps == nil and doc.zyfw == nil) then
        return nil, 'unexpected response shape (no zygcfx/jyps/zyfw)'
    end
    local out = { segments = {} }
    local scope = type(doc.zyfw) == 'table' and doc.zyfw[1]
    out.scope = scope and str(scope.BUSINESS_SCOPE) or nil

    local review = type(doc.jyps) == 'table' and doc.jyps[1]
    if review and str(review.BUSINESS_REVIEW) and day(review.REPORT_DATE) then
        out.review = { period = day(review.REPORT_DATE), text = review.BUSINESS_REVIEW }
    end

    for _, row in ipairs(type(doc.zygcfx) == 'table' and doc.zygcfx or {}) do
        local period = day(row.REPORT_DATE)
        local kind = SEGMENT_KINDS[tostring(row.MAINOP_TYPE)]
        local name = str(row.ITEM_NAME)
        if period and kind and name then
            out.segments[#out.segments + 1] = {
                period = period, kind = kind, name = name,
                revenue = strnum(row.MAIN_BUSINESS_INCOME),
                revenue_share = pct_of(row.MBI_RATIO),
                cost = strnum(row.MAIN_BUSINESS_COST),
                profit = strnum(row.MAIN_BUSINESS_RPOFIT),     -- sic, the source's spelling
                gross_margin = pct_of(row.GROSS_RPOFIT_RATIO),
                rank = strnum(row.RANK),
            }
        end
    end
    return out
end

function g_exports.source_em_fetch_business(sec)
    local url = 'https://emweb.securities.eastmoney.com/PC_HSF10/BusinessAnalysis/PageAjax?code=' .. sec.f10
    local doc, err = net_get_json(url)
    if not doc then return nil, err end
    return source_em_parse_business(doc)
end

-- ---------------------------------------------------------------------------
-- Dividends: RPT_SHAREBONUS_DET ("分红送配")
-- ---------------------------------------------------------------------------

function g_exports.source_em_parse_dividends(doc)
    -- A company that has never paid answers {"result": null}.
    if type(doc) == 'table' and doc.result == util_null then return {} end
    local rows = type(doc) == 'table' and type(doc.result) == 'table' and doc.result.data
    if type(rows) ~= 'table' then
        return nil, 'unexpected response shape (no result.data)'
    end
    local out = {}
    for _, row in ipairs(rows) do
        local period = day(row.REPORT_DATE)
        if period then
            local per10 = num(row.PRETAX_BONUS_RMB)
            out[#out + 1] = {
                period = period,
                progress = str(row.ASSIGN_PROGRESS),
                plan = str(row.IMPL_PLAN_PROFILE),
                dps = per10 and per10 / 10 or nil,
                notice_date = day(row.NOTICE_DATE),
                plan_notice_date = day(row.PLAN_NOTICE_DATE),
                record_date = day(row.EQUITY_RECORD_DATE),
                ex_date = day(row.EX_DIVIDEND_DATE),
                bonus_ratio = num(row.BONUS_RATIO),        -- 送股, per 10 shares
                transfer_ratio = num(row.IT_RATIO),        -- 转增, per 10 shares
            }
        end
    end
    table.sort(out, function(a, b) return a.period > b.period end)
    return out
end

function g_exports.source_em_fetch_dividends(sec)
    local url = DATACENTER_WEB .. '?sortColumns=REPORT_DATE&sortTypes=-1&pageSize=500&pageNumber=1' ..
        '&reportName=RPT_SHAREBONUS_DET&columns=ALL&quoteColumns=&source=WEB&client=WEB' ..
        '&filter=(SECURITY_CODE=%22' .. sec.code .. '%22)'
    local doc, err = net_get_json(url)
    if not doc then return nil, err end
    return source_em_parse_dividends(doc)
end

-- ---------------------------------------------------------------------------
-- Daily prices: push2his kline (日 K 线)
--
-- The valuation table above already carries a daily close, but nothing else:
-- no high, no low, no volume and no turnover rate. Technical work needs all
-- four — a chip distribution is built out of turnover, and a support level out
-- of lows — so prices come from the quote server instead.
--
-- FORWARD-ADJUSTED (fqt=1), because an indicator computed across an
-- ex-dividend gap is measuring the dividend, not the market. The cost is that
-- the whole series is rewritten every time a company pays one: engine/quote.lua
-- checks for that on each incremental fetch rather than silently splicing two
-- differently-adjusted halves together.
--
-- A row is "date,open,close,high,low,volume,amount,amplitude,change_pct,
-- change,turnover" — Eastmoney's own order, which is not OHLC.
-- ---------------------------------------------------------------------------

local KLINE = 'https://push2his.eastmoney.com/api/qt/stock/kline/get'
-- The quote server's public key for anonymous requests; the same constant
-- every Eastmoney page sends.
local KLINE_UT = 'fa5fd1943c7b386f172d6893dbfba10b'

-- Eastmoney's id for a security: 1 is Shanghai, 0 is Shenzhen and Beijing.
function g_exports.source_em_secid(sec)
    return (sec.market == 'SH' and '1.' or '0.') .. sec.code
end

-- Split on commas keeping empty fields: a missing turnover rate arrives as
-- ",," and dropping it would shift every field after it.
local function fields(line)
    local out, from = {}, 1
    while true do
        local at = line:find(',', from, true)
        if not at then out[#out + 1] = line:sub(from); return out end
        out[#out + 1] = line:sub(from, at - 1)
        from = at + 1
    end
end

-- Returns { code, name, rows = { oldest first } } or nil plus a message.
function g_exports.source_em_parse_kline(doc)
    local d = type(doc) == 'table' and doc.data or nil
    -- A security with no history at all (a fresh listing, a wrong secid)
    -- answers data: null rather than an empty list.
    if d == nil or d == util_null then return { rows = {} } end
    if type(d) ~= 'table' or type(d.klines) ~= 'table' then
        return nil, 'unexpected response shape (no data.klines)'
    end
    local out = {}
    for _, line in ipairs(d.klines) do
        local f = fields(tostring(line))
        local date = day(f[1])
        if date and #f >= 11 then
            -- The numbers arrive as text in one comma-separated line, and
            -- util_num refuses a numeric string on purpose, so each is
            -- converted here and then gated.
            local function n(v) return num(tonumber(v)) end
            out[#out + 1] = {
                date = date,
                open = n(f[2]), close = n(f[3]), high = n(f[4]), low = n(f[5]),
                volume = n(f[6]),          -- 手 (100 shares)
                amount = n(f[7]),          -- yuan
                change_pct = n(f[9]),      -- percent
                turnover = n(f[11]),       -- percent of free float traded
            }
        end
    end
    table.sort(out, function(a, b) return a.date < b.date end)
    return { code = str(d.code), name = str(d.name), rows = out }
end

-- `from` limits the fetch to a date (YYYY-MM-DD) onwards; nil asks for
-- everything the server has, which for an old stock is some 6,000 days.
function g_exports.source_em_fetch_kline(sec, from)
    local beg = from and (from:gsub('%-', '')) or '0'
    local url = KLINE .. '?secid=' .. source_em_secid(sec) .. '&ut=' .. KLINE_UT ..
        '&fields1=f1,f2,f3,f4,f5,f6' ..
        '&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61' ..
        '&klt=101&fqt=1&beg=' .. beg .. '&end=20500101'
    local doc, err = net_get_json(url, { timeout_ms = from and nil or 60000 })
    if not doc then return nil, err end
    return source_em_parse_kline(doc)
end

-- ---------------------------------------------------------------------------
-- Anything else the quote server carries: futures, spot gold, forex
--
-- The same kline endpoint answers for any security given its raw secid —
-- '113.aum' is 沪金主连 on the Shanghai Futures Exchange, '118.AUTD' 黄金T+D on
-- the Shanghai Gold Exchange, '101.GC00Y' COMEX gold. UNADJUSTED (fqt=0):
-- a commodity pays no dividend, and a continuous futures series is stitched
-- by the exchange's own convention, not ours. During a session the newest bar
-- is the day so far, which is what watching one intraday reads.
-- ---------------------------------------------------------------------------

-- A secid as the quote server writes one: market number, a dot, a code.
function g_exports.source_em_valid_secid(s)
    return type(s) == 'string' and #s <= 40 and s:match('^%d+%.[%w_]+$') ~= nil
end

-- opts = { from = 'YYYY-MM-DD' } for the days since, or { limit = n } for the
-- newest n. Returns { code, name, rows } like source_em_fetch_kline.
function g_exports.source_em_fetch_kline_secid(secid, opts)
    opts = opts or {}
    if not source_em_valid_secid(secid) then return nil, 'not a secid: ' .. tostring(secid) end
    local range = opts.from and ('&beg=' .. opts.from:gsub('%-', '') .. '&end=20500101')
        or ('&lmt=' .. math.floor(opts.limit or 250) .. '&end=20500101')
    local url = KLINE .. '?secid=' .. secid .. '&ut=' .. KLINE_UT ..
        '&fields1=f1,f2,f3,f4,f5,f6' ..
        '&fields2=f51,f52,f53,f54,f55,f56,f57,f58,f59,f60,f61' ..
        '&klt=101&fqt=0' .. range
    local doc, err = net_get_json(url)
    if not doc then return nil, err end
    return source_em_parse_kline(doc)
end

-- Search: what a person types ("黄金", "沪铜", "AUTD") into the secids the
-- quote server knows. Only what is worth watching as a commodity comes back —
-- futures, spot exchange contracts, forex — not the stocks and boards that
-- share a name with a metal; a stock goes on the watchlist instead.
local SEARCH = 'https://searchapi.eastmoney.com/api/suggest/get'
local SEARCH_TOKEN = 'D43BF722C8E33BDC906FB84D85E326E8'   -- the site's own public token
local SEARCH_KINDS = { Futures = '期货', UniversalFutures = '期货', SGE = '现货', FOREX = '外汇' }

function g_exports.source_em_parse_search(doc)
    local t = type(doc) == 'table' and doc.QuotationCodeTable or nil
    if type(t) ~= 'table' then return nil, 'unexpected response shape (no QuotationCodeTable)' end
    local out = {}
    for _, x in ipairs(type(t.Data) == 'table' and t.Data or {}) do
        local kind = SEARCH_KINDS[x.Classify]
        if kind and source_em_valid_secid(x.QuoteID) then
            out[#out + 1] = { secid = x.QuoteID, code = str(x.Code), name = str(x.Name),
                              kind = kind, exchange = str(x.JYS) }
        end
    end
    return out
end

function g_exports.source_em_search(q)
    local url = SEARCH .. '?input=' .. notify_urlencode(q) .. '&type=14&token=' .. SEARCH_TOKEN .. '&count=30'
    local doc, err = net_get_json(url)
    if not doc then return nil, err end
    return source_em_parse_search(doc)
end

-- ---------------------------------------------------------------------------
-- Sectors: the quote server's board list (板块行情)
--
-- One row per industry board, which is how the market's day is usually read:
-- what led, what lagged, and how many companies in each rose or fell. The
-- boards are Eastmoney's own classification — a stock belongs to exactly one
-- of them — so the rise and fall counts add up to the market's breadth.
--
-- TWO HOSTS. push2 is the live quote server and push2delay the delayed one
-- (about a quarter of an hour behind). The live host answers 502 from some
-- networks, and a review written after the close does not care about a
-- quarter of an hour, so the delayed host is a fallback rather than a failure.
-- ---------------------------------------------------------------------------

local CLIST_HOSTS = { 'https://push2.eastmoney.com', 'https://push2delay.eastmoney.com' }
local CLIST_UT = 'bd1d9ddb04089700cf9c27f6f7426281'

-- Boards, as the quote server numbers them: t:2 is 行业板块, t:3 概念板块.
local SECTOR_FS = { industry = 'm%3A90%2Bt%3A2', concept = 'm%3A90%2Bt%3A3',
                    region = 'm%3A90%2Bt%3A1' }

-- A field is '-' when the server has no value for it, which tonumber rejects
-- for us.
local function qnum(v) return num(tonumber(v)) end

function g_exports.source_em_parse_sectors(doc)
    local d = type(doc) == 'table' and doc.data or nil
    if d == nil or d == util_null then return { rows = {}, count = 0 } end
    if type(d) ~= 'table' or type(d.diff) ~= 'table' then
        return nil, 'unexpected response shape (no data.diff)'
    end
    local out = {}
    for _, r in ipairs(d.diff) do
        local code, name = str(r.f12), str(r.f14)
        if code and name then
            out[#out + 1] = {
                code = code, name = name,
                index = qnum(r.f2),              -- the board's own index level
                change_pct = qnum(r.f3),
                up = qnum(r.f104), down = qnum(r.f105),
                leader = str(r.f128), leader_change = qnum(r.f136),
                laggard = str(r.f207), laggard_change = qnum(r.f222),
            }
        end
    end
    table.sort(out, function(a, b)
        return (a.change_pct or -1e9) > (b.change_pct or -1e9)
    end)
    return { rows = out, count = tonumber(d.total) or #out }
end

-- A hundred rows is this endpoint's page, whatever pz asks for, so the board
-- table is five requests. It is paged rather than truncated because the point
-- of the table is both ends of it: the top hundred by change are all the
-- boards that rose, and reading the bottom of that page as "the laggards"
-- would be wrong on any day the market was up.
local SECTOR_PAGE = 100

-- `kind` is 'industry' (the default) or 'concept'. COROUTINE-ONLY.
function g_exports.source_em_fetch_sectors(kind, max_pages)
    local fs = SECTOR_FS[kind or 'industry']
    if not fs then return nil, 'unknown sector kind ' .. tostring(kind) end
    local function url_for(host, page)
        return host .. '/api/qt/clist/get?ut=' .. CLIST_UT ..
            '&pn=' .. tostring(page) .. '&pz=' .. SECTOR_PAGE ..
            '&po=1&np=1&fltt=2&invt=2&fid=f3&fs=' .. fs ..
            '&fields=f2,f3,f12,f14,f104,f105,f128,f136,f207,f222'
    end

    -- The first page also decides which host answers at all.
    local first, host, last
    for _, h in ipairs(CLIST_HOSTS) do
        local doc, err = net_get_json(url_for(h, 1), { timeout_ms = 20000 })
        if doc then
            local parsed, perr = source_em_parse_sectors(doc)
            if parsed then first, host = parsed, h; break end
            last = perr
        else
            last = err
        end
    end
    if not first then return nil, tostring(last) end

    local rows, seen = first.rows, {}
    for _, r in ipairs(rows) do seen[r.code] = true end
    local pages = math.min(max_pages or 10, math.ceil((first.count or #rows) / SECTOR_PAGE))
    for page = 2, pages do
        sched_sleep(cfg_int('NET_PACE_MS', 200))
        local doc, err = net_get_json(url_for(host, page), { timeout_ms = 20000 })
        local parsed = doc and source_em_parse_sectors(doc)
        if not parsed then
            -- Partial is still usable for the leaders; the caller is told how
            -- many boards it got out of how many exist.
            cfg_log_warn('板块行情第 %d 页获取失败：%s', page, tostring(err))
            break
        end
        for _, r in ipairs(parsed.rows) do
            if not seen[r.code] then seen[r.code] = true; rows[#rows + 1] = r end
        end
    end
    table.sort(rows, function(a, b)
        return (a.change_pct or -1e9) > (b.change_pct or -1e9)
    end)
    return { rows = rows, count = first.count, host = host }
end

-- The stocks in one board. Boards are paged like everything else on this
-- endpoint — Guangdong has seven hundred members — so this follows the pages
-- until it has them all. COROUTINE-ONLY.
function g_exports.source_em_fetch_board_members(board, max_pages)
    if type(board) ~= 'string' or not board:match('^BK%d+$') then
        return nil, 'not a board code: ' .. tostring(board)
    end
    local function url_for(host, page)
        return host .. '/api/qt/clist/get?ut=' .. CLIST_UT ..
            '&pn=' .. tostring(page) .. '&pz=' .. SECTOR_PAGE ..
            '&po=1&np=1&fltt=2&invt=2&fid=f3&fs=b%3A' .. board ..
            '&fields=f12,f14'
    end
    local rows, total, host, last = {}, nil, nil, nil
    for page = 1, math.min(max_pages or 20, 60) do
        local doc, err
        if host then
            doc, err = net_get_json(url_for(host, page), { timeout_ms = 20000 })
        else
            for _, h in ipairs(CLIST_HOSTS) do
                doc, err = net_get_json(url_for(h, page), { timeout_ms = 20000 })
                if doc then host = h; break end
            end
        end
        local d = type(doc) == 'table' and doc.data or nil
        if d == nil or d == util_null or type(d) ~= 'table' or type(d.diff) ~= 'table' then
            last = err or 'unexpected response shape'
            break
        end
        total = total or tonumber(d.total)
        for _, r in ipairs(d.diff) do
            local code, name = str(r.f12), str(r.f14)
            if code then rows[#rows + 1] = { code = code, name = name } end
        end
        if #rows >= (total or 0) or #d.diff == 0 then break end
        sched_sleep(cfg_int('NET_PACE_MS', 200))
    end
    if #rows == 0 then return nil, tostring(last or 'empty board') end
    return { board = board, count = total or #rows, rows = rows, host = host }
end

-- trends2: timestamp, open, close, high, low, lots, yuan, cumulative average.
-- Keep empty columns in place. A snapshot without a dated trade is insufficient.
function g_exports.source_em_parse_intraday(doc, code)
    local d = type(doc) == 'table' and doc.data
    if type(d) ~= 'table' or d.code ~= code or type(d.trends) ~= 'table' then
        return nil, '分时行情证券不匹配或无数据'
    end
    local q = { code = code, source = 'em_trends', pre_close = tonumber(d.preClose),
                minutes = {}, volume = 0, amount = 0 }
    for _, line in ipairs(d.trends) do
        if type(line) ~= 'string' then return nil, '无效分时行' end
        local p = fields(line)
        local date, hm = p[1]:match('^(%d%d%d%d%-%d%d%-%d%d) (%d%d:%d%d)')
        local open, price, high, low = tonumber(p[2]), tonumber(p[3]), tonumber(p[4]), tonumber(p[5])
        local volume, amount = tonumber(p[6]), tonumber(p[7])
        if not date or not volume or not amount then return nil, '缺少分时时间或成交量额' end
        if q.minutes[1] and (q.minutes[1].date ~= date or q.minutes[#q.minutes].hm >= hm) then
            return nil, '分时行情日期或顺序异常'
        end
        if volume > 0 then
            if not (open and price and high and low) then return nil, '缺少分时价格' end
            q.open, q.price = q.open or open, price
            q.high, q.low = math.max(q.high or high, high), math.min(q.low or low, low)
            q.volume, q.amount = q.volume + volume, q.amount + amount
            q.avg_price = tonumber(p[8])
            table.insert(q.minutes, { date = date, hm = hm, high = high, volume = volume })
        end
    end
    if not q.avg_price and q.volume > 0 then q.avg_price = q.amount / (100 * q.volume) end
    return q
end

function g_exports.source_em_fetch_intraday(code)
    local sec, err = source_em_security(code)
    if not sec then return nil, err end
    local url = 'https://push2.eastmoney.com/api/qt/stock/trends2/get?ndays=1&secid=' ..
        source_em_secid(sec) .. '&ut=bd1d9ddb04089700cf9c27f6f7426281' ..
        '&fields1=f1,f2,f3,f4,f5,f6,f7,f8,f9,f10,f11,f12,f13,f14,f15,f16,f17' ..
        '&fields2=f51,f52,f53,f54,f55,f56,f57,f58'
    local doc, why = net_get_json(url, { retries = 0, timeout_ms = 4000,
        headers = { Referer = 'https://quote.eastmoney.com/' } })
    if not doc then return nil, why end
    return source_em_parse_intraday(doc, code)
end
