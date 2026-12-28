-- ctp.constants: pure-Lua CTP protocol constants (no libctpc / SDK / FFI).
--
-- Shared by ctp.order_rules, ctp.order_book, backtest engines and offline risk
-- modules so they can inspect CTP directions, offsets, order statuses and TIF
-- flags without loading libctpc or vendor SDK shared libraries.
-- Values match ThostFtdcUserApiDataType.h (verified against cdefs in ctp_test.lua).

local M = {
    -- Direction (TThostFtdcDirectionType)
    THOST_FTDC_D_Buy  = string.byte("0"),
    THOST_FTDC_D_Sell = string.byte("1"),

    -- OffsetFlag (TThostFtdcOffsetFlagType)
    THOST_FTDC_OF_Open            = string.byte("0"),
    THOST_FTDC_OF_Close           = string.byte("1"),
    THOST_FTDC_OF_ForceClose      = string.byte("2"),
    THOST_FTDC_OF_CloseToday      = string.byte("3"),
    THOST_FTDC_OF_CloseYesterday  = string.byte("4"),
    THOST_FTDC_OF_ForceOff        = string.byte("5"),
    THOST_FTDC_OF_LocalForceClose = string.byte("6"),

    -- PosiDirection (TThostFtdcPosiDirectionType)
    THOST_FTDC_PD_Net   = string.byte("1"),
    THOST_FTDC_PD_Long  = string.byte("2"),
    THOST_FTDC_PD_Short = string.byte("3"),

    -- PositionDate (TThostFtdcPositionDateType)
    THOST_FTDC_PSD_Today   = string.byte("1"),
    THOST_FTDC_PSD_History = string.byte("2"),

    -- HedgeFlag (TThostFtdcHedgeFlagType)
    THOST_FTDC_HF_Speculation = string.byte("1"),
    THOST_FTDC_HF_Arbitrage   = string.byte("2"),
    THOST_FTDC_HF_Hedge       = string.byte("3"),

    -- OrderPriceType (TThostFtdcOrderPriceTypeType)
    THOST_FTDC_OPT_AnyPrice   = string.byte("1"),
    THOST_FTDC_OPT_LimitPrice = string.byte("2"),
    THOST_FTDC_OPT_BestPrice  = string.byte("3"),
    THOST_FTDC_OPT_LastPrice  = string.byte("4"),

    -- TimeCondition (TThostFtdcTimeConditionType)
    THOST_FTDC_TC_IOC = string.byte("1"),
    THOST_FTDC_TC_GFS = string.byte("2"),
    THOST_FTDC_TC_GFD = string.byte("3"),
    THOST_FTDC_TC_GTD = string.byte("4"),
    THOST_FTDC_TC_GTC = string.byte("5"),
    THOST_FTDC_TC_GFA = string.byte("6"),

    -- VolumeCondition (TThostFtdcVolumeConditionType)
    THOST_FTDC_VC_AV = string.byte("1"),
    THOST_FTDC_VC_MV = string.byte("2"),
    THOST_FTDC_VC_CV = string.byte("3"),

    -- OrderStatus (TThostFtdcOrderStatusType)
    THOST_FTDC_OST_AllTraded             = string.byte("0"),
    THOST_FTDC_OST_PartTradedQueueing    = string.byte("1"),
    THOST_FTDC_OST_PartTradedNotQueueing = string.byte("2"),
    THOST_FTDC_OST_NoTradeQueueing       = string.byte("3"),
    THOST_FTDC_OST_NoTradeNotQueueing    = string.byte("4"),
    THOST_FTDC_OST_Canceled              = string.byte("5"),
    THOST_FTDC_OST_Unknown               = string.byte("a"),
    THOST_FTDC_OST_NotTouched            = string.byte("b"),
    THOST_FTDC_OST_Touched               = string.byte("c"),

    -- OrderSubmitStatus (TThostFtdcOrderSubmitStatusType)
    THOST_FTDC_OSS_InsertSubmitted = string.byte("0"),
    THOST_FTDC_OSS_CancelSubmitted = string.byte("1"),
    THOST_FTDC_OSS_ModifySubmitted = string.byte("2"),
    THOST_FTDC_OSS_Accepted        = string.byte("3"),
    THOST_FTDC_OSS_InsertRejected  = string.byte("4"),
    THOST_FTDC_OSS_CancelRejected  = string.byte("5"),
    THOST_FTDC_OSS_ModifyRejected  = string.byte("6"),

    -- ProductClass (TThostFtdcProductClassType)
    THOST_FTDC_PC_Futures     = string.byte("1"),
    THOST_FTDC_PC_Options     = string.byte("2"),
    THOST_FTDC_PC_Combination = string.byte("3"),
    THOST_FTDC_PC_Spot        = string.byte("4"),
    THOST_FTDC_PC_EFP         = string.byte("5"),
    THOST_FTDC_PC_SpotOption  = string.byte("6"),
}

return M
