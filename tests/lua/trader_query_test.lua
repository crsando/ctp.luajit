-- Offline tests of the query queue in lua/ctp/templates/trader.lua, with
-- service replaced by a stub and monotonic set_timeout timers driven by hand.
-- Run from the repository root: make test-lua.
package.path = "lua/?.lua;lua/?/init.lua;tests/lua/?.lua;" .. package.path

local t = require "check"
local uv = require "luv"
local ctp = require "ctp"

local timers = {} -- timers made by service.set_timeout, in order
local noop = function () end

package.loaded["service"] = {
    config = { server = { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p" } },
    uv = uv,
    log = { debug = noop, info = noop, warn = noop, error = noop },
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

local service = require "service"
local S = require "ctp.templates.trader"
local trader = S._trader

local function active_timer_count()
    local n = 0
    for i = 1, #timers do
        if timers[i].active or not timers[i].closed then
            n = n + 1
        end
    end
    return n
end

-- Run f(...) as a session; returns a function that waits (driving the uv
-- loop, at most 5 s) until it has finished and returns its results.
local function spawn(f, ...)
    local results
    local co = coroutine.create(function (...) results = { f(...) } end)
    assert(coroutine.resume(co, ...))
    return function ()
        local deadline = uv.now() + 5000
        while coroutine.status(co) ~= "dead" and uv.now() < deadline do
            uv.run("once")
            uv.update_time()
        end
        t.eq(coroutine.status(co), "dead", "session finished")
        return unpack(results or {})
    end
end

-- Drive the uv loop until cond() holds, at most 5 s.
local function wait_until(cond, label)
    local deadline = uv.now() + 5000
    while not cond() and uv.now() < deadline do
        uv.run("once")
        uv.update_time()
    end
    t.eq(cond(), true, label)
end

-- messages the template's on_idle will receive
local inbox = {}
trader.recv = function () return table.remove(inbox, 1) end

-- 0. queries before start fail at once; then start, as far as the template
--    can tell: the C side is never started, so req returns -100
do
    local wait = spawn(S.query_account)
    t.eq(select(2, wait()), "not started", "query before start")
    t.eq(#timers, 0, "no timeout armed before start")

    trader.start = function (self) return self end
    trader.is_ready = function () return true end
    local started = spawn(S.start)
    inbox[#inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 3, is_last = true }
    service.on_idle()
    t.eq(started(), true, "started")
    t.eq(active_timer_count(), 0, "start timer closed")
    timers = {}
end

-- 1. a request that cannot be sent fails at once, and its timer is closed
do
    local wait = spawn(S.query_account)
    local rst, err = wait()
    t.eq(rst, nil, "failed send: no result")
    t.eq(err, "trader not started", "failed send: error")
    t.eq(timers[#timers].closed, true, "failed send: timer closed")
    timers[#timers].cb() -- even raw cb after finish must not resume the finished session
end

-- 2. a bad field fails the request instead of blocking the queue
do
    local wait = spawn(S.query_instrument_margin_rate, string.rep("x", 100))
    local rst, err = wait()
    t.eq(rst, nil, "bad field: no result")
    t.eq(type(err) == "string" and err:find("longer than", 1, true) ~= nil, true, "bad field: error")
    t.eq(timers[#timers].closed, true, "bad field: timer closed")
    timers[#timers].cb()
end

-- 3. a timed-out request leaves the queue; its late response is ignored and
--    the next request gets its own response (skipping nil terminal field rows)
do
    local next_id = 100
    trader.req = function () next_id = next_id + 1; return next_id end

    local wait = spawn(S.query_account)
    wait_until(function () return next_id ~= 100 end, "request 100 sent")
    t.eq(timers[#timers].ms, 10000, "head query gets 10s exec timeout")
    timers[#timers]:fire()
    local rst, err = wait()
    t.eq(rst, nil, "timeout: nil result")
    t.eq(err, "timedout", "timeout: error")

    local wait2 = spawn(S.query_position)
    wait_until(function () return next_id ~= 101 end, "request 101 sent")
    t.eq(next_id, 102, "next request sent after a timeout")

    inbox[#inbox + 1] = { func_name = "OnRspQryTradingAccount", req_id = 101, is_last = true, field = {} }
    inbox[#inbox + 1] = { func_name = "OnRspQryInvestorPosition", req_id = 102, is_last = false,
        field = { InstrumentID = "rb2601" } }
    inbox[#inbox + 1] = { func_name = "OnRspQryInvestorPosition", req_id = 102, is_last = false,
        field = { InstrumentID = "sc2701" } }
    inbox[#inbox + 1] = { func_name = "OnRspQryInvestorPosition", req_id = 102, is_last = true,
        field = nil }
    service.on_idle()

    local pos = wait2()
    t.eq(type(pos) == "table" and #pos, 2, "response rows skip trailing nil field")
    t.eq(pos and pos[2] and pos[2].InstrumentID, "sc2701", "response field")
    t.eq(active_timer_count(), 0, "all query timers closed after completion")
    timers[#timers].cb()
end

-- 4. a disconnect fails the request waiting for its response at once; the
--    next one keeps its 60s queue timer across disconnect and upgrades to a
--    fresh 10s exec timer once ready again
do
    timers = {}
    local next_id = 200
    local ready = true
    trader.req = function () next_id = next_id + 1; return next_id end
    trader.is_ready = function () return ready end

    local wait = spawn(S.query_account)
    wait_until(function () return next_id ~= 200 end, "request 200 sent")
    local wait2 = spawn(S.query_position)
    t.eq(timers[1].ms, 10000, "head has 10s exec timer")
    t.eq(timers[2].ms, 60000, "queued query has 60s queue timer")
    t.eq(timers[2].active, true, "queued timer active")

    ready = false
    inbox[#inbox + 1] = { func_name = "OnFrontDisconnected", req_id = -1, is_last = true,
        rsp_info = { ErrorID = 0x1001, ErrorMsg = "disconnected" } }
    service.on_idle()
    t.eq(select(2, wait()), "disconnected", "in-flight query fails on disconnect")
    t.eq(timers[1].closed, true, "aborted in-flight timer closed")
    t.eq(timers[2].active, true, "queued query still waiting on queue timer")
    t.eq(S.status().state, "disconnected", "state after disconnect")

    -- reconnected: the queued query upgrades to a fresh 10s exec timer and completes
    ready = true
    inbox[#inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 4, is_last = true }
    service.on_idle()
    t.eq(S.status().reconnects, 1, "reconnect counted")
    t.eq(timers[2].closed, true, "60s queue timer closed on head promotion")
    t.eq(timers[3].ms, 10000, "fresh 10s exec timer armed on head promotion")
    wait_until(function () return next_id ~= 201 end, "request 201 sent")
    t.eq(next_id, 202, "queued query sent after reconnect")
    inbox[#inbox + 1] = { func_name = "OnRspQryInvestorPosition", req_id = 202, is_last = true, field = { InstrumentID = "ag2612" } }
    service.on_idle()
    local pos = wait2()
    t.eq(pos and pos[1] and pos[1].InstrumentID, "ag2612", "queued query result after reconnect")
    t.eq(active_timer_count(), 0, "all timers closed after reconnect query")
end

-- 5. An asynchronous 90 invalidates one attempt, including any partial rows.
do
    local sent = {}
    trader.req = function (_, name)
        sent[#sent + 1] = { name = name, at = uv.hrtime() }
        return 300 + #sent
    end
    local function response(name, id, last, field, error_id)
        inbox[#inbox + 1] = { func_name = name, req_id = id, is_last = last,
            field = field, rsp_info = error_id and { ErrorID = error_id, ErrorMsg = "retry" } }
        service.on_idle()
    end
    local function wait_sent(n)
        wait_until(function () return #sent == n end, "sent attempt " .. n)
    end
    local pos, acct = spawn(S.query_position), spawn(S.query_account)
    wait_sent(1)
    response("OnRspQryInvestorPosition", 301, false, { InstrumentID = "partial" })
    for i, name in ipairs({ "OnRspError", "OnRspQryInvestorPosition" }) do
        local at = uv.hrtime()
        response(name, 300 + i, true, nil, 90)
        wait_sent(i + 1)
        t.eq(sent[i + 1].name, "QryInvestorPosition", "retry keeps FIFO")
        t.eq(sent[i + 1].at - at >= 50e6, true, "retry waits 50ms after response")
        response("OnRspQryInvestorPosition", 300 + i, true, { InstrumentID = "late" })
    end
    response("OnRspQryInvestorPosition", 303, true, { InstrumentID = "fresh" })
    local rows = pos()
    t.eq(#rows, 1, "discard partial and late rows")
    t.eq(rows[1].InstrumentID, "fresh", "successful retry rows")
    wait_sent(4)
    t.eq(sent[4].at - sent[3].at >= 50e6, true, "space different queries")
    response("OnRspError", 304, true, nil, 90)
    timers[#timers]:fire()
    t.eq(select(2, acct()), "timedout", "timeout during retry delay")

    local next_query = spawn(S.query_position)
    wait_sent(5)
    t.eq(sent[5].name, "QryInvestorPosition", "expired query never retried")
    response("OnRspError", 305, true, nil, 91)
    t.eq(select(2, next_query()), "91 retry", "other errors terminate")

    local pending = spawn(S.query_position)
    wait_sent(6)
    response("OnRspError", 306, true, nil, 90)
    response("OnFrontDisconnected", -1, true)
    t.eq(select(2, pending()), "disconnected", "disconnect during retry delay")
    response("OnRspSettlementInfoConfirm", 4, true)
    local after_reconnect = spawn(S.query_account)
    wait_sent(7)
    t.eq(sent[7].name, "QryTradingAccount", "no retry after disconnect")
    response("OnRspQryTradingAccount", 307, true, { Balance = 7 })
    t.eq(after_reconnect().Balance, 7, "next query completes after reconnect")
    t.eq(active_timer_count(), 0, "no active timers left after 90 suite")
end

-- 6. Synchronous SDK client flow control (-2 CTPC_E_PENDING and -3 CTPC_E_RATE)
--    retries automatically instead of failing the query; -1 still fails at once.
do
    local orig_gettimeofday = uv.gettimeofday
    -- Mock wall-clock at 940ms into the second -> -3 should wait ~70ms (1000 - 940 + 10)
    uv.gettimeofday = function () return 1700000000, 940000 end

    local attempts = {}
    local script = { ctp.CTPC_E_PENDING, ctp.CTPC_E_RATE, 350 }
    trader.req = function (_, name)
        attempts[#attempts + 1] = { name = name, at = uv.hrtime() }
        return table.remove(script, 1)
    end

    local q = spawn(S.query_account)
    wait_until(function () return #attempts == 3 end, "retried -2 and -3 then sent")
    t.eq(attempts[2].at - attempts[1].at >= 50e6, true, "-2 waits at least 50ms")
    t.eq(attempts[3].at - attempts[2].at >= 65e6, true, "-3 waits past next second boundary")
    inbox[#inbox + 1] = { func_name = "OnRspQryTradingAccount", req_id = 350, is_last = true,
        field = { Balance = 888 } }
    service.on_idle()
    t.eq(q().Balance, 888, "query succeeds after -2 and -3 retries")

    -- Disconnect during -3 retry delay aborts immediately with "disconnected"
    script = { ctp.CTPC_E_RATE }
    attempts = {}
    local q_disc = spawn(S.query_account)
    wait_until(function () return #attempts == 1 end, "first attempt hit -3")
    inbox[#inbox + 1] = { func_name = "OnFrontDisconnected", req_id = -1, is_last = true }
    service.on_idle()
    t.eq(select(2, q_disc()), "disconnected", "disconnect during -3 retry aborts query")
    inbox[#inbox + 1] = { func_name = "OnRspSettlementInfoConfirm", req_id = 5, is_last = true }
    service.on_idle()

    -- Non-retryable -1 (CTPC_E_NETWORK) fails immediately without retry
    script = { ctp.CTPC_E_NETWORK }
    attempts = {}
    local q_net = spawn(S.query_account)
    local rst_net, err_net = q_net()
    t.eq(rst_net, nil, "-1 returns nil")
    t.eq(err_net, "network failure", "-1 fails immediately with network failure")
    t.eq(#attempts, 1, "-1 is not retried")

    uv.gettimeofday = orig_gettimeofday
    t.eq(active_timer_count(), 0, "no active timers after -2/-3 suite")
end

-- 7. query_order and query_trade automatically hydrate S._book
do
    local next_id = 380
    trader.req = function () next_id = next_id + 1; return next_id end

    local qo = spawn(S.query_order)
    wait_until(function () return next_id == 381 end, "QryOrder sent")
    inbox[#inbox + 1] = {
        func_name = "OnRspQryOrder", req_id = 381, is_last = true,
        field = {
            FrontID = 1, SessionID = 99, OrderRef = "000000000007",
            ExchangeID = "CFFEX", OrderSysID = "   707", InstrumentID = "IF2612",
            Direction = string.byte("0"), CombOffsetFlag = "0", LimitPrice = 4200,
            VolumeTotalOriginal = 1, VolumeTraded = 1,
            OrderStatus = string.byte("0"), OrderSubmitStatus = string.byte("3"),
        },
    }
    service.on_idle()
    local orders = qo()
    t.eq(#orders, 1, "query_order returns 1 row")
    local bo = S.order("1:99:7")
    t.eq(bo ~= nil and bo.state, "filled", "query_order auto-hydrates book")

    local qt = spawn(S.query_trade)
    wait_until(function () return next_id == 382 end, "QryTrade sent")
    inbox[#inbox + 1] = {
        func_name = "OnRspQryTrade", req_id = 382, is_last = true,
        field = {
            TradingDay = "20261028", ExchangeID = "CFFEX", TradeID = "T707",
            OrderSysID = "   707", Direction = string.byte("0"), Volume = 1, Price = 4200,
        },
    }
    service.on_idle()
    local trades = qt()
    t.eq(#trades, 1, "query_trade returns 1 row")
    t.eq(bo.volume_traded_by_trades, 1, "query_trade auto-hydrates book trades")
end

-- 8. S.stop() aborts BOTH the in-flight query and queued queries immediately without waiting 10s
do
    local next_id = 400
    trader.req = function () next_id = next_id + 1; return next_id end
    trader.stop = function (self) return self end

    local q1 = spawn(S.query_account)
    wait_until(function () return next_id == 401 end, "q1 sent before stop")
    local q2 = spawn(S.query_position)

    S.stop()
    t.eq(select(2, q1()), "stopped", "stop aborts in-flight query")
    t.eq(select(2, q2()), "stopped", "stop aborts queued query immediately")
    t.eq(next_id, 401, "queued query never sent after stop")
    t.eq(active_timer_count(), 0, "all query timers closed on stop")
end

t.done()
