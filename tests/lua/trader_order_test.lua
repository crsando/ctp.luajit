-- Offline tests of the order path in lua/ctp/templates/trader.lua (trade,
-- cancel, orders, place, nuke, query_order, config.query_only), with service
-- and service.scheduler replaced by stubs and trader:order_insert /
-- order_cancel recorded instead of sent.
-- Run from the repository root: make test-lua.
package.path = "lua/?.lua;lua/?/init.lua;tests/lua/?.lua;" .. package.path

local t = require "check"
local uv = require "luv"
local ctp = require "ctp"

local noop = function () end
local timers = {} -- timer objects created by service.set_timeout, in order
local calls = {}  -- service.call(self, ...) made by the template

local service = {
    uv = uv,
    log = { debug = noop, info = noop, warn = noop, error = noop },
    get_id = function () return 3 end,
    get_async = function () return nil end,
    get_session = function () return coroutine.running() end,
    -- resuming a finished session raises, so a second wake-up fails the test
    resume_session = function (co, ...) assert(coroutine.resume(co, ...)) end,
    yield_session = coroutine.yield,
    set_timeout = function (ms, cb)
        local timer = { ms = ms, cb = cb, active = true, closed = false }
        function timer:stop() self.active = false end
        function timer:close() self.closed = true end
        function timer:fire()
            if self.active then
                self.active = false
                self.closed = true
                self.cb()
            end
        end
        timers[#timers + 1] = timer
        return timer
    end,
}
package.loaded["service"] = service

-- Load a fresh copy of the template with the given extra config; the
-- template reads config once at load time. By default brings the template to
-- "ready" state (pass { started = false } to leave it stopped).
local function load_trader(extra)
    local started = true
    local config = { server = { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p" } }
    for k, v in pairs(extra or {}) do
        if k == "started" then
            started = v
        else
            config[k] = v
        end
    end
    service.config = config
    package.loaded["ctp.templates.trader"] = nil
    local S = require "ctp.templates.trader"
    local trader = S._trader

    -- rec.fail: error the next inserts fail with
    -- rec.insert_throw: Lua error thrown by trader:order_insert
    -- rec.cancel_rc / rec.cancel_err: override trader:order_cancel return
    local rec = { inserts = {}, cancels = {}, inbox = {}, ready = started }
    local ref = 0
    local next_req = 100
    trader.start = function (self) return self end
    trader.is_ready = function () return rec.ready end
    trader.order_insert = function (self, symbol, price, volume, flag)
        rec.inserts[#rec.inserts + 1] = { symbol = symbol, price = price, volume = volume, flag = flag }
        if rec.insert_throw then error(rec.insert_throw) end
        if rec.fail then return nil, rec.fail end
        ref = ref + 1
        next_req = next_req + 1
        return {
            BrokerID = "9999", InvestorID = "000001", FrontID = 1, SessionID = 2,
            OrderRef = string.format("%012d", ref), RequestID = next_req,
        }
    end
    trader.order_cancel = function (self, o)
        rec.cancels[#rec.cancels + 1] = o
        if rec.cancel_rc ~= nil then
            return rec.cancel_rc, rec.cancel_err
        end
        next_req = next_req + 1
        return next_req
    end
    trader.stop = function (self) rec.ready = false; return self end
    trader.recv = function () return table.remove(rec.inbox, 1) end

    if started then
        local co = coroutine.create(function () S.start() end)
        assert(coroutine.resume(co))
        rec.inbox[#rec.inbox + 1] = {
            func_name = "OnRspUserLogin", req_id = 1, is_last = true,
            field = { FrontID = 1, SessionID = 2, TradingDay = "20261102", UserID = "000001", MaxOrderRef = "0" },
        }
        rec.inbox[#rec.inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 2, is_last = true }
        service.on_idle()
        assert(coroutine.status(co) == "dead")
        timers = {}
    end
    return S, rec
end

-- Run f(...) as a session; returns a function giving its results once done.
local function spawn(f, ...)
    local results
    local co = coroutine.create(function (...) results = { f(...) } end)
    assert(coroutine.resume(co, ...))
    return function ()
        t.eq(coroutine.status(co), "dead", "session finished")
        return unpack(results or {})
    end, co
end

-- order fields as CTP reports them for the n-th order of a fresh template
local function order_field(n, extra)
    local f = {
        BrokerID = "9999", InvestorID = "000001", FrontID = 1, SessionID = 2,
        OrderRef = string.format("%012d", n), ExchangeID = "SHFE", OrderSysID = "  " .. n,
        InstrumentID = "rb2601", VolumeTotalOriginal = 1,
    }
    for k, v in pairs(extra or {}) do f[k] = v end
    return f
end

local BUY = ctp.THOST_FTDC_D_Buy

-- 1. query_only: trade, cancel, place and nuke refuse without sending anything
do
    local S, rec = load_trader { query_only = true }
    calls = {}
    service.call = function (id, ...) calls[#calls + 1] = { ... } end

    -- run as sessions: without the guard trade would suspend instead of failing
    local msg, entry = spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)()
    t.eq(msg, "query only", "query_only: trade refused")
    t.eq(entry, nil, "query_only: trade no entry")
    msg = spawn(S.trade, { symbol = "rb2601", price = 0, volume = -1 })()
    t.eq(msg, "query only", "query_only: trade(table) refused")

    local cok, cerr = S.cancel("1:2:1")
    t.eq(cok, nil, "query_only: cancel refused")
    t.eq(cerr, "query only", "query_only: cancel error")

    local ok, err = spawn(S.nuke)()
    t.eq(ok, nil, "query_only: nuke refused")
    t.eq(err, "query only", "query_only: nuke error")

    t.eq(#rec.inserts, 0, "query_only: no order inserted")
    t.eq(#rec.cancels, 0, "query_only: no order cancelled")
    t.eq(#calls, 0, "query_only: nuke made no service calls")
end

-- 2. query_only must be exactly true; a truthy string does not switch it on
do
    local S, rec = load_trader { query_only = "yes" }
    spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(#rec.inserts, 1, "query_only='yes' still trades")
end

-- 3. OnRtnOrder(AllTraded) before OnRtnTrade finishes once; late trade still recorded (#8)
do
    local S, rec = load_trader()
    timers = {}
    local wait, co = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 2,
        flag = ctp.THOST_FTDC_OF_Open, timeout = 1000 })
    t.eq(#rec.inserts, 1, "default: order inserted")
    t.eq(rec.inserts[1].symbol, "rb2601", "insert symbol")
    t.eq(rec.inserts[1].price, 3500, "insert price")
    t.eq(rec.inserts[1].volume, 2, "insert volume")
    t.eq(coroutine.status(co), "suspended", "trade waits for the fill")
    t.eq(timers[1].active, true, "timeout armed")

    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTotalOriginal = 2, VolumeTraded = 2 }) }
    service.on_idle()
    local state, o = wait()
    t.eq(state, "filled", "OnRtnOrder(AllTraded) finishes as filled")
    t.eq(o and o.symbol, "rb2601", "order carries symbol")
    t.eq(o and o.volume_traded, 2, "order carries volume_traded")
    t.eq(timers[1].active, false, "timeout timer stopped on fill (#10)")
    t.eq(timers[1].closed, true, "timeout timer closed on fill (#10)")

    -- Late OnRtnTrade arrives after AllTraded: recorded without double-resuming coroutine
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  1", TradeID = "T1", Direction = BUY, Volume = 2 } }
    service.on_idle()
    t.eq(#o.trades, 1, "late trade recorded")
    t.eq(#rec.cancels, 0, "no zombie cancel sent")
end

-- 3b. OnRtnTrade reaches full volume BEFORE OnRtnOrder(AllTraded); duplicate replay ignored (#8, P4)
do
    local S, rec = load_trader()
    local wait = spawn(S.trade, "rb2601", 3500, 2, ctp.THOST_FTDC_OF_Open)

    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_NoTradeQueueing, VolumeTotalOriginal = 2 }) }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  1", TradeID = "T10", Direction = BUY, Volume = 1 } }
    -- Duplicate replay of T10 must not push volume to 2
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  1", TradeID = "T10", Direction = BUY, Volume = 1 } }
    service.on_idle()
    local o = S.order("1:2:1")
    t.eq(o.terminal, false, "duplicate trade did not finish order")
    t.eq(o.volume_traded, 1, "volume_traded is 1")

    -- Second distinct trade completes the order before OnRtnOrder(AllTraded)
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  1", TradeID = "T11", Direction = BUY, Volume = 1 } }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTotalOriginal = 2, VolumeTraded = 2 }) }
    service.on_idle()
    local state, done_o = wait()
    t.eq(state, "filled", "filled by trades before AllTraded")
    t.eq(#done_o.trades, 2, "two distinct trades recorded")
end

-- 4. defaults: price 0 (market) and THOST_FTDC_OF_Open flag
do
    local S, rec = load_trader()
    spawn(S.trade, { symbol = "rb2601", volume = -1 })
    t.eq(rec.inserts[1].price, 0, "default price is 0 (market)")
    t.eq(rec.inserts[1].flag, ctp.THOST_FTDC_OF_Open, "default flag is OF_Open")
end

-- 5. Counter rejection (OnRspOrderInsert + duplicate OnErrRtnOrderInsert) and exchange rejection (P9, P13)
do
    local S, rec = load_trader()
    timers = {}
    local wait = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 500 })
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspOrderInsert", req_id = 101,
        field = { OrderRef = string.format("%012d", 1), InstrumentID = "rb2601" },
        rsp_info = { ErrorID = 31, ErrorMsg = "资金不足" } }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnErrRtnOrderInsert", req_id = -1,
        field = { OrderRef = string.format("%012d", 1), InstrumentID = "rb2601" },
        rsp_info = { ErrorID = 31, ErrorMsg = "资金不足" } }
    service.on_idle()
    local state, o = wait()
    t.eq(state, "rejected", "insert rejected once")
    t.eq(o.error_id, 31, "error_id preserved")
    t.eq(o.reason, "31 资金不足", "reason preserved")
    t.eq(timers[1].active, false, "timeout timer cancelled on reject")

    -- Exchange rejection (OST_Canceled + OSS_InsertRejected)
    local wait2 = spawn(S.trade, "rb2601", 99999, 1, ctp.THOST_FTDC_OF_Open)
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(2, {
            OrderSysID = "",
            OrderStatus = ctp.THOST_FTDC_OST_Canceled,
            OrderSubmitStatus = ctp.THOST_FTDC_OSS_InsertRejected,
            StatusMsg = "价格超出涨跌停板",
        }) }
    service.on_idle()
    local state2, o2 = wait2()
    t.eq(state2, "rejected", "exchange reject ends as rejected")
    t.eq(o2.reason, "价格超出涨跌停板", "exchange reject carries StatusMsg")
end

-- 6. Timeout cancel: works before OrderSysID arrives, timer cancels cleanly; cancel error 26 + fill (#9, #10, P12)
do
    local S, rec = load_trader()
    timers = {}
    local wait, co = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 500 })
    t.eq(#timers, 1, "timeout armed")
    -- Fire timeout BEFORE any OnRtnOrder arrives (no OrderSysID yet)
    timers[1]:fire()
    t.eq(#rec.cancels, 1, "cancel sent on timeout without OrderSysID")
    t.eq(rec.cancels[1].front_id, 1, "cancel target carries order's own front_id")
    t.eq(rec.cancels[1].session_id, 2, "cancel target carries order's own session_id")
    t.eq(rec.cancels[1].order_ref, "000000000001", "cancel target carries order_ref")
    t.eq(coroutine.status(co), "suspended", "waits for cancel confirmation")

    -- OnRspOrderAction echoes FrontID=0/SessionID=0 with ErrorID 26 (already filled)
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspOrderAction", req_id = 102,
        field = { FrontID = 0, SessionID = 0, OrderRef = "", ExchangeID = "SHFE", OrderSysID = "" },
        rsp_info = { ErrorID = 26, ErrorMsg = "报单已全成交" } }
    service.on_idle()
    t.eq(coroutine.status(co), "suspended", "cancel failure 26 does not end order")
    t.eq(S.order("1:2:1").last_cancel_error.error_id, 26, "cancel error recorded on original order")
    t.eq(S.order("0:0:"), nil, "no bogus 0:0 key")

    -- Fill arrives next
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTraded = 1 }) }
    service.on_idle()
    t.eq(wait(), "filled", "order finishes as filled after cancel error 26")
end

-- 6b. timeout: only the table form takes one; S.stop() wakes pending trade and cancels timer
do
    local S = load_trader()
    timers = {}
    spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(#timers, 0, "positional trade: no timeout")
    local wait = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = "250" })
    t.eq(#timers, 1, "timeout given as a string")
    t.eq(timers[1].ms, 250, "timeout converted to a number")

    S.stop()
    local state = wait()
    t.eq(state, "stopped", "stop wakes pending trade with stopped")
    t.eq(timers[1].active, false, "stop cancels pending trade timer")
end

-- 6c. an insert that cannot be sent fails at once and leaves nothing behind
do
    local S, rec = load_trader()
    rec.fail = "too many requests per second"
    local state, entry = spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)()
    t.eq(state, "failed", "send failure returns failed")
    t.eq(entry and entry.reason, "too many requests per second", "send failure reason")
    t.eq(next(S.orders()), nil, "send failure: nothing in order book")
    local o, err = S._order:insert("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(o, nil, "insert: nil on failure")
    t.eq(err, "too many requests per second", "insert: error on failure")

    rec.fail = nil
    local wait = spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_Canceled }) }
    service.on_idle()
    t.eq(wait(), "canceled", "next order after a failure works")
end

-- 6d. S.query_order returns the full list (not just the first row)
do
    local S, rec = load_trader { started = false }
    S._trader.start = function (self) return self end
    rec.ready = true
    local started = spawn(S.start)
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 1, is_last = true }
    service.on_idle()
    t.eq(started(), true, "started for query_order")

    S._trader.req = function () return 501 end
    local wait = spawn(S.query_order)
    -- Drive the query timer once so req 501 is sent
    uv.run("once")
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspQryOrder", req_id = 501, is_last = false,
        field = { InstrumentID = "rb2601", OrderSysID = "1" } }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspQryOrder", req_id = 501, is_last = true,
        field = { InstrumentID = "au2612", OrderSysID = "2" } }
    service.on_idle()
    local rows = wait()
    t.eq(type(rows) == "table" and #rows, 2, "query_order returns all orders")
    t.eq(rows[2].InstrumentID, "au2612", "query_order second row")

    -- S.query_depth_market_data matches InstrumentID exactly even when options precede it
    local next_q = 510
    S._trader.req = function () next_q = next_q + 1; return next_q end
    local wait_md = spawn(S.query_depth_market_data, "rb2701")
    -- Wait for the 1s query pacing timer
    local deadline = uv.now() + 2000
    while next_q == 510 and uv.now() < deadline do uv.run("once"); uv.update_time() end
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspQryDepthMarketData", req_id = 511, is_last = false,
        field = { InstrumentID = "rb2701C5200", LastPrice = 10 } }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspQryDepthMarketData", req_id = 511, is_last = true,
        field = { InstrumentID = "rb2701", LastPrice = 5195 } }
    service.on_idle()
    local md = wait_md()
    t.eq(md and md.InstrumentID, "rb2701", "query_depth_market_data skips prefix-matched option")
    t.eq(md and md.LastPrice, 5195, "query_depth_market_data exact price")
end

-- place / nuke: queries replaced, order:trade recorded and answered by
-- fills; each leg { symbol, price, volume, flag, timeout }
local DBL_MAX = 1.7976931348623157e308
local function stub_market(S, positions, opts)
    opts = opts or {}
    local rec = { legs = {}, queries = 0 }
    local inst = {
        IF2611 = { InstrumentID = "IF2611", ExchangeID = "CFFEX", PriceTick = 0.2 },
        cu2612 = { InstrumentID = "cu2612", ExchangeID = "SHFE", PriceTick = 10 },
    }
    S.query_instrument = function (symbol)
        rec.queries = rec.queries + 1
        return inst[symbol] or {}
    end
    S.query_position = function () return positions end
    S.query_depth_market_data = function (symbol)
        if opts.no_md then return nil, "no market data" end
        return { BidPrice1 = 3965.8, AskPrice1 = 3966.2, LastPrice = 3966,
                 UpperLimitPrice = DBL_MAX, LowerLimitPrice = DBL_MAX }
    end
    local results = opts.results or {}
    local reasons = opts.reasons or {}
    S._order.trade = function (self, args)
        rec.legs[#rec.legs + 1] = args
        local i = #rec.legs
        return results[i] or "filled", { order_sys_id = tostring(i), reason = reasons[i] }
    end
    return rec
end

local L, Sh = ctp.THOST_FTDC_PD_Long, ctp.THOST_FTDC_PD_Short
local TD, YD = ctp.THOST_FTDC_PSD_Today, ctp.THOST_FTDC_PSD_History

-- 7. place: flat -> open at the aggressive price
do
    local S = load_trader()
    local rec = stub_market(S, {})
    local p = S.place("sell", "IF2611", 1)
    t.eq(p.ok, true, "place ok")
    t.eq(#rec.legs, 1, "place: one leg")
    t.eq(rec.legs[1].flag, ctp.THOST_FTDC_OF_Open, "place: flat opens")
    t.eq(rec.legs[1].volume, -1, "place: sell is negative")
    t.eq(rec.legs[1].price, 3965.4, "place: bid - 2 ticks")
    t.eq(rec.legs[1].timeout, 5000, "place: default timeout")
    t.eq(p.legs[1].msg, "filled", "place: leg result kept")
    t.eq(p.exchange, "CFFEX", "place: exchange")

    S.place("buy", "IF2611", 1, { slip_ticks = 0, timeout = 800 })
    t.eq(rec.legs[2].price, 3966.2, "place: slip_ticks option")
    t.eq(rec.legs[2].timeout, 800, "place: timeout option")
    t.eq(rec.queries, 1, "place: instrument cached")
end

-- 8. place: net position, SHFE split, stop on a failed leg
do
    local S = load_trader()
    local rec = stub_market(S, {
        { InstrumentID = "cu2612", PosiDirection = L, PositionDate = YD, Position = 2, ShortFrozen = 0 },
        { InstrumentID = "cu2612", PosiDirection = L, PositionDate = TD, Position = 1, ShortFrozen = 0 },
    })
    local p = S.place("sell", "cu2612", 4)
    t.eq(#rec.legs, 3, "net: three legs")
    t.eq(rec.legs[1].flag, ctp.THOST_FTDC_OF_CloseYesterday, "net: close yesterday first")
    t.eq(rec.legs[1].volume, -2, "net: yesterday 2")
    t.eq(rec.legs[2].flag, ctp.THOST_FTDC_OF_CloseToday, "net: then today")
    t.eq(rec.legs[3].flag, ctp.THOST_FTDC_OF_Open, "net: open the rest")
    t.eq(rec.legs[3].volume, -1, "net: open 1")
    t.eq(p.ok, true, "net: ok")

    rec = stub_market(S, {
        { InstrumentID = "cu2612", PosiDirection = L, PositionDate = YD, Position = 2, ShortFrozen = 0 },
    }, { results = { "rejected" }, reasons = { "31 资金不足" } })
    p = S.place("sell", "cu2612", 3)
    t.eq(#rec.legs, 1, "failed leg: stops")
    t.eq(p.ok, false, "failed leg: not ok")
    t.eq(p.error, "leg 1 (close_yesterday 2): rejected: 31 资金不足", "failed leg: error includes reason")
end

-- 9. place: dry run, bad input, query_only
do
    local S = load_trader()
    local rec = stub_market(S, {})
    local p = S.place("buy", "IF2611", 1, { dry_run = true })
    t.eq(#rec.legs, 0, "dry run: nothing sent")
    t.eq(p.legs[1].offset, ctp.THOST_FTDC_OF_Open, "dry run: plan")
    t.eq(p.ok, nil, "dry run: not executed")

    t.eq(select(2, S.place("hold", "IF2611", 1)), "side must be buy or sell", "bad side")
    t.eq(select(2, S.place("buy", "IF2611", 0)), "volume must be a positive integer", "bad volume")
    t.eq(select(2, S.place("buy", "xx9999", 1)), "unknown instrument xx9999", "unknown instrument")
    stub_market(S, {}, { no_md = true })
    t.eq(select(2, S.place("buy", "IF2611", 1)), "query_depth_market_data: no market data", "no market data")

    S = load_trader { query_only = true }
    rec = stub_market(S, {})
    t.eq(select(2, S.place("buy", "IF2611", 1)), "query only", "query_only: place refused")
    t.eq(S.place("buy", "IF2611", 1, { dry_run = true }).legs[1].volume, 1, "query_only: dry run allowed")
    t.eq(#rec.legs, 0, "query_only: nothing sent")
end

-- 10. nuke: every position closed by exchange rules, nothing opened
do
    local S = load_trader()
    local rec = stub_market(S, {
        { InstrumentID = "cu2612", PosiDirection = L, PositionDate = YD, Position = 1, ShortFrozen = 0 },
        { InstrumentID = "cu2612", PosiDirection = L, PositionDate = TD, Position = 2, ShortFrozen = 0 },
        { InstrumentID = "IF2611", PosiDirection = Sh, PositionDate = YD, Position = 3, LongFrozen = 1 },
        { InstrumentID = "IF2611", PosiDirection = L, PositionDate = YD, Position = 0, ShortFrozen = 0 },
    })
    local r = S.nuke()
    t.eq(#r, 2, "nuke: one result per symbol and direction")
    t.eq(#rec.legs, 3, "nuke: three legs")
    t.eq(rec.legs[1].flag, ctp.THOST_FTDC_OF_CloseYesterday, "nuke: shfe yesterday")
    t.eq(rec.legs[1].volume, -1, "nuke: sells the long")
    t.eq(rec.legs[2].flag, ctp.THOST_FTDC_OF_CloseToday, "nuke: shfe today with '3'")
    t.eq(rec.legs[2].volume, -2, "nuke: today 2")
    t.eq(rec.legs[3].flag, ctp.THOST_FTDC_OF_Close, "nuke: cffex close")
    t.eq(rec.legs[3].volume, 2, "nuke: buys back what is not already closing")
    t.eq(r[1].ok and r[2].ok, true, "nuke: ok")

    stub_market(S, {
        { InstrumentID = "IF2611", PosiDirection = Sh, PositionDate = YD, Position = 1, LongFrozen = 1 },
    })
    r = S.nuke()
    t.eq(r[1].error, "all closing", "nuke: fully frozen skipped")

    S.query_position = function () return nil end
    t.eq(select(2, S.nuke()), "query_position failed", "nuke: query failure")
end

-- 11. Readiness guard, pcall safety, and timeout argument validation
do
    local S, rec = load_trader { started = false }
    local st, entry = spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)()
    t.eq(st, "failed", "trade refused when stopped")
    t.eq(entry and entry.reason, "trader not ready (stopped)", "stopped reason")
    t.eq(#rec.inserts, 0, "no insert when stopped")

    -- Connected then disconnected: refuse stale-session orders
    S, rec = load_trader()
    rec.ready = false
    rec.inbox[#rec.inbox + 1] = { func_name = "OnFrontDisconnected", req_id = -1, is_last = true,
        rsp_info = { ErrorID = 0x1001, ErrorMsg = "network" } }
    service.on_idle()
    st, entry = spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)()
    t.eq(st, "failed", "trade refused when disconnected")
    t.eq(entry and entry.reason, "trader not ready (disconnected)", "disconnected reason")
    t.eq(#rec.inserts, 0, "no insert when disconnected")

    -- Reconnected: order_insert throwing Lua error is caught by pcall
    rec.ready = true
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 3, is_last = true }
    service.on_idle()
    rec.insert_throw = "InstrumentID too long"
    st, entry = spawn(S.trade, "rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)()
    t.eq(st, "failed", "thrown error caught by pcall")
    t.eq(entry and entry.reason:find("InstrumentID too long", 1, true) ~= nil, true, "pcall error surfaced")
    rec.insert_throw = nil

    -- Invalid timeout / cancel_timeout / order args
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 0 })()
    t.eq(st, "failed", "timeout=0 rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = math.huge })()
    t.eq(st, "failed", "inf timeout rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 500, cancel_timeout = -1 })()
    t.eq(st, "failed", "negative cancel_timeout rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 500, cancel_retry_ms = 0 })()
    t.eq(st, "failed", "non-positive cancel_retry_ms rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 500, max_cancel_retries = 0 })()
    t.eq(st, "failed", "zero max_cancel_retries rejected")
    st, entry = spawn(S.trade, { symbol = "", price = 3500, volume = 1 })()
    t.eq(st, "failed", "empty symbol rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = -1, volume = 1 })()
    t.eq(st, "failed", "negative price rejected (never turns into market order)")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = math.huge, volume = 1 })()
    t.eq(st, "failed", "inf price rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1.5 })()
    t.eq(st, "failed", "fractional volume rejected")
    st, entry = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, flag = "01" })()
    t.eq(st, "failed", "invalid flag rejected")

    -- Direct order:insert validates args & malformed identity without throwing
    local o_bad, err_bad = S._order:insert("rb2601", -5, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(o_bad, nil, "order:insert rejects negative price")
    t.eq(err_bad, "price must be a non-negative finite number", "order:insert negative price error")
    local orig_ins = S._trader.order_insert
    S._trader.order_insert = function () return { FrontID = nil } end
    o_bad, err_bad = S._order:insert("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(o_bad, nil, "order:insert guards malformed identity")
    t.eq(err_bad, "order_insert returned invalid order identity", "malformed identity error")
    S._trader.order_insert = orig_ins

    -- S.place rejects empty/nil symbol, bad slip_ticks, bad opts before querying CTP
    local qcalls = 0
    S.query_instrument = function () qcalls = qcalls + 1; return {} end
    t.eq(select(2, S.place("buy", nil, 1)), "symbol must be a non-empty string", "place nil symbol rejected")
    t.eq(select(2, S.place("buy", "", 1)), "symbol must be a non-empty string", "place empty symbol rejected")
    t.eq(select(2, S.place("buy", "rb2601", 1, { slip_ticks = -1 })), "slip_ticks must be a non-negative finite number", "place negative slip_ticks rejected")
    t.eq(select(2, S.place("buy", "rb2601", 1, { timeout = 0 })), "timeout must be a positive finite number", "place timeout=0 rejected")
    t.eq(select(2, S.place("buy", "rb2601", 1, "bad")), "opts must be a table", "place non-table opts rejected")
    t.eq(qcalls, 0, "invalid place args make zero CTP queries")
end

-- 12. Two-stage timeout: grace expires -> timedout (non-terminal), late fill updates book without double resume
do
    local S, rec = load_trader()
    timers = {}
    local wait, co = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 3000 })
    t.eq(#timers, 1, "fill timer armed")
    t.eq(timers[1].ms, 500, "fill timer 500ms")

    timers[1]:fire()
    t.eq(#rec.cancels, 1, "cancel sent on fill timeout")
    t.eq(S.order("1:2:1").state, "canceling", "state enters canceling")
    t.eq(#timers, 2, "grace timer armed")
    t.eq(timers[2].ms, 3000, "grace timer 3000ms")
    t.eq(coroutine.status(co), "suspended", "still waiting during grace")

    -- Grace timer expires with no response
    timers[2]:fire()
    local state, o = wait()
    t.eq(state, "timedout", "grace expiry wakes coroutine with timedout")
    t.eq(o.state, "cancel_timeout", "order state is cancel_timeout")
    t.eq(o.terminal, false, "order remains non-terminal")
    t.eq(o.settled, true, "order is settled")

    -- Late AllTraded arrives: updates book to filled without double-resuming dead coroutine
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTraded = 1 }) }
    service.on_idle()
    t.eq(o.state, "filled", "late fill updates timedout order to filled")
    t.eq(o.terminal, true, "now terminal")
end

-- 13. Cancel deferred during disconnect -> retried after reconnect -> canceled cleanly
do
    local S, rec = load_trader()
    timers = {}
    local wait, co = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 3000, cancel_retry_ms = 500, max_cancel_retries = 3 })

    -- Disconnect before fill timeout fires
    rec.ready = false
    rec.inbox[#rec.inbox + 1] = { func_name = "OnFrontDisconnected", req_id = -1, is_last = true,
        rsp_info = { ErrorID = 0x1001, ErrorMsg = "disconnect" } }
    service.on_idle()

    -- Fill timeout fires while disconnected: cancel deferred, retry timer 500ms armed
    timers[1]:fire()
    t.eq(#rec.cancels, 0, "cancel not sent while disconnected")
    t.eq(#timers, 2, "retry timer armed")
    t.eq(timers[2].ms, 500, "retry timer 500ms")
    t.eq(S.order("1:2:1").last_cancel_error.reason, "trader not ready (disconnected)", "defer reason recorded")
    t.eq(coroutine.status(co), "suspended", "waits for retry")

    -- Reconnect before retry fires
    rec.ready = true
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 3, is_last = true }
    service.on_idle()

    -- Retry timer fires -> cancel sent -> grace timer armed for remaining 2500ms
    timers[2]:fire()
    t.eq(#rec.cancels, 1, "cancel sent on retry after reconnect")
    t.eq(#timers, 3, "grace timer armed after retry succeeded")
    t.eq(timers[3].ms, 2500, "remaining grace 2500ms")

    -- Canceled arrives -> wakes cleanly and closes grace timer
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_Canceled }) }
    service.on_idle()
    t.eq(wait(), "canceled", "order finishes as canceled after reconnect retry")
    t.eq(timers[3].active, false, "grace timer closed on cancel")
end

-- 14. Transient cancel rate limit -> exhaust retries -> grace expires -> timedout; cancel_timeout=0 immediate
do
    local S, rec = load_trader()
    timers = {}
    rec.cancel_rc = ctp.CTPC_E_RATE
    rec.cancel_err = "too many requests per second"

    local wait = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 1500, cancel_retry_ms = 500, max_cancel_retries = 2 })
    timers[1]:fire() -- attempt 1 fails (-3) -> retry 500ms
    t.eq(#rec.cancels, 1, "attempt 1 sent")
    t.eq(timers[2].ms, 500, "retry timer 500ms")
    timers[2]:fire() -- attempt 2 fails (-3), max retries=2 -> grace 1000ms
    t.eq(#rec.cancels, 2, "attempt 2 sent")
    t.eq(timers[3].ms, 1000, "grace timer 1000ms after retries exhausted")
    timers[3]:fire() -- grace expires -> timedout
    local state, o = wait()
    t.eq(state, "timedout", "timedout after cancel retries exhausted")
    t.eq(o.last_cancel_error.error_id, ctp.CTPC_E_RATE, "last_cancel_error keeps CTPC_E_RATE")

    -- cancel_timeout = 0 sends cancel and returns timedout immediately
    rec.cancel_rc = nil
    timers = {}
    local wait0 = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 0 })
    timers[1]:fire()
    t.eq(wait0(), "timedout", "cancel_timeout=0 returns timedout immediately")
    t.eq(#timers, 1, "no grace timer armed when cancel_timeout=0")
end

-- 15. Trading-day rollover clears instruments cache and settles lingering orders
do
    local S, rec = load_trader()
    local qcount = 0
    S.query_instrument = function (symbol)
        qcount = qcount + 1
        return { InstrumentID = symbol, ExchangeID = "CFFEX", PriceTick = 0.2 }
    end
    S.query_position = function () return {} end
    S.query_depth_market_data = function ()
        return { BidPrice1 = 3965.8, AskPrice1 = 3966.2, LastPrice = 3966,
                 UpperLimitPrice = DBL_MAX, LowerLimitPrice = DBL_MAX }
    end

    S.place("buy", "IF2611", 1, { dry_run = true })
    S.place("buy", "IF2611", 1, { dry_run = true })
    t.eq(qcount, 1, "instrument cached on same trading day")

    timers = {}
    local wait = spawn(S.trade, { symbol = "rb2601", price = 3500, volume = 1, timeout = 5000 })

    -- New trading day login resets book, settles lingering order, clears instruments cache
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspUserLogin", req_id = 10, is_last = true,
        field = { FrontID = 1, SessionID = 9, TradingDay = "20261103", UserID = "000001", MaxOrderRef = "0" },
    }
    service.on_idle()

    t.eq(wait(), "stopped", "rollover settles lingering order")
    t.eq(timers[1].active, false, "rollover cancels lingering order timer")
    S.place("buy", "IF2611", 1, { dry_run = true })
    t.eq(qcount, 2, "instrument cache cleared on new trading day")
end

-- 16. S.submit non-blocking insert (with tif/exchange_id), streaming hooks, and commission rate query
do
    local S, rec = load_trader()
    local trader = S._trader
    local captured_opts = nil
    trader.order_insert = function (self, symbol, price, volume, flag, opts)
        captured_opts = opts
        return { BrokerID = "9999", InvestorID = "000001", FrontID = 1, SessionID = 9,
            OrderRef = "000000000901", RequestID = 901 }
    end

    local order_events, trade_events = {}, {}
    S.on_order = function (o, kind) order_events[#order_events + 1] = kind .. ":" .. o.state end
    S.on_trade = function (o, tr) trade_events[#trade_events + 1] = tr.TradeID .. ":" .. (o and o.key or "nil") end

    local o, err = S.submit("IM2612", 6000.2, 1, ctp.THOST_FTDC_OF_Open, { tif = "IOC", exchange_id = "CFFEX" })
    t.eq(err, nil, "S.submit succeeds without yielding")
    t.eq(o and o.state, "submitted", "S.submit initial state")
    t.eq(captured_opts and captured_opts.tif, "IOC", "S.submit passes tif")
    t.eq(captured_opts and captured_opts.exchange_id, "CFFEX", "S.submit passes exchange_id")

    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder", req_id = -1, is_last = true,
        field = { FrontID = 1, SessionID = 9, OrderRef = "000000000901", ExchangeID = "CFFEX",
            OrderSysID = "SYS901", InstrumentID = "IM2612", Direction = ctp.THOST_FTDC_D_Buy,
            CombOffsetFlag = "0", LimitPrice = 6000.2, VolumeTotalOriginal = 1, VolumeTraded = 1,
            OrderStatus = ctp.THOST_FTDC_OST_AllTraded, OrderSubmitStatus = ctp.THOST_FTDC_OSS_Accepted },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnTrade", req_id = -1, is_last = true,
        field = { TradingDay = "20261103", ExchangeID = "CFFEX", TradeID = "TR901",
            OrderSysID = "SYS901", Direction = ctp.THOST_FTDC_D_Buy, Volume = 1, Price = 6000.2 },
    }
    service.on_idle()
    t.eq(order_events[1], "OnRtnOrder:filled", "on_order streaming hook fired")
    t.eq(trade_events[1], "TR901:" .. o.key, "on_trade streaming hook fired")

    -- query_instrument_commission_rate
    local cr_req_id = nil
    trader.req = function (self, name, fields)
        if name == "QryInstrumentCommissionRate" then
            cr_req_id = 902
            return 902
        end
        return 903
    end
    local wait_cr = spawn(S.query_instrument_commission_rate, "IM2612")
    local deadline = uv.now() + 2000
    while not cr_req_id and uv.now() < deadline do uv.run("once"); uv.update_time() end
    t.eq(cr_req_id, 902, "commission rate query sent")
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspQryInstrumentCommissionRate", req_id = 902, is_last = true,
        field = { InstrumentID = "IM", OpenRatioByMoney = 0.000023, CloseTodayRatioByMoney = 0.00023 },
    }
    service.on_idle()
    local cr = wait_cr()
    t.eq(cr and cr.CloseTodayRatioByMoney, 0.00023, "commission rate returned")

    -- query_only blocks S.submit
    local Sq = load_trader({ query_only = true })
    local qo, qerr = Sq.submit("IM2612", 6000.2, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(qo, nil, "query_only blocks S.submit")
    t.eq(qerr, "query only", "query_only S.submit error")
end

-- 17. S.on_order terminal deduplication, QryOrder hydration silencing startup replay, and RESUME pre-settlement fills
do
    local S, rec = load_trader()
    local order_events, trade_events = {}, {}
    S.on_order = function (o, kind)
        order_events[#order_events + 1] = o.key .. ":" .. kind .. ":" .. o.state
    end
    S.on_trade = function (o, tr)
        trade_events[#trade_events + 1] = tr.TradeID .. ":" .. (o and o.key or "nil")
    end

    -- 17a. Counter rejection double push (OnRspOrderInsert + OnErrRtnOrderInsert) fires S.on_order once
    local o1 = assert(S.submit("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open))
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspOrderInsert", req_id = o1.req_id,
        field = { OrderRef = o1.order_ref, InstrumentID = "rb2601" },
        rsp_info = { ErrorID = 31, ErrorMsg = "资金不足" },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnErrRtnOrderInsert", req_id = -1,
        field = { OrderRef = o1.order_ref, InstrumentID = "rb2601" },
        rsp_info = { ErrorID = 31, ErrorMsg = "资金不足" },
    }
    service.on_idle()
    t.eq(#order_events, 1, "double insert rejection fires on_order once")
    t.eq(order_events[1], "1:2:1:OnRspOrderInsert:rejected", "insert rejection event")

    -- 17b. Active updates fire every time; OnRtnTrade completing fill fires terminal on_order once,
    --      silencing trailing OnRtnOrder(AllTraded) and late cancel rejections
    order_events, trade_events = {}, {}
    local o2 = assert(S.submit("rb2601", 3500, 2, ctp.THOST_FTDC_OF_Open))
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(2, { OrderStatus = ctp.THOST_FTDC_OST_NoTradeQueueing, VolumeTotalOriginal = 2 }),
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  2", TradeID = "T201", Direction = BUY, Volume = 1 },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(2, { OrderStatus = ctp.THOST_FTDC_OST_PartTradedQueueing, VolumeTotalOriginal = 2, VolumeTraded = 1 }),
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  2", TradeID = "T202", Direction = BUY, Volume = 1 },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(2, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTotalOriginal = 2, VolumeTraded = 2 }),
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspOrderAction", req_id = 999,
        field = { ExchangeID = "SHFE", OrderSysID = "  2" },
        rsp_info = { ErrorID = 26, ErrorMsg = "报单已全成交" },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnErrRtnOrderAction", req_id = -1,
        field = { ExchangeID = "SHFE", OrderSysID = "  2" },
        rsp_info = { ErrorID = 26, ErrorMsg = "报单已全成交" },
    }
    service.on_idle()
    t.eq(#trade_events, 2, "both partial trades delivered to on_trade")
    t.eq(#order_events, 3, "two non-terminal working updates + single terminal filled event")
    t.eq(order_events[1], "1:2:2:OnRtnOrder:working", "initial working update")
    t.eq(order_events[2], "1:2:2:OnRtnOrder:working", "partial-fill working update")
    t.eq(order_events[3], "1:2:2:OnRtnTrade:filled", "terminal filled emitted once on completing trade")
    t.eq(o2.last_cancel_error and o2.last_cancel_error.error_id, 26, "late cancel error still recorded on book")

    -- 17c. QryOrder hydrates historical terminal orders silently (suppressing trailing Seq=0 replays),
    --      while emitting once for a pre-existing active order that reached terminal during hydration
    order_events = {}
    local o3 = assert(S.submit("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open))
    t.eq(o3.key, "1:2:3", "o3 active before QryOrder")

    local qry_sent = false
    S._trader.req = function (self, name)
        t.eq(name, "QryOrder", "QryOrder request sent")
        qry_sent = true
        return 701
    end
    local wait_qry = spawn(S.query_order)
    local deadline = uv.now() + 2000
    while not qry_sent and uv.now() < deadline do uv.run("once"); uv.update_time() end

    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspQryOrder", req_id = 701, is_last = false,
        field = {
            FrontID = 1, SessionID = 1, OrderRef = "000000000077",
            ExchangeID = "SHFE", OrderSysID = "  77", InstrumentID = "rb2601",
            VolumeTotalOriginal = 1, VolumeTraded = 1,
            OrderStatus = ctp.THOST_FTDC_OST_AllTraded,
        },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspQryOrder", req_id = 701, is_last = true,
        field = order_field(3, { OrderStatus = ctp.THOST_FTDC_OST_Canceled }),
    }
    service.on_idle()
    local rows = wait_qry()
    t.eq(#rows, 2, "QryOrder returned 2 rows")
    t.eq(#order_events, 1, "historical terminal 1:1:77 silent; active 1:2:3 emitted once")
    t.eq(order_events[1], "1:2:3:QryOrder:canceled", "active order settled by QryOrder emits terminal hook")

    -- Trailing Seq=0 startup replays for 1:1:77 and late OnRtnOrder for 1:2:3 must both stay silent
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = {
            FrontID = 1, SessionID = 1, OrderRef = "000000000077",
            ExchangeID = "SHFE", OrderSysID = "  77", InstrumentID = "rb2601",
            VolumeTotalOriginal = 1, VolumeTraded = 0,
            OrderStatus = ctp.THOST_FTDC_OST_NoTradeQueueing,
        },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = {
            FrontID = 1, SessionID = 1, OrderRef = "000000000077",
            ExchangeID = "SHFE", OrderSysID = "  77", InstrumentID = "rb2601",
            VolumeTotalOriginal = 1, VolumeTraded = 1,
            OrderStatus = ctp.THOST_FTDC_OST_AllTraded,
        },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(3, { OrderStatus = ctp.THOST_FTDC_OST_Canceled }),
    }
    service.on_idle()
    t.eq(#order_events, 1, "trailing replays after QryOrder hydration do not re-fire on_order")

    -- 17d. RESUME incremental fill arriving after OnRspUserLogin and BEFORE OnRspSettlementInfoConfirm
    --      (while status.state == "disconnected") is delivered without loss
    order_events, trade_events = {}, {}
    local o4 = assert(S.submit("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open))
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(4, { OrderStatus = ctp.THOST_FTDC_OST_NoTradeQueueing }),
    }
    service.on_idle()
    order_events = {}

    rec.ready = false
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnFrontDisconnected", req_id = -1, is_last = true,
        rsp_info = { ErrorID = 0x1001, ErrorMsg = "disconnect" },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspUserLogin", req_id = 20, is_last = true,
        field = { FrontID = 1, SessionID = 3, TradingDay = "20261102", UserID = "000001", MaxOrderRef = "0" },
    }
    -- Incremental RESUME packets arrive right after login, before settlement confirm sets state="ready"
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnTrade",
        field = { ExchangeID = "SHFE", OrderSysID = "  4", TradeID = "T401", Direction = BUY, Volume = 1 },
    }
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(4, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTraded = 1 }),
    }
    service.on_idle()
    t.eq(S.status().state, "disconnected", "still awaiting OnRspSettlementInfoConfirm")
    t.eq(trade_events[1], "T401:" .. o4.key, "pre-settlement RESUME trade delivered")
    t.eq(#order_events, 1, "pre-settlement RESUME terminal order delivered once")
    t.eq(order_events[1], "1:2:4:OnRtnTrade:filled", "terminal fill delivered before settlement confirm")
end

-- 18. S.close: single-direction close-only (never opens reverse position)
do
    local S, rec = load_trader()
    S.query_instrument = function (symbol)
        return { InstrumentID = symbol, ExchangeID = "SHFE", PriceTick = 1 }
    end
    S.query_depth_market_data = function ()
        return { BidPrice1 = 3500, AskPrice1 = 3501, LastPrice = 3500,
                 UpperLimitPrice = 3800, LowerLimitPrice = 3200 }
    end

    -- 18a. SHFE long position with both yesterday and today rows -> splits CloseYesterday + CloseToday
    local cur_positions = {
        { InstrumentID = "rb2601", PosiDirection = ctp.THOST_FTDC_PD_Long,
          PositionDate = ctp.THOST_FTDC_PSD_History, Position = 1, ShortFrozen = 0, LongFrozen = 0 },
        { InstrumentID = "rb2601", PosiDirection = ctp.THOST_FTDC_PD_Long,
          PositionDate = ctp.THOST_FTDC_PSD_Today, Position = 2, ShortFrozen = 0, LongFrozen = 0 },
        { InstrumentID = "rb2601", PosiDirection = ctp.THOST_FTDC_PD_Short,
          PositionDate = ctp.THOST_FTDC_PSD_History, Position = 2, ShortFrozen = 0, LongFrozen = 0 },
    }
    S.query_position = function () return cur_positions end

    local dry, derr = S.close("rb2601", "long", { dry_run = true })
    t.eq(derr, nil, "S.close dry_run succeeds")
    t.eq(dry.side, "sell", "closing long sells")
    t.eq(dry.dir, "long", "dir preserved")
    t.eq(dry.volume, 3, "closes full closable long")
    t.eq(dry.already_closed, false, "not already_closed")
    t.eq(#dry.legs, 2, "SHFE splits yd and td legs")
    t.eq(dry.legs[1].offset, ctp.THOST_FTDC_OF_CloseYesterday, "leg 1 close yesterday")
    t.eq(dry.legs[1].volume, 1, "leg 1 volume 1")
    t.eq(dry.legs[2].offset, ctp.THOST_FTDC_OF_CloseToday, "leg 2 close today")
    t.eq(dry.legs[2].volume, 2, "leg 2 volume 2")

    -- 18b. opts.volume clamps to available without ever opening reverse
    local clamp, cerr = S.close("rb2601", ctp.THOST_FTDC_PD_Short, { volume = 10, dry_run = true })
    t.eq(cerr, nil, "S.close with CTP PosiDirection byte succeeds")
    t.eq(clamp.side, "buy", "closing short buys")
    t.eq(clamp.volume, 2, "clamped to available short lots, never opens reverse")
    t.eq(#clamp.legs, 1, "single close leg")
    t.eq(clamp.legs[1].offset, ctp.THOST_FTDC_OF_CloseYesterday, "short yd leg")

    -- 18c. Live execution fills both legs
    local wait_close = spawn(S.close, "rb2601", "long")
    t.eq(#rec.inserts, 1, "first close leg sent")
    t.eq(rec.inserts[1].volume, -1, "sell 1 yd")
    t.eq(rec.inserts[1].flag, ctp.THOST_FTDC_OF_CloseYesterday, "first leg is CloseYesterday")
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTraded = 1 }),
    }
    service.on_idle()
    t.eq(#rec.inserts, 2, "second close leg sent after first filled")
    t.eq(rec.inserts[2].volume, -2, "sell 2 td")
    t.eq(rec.inserts[2].flag, ctp.THOST_FTDC_OF_CloseToday, "second leg is CloseToday")
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(2, { OrderStatus = ctp.THOST_FTDC_OST_AllTraded, VolumeTraded = 2 }),
    }
    service.on_idle()
    local res, rerr = wait_close()
    t.eq(rerr, nil, "S.close filled without error")
    t.eq(res.ok, true, "S.close ok")
    t.eq(res.volume, 3, "S.close total volume")

    -- 18d. Already closed (no held position in requested direction)
    cur_positions = {}
    local empty, eerr = S.close("rb2601", "long")
    t.eq(eerr, nil, "already closed is not an error")
    t.eq(empty.ok, true, "already closed ok")
    t.eq(empty.already_closed, true, "already_closed flag set")
    t.eq(empty.volume, 0, "already closed volume 0")

    -- 18e. All held lots frozen by existing closing orders
    cur_positions = {
        { InstrumentID = "rb2601", PosiDirection = ctp.THOST_FTDC_PD_Long,
          Position = 2, TodayPosition = 2, YdPosition = 0, ShortFrozen = 2, LongFrozen = 0 },
    }
    local frozen, ferr = S.close("rb2601", "long")
    t.eq(frozen, nil, "all frozen refuses close")
    t.eq(ferr, "all closing", "all frozen error message")

    -- 18f. Validation, query_only, and trading_locked gates
    local bad, berr = S.close("rb2601", "sideways")
    t.eq(bad, nil, "invalid dir rejected")
    t.eq(berr, "dir must be long or short", "invalid dir message")

    S.lock_trading("reconciling")
    local locked, lerr = S.close("rb2601", "long")
    t.eq(locked, nil, "trading_locked blocks S.close")
    t.eq(type(lerr) == "string" and lerr:find("trading locked", 1, true) ~= nil, true, "locked error")

    local Sq = load_trader({ query_only = true })
    Sq.query_instrument = S.query_instrument
    Sq.query_position = function () return cur_positions end
    Sq.query_depth_market_data = S.query_depth_market_data
    local qo, qerr = Sq.close("rb2601", "long")
    t.eq(qo, nil, "query_only blocks S.close")
    t.eq(qerr, "query only", "query_only error")
end

-- 19. Zombie working order auto-cancel on reconnect (>3s disconnect exhausts cancel_timeout)
do
    local S, rec = load_trader()
    timers = {}
    local order_events = {}
    S.on_order = function (o, kind)
        order_events[#order_events + 1] = o.key .. ":" .. kind .. ":" .. o.state
    end

    -- 18a. Confirmed working order times out during long disconnect -> auto-canceled on ready at 0ms
    local wait1, co1 = spawn(S.trade, {
        symbol = "rb2601", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 1000, cancel_retry_ms = 500, max_cancel_retries = 2,
    })
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_NoTradeQueueing }),
    }
    service.on_idle()

    -- Disconnect before fill timeout, and stay offline past the entire cancel_timeout budget
    rec.ready = false
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnFrontDisconnected", req_id = -1, is_last = true,
        rsp_info = { ErrorID = 0x1001, ErrorMsg = "disconnect" },
    }
    service.on_idle()

    timers[1]:fire() -- fill timeout (attempt 1 deferred) -> retry 500ms
    timers[2]:fire() -- attempt 2 deferred -> grace 500ms
    timers[3]:fire() -- grace expires -> wakes coroutine with "timedout"
    local st1, o1 = wait1()
    t.eq(st1, "timedout", "coroutine woken on time with timedout")
    t.eq(coroutine.status(co1), "dead", "caller coroutine finished")
    t.eq(o1.state, "cancel_timeout", "order enters cancel_timeout")
    t.eq(o1.cancel_wanted, true, "cancel_wanted recorded")
    t.eq(o1.cancel_sent, false, "no cancel sent while offline")
    t.eq(#rec.cancels, 0, "zero wire cancels while offline")

    -- Reconnect: OnRspSettlementInfoConfirm immediately sends the compensated cancel
    rec.ready = true
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspUserLogin", req_id = 30, is_last = true,
        field = { FrontID = 1, SessionID = 4, TradingDay = "20261102", UserID = "000001", MaxOrderRef = "0" },
    }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 31, is_last = true }
    service.on_idle()
    t.eq(#rec.cancels, 1, "reconnect ready immediately sends compensated cancel")
    t.eq(rec.cancels[1].key, "1:2:1", "compensated cancel targets stranded working order")
    t.eq(o1.cancel_sent, true, "cancel_sent now true")
    t.eq(o1.state, "canceling", "order state moved to canceling")

    -- Exchange confirms cancel -> terminal S.on_order fires once without double-resuming dead coroutine
    order_events = {}
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRtnOrder",
        field = order_field(1, { OrderStatus = ctp.THOST_FTDC_OST_Canceled }),
    }
    service.on_idle()
    t.eq(o1.state, "canceled", "stranded order cleanly reaches canceled")
    t.eq(o1.terminal, true, "stranded order is now terminal")
    t.eq(#order_events, 1, "terminal canceled hook emitted once")
    t.eq(order_events[1], "1:2:1:OnRtnOrder:canceled", "canceled event payload")

    -- 18b. Unconfirmed order (sent right before disconnect, raw == nil) does not blind-cancel on ready,
    --      then auto-cancels as soon as S.query_order discovers it alive on the counter
    timers = {}
    local wait2 = spawn(S.trade, {
        symbol = "rb2601", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 0,
    })
    rec.ready = false
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnFrontDisconnected", req_id = -1, is_last = true,
        rsp_info = { ErrorID = 0x1001, ErrorMsg = "disconnect" },
    }
    service.on_idle()
    timers[1]:fire()
    local st2, o2 = wait2()
    t.eq(st2, "timedout", "unconfirmed order timed out offline")
    t.eq(o2.raw, nil, "o2 has no counter confirmation yet")

    rec.ready = true
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspUserLogin", req_id = 32, is_last = true,
        field = { FrontID = 1, SessionID = 5, TradingDay = "20261102", UserID = "000001", MaxOrderRef = "0" },
    }
    rec.inbox[#rec.inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 33, is_last = true }
    service.on_idle()
    t.eq(#rec.cancels, 1, "ready did NOT blind-cancel unconfirmed o2")

    -- S.query_order reveals o2 actually made it to the exchange and is still queueing -> auto-cancels!
    local qry_sent = false
    S._trader.req = function (self, name)
        t.eq(name, "QryOrder", "QryOrder sent")
        qry_sent = true
        return 801
    end
    local wait_q = spawn(S.query_order)
    local deadline = uv.now() + 2000
    while not qry_sent and uv.now() < deadline do uv.run("once"); uv.update_time() end
    rec.inbox[#rec.inbox + 1] = {
        func_name = "OnRspQryOrder", req_id = 801, is_last = true,
        field = order_field(2, { OrderStatus = ctp.THOST_FTDC_OST_NoTradeQueueing }),
    }
    service.on_idle()
    wait_q()
    t.eq(#rec.cancels, 2, "QryOrder discovering o2 alive triggers compensated cancel")
    t.eq(rec.cancels[2].key, o2.key, "compensated cancel targets o2")
    t.eq(o2.cancel_sent, true, "o2 cancel_sent locked true")
end

t.done()
