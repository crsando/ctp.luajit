-- ctp.order_book: pure-Lua order state machine and day ledger.
--
-- No service, no libuv, no FFI: plain tables in, state transitions out, so
-- every CTP callback ordering and edge case can be tested offline.
-- Design rationale and surveyed pitfalls: docs/research-order-state.md.
--
-- States:
--   non-terminal: "pending" -> "submitted" -> "working"
--   terminal:     "filled" | "canceled" | "rejected" | "failed"
--
-- A terminal state is entered at most once and never regresses; late trades
-- and status updates still enrich the record without firing another transition.
-- Terminal orders stay in the ledger until the trading day rolls over so
-- RESTART replays and duplicate error callbacks stay idempotent.

local M = {}

-- CTP OrderStatus (THOST_FTDC_OST_*)
local OST_AllTraded            = string.byte("0")
local OST_PartTradedQueueing   = string.byte("1")
local OST_PartTradedNotQueueing = string.byte("2")
local OST_NoTradeQueueing      = string.byte("3")
local OST_NoTradeNotQueueing   = string.byte("4")
local OST_Canceled             = string.byte("5")
local OST_Unknown              = string.byte("a")
local OST_NotTouched           = string.byte("b")
local OST_Touched              = string.byte("c")

-- CTP OrderSubmitStatus (THOST_FTDC_OSS_*)
local OSS_InsertRejected       = string.byte("4")
local OSS_CancelRejected       = string.byte("5")

local TERMINAL = {
    filled = true,
    canceled = true,
    rejected = true,
    failed = true,
}

M.TERMINAL = TERMINAL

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

-- Trade deduplication key: ExchangeID:TradeID:Direction.
-- Self-trades share a TradeID on both sides on most exchanges, so Direction
-- must be part of the key.
function M.make_trade_key(exchange_id, trade_id, direction)
    local exch, tid = trim(exchange_id), trim(trade_id)
    if exch == "" or tid == "" then return nil end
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

-- Transition order to new_state. Returns true iff this call moved the order
-- into a terminal state for the first time.
local function transition(order, new_state, reason, error_id)
    if order.terminal then return false end
    order.state = new_state
    if reason ~= nil and reason ~= "" then order.reason = reason end
    if error_id ~= nil then order.error_id = error_id end
    if TERMINAL[new_state] then
        order.terminal = true
        return true
    end
    return false
end

local Book = {}
Book.__index = Book

function M.new()
    return setmetatable({
        trading_day = nil,
        session = nil, -- { front_id, session_id }
        orders = {}, -- key -> order
        by_sys = {}, -- sys_key -> key
        by_req = {}, -- insert req_id -> key
        trades_seen = {}, -- trade_key -> true
        orphan_trades = {}, -- sys_key -> { field, ... }
        pending_cancels = {}, -- cancel req_id -> key
    }, Book)
end

-- Clear all per-day state.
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
-- rolled over. Returns true when a reset took place.
function Book:on_login(front_id, session_id, trading_day)
    self.session = { front_id = front_id, session_id = session_id }
    local day = trim(trading_day)
    if day ~= "" then
        if self.trading_day ~= nil and self.trading_day ~= day then
            self:reset(day)
            return true
        end
        self.trading_day = day
    end
    return false
end

-- Register a local order before sending ReqOrderInsert (state "pending").
-- meta: front_id, session_id, order_ref, symbol, direction, offset, price, volume.
function Book:create(meta)
    local key = assert(M.make_key(meta.front_id, meta.session_id, meta.order_ref),
        "order_book.create: front_id, session_id and order_ref required")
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
        reason = nil,
        error_id = nil,
        status_msg = nil,
        order_status = nil,
        submit_status = nil,
        last_cancel_error = nil,
        is_local = true,
        raw = nil,
    }
    self.orders[key] = order
    return order
end

-- Record that ReqOrderInsert was accepted by the SDK with req_id.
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
    return order, false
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

-- Record that ReqOrderInsert failed locally before reaching the front.
function Book:mark_failed(key, reason, error_id)
    local order = self.orders[key]
    if not order then return nil, false end
    local became = transition(order, "failed", reason, error_id)
    if became then clear_terminal_indexes(self, order) end
    return order, became
end

-- Associate an outbound ReqOrderAction request id with its target order key.
function Book:register_cancel(cancel_req_id, key)
    if cancel_req_id ~= nil and key ~= nil then
        self.pending_cancels[cancel_req_id] = key
    end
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
        local became = transition(order, "filled")
        if became then clear_terminal_indexes(self, order) end
        return became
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
            reason = nil,
            error_id = nil,
            status_msg = nil,
            order_status = nil,
            submit_status = nil,
            last_cancel_error = nil,
            is_local = false,
            raw = nil,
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
        became = transition(order, "rejected", order.status_msg or "insert rejected")
    elseif ost == OST_AllTraded then
        became = transition(order, "filled")
    elseif ost == OST_Canceled
        or ost == OST_PartTradedNotQueueing
        or ost == OST_NoTradeNotQueueing then
        became = transition(order, "canceled", order.status_msg)
    elseif oss == OSS_CancelRejected then
        -- Cancel rejection on an active order never changes its own state.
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

    if became then clear_terminal_indexes(self, order) end
    return order, became
end

-- Process an OnRtnTrade field.
-- Returns order (or nil if buffered/duplicate/unmatchable), became_terminal, is_duplicate.
function Book:on_rtn_trade(field)
    if not field then return nil, false, false end

    local tkey = M.make_trade_key(field.ExchangeID, field.TradeID, field.Direction)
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

    local became = transition(order, "rejected", reason, err_id)
    if became then clear_terminal_indexes(self, order) end
    return order, became
end

-- Process OnErrRtnOrderInsert (private-stream broadcast to all sessions of the
-- account; CThostFtdcInputOrderField has no FrontID/SessionID).
-- Only matches a local order still in "submitted" state on the same instrument
-- so another terminal's error with the same OrderRef cannot kill an active order.
-- Returns order, became_terminal.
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

    local became = transition(order, "rejected", reason, err_id)
    if became then clear_terminal_indexes(self, order) end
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
