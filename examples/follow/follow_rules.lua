-- Pure-Lua helpers for examples/follow: trade normalization, startup baseline
-- filtering & deduplication, AnyPrice+IOC market order builder, CLI parsing,
-- and same-account loop guard. No service / libuv / FFI required so every rule
-- can be tested offline (see follow_rules_test.lua).
local M = {}

local BYTE_BUY = string.byte("0")
local BYTE_SELL = string.byte("1")

local function trim(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$")
end
M.trim = trim

local function to_byte(v)
    if type(v) == "string" and #v == 1 then return v:byte() end
    return v
end

-- Normalize a CThostFtdcTradeField table into a compact trade event.
-- fallback_day is used if field.TradingDay is empty.
-- Returns trade table, or nil and an error reason when required fields are missing.
function M.parse_trade(field, fallback_day)
    if type(field) ~= "table" then
        return nil, "trade field must be a table"
    end
    local symbol = trim(field.InstrumentID)
    if symbol == "" then
        return nil, "missing InstrumentID"
    end

    local dir = to_byte(field.Direction)
    local side
    if dir == BYTE_BUY then
        side = "buy"
    elseif dir == BYTE_SELL then
        side = "sell"
    else
        return nil, "unknown Direction: " .. tostring(field.Direction)
    end

    local volume = tonumber(field.Volume)
    if not volume or volume <= 0 or volume % 1 ~= 0 then
        return nil, "invalid Volume: " .. tostring(field.Volume)
    end

    local exchange = trim(field.ExchangeID)
    local trade_id = trim(field.TradeID)
    if exchange == "" or trade_id == "" then
        return nil, "missing ExchangeID or TradeID"
    end

    local trading_day = trim(field.TradingDay)
    if trading_day == "" then
        trading_day = trim(fallback_day)
    end

    -- Include trading_day and side so cross-day reuse and self-trades stay distinct.
    local key = table.concat({ trading_day, exchange, trade_id, side }, ":")
    return {
        key = key,
        trading_day = trading_day,
        exchange_id = exchange,
        trade_id = trade_id,
        order_sys_id = trim(field.OrderSysID),
        symbol = symbol,
        side = side,
        volume = volume,
        price = tonumber(field.Price) or 0,
        trade_time = trim(field.TradeTime),
    }
end

-- Check whether two server configs point to the exact same account on the same
-- front (which would cause an infinite self-following feedback loop).
function M.same_account(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    return trim(a.front_addr) == trim(b.front_addr)
        and trim(a.broker) == trim(b.broker)
        and trim(a.user) == trim(b.user)
end

-- Build a CThostFtdcInputOrderField table for an immediate AnyPrice + IOC market order.
-- ctp_consts supplies the THOST_FTDC_* byte constants (pass `require "ctp"`).
function M.build_market_order_fields(symbol, side, offset, volume, order_ref, ctp_consts)
    assert(type(symbol) == "string" and symbol ~= "", "symbol must be a non-empty string")
    assert(side == "buy" or side == "sell", "side must be buy or sell")
    assert(type(volume) == "number" and volume > 0 and volume % 1 == 0, "volume must be a positive integer")
    assert(type(order_ref) == "string" and order_ref ~= "", "order_ref must be a non-empty string")
    assert(type(ctp_consts) == "table", "ctp constants table required")

    local offset_flag
    if type(offset) == "number" then
        assert(offset >= 0 and offset <= 255 and offset % 1 == 0, "invalid offset byte")
        offset_flag = string.char(offset)
    elseif type(offset) == "string" and #offset == 1 then
        offset_flag = offset
    else
        error("offset must be a char byte or 1-character string")
    end

    return {
        InstrumentID = symbol,
        OrderRef = order_ref,
        Direction = side == "buy" and ctp_consts.THOST_FTDC_D_Buy or ctp_consts.THOST_FTDC_D_Sell,
        VolumeTotalOriginal = volume,
        CombOffsetFlag = offset_flag,
        CombHedgeFlag = string.char(ctp_consts.THOST_FTDC_HF_Speculation),
        OrderPriceType = ctp_consts.THOST_FTDC_OPT_AnyPrice,
        LimitPrice = 0.0,
        TimeCondition = ctp_consts.THOST_FTDC_TC_IOC,
        VolumeCondition = ctp_consts.THOST_FTDC_VC_AV,
        MinVolume = 1,
        ContingentCondition = ctp_consts.THOST_FTDC_CC_Immediately,
        StopPrice = 0.0,
        ForceCloseReason = ctp_consts.THOST_FTDC_FCC_NotForceClose,
        IsAutoSuspend = 0,
        UserForceClose = 0,
    }
end

-- Parse CLI arguments:
--   <profile_a> <profile_b> [--dry-run] [--close-today-first] [--timeout MS]
-- Returns opts table, or nil and an error message.
function M.parse_args(argv)
    local opts = {
        profile_a = nil,
        profile_b = nil,
        dry_run = false,
        close_today_first = false,
        timeout = 10000,
    }
    local positional = {}
    local i = 1
    while i <= #argv do
        local a = argv[i]
        if a == "--dry-run" then
            opts.dry_run = true
        elseif a == "--close-today-first" then
            opts.close_today_first = true
        elseif a == "--timeout" then
            i = i + 1
            local v = tonumber(argv[i])
            if not v or v <= 0 or v % 1 ~= 0 then
                return nil, "--timeout requires a positive integer (ms)"
            end
            opts.timeout = v
        elseif type(a) == "string" and a:sub(1, 1) == "-" then
            return nil, "unknown option: " .. a
        elseif type(a) == "string" and a ~= "" then
            positional[#positional + 1] = a
        else
            return nil, "invalid argument"
        end
        i = i + 1
    end

    if #positional ~= 2 then
        return nil, "expected <profile_a> <profile_b>"
    end
    opts.profile_a = positional[1]
    opts.profile_b = positional[2]
    if opts.profile_a == opts.profile_b then
        return nil, "profile_a and profile_b must be different"
    end
    return opts
end

-- Stateful tracker for A's trades:
--   - Before arm(): every OnRtnTrade is absorbed into `seen` and NOT emitted,
--     so RESTART replays during login are skipped.
--   - seed(trades, day): marks all trades returned by query_trade() as seen, so
--     late-arriving RESTART replays after login are also skipped.
--   - After arm(): only unseen trades are emitted (and marked seen so reconnect
--     RESTART replays on the same trading day are never duplicated).
--   - on_trading_day(day): clears `seen` when the trading day rolls forward.
local Tracker = {}
Tracker.__index = Tracker

function M.new_tracker()
    return setmetatable({
        armed = false,
        trading_day = nil,
        seen = {},
        seen_total = 0,
    }, Tracker)
end

function Tracker:_mark(key)
    if self.seen[key] then
        return false
    end
    self.seen[key] = true
    self.seen_total = self.seen_total + 1
    return true
end

function Tracker:on_trading_day(day)
    day = trim(day)
    if day == "" then return false end
    if self.trading_day ~= nil and self.trading_day ~= day then
        self.trading_day = day
        self.seen = {}
        self.seen_total = 0
        return true
    end
    self.trading_day = day
    return false
end

function Tracker:seed(raw_trades, fallback_day)
    local day = trim(fallback_day)
    if day ~= "" and self.trading_day == nil then
        self.trading_day = day
    end
    local added = 0
    for _, field in ipairs(raw_trades or {}) do
        local trade = M.parse_trade(field, self.trading_day)
        if trade and self:_mark(trade.key) then
            added = added + 1
        end
    end
    return added, self.seen_total
end

function Tracker:arm(trading_day)
    if trading_day then
        self:on_trading_day(trading_day)
    end
    self.armed = true
end

-- Process a parsed trade. Returns true iff this trade should be forwarded to B.
function Tracker:on_trade(trade)
    if not trade or not trade.key then return false end
    if trade.trading_day and trade.trading_day ~= "" then
        self:on_trading_day(trade.trading_day)
    end
    local is_new = self:_mark(trade.key)
    if not self.armed then
        return false
    end
    return is_new
end

return M
