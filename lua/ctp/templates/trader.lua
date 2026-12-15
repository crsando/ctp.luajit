--
-- 交易服务模板
--
--   S.start { timeout = ms }   连接、认证、登录、结算确认；成功返回 true，
--                              失败返回 nil, err（此时已经 stop）
--   S.stop()
--   S.status()                 状态、会话、重连次数、最近一次错误
--   S.query_account() ...      查询，发送间隔至少 50ms
--   S.trade(...)               下单并等待终态（filled/canceled/rejected/failed/stopped）
--   S.cancel(key_or_order)     撤单（返回 req_id 或 nil, err）
--   S.orders() / S.order(key)  查询当日订单簿
--   S.place(side, symbol, n)   按净持仓下单：先平反向持仓再开仓，对手价让价，按交易所拆平今平昨
--   S.nuke()                   平掉全部持仓，规则同 place
--
-- config.query_only = true 时 trade / cancel / place / nuke 直接返回错误，不发任何报单（默认 false；place 的 dry_run 不受影响）。
--
-- 启动成功之后的断线由 CTP 自动重连、libctpc 自动重走登录链路；断线时正在
-- 执行的查询立即失败，排队中的查询等重新就绪后再发。
--
local inspect = require "inspect"
local ctp = require "ctp"
local rules = require "ctp.order_rules"
local order_book = require "ctp.order_book"

-- local service = require "lservice3" .input(...)
local service = require "service"
local scheduler = require "service.scheduler"
local uv = service.uv
local config = service.config; do 
        assert(config.server, "no config.server")
        config.auto_disconnect = true
    end

-- query only: 只允许 query，trade / nuke 直接返回错误，不发任何报单；默认 false
local QUERY_ONLY = config.query_only == true

-- S.place / S.nuke 的默认值
local DEFAULT_SLIP_TICKS = 2
local DEFAULT_TIMEOUT_MS = 5000

local function slice(t, k)
    if not t then return nil end
    local o = {}
    for i, e in ipairs(t) do 
        o[i] = e[k]
    end
    return o
end

--
-- internal procedure management
--
local R = {} -- handle trader response
local S = {} -- handle service request/response

--
-- global(per-service) variables
--
local server, trader; do
    server = config.server
    trader = ctp.new_trader(server)
        :async(service.get_async())
    S._trader = trader -- expose
end

local DEFAULT_START_TIMEOUT_MS = 10000

-- state: stopped | starting | ready | disconnected
local status = {
    state = "stopped",
    since = os.time(),
    reconnects = 0,  -- 启动成功后重新就绪的次数
    last_error = nil,
    session = nil,   -- 最近一次登录：FrontID / SessionID / TradingDay / UserID / MaxOrderRef
}

-- 合约的交易所和最小变动价位，当天不变，跨交易日登录时清空
local instruments = {}

--
-- warp query request/response
-- hard rule: one query at a time, a queue is used to ensure this
--
local QUERY_INTERVAL_NS = 50 * 1000000
local QUERY_NOT_READY = 90

local query = {
    start_index = 1,
    last_index = 0,
    max_length = 100,

    timer = uv.new_timer(),
    next_send_ns = 0,
    
    reorder = function(self)
            local s, e = self.start_index, self.last_index
            local n = self.last_index - self.start_index + 1

            local i = 1 
            while i <= n do 
                local tmp = self[self.start_index + i - 1]
                self[self.start_index + i - 1] = nil
                self[i] = tmp
                i = i + 1
            end

            self.start_index = 1 
            self.last_index = n
        end,

    -- entry point
    -- 一个request的链路是这样的
    -- lua 段发出request  -> trader:req(name) -> C-side 执行 ctp_trader_ReqXxx
    -- 此时在query:request() 中会coroutine.yield，把当前service的session挂起
    -- 进而等候OnRspXXXX，这个阶段会由service.on_idle给到handler去处理，如果发现是query类的，通过query:update()收集rsp_info等信息，
    -- 最后确认bLast = True后，通过resume_session，把执行回到对应的session
    -- 此时，在query:request()中，收到的是两个，一个err（0 表示成功），一个rst，后者rst是所有OnRspXXX的结果的一个table。
    --
    -- name 是 CTP 的请求名（ReqXxx 去掉 Req），fields 是请求结构体的字段，见 trader:req()
    request = function(self, name, fields)
            if status.state == "stopped" or status.state == "starting" then
                return "not started", nil
            end
            local co = service.get_session()

            local entity = {
                    session = co,
                    req_id = nil,
                    name = name,
                    fields = fields,
                    cache = {},
                    done = false,
                }

            -- 注意：我们这里永远只是enqueue，我们并不会在这里立即处理
            -- 定时器发送请求，on_idle 接收回报
            local _, enqueue_err = self:enqueue(entity)
            if enqueue_err then
                return enqueue_err, nil
            end

            self:process()

            -- request 的硬性约束：一个request最多接受等待10秒，否则强制结束，避免让一个session一直挂在那里
            scheduler:at(os.time() + 10, function()
                    self:finish(entity, "timedout")
                end)

            --
            -- 正常来说，这里是由 query:finish() 完成 resume
            --
            local err, rst = service.yield_session()

            if err ~= 0 then
                return err, nil
            end

            -- 正常返回值的处理

            --
            -- 现在的策略是：把rst进行一些处理后再返回
            -- 由于rst这里其实是包含了各种rsp_info, req_id之类的东西的，所以我们需要去除，只保留field
            --
            local body = slice(rst, "field")

            -- 需要自己决定是否只取第一个返回结果
            return err, body
        end,

    -- exit point
    -- 一个请求只结束一次：最后一条回报、发送失败、超时，以先到者为准，之后的都忽略。
    -- err: 0 表示成功，否则是错误信息
    finish = function(self, entity, err, rst)
            if entity.done then return end
            entity.done = true
            if self:first() == entity then
                self:dequeue()
                self:process()
            end
            service.resume_session(entity.session, err, rst)
        end,

    -- 断线：正在等回报的请求不会再有回报，立即失败；还没发出的留在队列里
    abort_inflight = function(self, err)
            local q = self:first()
            if q and (q.req_id or q.retrying) and not q.done then
                self:finish(q, err)
            end
        end,

    -- 停止：中止队头及全部排队中的查询，避免挂起等待 10 秒超时
    abort_all = function(self, err)
            local q = self:first()
            while q do
                if q.done then
                    self:dequeue()
                else
                    self:finish(q, err)
                end
                q = self:first()
            end
        end,

    enqueue = function(self, entity)
            -- check
            if self.start_index == 1 and self.last_index >= self.max_length then 
                return 0, "too many queries"
            end 

            if self.last_index >= self.max_length then 
                self:reorder()
            end

            -- enqueue first, then process on idle
            do 
                self.last_index = self.last_index + 1
                self[self.last_index] = entity
            end
        end,

    dequeue = function(self)
            self[self.start_index] = nil 
            self.start_index = self.start_index + 1
        end,

    first = function(self)
            if self.last_index >= self.start_index then 
                return self[self.start_index]
            else 
                return nil
            end
        end,

    -- send the real ctp request/query by trader
    process = function(self)
            local q = self:first()
            while q and q.done do
                self:dequeue()
                q = self:first()
            end
            if not q or q.req_id or self.timer:is_active() then return end
            if status.state ~= "ready" or not trader:is_ready() then return end

            local delay_ms = math.max(0, math.ceil((self.next_send_ns - uv.hrtime()) / 1000000))
            self.timer:start(delay_ms, 0, function()
                -- The head may have timed out or the connection may have changed.
                if self:first() ~= q or uv.hrtime() < self.next_send_ns then
                    return self:process()
                end
                if status.state ~= "ready" or not trader:is_ready() then return end
                local ok, rc, err = pcall(trader.req, trader, q.name, q.fields)
                self.next_send_ns = uv.hrtime() + QUERY_INTERVAL_NS
                if not ok then
                    self:finish(q, rc)
                elseif rc < 0 then
                    self:finish(q, err)
                else
                    q.req_id = rc
                end
            end)
        end,

    -- 当我们从Trader接收到OnRspXXX这类消息的时候，Update对应的Request Cache，如果is_last，则self:finish完成一个request的处理。
    update = function (self, rsp)
            local q = self:first()

            if not q then return end

            -- check request id for a match, ignore if not matched
            if not q.req_id or q.req_id ~= rsp.req_id then
                service.log.debug("req_id not match, ignore reponse | %s | req_id : %d", rsp.func_name, rsp.req_id)
                return 
            end

            local info = rsp.rsp_info
            if info and info.ErrorID == QUERY_NOT_READY then
                service.log.debug("trader | %s req_id=%d ErrorID=90, retry in 50ms", q.name, q.req_id)
                q.req_id = nil
                q.cache = {}
                q.retrying = true
                self.next_send_ns = uv.hrtime() + QUERY_INTERVAL_NS
                self:process()
                return
            elseif info and info.ErrorID ~= 0 then
                self:finish(q, string.format("%d %s", info.ErrorID, info.ErrorMsg or ""))
                return
            end

            -- cache rst
            do 
                q.cache[#(q.cache) + 1] = rsp
            end

            -- finish query
            if rsp.is_last == true then 
                self:finish(q, 0, q.cache)
            end
        end,
} -- end query object definitions

--
-- 启动与连接状态
--
local function set_state(state)
    if status.state ~= state then
        service.log.debug("trader | state %s -> %s", status.state, state)
        status.state = state
        status.since = os.time()
    end
end

local function fail(err)
    status.last_error = err
    service.log.error("trader | %s", err)
end

local function rsp_error(rsp)
    local info = rsp.rsp_info
    if info and info.ErrorID ~= 0 then
        return string.format("%d %s", info.ErrorID, info.ErrorMsg)
    end
    return nil
end

local pending_start = nil -- { session, timer, done }
local run_actions -- defined with the order book executor below

local function stop_trader()
    set_state("stopped")
    if query.timer and not query.timer:is_closing() then
        query.timer:stop()
    end
    trader:stop()
    query:abort_all("stopped")
    S._book:on_stop("stopped")
    run_actions()
end

-- start 只结束一次：就绪、登录链路某一步失败、超时或 stop，以先到者为准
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
        -- 超时本身说明不了原因，附上启动期间最后一个错误（如前置握手失败）
        fail("start failed: " .. err .. (p.last_error and (", last error: " .. p.last_error) or ""))
        stop_trader()
    end
    service.resume_session(p.session, ok, err)
end

-- 登录链路中的一步失败：启动中则 start 失败；重连中则只能等 CTP 下一次重连
local function chain_failed(step, err)
    if status.state == "stopped" then return end -- 上一次运行留下的
    err = step .. " failed: " .. err
    if pending_start then
        finish_start(pending_start, nil, err)
    else
        fail(err .. " (waiting for the next reconnect)")
    end
end

function R.OnFrontConnected(rsp)
    service.log.debug("trader | front connected, authenticating")
end

function R.OnRspAuthenticate(rsp)
    local err = rsp_error(rsp)
    if err then return chain_failed("authenticate", err) end
    service.log.debug("trader | authenticated, logging in")
end

function R.OnRspUserLogin(rsp)
    local err = rsp_error(rsp) or (rsp.field == nil and "no login response" or nil)
    if err then return chain_failed("login", err) end
    local f = rsp.field
    status.session = {
        FrontID = f.FrontID,
        SessionID = f.SessionID,
        TradingDay = f.TradingDay,
        UserID = f.UserID,
        MaxOrderRef = f.MaxOrderRef,
    }
    if S._book:on_login(f.FrontID, f.SessionID, f.TradingDay) then
        instruments = {}
        run_actions()
        service.log.info("trader | new trading day %s, order book reset", f.TradingDay)
    end
    service.log.debug("trader | logged in, FrontID %d SessionID %d TradingDay %s, confirming settlement",
        f.FrontID, f.SessionID, f.TradingDay)
end

function R.OnRspSettlementInfoConfirm(rsp)
    local err = rsp_error(rsp)
    if err then return chain_failed("settlement confirm", err) end
    if status.state == "stopped" then
        return -- 上一次运行留下的（stop 已清空队列，正常不会出现）
    end
    if status.state == "disconnected" then
        status.reconnects = status.reconnects + 1
        service.log.info("trader | ready again (reconnect #%d), SessionID %s",
            status.reconnects, status.session and status.session.SessionID)
    else
        service.log.info("trader | ready")
    end
    set_state("ready")
    query:process()
    if pending_start then
        finish_start(pending_start, true)
    end
end

function R.OnFrontDisconnected(rsp)
    local err = rsp_error(rsp) or "disconnected"
    status.last_error = err
    if pending_start then pending_start.last_error = err end
    -- 启动中的断线不算失败：CTP 会重连，直到 start 超时
    if status.state == "ready" then
        service.log.warn("trader | %s, waiting for CTP to reconnect", err)
        set_state("disconnected")
        if query.timer and not query.timer:is_closing() then
            query.timer:stop()
        end
    else
        service.log.debug("trader | %s", err)
    end
    query:abort_inflight("disconnected")
end

-- opts.timeout: 等待就绪的毫秒数，默认 10000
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
    status.session = nil

    local ok, err = trader:start()
    if not ok then
        fail("start failed: " .. err)
        stop_trader()
        return nil, err
    end

    local p = { session = service.get_session(), done = false }
    -- set_timeout 的定时器触发后会自己关闭
    p.timer = service.set_timeout(timeout, function ()
            p.timer = nil
            finish_start(p, nil, "timedout")
        end)
    pending_start = p

    -- 由 R.OnRspSettlementInfoConfirm、登录链路失败或超时完成 resume
    return service.yield_session()
end

function S.stop()
    if pending_start then
        finish_start(pending_start, nil, "stopped")
    else
        stop_trader()
    end
    return true
end

function S.status()
    local session = status.session
    return {
        state = status.state,
        since = status.since,
        connection = trader:state(), -- libctpc 的连接状态
        reconnects = status.reconnects,
        last_error = status.last_error,
        front_id = session and session.FrontID,
        session_id = session and session.SessionID,
        trading_day = session and session.TradingDay,
        user_id = session and session.UserID,
    }
end

--
-- query interfaces
--

function S.query_account()
    local err, rst = query:request("QryTradingAccount")
    if rst and rst[1] then 
        return rst[1]
    else 
        return nil, err
    end
end

--[[
/////////////////////////////////////////////////////////////////////////
///TFtdcPosiDirectionType是一个持仓多空方向类型
/////////////////////////////////////////////////////////////////////////
///净
#define THOST_FTDC_PD_Net '1'
///多头
#define THOST_FTDC_PD_Long '2'
///空头
#define THOST_FTDC_PD_Short '3'
]]
function S.query_position()
    local err, rst = query:request("QryInvestorPosition")
    if not rst then
        return nil, err
    end
    return rst
end

function S.query_instrument_margin_rate(symbol)
    local err, rst = query:request("QryInstrumentMarginRate", { InstrumentID = symbol })
    if rst and rst[1] then 
        return rst[1]
    else 
        return nil, err
    end
end

function S.query_instrument(symbol)
    service.log.debug("S.query_instrument | %s", symbol)
    symbol = symbol or ""

    local err, rst = query:request("QryInstrument", { InstrumentID = symbol })

    if not rst then return nil, err end

    -- 由于当前我们只关心期货数据，不关心期权，所以这里做一个非常简单的过滤
    local info = {}; do 
        for _, entry in ipairs(rst) do 
            if entry.ProductClass == ctp.THOST_FTDC_PC_Futures then 
                table.insert(info ,entry)
            end
        end
    end

    rst = info

    if symbol == "" then
        return rst
    else
        for _, entry in ipairs(rst) do
            if entry.InstrumentID == symbol then
                return entry
            end
        end
        return {}
    end
end

-- 柜台的行情快照（盘口、涨跌停价），用于给报单定价；查不到时返回 nil, err
-- 部分柜台对 InstrumentID 做前缀匹配（会把同前缀期权一起返回），必须按合约名精确匹配
function S.query_depth_market_data(symbol)
    local err, rst = query:request("QryDepthMarketData", { InstrumentID = symbol })
    if rst then
        for _, entry in ipairs(rst) do
            if entry.InstrumentID == symbol then
                return entry
            end
        end
    end
    return nil, (err and err ~= 0) and err or "no market data"
end

-- 当日成交（CTP 只返回当前交易日的成交），可选按合约过滤；没有成交时返回空表
function S.query_trade(symbol)
    local err, rst = query:request("QryTrade", symbol and { InstrumentID = symbol } or nil)
    if not rst then
        return nil, err
    end
    return rst
end

-- 当日委托，可选按合约过滤；没有委托时返回空表
function S.query_order(symbol)
    local err, rst = query:request("QryOrder", symbol and { InstrumentID = symbol } or nil)
    if not rst then
        return nil, err
    end
    return rst
end

--
-- Unified Order State Machine Executor
--
-- 全部订单状态流转（含 canceling、两阶段超时、撤单重试、停止/跨日结算）都在
-- ctp.order_book（纯 Lua，可离线测试）中决策；这里只是一个极薄的动作执行器，
-- 负责把状态机吐出的动作落地到 libuv 定时器、trader:order_cancel 和 on_settle 回调。
--
local book = order_book.new()
local order_timers = {} -- order.key -> uv timer handle
S._book = book -- expose (tests)

local function clear_order_timer(key)
    local tm = order_timers[key]
    if tm then
        order_timers[key] = nil
        tm:stop()
        tm:close()
    end
end

local function arm_order_timer(key, ms)
    clear_order_timer(key)
    local tm
    tm = service.set_timeout(ms, function ()
        if order_timers[key] == tm then
            order_timers[key] = nil
        end
        book:on_timer(key)
        run_actions()
    end)
    order_timers[key] = tm
end

local function is_retryable_cancel_rc(rc)
    return rc == ctp.CTPC_E_NETWORK
        or rc == ctp.CTPC_E_PENDING
        or rc == ctp.CTPC_E_RATE
end

local function send_cancel_request(o)
    if status.state ~= "ready" or not trader:is_ready() then
        local retryable = (status.state == "disconnected" or status.state == "starting")
        local err = "trader not ready (" .. tostring(status.state) .. ")"
        service.log.warn("trader | order cancel %s deferred: %s", o.key, err)
        book:on_cancel_send_failed(o.key, err, retryable)
        return nil, err
    end
    service.log.debug("trader | order cancel %s | %s | %s+%s",
        o.key, tostring(o.symbol), tostring(o.exchange_id or ""), tostring(o.order_sys_id or ""))
    local ok, rc, err = pcall(trader.order_cancel, trader, o)
    if not ok then
        local msg = tostring(rc)
        service.log.warn("trader | order cancel %s error: %s", o.key, msg)
        book:on_cancel_send_failed(o.key, msg, false)
        return nil, msg
    end
    if rc == nil then
        local msg = tostring(err or "cancel failed")
        service.log.warn("trader | order cancel %s failed: %s", o.key, msg)
        book:on_cancel_send_failed(o.key, msg, false)
        return nil, msg
    end
    if type(rc) == "number" and rc < 0 then
        local msg = tostring(err or ctp.strerror(rc))
        service.log.warn("trader | order cancel %s failed: %s", o.key, msg)
        book:on_cancel_send_failed(o.key, msg, is_retryable_cancel_rc(rc), rc)
        return nil, msg
    end
    if type(rc) == "number" and rc > 0 then
        book:on_cancel_sent(o.key, rc)
    end
    return rc
end

run_actions = function ()
    while true do
        local actions = book:drain_actions()
        if #actions == 0 then break end
        for i = 1, #actions do
            local act = actions[i]
            if act.type == "set_timer" then
                arm_order_timer(act.key, act.ms)
            elseif act.type == "clear_timer" then
                clear_order_timer(act.key)
            elseif act.type == "send_cancel" then
                send_cancel_request(act.order)
            elseif act.type == "settle" then
                local o = act.order
                service.log.debug("trader | order %s settled -> %s (state=%s, %s)",
                    o.key, tostring(act.result), tostring(o.state), tostring(o.reason or ""))
                local cb = o.on_settle
                if cb then
                    o.on_settle = nil
                    cb(act.result, o)
                end
            end
        end
    end
end

local function is_finite_number(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function validate_order_args(symbol, price, volume, flag)
    if type(symbol) ~= "string" or symbol == "" then
        return "symbol must be a non-empty string"
    end
    if not is_finite_number(price) or price < 0 then
        return "price must be a non-negative finite number"
    end
    if not is_finite_number(volume) or volume == 0 or volume % 1 ~= 0 then
        return "volume must be a non-zero integer"
    end
    if type(flag) == "number" then
        if not is_finite_number(flag) or flag < 0 or flag > 255 or flag % 1 ~= 0 then
            return "flag must be a char byte or 1-character string"
        end
    elseif type(flag) ~= "string" or #flag ~= 1 then
        return "flag must be a char byte or 1-character string"
    end
    return nil
end

local function parse_trade_opts(opts)
    if opts == nil then return {}, nil end
    if type(opts) ~= "table" then
        return nil, "opts must be a table"
    end
    local out = {}
    if opts.timeout ~= nil then
        local v = tonumber(opts.timeout)
        if not is_finite_number(v) or v <= 0 then
            return nil, "timeout must be a positive finite number"
        end
        out.timeout = v
    end
    if opts.cancel_timeout ~= nil then
        local v = tonumber(opts.cancel_timeout)
        if not is_finite_number(v) or v < 0 then
            return nil, "cancel_timeout must be a non-negative finite number"
        end
        out.cancel_timeout = v
    end
    if opts.cancel_retry_ms ~= nil then
        local v = tonumber(opts.cancel_retry_ms)
        if not is_finite_number(v) or v <= 0 then
            return nil, "cancel_retry_ms must be a positive finite number"
        end
        out.cancel_retry_ms = v
    end
    if opts.max_cancel_retries ~= nil then
        local v = tonumber(opts.max_cancel_retries)
        if not is_finite_number(v) or v < 1 or v % 1 ~= 0 then
            return nil, "max_cancel_retries must be a positive integer"
        end
        out.max_cancel_retries = v
    end
    if opts.on_settle ~= nil then
        if type(opts.on_settle) ~= "function" then
            return nil, "on_settle must be a function"
        end
        out.on_settle = opts.on_settle
    end
    return out, nil
end

local order = {
    -- 发出一笔报单并登记到统一订单状态机，不等待；参数错误、发不出去或未就绪时返回 nil, err。
    -- opts 可选：timeout, cancel_timeout, cancel_retry_ms, max_cancel_retries, on_settle
    insert = function (self, symbol, price, volume, flag, opts)
        local arg_err = validate_order_args(symbol, price, volume, flag)
        if arg_err then
            service.log.warn("trader | order insert %s rejected: %s", tostring(symbol), arg_err)
            return nil, arg_err
        end
        local parsed_opts, opt_err = parse_trade_opts(opts)
        if not parsed_opts then
            service.log.warn("trader | order insert %s rejected: %s", tostring(symbol), opt_err)
            return nil, opt_err
        end
        if status.state ~= "ready" or not trader:is_ready() then
            local err = "trader not ready (" .. tostring(status.state) .. ")"
            service.log.warn("trader | order insert %s refused: %s", tostring(symbol), err)
            return nil, err
        end
        local ok, id, err = pcall(trader.order_insert, trader, symbol, price, volume, flag)
        if not ok then
            local msg = tostring(id)
            service.log.warn("trader | order insert %s error: %s", tostring(symbol), msg)
            return nil, msg
        end
        if not id then
            service.log.warn("trader | order insert %s failed: %s", tostring(symbol), tostring(err))
            return nil, err
        end
        if type(id) ~= "table" or not order_book.make_key(id.FrontID, id.SessionID, id.OrderRef) then
            local msg = "order_insert returned invalid order identity"
            service.log.error("trader | order insert %s: %s", tostring(symbol), msg)
            return nil, msg
        end
        -- 确保 book 知道当前会话（例如未走登录事件的离线测试）
        if not book.session then
            book:on_login(id.FrontID, id.SessionID, status.session and status.session.TradingDay)
        end
        local o = book:create {
            front_id = id.FrontID,
            session_id = id.SessionID,
            order_ref = id.OrderRef,
            broker_id = id.BrokerID,
            investor_id = id.InvestorID,
            symbol = symbol,
            direction = volume > 0 and ctp.THOST_FTDC_D_Buy or ctp.THOST_FTDC_D_Sell,
            offset = flag,
            price = price,
            volume = math.abs(volume),
            timeout = parsed_opts.timeout,
            cancel_timeout = parsed_opts.cancel_timeout,
            cancel_retry_ms = parsed_opts.cancel_retry_ms,
            max_cancel_retries = parsed_opts.max_cancel_retries,
            on_settle = parsed_opts.on_settle,
        }
        book:mark_submitted(o.key, id.RequestID)
        run_actions()
        service.log.debug("trader | order inserted %s | req_id=%s", o.key, tostring(id.RequestID))
        return o
    end,

    -- 发起撤单（支持传入 order 表或 key）；发送成功后进入 canceling，最终终态以 OnRtnOrder 为准。
    -- 返回 req_id（>0）或 nil, err。
    cancel = function (self, target)
        local o = type(target) == "string" and book:get(target) or target
        if type(o) ~= "table" or not o.key then
            return nil, "unknown order"
        end
        if o.terminal then
            return nil, "order already " .. tostring(o.state)
        end
        local rc, err = send_cancel_request(o)
        run_actions()
        return rc, err
    end,

    -- 下单并等待状态机 settle：
    --   trade(symbol, price, volume, flag)
    --   trade({ symbol = ..., price = ..., volume = ..., flag = ..., timeout = ms, cancel_timeout = ms })
    -- 返回结果字符串（"filled" | "canceled" | "rejected" | "failed" | "timedout" | "stopped"）和 order 记录。
    trade = function (self, ...)
        local symbol, price, volume, flag
        local n_args = select("#", ...)
        local args = { ... }
        local raw_opts = nil

        if n_args == 1 and type(args[1]) == "table" then
            args = args[1]
            symbol, price, volume, flag = args.symbol, args.price, args.volume, args.flag
            raw_opts = {
                timeout = args.timeout,
                cancel_timeout = args.cancel_timeout,
                cancel_retry_ms = args.cancel_retry_ms,
                max_cancel_retries = args.max_cancel_retries,
            }
        elseif n_args == 4 then
            symbol, price, volume, flag = ...
        else
            return "failed", { state = "failed", terminal = true, reason = "invalid args" }
        end

        price = price == nil and 0.0 or price
        flag = flag == nil and ctp.THOST_FTDC_OF_Open or flag

        local arg_err = validate_order_args(symbol, price, volume, flag)
        if arg_err then
            return "failed", { state = "failed", terminal = true, symbol = symbol, reason = arg_err }
        end

        local parsed_opts, opt_err = parse_trade_opts(raw_opts)
        if not parsed_opts then
            return "failed", { state = "failed", terminal = true, symbol = symbol, reason = opt_err }
        end

        local co = service.get_session()
        parsed_opts.on_settle = function (result, entry)
            service.resume_session(co, result, entry)
        end
        local o, err = self:insert(symbol, price, volume, flag, parsed_opts)
        if not o then
            return "failed", {
                state = "failed",
                terminal = true,
                symbol = symbol,
                price = price,
                volume_original = math.abs(volume),
                volume_traded = 0,
                trades = {},
                reason = tostring(err),
            }
        end

        return service.yield_session()
    end,
}
S._order = order -- expose (tests)

function R.OnRtnOrder(rsp)
    book:on_rtn_order(rsp.field)
    run_actions()
end

function R.OnRtnTrade(rsp)
    local _, _, dup = book:on_rtn_trade(rsp.field)
    if dup then
        service.log.debug("trader | duplicate trade ignored")
        return
    end
    run_actions()
end

function R.OnRspOrderInsert(rsp)
    book:on_rsp_order_insert(rsp.field, rsp.rsp_info, rsp.req_id)
    run_actions()
end

function R.OnErrRtnOrderInsert(rsp)
    book:on_err_rtn_order_insert(rsp.field, rsp.rsp_info)
    run_actions()
end

local function handle_action_error(fn, rsp)
    local o, err_id, reason = book:on_order_action_error(rsp.field, rsp.rsp_info, rsp.req_id)
    if err_id or reason then
        service.log.warn("trader | %s for %s: %s", fn, o and o.key or "?", tostring(reason))
    end
    run_actions()
end

function R.OnRspOrderAction(rsp)
    handle_action_error("OnRspOrderAction", rsp)
end

function R.OnErrRtnOrderAction(rsp)
    handle_action_error("OnErrRtnOrderAction", rsp)
end

function R.OnRspUserPasswordUpdate(rsp)
    local err = rsp_error(rsp)
    if err then
        service.log.warn("trader | password update failed: %s", err)
    else
        service.log.info("trader | password updated")
    end
end

-- Handle Error
function R.OnRspError(rsp)
    local err = rsp_error(rsp)
    service.log.debug("R.OnRspError: %s", inspect(rsp))
    if pending_start and err then
        pending_start.last_error = err
    end
    query:update(rsp)
end

--
-- Fundemental Stuffs
--

function S.quit()
    service.log.debug("trader is quitting")
    if trader then 
        S.stop()
        trader = nil
    end
    if query.timer and not query.timer:is_closing() then
        query.timer:stop()
        query.timer:close()
    end
    service.quit()
end

-- main loop
-- process trader internal messages
function service.on_idle()
    -- process trader messages
    while (trader ~= nil) do 
        local rsp = trader:recv(false) -- non-blocking
        if rsp then 
            -- process trader messages
            local handler = R[rsp.func_name] or function (rsp) query:update(rsp) end 
            local ok, err = pcall(handler, rsp)
            if not ok then
                service.log.error("trader | handling %s failed: %s", rsp.func_name, err)
            end
        else 
            -- exit idle status when there is no remaing messages
            return 
        end
    end
end

--
-- 按意图下单：S.place / S.nuke
--
-- 定价和开平的规则在 ctp.order_rules（纯函数，可离线测试）；这里只负责查询和按腿下单。

-- 合约的交易所和最小变动价位，当天不变，查一次就缓存（跨交易日时在 OnRspUserLogin 清空）
local function instrument(symbol)
    local i = instruments[symbol]
    if i then return i end
    local e = S.query_instrument(symbol)
    if not e or e.InstrumentID ~= symbol then return nil, "unknown instrument " .. tostring(symbol) end
    i = { ExchangeID = e.ExchangeID, PriceTick = e.PriceTick }
    instruments[symbol] = i
    return i
end

-- 生成报单计划；positions 可以由调用方给出（nuke 已经查过）
local function plan(side, symbol, volume, opts, positions)
    if side ~= "buy" and side ~= "sell" then return nil, "side must be buy or sell" end
    if type(symbol) ~= "string" or symbol == "" then return nil, "symbol must be a non-empty string" end
    if not is_finite_number(volume) or volume <= 0 or volume % 1 ~= 0 then
        return nil, "volume must be a positive integer"
    end
    if opts.slip_ticks ~= nil and (not is_finite_number(opts.slip_ticks) or opts.slip_ticks < 0) then
        return nil, "slip_ticks must be a non-negative finite number"
    end
    if not opts.dry_run then
        local _, opt_err = parse_trade_opts(opts)
        if opt_err then return nil, opt_err end
    end
    local inst, err = instrument(symbol)
    if not inst then return nil, err end
    if not positions then
        positions = S.query_position()
        if not positions then return nil, "query_position failed" end
    end
    local legs, c = rules.close_plan(positions, symbol, side, inst.ExchangeID, volume, opts)
    local md
    md, err = S.query_depth_market_data(symbol)
    if not md then return nil, "query_depth_market_data: " .. tostring(err) end
    local price
    price, err = rules.aggressive_price(md, inst.PriceTick, side, opts.slip_ticks or DEFAULT_SLIP_TICKS)
    if not price then return nil, err .. " for " .. symbol end
    return {
        side = side, symbol = symbol, volume = volume, exchange = inst.ExchangeID,
        price = price, legs = legs, closable = c,
        market = { bid = md.BidPrice1, ask = md.AskPrice1, last = md.LastPrice, time = md.UpdateTime },
    }
end

-- 依次下每条腿；某条腿没有完全成交就停下
local function execute(p, opts)
    p.ok = true
    for i, leg in ipairs(p.legs) do
        leg.msg, leg.entry = order:trade {
            symbol = p.symbol, price = p.price, flag = leg.offset,
            volume = p.side == "buy" and leg.volume or -leg.volume,
            timeout = opts.timeout or DEFAULT_TIMEOUT_MS,
            cancel_timeout = opts.cancel_timeout,
            cancel_retry_ms = opts.cancel_retry_ms,
            max_cancel_retries = opts.max_cancel_retries,
        }
        if leg.msg ~= "filled" then
            local detail = leg.entry and (leg.entry.reason
                or (leg.entry.last_cancel_error and leg.entry.last_cancel_error.reason))
            local why = detail and (tostring(leg.msg) .. ": " .. detail) or tostring(leg.msg)
            p.ok, p.error = false, string.format("leg %d (%s %d): %s", i,
                rules.OFFSET_NAME[leg.offset], leg.volume, why)
            break
        end
    end
    return p
end

-- 按净持仓下 volume 手：先平反向持仓，剩下的再开仓（持有 2 手多时 sell 3
-- = 平 2 手多 + 开 1 手空）。上期所/能源中心默认先平昨再平今。
-- 报单价为对手价让 slip_ticks 个价位（不超过涨跌停），限价当日有效，
-- timeout 毫秒内没成交就撤单。
--   opts.slip_ticks        默认 2
--   opts.timeout           每条腿的超时（毫秒），默认 5000
--   opts.close_today_first 上期所/能源中心先平今
--   opts.dry_run           只返回计划，不发报单（query_only 时也可以用）
-- 返回计划表 { side, symbol, volume, exchange, price, legs, closable, market,
-- ok, error }，每条腿 { offset, volume, msg, entry }；下单前就失败时返回 nil, err。
function S.place(side, symbol, volume, opts)
    if opts ~= nil and type(opts) ~= "table" then return nil, "opts must be a table" end
    opts = opts or {}
    if QUERY_ONLY and not opts.dry_run then return nil, "query only" end
    local p, err = plan(side, symbol, volume, opts)
    if not p then return nil, err end
    if opts.dry_run then return p end
    return execute(p, opts)
end

-- 平掉全部持仓，规则同 S.place（不会开新仓）。已被平仓挂单占用的部分跳过。
-- 返回每个合约每个方向的结果列表；query_only 时返回 nil, "query only"
function S.nuke(opts)
    if QUERY_ONLY then return nil, "query only" end
    if opts ~= nil and type(opts) ~= "table" then return nil, "opts must be a table" end
    opts = opts or {}
    local _, opt_err = parse_trade_opts(opts)
    if opt_err then return nil, opt_err end
    if opts.slip_ticks ~= nil and (not is_finite_number(opts.slip_ticks) or opts.slip_ticks < 0) then
        return nil, "slip_ticks must be a non-negative finite number"
    end
    local positions = S.query_position()
    if not positions then return nil, "query_position failed" end

    local seen, results = {}, {}
    for _, e in ipairs(positions) do
        local key = e.InstrumentID .. ":" .. tostring(e.PosiDirection)
        if (e.Position or 0) > 0 and not seen[key] then
            seen[key] = true
            local side = e.PosiDirection == ctp.THOST_FTDC_PD_Long and "sell" or "buy"
            local inst, err = instrument(e.InstrumentID)
            local r
            if inst then
                local c = rules.closable(positions, e.InstrumentID, e.PosiDirection, inst.ExchangeID)
                local n = c.yd + c.td
                if n > 0 then
                    r, err = plan(side, e.InstrumentID, n, opts, positions)
                    if r then r = execute(r, opts) end
                else
                    err = "all closing"
                end
            end
            results[#results + 1] = r or { side = side, symbol = e.InstrumentID, ok = false, error = err }
        end
    end
    return results
end

-- 返回 state, order（同 order:trade）；query_only 时返回 "query only", nil
function S.trade(...)
    if QUERY_ONLY then return "query only", nil end
    return order:trade(...)
end

-- 撤单（传 order 表或 order.key）；query_only 时返回 nil, "query only"
function S.cancel(target)
    if QUERY_ONLY then return nil, "query only" end
    return order:cancel(target)
end

function S.orders()
    return book:all()
end

function S.order(key)
    return book:get(key)
end

return S