# follow：实时成交跟单

监听账户 A（`profile_a`）的所有实时成交（`OnRtnTrade`），当 A 出现任意一笔新成交时，在账户 B（`profile_b`）上提交相同合约、相同方向、相同手数的 **市价单（`AnyPrice + IOC`）** 立即成交。

> 适用于将实盘/仿真账户 A 的成交实时镜像到 [`paperctp`](../../../paperctp) 等支持 `AnyPrice + IOC` 市价单的模拟账户 B。若 B 为真实期货账户，注意上期所（SHFE）/ 能源中心（INE）不支持纯市价单。

## 架构与文件

```text
entry.lua                          根 service（service.root）：参数校验、启停编排、FIFO 串行分发
    |-- source.lua                 账户 A（ctp.templates.trader，强制 query_only = true）
    |                              过滤启动前的当日历史成交，仅将新成交推送给根 service
    `-- follower.lua               账户 B（ctp.templates.trader）
                                   按 B 当前净持仓拆分平昨/平今/开仓，逐腿下 AnyPrice + IOC 市价单
```

| 文件 | 作用 |
| --- | --- |
| [`entry.lua`](entry.lua) | 入口脚本兼根 service，接收 `<profile_a> <profile_b>`，串行执行每笔跟单并处理 `SIGINT`/`SIGTERM` 优雅退出 |
| [`source.lua`](source.lua) | A 端只读监听服务：首次登录时跳过私有流从 `Seq = 0` 重放的当日历史成交，并通过 `QryTrade` 补齐去重基线，之后每笔新成交实时转发 |
| [`follower.lua`](follower.lua) | B 端执行服务：缓存合约交易所信息，查询 B 持仓后通过 `ctp.order_rules.close_plan` 计算开平腿，逐腿下 `AnyPrice + IOC` 市价单并等待终态 |
| [`follow_rules.lua`](follow_rules.lua) | 纯函数规则：成交解析、去重/基线状态机、市价单字段构造、参数解析与同账号防环检查 |
| [`follow_rules_test.lua`](follow_rules_test.lua) | 离线单元测试，`make test-lua` 会自动运行 |

## 用法

```bash
# 未 make install 时，先指定 libctpc 与 Lua 模块路径（macOS 为 build/ctp-6.7.13-macos）
export CTPC_LIBDIR=$PWD/build/ctp-6.7.13-linux
export LUA_PATH="$PWD/lua/?.lua;$PWD/lua/?/init.lua;;"

# 基本用法：监听 profile_a，跟单到 profile_b
luajit examples/follow/entry.lua <profile_a> <profile_b>

# 演练模式：只监听 A 并打印 B 的开平计划，不向 B 发任何报单
luajit examples/follow/entry.lua <profile_a> <profile_b> --dry-run

# 可选参数
luajit examples/follow/entry.lua <profile_a> <profile_b> --close-today-first --timeout 10000
```

- `profile_a`、`profile_b` 均取自 `~/.ctp.luajit/accounts.lua` 的 `trader` 表。
- `--dry-run`：强制将 B 也设为 `query_only = true`，只查询 B 持仓并打印开平腿计划，不发单。
- `--close-today-first`：上期所/能源中心平仓时优先平今（默认先平昨再平今）。
- `--timeout MS`：B 端单条市价腿等待终态的超时时间（毫秒，默认 `10000`）。
- 详细回报日志可在启动前设置 `SERVICE_LOG_LEVEL=debug`。

## 行为与边界说明

1. **只响应成交，不响应撤单/挂单**：仅监听 A 的 `OnRtnTrade`，分笔成交按每笔实际成交手数依次跟单。
2. **跳过启动前当日历史成交**：`libctpc` 固定 `SubscribePrivateTopic(THOST_TERT_RESUME)` 并为每次 `start()` 分配全新 flow 目录，首次登录会从 `Seq = 0` 重放当日历史成交（运行期断线重连则按断点增量续传）。程序启动时先将登录期间重放的成交以及 `QryTrade` 返回的当日已有成交全部记入去重表，再进入实时转发状态；同交易日断线重连不会重复跟单；跨交易日登录时自动重置去重表。
3. **开平标志按 B 净持仓决定**：复用 `ctp.order_rules.close_plan`，优先平掉 B 的反向可平持仓，剩余手数开仓；上期所/能源中心自动区分平昨（`CloseYesterday`）和平今（`CloseToday`）。
4. **串行执行防持仓竞态**：根 service 使用 FIFO 队列逐笔调用 B，确保上一笔跟单进入终态后再为下一笔查询 B 的最新持仓。
5. **安全保护**：
   - A 端强制开启 `query_only = true`，不会对 A 发起任何报单或撤单。
   - 若 `profile_a` 与 `profile_b` 同名，或指向同一前置下的同一 `broker` + `user`，程序直接拒绝启动，防止自跟单死循环。
