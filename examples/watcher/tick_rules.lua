-- db_writer 用到的纯函数：时间换算、无效值、日表列映射。不依赖 service 和
-- QuestDB，离线测试见 tick_rules_test.lua。设计见 db_writer.md。
local M = {}

local BJ = 8 * 3600 -- CTP 时间是北京时间
local DAY = 86400

--
-- 无效值：CTP 用 DBL_MAX 表示“没有”，空档位、没成交过的合约也会给 0。
-- 返回 NaN 的写成 double 后 QuestDB 存为 NULL；返回 nil 的整数列不写，也是 NULL。
--
local NaN = 0 / 0

-- 价格：0、负数和 DBL_MAX 都不是价格
function M.price(p)
    if type(p) == "number" and p > 0 and p < 1e300 then return p end
    return NaN
end

-- 金额（成交额）：0 是有效值
function M.amount(v)
    if type(v) == "number" and v < 1e300 then return v end
    return NaN
end

-- 整数（量、持仓量）：CTP 里持仓量是 double，期货都是整数
function M.int(v)
    if type(v) == "number" and v >= 0 and v < 1e18 and v % 1 == 0 then return v end
    return nil
end

-- 正整数（合约乘数等不能为 0 的整数字段）：<= 0 视为无效，存为 NULL
function M.positive_int(v)
    local n = M.int(v)
    if n and n > 0 then return n end
    return nil
end

-- 保证金率：只在 (0, 1] 区间内有效，0、负数和 DBL_MAX 都存为 NULL
function M.margin_ratio(v)
    if type(v) == "number" and v > 0 and v <= 1 then return v end
    return NaN
end

-- 去首尾空白并压缩换行；空串返回 nil
function M.trim(v)
    if type(v) ~= "string" then return nil end
    local s = v:gsub("[\r\n]+", " "):match("^%s*(.-)%s*$")
    if s == "" then return nil end
    return s
end

-- CTP 单字节枚举（Lua 中常为 ASCII 码整数，如 '1' -> 49，也可能已是单字符）
function M.char_code(v)
    if type(v) == "number" and v >= 32 and v <= 126 and v % 1 == 0 then
        return string.char(v)
    end
    if type(v) == "string" and #v > 0 then
        local b = v:byte(1)
        if b >= 32 and b <= 126 then return string.char(b) end
    end
    return nil
end

--
-- 时间
--

-- 1970-01-01 起的天数（Howard Hinnant 的 days_from_civil）
local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * ((m + 9) % 12) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

-- 本机时钟和交易所时间允许的偏差：行情最多比本机时间晚这么多（本机时钟慢）
M.CLOCK_SKEW = 300

-- 交易所时间（微秒）。只用 UpdateTime 和毫秒，日期取本机的北京日期：
-- ActionDay、TradingDay 各有交易所填错（见 docs/md-time-fields.md）。
-- 行情不会来自未来：按本机当天算出的时间比本机时间晚超过 CLOCK_SKEW，就是
-- 前一天的（订阅时补发的旧快照、23:59:59 的行情在 00:00:01 收到）；比本机时间
-- 早 24 小时减 CLOCK_SKEW 以上，就是本机时钟慢、行情已经过了零点，算后一天。
-- 时间格式不对时返回 nil。
function M.exchange_ts_us(update_time, ms, now_us)
    local h, m, s = tostring(update_time):match("^(%d%d):(%d%d):(%d%d)$")
    if not h then return nil end
    ms = ms or 0
    if type(ms) ~= "number" or ms < 0 or ms > 999 or ms % 1 ~= 0 then return nil end
    local sec = h * 3600 + m * 60 + s
    local bj = math.floor(now_us / 1000000) + BJ
    local day = math.floor(bj / DAY)
    local diff = sec - (bj - day * DAY)
    if diff > M.CLOCK_SKEW then
        day = day - 1
    elseif diff <= M.CLOCK_SKEW - DAY then
        day = day + 1
    end
    return ((day * DAY + sec - BJ) * 1000 + ms) * 1000
end

-- 交易日 YYYYMMDD 的北京时间零点（微秒），日表和合约表的指定时间戳
function M.day_ts_us(trading_day)
    local y, m, d = tostring(trading_day):match("^(%d%d%d%d)(%d%d)(%d%d)$")
    if not y then return nil end
    return (days_from_civil(tonumber(y), tonumber(m), tonumber(d)) * DAY - BJ) * 1000000
end

-- 本机北京日期的零点（微秒），仅在 trading_day 缺失时兜底
function M.today_ts_us(now_us)
    local bj_day = math.floor((math.floor(now_us / 1000000) + BJ) / DAY)
    return (bj_day * DAY - BJ) * 1000000
end

--
-- 日表：每个合约每个交易日一行，当天不变或只关心最终值的字段
-- { 列名, CTP 字段名, 类型 }，类型是上面的 price / amount / int
--
M.DAILY = {
    { "pre_settlement_price", "PreSettlementPrice", "price" },
    { "pre_close_price", "PreClosePrice", "price" },
    { "pre_open_interest", "PreOpenInterest", "int" },
    { "upper_limit_price", "UpperLimitPrice", "price" },
    { "lower_limit_price", "LowerLimitPrice", "price" },
    { "open_price", "OpenPrice", "price" },
    { "highest_price", "HighestPrice", "price" },
    { "lowest_price", "LowestPrice", "price" },
    { "close_price", "ClosePrice", "price" },
    { "settlement_price", "SettlementPrice", "price" },
    { "volume", "Volume", "int" },
    { "turnover", "Turnover", "amount" },
    { "open_interest", "OpenInterest", "int" },
}

-- 合约元信息：CThostFtdcInstrumentField -> ctp_instrument 行；无有效 InstrumentID 返回 nil
function M.instrument_row(entry, trading_day, source, ts_us)
    if type(entry) ~= "table" then return nil end
    local symbol = M.trim(entry.InstrumentID)
    if not symbol then return nil end
    local is_trading = entry.IsTrading == true or (type(entry.IsTrading) == "number" and entry.IsTrading ~= 0)
    return {
        ts = ts_us,
        symbol = symbol,
        exchange_id = M.trim(entry.ExchangeID),
        product_id = M.trim(entry.ProductID),
        product_class = M.char_code(entry.ProductClass),
        open_date = M.trim(entry.OpenDate),
        expire_date = M.trim(entry.ExpireDate),
        position_date_type = M.char_code(entry.PositionDateType),
        trading_day = M.trim(trading_day),
        source = M.trim(source),
        instrument_name = M.trim(entry.InstrumentName),
        volume_multiple = M.positive_int(entry.VolumeMultiple),
        price_tick = M.price(entry.PriceTick),
        long_margin_ratio = M.margin_ratio(entry.LongMarginRatio),
        short_margin_ratio = M.margin_ratio(entry.ShortMarginRatio),
        is_trading = is_trading,
        max_limit_order_volume = M.int(entry.MaxLimitOrderVolume),
        max_market_order_volume = M.int(entry.MaxMarketOrderVolume),
    }
end

return M
