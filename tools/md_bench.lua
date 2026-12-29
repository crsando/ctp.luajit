#!/usr/bin/env luajit
-- Dual-front CTP market data latency & completeness benchmark.
--
-- Spawns two isolated collector processes on the same host (sharing one
-- kernel CLOCK_MONOTONIC clock while avoiding any intra-process SDK lock
-- contention), buffers ticks in memory during the capture window, and
-- computes pairwise arrival deltas Δt = t(profile_b) - t(profile_a) for
-- identical exchange snapshots.
--
-- Usage:
--   luajit tools/md_bench.lua <profile_a> <profile_b> [options] <symbol> [symbol ...]
--   luajit tools/md_bench.lua --analyze <csv_a> <csv_b> [label_a] [label_b]
--
-- Examples:
--   luajit tools/md_bench.lua gtja-3 hy -d 120 au2702 ag2702 cu2702 ni2703 sc2702
--   luajit tools/md_bench.lua gtja-3 hy -d 180 -s rb2705,m2705,MA703,IF2703,lc2705
--   luajit tools/md_bench.lua gtja-3 hy -d 120 --csv-dir /tmp/bench au2702 sc2702

local ffi = require "ffi"

pcall(ffi.cdef, [[
typedef struct { long tv_sec; long tv_nsec; } md_bench_timespec_t;
int clock_gettime(int clk_id, md_bench_timespec_t *tp);
int getpid(void);
]])

local CLOCK_MONOTONIC = (ffi.os == "OSX") and 6 or 1
local ts_buf = ffi.new("md_bench_timespec_t")

local function mono_sec_nsec()
    ffi.C.clock_gettime(CLOCK_MONOTONIC, ts_buf)
    return tonumber(ts_buf.tv_sec), tonumber(ts_buf.tv_nsec)
end

local function mono_ms()
    local s, ns = mono_sec_nsec()
    return s * 1000.0 + ns / 1e6
end

-- ---------------------------------------------------------------------------
-- Worker mode (runs inside service.root as an isolated collector process)
-- ---------------------------------------------------------------------------
local ok_svc, svc_mod = pcall(require, "service")
local in_service_vm = ok_svc and type(svc_mod) == "table" and svc_mod.self ~= nil

if in_service_vm or (arg and arg[1] == "--worker") then
    local service = require "service"
    local root = require "service.root"
    local accounts = require "ctp.accounts"

    local COL_SOURCE = [[
        local ffi = require "ffi"
        local S = require "ctp.templates.collector"

        pcall(ffi.cdef, "typedef struct { long tv_sec; long tv_nsec; } md_bench_timespec_t; int clock_gettime(int, md_bench_timespec_t *);")
        local CLOCK_MONOTONIC = (ffi.os == "OSX") and 6 or 1
        local ts_buf = ffi.new("md_bench_timespec_t")

        local records = {}
        local n = 0

        function S.on_tick(t)
            ffi.C.clock_gettime(CLOCK_MONOTONIC, ts_buf)
            n = n + 1
            records[n] = string.format("%d,%09d,%s,%s,%s,%.0f,%.2f,%.0f,%.6g,%.6g,%s,%.6g,%s",
                tonumber(ts_buf.tv_sec),
                tonumber(ts_buf.tv_nsec),
                t.InstrumentID or "",
                t.UpdateTime or "",
                tostring(t.UpdateMillisec or 0),
                tonumber(t.Volume) or -1,
                tonumber(t.Turnover) or -1,
                tonumber(t.OpenInterest) or -1,
                tonumber(t.LastPrice) or -1,
                tonumber(t.BidPrice1) or -1,
                tostring(t.BidVolume1 or -1),
                tonumber(t.AskPrice1) or -1,
                tostring(t.AskVolume1 or -1))
        end

        function S.dump(path)
            local f = assert(io.open(path, "w"))
            f:write("sec,nsec,symbol,update_time,ms,volume,turnover,oi,last,bid1,bidv1,ask1,askv1\n")
            for i = 1, n do
                f:write(records[i], "\n")
            end
            f:close()
            return n, S.status()
        end

        return S
    ]]

    local worker_profile, worker_out, worker_meta, worker_login_ms = nil, nil, nil, 0
    local finishing = false

    local function write_meta(fields)
        if not worker_meta then return end
        local f = io.open(worker_meta, "w")
        if not f then return end
        for k, v in pairs(fields) do
            f:write(tostring(k), "=", tostring(v), "\n")
        end
        f:close()
    end

    function root.finish()
        if finishing then return end
        finishing = true
        service.call("col", "stop")
        local count, st = service.call("col", "dump", worker_out)
        write_meta {
            ok = "true",
            profile = worker_profile,
            ticks = count or 0,
            dropped = st and st.ticks_dropped or 0,
            reconnects = st and st.reconnects or 0,
            login_ms = string.format("%.2f", worker_login_ms),
        }
        service.send("col", "quit")
        service.quit()
    end

    function root.boot(_, profile, duration_s, out_path, meta_path, symbols_csv)
        worker_profile = profile
        worker_out = out_path
        worker_meta = meta_path

        local duration = tonumber(duration_s) or 120
        local cfg = accounts.collector and accounts.collector[profile]
        if not cfg then
            write_meta { ok = "false", profile = profile, error = "missing collector profile" }
            service.log.error("md_bench | missing collector profile: %s", tostring(profile))
            return service.quit()
        end

        local symbols = {}
        for sym in tostring(symbols_csv or ""):gmatch("[^,]+") do
            sym = sym:match("^%s*(.-)%s*$")
            if sym ~= "" then symbols[#symbols + 1] = sym end
        end

        service.spawn {
            name = "col",
            source = COL_SOURCE,
            config = { server = cfg },
            mailbox_size = 8096,
        }

        local t0 = mono_ms()
        local ok, err = service.call("col", "start", { timeout = 10000 })
        worker_login_ms = mono_ms() - t0
        if not ok then
            write_meta {
                ok = "false",
                profile = profile,
                error = tostring(err),
                login_ms = string.format("%.2f", worker_login_ms),
            }
            service.log.error("md_bench | %s start failed: %s (%.2f ms)", profile, tostring(err), worker_login_ms)
            service.send("col", "quit")
            return service.quit()
        end

        -- Subscribe in batches of 50 to avoid oversize requests on large lists.
        for i = 1, #symbols, 50 do
            local batch = {}
            for j = i, math.min(i + 49, #symbols) do
                batch[#batch + 1] = symbols[j]
            end
            service.call("col", "subscribe", batch)
        end

        local myid = service.get_id()
        for _, sig in ipairs { "sigint", "sigterm" } do
            service.uv.new_signal():start(sig, function ()
                service.send(myid, "finish")
            end)
        end
        service.set_timeout(math.floor(duration * 1000), function ()
            service.send(myid, "finish")
        end)
    end

    return root
end

-- ---------------------------------------------------------------------------
-- Coordinator & Analysis mode
-- ---------------------------------------------------------------------------
local uv = require "luv"

local PRODUCT_EXCHANGE = {}
do
    local groups = {
        SHFE  = { "cu","al","zn","pb","ni","sn","au","ag","rb","wr","hc","ss","bu","fu","ru","sp","br","ao" },
        INE   = { "sc","lu","nr","bc","ec" },
        DCE   = { "a","b","m","y","p","c","cs","jd","lh","l","v","pp","eb","eg","pg","j","jm","i","fb","bb","rr","lg","bz" },
        CZCE  = { "SR","CF","CY","TA","MA","FG","SA","UR","RM","OI","RS","WH","PM","RI","LR","JR","SF","SM","AP","CJ","PK","PF","PX","SH","PR","ZC","PL" },
        CFFEX = { "IF","IH","IC","IM","TS","TF","T","TL" },
        GFEX  = { "si","lc","ps","pt","pd" },
    }
    for exch, list in pairs(groups) do
        for _, prod in ipairs(list) do
            PRODUCT_EXCHANGE[prod] = exch
        end
    end
end

local function infer_exchange(symbol, custom_map)
    if custom_map and custom_map[symbol] then
        return custom_map[symbol]
    end
    local prod = symbol:match("^(%a+)")
    if prod and PRODUCT_EXCHANGE[prod] then
        return PRODUCT_EXCHANGE[prod]
    end
    return "OTHER"
end

local function usage(code)
    io.stderr:write([[
Usage:
  luajit tools/md_bench.lua <profile_a> <profile_b> [options] <symbol> [symbol ...]
  luajit tools/md_bench.lua --analyze <csv_a> <csv_b> [label_a] [label_b] [options]

Options:
  -d, --duration SEC       Capture duration in seconds (default: 120)
  -s, --symbols LIST       Comma-separated symbols (in addition to positional args)
  -f, --file PATH          Read symbols from file (one per line, # comments ignored)
      --tcp-probes N       TCP connect RTT probes per front (default: 20, 0 to skip)
      --trim SEC           Seconds trimmed from each edge for matching (default: 2)
      --csv-dir DIR        Keep raw CSV files in DIR instead of deleting temp files
      --exchange-map PATH  Optional symbol,exchange CSV/TSV file for exchange grouping
  -h, --help               Show this help

Examples:
  luajit tools/md_bench.lua gtja-3 hy -d 120 au2702 ag2702 cu2702 ni2703 sc2702
  luajit tools/md_bench.lua gtja-3 hy -d 180 -s rb2705,m2705,MA703,IF2703,lc2705
]])
    os.exit(code or 0)
end

local function parse_args(argv)
    local opts = {
        duration = 120,
        tcp_probes = 20,
        trim = 2,
        symbols = {},
        analyze = false,
    }
    local pos = {}
    local i = 1
    while i <= #argv do
        local a = argv[i]
        if a == "-h" or a == "--help" then
            usage(0)
        elseif a == "--analyze" then
            opts.analyze = true
        elseif a == "-d" or a == "--duration" then
            i = i + 1
            opts.duration = tonumber(argv[i]) or usage(2)
        elseif a == "-s" or a == "--symbols" then
            i = i + 1
            local s = argv[i] or usage(2)
            for sym in s:gmatch("[^,]+") do
                sym = sym:match("^%s*(.-)%s*$")
                if sym ~= "" then opts.symbols[#opts.symbols + 1] = sym end
            end
        elseif a == "-f" or a == "--file" then
            i = i + 1
            local path = argv[i] or usage(2)
            local f = assert(io.open(path, "r"))
            for line in f:lines() do
                line = line:gsub("#.*$", ""):match("^%s*(.-)%s*$")
                if line ~= "" then
                    for sym in line:gmatch("[^,%s]+") do
                        opts.symbols[#opts.symbols + 1] = sym
                    end
                end
            end
            f:close()
        elseif a == "--tcp-probes" then
            i = i + 1
            opts.tcp_probes = tonumber(argv[i]) or usage(2)
        elseif a == "--trim" then
            i = i + 1
            opts.trim = tonumber(argv[i]) or usage(2)
        elseif a == "--csv-dir" then
            i = i + 1
            opts.csv_dir = argv[i] or usage(2)
        elseif a == "--exchange-map" then
            i = i + 1
            opts.exchange_map_path = argv[i] or usage(2)
        elseif a:sub(1, 1) == "-" then
            io.stderr:write("unknown option: ", a, "\n")
            usage(2)
        else
            pos[#pos + 1] = a
        end
        i = i + 1
    end

    if opts.analyze then
        if #pos < 2 then usage(2) end
        opts.csv_a = pos[1]
        opts.csv_b = pos[2]
        opts.label_a = pos[3] or "A"
        opts.label_b = pos[4] or "B"
    else
        if #pos < 2 then usage(2) end
        opts.profile_a = pos[1]
        opts.profile_b = pos[2]
        for j = 3, #pos do
            for sym in pos[j]:gmatch("[^,]+") do
                sym = sym:match("^%s*(.-)%s*$")
                if sym ~= "" then opts.symbols[#opts.symbols + 1] = sym end
            end
        end
        -- deduplicate symbols while preserving order
        local seen, uniq = {}, {}
        for _, s in ipairs(opts.symbols) do
            if not seen[s] then
                seen[s] = true
                uniq[#uniq + 1] = s
            end
        end
        opts.symbols = uniq
        if #opts.symbols == 0 then
            io.stderr:write("error: at least one symbol is required\n\n")
            usage(2)
        end
    end
    return opts
end

local function load_exchange_map(path)
    if not path then return nil end
    local f = assert(io.open(path, "r"))
    local map = {}
    for line in f:lines() do
        line = line:gsub("#.*$", ""):match("^%s*(.-)%s*$")
        if line ~= "" then
            local sym, ex = line:match("^([^,%s]+)[,%s]+([^,%s]+)")
            if sym and ex and sym ~= "symbol" then
                map[sym] = ex
            end
        end
    end
    f:close()
    return map
end

-- Parse "tcp://host:port"
local function parse_front_addr(addr)
    if type(addr) ~= "string" then return nil end
    local host, port = addr:match("^%a[%w]*://([^:/]+):(%d+)")
    if not host then return nil end
    return host, tonumber(port)
end

-- Pure LuaJIT + luv TCP connect RTT probe (sequential per target with 50ms spacing)
local function measure_tcp_rtt(targets, probes)
    if probes <= 0 then return {} end
    local results = {}
    for _, t in ipairs(targets) do
        local host, port = parse_front_addr(t.addr)
        local rtts, fails = {}, 0
        if host and port then
            local ip = host
            if not host:match("^%d+%.%d+%.%d+%.%d+$") then
                local addrs = uv.getaddrinfo(host, tostring(port), { family = "inet", socktype = "stream" })
                if addrs and addrs[1] and addrs[1].addr then ip = addrs[1].addr end
            end

            local idx = 0
            local function next_probe()
                idx = idx + 1
                if idx > probes then return end
                local sock = uv.new_tcp()
                local timer = uv.new_timer()
                local done = false
                local t0 = mono_ms()

                local function finish(ok)
                    if done then return end
                    done = true
                    local dt = mono_ms() - t0
                    if not timer:is_closing() then timer:stop(); timer:close() end
                    if not sock:is_closing() then sock:close() end
                    if ok then
                        rtts[#rtts + 1] = dt
                    else
                        fails = fails + 1
                    end
                    if idx < probes then
                        local gap = uv.new_timer()
                        gap:start(50, 0, function ()
                            gap:stop(); gap:close()
                            next_probe()
                        end)
                    end
                end

                timer:start(3000, 0, function () finish(false) end)
                local ok = pcall(function ()
                    sock:connect(ip, port, function (err)
                        finish(err == nil)
                    end)
                end)
                if not ok then finish(false) end
            end

            next_probe()
            uv.run()
        end
        table.sort(rtts)
        results[t.name] = { addr = t.addr, rtts = rtts, fails = fails }
    end
    return results
end

local function percentile(sorted, p)
    local n = #sorted
    if n == 0 then return 0 / 0 end
    local idx = math.floor((n - 1) * p + 0.5) + 1
    if idx < 1 then idx = 1 elseif idx > n then idx = n end
    return sorted[idx]
end

local function mean(arr)
    if #arr == 0 then return 0 / 0 end
    local s = 0
    for i = 1, #arr do s = s + arr[i] end
    return s / #arr
end

local function diff_ms(a, b)
    -- b - a in milliseconds, exact without 53-bit overflow
    return ((b.sec - a.sec) * 1e9 + (b.nsec - a.nsec)) / 1e6
end

local function cmp_ts(a, b)
    if a.sec ~= b.sec then return a.sec < b.sec end
    return a.nsec < b.nsec
end

local function add_sec(t, sec)
    return { sec = t.sec + sec, nsec = t.nsec }
end

local function load_csv(path)
    local f = assert(io.open(path, "r"))
    local header = f:read("*l")
    if not header then f:close(); return {} end
    local rows = {}
    for line in f:lines() do
        if line ~= "" then
            local sec, nsec, sym, rest = line:match("^(%d+),(%d+),([^,]+),(.*)$")
            if sec then
                rows[#rows + 1] = {
                    sec = tonumber(sec),
                    nsec = tonumber(nsec),
                    symbol = sym,
                    key = sym .. "," .. rest,
                }
            end
        end
    end
    f:close()
    return rows
end

local function load_meta(path)
    local m = {}
    local f = io.open(path, "r")
    if not f then return m end
    for line in f:lines() do
        local k, v = line:match("^([^=]+)=(.*)$")
        if k then m[k] = v end
    end
    f:close()
    return m
end

local function print_summary_block(label, dts, name_a, name_b)
    local n = #dts
    if n == 0 then
        print(string.format("%-8s  n=   0", label))
        return
    end
    local sorted = {}
    local a_win, b_win, tie = 0, 0, 0
    local b_lag20, b_lag50, a_lag20, a_lag50 = 0, 0, 0, 0
    for i = 1, n do
        local x = dts[i]
        sorted[i] = x
        if x > 0.5 then a_win = a_win + 1
        elseif x < -0.5 then b_win = b_win + 1
        else tie = tie + 1 end
        if x > 20 then b_lag20 = b_lag20 + 1 end
        if x > 50 then b_lag50 = b_lag50 + 1 end
        if x < -20 then a_lag20 = a_lag20 + 1 end
        if x < -50 then a_lag50 = a_lag50 + 1 end
    end
    table.sort(sorted)
    print(string.format("%-8s  n=%4d | %s faster=%4d(%5.1f%%)  %s faster=%4d(%5.1f%%)  tie(±0.5ms)=%3d(%4.1f%%)",
        label, n, name_a, a_win, a_win / n * 100, name_b, b_win, b_win / n * 100, tie, tie / n * 100))
    print(string.format("          Δt(%s-%s) ms: min=%+7.2f  p05=%+6.2f  p25=%+6.2f  p50=%+6.2f  mean=%+6.2f  p75=%+6.2f  p95=%+6.2f  p99=%+6.2f  max=%+7.2f",
        name_b, name_a,
        sorted[1], percentile(sorted, 0.05), percentile(sorted, 0.25),
        percentile(sorted, 0.50), mean(sorted), percentile(sorted, 0.75),
        percentile(sorted, 0.95), percentile(sorted, 0.99), sorted[n]))
    print(string.format("          spikes: %s lag>20ms=%d (>50ms=%d) | %s lag>20ms=%d (>50ms=%d)",
        name_b, b_lag20, b_lag50, name_a, a_lag20, a_lag50))
end

local function analyze(csv_a, csv_b, name_a, name_b, trim_sec, custom_exch)
    local a = load_csv(csv_a)
    local b = load_csv(csv_b)

    print(string.format("Raw ticks: %s=%d  %s=%d", name_a, #a, name_b, #b))
    if #a == 0 or #b == 0 then
        print("Not enough ticks to compare (outside trading hours or subscription empty).")
        return
    end

    local function min_max_ts(rows)
        local lo, hi = rows[1], rows[1]
        for i = 2, #rows do
            if cmp_ts(rows[i], lo) then lo = rows[i] end
            if cmp_ts(hi, rows[i]) then hi = rows[i] end
        end
        return lo, hi
    end

    local a_lo, a_hi = min_max_ts(a)
    local b_lo, b_hi = min_max_ts(b)
    local t_start = cmp_ts(a_lo, b_lo) and b_lo or a_lo
    local t_end   = cmp_ts(a_hi, b_hi) and a_hi or b_hi
    local eff_trim = trim_sec
    if diff_ms(t_start, t_end) <= trim_sec * 2000 then
        eff_trim = 0
    end
    local win_start = add_sec(t_start, eff_trim)
    local win_end   = add_sec(t_end, -eff_trim)

    local function in_win(r)
        return (not cmp_ts(r, win_start)) and (not cmp_ts(win_end, r))
    end

    local aw, bw = {}, {}
    local amap, bmap, afull, bfull = {}, {}, {}, {}
    for i = 1, #a do
        local r = a[i]
        if not afull[r.key] then afull[r.key] = r end
        if in_win(r) then
            aw[#aw + 1] = r
            if not amap[r.key] then amap[r.key] = r end
        end
    end
    for i = 1, #b do
        local r = b[i]
        if not bfull[r.key] then bfull[r.key] = r end
        if in_win(r) then
            bw[#bw + 1] = r
            if not bmap[r.key] then bmap[r.key] = r end
        end
    end

    local seen_keys = {}
    local all_dts = {}
    local by_exch, by_sym = {}, {}
    local only_a, only_b = 0, 0

    local function consider(k)
        if seen_keys[k] then return end
        seen_keys[k] = true
        local ra, rb = afull[k], bfull[k]
        if ra and rb then
            local dt = diff_ms(ra, rb) -- >0 means A arrived earlier (A faster)
            local sym = ra.symbol
            local ex = infer_exchange(sym, custom_exch)
            all_dts[#all_dts + 1] = dt
            by_exch[ex] = by_exch[ex] or {}
            by_exch[ex][#by_exch[ex] + 1] = dt
            by_sym[sym] = by_sym[sym] or {}
            by_sym[sym][#by_sym[sym] + 1] = dt
        elseif amap[k] and not rb then
            only_a = only_a + 1
        elseif bmap[k] and not ra then
            only_b = only_b + 1
        end
    end

    for k in pairs(amap) do consider(k) end
    for k in pairs(bmap) do consider(k) end

    local overlap_s = diff_ms(win_start, win_end) / 1000.0
    print(string.format("Overlap window (%.1fs, trim=%ds): %s=%d  %s=%d | matched=%d  only_%s=%d  only_%s=%d",
        overlap_s, eff_trim, name_a, #aw, name_b, #bw, #all_dts, name_a, only_a, name_b, only_b))
    print("")

    print_summary_block("OVERALL", all_dts, name_a, name_b)

    local ex_names = {}
    for ex in pairs(by_exch) do ex_names[#ex_names + 1] = ex end
    table.sort(ex_names)
    if #ex_names > 0 then
        print("")
        for _, ex in ipairs(ex_names) do
            print_summary_block(ex, by_exch[ex], name_a, name_b)
        end
    end

    local syms = {}
    for sym in pairs(by_sym) do syms[#syms + 1] = sym end
    table.sort(syms, function (x, y)
        local ex, ey = infer_exchange(x, custom_exch), infer_exchange(y, custom_exch)
        if ex ~= ey then return ex < ey end
        return x < y
    end)

    if #syms > 0 then
        print(string.format("\nPer-symbol Δt(%s - %s, >0 means %s faster):", name_b, name_a, name_a))
        for _, sym in ipairs(syms) do
            local dts = by_sym[sym]
            local sorted = {}
            local awin, bwin = 0, 0
            for i = 1, #dts do
                sorted[i] = dts[i]
                if dts[i] > 0.5 then awin = awin + 1
                elseif dts[i] < -0.5 then bwin = bwin + 1 end
            end
            table.sort(sorted)
            print(string.format("  %-5s %-8s  n=%4d  %s=%5.1f%%  %s=%5.1f%%  p50=%+6.2fms  mean=%+6.2fms  p95=%+6.2fms",
                infer_exchange(sym, custom_exch), sym, #dts,
                name_a, awin / #dts * 100,
                name_b, bwin / #dts * 100,
                percentile(sorted, 0.50), mean(dts), percentile(sorted, 0.95)))
        end
    end
end

local function find_luajit_bin()
    local min_i = 0
    for k in pairs(arg) do
        if type(k) == "number" and k < min_i then min_i = k end
    end
    return arg[min_i] or "luajit"
end

local function sanitize(name)
    return (name:gsub("[^%w_.-]", "_"))
end

local function main()
    local opts = parse_args(arg)
    local custom_exch = load_exchange_map(opts.exchange_map_path)

    if opts.analyze then
        analyze(opts.csv_a, opts.csv_b, opts.label_a, opts.label_b, opts.trim, custom_exch)
        return
    end

    local accounts = require "ctp.accounts"
    local cfg_a = accounts.collector and accounts.collector[opts.profile_a]
    local cfg_b = accounts.collector and accounts.collector[opts.profile_b]
    if not cfg_a then
        io.stderr:write("error: collector profile not found in accounts.lua: ", opts.profile_a, "\n")
        os.exit(1)
    end
    if not cfg_b then
        io.stderr:write("error: collector profile not found in accounts.lua: ", opts.profile_b, "\n")
        os.exit(1)
    end

    local tmpdir = opts.csv_dir or os.getenv("TMPDIR") or "/tmp"
    tmpdir = tmpdir:gsub("/+$", "")
    local pid = tonumber(ffi.C.getpid())
    local tag = opts.csv_dir and "" or ("_" .. tostring(pid))
    local csv_a  = string.format("%s/md_bench_%s%s.csv", tmpdir, sanitize(opts.profile_a), tag)
    local csv_b  = string.format("%s/md_bench_%s%s.csv", tmpdir, sanitize(opts.profile_b), tag)
    local meta_a = string.format("%s/md_bench_%s%s.meta", tmpdir, sanitize(opts.profile_a), tag)
    local meta_b = string.format("%s/md_bench_%s%s.meta", tmpdir, sanitize(opts.profile_b), tag)

    print(string.format("== md_bench: %s (%s) vs %s (%s)",
        opts.profile_a, cfg_a.front_addr, opts.profile_b, cfg_b.front_addr))
    print(string.format("== duration=%ds  symbols(%d)=%s",
        opts.duration, #opts.symbols, table.concat(opts.symbols, ",")))

    if opts.tcp_probes > 0 then
        local rtts = measure_tcp_rtt({
            { name = opts.profile_a, addr = cfg_a.front_addr },
            { name = opts.profile_b, addr = cfg_b.front_addr },
        }, opts.tcp_probes)
        print("\n-- TCP Connect RTT --")
        for _, name in ipairs { opts.profile_a, opts.profile_b } do
            local r = rtts[name]
            if r and #r.rtts > 0 then
                print(string.format("  %-12s (%s): n=%d fails=%d  min=%.2fms  p50=%.2fms  mean=%.2fms  p95=%.2fms  max=%.2fms",
                    name, r.addr, #r.rtts, r.fails,
                    r.rtts[1], percentile(r.rtts, 0.50), mean(r.rtts),
                    percentile(r.rtts, 0.95), r.rtts[#r.rtts]))
            else
                print(string.format("  %-12s (%s): all %d probes failed", name, r and r.addr or "?", opts.tcp_probes))
            end
        end
    end

    print(string.format("\n-- Capturing for %d s (dual isolated processes) --", opts.duration))
    io.stdout:flush()

    local luajit_bin = find_luajit_bin()
    local script_path = arg[0]
    local sym_csv = table.concat(opts.symbols, ",")

    local children = {}
    local exited = 0

    local function spawn_worker(profile, csv_path, meta_path)
        local handle
        handle = assert(uv.spawn(luajit_bin, {
            args = { script_path, "--worker", profile, tostring(opts.duration), csv_path, meta_path, sym_csv },
            stdio = { nil, 1, 2 },
        }, function ()
            if not handle:is_closing() then handle:close() end
            exited = exited + 1
            if exited == 2 then
                uv.stop()
            end
        end))
        children[#children + 1] = handle
    end

    local sig_handles = {}
    for _, sig in ipairs { "sigint", "sigterm" } do
        local h = uv.new_signal()
        h:start(sig, function ()
            for _, ch in ipairs(children) do
                if not ch:is_closing() then pcall(ch.kill, ch, sig) end
            end
        end)
        sig_handles[#sig_handles + 1] = h
    end

    spawn_worker(opts.profile_a, csv_a, meta_a)
    spawn_worker(opts.profile_b, csv_b, meta_b)
    uv.run()

    for _, h in ipairs(sig_handles) do
        if not h:is_closing() then h:stop(); h:close() end
    end

    local ma = load_meta(meta_a)
    local mb = load_meta(meta_b)
    print("\n-- Session Summary --")
    for _, item in ipairs { { opts.profile_a, ma }, { opts.profile_b, mb } } do
        local name, m = item[1], item[2]
        if m.ok == "true" then
            print(string.format("  %-12s  login=%sms  ticks=%s  dropped=%s  reconnects=%s",
                name, m.login_ms or "?", m.ticks or "0", m.dropped or "0", m.reconnects or "0"))
        else
            print(string.format("  %-12s  FAILED: %s (login=%sms)", name, m.error or "unknown", m.login_ms or "?"))
        end
    end

    print("\n-- Pairwise Tick Latency & Completeness --")
    if ma.ok == "true" and mb.ok == "true" then
        analyze(csv_a, csv_b, opts.profile_a, opts.profile_b, opts.trim, custom_exch)
    else
        print("Skipped analysis because one or both workers failed to start.")
    end

    os.remove(meta_a)
    os.remove(meta_b)
    if opts.csv_dir then
        print(string.format("\nSaved CSVs:\n  %s\n  %s", csv_a, csv_b))
    else
        os.remove(csv_a)
        os.remove(csv_b)
    end
end

main()
