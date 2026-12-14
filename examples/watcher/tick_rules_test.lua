-- Offline tests of examples/watcher/tick_rules.lua. Run from the repository
-- root: make test-lua. Expected timestamps were computed with Python's datetime.
package.path = "examples/watcher/?.lua;tests/lua/?.lua;" .. package.path

local t = require "check"
local rules = require "tick_rules"

local DBL_MAX = 1.7976931348623157e308
local function isnan(v) return v ~= v end

-- exchange_ts_us: the date comes from the local clock, not ActionDay
do
    local now = 1793631900000000 -- 2026-11-02 23:05:00 +08:00
    t.eq(rules.exchange_ts_us("23:04:59", 500, now), 1793631899500000, "same day")
    t.eq(rules.exchange_ts_us("23:04:59", nil, now), 1793631899000000, "no millis")
    -- 2026-11-03 00:00:01 receives 23:59:59: the day before
    t.eq(rules.exchange_ts_us("23:59:59", 0, 1793635201000000), 1793635199000000, "across midnight, late tick")
    -- 2026-11-02 23:59:59 receives 00:00:00.500: the day after
    t.eq(rules.exchange_ts_us("00:00:00", 500, 1793635199000000), 1793635200500000, "across midnight, early clock")
    -- 21:00 receives the 15:00 close snapshot: same day, 6 h old
    t.eq(rules.exchange_ts_us("15:00:00", 0, 1793624400000000), 1793602800000000, "old snapshot keeps its time")
    -- 2026-11-03 12:10 restarts and receives last night's 20:59 auction snapshot: 2026-11-02, not tonight
    t.eq(rules.exchange_ts_us("20:59:00", 0, 1793679000000000), 1793624340000000, "old night snapshot is yesterday")
    -- 20:55 receives an 18:43 snapshot: same day, 2 h old
    t.eq(rules.exchange_ts_us("18:43:16", 45, 1793710500000000), 1793702596045000, "old snapshot earlier today")
    -- 08:50 receives the 02:30 SHFE close: same day
    t.eq(rules.exchange_ts_us("02:30:00", 0, 1793667000000000), 1793644200000000, "night close after midnight")
    -- local clock 5 min slow: still today; one second more is yesterday
    t.eq(rules.exchange_ts_us("09:05:00", 0, 1793667600000000), 1793667900000000, "clock slow by CLOCK_SKEW")
    t.eq(rules.exchange_ts_us("09:05:01", 0, 1793667600000000), 1793581501000000, "beyond CLOCK_SKEW is yesterday")
    -- 2026-11-03 23:58 (clock 5 min slow) receives 00:03: the day after
    t.eq(rules.exchange_ts_us("00:03:00", 0, 1793721480000000), 1793721780000000, "slow clock across midnight")

    t.eq(rules.exchange_ts_us("9:00:00", 0, now), nil, "bad time format")
    t.eq(rules.exchange_ts_us("", 0, now), nil, "empty time")
    t.eq(rules.exchange_ts_us(nil, 0, now), nil, "no time")
    t.eq(rules.exchange_ts_us("09:00:00", 1000, now), nil, "millis out of range")
    t.eq(rules.exchange_ts_us("09:00:00", 1.5, now), nil, "fractional millis")
end

-- day_ts_us: Beijing midnight of the trading day
do
    t.eq(rules.day_ts_us("20261103"), 1793635200000000, "trading day")
    t.eq(rules.day_ts_us("20000301"), 951840000000000, "leap century")
    t.eq(rules.day_ts_us("2026-11-03"), nil, "bad trading day")
    t.eq(rules.day_ts_us(nil), nil, "no trading day")
end

-- invalid values
do
    t.eq(isnan(rules.price(DBL_MAX)), true, "price DBL_MAX")
    t.eq(isnan(rules.price(0)), true, "price 0 (empty level)")
    t.eq(isnan(rules.price(nil)), true, "price nil")
    t.eq(rules.price(3965.4), 3965.4, "price")
    t.eq(rules.amount(0), 0, "amount 0 is valid")
    t.eq(isnan(rules.amount(DBL_MAX)), true, "amount DBL_MAX")
    t.eq(rules.int(123456.0), 123456, "int from double")
    t.eq(rules.int(0), 0, "int 0")
    t.eq(rules.int(DBL_MAX), nil, "int DBL_MAX")
    t.eq(rules.int(1.5), nil, "int fractional")
    t.eq(rules.int(-1), nil, "int negative")
end

-- daily columns: every column maps a CTP field to a known kind
do
    local seen = {}
    for _, c in ipairs(rules.DAILY) do
        t.eq(rules[c[3]] ~= nil, true, "daily kind " .. c[1])
        t.eq(seen[c[1]], nil, "daily column unique " .. c[1])
        seen[c[1]] = true
    end
end

-- today_ts_us: local Beijing midnight fallback
do
    -- 2026-11-03 08:45:00 +08:00 -> 2026-11-03 00:00:00 +08:00
    t.eq(rules.today_ts_us(1793635200000000 + 8 * 3600 * 1000000 + 45 * 60 * 1000000),
        1793635200000000, "today_ts_us morning")
    -- 2026-11-02 23:05:00 +08:00 -> 2026-11-02 00:00:00 +08:00
    t.eq(rules.today_ts_us(1793631900000000), 1793635200000000 - 86400 * 1000000, "today_ts_us night")
end

-- instrument rules: margin_ratio, trim, char_code, instrument_row
do
    t.eq(rules.margin_ratio(0.12), 0.12, "margin valid")
    t.eq(rules.margin_ratio(1), 1, "margin 1 valid")
    t.eq(isnan(rules.margin_ratio(0)), true, "margin 0 invalid")
    t.eq(isnan(rules.margin_ratio(-0.1)), true, "margin negative invalid")
    t.eq(isnan(rules.margin_ratio(1.01)), true, "margin > 1 invalid")
    t.eq(isnan(rules.margin_ratio(DBL_MAX)), true, "margin DBL_MAX invalid")
    t.eq(isnan(rules.margin_ratio(0 / 0)), true, "margin NaN invalid")

    t.eq(rules.trim("  rb2701 \r\n "), "rb2701", "trim whitespace and newline")
    t.eq(rules.trim("a\nb"), "a b", "trim inner newline")
    t.eq(rules.trim("   "), nil, "trim blank -> nil")
    t.eq(rules.trim(nil), nil, "trim nil -> nil")

    t.eq(rules.char_code(49), "1", "char_code ascii int")
    t.eq(rules.char_code("1"), "1", "char_code string")
    t.eq(rules.char_code(0), nil, "char_code NUL -> nil")
    t.eq(rules.char_code(""), nil, "char_code empty -> nil")

    local ts = rules.day_ts_us("20261214")
    local row = rules.instrument_row({
        InstrumentID = "IM2703",
        ExchangeID = "CFFEX",
        ProductID = "IM",
        ProductClass = 49,
        InstrumentName = "中证1000股指2703",
        VolumeMultiple = 200,
        PriceTick = 0.2,
        LongMarginRatio = 0.12,
        ShortMarginRatio = DBL_MAX,
        OpenDate = "20260720",
        ExpireDate = "20270319",
        IsTrading = 1,
        MaxLimitOrderVolume = 20,
        MaxMarketOrderVolume = 10,
        PositionDateType = 49,
    }, "20261214", "gtja-3", ts)
    t.eq(row.ts, ts, "inst ts")
    t.eq(row.symbol, "IM2703", "inst symbol")
    t.eq(row.exchange_id, "CFFEX", "inst exchange")
    t.eq(row.product_id, "IM", "inst product")
    t.eq(row.product_class, "1", "inst product_class")
    t.eq(row.instrument_name, "中证1000股指2703", "inst name")
    t.eq(row.volume_multiple, 200, "inst mult")
    t.eq(row.price_tick, 0.2, "inst tick")
    t.eq(row.long_margin_ratio, 0.12, "inst long margin")
    t.eq(isnan(row.short_margin_ratio), true, "inst short margin DBL_MAX -> NaN")
    t.eq(row.open_date, "20260720", "inst open_date")
    t.eq(row.expire_date, "20270319", "inst expire_date")
    t.eq(row.is_trading, true, "inst is_trading 1 -> true")
    t.eq(row.max_limit_order_volume, 20, "inst max limit vol")
    t.eq(row.max_market_order_volume, 10, "inst max market vol")
    t.eq(row.position_date_type, "1", "inst pos date type")
    t.eq(row.trading_day, "20261214", "inst trading_day")
    t.eq(row.source, "gtja-3", "inst source")

    local inactive = rules.instrument_row({
        InstrumentID = "rb2501",
        IsTrading = 0,
        VolumeMultiple = -1,
        PriceTick = 0,
        MaxMarketOrderVolume = 0,
    }, "20261214", "gtja-3", ts)
    t.eq(inactive.is_trading, false, "inst is_trading 0 -> false")
    t.eq(inactive.volume_multiple, nil, "inst negative mult -> nil")
    t.eq(isnan(inactive.price_tick), true, "inst zero tick -> NaN")
    t.eq(inactive.max_market_order_volume, 0, "inst zero max market vol kept")

    local zero_mult = rules.instrument_row({
        InstrumentID = "rb2502",
        VolumeMultiple = 0,
    }, "20261214", "gtja-3", ts)
    t.eq(zero_mult.volume_multiple, nil, "inst zero mult -> nil")

    t.eq(rules.instrument_row({ InstrumentID = "  " }, "20261214", "gtja-3", ts), nil, "blank symbol skipped")
    t.eq(rules.instrument_row(nil, "20261214", "gtja-3", ts), nil, "nil entry skipped")
end

t.done()
