-- Offline unit tests for lua/ctp/order_book.lua (pure Lua, no service / FFI).
-- Covers the 12 scenarios from docs/research-order-state.md §5.7 plus
-- additional edge cases (reverse arrival order, cross-session isolation,
-- self-trade dedup, padding preservation, trading day rollover).
package.path = "lua/?.lua;lua/?/init.lua;tests/lua/?.lua;" .. package.path

local t = require "check"
local order_book = require "ctp.order_book"

local OST_AllTraded             = string.byte("0")
local OST_PartTradedQueueing    = string.byte("1")
local OST_PartTradedNotQueueing = string.byte("2")
local OST_NoTradeQueueing       = string.byte("3")
local OST_NoTradeNotQueueing    = string.byte("4")
local OST_Canceled              = string.byte("5")
local OST_Unknown               = string.byte("a")

local OSS_InsertSubmitted       = string.byte("0")
local OSS_Accepted              = string.byte("3")
local OSS_InsertRejected        = string.byte("4")
local OSS_CancelRejected        = string.byte("5")

local BUY, SELL = string.byte("0"), string.byte("1")

local function new_book()
    local b = order_book.new()
    b:on_login(1, 100, "20261102")
    return b
end

local function submit(b, ref, symbol, vol, req_id)
    local o = b:create {
        front_id = 1, session_id = 100, order_ref = ref,
        symbol = symbol or "rb2601", direction = BUY, offset = "0",
        price = 3500, volume = vol or 2,
    }
    b:mark_submitted(o.key, req_id)
    return o
end

-- 1. OnRtnOrder(AllTraded) before OnRtnTrade: finishes once, late trade still recorded (#8)
do
    local b = new_book()
    local o = submit(b, "000000000001", "rb2601", 2, 10)
    t.eq(o.state, "submitted", "initial submitted")
    t.eq(o.terminal, false, "not terminal")

    local o1, became1 = b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000001",
        ExchangeID = "SHFE", OrderSysID = "    101", InstrumentID = "rb2601",
        OrderStatus = OST_AllTraded, OrderSubmitStatus = OSS_Accepted,
        VolumeTotalOriginal = 2, VolumeTraded = 2, StatusMsg = "全部成交",
    }
    t.eq(o1, o, "same order")
    t.eq(became1, true, "AllTraded enters terminal")
    t.eq(o.state, "filled", "state filled")
    t.eq(o.volume_traded, 2, "volume_traded from order")
    t.eq(o.order_sys_id, "    101", "raw padded OrderSysID preserved for cancel")

    -- Late trade arrives after AllTraded: recorded, no second terminal transition
    local o2, became2, dup = b:on_rtn_trade {
        ExchangeID = "SHFE", OrderSysID = "101", TradeID = "T1",
        Direction = BUY, Volume = 2, Price = 3500,
    }
    t.eq(o2, o, "matched by trimmed sys key")
    t.eq(became2, false, "no second terminal transition")
    t.eq(dup, false, "not duplicate")
    t.eq(#o.trades, 1, "late trade recorded")
end

-- 1b. OnRtnTrade reaches full volume BEFORE OnRtnOrder(AllTraded) (#8 reverse order)
do
    local b = new_book()
    local o = submit(b, "000000000002", "rb2601", 2, 11)
    local _, became_q = b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "2", -- leading zeros stripped by broker
        ExchangeID = "SHFE", OrderSysID = "  102", InstrumentID = "rb2601",
        OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted,
        VolumeTotalOriginal = 2, VolumeTraded = 0,
    }
    t.eq(became_q, false, "queueing not terminal")
    t.eq(o.state, "working", "working state (ref normalized)")

    local _, b1 = b:on_rtn_trade {
        ExchangeID = "SHFE", OrderSysID = "  102", TradeID = "T2a", Direction = BUY, Volume = 1,
    }
    t.eq(b1, false, "partial fill not terminal")
    t.eq(o.volume_traded, 1, "partial volume")

    local o2, b2 = b:on_rtn_trade {
        ExchangeID = "SHFE", OrderSysID = "  102", TradeID = "T2b", Direction = BUY, Volume = 1,
    }
    t.eq(o2, o, "second partial matches")
    t.eq(b2, true, "full trade volume enters filled")
    t.eq(o.state, "filled", "filled by trades")
    t.eq(#o.trades, 2, "both trades kept")

    local _, b3 = b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000002",
        ExchangeID = "SHFE", OrderSysID = "  102",
        OrderStatus = OST_AllTraded, OrderSubmitStatus = OSS_Accepted, VolumeTraded = 2,
    }
    t.eq(b3, false, "late AllTraded does not re-fire terminal")
end

-- 2. Orphan trade arrives before OrderSysID is bound, merged once OnRtnOrder arrives (P3)
do
    local b = new_book()
    local o = submit(b, "000000000003", "cu2612", 2, 12)

    local ot, bt, dt = b:on_rtn_trade {
        ExchangeID = "SHFE", OrderSysID = " 200", TradeID = "T200", Direction = BUY, Volume = 2,
    }
    t.eq(ot, nil, "orphan trade buffered")
    t.eq(bt, false, "orphan does not fire terminal yet")
    t.eq(dt, false, "not duplicate")

    local o2, became = b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000003",
        ExchangeID = "SHFE", OrderSysID = " 200",
        OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted, VolumeTraded = 0,
    }
    t.eq(o2, o, "order bound")
    t.eq(became, true, "merged orphan trade finishes order")
    t.eq(o.state, "filled", "filled via orphan merge")
    t.eq(#o.trades, 1, "orphan trade attached")
    t.eq(o.volume_traded, 2, "orphan volume applied")
    t.eq(b.orphan_trades["SHFE:200"], nil, "orphan buffer cleared")
end

-- 3. Trade deduplication on RESTART replay; self-trade opposite direction kept (P4)
do
    local b = new_book()
    local o_buy = submit(b, "000000000004", "rb2601", 2, 13)
    local o_sell = submit(b, "000000000005", "rb2601", 1, 14)
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000004",
        ExchangeID = "SHFE", OrderSysID = "301", OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted }
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000005",
        ExchangeID = "SHFE", OrderSysID = "302", OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted }

    local tr = { ExchangeID = "SHFE", OrderSysID = "301", TradeID = "T300", Direction = BUY, Volume = 1 }
    local _, b1, d1 = b:on_rtn_trade(tr)
    local _, b2, d2 = b:on_rtn_trade(tr) -- RESTART replay duplicate
    t.eq(b1, false, "first partial")
    t.eq(d1, false, "first not dup")
    t.eq(b2, false, "duplicate ignored")
    t.eq(d2, true, "duplicate flagged")
    t.eq(o_buy.volume_traded, 1, "volume not double-counted")
    t.eq(#o_buy.trades, 1, "trade list not duplicated")

    -- Opposite side of self-trade shares TradeID but differs in Direction
    local os, bs, ds = b:on_rtn_trade {
        ExchangeID = "SHFE", OrderSysID = "302", TradeID = "T300", Direction = SELL, Volume = 1,
    }
    t.eq(os, o_sell, "self-trade opposite side matched")
    t.eq(bs, true, "self-trade opposite side filled")
    t.eq(ds, false, "opposite direction is not a duplicate")
end

-- 4. Exchange rejection (OST='5' + OSS='4') -> rejected with StatusMsg (P9)
do
    local b = new_book()
    local o = submit(b, "000000000006", "rb2601", 1, 15)
    local o1, became = b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000006",
        ExchangeID = "SHFE", OrderSysID = "",
        OrderStatus = OST_Canceled, OrderSubmitStatus = OSS_InsertRejected,
        StatusMsg = "价格超出涨跌停板",
    }
    t.eq(o1, o, "matched")
    t.eq(became, true, "exchange reject is terminal")
    t.eq(o.state, "rejected", "rejected, not canceled")
    t.eq(o.reason, "价格超出涨跌停板", "reason carries StatusMsg")
    t.eq(next(b.by_sys), nil, "empty OrderSysID not indexed (P6)")
end

-- 5. OnRspOrderInsert followed by OnErrRtnOrderInsert -> rejected once (P13)
do
    local b = new_book()
    local o = submit(b, "000000000007", "rb2601", 1, 16)
    local o1, b1 = b:on_rsp_order_insert({ OrderRef = "000000000007", InstrumentID = "rb2601" },
        { ErrorID = 31, ErrorMsg = "资金不足" }, 16)
    t.eq(o1, o, "OnRspOrderInsert matched by req_id")
    t.eq(b1, true, "first rejection fires terminal")
    t.eq(o.state, "rejected", "state rejected")
    t.eq(o.error_id, 31, "error_id recorded")
    t.eq(o.reason, "31 资金不足", "reason formatted")

    local o2, b2 = b:on_err_rtn_order_insert({ OrderRef = "000000000007", InstrumentID = "rb2601" },
        { ErrorID = 31, ErrorMsg = "资金不足" })
    t.eq(o2, o, "OnErrRtnOrderInsert finds order")
    t.eq(b2, false, "second rejection is idempotent")
end

-- 5b. OnErrRtnOrderInsert alone rejects submitted order, but does NOT kill working or other-instrument order
do
    local b = new_book()
    local o_sub = submit(b, "000000000008", "rb2601", 1, 17)
    local _, b_wrong = b:on_err_rtn_order_insert({ OrderRef = "000000000008", InstrumentID = "au2612" },
        { ErrorID = 31, ErrorMsg = "other terminal" })
    t.eq(b_wrong, false, "wrong instrument ignored")
    t.eq(o_sub.state, "submitted", "still submitted")

    local _, b_ok = b:on_err_rtn_order_insert({ OrderRef = "000000000008", InstrumentID = "rb2601" },
        { ErrorID = 31, ErrorMsg = "资金不足" })
    t.eq(b_ok, true, "matching submitted order rejected")
    t.eq(o_sub.state, "rejected", "rejected by OnErrRtnOrderInsert")

    local o_work = submit(b, "000000000009", "rb2601", 1, 18)
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000009",
        ExchangeID = "SHFE", OrderSysID = "409", OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted }
    local _, b_work = b:on_err_rtn_order_insert({ OrderRef = "000000000009", InstrumentID = "rb2601" },
        { ErrorID = 22, ErrorMsg = "other session duplicate ref" })
    t.eq(b_work, false, "working order protected from other session's OnErrRtnOrderInsert")
    t.eq(o_work.state, "working", "still working")
end

-- 6 & 7. Cancel failure (FrontID/SessionID=0 echo, ErrorID 26) does NOT change state, order fills later (#9, P12, P10)
do
    local b = new_book()
    local o = submit(b, "000000000010", "rb2601", 1, 19)
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000010",
        ExchangeID = "SHFE", OrderSysID = "500", OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted }

    -- OnRspOrderAction echoes FrontID=0, SessionID=0; matched by pending_cancels / sys_key
    b:register_cancel(99, o.key)
    local oc, err_id, reason = b:on_order_action_error({
        FrontID = 0, SessionID = 0, OrderRef = "", ExchangeID = "SHFE", OrderSysID = "500",
    }, { ErrorID = 26, ErrorMsg = "报单已全成交或已撤销" }, 99)
    t.eq(oc, o, "cancel error matched original order")
    t.eq(err_id, 26, "error id 26")
    t.eq(reason, "26 报单已全成交或已撤销", "cancel reason")
    t.eq(o.state, "working", "cancel error does not change order state")
    t.eq(o.terminal, false, "still not terminal")
    t.eq(o.last_cancel_error.error_id, 26, "last_cancel_error recorded")
    t.eq(b:get("0:0:"), nil, "no bogus 0:0 key created")

    -- OnErrRtnOrderAction (no req_id) matched by ExchangeID+OrderSysID
    local oc2, err_id2 = b:on_order_action_error({
        FrontID = 0, SessionID = 0, ExchangeID = "SHFE", OrderSysID = "500", StatusMsg = "交易所拒撤",
    }, { ErrorID = 26, ErrorMsg = "已成交" }, -1)
    t.eq(oc2, o, "OnErrRtnOrderAction matched by sys_key")
    t.eq(err_id2, 26, "err_id2")

    -- OSS_CancelRejected on OnRtnOrder must NOT kill the order (P10)
    local _, bc = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000010",
        ExchangeID = "SHFE", OrderSysID = "500",
        OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_CancelRejected }
    t.eq(bc, false, "OSS_CancelRejected does not end order")
    t.eq(o.state, "working", "still working after OSS_CancelRejected")

    -- Order subsequently fills
    local _, bf = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000010",
        ExchangeID = "SHFE", OrderSysID = "500",
        OrderStatus = OST_AllTraded, OrderSubmitStatus = OSS_Accepted, VolumeTraded = 1 }
    t.eq(bf, true, "order finishes as filled after cancel fail")
    t.eq(o.state, "filled", "filled")

    -- OSS_CancelRejected carrying a terminal OrderStatus (filled/canceled just before cancel)
    -- must still enter the terminal state, and clear pending_cancels for that order.
    local o_race = submit(b, "000000000019", "rb2601", 1, 29)
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000019",
        ExchangeID = "SHFE", OrderSysID = "509", OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted }
    b:register_cancel(109, o_race.key)
    local _, br = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000019",
        ExchangeID = "SHFE", OrderSysID = "509",
        OrderStatus = OST_AllTraded, OrderSubmitStatus = OSS_CancelRejected, VolumeTraded = 1 }
    t.eq(br, true, "OST_AllTraded + OSS_CancelRejected still transitions to filled")
    t.eq(o_race.state, "filled", "filled despite OSS_CancelRejected")
    t.eq(b.pending_cancels[109], nil, "pending_cancels cleaned on terminal transition")
end

-- 9. OST '2' (PartTradedNotQueueing) and '4' (NoTradeNotQueueing) end as canceled, keeping partial volume (P8)
do
    local b = new_book()
    local o1 = submit(b, "000000000011", "rb2601", 3, 20)
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000011",
        ExchangeID = "SHFE", OrderSysID = "601", OrderStatus = OST_PartTradedQueueing, VolumeTraded = 1 }
    local _, b1 = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000011",
        ExchangeID = "SHFE", OrderSysID = "601", OrderStatus = OST_PartTradedNotQueueing, VolumeTraded = 1 }
    t.eq(b1, true, "OST 2 ends order")
    t.eq(o1.state, "canceled", "OST 2 -> canceled")
    t.eq(o1.volume_traded, 1, "OST 2 preserves partial fill")

    local o2 = submit(b, "000000000012", "rb2601", 1, 21)
    local _, b2 = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000012",
        ExchangeID = "SHFE", OrderSysID = "602", OrderStatus = OST_NoTradeNotQueueing, VolumeTraded = 0 }
    t.eq(b2, true, "OST 4 ends order")
    t.eq(o2.state, "canceled", "OST 4 -> canceled")
end

-- 10. No state regression: rejected -> Unknown / NoTradeQueueing stays rejected (P2)
do
    local b = new_book()
    local o = submit(b, "000000000013", "rb2601", 1, 22)
    b:on_rsp_order_insert({ OrderRef = "000000000013" }, { ErrorID = 31, ErrorMsg = "no money" }, 22)
    t.eq(o.state, "rejected", "rejected")

    local _, b1 = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000013",
        OrderStatus = OST_Unknown, OrderSubmitStatus = OSS_InsertSubmitted }
    local _, b2 = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000013",
        OrderStatus = OST_NoTradeQueueing, OrderSubmitStatus = OSS_Accepted }
    t.eq(b1, false, "Unknown cannot regress rejected")
    t.eq(b2, false, "NoTradeQueueing cannot regress rejected")
    t.eq(o.state, "rejected", "still rejected")
end

-- 11. Same OrderSysID on two exchanges does not collide (P5)
do
    local b = new_book()
    local o_shfe = submit(b, "000000000014", "rb2601", 1, 23)
    local o_dce  = submit(b, "000000000015", "i2601",  1, 24)
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000014",
        ExchangeID = "SHFE", OrderSysID = "777", OrderStatus = OST_NoTradeQueueing }
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000015",
        ExchangeID = "DCE",  OrderSysID = "777", OrderStatus = OST_NoTradeQueueing }

    local ot, bt = b:on_rtn_trade {
        ExchangeID = "DCE", OrderSysID = "777", TradeID = "TD1", Direction = BUY, Volume = 1,
    }
    t.eq(ot, o_dce, "trade matched DCE order only")
    t.eq(bt, true, "DCE filled")
    t.eq(o_dce.state, "filled", "DCE state filled")
    t.eq(o_shfe.state, "working", "SHFE order untouched")
end

-- 12. External / replayed orders & trading day rollover
do
    local b = new_book()
    local ext, became = b:on_rtn_order {
        FrontID = 9, SessionID = 999, OrderRef = "000000000001",
        ExchangeID = "SHFE", OrderSysID = "900", InstrumentID = "ag2612",
        OrderStatus = OST_AllTraded, VolumeTotalOriginal = 1, VolumeTraded = 1,
    }
    t.eq(ext.is_local, false, "external order marked non-local")
    t.eq(became, true, "external order reached terminal")
    t.eq(b:active_count(), 0, "no active orders")

    -- Reconnect on same trading day keeps ledger
    t.eq(b:on_login(1, 200, "20261102"), false, "same day: no reset")
    t.eq(b:get(ext.key), ext, "order preserved across reconnect")

    -- New trading day resets ledger
    t.eq(b:on_login(1, 300, "20261103"), true, "new day: reset")
    t.eq(b:get(ext.key), nil, "old day orders cleared")
    t.eq(next(b.trades_seen), nil, "trades_seen cleared")
end

-- 13. Unified FSM: two-stage timeout -> canceling (no regression to working) -> canceled
do
    local b = new_book()
    local o = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000030",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 1000, cancel_timeout = 3000,
    }
    b:mark_submitted(o.key, 30)
    local a1 = b:drain_actions()
    t.eq(#a1, 1, "submit with timeout emits 1 action")
    t.eq(a1[1].type, "set_timer", "arms fill timer")
    t.eq(a1[1].ms, 1000, "fill timer 1000ms")
    t.eq(o.timer_phase, "fill", "timer_phase is fill")

    -- Fill timer expires -> canceling + send_cancel
    b:on_timer(o.key)
    local a2 = b:drain_actions()
    t.eq(o.state, "canceling", "enters canceling state")
    t.eq(#a2, 1, "emits send_cancel only")
    t.eq(a2[1].type, "send_cancel", "action is send_cancel")
    t.eq(a2[1].order, o, "send_cancel carries order")

    -- Working update while canceling must NOT regress state back to working
    b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000030",
        ExchangeID = "SHFE", OrderSysID = "930", OrderStatus = OST_NoTradeQueueing }
    t.eq(o.state, "canceling", "canceling does not regress to working")

    -- Cancel accepted -> arms grace timer
    b:on_cancel_sent(o.key, 301)
    local a3 = b:drain_actions()
    t.eq(#a3, 1, "cancel_sent emits grace timer")
    t.eq(a3[1].type, "set_timer", "arms cancel_grace timer")
    t.eq(a3[1].ms, 3000, "grace timer 3000ms")
    t.eq(o.cancel_sent, true, "cancel_sent flagged")
    t.eq(b.pending_cancels[301], o.key, "cancel req indexed")

    -- Canceled arrives before grace expires -> clear_timer + settle("canceled")
    local _, became = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000030",
        ExchangeID = "SHFE", OrderSysID = "930", OrderStatus = OST_Canceled }
    local a4 = b:drain_actions()
    t.eq(became, true, "canceled is terminal")
    t.eq(o.state, "canceled", "state canceled")
    t.eq(o.terminal, true, "terminal true")
    t.eq(o.settled, true, "settled true")
    t.eq(#a4, 2, "clear_timer + settle")
    t.eq(a4[1].type, "clear_timer", "first clears timer")
    t.eq(a4[2].type, "settle", "then settles")
    t.eq(a4[2].result, "canceled", "settle result canceled")
end

-- 14. Unified FSM: grace expires -> cancel_timeout (settled=true, terminal=false), late fill updates without double settle
do
    local b = new_book()
    local o = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000031",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 2000,
    }
    b:mark_submitted(o.key, 31)
    b:drain_actions()

    b:on_timer(o.key) -- fill -> send_cancel
    b:drain_actions()
    b:on_cancel_sent(o.key, 311) -- -> set_timer(2000)
    b:drain_actions()

    -- Grace timer expires
    b:on_timer(o.key)
    local a = b:drain_actions()
    t.eq(o.state, "cancel_timeout", "state is cancel_timeout")
    t.eq(o.terminal, false, "cancel_timeout is NOT terminal")
    t.eq(o.settled, true, "cancel_timeout IS settled")
    t.eq(o.settle_result, "timedout", "settle_result is timedout")
    t.eq(#a, 1, "emits 1 settle action")
    t.eq(a[1].type, "settle", "action is settle")
    t.eq(a[1].result, "timedout", "result is timedout")

    -- Late AllTraded arrives: updates order to terminal filled without emitting a second settle
    local _, became = b:on_rtn_order { FrontID = 1, SessionID = 100, OrderRef = "000000000031",
        ExchangeID = "SHFE", OrderSysID = "931", OrderStatus = OST_AllTraded, VolumeTraded = 1 }
    local a_late = b:drain_actions()
    t.eq(became, true, "late AllTraded still transitions to terminal")
    t.eq(o.state, "filled", "late AllTraded updates state to filled")
    t.eq(o.terminal, true, "now terminal")
    t.eq(#a_late, 0, "no second settle emitted")
end

-- 15. Unified FSM: transient cancel send failures retry with bounded attempts, then wait remaining grace
do
    local b = new_book()
    local o = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000032",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 1000, cancel_timeout = 3000, cancel_retry_ms = 500, max_cancel_retries = 3,
    }
    b:mark_submitted(o.key, 32)
    b:drain_actions()

    -- Attempt 1 fails (retryable) -> retry timer 500ms
    b:on_timer(o.key)
    t.eq(b:drain_actions()[1].type, "send_cancel", "attempt 1 send_cancel")
    b:on_cancel_send_failed(o.key, "rate limit", true, -3)
    local r1 = b:drain_actions()
    t.eq(#r1, 1, "retry 1 armed")
    t.eq(r1[1].type, "set_timer", "retry 1 timer")
    t.eq(r1[1].ms, 500, "retry 1 delay 500ms")
    t.eq(o.last_cancel_error.error_id, -3, "last_cancel_error stores -3")

    -- Attempt 2 fails -> retry timer 500ms (remaining 2500)
    b:on_timer(o.key)
    t.eq(b:drain_actions()[1].type, "send_cancel", "attempt 2 send_cancel")
    b:on_cancel_send_failed(o.key, "network failure", true, -1)
    local r2 = b:drain_actions()
    t.eq(r2[1].type, "set_timer", "retry 2 timer")
    t.eq(r2[1].ms, 500, "retry 2 delay 500ms")

    -- Attempt 3 fails (max_cancel_retries=3 reached) -> wait remaining grace 2000ms
    b:on_timer(o.key)
    t.eq(b:drain_actions()[1].type, "send_cancel", "attempt 3 send_cancel")
    b:on_cancel_send_failed(o.key, "network failure", true, -1)
    local r3 = b:drain_actions()
    t.eq(r3[1].type, "set_timer", "grace timer after retries exhausted")
    t.eq(r3[1].ms, 2000, "remaining grace is 2000ms")
    t.eq(o.timer_phase, "cancel_grace", "phase is cancel_grace")

    -- Grace expires -> timedout
    b:on_timer(o.key)
    local rf = b:drain_actions()
    t.eq(rf[1].type, "settle", "settles after grace")
    t.eq(rf[1].result, "timedout", "timedout")
end

-- 16. Unified FSM: non-retryable failure & cancel_timeout=0 settle immediately; manual cancel avoids duplicate
do
    local b = new_book()

    -- Non-retryable cancel failure settles immediately
    local o1 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000033",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 3000,
    }
    b:mark_submitted(o1.key, 33)
    b:drain_actions()
    b:on_timer(o1.key)
    b:drain_actions()
    b:on_cancel_send_failed(o1.key, "invalid argument", false, -101)
    local a1 = b:drain_actions()
    t.eq(#a1, 1, "non-retryable settles immediately")
    t.eq(a1[1].type, "settle", "settle action")
    t.eq(a1[1].result, "timedout", "timedout result")

    -- cancel_timeout = 0 settles immediately once cancel is sent
    local o2 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000034",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 0,
    }
    b:mark_submitted(o2.key, 34)
    b:drain_actions()
    b:on_timer(o2.key)
    t.eq(b:drain_actions()[1].type, "send_cancel", "cancel_timeout=0 still sends cancel")
    b:on_cancel_sent(o2.key, 341)
    local a2 = b:drain_actions()
    t.eq(#a2, 1, "cancel_timeout=0 settles right after send")
    t.eq(a2[1].type, "settle", "settle")
    t.eq(a2[1].result, "timedout", "timedout")

    -- Manual cancel before fill timeout prevents duplicate send_cancel
    local o3 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000035",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 2500,
    }
    b:mark_submitted(o3.key, 35)
    b:drain_actions()
    b:on_cancel_sent(o3.key, 351)
    t.eq(o3.state, "canceling", "manual cancel moves to canceling")
    t.eq(#b:drain_actions(), 0, "manual cancel does not disturb fill timer")
    b:on_timer(o3.key)
    local a3 = b:drain_actions()
    t.eq(#a3, 1, "fill timeout does not resend cancel")
    t.eq(a3[1].type, "set_timer", "enters grace timer directly")
    t.eq(a3[1].ms, 2500, "grace 2500ms")
end

-- 17. Unified FSM: on_stop and trading-day rollover settle unsettled orders without falsifying terminal
do
    local b = new_book()
    local o = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000036",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 1000,
    }
    b:mark_submitted(o.key, 36)
    b:drain_actions()

    b:on_stop("stopped")
    local a = b:drain_actions()
    t.eq(#a, 2, "on_stop emits clear_timer + settle")
    t.eq(a[1].type, "clear_timer", "clears timer")
    t.eq(a[2].type, "settle", "settles order")
    t.eq(a[2].result, "stopped", "result stopped")
    t.eq(o.settled, true, "settled true")
    t.eq(o.terminal, false, "terminal stays false on stop")

    b:on_stop("stopped")
    t.eq(#b:drain_actions(), 0, "second on_stop is idempotent")

    -- Rollover settles lingering unsettled orders before wiping book
    local o2 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000037",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 1000,
    }
    b:mark_submitted(o2.key, 37)
    b:drain_actions()
    t.eq(b:on_login(1, 200, "20261105"), true, "rollover resets book")
    local ar = b:drain_actions()
    t.eq(#ar, 2, "rollover emits clear_timer + settle")
    t.eq(ar[1].type, "clear_timer", "rollover clears timer")
    t.eq(ar[2].type, "settle", "rollover settles lingering order")
    t.eq(ar[2].result, "stopped", "rollover settle result")
    t.eq(b:get(o2.key), nil, "old order wiped after settling")
end

-- 18. trading_day in make_trade_key and silent hydrate_from_query
do
    t.eq(order_book.make_trade_key("CFFEX", "T1", BUY), "CFFEX:T1:" .. BUY, "3-arg make_trade_key")
    t.eq(order_book.make_trade_key("CFFEX", "T1", BUY, "20261104"), "20261104:CFFEX:T1:" .. BUY, "4-arg make_trade_key with day")

    local b = new_book()
    local stats = b:hydrate_from_query(
        {
            {
                FrontID = 1, SessionID = 90, OrderRef = "000000000001",
                ExchangeID = "CFFEX", OrderSysID = "   101",
                InstrumentID = "IM2612", Direction = BUY, CombOffsetFlag = "0",
                LimitPrice = 6000.2, VolumeTotalOriginal = 2, VolumeTraded = 2,
                OrderStatus = string.byte("0"), OrderSubmitStatus = string.byte("3"),
            },
            {
                FrontID = 1, SessionID = 90, OrderRef = "000000000002",
                ExchangeID = "CFFEX", OrderSysID = "   102",
                InstrumentID = "IM2612", Direction = SELL, CombOffsetFlag = "1",
                LimitPrice = 6010.0, VolumeTotalOriginal = 1, VolumeTraded = 0,
                OrderStatus = string.byte("3"), OrderSubmitStatus = string.byte("3"),
            },
        },
        {
            {
                TradingDay = "20261104", ExchangeID = "CFFEX", TradeID = "TR1",
                OrderSysID = "   101", Direction = BUY, Volume = 2, Price = 6000.2,
            },
            {
                TradingDay = "20261104", ExchangeID = "CFFEX", TradeID = "TR1",
                OrderSysID = "   101", Direction = BUY, Volume = 2, Price = 6000.2,
            },
        }
    )
    t.eq(stats.orders, 2, "hydrate count orders")
    t.eq(stats.trades, 1, "hydrate count unique trades")
    t.eq(stats.duplicates, 1, "hydrate count dup trades")
    t.eq(#b:drain_actions(), 0, "hydrate emits zero live actions")

    local o1 = b:get(order_book.make_key(1, 90, "1"))
    local o2 = b:get(order_book.make_key(1, 90, "2"))
    t.eq(o1 and o1.state, "filled", "hydrated filled order")
    t.eq(o1 and o1.terminal, true, "hydrated filled terminal")
    t.eq(o1 and o1.settled, true, "hydrated settled silently")
    t.eq(o1 and o1.volume_traded_by_trades, 2, "hydrated trade volume")
    t.eq(o2 and o2.state, "working", "hydrated working order")
    t.eq(o2 and o2.terminal, false, "hydrated working non-terminal")
    t.eq(b:active_count(), 1, "hydrated active count")

    -- Duplicate live OnRtnTrade after hydration is ignored; different TradingDay is distinct
    local _, _, dup = b:on_rtn_trade {
        TradingDay = "20261104", ExchangeID = "CFFEX", TradeID = "TR1",
        OrderSysID = "   101", Direction = BUY, Volume = 2, Price = 6000.2,
    }
    t.eq(dup, true, "live duplicate after hydrate ignored")
    local _, _, dup_next_day = b:on_rtn_trade {
        TradingDay = "20261105", ExchangeID = "CFFEX", TradeID = "TR1",
        OrderSysID = "   102", Direction = BUY, Volume = 1, Price = 6005.0,
    }
    t.eq(dup_next_day, false, "same TradeID on different TradingDay is not duplicate")

    -- Pre-existing unsettled local order reaching terminal via hydrate_from_query
    -- disarms its timer and settles instead of getting stuck with terminal=true, settled=false
    local local_o = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000040",
        symbol = "IM2612", direction = BUY, offset = "0", price = 6000, volume = 1,
        timeout = 5000,
    }
    b:mark_submitted(local_o.key, 40)
    b:drain_actions()
    b:hydrate_from_query({
        {
            FrontID = 1, SessionID = 100, OrderRef = "000000000040",
            ExchangeID = "CFFEX", OrderSysID = "   140",
            InstrumentID = "IM2612", Direction = BUY, CombOffsetFlag = "0",
            LimitPrice = 6000, VolumeTotalOriginal = 1, VolumeTraded = 1,
            OrderStatus = string.byte("0"), OrderSubmitStatus = string.byte("3"),
        },
    }, nil)
    local ha = b:drain_actions()
    t.eq(#ha, 2, "hydrate settles pre-existing local unsettled order")
    t.eq(ha[1].type, "clear_timer", "clears local order timer")
    t.eq(ha[2].type, "settle", "emits settle for local order")
    t.eq(ha[2].result, "filled", "settle result is filled")
end

-- 19. Reconnect auto-cancel compensation for timeout orders stranded during >3s disconnect
do
    local b = new_book()

    -- 19a. Confirmed working order (o.raw ~= nil) times out offline -> on_ready() compensates immediately
    --      with transient (-3) retry support and single-send guarantee
    local o1 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000051",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 2,
        timeout = 500, cancel_timeout = 1000, cancel_retry_ms = 500, max_cancel_retries = 2,
    }
    b:mark_submitted(o1.key, 51)
    b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000051",
        ExchangeID = "SHFE", OrderSysID = "  51", InstrumentID = "rb2601",
        VolumeTotalOriginal = 2, VolumeTraded = 0, OrderStatus = string.byte("3"),
    }
    b:drain_actions()

    b:on_disconnect()
    b:on_timer(o1.key) -- fill timeout while disconnected
    t.eq(o1.cancel_wanted, true, "fill timeout sets cancel_wanted")
    b:drain_actions()
    b:on_cancel_send_failed(o1.key, "disconnected", true) -- retry 500ms
    b:drain_actions()
    b:on_timer(o1.key) -- attempt 2
    b:drain_actions()
    b:on_cancel_send_failed(o1.key, "disconnected", true) -- grace 500ms
    b:drain_actions()
    b:on_timer(o1.key) -- grace expires -> cancel_timeout
    local sa = b:drain_actions()
    t.eq(sa[1] and sa[1].type, "settle", "settled as timedout while offline")
    t.eq(o1.state, "cancel_timeout", "state is cancel_timeout")
    t.eq(o1.cancel_sent, false, "cancel never reached SDK")

    -- Reconnect ready: immediately emits send_cancel; transient -3 retries without re-settling
    b:on_ready()
    local ra = b:drain_actions()
    t.eq(#ra, 1, "on_ready emits compensated send_cancel")
    t.eq(ra[1].type, "send_cancel", "action is send_cancel")
    t.eq(o1.state, "canceling", "moves back to canceling")

    b:on_cancel_send_failed(o1.key, "rate limit", true, -3)
    local rta = b:drain_actions()
    t.eq(#rta, 1, "transient -3 on post-settle cancel arms retry")
    t.eq(rta[1].type, "set_timer", "arms retry timer")
    t.eq(rta[1].ms, 500, "retry timer 500ms")

    -- Partial fill arriving during rate-limit backoff does NOT bypass the retry timer
    b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000051",
        ExchangeID = "SHFE", OrderSysID = "  51", InstrumentID = "rb2601",
        VolumeTotalOriginal = 2, VolumeTraded = 1, OrderStatus = string.byte("1"),
    }
    t.eq(#b:drain_actions(), 0, "active retry timer not disturbed by partial fill")

    b:on_timer(o1.key)
    local rta2 = b:drain_actions()
    t.eq(#rta2, 1, "retry timer emits send_cancel")
    t.eq(rta2[1].type, "send_cancel", "second compensated attempt")
    b:on_cancel_sent(o1.key, 510)
    t.eq(o1.cancel_sent, true, "cancel_sent locked true")
    t.eq(#b:drain_actions(), 0, "no extra timer or duplicate settle after post-timeout send")

    -- Further reconnects or QryOrder hydrations never double-send cancel
    b:on_disconnect()
    b:on_ready()
    b:hydrate_from_query({
        {
            FrontID = 1, SessionID = 100, OrderRef = "000000000051",
            ExchangeID = "SHFE", OrderSysID = "  51", InstrumentID = "rb2601",
            VolumeTotalOriginal = 2, VolumeTraded = 1, OrderStatus = string.byte("1"),
        },
    }, nil)
    t.eq(#b:drain_actions(), 0, "cancel_sent=true prevents duplicate cancel across reconnect/hydrate")

    -- 19b. Order filled during disconnect (RESUME pushes fill before on_ready) sends zero cancels
    local o2 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000052",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 0,
    }
    b:mark_submitted(o2.key, 52)
    b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000052",
        ExchangeID = "SHFE", OrderSysID = "  52", InstrumentID = "rb2601",
        VolumeTotalOriginal = 1, VolumeTraded = 0, OrderStatus = string.byte("3"),
    }
    b:drain_actions()
    b:on_disconnect()
    b:on_timer(o2.key)
    b:on_cancel_send_failed(o2.key, "disconnected", true)
    b:drain_actions()
    t.eq(o2.state, "cancel_timeout", "o2 timed out while offline")

    -- RESUME delivers AllTraded after login, before on_ready()
    b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000052",
        ExchangeID = "SHFE", OrderSysID = "  52", InstrumentID = "rb2601",
        VolumeTotalOriginal = 1, VolumeTraded = 1, OrderStatus = string.byte("0"),
    }
    b:on_ready()
    t.eq(#b:drain_actions(), 0, "filled during disconnect: zero wasted cancel on ready")

    -- 19c. Unconfirmed order (o.raw == nil) does NOT blind-cancel on ready; cancels once confirmed
    local o3 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000053",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 0,
    }
    local o4 = b:create {
        front_id = 1, session_id = 100, order_ref = "000000000054",
        symbol = "rb2601", direction = BUY, offset = "0", price = 3500, volume = 1,
        timeout = 500, cancel_timeout = 0,
    }
    b:mark_submitted(o3.key, 53)
    b:mark_submitted(o4.key, 54)
    b:drain_actions()
    b:on_disconnect()
    b:on_timer(o3.key); b:on_cancel_send_failed(o3.key, "disconnected", true)
    b:on_timer(o4.key); b:on_cancel_send_failed(o4.key, "disconnected", true)
    b:drain_actions()

    b:on_ready()
    t.eq(#b:drain_actions(), 0, "unconfirmed orders (raw == nil) are not blind-canceled on ready")

    -- o3 confirmed post-ready via OnRtnOrder -> compensated immediately; o4 stays lost -> stays quiet
    b:on_rtn_order {
        FrontID = 1, SessionID = 100, OrderRef = "000000000053",
        ExchangeID = "SHFE", OrderSysID = "  53", InstrumentID = "rb2601",
        VolumeTotalOriginal = 1, VolumeTraded = 0, OrderStatus = string.byte("3"),
    }
    local ca3 = b:drain_actions()
    t.eq(#ca3, 1, "post-ready OnRtnOrder confirmation triggers pending cancel for o3")
    t.eq(ca3[1].type, "send_cancel", "send_cancel for o3")
    t.eq(ca3[1].key, o3.key, "target is o3")
    t.eq(o4.cancel_sent, false, "truly lost order o4 never sent bogus cancel")
end

t.done()
