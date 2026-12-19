-- Follower (account B) service: wraps ctp.templates.trader and executes
-- immediate AnyPrice + IOC market orders sized/split against B's net position
-- via ctp.order_rules.close_plan.
--
-- config:
--   server      CTP trader account config (required)
--   query_only  optional boolean (set true in --dry-run mode)
local service = require "service"
local ctp = require "ctp"
local order_rules = require "ctp.order_rules"

local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local follow_rules = dofile(here .. "follow_rules.lua")

local QUERY_ONLY = service.config.query_only == true
local DEFAULT_TIMEOUT_MS = 10000

local S = require "ctp.templates.trader"
local trader = S._trader
local book = S._book

-- Cached instrument metadata (ExchangeID / PriceTick), reset on trading day roll.
local instruments = {}

local function lookup_instrument(symbol)
    local inst = instruments[symbol]
    if inst then return inst end
    local entry, err = S.query_instrument(symbol)
    if not entry then
        return nil, "query_instrument failed: " .. tostring(err)
    end
    if entry.InstrumentID ~= symbol then
        return nil, "unknown instrument " .. tostring(symbol)
    end
    inst = { ExchangeID = entry.ExchangeID, PriceTick = entry.PriceTick }
    instruments[symbol] = inst
    return inst
end

-- Waiters for our own AnyPrice + IOC orders (separate from trader.lua's local waiters).
local market_waiters = {} -- order.key -> { session = co, timer = timer_or_nil }

local function close_timer(w)
    if w.timer then
        w.timer:stop()
        w.timer:close()
        w.timer = nil
    end
end

local function wake_waiter(key, state, entry)
    local w = market_waiters[key]
    if not w then return end
    market_waiters[key] = nil
    close_timer(w)
    service.resume_session(w.session, state, entry)
end

local function abort_waiters(reason)
    local snapshot = {}
    for k, w in pairs(market_waiters) do
        snapshot[k] = w
    end
    market_waiters = {}
    for k, w in pairs(snapshot) do
        close_timer(w)
        service.resume_session(w.session, reason, book:get(k))
    end
end

local function hook_terminal(method)
    local orig = book[method]
    book[method] = function(self, ...)
        local o, became, extra = orig(self, ...)
        if o and became then
            wake_waiter(o.key, o.state, o)
        end
        return o, became, extra
    end
end

hook_terminal("on_rtn_order")
hook_terminal("on_rtn_trade")
hook_terminal("on_rsp_order_insert")
hook_terminal("on_err_rtn_order_insert")

local orig_on_login = book.on_login
function book:on_login(front_id, session_id, trading_day)
    local reset = orig_on_login(self, front_id, session_id, trading_day)
    if reset then
        instruments = {}
    end
    return reset
end

local orig_stop = S.stop
function S.stop()
    abort_waiters("stopped")
    return orig_stop()
end

local function summarize_fills(trades)
    if not trades or #trades == 0 then return nil end
    local out = {}
    for i, tr in ipairs(trades) do
        out[i] = {
            price = tonumber(tr.Price or tr.price) or 0,
            volume = tonumber(tr.Volume or tr.volume) or 0,
            trade_id = follow_rules.trim(tr.TradeID or tr.trade_id),
        }
    end
    return out
end

-- Submit a single AnyPrice + IOC market order leg and wait until terminal state.
local function market_trade(symbol, side, offset, volume, timeout_ms)
    local st = S.status()
    if st.state ~= "ready" or not trader:is_ready() then
        return "failed", { state = "failed", terminal = true, reason = "trader not ready (" .. tostring(st.state) .. ")" }
    end

    local ref, ref_err = trader:next_order_ref()
    if not ref then
        return "failed", { state = "failed", terminal = true, reason = tostring(ref_err) }
    end

    local fields = follow_rules.build_market_order_fields(symbol, side, offset, volume, ref, ctp)
    local ok_req, rc, req_err = pcall(trader.req, trader, "OrderInsert", fields)
    if not ok_req then
        return "failed", { state = "failed", terminal = true, reason = tostring(rc) }
    end
    if rc < 0 then
        return "failed", { state = "failed", terminal = true, reason = tostring(req_err) }
    end

    if not book.session then
        book:on_login(trader.session.FrontID, trader.session.SessionID, st.trading_day)
    end
    local o = book:create {
        front_id = trader.session.FrontID,
        session_id = trader.session.SessionID,
        order_ref = ref,
        broker_id = trader.defaults.BrokerID,
        investor_id = trader.defaults.InvestorID,
        symbol = symbol,
        direction = fields.Direction,
        offset = offset,
        price = 0.0,
        volume = volume,
    }
    book:mark_submitted(o.key, rc)
    service.log.debug("follower | market order inserted %s | %s %s %s %d (req_id=%d)",
        o.key, side, order_rules.OFFSET_NAME[offset] or tostring(offset), symbol, volume, rc)

    local w = { session = service.get_session(), timer = nil }
    market_waiters[o.key] = w
    if timeout_ms and timeout_ms > 0 then
        w.timer = service.set_timeout(timeout_ms, function()
            w.timer = nil
            if market_waiters[o.key] == w and not o.terminal then
                S.cancel(o)
                wake_waiter(o.key, "timedout", o)
            end
        end)
    end

    return service.yield_session()
end

-- Execute a followed trade on account B using AnyPrice + IOC market orders.
-- Offset flags are determined from B's current net position via order_rules.close_plan.
function S.follow_trade(trade, opts)
    opts = opts or {}
    local dry_run = opts.dry_run == true
    if QUERY_ONLY and not dry_run then
        return { ok = false, symbol = trade.symbol, side = trade.side, volume = trade.volume, error = "query only" }
    end

    local st = S.status()
    if st.state ~= "ready" or not trader:is_ready() then
        return {
            ok = false,
            symbol = trade.symbol,
            side = trade.side,
            volume = trade.volume,
            error = "follower not ready (" .. tostring(st.state) .. ")",
        }
    end

    local inst, ierr = lookup_instrument(trade.symbol)
    if not inst then
        return { ok = false, symbol = trade.symbol, side = trade.side, volume = trade.volume, error = ierr }
    end

    local positions, perr = S.query_position()
    if not positions then
        return {
            ok = false,
            symbol = trade.symbol,
            side = trade.side,
            volume = trade.volume,
            error = "query_position failed: " .. tostring(perr),
        }
    end

    local legs, closable = order_rules.close_plan(
        positions, trade.symbol, trade.side, inst.ExchangeID, trade.volume,
        { close_today_first = opts.close_today_first == true }
    )
    local plan = {
        ok = true,
        dry_run = dry_run,
        symbol = trade.symbol,
        side = trade.side,
        volume = trade.volume,
        exchange = inst.ExchangeID,
        closable = closable,
        legs = legs,
    }
    if dry_run then
        return plan
    end

    local timeout_ms = opts.timeout or DEFAULT_TIMEOUT_MS
    for i, leg in ipairs(legs) do
        local state, entry = market_trade(trade.symbol, trade.side, leg.offset, leg.volume, timeout_ms)
        leg.state = state
        leg.volume_traded = entry and entry.volume_traded or 0
        leg.order_sys_id = entry and entry.order_sys_id or nil
        leg.reason = entry and (entry.reason or entry.status_msg) or nil
        leg.fills = entry and summarize_fills(entry.trades) or nil

        if state ~= "filled" then
            local why = leg.reason and (tostring(state) .. ": " .. leg.reason) or tostring(state)
            plan.ok = false
            plan.error = string.format("leg %d (%s %d): %s",
                i, order_rules.OFFSET_NAME[leg.offset] or tostring(leg.offset), leg.volume, why)
            break
        end
    end

    return plan
end

return S
