-- Offline tests of the start logic in lua/ctp/templates/trader.lua: the login
-- chain (authenticate, log in, confirm settlement) is fed as libctpc would
-- queue it, with service stubbed and the start timeout fired by hand. Run
-- from the repository root: make test-lua.
package.path = "lua/?.lua;lua/?/init.lua;tests/lua/?.lua;" .. package.path

local t = require "check"
local uv = require "luv"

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
        local timer = { ms = ms, cb = cb, active = true }
        function timer:stop() self.active = false end
        function timer:close() self.closed = true end
        function timer:fire() if self.active then self.active = false; self.closed = true; self.cb() end end
        timers[#timers + 1] = timer
        return timer
    end,
}

local service = require "service"
local S = require "ctp.templates.trader"
local trader = S._trader

-- the trader, minus libctpc's network side
local inbox = {}
local calls = {}
local start_result = { trader }
trader.start = function (self) calls[#calls + 1] = "start"; return unpack(start_result) end
trader.stop = function (self) calls[#calls + 1] = "stop"; inbox = {}; return self end
trader.recv = function () return table.remove(inbox, 1) end

local function feed(...)
    for _, e in ipairs({ ... }) do
        local func_name, error_id, field = unpack(e)
        inbox[#inbox + 1] = {
            func_name = func_name, req_id = -1, is_last = true, field = field,
            rsp_info = error_id and { ErrorID = error_id, ErrorMsg = "msg" } or nil,
        }
    end
    service.on_idle()
end

local function take_calls()
    local c = table.concat(calls, "; ")
    calls = {}
    return c
end

local function spawn(...)
    local results
    local co = coroutine.create(function (...) results = { S.start(...) } end)
    assert(coroutine.resume(co, ...))
    return co, function () return unpack(results or {}) end
end

local LOGIN = { FrontID = 1, SessionID = 1234, TradingDay = "20261028", UserID = "000001", MaxOrderRef = "12" }
local CHAIN = { { "OnFrontConnected" }, { "OnRspAuthenticate", 0, {} }, { "OnRspUserLogin", 0, LOGIN } }

-- 1. the whole chain: start returns once the settlement is confirmed
do
    local co, results = spawn()
    t.eq(S.status().state, "starting", "state while starting")
    t.eq(timers[#timers].ms, 10000, "default start timeout")
    local _, results2 = spawn()
    t.eq(select(2, results2()), "already starting", "concurrent start")

    feed(unpack(CHAIN))
    t.eq(coroutine.status(co), "suspended", "not ready before the settlement confirm")
    feed({ "OnRspSettlementInfoConfirm", 0, {} })
    t.eq(results(), true, "start succeeds")
    t.eq(timers[#timers].active, false, "start timeout cancelled")
    local st = S.status()
    t.eq(st.state, "ready", "state ready")
    t.eq(st.session_id, 1234, "session id")
    t.eq(st.trading_day, "20261028", "trading day")
    t.eq(st.user_id, "000001", "user id")

    local _, again = spawn()
    t.eq(again(), true, "start while running")
    t.eq(take_calls(), "start", "one API start")
end

-- 2. reconnect: a new session, counted; a refused login on reconnect is
--    recorded and the template waits for the next reconnect
do
    feed({ "OnFrontDisconnected", 0x2001 })
    t.eq(S.status().state, "disconnected", "state after disconnect")
    feed(CHAIN[1], CHAIN[2], { "OnRspUserLogin", 0, { FrontID = 1, SessionID = 5678, TradingDay = "20261028" } },
        { "OnRspSettlementInfoConfirm", 0, {} })
    local st = S.status()
    t.eq(st.state, "ready", "ready after reconnect")
    t.eq(st.reconnects, 1, "reconnect counted")
    t.eq(st.session_id, 5678, "new session after reconnect")

    feed({ "OnFrontDisconnected", 0x1001 }, CHAIN[1], CHAIN[2], { "OnRspUserLogin", 3 })
    st = S.status()
    t.eq(st.state, "disconnected", "still disconnected after a refused login")
    t.eq(st.last_error ~= nil and st.last_error:find("login failed: 3", 1, true) ~= nil, true, "refused login recorded")
    t.eq(take_calls(), "", "no stop on a refused login after start")

    S.stop()
    t.eq(take_calls(), "stop", "stop")
    t.eq(S.status().state, "stopped", "stopped")
end

-- 3. each step of the chain can fail start; the API is stopped
for _, case in ipairs {
    { { CHAIN[1], { "OnRspAuthenticate", 63 } }, "authenticate failed: 63" },
    { { CHAIN[1], CHAIN[2], { "OnRspUserLogin", 3 } }, "login failed: 3" },
    { { CHAIN[1], CHAIN[2], CHAIN[3], { "OnRspSettlementInfoConfirm", 1 } }, "settlement confirm failed: 1" },
    { { CHAIN[1], { "OnRspAuthenticate", -1 } }, "authenticate failed: -1" }, -- request not sent
    { { CHAIN[1], { "OnRspError", 4040 } }, "handshake failed: 4040 msg (check server.production:" },
} do
    local events, want = case[1], case[2]
    local _, results = spawn()
    feed(unpack(events))
    local ok, err = results()
    t.eq(ok, nil, want .. ": start fails")
    t.eq(type(err) == "string" and err:find(want, 1, true) ~= nil, true, want .. ": error " .. tostring(err))
    t.eq(take_calls(), "start; stop", want .. ": stopped")
    t.eq(S.status().state, "stopped", want .. ": state")
end

-- 4. timeout: disconnects while starting are not failures; the timer is
do
    local co, results = spawn { timeout = 500 }
    t.eq(timers[#timers].ms, 500, "custom start timeout")
    feed({ "OnFrontDisconnected", 0x1001 }, CHAIN[1], { "OnRspError", 7 })
    t.eq(coroutine.status(co), "suspended", "still waiting after a disconnect")
    timers[#timers]:fire()
    t.eq(select(2, results()), "timedout", "start timed out")
    t.eq(S.status().last_error, "start failed: timedout, last error: 7 msg", "cause of the timeout kept")
    t.eq(take_calls(), "start; stop", "stopped after timeout")
    feed({ "OnRspSettlementInfoConfirm", 0, {} }, { "OnRspUserLogin", 3 }) -- stale: ignored
    t.eq(S.status().state, "stopped", "stale events after stop ignored")
end

-- 5. stop while starting; the API cannot be created
do
    local _, results = spawn()
    S.stop()
    t.eq(select(2, results()), "stopped", "start ended by stop")
    timers[#timers]:fire() -- cancelled: must not resume anything
    t.eq(take_calls(), "start; stop", "stop while starting")

    start_result = { nil, "ctp_trader_start failed" }
    local _, results2 = spawn()
    t.eq(select(2, results2()), "ctp_trader_start failed", "API start failure")
    t.eq(take_calls(), "start; stop", "stopped after API start failure")
    start_result = { trader }
end

-- 6. trading_locked order gate: lock_on_connect locks order insertion on connect & reconnect
--    while keeping queries and cancels completely unobstructed; unlock_trading checks SessionID.
do
    local req_log = {}
    local req_seq = 100
    local cancels = {}
    local inserts = 0
    trader.is_ready = function () return true end
    trader.req = function (self, name, fields)
        req_seq = req_seq + 1
        req_log[#req_log + 1] = { id = req_seq, name = name }
        return req_seq
    end
    trader.order_insert = function (self, symbol, price, volume, flag)
        inserts = inserts + 1
        local cur = S.status()
        return {
            BrokerID = "9999", InvestorID = "000001",
            FrontID = cur.front_id or 1, SessionID = cur.session_id or 1234,
            OrderRef = string.format("%012d", inserts), RequestID = 900 + inserts,
        }
    end
    trader.order_cancel = function (self, o)
        cancels[#cancels + 1] = o.key
        return 990 + #cancels
    end
    local function pump_uv_until(cond)
        local deadline = uv.now() + 2000
        while not cond() and uv.now() < deadline do
            uv.run("once")
            uv.update_time()
        end
    end

    local state_hist = {}
    local last_hook_sess = nil
    S.on_state = function (ns, ps, sess)
        state_hist[#state_hist + 1] = ps .. "->" .. ns
        if ns == "ready" then last_hook_sess = sess end
    end

    local _, results = spawn { lock_on_connect = true }
    feed(unpack(CHAIN))
    feed({ "OnRspSettlementInfoConfirm", 0, {} })
    t.eq(results(), true, "start finishes immediately upon settlement confirm")
    local st = S.status()
    t.eq(st.state, "ready", "transport state is ready")
    t.eq(st.trading_locked, true, "trading_locked is true on connect")
    t.eq(st.lock_reason, "awaiting unlock", "lock_reason is awaiting unlock")
    t.eq(last_hook_sess ~= nil and last_hook_sess.SessionID, 1234, "on_state receives session")

    -- Order submission is blocked while locked
    local sub_o, sub_err = S.submit("IM2612", 6000.2, 1, "0")
    t.eq(sub_o, nil, "submit refused while trading_locked")
    t.eq(sub_err:find("trading locked", 1, true) ~= nil, true, "submit error reports trading locked")
    local nuke_r, nuke_err = S.nuke()
    t.eq(nuke_r, nil, "nuke refused while trading_locked")
    t.eq(nuke_err:find("trading locked", 1, true) ~= nil, true, "nuke error reports trading locked")

    -- Queries work unobstructed while trading_locked!
    local acct_res
    local qco = coroutine.create(function () acct_res = S.query_account() end)
    assert(coroutine.resume(qco))
    pump_uv_until(function () return #req_log >= 1 end)
    t.eq(req_log[1].name, "QryTradingAccount", "query sent while trading_locked")
    inbox[#inbox + 1] = { func_name = "OnRspQryTradingAccount", req_id = req_log[1].id, is_last = true,
        field = { Balance = 5000000 } }
    service.on_idle()
    t.eq(acct_res and acct_res.Balance, 5000000, "query succeeds while trading_locked")

    -- Wrong / nil SessionID refuses unlock
    local u_ok, u_err = S.unlock_trading(nil)
    t.eq(u_ok, nil, "unlock_trading(nil) refused")
    t.eq(u_err:find("session_id mismatch", 1, true) ~= nil, true, "nil session_id error")
    u_ok, u_err = S.unlock_trading(9999)
    t.eq(u_ok, nil, "unlock_trading(wrong) refused")
    t.eq(S.status().trading_locked, true, "still locked after wrong session_id")

    -- Matching SessionID unlocks trading
    t.eq(S.unlock_trading(1234), true, "unlock_trading(1234) succeeds")
    t.eq(S.status().trading_locked, false, "trading_locked cleared")
    local live_order = S.submit("IM2612", 6000.2, 1, "0")
    t.eq(live_order ~= nil, true, "submit succeeds once unlocked")

    -- Manual lock_trading blocks new submits, but S.cancel on live working order STILL works!
    t.eq(S.lock_trading("risk_circuit_breaker"), true, "manual lock_trading")
    t.eq(S.status().trading_locked, true, "locked by risk_circuit_breaker")
    t.eq(S.status().lock_reason, "risk_circuit_breaker", "custom lock reason")
    t.eq(select(1, S.submit("IM2612", 6000.2, 1, "0")), nil, "submit blocked by manual lock")
    local c_rc = S.cancel(live_order)
    t.eq(type(c_rc) == "number" and c_rc > 0, true, "cancel ALWAYS allowed even while trading_locked")
    t.eq(#cancels, 1, "cancel sent to trader")

    -- Disconnect & reconnect under new SessionID=5678 re-locks and rejects stale SessionID=1234
    t.eq(S.unlock_trading(1234), true, "unlock before disconnect")
    feed({ "OnFrontDisconnected", 0x1001 })
    t.eq(S.status().trading_locked, true, "disconnect immediately locks trading")
    t.eq(S.status().lock_reason, "disconnected", "lock_reason is disconnected")

    feed(CHAIN[1], CHAIN[2],
        { "OnRspUserLogin", 0, { FrontID = 1, SessionID = 5678, TradingDay = "20261028", UserID = "000001" } },
        { "OnRspSettlementInfoConfirm", 0, {} })
    t.eq(S.status().state, "ready", "ready on new session 5678")
    t.eq(S.status().trading_locked, true, "still locked on new session 5678 awaiting reconciliation")
    t.eq(select(1, S.unlock_trading(1234)), nil, "stale session 1234 cannot unlock session 5678")
    t.eq(S.unlock_trading(5678), true, "new session 5678 unlocks trading")
    t.eq(#state_hist > 0, true, "on_state hook observed transitions")

    S.on_state = nil
    S.stop()
end

t.done()
