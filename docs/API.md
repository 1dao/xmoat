# xmoat API

界面和引擎之间的契约。Web 页面、命令行和将来的手机客户端都只通过这里描述的命令访问引擎；
客户端不计算任何财务数字，只负责展示。

命令定义在 [engine/commands.lua](../engine/commands.lua)，运行中的服务可以用
`GET /api/v1/system/commands` 取到同一份列表。本文与代码不一致时，以代码为准，并修正本文。

## 三种接入方式

| 方式 | 适用 | 做法 |
|---|---|---|
| HTTP | 桌面、服务器、手机 WebView | `bin/xnet main.lua`，请求 `/api/v1/...` |
| 进程内调用 | 嵌入运行时的原生客户端 | 加载 `engine/manifest.lua` 里的模块，在协程里调用 `api_call(name, params, ctx)` |
| 命令行 | 脚本、排查 | `bin/xnet cli.lua call <命令名> key=value ...` |

三种方式得到的结果信封完全一样。手机端可以把引擎和 `main.lua` 跑在 `127.0.0.1` 上、用 WebView 加载 `web/`，
也可以直接桥接 `api_call`，完全不开端口。

## 结果信封

```json
{ "ok": true,  "data": { } }
{ "ok": false, "error": { "code": "not_fetched", "message": "600519 还没有获取过数据，先刷新" } }
```

客户端按 `error.code` 分支，把 `error.message` 展示给用户。

| code | HTTP | 含义 |
|---|---|---|
| `bad_request` | 400 | 参数缺失或不合法（股票代码格式、区间上下限颠倒等） |
| `not_found` | 404 | 没有这个命令、这只股票没有数据，或不在自选中 |
| `not_fetched` | 404 | 代码有效，但还没刷新过；调用 `stock.refresh` |
| `conflict` | 409 | 已经在自选中 |
| `upstream` | 502 | 数据源失败或返回了无法解析的内容 |
| `unavailable` | 503 | 这个功能需要配置才能用（例如没有配置大模型） |
| `internal` | 500 | 程序错误或磁盘错误，详情在日志里 |
| `unauthorized` | 401 | 仅 HTTP：设置了 `API_TOKEN` 但请求没带或带错 |

## HTTP 约定

- 参数合并顺序：JSON 请求体 → 查询字符串 → 路径参数，后者覆盖前者。所以请求体改不了 URL 指定的股票。
- 查询字符串里的数字和布尔值会自动转换；JSON 请求体里的值不做猜测，类型不对就是 `bad_request`。
- `null` 只在标注为 nullable 的参数上有效，表示"清除"。
- 设置了 `API_TOKEN` 时，每个 `/api` 请求都要带 `Authorization: Bearer <token>`。
- 设置了 `CORS_ORIGIN` 时，响应带相应的 CORS 头，`OPTIONS` 预检返回 204。
- `WECOM_CALLBACK_PATH`（默认 `/wecom/callback`）不属于 `/api`，也不走 `API_TOKEN`：企业微信不带 `Authorization`，它的凭证是签名与那把 AES 密钥。配置了 Token 和 EncodingAESKey 才有这条路由；它只回验证串，事件一律读完就丢。

## 命令

| 命令 | HTTP | 参数 | 返回 |
|---|---|---|---|
| `system.info` | `GET /api/v1/system/info` | — | 版本、数据源、DCF 假设、检查阈值、交易日历状态 |
| `system.commands` | `GET /api/v1/system/commands` | — | 全部命令及参数 |
| `watchlist.list` | `GET /api/v1/watchlist` | — | `WatchItem[]` |
| `watchlist.add` | `POST /api/v1/watchlist` | `code`，`note?`，`band?`，`position?` | `WatchEntry`（不会自动抓取） |
| `watchlist.update` | `PATCH /api/v1/watchlist/:code` | `note?`（nullable），`band?`（nullable），`position?`（nullable），`expected_position?`（nullable） | `WatchEntry` |
| `watchlist.remove` | `DELETE /api/v1/watchlist/:code` | — | `{code, removed}`（已抓取的数据保留） |
| `watchlist.refresh` | `POST /api/v1/watchlist/refresh` | — | `[{code, ok, error?}]` |
| `stock.get` | `GET /api/v1/stocks/:code` | — | `Analysis`（读已保存的数据，不联网） |
| `stock.refresh` | `POST /api/v1/stocks/:code/refresh` | — | `Analysis`（先抓取再分析） |
| `stock.valuation` | `GET /api/v1/stocks/:code/valuation` | `metric?`，`years?`，`max_points?` | `ValuationSeries` |
| `stock.reports` | `GET /api/v1/stocks/:code/reports` | `period_type?`，`limit?` | 定期报告主要指标（原始口径） |
| `stock.snapshot` | `GET /api/v1/stocks/:code/snapshot` | `source?`（`sina` 或 `tencent`） | `StockSnapshot`，只读，默认新浪失败后尝试腾讯 |
| `stock.intraday_check` | `GET /api/v1/stocks/:code/intraday/check` | `amp_days?`（5–250，默认 21） | `IntradayCheck`，只读，不推送 |
| `quote.get` | `GET /api/v1/stocks/:code/quotes` | `days?`（默认 250），`offline?` | `Quotes`；本地缓存够新就直接返回 |
| `quote.refresh` | `POST /api/v1/stocks/:code/quotes/refresh` | `full?` | `Quotes`（不含 rows）；已有缓存时只抓最后一天之后的部分 |
| `backtest.run` | `GET /api/v1/stocks/:code/backtest` | `signal?`，`percentile?`，`take_profit?`，`stop_loss?`，`horizon?`，`cooldown?`，`offline?` | `Backtest`：方向胜率、止盈止损命中率，以及同窗口的基准 |
| `market.list` | `GET /api/v1/market/list` | `limit?`，`board?`，`industry?`，`keyword?`，`include_st?` | 全市场股票列表（本地快照，不联网） |
| `strategy.prefetch` | `POST /api/v1/strategy/prefetch` | `codes?` / `universe?` / `limit?`，`bars_days?`，`price_source?` | `{total, cached, fetched, recovered, failed, coverage_pct?, ms}`。非空在线预取及选股结果的 `fetch.coverage_pct` 为 100 × (cached + fetched) / total，含换源成功，表示行情覆盖率。 |
| `backtest.sweep` | `GET /api/v1/stocks/:code/backtest/sweep` | `horizon?`，`ma_days?`，`above_pct?`，`flat_max?`，`objective?`，`min_entries?`，`max_worst?` … | `Sweep`：一只股票上的参数网格 |
| `strategy.sweep` | `GET /api/v1/strategy/sweep` | 同上，外加 `codes?` / `universe?` / `limit?` 与筛选条件 | `Sweep`：一组股票合在一起拟合 |
| `strategy.attribute` | `GET /api/v1/strategy/attribute` | 同 scan，外加 `horizon?`，`min_signals?`，`group?` | 按行业/板块/地域分组，每组与自己的基准比 |
| `groups.regions` | `GET /api/v1/groups/regions` | `refresh?`，`offline?` | 地域归属（31 个地域板块，约 5500 只），缓存 30 天 |
| `strategy.scan` | `GET /api/v1/strategy/scan` | `rule?`，`ma_days?` 或 `ma_weeks?`，`flat_lookback?` 或 `flat_weeks?`，`above_pct?`，`flat_max?`，`days?`，`cooldown?`，`record?`，`codes?` / `universe?` / `limit?` | `Scan`：最近 `days` 个交易日里首次突破的股票 |
| `strategy.rules` | `GET /api/v1/strategy/rules` | — | `Rule[]`：内置规则及其参数，默认值来自配置 |
| `policy.list` | `GET /api/v1/policy` | — | `PolicyWatch` 规则 5 本地历史，读取不会触发采集或推送 |
| `rotation.history` | `GET /api/v1/rotation/history` | `rule=gainers`（3）或 `low_pe`（4） | 从最近 500 条全局提醒提取每次入选，按提醒倒序。 `items` 含原候选字段、signal_date、industry、rank、last_date、last_close、since_signal_pct、returns。以缓存前复权信号日收盘为基准，returns 的 1/3/5/20 为后续交易日累计涨跌幅（%），latest 为截至缓存末日涨跌幅。缺基准或未到期则缺值。averages、counts 按各固定期限统计有效样本的等权均值及次数。 |
| `rotation.rules` | `GET /api/v1/rotation/rules` | — | `RotationRules`：规则 3、4 的说明，不触发扫描或推送 |
| `subnew.scan` | `GET /api/v1/subnew/scan` | `list_window?`，`drop?`，`days?`，`record?`，`codes?` / `universe?` / `limit?` | `SubnewScan`：上市 `list_window` 个交易日内、相对首日开盘价跌了 `drop%` 以上的股票 |
| `subnew.backtest` | `GET /api/v1/subnew/backtest` | `list_window?`（逗号分隔），`drop?`（逗号分隔），`horizon?`，`cooldown?`，`objective?`，`min_entries?`，`codes?` / `universe?` / `limit?` | `Sweep`：网格回测（上市天数 × 跌幅），和"买同一批次新股但不要求它跌"的基准比 |
| `signals.list` | `GET /api/v1/signals` | `days?`（默认 30，次新股按确认日，其余按信号日），`limit?`（默认 500），`rule?`（breakout/subnew；不给就混在一起），`first_only?`（默认 false，启用后在日期窗口内按规则和股票取最早加入记录，按加入序号倒序，再应用 limit，total 为分组后总数） | `SignalList`：内置规则的信号记录与之后的涨幅 |
| `signals.run` | `POST /api/v1/signals/run` | `rule?`（不给就每条规则都跑） | `{added, rules: {[rule]: RunSummary}, problems?}`：按默认参数把全市场跑一遍、记下新发现的并推送；收盘后的检查也做这件事 |
| `review.daily` | `GET /api/v1/review` | `offline?`，`force?`，`top?`（默认 5） | `Review`：大盘、结构、自选三段 |
| `review.sectors` | `GET /api/v1/review/sectors` | `kind?`（industry/concept），`offline?`，`force?` | 板块涨跌表；缓存 `REVIEW_SECTOR_TTL_MIN` 分钟 |
| `alerts.list` | `GET /api/v1/alerts` | `code?`，`limit?`（1–500），`after_seq?` | `Alert[]`，新的在前 |
| `alerts.run` | `POST /api/v1/alerts/run` | — | `RunResult`：刷新全部自选、记录变化并推送，和定时检查相同 |
| `notify.channels` | `GET /api/v1/notify/channels` | — | `{kind, name}[]`，不含任何密钥 |
| `notify.test` | `POST /api/v1/notify/test` | — | `PushResult[]`；没有配置渠道时为 `bad_request` |
| `schedule.status` | `GET /api/v1/schedule` | — | `ScheduleStatus` |
| `commodity.list` | `GET /api/v1/commodities` | — | `CommodityList`：每个监控项的规则、最新价、均线和所处的一侧 |
| `commodity.search` | `GET /api/v1/commodities/search` | `q` | `{secid, code, name, kind, exchange}[]`：东方财富里的期货、现货、外汇（不含股票），主力连续合约在前 |
| `commodity.catalog` | `GET /api/v1/commodities/catalog` | — | `{spot: DxItem[], contract: DxItem[], errors?}`：DRAMeXchange 今天列出的条目 |
| `commodity.add` | `POST /api/v1/commodities` | `source`（em / dx_spot / dx_contract），`ref`，`name?`，`note?`，`ma_days?`，`band_pct?` | `Commodity` 加 `rows`、`fetch_error?`：加入并立即取一次价格作为基准，不推送 |
| `commodity.get` | `GET /api/v1/commodities/:id` | `days?` | `Commodity` 加 `rows`（由旧到新）与 `total_rows` |
| `commodity.update` | `PATCH /api/v1/commodities/:id` | `name?`、`note?`（nullable），`ma_days?`，`band_pct?`，`enabled?` | `Commodity`；改了 `ma_days` 或 `band_pct` 会重新取基准 |
| `commodity.remove` | `DELETE /api/v1/commodities/:id` | — | `{removed}`；连同它记下的价格序列一起删除 |
| `commodity.refresh` | `POST /api/v1/commodities/:id/refresh` | — | `Commodity`：现在取这一项并判断，有转向就记录并推送 |
| `commodity.run` | `POST /api/v1/commodities/run` | — | `CommodityRun`：现在检查每一项（不看开市时间和缓存），有转向就推送 |
| `market.status` | `GET /api/v1/market` | — | `MarketStatus` |
| `market.refresh` | `POST /api/v1/market/refresh` | — | `MarketStatus`（抓取全市场快照，约 15 次请求） |
| `market.screen` | `GET /api/v1/market/screen` | 见下 | `ScreenResult` |
| `llm.status` | `GET /api/v1/llm` | — | `{enabled, provider?, model?, hint?}`，不含密钥 |
| `insight.get` | `GET /api/v1/stocks/:code/insight` | — | `Insight`（已保存的，不联网）；没有则 `not_found` |
| `insight.generate` | `POST /api/v1/stocks/:code/insight` | — | `Insight`（调用大模型，会产生费用） |
| `insight.ask` | `POST /api/v1/stocks/:code/ask` | `question`（≤500 字），`history?` | `{answer, unverified, provider, model, usage, news}` |

**行情是怎么缓存的。** 日线（前复权）抓一次就留在本地，之后只补最后一天之后的部分：
`quote.get` 先看缓存，够新（`QUOTE_TTL_MIN`，默认 3 小时）就直接返回，不够新才联网补齐，
`offline=true` 则只读缓存。前复权序列会被分红和送转改写，所以增量抓取会多要十天作为重叠段，
重叠的那几天收盘价对不上就说明复权变了，整段重抓。`:code` 也可以是 `idx:000001` 这样的指数。

**提醒是怎么产生的。** 每次刷新一只自选股（手动、`watchlist.refresh`、`alerts.run` 或定时检查），
引擎都会比较刷新前后的数据并记录变化；`stock.refresh` 和 `watchlist.refresh` 在返回后于后台推送，
`alerts.run` 等推送完成再返回。轮询新提醒的客户端可以记住最大的 `seq`，下次带 `after_seq` 调用 `alerts.list`。

`code` 接受 `600519`、`SH600519`、`600519.SH`，只支持 A 股个股。

首次刷新一只股票会拉取全部历史（约 100 期报告、近 9 年每日估值），数据源繁忙时可能要一分钟；
之后的刷新是增量的。

## 数据结构

以下用 TypeScript 记法描述；`?` 表示可能缺失，`| null` 表示可能是 JSON null。
数字一律是原始值：百分比字段写 `15.2` 表示 15.2%，金额单位是元。

### WatchEntry / WatchItem

```ts
type Band = { metric: 'pe_ttm' | 'pb' | 'ps_ttm' | 'pcf_ttm', low?: number, high?: number }

type Position = {                           // 持仓；设置后才推送点位与技术面提醒
  shares?: number, cost?: number,           // 都可省：空对象就表示「我持有，细节不填」
  since: string,                            // UTC YYYY-MM-DDTHH:MM:SSZ；写入可省，默认当前时间；更新不传则保留
}

type WatchEntry = { code: string, added_at: string, note?: string, band?: Band, position?: Position }

type WatchItem = WatchEntry & {
  returns?: { '1'?: number, '3'?: number, '5'?: number, '20'?: number, latest?: number },
  returns_date?: string, added_date?: string, // 最新行情日、计算基准日
  // 以北京时间加入日期当日或此前最近交易日收盘为基准，之后第1/3/5/20个交易日累计涨幅（%）。
  // 读取本地前复权行情计算；未到期或缺少基准行情时字段缺省。
  summary?: {                 // 缺失表示还没抓取过
    name: string, industry?: string, template: Template,
    fetched_at: string, latest_report?: LatestReport,
    date?: string, close?: number, market_cap?: number,
    dividend_yield?: number,  // 近 12 个月，%
    pe_ttm?: { value?: number, percentile_all?: number, percentile_y5?: number },
    pb?:     { value?: number, percentile_all?: number, percentile_y5?: number },
    band?: BandResult,
    position?: Position & { profit_pct?: number, market_value?: number, profit?: number },
    warnings: number,         // 检查清单里 warn 的个数
  }
}
```

持仓沿用自选条目的 `position`：添加或更新时可传 `{cost, shares?, since?}`，`cost` 必须大于 0。
PATCH 可附带 `expected_position`（上次读取的持仓或 null），服务端比较 cost、shares、since，若已变化则返回 conflict，不写入。省略时保留原有更新语义。
传 `position: null` 只删除持仓，不移出自选。Web 的“持仓”页默认填本地当前时间，保存时转换为 UTC；
默认价格取 `quote.get` 最近可用日线收盘价（非实时成交价），可手动覆盖；无法获取行情时须手动填写。

### Analysis

`schema` 在已有字段含义改变时加一；只增加字段不改 `schema`。

```ts
type Template = 'general' | 'bank' | 'insurance' | 'broker' | 'other'

type Analysis = {
  schema: 1,
  code: string, market: 'SH' | 'SZ' | 'BJ', name: string, industry?: string,
  template: Template,
  fetched_at: string,                       // ISO 8601 UTC
  latest_report?: LatestReport,
  valuation?: Valuation,
  quality: Quality,
  business?: Business,
  technical?: Technical,                     // 有日线缓存时才有；没有缓存就整块缺席
  levels: Levels,                           // 规则算出的买入/止损/目标；算不出时只有 note
  dividends: Dividends,
  checks: Check[],
  watch?: {
    note?: string, added_at: string, band?: Band,
    position?: Position & {                 // 以下三项由引擎按最新收盘价算出
      profit_pct?: number, profit?: number, market_value?: number,
    },
  },                                        // 不在自选中则缺失
  notes: string[],                          // 需要展示给用户的说明，如模板限制
  sources: { name: string, dataset: string, item: string, fetched_at: string }[],
}

type LatestReport = { period: string, period_type: 'Q1' | 'H1' | 'Q3' | 'FY', name?: string, notice_date?: string }
```

### Valuation

```ts
type Valuation = {
  date: string, close: number, market_cap?: number, shares?: number,
  metrics: {
    key: 'pe_ttm' | 'pb' | 'ps_ttm' | 'pcf_ttm', label: string, value?: number,
    all?: Percentile, all_note?: string,    // 全部历史；算不出时 note 说明原因
    y5?: Percentile,  y5_note?: string,     // 近 5 年
  }[],
  extras: {                                 // 没有每日历史、因而没有分位的指标
    key: string, label: string, value: number,
    basis: string, note?: string,
  }[],                                      // 目前只有保险公司的 P/EV
  dividend: {
    dps_ttm: number, yield_ttm?: number,    // 按除息日统计的近 12 个月
    from: string, to: string,
    events: { ex_date: string, dps: number, period: string }[],
  },
  reverse_dcf: {
    implied_growth: number,                 // %
    bound?: 'below' | 'above',              // 超出求解范围 -50%..100%
    discount_rate: number, terminal_growth: number, years: number,
    earnings: number, market_cap: number,
    earnings_label: string, earnings_basis: string, note: string,
  } | { error: string },
  band?: BandResult,
}

type Percentile = { percentile: number, n: number, from: string, to: string, min: number, median: number, max: number }

type BandResult = { metric: string, low?: number, high?: number, value: number, position: 'below' | 'inside' | 'above' }
```

### Levels

口径见 [METRICS.md](METRICS.md#点位买入--止损--目标)。**这些不是建议**，是两个锚点的算术：
估值锚（这只股票自己的历史分位，或你设的合理区间）和技术锚（现价下方最近的支撑）。
客户端应当把 `basis` 和 `notes` 一起显示——脱离依据的价格没有意义。

```ts
type Levels = {
  metric: 'pe_ttm' | 'pb' | 'ps_ttm' | 'pcf_ttm',
  metric_label: string, metric_now: number,
  date: string, close: number,
  source: 'band' | 'history',               // 锚是你设的区间，还是历史分位
  window: { from: string, to: string, n: number, percentile: number, median: number },
  buy?: {
    low?: number, high: number,             // low 缺席表示「high 以下」
    metric_low?: number, metric_high: number,
    basis: string,
  },
  target?: { price: number, metric_value: number, upside: number, basis: string },
  stop?: {
    price: number, support: number, support_label: string,
    buffer: number, downside: number, basis: string,
  },
  reward_risk?: number,                     // (目标 − 现价) / (现价 − 止损)
  notes: string[],
  note?: string,                            // 整块算不出时的原因，此时其余字段缺席
}
```

### Technical

口径见 [METRICS.md](METRICS.md#技术面)。整块来自本地日线缓存（`quote.*`），
所以一只从未抓过行情的股票没有这一块；抓到的天数不够（少于 20 个交易日）时只有 `note`。

```ts
type Technical = {
  as_of: string,                            // 最后一个交易日
  fetched_at?: string,                      // 这份行情缓存是什么时候抓的
  days: number,                             // 参与计算的交易日数
  close: number, change_pct?: number,
  ma: { [period: string]: number },         // '5' | '10' | '20' | '60' | '120' | '250'
  bias: { [period: string]: number },       // '6' | '12' | '24' | '60'，%
  trend: {
    alignment: 'bull' | 'bear' | 'none',    // 多头排列 / 空头排列 / 未形成
    above_ma: number, ma_count: number,     // 收盘价站上了几条 / 一共有几条
  },
  range_250: Range, range_60: Range,
  volume_ratio?: number,                    // 5 日均量 / 60 日均量
  chips?: {                                 // 筹码分布，估算模型
    days: number, decay: number,
    avg_cost: number, profit_ratio?: number,          // 平均成本；获利比例 %
    low_90: number, high_90: number, concentration_90?: number,
    low_70: number, high_70: number, concentration_70?: number,
  },
  chips_note?: string,                      // 算不出筹码时的原因（如指数没有换手率）
  note?: string,                            // 整块算不出时的原因
}

type Range = {
  days: number, high: number, low: number,
  position?: number,                        // 收盘价在区间里的百分位，0 最低 100 最高
  from_high?: number,                       // 相对最高价的涨跌幅 %，负数是离高点的距离
}
```

### Quality

```ts
type Quality = {
  template: Template,
  periods: string[],                        // 年报报告期，旧 → 新，最多 10 个
  notice_dates: (string | null)[],
  series: { key: string, label: string, unit: Unit, digits?: number, values: (number | null)[] }[],  // 与 periods 对齐
  summary: { key: string, label: string, unit: Unit, digits?: number, value?: number, basis?: string }[],
}
// digits：展示时建议保留的小数位（如不良率为 2），缺失时由客户端按单位决定
type Unit = '%' | 'pt' | 'x' | 'CNY'
```

### Business

```ts
type Segment = {
  name: string, revenue?: number,
  revenue_share?: number,                   // 占主营收入的百分比
  gross_margin?: number,
  share_change?: number,                    // 相对上一年的百分点变化，由引擎计算
}

type Business = {
  scope?: string,                           // 工商登记的经营范围
  period?: string,                          // 取最近一个年报；中报口径有季节性，不用
  previous_period?: string,                 // 占比变化的对比期
  by: { product: Segment[], region: Segment[], industry: Segment[] },
  review?: { period: string, chars: number },   // 管理层经营评述的元信息，正文不在分析对象里
  reviews: string[],                        // 已保存的经营评述报告期
}
```

### Dividends 与 Check

```ts
type Dividends = {
  consecutive_years: number,                // 从最近一个年报年度往回数
  latest_fy?: number,
  years: { year: number, dps: number, eps?: number, payout_ratio?: number }[],   // 新 → 旧
  pending: { period: string, progress?: string, plan?: string, dps: number }[],  // 已宣布未除息
}

type Check = {
  key: string, title: string,
  status: 'pass' | 'warn' | 'na',           // na = 数据不足，不等于通过
  detail: string,                           // 带数字和报告期的一句话
  value?: number, values?: object, threshold?: number, period?: string,
}
```

### Backtest

口径见 [METRICS.md](METRICS.md#回测验证)。回放的是引擎自己的规则信号，不是模型的话；
每个信号在每一天只用当天之前的数据判断。`baseline` 是同一段窗口里「随便哪天买」的同样统计，
客户端必须把它和信号的数字并排显示——单独一个胜率是读不出意思的。

```ts
type Backtest = {
  code: string, name?: string, template: Template,
  signal: 'value' | 'trend' | 'value_trend' | 'band',
  signal_note: string,
  metric?: string, percentile?: number,
  entries: number,                          // 触发次数
  tested: number,                           // 可判定的交易日数
  cooldown: number,                         // 两次信号之间的最小间隔（交易日）
  from?: string, to?: string,               // 第一次与最后一次触发
  price_from?: string, price_to?: string,   // 行情缓存覆盖的区间
  horizons: Horizon[],
  barrier: Barrier,
  baseline: { n: number, from?: string, horizons: Horizon[], barrier: Barrier },
  dates: { date: string, close?: number, value?: number, threshold?: number }[],  // 最近 20 次
  notes: string[],
  note?: string,                            // 一次都没触发时的说明，此时统计缺席
}

type Horizon = {
  days: number, n: number,                  // n 是有足够后续数据的次数
  win_rate?: number, avg?: number, median?: number, best?: number, worst?: number,   // 均为 %
}

type Barrier = {
  take_profit: number, stop_loss: number, horizon: number,   // %，%，交易日
  n: number, hit_tp: number, hit_sl: number, neither: number,
  both_same_day: number,                    // 同一天两边都触及，按止损计
  win_rate?: number,                        // hit_tp / (hit_tp + hit_sl)
  tp_rate?: number, sl_rate?: number,       // 占全部信号的比例
  avg_days_tp?: number, avg_days_sl?: number,
}
```

### Sweep 与 Scan

口径见 [METRICS.md](METRICS.md#横盘之后上穿均线)。`Sweep` 是参数网格，`Scan` 是「现在谁在发信号」。
两者都可以指定股票范围：`codes`（逗号分隔）优先，其次 `universe=screen`（用全市场快照按 `roe_min` 等条件筛），
默认是自选。

```ts
type SweepRow = {
  ma_days: number, above_pct: number,
  flat_max: number,                         // 横盘振幅上限 %：横盘期最高价比最低价高出不超过多少
  entries: number, stocks?: number,         // stocks 仅多股票拟合：几只股票出过信号
  n: number,                                // 有完整持有期的次数
  win_rate?: number, avg?: number, median?: number, best?: number, worst?: number,  // %
  hit_tp: number, hit_sl: number, barrier_win_rate?: number,
}

type Sweep = {
  code?: string, name?: string,             // 单只股票时
  universe?: 'codes' | 'screen' | 'watchlist' | 'market', stocks?: number,   // 多只股票时
  signal: 'breakout' | 'subnew', signal_note?: string,
  from?: string, to?: string, days?: number, // 多只股票时 from 是最早那只的起始日，别当成样本长度
  span?: {                                  // 多只股票时：一只典型的股票贡献了多长的日线
    median_days: number,                    // 每只日线天数的中位数
    typical_from: string,                   // 多数股票从哪天起
    earliest_from: string, to: string,
  },
  horizon: number, objective: 'median' | 'avg' | 'win_rate',
  flat_lookback?: number, min_day_gain?: number, cooldown: number,   // subnew.backtest 只有 cooldown
  truncated?: number,                       // subnew.backtest 独有：日线被 QUOTE_MAX_DAYS 截断、排除在外的只数
  require_: { min_entries: number, min_win_rate?: number, max_worst?: number, max_sl?: number },
  grid: SweepRow[],                         // 整张表，按参数排序（subnew.backtest 的行是 list_window × drop_pct）
  ranked: SweepRow[],                       // 满足约束的前 10 名
  best?: SweepRow,
  neighbours?: { n: number, mean?: number, worst?: number, cells: SweepRow[] },   // subnew.backtest 没有
  baseline: { n: number, win_rate?: number, avg?: number, median?: number, worst?: number },
  fetch?: { total: number, cached: number, fetched: number, recovered: number, ms?: number, failed: {code, error}[] },
  notes: string[],
}

type MarketList = {
  trade_date: string, fetched_at: string,
  matched: number,                          // 符合条件的总数
  count: number,                            // 这次返回了多少
  rows: { code: string, name: string, industry?: string,
          board: 'main' | 'gem' | 'star' | 'bj' | 'other',
          st?: true, close?: number, market_cap?: number }[],
}

type PolicyWatch = {
  queued: number, last_grade?: string,
  daily?: { date: string, batches: number, parsed: number, matched: number, body: number, graded: number },
  grades: { S: number, A: number, B: number, C: number },
  delivery: { sent: number, pending: number, failed: number, skipped: number },
  sources: { name: string, checked: string, parsed: number, error?: string, fallback?: boolean }[],
  stats?: { parsed: number, duplicate: number, expired: number, excluded: number,
    unmatched: number, matched: number, body: number, body_errors: number, body_deferred: number },
  enabled: boolean, filters: string, last_check?: string, warning?: string,
  items: { id: string, title: string, url: string, source: string,
    date: string, first_seen: string, signal_day: string, market_day: string,
    confirmed_at?: string, track_from?: string,
    body_targets?: Record<string, {reason: string, indirect: boolean}>,
    grade: 'S' | 'A' | 'B' | 'C',
    hits: { industry: string, grade: 'S' | 'A' | 'B' | 'C', reason: string,
      count: number, coverage: number, last?: string, c1?: boolean, hot: boolean,
      change_pct: number, skipped?: number, rank?: number, r2?: number, r5?: number,
      gainers?: PolicyStock[], low_pe?: PolicyStock[] }[] }[],
}
type PolicyStock = { code: string, name: string, change_pct: number, pe_ttm: number,
                     ma20_bias_pct: number, turnover: number }
// stats 为最近批次（重试只统计失败来源），grades 为已保存记录，delivery 仅统计现存政策提醒日志。
// date 为来源发布日期，first_seen 和 last_check 为北京时间。signal_day 为评级日期，09:30 起确认时以 track_from 限制跟踪起始日，
// market_day 为计算信号所用的收盘日期。行业 rank、r2、r5 见 METRICS，尚未观测时省略。
// count 是近 20 日 A/B 命中日数，coverage 是其中有效日数，last 为最近命中日。

type RotationRules = {
  gainers: { summary: string, ranking: string }, // 规则 3
  low_pe: { summary: string, ranking: string },  // 规则 4
  signals: { label: string, text: string }[],    // A、B、C1
  coverage: string, filters: string, selection: string, basis: string,
}

type Rule = {
  id: 'breakout',                           // strategy.scan 的 rule
  version: number,                          // 规则定义的版本；客户端存下的参数版本不同就作废
  title: string, summary: string,
  basis: string,                            // 默认值是怎么来的，回测结果如实写着
  fields: {                                 // 原样作为 strategy.scan 的参数
    name: string, label: string,
    type?: 'boolean',                       // 开关（month_up、bull_only）；不写就是数字
    unit?: string,
    default: number | boolean,              // 当前配置；按周说的窗口可能是 8.4 这样的小数
    min?: number, max?: number, step?: number,
  }[],
}

type Scan = {
  universe: string, checked: number, days: number,
  params: { ma_days: number, above_pct: number, flat_max: number,
            flat_lookback: number, min_day_gain: number,
            cooldown: number,                 // 两次信号至少隔几个交易日；默认即只看突破第一天
            ma_weeks: number, flat_weeks: number },   // 同两个窗口，按周（一周 5 个交易日）
  configured: boolean,                      // 参数就是内置默认（只有这样的结果会被记录）
  regime: { index: string, date?: string,   // 大盘（REVIEW_REGIME_INDEX）最新一天的状态
            state: 'bull' | 'bear' | 'range' | 'unknown' },
  recorded?: { added: number, held: number,     // 带 record 且 universe=market 时；held：因大盘不推送的
               pushing?: boolean, note?: string },
  hits: {
    code: string, name?: string, industry?: string,
    date: string, close: number, ma: number, // 信号日（突破第一天）与当天收盘
    above: number,                          // 高出均线 %
    width: number,                          // 横盘振幅：这段横盘里最高价比最低价高出 %
    box_high: number,                       // 横盘区间的顶
    day_gain?: number, bars_ago: number,    // 距今几个交易日
    last_date: string, last_close: number,  // 最新一根 K 线
    regime: 'bull' | 'bear' | 'range' | 'unknown',   // 信号日大盘的状态
    held?: true,                            // bull_only 开着而那天不是多头：列出、记录，不推送
    month_ma10?: number,                    // month_up 开着时：信号日个股的 10 月均线
    since_pct?: number,                     // 信号日以来涨了多少 %
    pe_ttm?: number, pb?: number, roe?: number, market_cap?: number,
  }[],                                      // 每只股票只留最近的一次
  skipped: { code: string, reason: string }[],
  fetch?: { total: number, cached: number, fetched: number, recovered: number, ms?: number, failed: {code, error}[] },
  note: string,
}
```

`fetch` 里，已经够新的缓存不论是哪个来源填的都算「本地」：扫描用通达信，
也不会把自选股那份带换手率的东方财富日线换掉。

股票和指数日线在通达信与东方财富之间双向回退，每个来源最多尝试一轮。切换来源时按新来源独立建立前复权序列。
批量预取先并行请求通达信，再串行请求东方财富补缺。`recovered` 是 `fetched` 中换源成功的数量。
两个日线源均失败后，股票、指数和批量预取依次尝试新浪、腾讯收盘快照。按交易日历确定目标日（默认北京时间 15:10 后可补当天），
要求快照为目标日 15:00 或之后，且昨收与缓存中上一交易日收盘一致。快照只能追加或替换目标日，不能补多日缺口或用于强制重建。
下次恢复日线源时会整段重取。`failed` 包含所有可用来源均未能更新、超时或保存失败的股票。在线扫描及回测跳过这些股票，保留缓存供 `offline=true` 使用。
同一次 `signals.run` 或每日检查中，两条规则对相同股票池共享预取结果，统计数只计一次。
只要发生换源或最终失败，即使没有新信号，记录信号的扫描也会通过已配置渠道汇总提醒。
普通查询和独立预取只返回结果，不主动推送。

```ts
type SubnewScan = {
  universe: string, checked: number,
  params: { list_window: number, drop_pct: number, list_weeks: number, days?: number },
  configured: boolean,                      // 参数就是内置默认（只有这样的结果会被记录）
  recorded?: { added: number, held: number,     // 带 record 且 universe=market 时
               pushing?: boolean, note?: string },
  events?: {                                // 只在给了 days 时有：最近 days 个交易日内
    code: string, name?: string, industry?: string,   // 第一次跌破那条线的，每只最多一条
    date: string, close: number,            // 信号日与当天收盘
    age: number,                            // 信号日时上市了多少个交易日
    first_open: number, line: number, drop_pct: number,
    bars_ago: number,                       // 距今几个交易日
    last_date: string, last_close: number,
    pe_ttm?: number, pb?: number, roe?: number, market_cap?: number,
  }[],
  hits: {
    code: string, name?: string, industry?: string,
    list_date: string, last_date: string, days_listed: number,  // 上市以来的交易日数
    first_open: number,                     // 首日开盘价（前复权）
    last_close: number, line: number,       // 最新收盘，和跌幅门槛对应的价格
    drop_pct: number,                       // 相对首日开盘价，负数
    low_pct?: number,                       // 上市以来最低价相对首日开盘价，负数
    pe_ttm?: number, pb?: number, roe?: number, market_cap?: number,
  }[],                                      // 跌得最多的在前
  skipped: { code: string, reason: string }[],
  fetch?: { total: number, cached: number, fetched: number, recovered: number, ms?: number, failed: {code, error}[] },
  note: string,
}
```

`subnew.scan` 只看还没被 `QUOTE_MAX_DAYS` 截断的日线：一只上市已久的股票，缓存里第一天
不是它的上市日，这样的股票被跳过，不算在 `hits` 或 `skipped` 里，只出现在 `checked` 的计数里。
`hits` 展示当前超跌且年报盈利的候选。新版 `events` 只保留确认通过的信号，`days` 按确认日计算。
首次收盘跌至首日开盘价的 40% 或以下为 T。若 T 日已有合格年报，保留次一交易日确认机会，即使次日反弹也可确认。
未通过时，在上市窗口内且收盘仍在阈值内逐日重试，允许确认当日新公告的年报。归母净利润须为正，ROE 不得为负，缺失 ROE 允许。
默认沪深 300 在个股确认日及前一交易日收盘均须为正，且不下跌或确认日为震荡市（via_range）。SUBNEW_ALLOW_RANGE=0 取消震荡例外，SUBNEW_MARKET_CONFIRM=0 跳过指数检查，仍须等到次日收盘。
每轮跌破只确认一次，回到线上取消等待。两次确认至少间隔 SUBNEW_COOLDOWN 个交易日，冷却期间再次跌破可等到期后确认。
事件 date、记录 signal_date 和去重键沿用跌破日。days 回溯、记录保留及排序按 confirm_date。params.entry_delay 为最短延迟，事件及记录 entry_delay 为跌破到模拟买入的实际交易日数。

规则 1 候选和确认事件按年报 ROE 降序排列，缺失排最后。信号记录通过 `rule=subnew&sort=roe` 在分页前按同一方式排序，省略排序参数沿用时间顺序。候选、事件和记录的 `roe_hint` 为 ROE 分档提示。历史补录缺失 ROE 时仅使用报告期与公告日均一致的市场快照补显。

网页自选页分为手动自选、内置规则1（次新股）、内置规则2（横盘周线突破）。
两个规则模块按规则读取本信号记录，同股按保留期内首次加入展示，再次命中不重置基准；
每日检查命中的新信号自动出现，不修改手动自选列表。模块沿用 `SIGNALS_KEEP_DAYS` 的保留期。
周期涨幅使用同一前复权序列，周/月按 5/20 个交易日；最新行情日不是今天时，页面显示实际日期。

```ts
type SignalList = {
  // 本次返回的 items 剔除北交所后逐列等权平均（%），未到期或缺失不计，无样本省略该列。
  averages: { since_signal_pct?: number, '1'?: number, '3'?: number, '5'?: number },
  rule?: 'breakout' | 'subnew',             // 给了 rule 才有；不给就是各规则混在一起
  title?: string, days: number,
  total: number, count: number,             // 这段时间里一共几条；这次返回了几条
  daily: boolean,                           // 收盘后的检查会不会自动跑（SIGNALS_DAILY，所有规则共用）
  last_run?: RunSummary | { [rule: string]: RunSummary },   // 给了 rule 是那一条的，不给是每条一份
  items: {
    rule: 'breakout' | 'subnew',            // 哪条规则找到的
    code: string, name?: string, industry?: string,
    signal_date: string, signal_close: number,   // 信号第一天
    added_at: string, added_close: number,       // 记下来的时间，以及当时的最新收盘
    last_date: string, last_close: number,       // 每次扫描顺手更新（哪条规则扫的都算）
    since_signal_pct?: number, since_added_pct?: number,   // 按同一前复权序列的信号日、加入日收盘计算，缺少对应基准时省略
    returns?: { '1'?: number, '3'?: number, '5'?: number, '20'?: number, latest?: number },
    // 加入日为第0日，之后第1/3/5/20个交易日的累计涨幅（百分数）；未到期缺省。
    // 全部使用同一前复权序列中加入日收盘价为基准，latest 为截至最新交易日涨幅。
    // breakout 的字段：
    ma?: number, above?: number, width?: number, day_gain?: number,
    regime?: string,                        // 信号日大盘的状态
    // subnew def=3 的 returns 按确认后下一交易日开盘，买入日算第 1 日，未买入时为空。
    // def=1 历史记录继续按加入日收盘。since_added_pct 始终按加入日收盘。
    entry_delay?: number, confirm_date?: string, market_confirm?: boolean,
    entry_date?: string, entry_open?: number, np_parent?: number, notice_date?: string, report_period?: string,
    // subnew 的字段：
    age?: number, first_open?: number, line?: number, drop_pct?: number,
    pe_ttm?: number, pb?: number, roe?: number, market_cap?: number,
    pushed: boolean | 'skipped' | 'failed' | 'held',   // held：大盘不在多头，按设置不推送
  }[],                                      // 新的在前
}

type RunSummary = { at: string, source: 'daily' | 'web' | 'manual', checked: number,
                    found: number, added: number, held: number, days: number, regime?: string }
```

一次推送把每条规则各自的新发现分段列出（每段最多 `SIGNALS_PUSH_MAX` 只，按 ROE），
免责声明每次推送只说一次。收盘后的检查按 engine/signals.lua 里 `RULES` 的顺序逐条跑，
一条规则失败只是少一段，其余照跑。

### Review

三段式复盘，口径见 [METRICS.md](METRICS.md#复盘与-regime)。指数来自日线缓存（和个股同一套缓存规则），
板块表单独缓存；`offline=true` 时两者都只读本地。

```ts
type Review = {
  generated_at: string, as_of?: string,     // as_of 是指数最后一个交易日
  market: {
    indexes: {
      code: string, name?: string, date: string,
      close: number, change_pct?: number,
      ma20?: number, ma60?: number, ma250?: number,
      position_250?: number, from_high?: number, volume_ratio?: number,
      error?: string,                       // 这次没取到行情，这一行是缓存里 date 那天的
    }[],
    regime_index: string,
    regime: {
      state: 'bull' | 'bear' | 'range' | 'unknown',
      close?: number, ma20?: number, ma60?: number, ma250?: number,
      ma250_slope?: number,                 // MA250 近 60 个交易日的变化 %
      drawdown?: number, volatility?: number,   // 距 250 日高点 %；近 20 日年化波动 %
      reasons: string[],                    // 这个判断是怎么来的
    },
    stance: { position: string, text: string, note: string },   // 机械映射，不是建议
  },
  structure: {
    fetched_at?: string, source?: string, sector_count?: number,
    breadth?: { up: number, down: number, flat: number, total: number, ratio?: number },
    leaders?: Sector[], laggards?: Sector[],
    note?: string,                          // 没有板块行情时的原因
  },
  watchlist: {
    count: number,
    rows: {
      code: string, name?: string, date?: string,
      close?: number, change_pct?: number,
      percentile?: number,                  // 锚指标的全历史分位
      warnings: number,
      flags: string[],                      // 已进入买入区间 / 跌破止损价 / 达到目标价
    }[],
  },
}

type Sector = {
  code: string, name: string,
  index?: number, change_pct?: number,
  up?: number, down?: number,               // 该板块内涨跌家数
  leader?: string, leader_change?: number,
  laggard?: string, laggard_change?: number,
}
```

### Alert、RunResult、ScheduleStatus

```ts
type Alert = {
  id: string,                               // 由股票和变化内容决定，同一变化只记一次
  seq: number,                              // 单调递增，用于 after_seq 轮询
  code: string, name: string,
  kind: 'report' | 'dividend' | 'band' | 'percentile' | 'check' | 'level' | 'trend' | 'commodity' | 'intraday_t' | 'intraday_data' | 'rotation' | 'policy',
  grade?: 'S' | 'A' | 'B', // policy 提醒，完整名单由 policy.list 返回
  // rotation 为收盘后的行业汇总，code='rotation'，date 为信号日。通过无 code 过滤的 alerts.list 获取。
  pe_date?: string, // rotation 的 PE_TTM 快照日期，新版名单只使用信号日数据，旧记录可能使用历史快照
  candidate_rules?: boolean, // true 表示已应用规则 3、4 的共同过滤，旧记录没有此字段
  skipped?: number, // 因数据不足跳过的候选股数
  grouping?: { days: number, threshold: number, relative: boolean, cap: number,
               groups: number, unknown: number, shown: number, concentrated: boolean },
  hits?: { industry: string, rule: 'A' | 'B' | 'A+B' | 'C1', c1?: boolean, latent_count?: number, latent_last?: string, change_pct: number, amount_pct: number, stocks: number,
           c2?: { first: string, gap: number }, // 完整20日内今日恰好第二次命中 A/B，首次日期至 latent_last 相隔 2–7 个交易日。仅观察。
           // c1=true 表示首次异动，同时命中 A/B 时保留原 rule，只生成一份规则 3、4 名单。
           // 全市场和行业六日覆盖均 ≥95%，行业至少 10 只。前五日成交额变异系数 ≤20%，
           // 昨日增幅 <10%，今日增幅 ≥50%，成交额市场占比相对增长 ≥30%，上涨家数增加。
           // 两日行业单日涨幅中位数均未进前十，今日绝对值 ≤2%。下列涨幅仍为三日口径。
           // 编号从 1 开始，仅在本次提醒内有效。组首不带 correlation，未分组行业没有组字段。
           // folded 仅折叠推送中的候选名单，结构化数据仍保留。
           group_id?: number, group_leader?: string, correlation?: number, folded?: boolean,
           // 按成交额增幅降序排列行业。旧记录可能没有下列名单，新记录每组 0–3 只。
           gainers?: { code: string, name: string, change_pct: number, pe_ttm?: number, ma20_bias_pct?: number, turnover?: number }[],
           low_pe?: { code: string, name: string, pe_ttm: number, change_pct?: number, ma20_bias_pct?: number, turnover?: number }[] }[],
  // level、trend、intraday_t 和 intraday_data 只对登记了持仓的股票产生
  rule?: string, // intraday_t 的触发规则
  // commodity 的 code 是监控项的 id（如 'em.113.aum'），不是股票代码；
  // 它另有 dir: 'up' | 'down'、price、date
  title: string, detail: string,
  status?: 'pass' | 'warn',                 // 仅 check：变成了什么
  period?: string, date?: string,           // 报告期；公告日或估值日期
  created_at: string,
  pushed: true | false | 'skipped' | 'failed',   // skipped = 当时没有配置渠道
  pushed_at?: string, push_attempts?: number,
}

type Quotes = {                             // 日线，前复权
  code: string, kind: 'stock' | 'index', name: string,
  adjust: 'qfq',
  fetched_at: string,                       // 这份缓存是什么时候抓的
  first_date: string, last_date: string,    // 缓存覆盖的区间
  days: number,                             // 缓存里一共多少个交易日
  source: 'em' | 'tdx' | 'sina' | 'tencent', // 最近更新来源，新浪、腾讯仅补收盘日线
  rows: {
    date: string,
    open: number, high: number, low: number, close: number,
    volume: number,                         // 手
    amount: number,                         // 元
    change_pct: number,                     // %
    turnover?: number,                      // 换手率 %，指数、通达信和新浪快照可能缺失
  }[],                                      // 由旧到新，只含请求的 days 条
}

type PushResult = {
  kind: 'wecom' | 'wecom_app' | 'feishu' | 'dingtalk' | 'telegram' | 'webhook',
  name: string, ok: boolean, error?: string,
}

type RunResult = {
  refreshed: { code: string, ok: boolean, error?: { code: string, message: string } }[],
  new_events: number,
  problems: {                               // 这次检查没取到的数据，也会写进推送
    kind: 'refresh'                         // 这只自选股整个刷新失败
        | 'prices'                          // 刷新了，但两个行情源都没给出日线
        | 'index'                           // 复盘里的这个指数用的是缓存
        | 'review'                          // 复盘没有生成
        | 'signals'                         // 内置规则没有运行
        | 'scan_prices'                     // 选股日线换源或失败，含数量和首个失败示例
        | 'commodity',                      // 这个商品监控项没取到价格（code 是它的 id）
    code?: string, name?: string, error: string,
  }[],
  signals?: { [rule: string]: { checked: number, found: number, added: number, held: number,
              days: number, regime?: string, fetch: { total: number, cached: number, fetched: number,
              recovered: number, failed: { code: string, error: string }[] } } },
  push: {
    sent: number, skipped?: boolean, busy?: boolean,
    review?: true,                          // 这条推送里带了收盘复盘
    problems?: true,                        // 这条推送里列了没取到的数据
    signals?: number,                       // 这条推送里带了几只新突破
    channels: PushResult[],
  },
}

type ScheduleStatus = {
  enabled: boolean,                         // 只有 HTTP 宿主会启动定时检查
  running: boolean, last_started?: string,
  times?: string[], weekdays?: string, utc_offset?: number,
  now?: string, next_run?: string,          // 均为 utc_offset 时区的 'YYYY-MM-DD HH:MM'
  last_runs?: { [time: string]: string },
  commodity_interval_min: number,           // 商品监控的盘中检查间隔，0 = 只随每日检查
  error?: string,                           // 配置有误时
}
```

### Commodity、CommodityList、CommodityRun

口径见 [METRICS.md](METRICS.md#商品监控)。

```ts
type Commodity = {
  id: string,                               // 'em.113.aum' | 'dxs.dram.475' | 'dxc.dram.478'
  source: 'em' | 'dx_spot' | 'dx_contract',
  ref: string,                              // em：行情代码 secid；dx：条目 '<类别>.<编号>'
  label: string,                            // 数据源的中文名
  unit: '日' | '期',                         // 均线按什么计数：东方财富是交易日，DRAMeXchange 是每一次公布
  rule: 'ma' | 'change',                    // ma：穿越均线；change：合约价每期涨跌
  name?: string, note?: string, group?: string,
  ma_days: number, band_pct: number,        // 均线期数；均线两侧不算穿越的宽度（%）
  enabled: boolean, added_at: string,
  state: {
    date?: string, close?: number,          // 最新一条
    checked_at?: string,
    ready?: boolean, have?: number, need?: number,     // ma：攒够 need 条之前不判断
    ma?: number, dist_pct?: number,         // ma：均线，距均线 %
    slope_pct?: number,                     // ma：均线相对 5 期之前的变化 %
    side?: 'above' | 'below', side_since?: string,
    judged_date?: string,                   // change：已判断到哪一期
    change_pct?: number, dir?: 'up' | 'down' | 'flat',
    last_event?: { dir: 'up' | 'down', title: string, date: string, at: string },
    error?: string, error_at?: string,      // 上一次没取到的原因；取到后清除
  },
}

type CommodityList = {
  items: Commodity[],
  defaults: { ma_days, spot_ma_days, band_pct, interval_min, dx_ttl_min, max_rows: number },
  running: boolean,
  market_open: boolean,                     // 东方财富的品种此刻是否可能在交易
  last_run?: { at, source, checked, skipped, events, problems },
  dx: { spot_at?: string, contract_at?: string },   // 上次从 DRAMeXchange 取到的时间
}

type DxItem = { id: string, group: string, name: string, date: string,
                high?: number, low?: number, avg?: number, change_pct?: number }  // 美元

type CommodityRun = {
  checked: number, skipped: number,         // skipped：休市或还不到再取的时间
  events: number,                           // 新记下的转向
  problems: { kind: 'commodity', code: string, name: string, error: string }[],
  push?: object,                            // 同 RunResult.push；有转向时才有
}
```

推送给 Webhook 渠道的请求体是 `{ source: 'xmoat', title, text, markdown, events: Alert[] }`。
正文超长时按顺序分次发送，`text` 和 `markdown` 分别拼接，较短的字段发完后传空串。只有首条携带完整的 `events`，后续传空数组。

### MarketStatus 与 ScreenResult

全市场快照是两张表按代码合并：当日估值（PE、PB、PS、PCF、市值、收盘价）和最近一个**年报**的业绩
（ROE、营收、净利润及同比、毛利率、每股经营现金流）。用年报而不是最近一期，是为了让所有公司可比。

```ts
type MarketStatus = {
  ready: boolean, refreshing: boolean,
  trade_date?: string, report_period?: string, fetched_at?: string,
  total?: number,          // 快照里的股票数
  with_reports?: number,   // 其中有业绩数据的
  hint?: string,           // ready 为 false 时的说明
}

type ScreenResult = {
  snapshot: MarketStatus, matched: number,   // 符合条件的总数（不受 limit 限制）
  sort: string, order: 'asc' | 'desc',
  rows: {
    code: string, name: string, industry?: string,
    board: 'main' | 'gem' | 'star' | 'bj' | 'other', st?: true,
    close?: number, market_cap?: number,
    pe_ttm?: number, pb?: number, ps_ttm?: number, pcf_ttm?: number,
    roe?: number, revenue?: number, revenue_yoy?: number,
    np_parent?: number, np_parent_yoy?: number, gross_margin?: number,
    eps?: number, ocfps?: number, ocf_to_eps?: number,   // 每股经营现金流 / 每股收益
    notice_date?: string,
  }[],
}
```

`market.screen` 的条件全部可选：`roe_min`、`roe_max`、`pe_min`、`pe_max`、`pb_max`、`ps_max`、
`cap_min`、`cap_max`（亿元）、`revenue_yoy_min`、`np_yoy_min`、`gross_margin_min`、`ocf_to_eps_min`、
`industry`（行业名包含）、`keyword`（名称或代码包含）、`boards`（逗号分隔：main、gem、star、bj）、
`include_st`、`sort`、`order`、`limit`（默认 50，最多 500）。

两点约定：**缺这个数据的股票不会通过针对它的条件**（没有 ROE 的公司不会出现在"ROE ≥ 15%"的结果里）；
**设了 `pe_max` 会自动排除亏损股**，否则负的 PE 会低于任何上限。

### Insight

大模型解读。`result` 是解析后的结构；解读无法解析时继续尝试备用模型，全部失败返回 upstream 并保留上次解读。旧记录可能只有 `raw` 和 `parse_error`。
`unverified` 是回答里出现、但没能在提供给模型的事实中找到的数字，客户端必须显示这个提示。

```ts
type Insight = {
  code: string, name?: string,
  created_at: string,
  provider: string, model: string,
  usage?: { input_tokens?: number, output_tokens?: number },
  report_period?: string, review_period?: string, valuation_date?: string,
  result?: {
    summary: string,
    moat: { sources: string[], strength: '强' | '中' | '弱' | '无法判断', evidence: string[] },
    changes: string[], risks: string[], questions: string[],
  },
  raw?: string, parse_error?: string,
  news?: NewsEvidence,  // 旧解读无此字段；新解读保留当次检索快照
  unverified: string[],
}
```

### StockSnapshot

可在收盘后查询。返回供应商最近一次报价，调用方应检查时间。指定来源时只请求该来源。无有效成交时返回 `upstream`。不会写入日线缓存。

```ts
type StockSnapshot = {
  code: string, name?: string, source: 'sina' | 'tencent', // 旧运行时无法转换 GBK 时省略名称
  date: string, updated_at: string, // 数据源报价时间，带 +08:00
  price: number, pre_close: number, open: number, high: number, low: number,
  avg_price: number, volume: number, amount: number, change_pct: number // 元、手、元、百分数
}
```

### IntradayCheck

持仓定时检查在通达信、东方财富、新浪和腾讯都没有有效行情时记录 `intraday_data`，每只股票每个北京时间日期最多一次。只读查询不记录或推送。

仅在北京时间交易时段读取。非交易时段返回 `unavailable`，缺少日线缓存返回 `not_fetched`，报价过期、无效或振幅样本不足返回 `upstream`。百分数以 5 表示 5%。定时监控与只读查询共用[计算规则](METRICS.md#盘中持仓信号)。

```ts
type IntradayCheck = {
  code: string, date: string, updated_at: string, // 成交分钟或快照时间，带 +08:00
  source: 'tdx' | 'em_trends' | 'sina' | 'tencent',
  price: number, pre_close: number, open: number, high: number, low: number, avg_price: number,
  change_pct: number, avg_amp: number, weak_thresh: number, pullback_thresh: number,
  triggered: boolean,
  signals: {
    rule: 'weak_vs_prev_close' | 'weak_vs_open' | 'intraday_pullback' | 'rapid_rise_stall',
    value: number, threshold: number, title: string
  }[]
}
```

### NewsEvidence

开启 `NEWS_ENABLED=1` 并配置 `NEWS_API_KEY` 后，生成解读和问答会调用 Tavily；默认关闭。
搜索失败不改变解读/问答的成功状态，客户端通过 `news.status` 和 `warning` 展示降级信息。
解读和问答中的 `[N数字]` 必须存在于当次快照中，编号无效时按模型调用失败处理，可触发备用模型。编号有效不代表摘要能证明结论。
`insight.get` 返回保存时的新闻快照，不联网，也不重算缓存状态。

```ts
type NewsEvidence = {
  status: 'disabled' | 'ok' | 'empty' | 'error',
  provider?: 'tavily', query?: string,
  time_range?: 'day' | 'week' | 'month' | 'year',
  fetched_at?: string, // UTC 检索时间；命中缓存时保留原时间
  cached?: boolean, warning?: string,
  items: {
    id: string,       // N1、N2；只在本次快照内有效
    title: string, url: string, source: string, kind: string,
    published_at: string, // 搜索服务提供的估计值，未知时为空，不保证 ISO 格式
    fetched_at: string,
    snippet: string,
  }[],
}
```

所有新闻均为**未核实外部线索**，域名分类不能证明文章真实性。应以纯文本展示标题和摘要，
仅允许 HTTP(S) 来源链接，外链添加 `rel="noopener noreferrer"`。新闻数字不参与财务事实白名单，
`unverified` 提示仍须展示。`empty` 不代表不存在风险；`error` 不返回供应商错误原文或密钥。

### ValuationSeries

```ts
type ValuationSeries = {
  metric: string, from?: string, to?: string,
  points: [date: string, value: number | null][],   // 超过 max_points 时等间隔抽样，最后一天总是保留
}
```
