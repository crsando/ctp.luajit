-- ctp.order_book: pure-Lua unified order state machine and day ledger.
--
-- No service, no libuv, no FFI: plain tables and events in, state transitions
-- and effect actions out, so every CTP callback ordering, two-stage timeout,
-- cancel retry and stop/rollover edge case can be tested offline.
-- Design rationale and surveyed pitfalls: docs/research-order-state.md.
--
-- States:
--   active:         "pending" -> "submitted" -> "working" -> "canceling"
--   uncertain:      "cancel_timeout" (settled = true, terminal = false; late
--                   OnRtnOrder / OnRtnTrade still updates to a terminal state)
--   terminal:       "filled" | "canceled" | "rejected" | "failed"
--
-- Two orthogonal lifecycle flags:
--   terminal: true once an exchange/counter final state is reached; never regresses.
--   settled:  true once the caller has been notified (terminal, cancel_timeout,
--             stop or trading-day reset); fires at most once per order.
--
-- Effect actions queued by transitions (retrieved via book:drain_actions()):
--   { type = "set_timer",   key = key, ms = ms }
--   { type = "clear_timer", key = key }
--   { type = "send_cancel", key = key, order = order }
--   { type = "settle",      key = key, order = order, result = result }

local M = {}

-- CTP OrderStatus (THOST_FTDC_OST_*)
local OST_AllTraded             = string.byte("0")
local OST_PartTradedQueueing    = string.byte("1")
local OST_PartTradedNotQueueing = string.byte("2")
local OST_NoTradeQueueing       = string.byte("3")
local OST_NoTradeNotQueueing    = string.byte("4")
local OST_Canceled              = string.byte("5")
local OST_Unknown               = string.byte("a")
local OST_NotTouched            = string.byte("b")
local OST_Touched               = string.byte("c")

-- CTP OrderSubmitStatus (THOST_FTDC_OSS_*)
local OSS_InsertRejected        = string.byte("4")
local OSS_CancelRejected        = string.byte("5")

local TERMINAL = {
    filled = true,
    canceled = true,
    rejected = true,
    failed = true,
}

M.TERMINAL = TERMINAL
M.DEFAULT_CANCEL_TIMEOUT_MS = 3000
M.DEFAULT_CANCEL_RETRY_MS = 500
M.DEFAULT_MAX_CANCEL_RETRIES = 3

local function trim(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$")
end

local function to_byte(v)
    if type(v) == "string" and #v == 1 then return v:byte() end
    return v
end

-- Normalize an OrderRef for indexing: strip whitespace, and collapse leading
-- zeros on pure-digit refs so "000000000001" and "1" match the same entry.
local function norm_ref(ref)
    local s = trim(ref)
    if s == "" then return nil end
    if s:match("^%d+$") then
        return (s:gsub("^0+(%d)", "%1"))
    end
    return s
end

-- Primary order key: FrontID:SessionID:OrderRef.
function M.make_key(front_id, session_id, order_ref)
    if front_id == nil or session_id == nil then return nil end
    local r = norm_ref(order_ref)
    if not r then return nil end
    return string.format("%s:%s:%s", tostring(front_id), tostring(session_id), r)
end

-- Exchange index key: ExchangeID:OrderSysID (both must be non-empty).
function M.make_sys_key(exchange_id, order_sys_id)
    local exch, sys = trim(exchange_id), trim(order_sys_id)
    if exch == "" or sys == "" then return nil end
    return exch .. ":" .. sys
end

-- Trade deduplication key: [TradingDay:]ExchangeID:TradeID:Direction.
-- Self-trades share a TradeID on both sides on most exchanges, so Direction
-- must be part of the key; optional trading_day guards against cross-day reuse.
function M.make_trade_key(exchange_id, trade_id, direction, trading_day)
    local exch, tid = trim(exchange_id), trim(trade_id)
    if exch == "" or tid == "" then return nil end
    local day = trim(trading_day)
    if day ~= "" then
        return day .. ":" .. exch .. ":" .. tid .. ":" .. tostring(direction or "")
    end
    return exch .. ":" .. tid .. ":" .. tostring(direction or "")
end

local function format_rsp_error(rsp_info)
    if not rsp_info or rsp_info.ErrorID == nil or rsp_info.ErrorID == 0 then
        return nil, nil
    end
    local msg = trim(rsp_info.ErrorMsg)
    if msg ~= "" then
        return rsp_info.ErrorID, string.format("%d %s", rsp_info.ErrorID, msg)
    end
    return rsp_info.ErrorID, tostring(rsp_info.ErrorID)
end

local function emit(self, act)
    local q = self._actions
    q[#q + 1] = act
end

local function arm_timer(self, order, phase, ms)
    order.timer_phase = phase
    order.timer_ms = ms
    emit(self, { type = "set_timer", key = order.key, ms = ms })
end

local function disarm_timer(self, order)
    if order.timer_phase ~= nil then
        order.timer_phase = nil
        order.timer_ms = nil
        emit(self, { type = "clear_timer", key = order.key })
    end
end

-- Deliver the caller-facing result at most once, stopping any active timer first.
local function settle(self, order, result)
    disarm_timer(self, order)
    if order.settled then return false end
    order.settled = true
    order.settle_result = result
    emit(self, { type = "settle", key = order.key, order = order, result = result })
    return true
end

local function clear_terminal_indexes(self, order)
    if order.req_id ~= nil then
        self.by_req[order.req_id] = nil
    end
    for req_id, key in pairs(self.pending_cancels) do
        if key == order.key then
            self.pending_cancels[req_id] = nil
        end
    end
end

-- Transition order to new_state. Returns true iff this call moved the order
-- into a terminal state for the first time.
local function transition(self, order, new_state, reason, error_id)
    if order.terminal then return false end
    order.state = new_state
    if reason ~= nil and reason ~= "" then order.reason = reason end
    if error_id ~= nil then order.error_id = error_id end
    if TERMINAL[new_state] then
        order.terminal = true
        clear_terminal_indexes(self, order)
        settle(self, order, new_state)
        return true
    end
    return false
end

-- Enter non-terminal "cancel_timeout" state and settle the caller with "timedout".
-- Keeps order.terminal == false so late OnRtnOrder / OnRtnTrade still updates it.
local function finish_cancel_timeout(self, order)
    if order.terminal then return false end
    order.state = "cancel_timeout"
    order.cancel_remaining_ms = 0
    return settle(self, order, "timedout")
end

-- Start or resume a fresh transient-retry cycle for a timeout-canceled order
-- whose ReqOrderAction has never been accepted by the SDK yet.
local function start_pending_cancel(self, order)
    disarm_timer(self, order)
    if order.state == "cancel_timeout" or order.state == "pending"
        or order.state == "submitted" or order.state == "working" then
        order.state = "canceling"
    end
    order.cancel_attempts = 1
    order.cancel_inflight = true
    emit(self, { type = "send_cancel", key = order.key, order = order })
end

local Book = {}
Book.__index = Book

function M.new()
    return setmetatable({
        trading_day = nil,
        session = nil, -- { front_id, session_id }
        ready = true, -- transport ready for ReqOrderAction (managed via on_ready/on_disconnect)
        orders = {}, -- key -> order
        by_sys = {}, -- sys_key -> key
        by_req = {}, -- insert req_id -> key
        trades_seen = {}, -- trade_key -> true
        orphan_trades = {}, -- sys_key -> { field, ... }
        pending_cancels = {}, -- cancel req_id -> key
        _actions = {}, -- pending effect actions for the driver
    }, Book)
end

-- Return and clear all pending effect actions emitted since the last drain.
function Book:drain_actions()
    local actions = self._actions
    if #actions == 0 then return actions end
    self._actions = {}
    return actions
end

-- Mark transport disconnected/not-ready so late returns wait for on_ready()
-- before emitting compensated cancel requests.
function Book:on_disconnect()
    self.ready = false
end

-- Mark transport ready (after OnRspSettlementInfoConfirm) and immediately
-- compensate any counter-confirmed order whose timeout cancel never went out.
function Book:on_ready()
    self.ready = true
    for _, order in pairs(self.orders) do
        if not order.terminal and order.cancel_wanted
            and not order.cancel_sent and not order.cancel_inflight
            and order.raw ~= nil then
            start_pending_cancel(self, order)
        end
    end
end

-- Settle every unsettled order (e.g. on service stop or trading-day rollover)
-- without falsifying exchange terminal state.
function Book:on_stop(reason)
    self.ready = false
    reason = reason or "stopped"
    for _, order in pairs(self.orders) do
        if not order.settled then
            settle(self, order, reason)
        else
            disarm_timer(self, order)
        end
    end
end

-- Clear all per-day state (preserving any queued actions from on_stop).
function Book:reset(trading_day)
    self.trading_day = trading_day
    self.orders = {}
    self.by_sys = {}
    self.by_req = {}
    self.trades_seen = {}
    self.orphan_trades = {}
    self.pending_cancels = {}
end

-- Record the current login session; resets the ledger if the trading day
-- rolled over (settling any lingering orders first). Returns true on reset.
function Book:on_login(front_id, session_id, trading_day)
    self.session = { front_id = front_id, session_id = session_id }
    local day = trim(trading_day)
    if day ~= "" then
        if self.trading_day ~= nil and self.trading_day ~= day then
            self:on_stop("stopped")
            self:reset(day)
            return true
        end
        self.trading_day = day
    end
    return false
end

-- Register a local order before/at ReqOrderInsert (state "pending").
-- meta: front_id, session_id, order_ref, symbol, direction, offset, price, volume,
--       and optional timeout, cancel_timeout, cancel_retry_ms, max_cancel_retries, on_settle.
function Book:create(meta)
    local key = assert(M.make_key(meta.front_id, meta.session_id, meta.order_ref),
        "order_book.create: front_id, session_id and order_ref required")
    local timeout_ms = (type(meta.timeout) == "number" and meta.timeout > 0) and meta.timeout or nil
    local cancel_timeout_ms = meta.cancel_timeout
    if cancel_timeout_ms == nil then
        cancel_timeout_ms = M.DEFAULT_CANCEL_TIMEOUT_MS
    elseif type(cancel_timeout_ms) ~= "number" or cancel_timeout_ms < 0 then
        cancel_timeout_ms = M.DEFAULT_CANCEL_TIMEOUT_MS
    end
    local cancel_retry_ms = (type(meta.cancel_retry_ms) == "number" and meta.cancel_retry_ms > 0)
        and meta.cancel_retry_ms or M.DEFAULT_CANCEL_RETRY_MS
    local max_cancel_retries = (type(meta.max_cancel_retries) == "number" and meta.max_cancel_retries >= 1)
        and math.floor(meta.max_cancel_retries) or M.DEFAULT_MAX_CANCEL_RETRIES

    local order = {
        key = key,
        front_id = meta.front_id,
        session_id = meta.session_id,
        order_ref = meta.order_ref,
        broker_id = meta.broker_id,
        investor_id = meta.investor_id,
        exchange_id = nil,
        order_sys_id = nil,
        req_id = nil,
        symbol = trim(meta.symbol),
        direction = meta.direction,
        offset = meta.offset,
        price = meta.price,
        volume_original = tonumber(meta.volume) or 0,
        volume_traded = 0,
        volume_traded_by_trades = 0,
        trades = {},
        state = "pending",
        terminal = false,
        settled = false,
        settle_result = nil,
        reason = nil,
        error_id = nil,
        status_msg = nil,
        order_status = nil,
        submit_status = nil,
        last_cancel_error = nil,
        is_local = true,
        raw = nil,
        -- timeout & cancel state machine fields
        timeout_ms = timeout_ms,
        cancel_timeout_ms = cancel_timeout_ms,
        cancel_retry_ms = cancel_retry_ms,
        max_cancel_retries = max_cancel_retries,
        timer_phase = nil, -- nil | "fill" | "cancel_retry" | "cancel_grace"
        timer_ms = nil,
        cancel_remaining_ms = nil, -- non-nil once timeout-driven cancel phase starts
        cancel_wanted = false, -- true once primary fill timeout has triggered
        cancel_inflight = false, -- true while a send_cancel action awaits driver outcome
        cancel_sent = false,
        cancel_attempts = 0,
        on_settle = meta.on_settle,
    }
    self.orders[key] = order
    return order
end

-- Record that ReqOrderInsert was accepted by the SDK with req_id.
-- Arms the primary fill timer when the order was created with a timeout.
function Book:mark_submitted(key, req_id)
    local order = self.orders[key]
    if not order then return nil, false end
    if req_id ~= nil then
        order.req_id = req_id
        if not order.terminal then
            self.by_req[req_id] = key
        end
    end
    if not order.terminal and order.state == "pending" then
        order.state = "submitted"
    end
    if not order.terminal and not order.settled and order.timeout_ms and order.timer_phase == nil then
        arm_timer(self, order, "fill", order.timeout_ms)
    end
    return order, false
end

-- Record that ReqOrderInsert failed locally before reaching the front.
function Book:mark_failed(key, reason, error_id)
    local order = self.orders[key]
    if not order then return nil, false end
    local became = transition(self, order, "failed", reason, error_id)
    return order, became
end

-- Low-level helper: associate an outbound ReqOrderAction request id with its
-- target order key without mutating order.state (kept for direct unit tests).
function Book:register_cancel(cancel_req_id, key)
    if cancel_req_id ~= nil and key ~= nil then
        self.pending_cancels[cancel_req_id] = key
    end
end

-- Record that ReqOrderAction was accepted by the SDK with cancel_req_id.
-- Moves active orders into "canceling" and, during timeout-cancel flow,
-- switches from retrying to waiting out the remaining grace window.
function Book:on_cancel_sent(key, cancel_req_id)
    local order = self.orders[key]
    if not order then return nil end
    if cancel_req_id ~= nil and not order.terminal then
        self.pending_cancels[cancel_req_id] = key
    end
    order.cancel_inflight = false
    order.cancel_sent = true
    if not order.terminal then
        if order.state == "pending" or order.state == "submitted"
            or order.state == "working" or order.state == "cancel_timeout" then
            order.state = "canceling"
        end
        if order.cancel_remaining_ms ~= nil and not order.settled then
            if order.cancel_remaining_ms <= 0 then
                finish_cancel_timeout(self, order)
            else
                arm_timer(self, order, "cancel_grace", order.cancel_remaining_ms)
            end
        end
    end
    return order
end

-- Record that ReqOrderAction failed synchronously before reaching the counter.
-- During timeout-cancel flow, schedules a bounded retry for transient failures
-- (network/rate/pending/reconnecting) or settles promptly on non-retryable ones.
function Book:on_cancel_send_failed(key, reason, retryable, error_id)
    local order = self.orders[key]
    if not order then return nil end
    order.cancel_inflight = false
    order.last_cancel_error = { error_id = error_id, reason = tostring(reason) }
    if order.terminal then return order end

    if order.settled then
        -- Post-timeout reconnect compensation: retry transient errors (-2/-3)
        -- up to max_cancel_retries without re-settling the caller.
        if not order.cancel_wanted or order.cancel_sent then return order end
        if retryable and self.ready and order.cancel_attempts < order.max_cancel_retries then
            arm_timer(self, order, "cancel_retry", order.cancel_retry_ms)
        else
            order.state = "cancel_timeout"
        end
        return order
    end

    if order.cancel_remaining_ms == nil then return order end

    local rem = order.cancel_remaining_ms
    if rem <= 0 or not retryable then
        finish_cancel_timeout(self, order)
    elseif order.cancel_attempts < order.max_cancel_retries then
        local delay = math.min(order.cancel_retry_ms, rem)
        arm_timer(self, order, "cancel_retry", delay)
    else
        -- Retries exhausted; wait out the remainder of the grace window in case
        -- a reconnect or late OnRtnOrder completes the order.
        arm_timer(self, order, "cancel_grace", rem)
    end
    return order
end

-- Drive timeout & cancel-retry transitions when the order's armed timer fires.
function Book:on_timer(key)
    local order = self.orders[key]
    if not order then return nil end
    local phase = order.timer_phase
    local elapsed = order.timer_ms or 0
    order.timer_phase = nil
    order.timer_ms = nil

    if order.terminal or phase == nil then
        return order
    end

        if order.settled then
            if phase == "cancel_retry" and order.cancel_wanted and not order.cancel_sent then
                if self.ready then
                    order.cancel_attempts = order.cancel_attempts + 1
                    order.cancel_inflight = true
                    emit(self, { type = "send_cancel", key = order.key, order = order })
                else
                    order.state = "cancel_timeout"
                end
            end
            return order
        end

        if phase == "fill" then
            order.cancel_wanted = true
            order.state = "canceling"
            order.cancel_remaining_ms = order.cancel_timeout_ms
            if order.cancel_sent then
                -- Already canceled manually before fill timeout: do not double-cancel.
                if order.cancel_remaining_ms <= 0 then
                    finish_cancel_timeout(self, order)
                else
                    arm_timer(self, order, "cancel_grace", order.cancel_remaining_ms)
                end
            else
                order.cancel_attempts = order.cancel_attempts + 1
                order.cancel_inflight = true
                emit(self, { type = "send_cancel", key = order.key, order = order })
            end
        elseif phase == "cancel_retry" then
            local rem = (order.cancel_remaining_ms or 0) - elapsed
            order.cancel_remaining_ms = rem > 0 and rem or 0
            if order.cancel_sent then
                if order.cancel_remaining_ms <= 0 then
                    finish_cancel_timeout(self, order)
                else
                    arm_timer(self, order, "cancel_grace", order.cancel_remaining_ms)
                end
            elseif order.cancel_remaining_ms <= 0 then
                finish_cancel_timeout(self, order)
            else
                order.cancel_attempts = order.cancel_attempts + 1
                order.cancel_inflight = true
                emit(self, { type = "send_cancel", key = order.key, order = order })
            end
    elseif phase == "cancel_grace" then
        finish_cancel_timeout(self, order)
    end
    return order
end

-- Append a deduplicated trade to an order. Returns true iff cumulative traded
-- volume reached volume_original and moved the order into "filled".
local function apply_trade(self, order, field)
    order.trades[#order.trades + 1] = field
    local vol = tonumber(field.Volume) or 0
    order.volume_traded_by_trades = order.volume_traded_by_trades + vol
    if order.volume_traded_by_trades > order.volume_traded then
        order.volume_traded = order.volume_traded_by_trades
    end
    if not order.terminal and order.volume_original > 0
        and order.volume_traded_by_trades >= order.volume_original then
        return transition(self, order, "filled")
    end
    return false
end

-- Process an OnRtnOrder field.
-- Returns order, became_terminal.
function Book:on_rtn_order(field)
    if not field then return nil, false end
    local key = M.make_key(field.FrontID, field.SessionID, field.OrderRef)
    if not key then return nil, false end

    local order = self.orders[key]
    if not order then
        order = {
            key = key,
            front_id = field.FrontID,
            session_id = field.SessionID,
            order_ref = field.OrderRef,
            broker_id = field.BrokerID,
            investor_id = field.InvestorID,
            exchange_id = nil,
            order_sys_id = nil,
            req_id = nil,
            symbol = trim(field.InstrumentID),
            direction = field.Direction,
            offset = field.CombOffsetFlag,
            price = field.LimitPrice,
            volume_original = tonumber(field.VolumeTotalOriginal) or 0,
            volume_traded = 0,
            volume_traded_by_trades = 0,
            trades = {},
            state = "submitted",
            terminal = false,
            settled = false,
            settle_result = nil,
            reason = nil,
            error_id = nil,
            status_msg = nil,
            order_status = nil,
            submit_status = nil,
            last_cancel_error = nil,
            is_local = false,
            raw = nil,
            timeout_ms = nil,
            cancel_timeout_ms = M.DEFAULT_CANCEL_TIMEOUT_MS,
            cancel_retry_ms = M.DEFAULT_CANCEL_RETRY_MS,
            max_cancel_retries = M.DEFAULT_MAX_CANCEL_RETRIES,
            timer_phase = nil,
            timer_ms = nil,
            cancel_remaining_ms = nil,
            cancel_wanted = false,
            cancel_inflight = false,
            cancel_sent = false,
            cancel_attempts = 0,
            on_settle = nil,
        }
        self.orders[key] = order
    end

    order.raw = field
    if field.StatusMsg ~= nil and field.StatusMsg ~= "" then
        order.status_msg = field.StatusMsg
    end
    if field.OrderStatus ~= nil then
        order.order_status = to_byte(field.OrderStatus)
    end
    if field.OrderSubmitStatus ~= nil then
        order.submit_status = to_byte(field.OrderSubmitStatus)
    end
    local orig = tonumber(field.VolumeTotalOriginal)
    if order.volume_original == 0 and orig and orig > 0 then
        order.volume_original = orig
    end
    local vt = tonumber(field.VolumeTraded)
    if vt and vt > order.volume_traded then
        order.volume_traded = vt
    end

    -- Bind ExchangeID+OrderSysID once both are non-empty, and drain any
    -- orphan trades that arrived earlier.
    local became = false
    local sys_key = M.make_sys_key(field.ExchangeID, field.OrderSysID)
    if sys_key then
        order.exchange_id = trim(field.ExchangeID)
        -- Preserve raw OrderSysID verbatim: exchanges can require leading spaces on cancel.
        order.order_sys_id = field.OrderSysID
        self.by_sys[sys_key] = key

        local orphans = self.orphan_trades[sys_key]
        if orphans then
            self.orphan_trades[sys_key] = nil
            for i = 1, #orphans do
                if apply_trade(self, order, orphans[i]) then
                    became = true
                end
            end
        end
    end

    if order.terminal then
        return order, became
    end

    local ost = to_byte(field.OrderStatus)
    local oss = to_byte(field.OrderSubmitStatus)

    if oss == OSS_InsertRejected then
        -- Exchange rejection (typically OST_Canceled + OSS_InsertRejected).
        became = transition(self, order, "rejected", order.status_msg or "insert rejected")
    elseif ost == OST_AllTraded then
        became = transition(self, order, "filled")
    elseif ost == OST_Canceled
        or ost == OST_PartTradedNotQueueing
        or ost == OST_NoTradeNotQueueing then
        became = transition(self, order, "canceled", order.status_msg)
    elseif oss == OSS_CancelRejected then
        -- Cancel rejection on an active order never changes its own state.
    elseif ost == OST_NoTradeQueueing
        or ost == OST_PartTradedQueueing
        or ost == OST_NotTouched
        or ost == OST_Touched then
        -- Never regress "canceling" or "cancel_timeout" back to "working".
        if order.state == "pending" or order.state == "submitted" then
            order.state = "working"
        end
    elseif ost == OST_Unknown then
        if order.state == "pending" then
            order.state = "submitted"
        end
    end

    if self.ready and not order.terminal and order.settled
        and order.cancel_wanted and not order.cancel_sent
        and not order.cancel_inflight and order.timer_phase == nil then
        start_pending_cancel(self, order)
    end

    return order, became
end

-- Process an OnRtnTrade field.
-- Returns order (or nil if buffered/duplicate/unmatchable), became_terminal, is_duplicate.
function Book:on_rtn_trade(field)
    if not field then return nil, false, false end

    local day = trim(field.TradingDay)
    if day == "" then day = self.trading_day end
    local tkey = M.make_trade_key(field.ExchangeID, field.TradeID, field.Direction, day)
    if tkey then
        if self.trades_seen[tkey] then
            return nil, false, true
        end
        self.trades_seen[tkey] = true
    end

    local sys_key = M.make_sys_key(field.ExchangeID, field.OrderSysID)
    if not sys_key then return nil, false, false end

    local key = self.by_sys[sys_key]
    if not key then
        local list = self.orphan_trades[sys_key]
        if not list then
            list = {}
            self.orphan_trades[sys_key] = list
        end
        list[#list + 1] = field
        return nil, false, false
    end

    local order = self.orders[key]
    if not order then return nil, false, false end
    local became = apply_trade(self, order, field)
    return order, became, false
end

-- Process OnRspOrderInsert (counter rejection sent only to the submitting session).
-- Returns order, became_terminal.
function Book:on_rsp_order_insert(field, rsp_info, req_id)
    local err_id, reason = format_rsp_error(rsp_info)
    if not err_id then return nil, false end

    local key = req_id ~= nil and self.by_req[req_id] or nil
    if not key and field and self.session then
        key = M.make_key(self.session.front_id, self.session.session_id, field.OrderRef)
    end
    local order = key and self.orders[key] or nil
    if not order then return nil, false end

    local became = transition(self, order, "rejected", reason, err_id)
    return order, became
end

-- Process OnErrRtnOrderInsert (private-stream broadcast to all sessions of the
-- account; CThostFtdcInputOrderField has no FrontID/SessionID).
-- Only matches a local order still in "submitted"/"pending" state on the same
-- instrument so another terminal's error with the same OrderRef cannot kill an
-- active order. Returns order, became_terminal.
function Book:on_err_rtn_order_insert(field, rsp_info)
    local err_id, reason = format_rsp_error(rsp_info)
    if not err_id or not field or not self.session then return nil, false end

    local key = M.make_key(self.session.front_id, self.session.session_id, field.OrderRef)
    local order = key and self.orders[key] or nil
    if not order or not order.is_local then return nil, false end
    if order.terminal then return order, false end
    if order.state ~= "submitted" and order.state ~= "pending" then return nil, false end

    local sym = trim(field.InstrumentID)
    if sym ~= "" and order.symbol ~= "" and sym ~= order.symbol then
        return nil, false
    end

    local became = transition(self, order, "rejected", reason, err_id)
    return order, became
end

-- Process OnRspOrderAction or OnErrRtnOrderAction.
-- Never mutates order.state; only locates the order, records last_cancel_error
-- and reports (order, error_id, reason).
function Book:on_order_action_error(field, rsp_info, req_id)
    local cancel_key = req_id ~= nil and self.pending_cancels[req_id] or nil
    if req_id ~= nil then
        self.pending_cancels[req_id] = nil
    end

    local err_id, reason = format_rsp_error(rsp_info)
    if not reason and field and trim(field.StatusMsg) ~= "" then
        reason = trim(field.StatusMsg)
    end

    local key = cancel_key
    if not key and field then
        local sys_key = M.make_sys_key(field.ExchangeID, field.OrderSysID)
        if sys_key then
            key = self.by_sys[sys_key]
        end
    end
    if not key and field then
        -- CTP echoes FrontID=0, SessionID=0 when cancelling by ExchangeID+OrderSysID;
        -- ignore those zeroes so we never create or match bogus keys.
        local fid, sid = field.FrontID, field.SessionID
        if (fid and fid ~= 0) or (sid and sid ~= 0) then
            key = M.make_key(fid, sid, field.OrderRef)
        elseif self.session and trim(field.OrderRef) ~= "" then
            -- Fallback when FrontID/SessionID were echoed as 0 and OrderSysID is
            -- not yet known: look up under the current session without creating anything.
            key = M.make_key(self.session.front_id, self.session.session_id, field.OrderRef)
        end
    end

    local order = key and self.orders[key] or nil
    if order and (err_id or reason) then
        order.last_cancel_error = { error_id = err_id, reason = reason }
    end
    return order, err_id, reason
end

-- Silently hydrate the book from QryOrder / QryTrade reconciliation snapshots
-- on startup or reconnect. Updates indexes, trade dedup set, orphan trades and
-- order states without emitting live timer/cancel/settle actions.
function Book:hydrate_from_query(orders, trades)
    local stats = { orders = 0, trades = 0, duplicates = 0 }

    for _, field in ipairs(orders or {}) do
        if type(field) == "table" then
            local key = M.make_key(field.FrontID, field.SessionID, field.OrderRef)
            if key then
                local order = self.orders[key]
                local created = false
                if not order then
                    created = true
                    order = {
                        key = key,
                        front_id = field.FrontID,
                        session_id = field.SessionID,
                        order_ref = field.OrderRef,
                        broker_id = field.BrokerID,
                        investor_id = field.InvestorID,
                        exchange_id = nil,
                        order_sys_id = nil,
                        req_id = nil,
                        symbol = trim(field.InstrumentID),
                        direction = field.Direction,
                        offset = field.CombOffsetFlag,
                        price = field.LimitPrice,
                        volume_original = tonumber(field.VolumeTotalOriginal) or 0,
                        volume_traded = 0,
                        volume_traded_by_trades = 0,
                        trades = {},
                        state = "submitted",
                        terminal = false,
                        settled = true, -- query-hydrated historical order: never fires live settle
                        settle_result = nil,
                        reason = nil,
                        error_id = nil,
                        status_msg = nil,
                        order_status = nil,
                        submit_status = nil,
                        last_cancel_error = nil,
                        is_local = false,
                        raw = nil,
                        timeout_ms = nil,
                        cancel_timeout_ms = M.DEFAULT_CANCEL_TIMEOUT_MS,
                        cancel_retry_ms = M.DEFAULT_CANCEL_RETRY_MS,
                        max_cancel_retries = M.DEFAULT_MAX_CANCEL_RETRIES,
                        timer_phase = nil,
                        timer_ms = nil,
                        cancel_remaining_ms = nil,
                        cancel_wanted = false,
                        cancel_inflight = false,
                        cancel_sent = false,
                        cancel_attempts = 0,
                        on_settle = nil,
                    }
                    self.orders[key] = order
                end

                order.raw = field
                if field.StatusMsg ~= nil and field.StatusMsg ~= "" then
                    order.status_msg = field.StatusMsg
                end
                if field.OrderStatus ~= nil then
                    order.order_status = to_byte(field.OrderStatus)
                end
                if field.OrderSubmitStatus ~= nil then
                    order.submit_status = to_byte(field.OrderSubmitStatus)
                end
                local orig = tonumber(field.VolumeTotalOriginal)
                if order.volume_original == 0 and orig and orig > 0 then
                    order.volume_original = orig
                end
                local vt = tonumber(field.VolumeTraded)
                if vt and vt > order.volume_traded then
                    order.volume_traded = vt
                end

                local sys_key = M.make_sys_key(field.ExchangeID, field.OrderSysID)
                if sys_key then
                    order.exchange_id = trim(field.ExchangeID)
                    order.order_sys_id = field.OrderSysID
                    self.by_sys[sys_key] = key

                    local orphans = self.orphan_trades[sys_key]
                    if orphans then
                        self.orphan_trades[sys_key] = nil
                        for i = 1, #orphans do
                            local tf = orphans[i]
                            order.trades[#order.trades + 1] = tf
                            local vol = tonumber(tf.Volume) or 0
                            order.volume_traded_by_trades = order.volume_traded_by_trades + vol
                            if order.volume_traded_by_trades > order.volume_traded then
                                order.volume_traded = order.volume_traded_by_trades
                            end
                        end
                    end
                end

                if not order.terminal then
                    local ost = to_byte(field.OrderStatus)
                    local oss = to_byte(field.OrderSubmitStatus)
                    local new_state, reason = nil, nil
                    if oss == OSS_InsertRejected then
                        new_state, reason = "rejected", order.status_msg or "insert rejected"
                    elseif ost == OST_AllTraded
                        or (order.volume_original > 0 and order.volume_traded_by_trades >= order.volume_original) then
                        new_state = "filled"
                    elseif ost == OST_Canceled
                        or ost == OST_PartTradedNotQueueing
                        or ost == OST_NoTradeNotQueueing then
                        new_state, reason = "canceled", order.status_msg
                    elseif ost == OST_NoTradeQueueing
                        or ost == OST_PartTradedQueueing
                        or ost == OST_NotTouched
                        or ost == OST_Touched then
                        if order.state == "pending" or order.state == "submitted" then
                            order.state = "working"
                        end
                    elseif ost == OST_Unknown then
                        if order.state == "pending" then
                            order.state = "submitted"
                        end
                    end

                    if new_state then
                        if TERMINAL[new_state] then
                            -- For newly hydrated historical entries (settled == true), transition
                            -- updates state/terminal/indexes silently; for a pre-existing unsettled
                            -- local order, it also disarms its timer and emits settle.
                            transition(self, order, new_state, reason)
                            if created then
                                order.settle_result = new_state
                            end
                        else
                            order.state = new_state
                            if reason ~= nil and reason ~= "" then order.reason = reason end
                        end
                    end
                    if self.ready and not order.terminal and order.settled
                        and order.cancel_wanted and not order.cancel_sent
                        and not order.cancel_inflight and order.timer_phase == nil then
                        start_pending_cancel(self, order)
                    end
                end
                stats.orders = stats.orders + 1
            end
        end
    end

    for _, field in ipairs(trades or {}) do
        if type(field) == "table" then
            local day = trim(field.TradingDay)
            if day == "" then day = self.trading_day end
            local tkey = M.make_trade_key(field.ExchangeID, field.TradeID, field.Direction, day)
            local is_dup = false
            if tkey then
                if self.trades_seen[tkey] then
                    is_dup = true
                    stats.duplicates = stats.duplicates + 1
                else
                    self.trades_seen[tkey] = true
                end
            end

            if not is_dup then
                stats.trades = stats.trades + 1
                local sys_key = M.make_sys_key(field.ExchangeID, field.OrderSysID)
                if sys_key then
                    local key = self.by_sys[sys_key]
                    local order = key and self.orders[key] or nil
                    if order then
                        order.trades[#order.trades + 1] = field
                        local vol = tonumber(field.Volume) or 0
                        order.volume_traded_by_trades = order.volume_traded_by_trades + vol
                        if order.volume_traded_by_trades > order.volume_traded then
                            order.volume_traded = order.volume_traded_by_trades
                        end
                        if not order.terminal and order.volume_original > 0
                            and order.volume_traded_by_trades >= order.volume_original then
                            transition(self, order, "filled")
                        end
                    else
                        local list = self.orphan_trades[sys_key]
                        if not list then
                            list = {}
                            self.orphan_trades[sys_key] = list
                        end
                        list[#list + 1] = field
                    end
                end
            end
        end
    end

    return stats
end

function Book:get(key)
    return self.orders[key]
end

function Book:get_by_sys(exchange_id, order_sys_id)
    local sys_key = M.make_sys_key(exchange_id, order_sys_id)
    local key = sys_key and self.by_sys[sys_key] or nil
    return key and self.orders[key] or nil
end

function Book:active_count()
    local n = 0
    for _, o in pairs(self.orders) do
        if not o.terminal then n = n + 1 end
    end
    return n
end

function Book:all()
    local out = {}
    for k, o in pairs(self.orders) do
        out[k] = o
    end
    return out
end

return M
