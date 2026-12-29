local service = require "service"
local root = require "service.root"

local scheduler = require "service.scheduler"
local config = service.config or {}

local ctp = require "ctp"
local accounts = require "ctp.accounts"

local S = root
local current_profile = nil

do
    local myid = service.get_id()
    scheduler:daily("08:45:00", function() service.send(myid, "start_all") end)
    scheduler:daily("15:45:00", function() service.send(myid, "stop_all") end)
    scheduler:daily("20:45:00", function() service.send(myid, "start_all") end)
    scheduler:daily("04:00:00", function() service.send(myid, "stop_all") end)
end


-- profile 依次取命令行参数、service.config.profile，默认 gtja-3
function S.boot(profile)
    profile = profile or config.profile or "gtja-3"
    if not (accounts["collector"][profile] and accounts["trader"][profile]) then
        return service.quit("no collector/trader account for profile: " .. profile)
    end
    current_profile = profile
    service.log.info("watcher | profile %s", profile)

    -- 每个 tick 一条消息。mailbox 满了会自动翻倍扩容，并打一条 "mailbox may overload"
    -- 警告：默认初始容量 1024，按每秒几百笔算，db_writer 卡住两三秒就能在日志里看到
    service.spawn { name = "db_writer", source = "@db_writer.lua", config = {} }

    -- 每个 tick 原样转发给 db_writer，见 collector.lua
    service.spawn {
        name = "collector",
        source = "@collector.lua",
        config = {
            server = accounts["collector"][profile],
            writer = "db_writer",
        },
        mailbox_size = 8096,
    }

    service.spawn { name = "trader", source = [[ return require "ctp.templates.trader" ]],
        config = {
            server = accounts["trader"][profile],
            query_only = true,
            -- 全市场 QryInstrument 含数万条期权/组合回报，默认 10s 容易超时
            query_timeout_ms = config.query_timeout_ms or 60000,
        } }

    service.call(service.get_id(), "start_all")
end

function S.start_all()
    local col_ok, col_err = service.call("collector", "start")
    local trading_day = nil
    if col_ok then
        trading_day = service.call("collector", "trading_day")
        service.call("db_writer", "set_trading_day", trading_day)
    else
        service.log.error("watcher | collector start failed: %s", tostring(col_err))
    end
    local tr_ok, tr_err = service.call("trader", "start")
    if not tr_ok then
        -- 周末、节假日定时启动时前置不开放
        service.log.error("watcher | trader start failed: %s", tostring(tr_err))
        return
    end

    local instruments, err = service.call("trader", "query_instrument")
    if not instruments then
        service.log.error("watcher | query_instrument failed: %s", tostring(err))
        return
    end

    local st = service.call("trader", "status")
    local trader_day = st and st.trading_day
    if (not trading_day or trading_day == "") and trader_day and trader_day ~= "" then
        trading_day = trader_day
        service.call("db_writer", "set_trading_day", trading_day)
    end
    -- 合约元信息来自 trader，优先用 trader 登录返回的交易日，避免沿用 collector 失败前的旧值
    local inst_day = (trader_day and trader_day ~= "") and trader_day or trading_day

    local exchanges = {}
    for _, entry in ipairs(instruments) do
        exchanges[entry.InstrumentID] = entry.ExchangeID
    end
    service.call("db_writer", "set_exchanges", exchanges)
    service.call("db_writer", "write_instruments", instruments, current_profile, inst_day)

    do
        local subs = {}
        local count = 0
        for _, entry in ipairs(instruments) do
            count = count + 1
            table.insert(subs, entry.InstrumentID)

            -- subscribe for every 10 instruments
            if count == 10 then
                service.call("collector", "subscribe", subs)
                subs = {}
                count = 0
            end
        end
        if #subs > 0 then
            service.call("collector", "subscribe", subs)
        end
    end -- end subscribe
end

function S.stop_all()
    service.call("trader", "stop")
    service.call("collector", "stop")
    service.call("db_writer", "flush") -- 本节的日表
end

function S.quit()
    service.log.debug("root is quiting")
    -- 先停 collector，不再有新 tick；db_writer 收到 quit 时写完日表、最后 flush 一次
    service.call("collector", "stop")
    service.send("db_writer", "quit")
    service.send("collector", "quit")
    service.send("trader", "quit")
    service.quit()
end

return S
