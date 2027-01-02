--
-- 行情服务模板
--
--   S.start { timeout = ms }   连接并登录；成功返回 true，失败返回 nil, err（此时已经 stop）
--   S.subscribe(symbols)       记入订阅集合；已登录时立即订阅，否则登录后再订阅
--   S.unsubscribe(symbols)
--   S.status()                 状态、重连次数、最近一次错误等
--   S.trading_day()            最近一次登录返回的交易日（YYYYMMDD），未登录时为 nil
--   S.get_quotes()             最新成交价表 symbol -> LastPrice（向后兼容）
--   S.get_quote(symbol)        完整一档盘口表（按合约原地复用，零每 tick 分配）
--   S.get_books()              全部合约的一档盘口表 symbol -> quote_table
--   S.on_tick(tick)            每个 tick 调用一次，由使用者覆盖
--   S.on_state(state, prev, trading_day)  状态变化回调（stopped/starting/ready/disconnected，可选）
--   S.on_health_alert(kind, detail)  丢包增量或行情断流告警回调（可选）
--   S.check_health(now_ms)     检查丢包与行情断流并按需触发告警
--
-- 启动成功之后的断线由 CTP 自动重连、libctpc 自动重新登录，登录后按订阅集合
-- 重新订阅，不需要使用者处理。
--
local ctp = require "ctp"

local service = require "service"
local config = service.config; do
        assert(config.server, "no config.server")
        config.auto_disconnect = true
    end

local DEFAULT_START_TIMEOUT_MS = 10000
local SUBSCRIBE_BATCH = 100

local S = {}
local collector = ctp.new_collector(config.server)
    :async(service.get_async())
S._collector = collector -- expose

local quotes = {}        -- symbol -> LastPrice (backward-compatible)
local books = {}         -- symbol -> reusable L1 quote table (zero per-tick alloc)
local subscriptions = {} -- symbol -> true: 应当订阅的合约，跨重连保留
local health = {
    last_dropped = 0,
    last_tick_ms = nil,
    stall_ms = tonumber(config.stall_ms) or 0,
    stall_alerted = false,
}

local function now_ms()
    if service.uv and service.uv.now then
        return service.uv.now()
    end
    return os.time() * 1000
end

local function emit_health_alert(kind, detail)
    local fn = S.on_health_alert
    if type(fn) ~= "function" then return end
    local ok, err = pcall(fn, kind, detail)
    if not ok then
        service.log.error("collector | on_health_alert(%s) failed: %s", tostring(kind), tostring(err))
    end
end

-- state: stopped | starting | ready | disconnected
local status = {
    state = "stopped",
    since = os.time(),
    reconnects = 0,   -- 启动成功后重新登录的次数
    last_error = nil,
    tick_errors = 0,  -- S.on_tick 抛错的次数
    trading_day = nil, -- 最近一次登录返回的 TradingDay
}

local pending_start = nil -- { session, timer, done }

local function emit_state_hook(state, prev)
    local fn = S.on_state
    if type(fn) ~= "function" then return end
    local ok, err = pcall(fn, state, prev, status.trading_day)
    if not ok then
        service.log.error("collector | on_state(%s -> %s) failed: %s",
            tostring(prev), tostring(state), tostring(err))
    end
end

local function set_state(state)
    if status.state ~= state then
        local prev = status.state
        service.log.debug("collector | state %s -> %s", prev, state)
        status.state = state
        status.since = os.time()
        emit_state_hook(state, prev)
    end
end

local function fail(err)
    status.last_error = err
    service.log.error("collector | %s", err)
end

local function rsp_error(rsp)
    local info = rsp.rsp_info
    if info and info.ErrorID ~= 0 then
        return string.format("%d %s", info.ErrorID, info.ErrorMsg)
    end
    return nil
end

local function symbol_list(symbols)
    if type(symbols) == "string" then
        symbols = { symbols }
    end
    assert(type(symbols) == "table", "symbols: string or table of strings expected")
    for _, s in ipairs(symbols) do
        assert(type(s) == "string" and s ~= "", "symbols: string or table of strings expected")
    end
    return symbols
end

-- 分批发给 CTP；返回 true，或 nil, err（第一个失败的批次）
local function send(method, list)
    for i = 1, #list, SUBSCRIBE_BATCH do
        local batch = { unpack(list, i, math.min(i + SUBSCRIBE_BATCH - 1, #list)) }
        local rc, err = collector[method](collector, batch)
        if rc ~= 0 then
            err = string.format("%s failed: %s", method, err)
            fail(err)
            return nil, err
        end
    end
    return true
end

local function resubscribe()
    local list = {}
    for symbol in pairs(subscriptions) do list[#list + 1] = symbol end
    table.sort(list)
    if #list > 0 then
        service.log.info("collector | subscribing %d symbols", #list)
        send("subscribe", list)
    end
end

local function stop_collector()
    collector:stop()
    set_state("stopped")
end

-- start 只结束一次：登录成功、登录失败、超时或 stop，以先到者为准
local function finish_start(p, ok, err)
    if p.done then return end
    p.done = true
    pending_start = nil
    if p.timer then
        p.timer:stop()
        p.timer:close()
        p.timer = nil
    end
    if not ok then
        fail("start failed: " .. err)
        stop_collector()
    end
    service.resume_session(p.session, ok, err)
end

--
-- 事件处理（ctp_md_recv 的消息，见 ctpc.h）
--
local E = {}

function E.OnFrontConnected(rsp)
    service.log.debug("collector | front connected, logging in")
end

function E.OnRspUserLogin(rsp)
    if status.state == "stopped" then
        return -- 上一次运行留下的（stop 已清空队列，正常不会出现）
    end
    local err = rsp_error(rsp)
    if err then
        err = "login failed: " .. err
        if pending_start then
            finish_start(pending_start, nil, err)
        else
            -- 重连后登录被拒：CTP 不会再自动登录，直到下一次重连
            fail(err)
        end
        return
    end

    if status.state == "disconnected" then
        status.reconnects = status.reconnects + 1
        service.log.info("collector | logged in again (reconnect #%d)", status.reconnects)
    else
        service.log.info("collector | logged in")
    end
    local day = rsp.field and rsp.field.TradingDay
    if day and day ~= "" then status.trading_day = day end
    set_state("ready")
    resubscribe()
    if pending_start then
        finish_start(pending_start, true)
    end
end

function E.OnFrontDisconnected(rsp)
    local err = rsp_error(rsp) or "disconnected"
    status.last_error = err
    -- 启动中的断线不算失败：CTP 会重连，直到 start 超时
    if status.state == "ready" then
        service.log.warn("collector | %s, waiting for CTP to reconnect", err)
        set_state("disconnected")
    else
        service.log.debug("collector | %s", err)
    end
end

function E.OnRspSubMarketData(rsp)
    local err = rsp_error(rsp)
    if err then
        fail(string.format("subscribe %s failed: %s", rsp.field and rsp.field.InstrumentID or "?", err))
    end
end

function E.OnRspUnSubMarketData(rsp)
    local err = rsp_error(rsp)
    if err then
        fail(string.format("unsubscribe %s failed: %s", rsp.field and rsp.field.InstrumentID or "?", err))
    end
end

local FRONT_HANDSHAKE_ERR = 4040
local HANDSHAKE_HINT = " (check server.production: true for live/SimNow, false for eval fronts; or server.provider)"

function E.OnRspError(rsp)
    if status.state == "stopped" then return end
    local err = rsp_error(rsp) or "?"
    if rsp.rsp_info and rsp.rsp_info.ErrorID == FRONT_HANDSHAKE_ERR then
        err = "handshake failed: " .. err .. HANDSHAKE_HINT
        if pending_start then
            finish_start(pending_start, nil, err)
        else
            fail(err)
        end
        return
    end
    fail("error response: " .. err)
end

function E.OnRtnDepthMarketData(rsp)
    local tick = rsp.field
    if not tick then return end
    local sym = tick.InstrumentID
    local ts = now_ms()
    health.last_tick_ms = ts
    health.stall_alerted = false
    if sym then
        quotes[sym] = tick.LastPrice
        local b = books[sym]
        if not b then
            b = {}
            books[sym] = b
        end
        b.symbol = sym
        b.last = tick.LastPrice
        b.bid = tick.BidPrice1
        b.ask = tick.AskPrice1
        b.bid_vol = tick.BidVolume1
        b.ask_vol = tick.AskVolume1
        b.upper_limit = tick.UpperLimitPrice
        b.lower_limit = tick.LowerLimitPrice
        b.volume = tick.Volume
        b.turnover = tick.Turnover
        b.oi = tick.OpenInterest
        b.update_time = tick.UpdateTime
        b.update_millisec = tick.UpdateMillisec
        b.trading_day = tick.TradingDay
        b.recv_ts = ts
    end
    -- 这个 on_tick 有可能会被改变，我们每次要取最新的函数，然后pcall
    local ok, err = pcall(S.on_tick, tick)
    if not ok then
        status.tick_errors = status.tick_errors + 1
        if status.tick_errors == 1 or status.tick_errors % 1000 == 0 then
            service.log.error("collector | on_tick failed (%d times): %s", status.tick_errors, err)
        end
    end
end

--
-- service interfaces
--

-- opts.timeout: 等待登录的毫秒数，默认 10000
function S.start(opts)
    if status.state == "ready" or status.state == "disconnected" then
        return true -- 已经在运行；断线时由 CTP 重连
    end
    if status.state == "starting" then
        return nil, "already starting"
    end

    local timeout = opts and opts.timeout or DEFAULT_START_TIMEOUT_MS
    set_state("starting")
    status.last_error = nil
    status.reconnects = 0

    local ok, err = collector:start()
    if not ok then
        fail("start failed: " .. err)
        stop_collector()
        return nil, err
    end

    local p = { session = service.get_session(), done = false }
    -- set_timeout 的定时器触发后会自己关闭
    p.timer = service.set_timeout(timeout, function ()
            p.timer = nil
            finish_start(p, nil, "timedout")
        end)
    pending_start = p

    -- 由 E.OnRspUserLogin 或超时完成 resume
    return service.yield_session()
end

function S.stop()
    if pending_start then
        finish_start(pending_start, nil, "stopped")
    else
        stop_collector()
    end
    return true
end

function S.quit()
    S.stop()
    service.quit()
end

-- 返回 true，或 nil, err（CTP 拒绝了请求；合约仍留在集合里，重连后会再订阅）
function S.subscribe(symbols)
    local new = {}
    for _, symbol in ipairs(symbol_list(symbols)) do
        if not subscriptions[symbol] then
            subscriptions[symbol] = true
            new[#new + 1] = symbol
        end
    end
    if status.state == "ready" and #new > 0 then
        return send("subscribe", new)
    end
    return true
end

function S.unsubscribe(symbols)
    local gone = {}
    for _, symbol in ipairs(symbol_list(symbols)) do
        if subscriptions[symbol] then
            subscriptions[symbol] = nil
            quotes[symbol] = nil
            books[symbol] = nil
            gone[#gone + 1] = symbol
        end
    end
    if status.state == "ready" and #gone > 0 then
        return send("unsubscribe", gone)
    end
    return true
end

function S.status()
    local n = 0
    for _ in pairs(subscriptions) do n = n + 1 end
    return {
        state = status.state,
        since = status.since,
        connection = collector:state(), -- libctpc 的连接状态
        reconnects = status.reconnects,
        last_error = status.last_error,
        subscriptions = n,
        ticks_dropped = collector:ticks_dropped(),
        tick_errors = status.tick_errors,
        trading_day = status.trading_day,
    }
end

-- 夜盘登录返回的是下一个交易日；郑商所 tick 里的 TradingDay 夜盘填自然日，以这个为准
function S.trading_day()
    return status.trading_day
end

function S.get_quotes()
    return quotes
end

function S.get_quote(symbol)
    return books[symbol]
end

function S.get_books()
    return books
end

function S.set_stall_threshold(ms)
    health.stall_ms = tonumber(ms) or 0
    health.stall_alerted = false
end

-- 检查丢包增量与行情断流；可在外部定时巡检，也在 on_idle 后自动检查丢包增量。
function S.check_health(cur_ms)
    local ok = true
    local dropped = tonumber(collector:ticks_dropped()) or 0
    if dropped > health.last_dropped then
        local delta = dropped - health.last_dropped
        health.last_dropped = dropped
        ok = false
        emit_health_alert("ticks_dropped", { delta = delta, total = dropped })
    end
    if health.stall_ms > 0 and status.state == "ready" and next(subscriptions) ~= nil
        and health.last_tick_ms ~= nil then
        local tnow = cur_ms or now_ms()
        local idle = tnow - health.last_tick_ms
        if idle > health.stall_ms then
            ok = false
            if not health.stall_alerted then
                health.stall_alerted = true
                emit_health_alert("feed_stall", { idle_ms = idle, last_tick_ms = health.last_tick_ms })
            end
        end
    end
    return ok
end

-- placeholder
-- default implementation, needs reload
function S.on_tick(tick)
    -- do nothing
end

S.on_state = nil
S.on_health_alert = nil

function service.on_idle()
    while true do
        local rsp = collector:recv(false) -- non-blocking
        if rsp == nil then break end  -- no data, break while loop
        local handler = E[rsp.func_name]
        if handler then
            handler(rsp)
        else
            service.log.debug("collector | unhandled %s", rsp.func_name)
        end
    end
    local dropped = tonumber(collector:ticks_dropped()) or 0
    if dropped > health.last_dropped then
        local delta = dropped - health.last_dropped
        health.last_dropped = dropped
        emit_health_alert("ticks_dropped", { delta = delta, total = dropped })
    end
end


return S
