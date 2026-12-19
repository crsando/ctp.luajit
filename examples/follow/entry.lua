-- 实时跟单：监听账户 A 的每一笔成交（OnRtnTrade），在账户 B 上按相同标的、方向、
-- 手数提交 AnyPrice + IOC 市价单立即成交（开平标志按 B 当前净持仓自动拆分）。
--
--   luajit examples/follow/entry.lua <profile_a> <profile_b> [--dry-run] [--close-today-first] [--timeout MS]
--
-- profile_a / profile_b 是 ~/.ctp.luajit/accounts.lua 里 trader 下的名字。
-- 启动时会跳过 A 当日已有历史成交，仅跟单启动后新产生的实时成交。
-- 日志输出到 stderr，按 Ctrl-C 或 SIGTERM 优雅退出。
local service = require "service"
local root = require "service.root"
local accounts = require "ctp.accounts"
local order_rules = require "ctp.order_rules"

local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local follow_rules = dofile(here .. "follow_rules.lua")

local USAGE = "usage: luajit examples/follow/entry.lua <profile_a> <profile_b> [--dry-run] [--close-today-first] [--timeout MS]"

local state = {
    opts = nil,
    shutting_down = false,
    started_source = false,
    started_follower = false,
    draining = false,
    queue = {},
    head = 1,
    tail = 0,
}

local function format_legs(plan)
    local parts = {}
    for _, leg in ipairs(plan.legs or {}) do
        local name = order_rules.OFFSET_NAME[leg.offset] or tostring(leg.offset)
        local text = string.format("%s %d", name, leg.volume)
        if leg.state then
            text = text .. "=" .. leg.state
            if leg.fills and #leg.fills > 0 then
                local prices = {}
                for _, f in ipairs(leg.fills) do
                    prices[#prices + 1] = string.format("%d@%.10g",
                        tonumber(f.volume) or 0, tonumber(f.price) or 0)
                end
                text = text .. "(" .. table.concat(prices, ",") .. ")"
            end
            if leg.order_sys_id and leg.order_sys_id ~= "" then
                text = text .. " sys=" .. leg.order_sys_id
            end
            if leg.reason and leg.reason ~= "" and leg.state ~= "filled" then
                text = text .. " [" .. leg.reason .. "]"
            end
        end
        parts[#parts + 1] = text
    end
    return table.concat(parts, " + ")
end

local function shutdown_children()
    if state.started_source then
        state.started_source = false
        pcall(service.call, "source", "quit")
    end
    if state.started_follower then
        state.started_follower = false
        pcall(service.call, "follower", "quit")
    end
end

function root.boot(...)
    local opts, err = follow_rules.parse_args({ ... })
    if not opts then
        service.log.error("follow | %s", err)
        io.stderr:write(USAGE, "\n")
        return service.quit(err)
    end

    local traders = accounts.trader or {}
    local server_a = traders[opts.profile_a]
    local server_b = traders[opts.profile_b]
    if not server_a then
        return service.quit("no trader profile " .. opts.profile_a .. " in ~/.ctp.luajit/accounts.lua")
    end
    if not server_b then
        return service.quit("no trader profile " .. opts.profile_b .. " in ~/.ctp.luajit/accounts.lua")
    end
    if follow_rules.same_account(server_a, server_b) then
        return service.quit("refusing to follow the same account (" .. opts.profile_a .. " and " .. opts.profile_b .. ")")
    end

    state.opts = opts
    service.log.info("follow | starting: A=%s -> B=%s%s",
        opts.profile_a, opts.profile_b, opts.dry_run and " (dry-run)" or "")

    service.spawn {
        name = "follower",
        source = "@" .. here .. "follower.lua",
        config = {
            server = server_b,
            query_only = opts.dry_run,
        },
    }
    state.started_follower = true

    service.spawn {
        name = "source",
        source = "@" .. here .. "source.lua",
        config = {
            server = server_a,
            target = service.get_id(),
            query_only = true,
        },
    }
    state.started_source = true

    -- Start B first so it is ready before A begins forwarding live trades.
    local ok_b, err_b = service.call("follower", "start")
    if not ok_b then
        shutdown_children()
        return service.quit("follower (" .. opts.profile_b .. ") start failed: " .. tostring(err_b))
    end

    local ok_a, err_a = service.call("source", "start")
    if not ok_a then
        shutdown_children()
        return service.quit("source (" .. opts.profile_a .. ") start failed: " .. tostring(err_a))
    end

    local skipped, arm_err = service.call("source", "arm")
    if not skipped then
        shutdown_children()
        return service.quit("source (" .. opts.profile_a .. ") arm failed: " .. tostring(arm_err))
    end

    local st_a = service.call("source", "status")
    local st_b = service.call("follower", "status")
    service.log.info("follow | ready: A=%s(user=%s day=%s skipped=%d) -> B=%s(user=%s day=%s) mode=%s",
        opts.profile_a, tostring(st_a and st_a.user_id), tostring(st_a and st_a.trading_day), skipped,
        opts.profile_b, tostring(st_b and st_b.user_id), tostring(st_b and st_b.trading_day),
        opts.dry_run and "dry-run" or "AnyPrice+IOC")
end

-- Enqueue live trades from source and drain them serially on follower so each
-- query_position() sees the result of all earlier followed orders.
function root.on_trade(trade)
    if state.shutting_down then
        service.log.warn("follow | shutting down, ignored trade %s (%s %s %d)",
            tostring(trade.key), tostring(trade.side), tostring(trade.symbol), tonumber(trade.volume) or 0)
        return
    end
    state.tail = state.tail + 1
    state.queue[state.tail] = trade
    if not state.draining then
        state.draining = true
        service.send(service.get_id(), "drain")
    end
end

local function drain_loop()
    local opts = state.opts
    local follow_opts = {
        dry_run = opts.dry_run,
        close_today_first = opts.close_today_first,
        timeout = opts.timeout,
    }
    while state.head <= state.tail and not state.shutting_down do
        local trade = state.queue[state.head]
        state.queue[state.head] = nil
        state.head = state.head + 1

        local ok_call, res = pcall(service.call, "follower", "follow_trade", trade, follow_opts)
        if not ok_call then
            service.log.error("follow | B call error for A trade %s (%s %s %d): %s",
                trade.key, trade.side, trade.symbol, trade.volume, tostring(res))
        elseif res and res.ok then
            service.log.info("follow | %s A(%s) -> B(%s): %s %s %d [%s]",
                res.dry_run and "DRY-RUN" or "FILLED",
                opts.profile_a, opts.profile_b,
                trade.side, trade.symbol, trade.volume, format_legs(res))
        else
            service.log.error("follow | FAILED A(%s) -> B(%s): %s %s %d [%s] err=%s",
                opts.profile_a, opts.profile_b,
                trade.side, trade.symbol, trade.volume,
                res and format_legs(res) or "",
                tostring(res and res.error or "unknown error"))
        end
    end
end

function root.drain()
    local ok, err = pcall(drain_loop)
    if not ok then
        service.log.error("follow | drain loop error: %s", tostring(err))
    end
    if state.head > state.tail then
        state.queue = {}
        state.head = 1
        state.tail = 0
        state.draining = false
    elseif not state.shutting_down then
        service.send(service.get_id(), "drain")
    else
        state.draining = false
    end
end

function root.on_shutdown()
    state.shutting_down = true
    local pending = math.max(0, state.tail - state.head + 1)
    if pending > 0 then
        service.log.warn("follow | shutting down with %d queued trade(s) unexecuted", pending)
    else
        service.log.info("follow | shutting down")
    end
    shutdown_children()
end

return root
