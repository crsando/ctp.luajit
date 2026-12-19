-- Offline unit tests for examples/follow/follow_rules.lua.
-- Run from the repository root: make test-lua.
package.path = "examples/follow/?.lua;lua/?.lua;lua/?/init.lua;tests/lua/?.lua;" .. package.path

local t = require "check"
local ctp = require "ctp"
local rules = require "follow_rules"

-- parse_trade
do
    local tr, err = rules.parse_trade({
        InstrumentID = " rb2601 ",
        ExchangeID = "SHFE ",
        TradeID = " 00042 ",
        OrderSysID = "  1001",
        Direction = string.byte("0"),
        Volume = 3,
        Price = 3456.5,
        TradeTime = " 09:30:01 ",
        TradingDay = "20261214",
    })
    t.eq(tr ~= nil, true, "valid buy trade parsed: " .. tostring(err))
    t.eq(tr.symbol, "rb2601", "trimmed symbol")
    t.eq(tr.exchange_id, "SHFE", "trimmed exchange")
    t.eq(tr.trade_id, "00042", "trimmed trade_id")
    t.eq(tr.order_sys_id, "1001", "trimmed order_sys_id")
    t.eq(tr.side, "buy", "direction '0' -> buy")
    t.eq(tr.volume, 3, "volume")
    t.eq(tr.price, 3456.5, "price")
    t.eq(tr.trade_time, "09:30:01", "trade_time")
    t.eq(tr.trading_day, "20261214", "trading_day")
    t.eq(tr.key, "20261214:SHFE:00042:buy", "composite key")

    -- string Direction and fallback trading day
    local sell = assert(rules.parse_trade({
        InstrumentID = "IF2601",
        ExchangeID = "CFFEX",
        TradeID = "9",
        Direction = "1",
        Volume = 1,
        Price = 4000,
        TradingDay = "",
    }, "20261215"))
    t.eq(sell.side, "sell", "string '1' -> sell")
    t.eq(sell.trading_day, "20261215", "fallback trading day used")
    t.eq(sell.key, "20261215:CFFEX:9:sell", "fallback key")

    -- invalid inputs
    local bad, berr
    bad, berr = rules.parse_trade(nil)
    t.eq(bad, nil, "nil trade rejected")
    t.eq(berr ~= nil, true, "nil error message")

    bad = rules.parse_trade({ InstrumentID = "", ExchangeID = "SHFE", TradeID = "1", Direction = string.byte("0"), Volume = 1 })
    t.eq(bad, nil, "empty symbol rejected")

    bad = rules.parse_trade({ InstrumentID = "rb2601", ExchangeID = "SHFE", TradeID = "1", Direction = string.byte("2"), Volume = 1 })
    t.eq(bad, nil, "unknown direction rejected")

    bad = rules.parse_trade({ InstrumentID = "rb2601", ExchangeID = "SHFE", TradeID = "1", Direction = string.byte("0"), Volume = 0 })
    t.eq(bad, nil, "zero volume rejected")

    bad = rules.parse_trade({ InstrumentID = "rb2601", ExchangeID = "SHFE", TradeID = "1", Direction = string.byte("0"), Volume = 1.5 })
    t.eq(bad, nil, "fractional volume rejected")

    bad = rules.parse_trade({ InstrumentID = "rb2601", ExchangeID = "", TradeID = "1", Direction = string.byte("0"), Volume = 1 })
    t.eq(bad, nil, "missing exchange rejected")
end

-- same_account
do
    local a = { front_addr = "tcp://127.0.0.1:18614", broker = "9999", user = "alice" }
    local b = { front_addr = "tcp://127.0.0.1:18614", broker = "9999", user = "bob" }
    local a2 = { front_addr = " tcp://127.0.0.1:18614 ", broker = "9999", user = "alice" }
    t.eq(rules.same_account(a, a2), true, "identical front+broker+user detected")
    t.eq(rules.same_account(a, b), false, "different user allowed")
    t.eq(rules.same_account(a, nil), false, "nil safe")
end

-- build_market_order_fields
do
    local f = rules.build_market_order_fields("rb2601", "buy", ctp.THOST_FTDC_OF_Open, 2, "000000000001", ctp)
    t.eq(f.InstrumentID, "rb2601", "InstrumentID")
    t.eq(f.OrderRef, "000000000001", "OrderRef")
    t.eq(f.Direction, ctp.THOST_FTDC_D_Buy, "Direction buy")
    t.eq(f.VolumeTotalOriginal, 2, "VolumeTotalOriginal")
    t.eq(f.CombOffsetFlag, string.char(ctp.THOST_FTDC_OF_Open), "CombOffsetFlag Open")
    t.eq(f.CombHedgeFlag, string.char(ctp.THOST_FTDC_HF_Speculation), "CombHedgeFlag Speculation")
    t.eq(f.OrderPriceType, ctp.THOST_FTDC_OPT_AnyPrice, "OrderPriceType AnyPrice")
    t.eq(f.LimitPrice, 0.0, "LimitPrice must be 0 for AnyPrice")
    t.eq(f.TimeCondition, ctp.THOST_FTDC_TC_IOC, "TimeCondition IOC")
    t.eq(f.VolumeCondition, ctp.THOST_FTDC_VC_AV, "VolumeCondition AV")
    t.eq(f.MinVolume, 1, "MinVolume 1")
    t.eq(f.ContingentCondition, ctp.THOST_FTDC_CC_Immediately, "ContingentCondition Immediately")
    t.eq(f.StopPrice, 0.0, "StopPrice 0")

    local f2 = rules.build_market_order_fields("rb2601", "sell", ctp.THOST_FTDC_OF_CloseToday, 1, "000000000002", ctp)
    t.eq(f2.Direction, ctp.THOST_FTDC_D_Sell, "Direction sell")
    t.eq(f2.CombOffsetFlag, string.char(ctp.THOST_FTDC_OF_CloseToday), "CombOffsetFlag CloseToday")
end

-- parse_args
do
    local o, err = rules.parse_args({ "acct-a", "acct-b" })
    t.eq(o ~= nil, true, "basic args: " .. tostring(err))
    t.eq(o.profile_a, "acct-a", "profile_a")
    t.eq(o.profile_b, "acct-b", "profile_b")
    t.eq(o.dry_run, false, "default dry_run")
    t.eq(o.close_today_first, false, "default close_today_first")
    t.eq(o.timeout, 10000, "default timeout")

    o = assert(rules.parse_args({ "--dry-run", "a", "--close-today-first", "b", "--timeout", "3000" }))
    t.eq(o.profile_a, "a", "interleaved profile_a")
    t.eq(o.profile_b, "b", "interleaved profile_b")
    t.eq(o.dry_run, true, "dry_run flag")
    t.eq(o.close_today_first, true, "close_today_first flag")
    t.eq(o.timeout, 3000, "timeout flag")

    local bad
    bad = rules.parse_args({ "only-one" })
    t.eq(bad, nil, "missing second profile rejected")

    bad = rules.parse_args({ "same", "same" })
    t.eq(bad, nil, "identical profile names rejected")

    bad = rules.parse_args({ "a", "b", "c" })
    t.eq(bad, nil, "extra positional rejected")

    bad = rules.parse_args({ "a", "b", "--unknown" })
    t.eq(bad, nil, "unknown flag rejected")

    bad = rules.parse_args({ "a", "b", "--timeout", "0" })
    t.eq(bad, nil, "non-positive timeout rejected")

    bad = rules.parse_args({ "a", "b", "--timeout", "abc" })
    t.eq(bad, nil, "non-numeric timeout rejected")
end

-- Tracker: baseline skip, late RESTART dedup, live emit, self-trade, reconnect dedup, day roll
do
    local tracker = rules.new_tracker()
    local function mk(id, dir, day)
        return assert(rules.parse_trade({
            InstrumentID = "rb2601",
            ExchangeID = "SHFE",
            TradeID = tostring(id),
            Direction = string.byte(dir or "0"),
            Volume = 1,
            Price = 3500,
            TradingDay = day or "20261214",
        }))
    end

    -- Before arm: RESTART replay T1 is absorbed and NOT emitted
    t.eq(tracker:on_trade(mk(1)), false, "pre-arm RESTART trade skipped")

    -- QryTrade seeds T1 (already seen) and T2 (not yet replayed on stream)
    local added, total = tracker:seed({
        { InstrumentID = "rb2601", ExchangeID = "SHFE", TradeID = "1", Direction = string.byte("0"), Volume = 1, TradingDay = "20261214" },
        { InstrumentID = "rb2601", ExchangeID = "SHFE", TradeID = "2", Direction = string.byte("0"), Volume = 1, TradingDay = "20261214" },
    }, "20261214")
    t.eq(added, 1, "seed adds only unseen trade T2")
    t.eq(total, 2, "total baseline seen count")

    tracker:arm("20261214")

    -- Delayed RESTART replay of T2 after arm is skipped
    t.eq(tracker:on_trade(mk(2)), false, "delayed RESTART trade skipped after arm")

    -- Brand-new live trade T3 is emitted once, duplicate ignored
    t.eq(tracker:on_trade(mk(3, "0")), true, "new live buy trade emitted")
    t.eq(tracker:on_trade(mk(3, "0")), false, "duplicate/reconnect replay skipped")

    -- Self-trade: same TradeID but opposite Direction is distinct and emitted
    t.eq(tracker:on_trade(mk(3, "1")), true, "self-trade opposite direction emitted")
    t.eq(tracker:on_trade(mk(3, "1")), false, "self-trade duplicate skipped")

    -- Same trading day on_trading_day keeps seen set
    t.eq(tracker:on_trading_day("20261214"), false, "same trading day does not reset")
    t.eq(tracker:on_trade(mk(3, "0")), false, "still deduped on same day")

    -- New trading day resets seen set while staying armed
    t.eq(tracker:on_trading_day("20261215"), true, "new trading day resets")
    t.eq(tracker:on_trade(mk(1, "0", "20261215")), true, "reused TradeID on new trading day emitted")
end

t.done()
