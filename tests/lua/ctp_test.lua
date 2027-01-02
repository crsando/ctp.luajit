-- Offline tests of lua/ctp: loads libctpc.so from $CTPC_LIBDIR, never
-- connects. Run from the repository root: make test-lua.
package.path = "lua/?.lua;lua/?/init.lua;tests/lua/?.lua;" .. package.path

local ffi = require "ffi"
local t = require "check"
local ctp = require "ctp"

-- constants from ThostFtdcUserApiDataType.h
t.eq(ctp.THOST_FTDC_AF_Delete, string.byte("0"), "char constant")
t.eq(ctp.THOST_FTDC_D_Sell, string.byte("1"), "char constant")
t.eq(ctp.THOST_FTDC_VTC_BankBankToFuture, "102001", "multi-char constant")

-- new_struct / totable round trip
do
    local p = ctp.new_struct("CThostFtdcInputOrderField", {
        InstrumentID = "rb2601",
        ExchangeID = "SHFE",
        Direction = ctp.THOST_FTDC_D_Sell,
        TimeCondition = "3", -- a char field also takes a one-character string
        LimitPrice = 3500.5,
        VolumeTotalOriginal = 3,
    })
    local o = ctp.totable(p, "CThostFtdcInputOrderField")
    t.eq(o.InstrumentID, "rb2601", "string field")
    t.eq(o.ExchangeID, "SHFE", "string field")
    t.eq(o.Direction, string.byte("1"), "char field as byte")
    t.eq(o.TimeCondition, string.byte("3"), "char field from string")
    t.eq(o.LimitPrice, 3500.5, "double field")
    t.eq(o.VolumeTotalOriginal, 3, "int field")
    t.eq(o.OrderRef, "", "unset string field")

    -- the longest string that fits, and one byte more
    local size = ffi.sizeof(p.ExchangeID)
    local fits = string.rep("x", size - 1)
    t.eq(ctp.totable(ctp.new_struct("CThostFtdcInputOrderActionField", { ExchangeID = fits }),
        "CThostFtdcInputOrderActionField").ExchangeID, fits, "string of size - 1 fits")
    t.raises(function () ctp.new_struct("CThostFtdcInputOrderActionField", { ExchangeID = fits .. "x" }) end,
        "longer than", "oversized string")

    -- non-NUL-terminated char field must stop at its fixed array length
    local raw_order = ctp.new_struct("CThostFtdcInputOrderActionField", {
        InstrumentID = "rb2601",
    })
    local ex_cap = ffi.sizeof(raw_order.ExchangeID)
    ffi.fill(raw_order.ExchangeID, ex_cap, string.byte("X"))
    t.eq(ctp.totable(raw_order, "CThostFtdcInputOrderActionField").ExchangeID,
        string.rep("X", ex_cap), "unterminated char array bounded by field size")

    t.raises(function () ctp.new_struct("CThostFtdcInputOrderActionField", { NoSuchField = 1 }) end,
        "has no field NoSuchField", "unknown field")
    t.raises(function () ctp.new_struct("CThostFtdcInputOrderActionField", { InstrumentID = 1 }) end,
        "string expected", "number for a string field")
    t.raises(function () ctp.new_struct("CThostFtdcInputOrderField", { VolumeTotalOriginal = "3" }) end,
        "number expected", "string for an int field")
    t.raises(function () ctp.new_struct("CThostFtdcNoSuchField") end, "unknown struct", "unknown struct")
end

-- GBK text: ctp.gbk through the system iconv, and totable(..., true) as
-- cast_rsp uses it. "\196\227\186\195" is 你好 in GBK.
do
    local gbk = require "ctp.gbk"
    t.eq(gbk.available, true, "iconv available")
    t.eq(gbk.error, nil, "iconv no error")
    t.eq(gbk.to_utf8("\196\227\186\195"), "你好", "gbk to utf8")
    t.eq(gbk.to_utf8("rb2601"), "rb2601", "ascii unchanged")
    t.eq(gbk.to_utf8(""), "", "empty unchanged")
    t.eq(gbk.to_utf8(nil), nil, "nil unchanged")
    t.eq(gbk.to_utf8("CTP:\196\227\186"), "CTP:你", "sequence cut at the end is dropped")
    t.eq(gbk.to_utf8("\255\255x"), "\255\255x", "invalid input returned as is")
    t.eq(gbk.to_utf8(string.rep("\196\227", 40)), string.rep("你", 40), "long string")
    t.eq(gbk.to_utf8("\162\227"), "€", "GB18030 euro sign")
    -- Some iconv implementations map 0x80 to € (1 byte -> 3 UTF-8 bytes); others reject it.
    local euro_single = gbk.to_utf8("\128")
    t.eq(euro_single == "€" or euro_single == "\128", true, "0x80 never fails with E2BIG")

    local p = ctp.new_struct("CThostFtdcOrderField", {
        InstrumentID = "rb2601",
        StatusMsg = "\196\227\186\195",
        OrderMemo = "\196\227",
        ExchangeInstID = "\196\227", -- not a text field: stays raw
    })
    local raw = ctp.totable(p, "CThostFtdcOrderField")
    t.eq(raw.StatusMsg, "\196\227\186\195", "totable keeps raw bytes")
    local o = ctp.totable(p, "CThostFtdcOrderField", true)
    t.eq(o.StatusMsg, "你好", "StatusMsg converted")
    t.eq(o.OrderMemo, "你", "OrderMemo converted")
    t.eq(o.ExchangeInstID, "\196\227", "non-text field not converted")
    t.eq(o.InstrumentID, "rb2601", "id unchanged")

    local i = ctp.totable(ctp.new_struct("CThostFtdcRspInfoField",
        { ErrorID = 31, ErrorMsg = "CTP:\196\227\186\195" }), "CThostFtdcRspInfoField", true)
    t.eq(i.ErrorMsg, "CTP:你好", "ErrorMsg converted")
    local n = ctp.totable(ctp.new_struct("CThostFtdcInstrumentField",
        { InstrumentName = "\196\227\186\195" }), "CThostFtdcInstrumentField", true)
    t.eq(n.InstrumentName, "你好", "InstrumentName converted")
end

-- new_trader checks the account strings before they reach strcpy
do
    local server = { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "secret" }
    local trader = ctp.new_trader(server)
    t.eq(ffi.string(trader.trader.app_id), "", "app_id defaults to empty")
    t.eq(trader.trader.production_mode, true, "trader defaults to production mode")
    local eval_trader = ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p", production = false }
    t.eq(eval_trader.trader.production_mode, false, "trader production=false selects eval mode")
    local eval_md = ctp.new_collector { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", production = false }
    t.eq(eval_md.md.production_mode, false, "collector production=false selects eval mode")
    local default_md = ctp.new_collector { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001" }
    t.eq(default_md.md.production_mode, true, "collector defaults to production mode")
    t.raises(function ()
        ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p", production = "false" }
    end, "production must be a boolean", "non-boolean production refused")

    t.raises(function () ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001" } end,
        "password must be a string", "missing password")
    t.raises(function ()
        ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = string.rep("9", 11), user = "u", pass = "p" }
    end, "broker is longer than 10 bytes", "oversized broker")
    t.raises(function ()
        ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "u", pass = "p",
            app_id = string.rep("a", 33) }
    end, "app_id is longer than 32 bytes", "oversized app_id refused before reqAuthenticate")
    t.raises(function ()
        ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "u", pass = "p",
            auth_code = string.rep("c", 17) }
    end, "auth_code is longer than 16 bytes", "oversized auth_code refused before reqAuthenticate")
    local max_auth = ctp.new_trader {
        front_addr = "tcp://127.0.0.1:1", broker = "9999", user = string.rep("u", 15), pass = "p",
        app_id = string.rep("a", 32), auth_code = string.rep("c", 16),
    }
    t.eq(ffi.string(max_auth.trader.user), string.rep("u", 15), "15-byte TThostFtdcUserIDType accepted")
    t.eq(ffi.string(max_auth.trader.app_id), string.rep("a", 32), "32-byte app_id accepted")
    t.eq(ffi.string(max_auth.trader.auth_code), string.rep("c", 16), "16-byte auth_code accepted")
    -- 15-byte UserID must not crash request_struct when target struct has 12-byte InvestorID
    local long_user_qry = ctp.totable(max_auth:request_struct("QryTradingAccount"), "CThostFtdcQryTradingAccountField")
    t.eq(long_user_qry.BrokerID, "9999", "BrokerID default filled for 15-byte user")
    t.eq(long_user_qry.InvestorID, "", "12-byte InvestorID default skipped safely when user > 12 bytes")
    t.raises(function ()
        ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = string.rep("u", 16), pass = "p" }
    end, "user is longer than 15 bytes", "oversized 16-byte user refused")
    local max_md = ctp.new_collector { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = string.rep("m", 15) }
    t.eq(ffi.string(max_md.md.user), string.rep("m", 15), "collector 15-byte user accepted")
    t.raises(function ()
        ctp.new_collector { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = string.rep("m", 16) }
    end, "user is longer than 15 bytes", "collector oversized 16-byte user refused")

    -- empty subscribe/unsubscribe returns CTPC_E_INVALID instead of an FFI type error
    local rc_sub, err_sub = default_md:subscribe {}
    t.eq(rc_sub, -101, "empty subscribe returns CTPC_E_INVALID")
    t.eq(err_sub, "no valid symbol table", "empty subscribe message")
    local rc_unsub, err_unsub = default_md:unsubscribe {}
    t.eq(rc_unsub, -101, "empty unsubscribe returns CTPC_E_INVALID")
    t.eq(err_unsub, "no valid symbol table", "empty unsubscribe message")
    t.raises(function () ctp.new_collector { front_addr = "tcp://127.0.0.1:1", broker = "9999" } end,
        "user must be a string", "collector without user")
    -- the SDK crashes on these
    t.raises(function () ctp.new_collector { front_addr = "127.0.0.1:1", broker = "9999", user = "u" } end,
        "must look like tcp://host:port", "collector front without protocol")
    t.raises(function () ctp.new_trader { front_addr = "127.0.0.1:1", broker = "9999", user = "u", pass = "p" } end,
        "must look like tcp://host:port", "trader front without protocol")

    -- provider resolution (default "ctp", explicit provider, format and missing-library checks)
    local default_trader_lib = ffi.string(trader.trader.trader_lib)
    local default_md_lib = ffi.string(default_md.md.md_lib)
    t.eq(default_trader_lib ~= "", true, "default trader resolves library path")
    t.eq(default_md_lib ~= "", true, "default collector resolves library path")
    local explicit_tr = ctp.new_trader {
        front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p", provider = "ctp",
    }
    t.eq(ffi.string(explicit_tr.trader.trader_lib), default_trader_lib, "trader explicit provider=ctp matches default")
    local explicit_md = ctp.new_collector {
        front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", provider = "ctp",
    }
    t.eq(ffi.string(explicit_md.md.md_lib), default_md_lib, "collector explicit provider=ctp matches default")
    t.raises(function ()
        ctp.new_trader {
            front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p",
            provider = "ctp-6.7.13",
        }
    end, "invalid provider", "versioned provider string rejected")
    t.raises(function ()
        ctp.new_trader {
            front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p",
            provider = "openctp",
        }
    end, "cannot find trader library", "missing external trader provider rejected")
    t.raises(function ()
        ctp.new_collector {
            front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001",
            provider = "openctp",
        }
    end, "cannot find md library", "missing external md provider rejected")
    t.raises(function ()
        ctp.new_trader {
            front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p",
            provider = 123,
        }
    end, "provider must be a string", "non-string provider rejected")
end

-- requests: before start every request fails at once, without a request id
do
    local trader = ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p" }
    local rc, err = trader:req("QryTradingAccount")
    t.eq(rc, -100, "request before start")
    t.eq(err, "trader not started", "request before start message")
    t.eq(tonumber(trader.trader.req_id), 0, "failed request takes no id")

    t.eq((trader:order_cancel("rb2601", "SHFE", "123")), -100, "order_cancel goes through req")
    t.eq((trader:logout()), -100, "logout goes through req")
    t.eq((trader:password_update("p", "new")), -100, "password_update goes through req")
    t.eq(ffi.string(trader.trader.password), "p", "password kept when the request fails")

    -- account defaults, overridden by explicit fields
    local o = ctp.totable(trader:request_struct("QryTradingAccount"), "CThostFtdcQryTradingAccountField")
    t.eq(o.BrokerID, "9999", "BrokerID default")
    t.eq(o.InvestorID, "000001", "InvestorID default")
    o = ctp.totable(trader:request_struct("QryTradingAccount", { InvestorID = "000002", CurrencyID = "CNY" }),
        "CThostFtdcQryTradingAccountField")
    t.eq(o.InvestorID, "000002", "explicit field over default")
    t.eq(o.CurrencyID, "CNY", "explicit field")
    o = ctp.totable(trader:request_struct("OrderAction", {}), "CThostFtdcInputOrderActionField")
    t.eq(o.BrokerID, "9999", "request name to struct name")

    t.raises(function () trader:req("NoSuchRequest") end, "unknown request", "unknown request")
    t.raises(function () trader:req("QryInstrument", { BrokerID = "9999" }) end,
        "has no field BrokerID", "field the request struct lacks")
    t.raises(function () trader:req("QryInstrument", { InstrumentID = string.rep("x", 100) }) end,
        "longer than", "oversized request field")
end

-- order refs: allocated in Lua from the login's MaxOrderRef, never going back
do
    local trader = ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p" }
    local ref, err = trader:next_order_ref()
    t.eq(ref, nil, "no order ref before login")
    t.eq(err, "not logged in", "no order ref before login message")
    local o
    o, err = trader:order_insert("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(o, nil, "order_insert before login")
    t.eq(err, "not logged in", "order_insert before login message")

    local function login(front, session, max_ref, error_id)
        trader:on_login { func_name = "OnRspUserLogin",
            field = { FrontID = front, SessionID = session, MaxOrderRef = max_ref },
            rsp_info = error_id and { ErrorID = error_id, ErrorMsg = "" } or nil }
    end

    login(1, 100, "7")
    t.eq(trader:next_order_ref(), "000000000008", "first ref is MaxOrderRef + 1")
    t.eq(trader:next_order_ref(), "000000000009", "refs increase")
    t.eq(trader.session.SessionID, 100, "session from login")

    login(1, 200, "3") -- reconnect, server grants a lower ref
    t.eq(trader:next_order_ref(), "000000000010", "refs never go back across logins")
    t.eq(trader.session.SessionID, 200, "session follows the new login")
    login(1, 300, "            ") -- blank MaxOrderRef
    t.eq(trader:next_order_ref(), "000000000011", "blank MaxOrderRef")
    login(1, 400, "100")
    t.eq(trader:next_order_ref(), "000000000101", "higher MaxOrderRef wins")
    login(9, 999, "5000", 3) -- failed login
    t.eq(trader.session.SessionID, 400, "failed login ignored")
    t.eq(trader:next_order_ref(), "000000000102", "failed login keeps refs")

    -- not started: the request fails, nothing is returned, the ref is spent
    o, err = trader:order_insert("rb2601", 3500, 1, ctp.THOST_FTDC_OF_Open)
    t.eq(o, nil, "order_insert not started")
    t.eq(err, "trader not started", "order_insert not started message")
    t.eq(trader.order_ref, 103, "failed insert spends its ref")
    t.eq((trader:order_insert("rb2601", 3500, 0, ctp.THOST_FTDC_OF_Open)), nil, "zero volume refused")
    t.eq((trader:order_insert("", 3500, 1, ctp.THOST_FTDC_OF_Open)), nil, "empty symbol refused")
    t.eq((trader:order_insert("rb2601", nil, 1, ctp.THOST_FTDC_OF_Open)), nil, "nil price refused")
    t.eq((trader:order_insert("rb2601", 0 / 0, 1, ctp.THOST_FTDC_OF_Open)), nil, "NaN price refused")
    t.eq((trader:order_insert("rb2601", math.huge, 1, ctp.THOST_FTDC_OF_Open)), nil, "inf price refused")
    t.eq((trader:order_insert("rb2601", -1, 1, ctp.THOST_FTDC_OF_Open)), nil, "negative price refused")
    t.eq((trader:order_insert("rb2601", 3500, 1.5, ctp.THOST_FTDC_OF_Open)), nil, "fractional volume refused")
    t.eq((trader:order_insert("rb2601", 3500, math.huge, ctp.THOST_FTDC_OF_Open)), nil, "inf volume refused")
    t.eq((trader:order_insert(string.rep("x", 100), 3500, 1, ctp.THOST_FTDC_OF_Open)), nil, "oversized symbol refused without throwing")
    t.eq((trader:order_insert("rb2601", 3500, 1, nil)), nil, "nil flag refused")
    t.eq((trader:order_insert("rb2601", 3500, 1, "01")), nil, "multi-char flag refused")
    t.eq((trader:order_insert("rb2601", 3500, 1, 300)), nil, "out-of-range byte flag refused")
    t.eq(trader.order_ref, 103, "invalid order_insert args spend no ref")

    -- the fields sent, captured instead of sent
    local sent
    trader.req = function (self, name, fields)
        sent = ctp.totable(self:request_struct(name, fields), "CThostFtdcInputOrderField")
        return 42
    end
    o = trader:order_insert("rb2601", 3500, -2, ctp.THOST_FTDC_OF_Close)
    t.eq(o.OrderRef, "000000000104", "identity: OrderRef")
    t.eq(o.FrontID, 1, "identity: FrontID")
    t.eq(o.SessionID, 400, "identity: SessionID")
    t.eq(o.BrokerID, "9999", "identity: BrokerID")
    t.eq(o.InvestorID, "000001", "identity: InvestorID")
    t.eq(o.RequestID, 42, "identity: RequestID")
    t.eq(sent.OrderRef, "000000000104", "sent OrderRef")
    t.eq(sent.InstrumentID, "rb2601", "sent InstrumentID")
    t.eq(sent.BrokerID, "9999", "sent BrokerID")
    t.eq(sent.Direction, ctp.THOST_FTDC_D_Sell, "negative volume sells")
    t.eq(sent.VolumeTotalOriginal, 2, "volume")
    t.eq(sent.CombOffsetFlag, string.char(ctp.THOST_FTDC_OF_Close), "offset flag")
    t.eq(sent.CombHedgeFlag, string.char(ctp.THOST_FTDC_HF_Speculation), "hedge flag")
    t.eq(sent.OrderPriceType, ctp.THOST_FTDC_OPT_LimitPrice, "limit order")
    t.eq(sent.LimitPrice, 3500, "limit price")
    t.eq(sent.TimeCondition, ctp.THOST_FTDC_TC_GFD, "limit order is GFD")
    t.eq(sent.VolumeCondition, ctp.THOST_FTDC_VC_AV, "any volume")
    t.eq(sent.MinVolume, 1, "min volume")
    t.eq(sent.ContingentCondition, ctp.THOST_FTDC_CC_Immediately, "immediately")
    t.eq(sent.ForceCloseReason, ctp.THOST_FTDC_FCC_NotForceClose, "not force close")

    o = trader:order_insert("rb2601", 0, 1, "0")
    t.eq(o.OrderRef, "000000000105", "next ref")
    t.eq(sent.Direction, ctp.THOST_FTDC_D_Buy, "positive volume buys")
    t.eq(sent.CombOffsetFlag, "0", "offset flag as a string")
    t.eq(sent.OrderPriceType, ctp.THOST_FTDC_OPT_LastPrice, "price 0: last price")
    t.eq(sent.TimeCondition, ctp.THOST_FTDC_TC_IOC, "price 0: IOC")
    t.eq(sent.LimitPrice, 0, "price 0: no limit price")

    -- limit IOC/FAK/FOK, ExchangeID, HedgeFlag, MinVolume and opts validation
    o = trader:order_insert("IM2509", 6000.2, 3, ctp.THOST_FTDC_OF_Open, {
        tif = "IOC", exchange_id = "CFFEX", hedge_flag = ctp.THOST_FTDC_HF_Hedge, min_volume = 2,
    })
    t.eq(o.OrderRef, "000000000106", "limit IOC ref")
    t.eq(sent.OrderPriceType, ctp.THOST_FTDC_OPT_LimitPrice, "limit IOC price type")
    t.eq(sent.LimitPrice, 6000.2, "limit IOC price")
    t.eq(sent.TimeCondition, ctp.THOST_FTDC_TC_IOC, "limit IOC time condition")
    t.eq(sent.VolumeCondition, ctp.THOST_FTDC_VC_MV, "min_volume > 1 switches to VC_MV")
    t.eq(sent.MinVolume, 2, "min_volume set")
    t.eq(sent.ExchangeID, "CFFEX", "explicit ExchangeID set")
    t.eq(sent.CombHedgeFlag, string.char(ctp.THOST_FTDC_HF_Hedge), "explicit hedge_flag set")

    o = trader:order_insert("IM2509", 6000.2, 2, ctp.THOST_FTDC_OF_Open, { tif = "FAK" })
    t.eq(o.OrderRef, "000000000107", "limit FAK ref")
    t.eq(sent.TimeCondition, ctp.THOST_FTDC_TC_IOC, "FAK time condition")
    t.eq(sent.VolumeCondition, ctp.THOST_FTDC_VC_AV, "FAK volume condition")

    o = trader:order_insert("IM2509", 6000.2, 2, ctp.THOST_FTDC_OF_Open, { tif = "FOK" })
    t.eq(o.OrderRef, "000000000108", "limit FOK ref")
    t.eq(sent.TimeCondition, ctp.THOST_FTDC_TC_IOC, "FOK time condition")
    t.eq(sent.VolumeCondition, ctp.THOST_FTDC_VC_CV, "FOK volume condition")

    local ref_before_bad = trader.order_ref
    t.eq((trader:order_insert("IM2509", 6000, 1, "0", { tif = "BAD" })), nil, "bad tif refused")
    t.eq((trader:order_insert("IM2509", 0, 1, "0", { tif = "GFD" })), nil, "last-price + GFD refused")
    t.eq((trader:order_insert("IM2509", 6000, 1, "0", { exchange_id = "" })), nil, "empty exchange_id refused")
    t.eq((trader:order_insert("IM2509", 6000, 1, "0", { exchange_id = string.rep("E", 30) })), nil, "oversized exchange_id refused")
    t.eq((trader:order_insert("IM2509", 6000, 1, "0", { min_volume = 2 })), nil, "min_volume > volume refused")
    t.eq((trader:order_insert("IM2509", 6000, 1, "0", "not-a-table")), nil, "non-table opts refused")
    t.eq(trader.order_ref, ref_before_bad, "invalid opts spend no ref")

    -- ctp.constants matches generated cdefs constants
    local consts = require "ctp.constants"
    for k, v in pairs(consts) do
        t.eq(ctp[k], v, "ctp.constants." .. k .. " matches cdefs")
    end

    -- order_cancel: prefers ExchangeID+OrderSysID (keeping raw spaces), falls
    -- back to the order's own FrontID+SessionID+OrderRef when OrderSysID is absent
    local cancel_sent
    trader.req = function (self, name, fields)
        cancel_sent = ctp.totable(self:request_struct(name, fields), "CThostFtdcInputOrderActionField")
        return 55
    end
    t.eq((trader:order_cancel { symbol = "rb2601", exchange_id = "SHFE", order_sys_id = "    123",
        front_id = 1, session_id = 2, order_ref = "000000000001" }), 55, "cancel by sys id")
    t.eq(cancel_sent.ExchangeID, "SHFE", "cancel ExchangeID")
    t.eq(cancel_sent.OrderSysID, "    123", "cancel preserves raw OrderSysID padding")
    t.eq(cancel_sent.OrderRef, "", "cancel by sys id omits OrderRef")

    t.eq((trader:order_cancel { symbol = "rb2601", exchange_id = "", order_sys_id = "",
        front_id = 7, session_id = 88, order_ref = "000000000009" }), 55, "cancel fallback to front/session/ref")
    t.eq(cancel_sent.FrontID, 7, "cancel uses order's own FrontID")
    t.eq(cancel_sent.SessionID, 88, "cancel uses order's own SessionID")
    t.eq(cancel_sent.OrderRef, "000000000009", "cancel uses order's own OrderRef")
    t.eq(cancel_sent.OrderSysID, "", "cancel fallback omits OrderSysID")

    t.eq((trader:order_cancel { symbol = "rb2601" }), -101, "cancel without identifiers refused")

    -- password_update: cached password only changes after a successful response
    local next_pw_req = 70
    trader.req = function (self, name, fields)
        next_pw_req = next_pw_req + 1
        return next_pw_req
    end
    local rc1 = trader:password_update("p", "bad_new")
    t.eq(rc1, 71, "password_update sent")
    t.eq(ffi.string(trader.trader.password), "p", "password unchanged before response")
    trader:on_password_update { req_id = 71, rsp_info = { ErrorID = 34, ErrorMsg = "weak" } }
    t.eq(ffi.string(trader.trader.password), "p", "password unchanged on failed response")

    local rc2 = trader:password_update("p", "good_new")
    t.eq(rc2, 72, "second password_update sent")
    -- Broker masks NewPassword in response: falls back to pending_passwords[72]
    trader:on_password_update { req_id = 72, field = { NewPassword = "" }, rsp_info = { ErrorID = 0, ErrorMsg = "" } }
    t.eq(ffi.string(trader.trader.password), "good_new", "password committed on success")

    -- recv takes the session from a login message itself: queue one as the
    -- SPI thread would
    local dir = os.getenv("CTPC_LIBDIR")
    local C = ffi.load(dir .. (ffi.os == "OSX" and "/libctpc.dylib" or "/libctpc.so"))
    local tr = ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "000001", pass = "p" }
    local f = ctp.new_struct("CThostFtdcRspUserLoginField", { FrontID = 5, SessionID = 77, MaxOrderRef = "41" })
    C.ctp_trader_send(tr.trader, C.ctp_rsp_new("OnRspUserLogin", "CThostFtdcRspUserLoginField", 1, true,
        f, ffi.sizeof(f), nil, 0))
    local msg = tr:recv(false)
    t.eq(msg and msg.func_name, "OnRspUserLogin", "login message received")
    t.eq(tr.session and tr.session.SessionID, 77, "recv sets the session")
    local sinfo = tr:session_info()
    t.eq(sinfo.FrontID, 5, "session_info FrontID from Lua session")
    t.eq(sinfo.SessionID, 77, "session_info SessionID from Lua session")
    t.eq(tr:next_order_ref(), "000000000042", "recv grants MaxOrderRef")

    -- recv commits password on OnRspUserPasswordUpdate
    tr.pending_passwords[88] = "via_recv"
    local pwf = ctp.new_struct("CThostFtdcUserPasswordUpdateField", { BrokerID = "9999", UserID = "000001" })
    C.ctp_trader_send(tr.trader, C.ctp_rsp_new("OnRspUserPasswordUpdate", "CThostFtdcUserPasswordUpdateField", 88, true,
        pwf, ffi.sizeof(pwf), nil, 0))
    local pwmsg = tr:recv(false)
    t.eq(pwmsg and pwmsg.func_name, "OnRspUserPasswordUpdate", "password update message received")
    t.eq(ffi.string(tr.trader.password), "via_recv", "recv commits password on success")

    -- stop clears session and pending_passwords while keeping order_ref monotonic
    tr.pending_passwords[99] = "stale"
    tr:stop()
    t.eq(tr.session, nil, "stop clears session")
    t.eq(next(tr.pending_passwords), nil, "stop clears pending_passwords")
    t.eq(tr.order_ref, 42, "stop preserves order_ref high-water mark")

    -- C-level init safety: NULL allocation and bounded copy without overflow
    local c_md = C.ctp_md_init(nil, string.rep("f", 200), string.rep("b", 50), string.rep("u", 50))
    t.eq(c_md ~= nil, true, "ctp_md_init(NULL, ...) allocates")
    t.eq(#ffi.string(c_md.front_addr), ffi.sizeof(c_md.front_addr) - 1, "ctp_md_init bounds front_addr")
    t.eq(#ffi.string(c_md.broker), ffi.sizeof(c_md.broker) - 1, "ctp_md_init bounds broker")
    t.eq(#ffi.string(c_md.user), ffi.sizeof(c_md.user) - 1, "ctp_md_init bounds user")
    C.ctp_md_free(c_md)
    C.ctp_md_free(nil)

    local c_tr = C.ctp_trader_init(nil, "tcp://127.0.0.1:1", "9999", "u", "p",
        string.rep("a", 100), string.rep("c", 100))
    t.eq(c_tr ~= nil, true, "ctp_trader_init(NULL, ...) allocates")
    t.eq(#ffi.string(c_tr.app_id), ffi.sizeof(c_tr.app_id) - 1, "ctp_trader_init bounds app_id")
    t.eq(#ffi.string(c_tr.auth_code), ffi.sizeof(c_tr.auth_code) - 1, "ctp_trader_init bounds auth_code")
    C.ctp_trader_free(c_tr)
    C.ctp_trader_free(nil)

    -- oversized CTPC_FLOW_DIR must fail cleanly instead of overflowing stack buffer
    pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite); int unsetenv(const char *name);")
    ffi.C.setenv("CTPC_FLOW_DIR", "/" .. string.rep("d", 300), 1)
    local ok_start, err_start = tr:start()
    ffi.C.unsetenv("CTPC_FLOW_DIR")
    t.eq(ok_start, nil, "oversized CTPC_FLOW_DIR refuses start")
    t.eq(err_start, "ctp_trader_start failed", "oversized CTPC_FLOW_DIR error")

    -- failed SDK load after flow acquire must release the per-instance flow dir
    local tmp_flow = string.format("/tmp/ctpc_lua_flow_%d", os.time())
    os.execute("mkdir -p " .. tmp_flow)
    ffi.C.setenv("CTPC_FLOW_DIR", tmp_flow, 1)
    local bad_tr = C.ctp_trader_init(nil, "tcp://127.0.0.1:1", "9999", "flowfail", "p", "", "")
    ffi.copy(bad_tr.trader_lib, "/nonexistent/libthosttraderapi_se.so")
    local rc_bad = C.ctp_trader_start(bad_tr)
    ffi.C.unsetenv("CTPC_FLOW_DIR")
    t.eq(rc_bad, 0, "failed SDK load returns 0 from ctp_trader_start")
    t.eq(bad_tr._flow == nil, true, "failed SDK load leaves _flow NULL")
    C.ctp_trader_free(bad_tr)
    local ls = io.popen("ls -A " .. tmp_flow .. "/ctp_trader/9999/flowfail 2>/dev/null")
    local leftover = ls and ls:read("*a") or ""
    if ls then ls:close() end
    t.eq(leftover, "", "failed SDK load leaves no per-instance flow subdir")
    os.execute("rm -rf " .. tmp_flow)

    -- ffi.gc finalizers on Collector and Trader run cleanly on collection (including queued messages)
    for _ = 1, 8 do
        local gc_col = ctp.new_collector { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "gc" }
        C.ctp_md_send(gc_col.md, C.ctp_rsp_new("OnRtnDepthMarketData", "", -1, true, nil, 0, nil, 0))
        local gc_tr = ctp.new_trader { front_addr = "tcp://127.0.0.1:1", broker = "9999", user = "gc", pass = "p" }
        C.ctp_trader_send(gc_tr.trader, C.ctp_rsp_new("OnRtnOrder", "", 1, true, nil, 0, nil, 0))
    end
    collectgarbage("collect")
    collectgarbage("collect")
    t.eq(true, true, "ffi.gc collected Collector and Trader cleanly")

    -- ctp.accounts respects CTP_ACCOUNTS_FILE and validates table return value
    local tmp_acc = string.format("/tmp/ctpc_accounts_%d.lua", os.time())
    local f_acc = assert(io.open(tmp_acc, "wb"))
    f_acc:write('return { trader = { demo = { broker = "9999", user = "123456789012345" } } }\n')
    f_acc:close()
    ffi.C.setenv("CTP_ACCOUNTS_FILE", tmp_acc, 1)
    package.loaded["ctp.accounts"] = nil
    local loaded_acc = require "ctp.accounts"
    t.eq(loaded_acc.trader.demo.user, "123456789012345", "CTP_ACCOUNTS_FILE loads custom accounts table")

    local f_bad = assert(io.open(tmp_acc, "wb"))
    f_bad:write('return "not_a_table"\n')
    f_bad:close()
    package.loaded["ctp.accounts"] = nil
    t.raises(function () require "ctp.accounts" end, "must return a table", "non-table accounts file rejected")
    package.loaded["ctp.accounts"] = nil
    ffi.C.unsetenv("CTP_ACCOUNTS_FILE")
    os.remove(tmp_acc)
end

t.done()
