-- Source (account A) service: wraps ctp.templates.trader in read-only mode
-- (query_only = true), filters out startup historical trades (replayed from
-- Seq = 0 on a fresh flow directory) via follow_rules.new_tracker(), and
-- forwards each new live OnRtnTrade to target.
--
-- config:
--   server      CTP trader account config (required)
--   target      service id/name receiving ("on_trade", trade) (required)
--   query_only  forced true so this service never submits orders
local service = require "service"
local config = service.config
config.query_only = true

local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local follow_rules = dofile(here .. "follow_rules.lua")

local S = require "ctp.templates.trader"
local TARGET = assert(config.target, "source: config.target required")

local tracker = follow_rules.new_tracker()
local book = S._book

local orig_on_login = book.on_login
function book:on_login(front_id, session_id, trading_day)
    local reset = orig_on_login(self, front_id, session_id, trading_day)
    if tracker:on_trading_day(trading_day) then
        service.log.info("source | new trading day %s, trade dedup table reset", tostring(trading_day))
    end
    return reset
end

local orig_on_rtn_trade = book.on_rtn_trade
function book:on_rtn_trade(field)
    local o, became, dup = orig_on_rtn_trade(self, field)
    if not dup and field then
        local st = S.status()
        local trade, err = follow_rules.parse_trade(field, st.trading_day)
        if not trade then
            service.log.warn("source | ignored malformed OnRtnTrade: %s", tostring(err))
        elseif tracker:on_trade(trade) then
            service.log.info("source | live trade %s %s %d @ %.10g (key=%s time=%s)",
                trade.side, trade.symbol, trade.volume, trade.price, trade.key, trade.trade_time)
            local ok, send_err = service.send(TARGET, "on_trade", trade)
            if not ok then
                service.log.error("source | forward trade %s failed: %s", trade.key, tostring(send_err))
            end
        else
            service.log.debug("source | skipped baseline/duplicate trade %s (%s %s %d)",
                trade.key, trade.side, trade.symbol, trade.volume)
        end
    end
    return o, became, dup
end

-- Seed today's existing trades via QryTrade (covering any startup Seq = 0
-- replays that haven't arrived yet) and arm live forwarding.
function S.arm()
    local trades, err = S.query_trade()
    if not trades then
        return nil, "query_trade failed: " .. tostring(err)
    end
    local st = S.status()
    local _, total_skipped = tracker:seed(trades, st.trading_day)
    tracker:arm(st.trading_day)
    service.log.info("source | armed on trading_day=%s (skipped %d existing trades)",
        tostring(st.trading_day), total_skipped)
    return total_skipped
end

return S
