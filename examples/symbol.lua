-- 查询指定期货合约的 Instrument 信息，以 JSON 写到 stdout：
--
--   luajit examples/symbol.lua <profile> <instrument_id>
--
-- profile 是 ~/.ctp.luajit/accounts.lua 里 trader 下的名字；instrument_id 如 rb2601。
-- 日志写 stderr，失败时退出码非 0。
local service = require "service"
local root = require "service.root"
local accounts = require "ctp.accounts"
local cjson = require "cjson"

cjson.encode_invalid_numbers("null")

local USAGE = "usage: luajit symbol.lua <profile> <instrument_id>"

function root.boot(profile, instrument_id, extra)
    if not profile or profile == "" or not instrument_id or instrument_id == "" or extra ~= nil then
        return service.quit(USAGE)
    end
    local server = accounts.trader and accounts.trader[profile]
    if not server then
        return service.quit("no trader profile " .. profile .. " in ~/.ctp.luajit/accounts.lua")
    end
    service.quit(service.call(0, "run", server, instrument_id))
end

-- 成功返回 nil，失败返回原因
function root.run(server, instrument_id)
    service.spawn {
        name = "trader",
        source = [[return require "ctp.templates.trader"]],
        config = { server = server, query_only = true },
    }

    local ok, err = service.call("trader", "start")
    if not ok then
        service.call("trader", "quit")
        return "trader start failed: " .. tostring(err)
    end

    local inst, qerr = service.call("trader", "query_instrument", instrument_id)
    service.call("trader", "quit")

    if not inst then
        return "query_instrument failed" .. (qerr and (": " .. tostring(qerr)) or "")
    end
    if inst.InstrumentID ~= instrument_id then
        return "instrument not found: " .. instrument_id
    end

    io.stdout:write(cjson.encode(inst), "\n")
    io.stdout:flush()
end

return root
