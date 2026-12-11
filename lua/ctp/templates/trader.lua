--
-- 交易服务模板
--
--   S.start { timeout = ms }   连接、认证、登录、结算确认；成功返回 true，
--                              失败返回 nil, err（此时已经 stop）
--   S.stop()
--   S.status()                 状态、会话、重连次数、最近一次错误
--   S.query_account() ...      查询，按 1 次/秒流控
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

--
-- warp query request/response
-- hard rule: one query at a time, a queue is used to ensure this
--
local query = {
    start_index = 1,
    last_index = 0,
    max_length = 100,

    timer = uv.new_timer(),
    timer_wall_ms = nil,
    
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
            -- 所有的处理在on_idle里头进行流量控制
            local _, enqueue_err = self:enqueue(entity)
            if enqueue_err then
                return enqueue_err, nil
            end

            -- 这个process本质是在维护一个timer
            -- 如果query中有东西，那么每隔interval_ms就执行一次
            -- 否则就停止timer
            -- 此处的目的是如果还有东西的话，保证timer会继续执行下去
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
            end
            service.resume_session(entity.session, err, rst)
        end,

    -- 断线：正在等回报的请求不会再有回报，立即失败；还没发出的留在队列里
    abort_inflight = function(self, err)
            local q = self:first()
            if q and q.req_id and not q.done then
                self:finish(q, err)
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
            -- 两次查询之间的最小间隔
            local interval_ms = 1000

            local function get_current_ms()
                local sec, usec = uv.gettimeofday()
                -- sec 是秒，usec 是微秒
                return sec * 1000 + math.floor(usec / 1000)
            end

            local function process_step() 
                -- 我们在这里强制检查
                -- 若trader尚未ready，什么都不做，继续保留在其中
                if not trader:is_ready() then return 0 end
                local q = self:first()
                -- 已经结束（超时）的请求直接丢弃
                while q and q.done do
                    self:dequeue()
                    q = self:first()
                end
                if q and (not q.req_id) then 
                    -- 设置下一次query的最小时间戳，当前时间+1s
                    self.timer_wall_ms = get_current_ms() + interval_ms
                    local ok, rc, err = pcall(trader.req, trader, q.name, q.fields)

                    if not ok then
                        self:finish(q, rc) -- 请求名或字段错误
                    elseif rc < 0 then
                        self:finish(q, err) -- 没有发出去，不会有回报
                    else
                        q.req_id = rc
                    end

                    return 1 -- did something
                else 
                    return 0 -- did nothing
                end
            end

            if not self.timer:is_active() then 
                local curr_ms = get_current_ms()
                local delta_ms; do 
                        delta_ms = (self.timer_wall_ms or curr_ms) - curr_ms
                        delta_ms = (delta_ms > 0) and delta_ms or 0
                    end
                
                self.timer:start(delta_ms, interval_ms, function()
                        if not self:first() then 
                            self.timer:stop()
                        else 
                            process_step()
                        end
                    end)
            end
        end,

    -- 当我们从Trader接收到OnRspXXX这类消息的时候，Update对应的Request Cache，如果is_last，则self:finish完成一个request的处理。
    update = function (self, rsp)
            local q = self:first()

            if not q then return end

            -- check request id for a match, ignore if not matched
            if not ( q.req_id == rsp.req_id ) then 
                service.log.debug("req_id not match, ignore reponse | %s | req_id : %d", rsp.func_name, rsp.req_id)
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
local abort_order_waiters -- defined with the order book below

local function stop_trader()
    query:abort_inflight("stopped")
    abort_order_waiters("stopped")
    trader:stop()
    set_state("stopped")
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
    if pending_start then
        finish_start(pending_start, true)
    end
end

function R.OnFrontDisconnected(rsp)
    local err = rsp_error(rsp) or "disconnected"
    status.last_error = err
    if pending_start then pending_start.last_error = err end
    query:abort_inflight("disconnected")
    -- 启动中的断线不算失败：CTP 会重连，直到 start 超时
    if status.state == "ready" then
        service.log.warn("trader | %s, waiting for CTP to reconnect", err)
        set_state("disconnected")
    else
        service.log.debug("trader | %s", err)
    end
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

    local ok, rst = query:request("QryInstrument", { InstrumentID = symbol })

    if not rst then return nil end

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
-- Order Book & Coroutine Waiters
--
-- 状态机与账本在 ctp.order_book（纯函数式表操作，可离线测试）；
-- 这里只负责挂起/唤醒协程、超时撤单定时器以及把回报喂给 book。
--
local book = order_book.new()
local waiters = {} -- order.key -> { session = co, timer = timer_or_nil }
S._book = book -- expose (tests)

local function close_timer(w)
    if w.timer then
        w.timer:stop()
        w.timer:close()
        w.timer = nil
    end
end

local function wake_waiter(key, state, entry)
    local w = waiters[key]
    if not w then return end
    waiters[key] = nil
    close_timer(w)
    service.resume_session(w.session, state, entry)
end

abort_order_waiters = function (reason)
    local snapshot = {}
    for k, w in pairs(waiters) do
        snapshot[k] = w
    end
    waiters = {}
    for k, w in pairs(snapshot) do
        close_timer(w)
        service.resume_session(w.session, reason, book:get(k))
    end
end

local function handle_order_update(o, became_terminal)
    if o and became_terminal then
        service.log.debug("trader | order %s -> %s (%s)", o.key, o.state, tostring(o.reason or ""))
        wake_waiter(o.key, o.state, o)
    end
end

local order = {
    -- 发出一笔报单并登记到当日订单簿，不等待；发不出去时返回 nil, err
    insert = function (self, symbol, price, volume, flag)
        local id, err = trader:order_insert(symbol, price, volume, flag)
        if not id then
            service.log.warn("trader | order insert %s failed: %s", tostring(symbol), tostring(err))
            return nil, err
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
        }
        book:mark_submitted(o.key, id.RequestID)
        service.log.debug("trader | order inserted %s | req_id=%s", o.key, tostring(id.RequestID))
        return o
    end,

    -- 发起撤单（支持传入 order 表或 key）；不改订单状态，最终状态以 OnRtnOrder 为准。
    -- 返回 req_id（>0）或 nil, err。
    cancel = function (self, target)
        local o = type(target) == "string" and book:get(target) or target
        if not o then
            return nil, "unknown order"
        end
        if o.terminal then
            return nil, "order already " .. tostring(o.state)
        end
        service.log.debug("trader | order cancel %s | %s | %s+%s",
            o.key, tostring(o.symbol), tostring(o.exchange_id or ""), tostring(o.order_sys_id or ""))
        local rc, err = trader:order_cancel(o)
        if type(rc) == "number" and rc < 0 then
            service.log.warn("trader | order cancel %s failed: %s", o.key, tostring(err))
            return nil, err
        end
        if type(rc) == "number" and rc > 0 then
            book:register_cancel(rc, o.key)
        end
        return rc
    end,

    -- 下单并等待进入终态：
    --   trade(symbol, price, volume, flag)
    --   trade({ symbol = ..., price = ..., volume = ..., flag = ..., timeout = ms })
    -- 返回终态字符串（"filled" | "canceled" | "rejected" | "failed" | "stopped"）和 order 记录。
    trade = function (self, ...)
        local symbol, price, volume, flag
        local n_args = select("#", ...)
        local args = { ... }

        if n_args == 1 and type(args[1]) == "table" then
            args = args[1]
            symbol, price, volume, flag = args.symbol, args.price, args.volume, args.flag
        elseif n_args == 4 then
            symbol, price, volume, flag = ...
        else
            return "failed", { state = "failed", terminal = true, reason = "invalid args" }
        end

        -- 只有 table 形式能带 timeout（毫秒）
        local timeout = tonumber(args.timeout)

        if not symbol then
            return "failed", { state = "failed", terminal = true, reason = "no symbol" }
        elseif type(volume) ~= "number" or volume == 0 then
            return "failed", { state = "failed", terminal = true, symbol = symbol, reason = "volume must be a non-zero number" }
        end

        price = price or 0.0
        flag = flag or ctp.THOST_FTDC_OF_Open

        local o, err = self:insert(symbol, price, volume, flag)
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

        local w = { session = service.get_session(), timer = nil }
        waiters[o.key] = w

        if timeout then
            w.timer = service.set_timeout(timeout, function ()
                w.timer = nil
                if not o.terminal then
                    self:cancel(o)
                end
            end)
        end

        return service.yield_session()
    end,
}
S._order = order -- expose (tests)

function R.OnRtnOrder(rsp)
    local o, became = book:on_rtn_order(rsp.field)
    handle_order_update(o, became)
end

function R.OnRtnTrade(rsp)
    local o, became, dup = book:on_rtn_trade(rsp.field)
    if dup then
        service.log.debug("trader | duplicate trade ignored")
        return
    end
    handle_order_update(o, became)
end

function R.OnRspOrderInsert(rsp)
    local o, became = book:on_rsp_order_insert(rsp.field, rsp.rsp_info, rsp.req_id)
    handle_order_update(o, became)
end

function R.OnErrRtnOrderInsert(rsp)
    local o, became = book:on_err_rtn_order_insert(rsp.field, rsp.rsp_info)
    handle_order_update(o, became)
end

local function handle_action_error(fn, rsp)
    local o, err_id, reason = book:on_order_action_error(rsp.field, rsp.rsp_info, rsp.req_id)
    if err_id or reason then
        service.log.warn("trader | %s for %s: %s", fn, o and o.key or "?", tostring(reason))
    end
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

-- 合约的交易所和最小变动价位，当天不变，查一次就缓存
local instruments = {}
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
    if type(volume) ~= "number" or volume <= 0 or volume % 1 ~= 0 then
        return nil, "volume must be a positive integer"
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
        }
        if leg.msg ~= "filled" then
            local detail = leg.entry and leg.entry.reason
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
    opts = opts or {}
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