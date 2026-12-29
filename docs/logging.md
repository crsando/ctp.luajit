# 日志

ctp.luajit 与 service.lua 使用同一套日志实现，并通过同一组环境变量配置。

## 分工

| 位置 | 写日志的方式 |
| --- | --- |
| `libctpc.so`（C/C++） | `log_debug` / `log_info` / `log_warn` / `log_error`，见 `src/log.h` |
| Lua（`templates/`、`demo/`、`examples/`） | `service.log.debug/info/warn/error` |

`ctp` 不提供 Lua 侧的日志封装，也不导出 `log_set_level`。Lua 代码统一通过
`service.log` 输出日志。

两边的输出格式相同：每条记录占一行，以一次 `write(2)` 写入 stderr，多个线程的
记录不会互相穿插：

```text
2026-10-26 13:44:55.572 DEBUG src/CustomTradeSpi.cpp:15: OnFrontConnected | FrontAddr:tcp://...
2026-10-26 13:44:55.580 INFO  entry.lua:35: [svc 1] booting root
```

`service.log.*(fmt, ...)` 是 printf 风格，与 C 侧 `log_debug` 用法一致（需要
service.lua `5c8577c` 及之后的版本）：

```lua
service.log.debug("order cancel : %s | %s", o._key, o.InstrumentID)
service.log.info("100% done")       -- 只有一个参数时原样输出，% 不需要转义
```

- 格式化规则同 `string.format`；`%s` 可以接受 nil、table、boolean。
- 级别未启用时不做格式化，但参数仍会先求值；`inspect(...)` 之类开销大的参数要注意。
- 格式串与参数不匹配时不会抛错，输出原始参数并附上 `(log format error: ...)`。
- FFI 的 `char[]` 字段传给 `%s` 输出的是地址，需要先 `ffi.string(...)`；
  `ctp` 转换出来的 Lua table 中已经是字符串，不受影响。

## 配置

| 环境变量 | 取值 | 默认 |
| --- | --- | --- |
| `SERVICE_LOG_LEVEL` | `debug` / `info` / `warn` / `error` / `off` | `info` |
| `SERVICE_LOG_FORMAT` | `text` / `journal` | `text`；stderr 接到 journald 时为 `journal` |

**必须在进程启动前设置**，例如：

```bash
SERVICE_LOG_LEVEL=debug luajit run.lua
```

或在 systemd unit 中写 `Environment=SERVICE_LOG_LEVEL=debug`。

默认级别是 `info`，而 libctpc 的大部分 C 侧日志（请求、回报、订单状态）都是
`debug` 级别；排查问题时需要显式设为 `debug`。登录、认证、结算确认失败，
`OnRspError`，断线和心跳超时使用 `warn` / `error`，默认即可见。

## 同步范围：只在启动时

`libctpc.so` 和 service.lua 的 `service_c.so` 各自编译了一份 `log.c`，各有一份
独立的日志状态（两者都以 `RTLD_LOCAL` 加载）。每份状态在**各自第一次写日志时**
读取一次环境变量，之后不再读取。因此：

- 启动前设置的 `SERVICE_LOG_LEVEL` / `SERVICE_LOG_FORMAT` 对两边同时生效；
- `service.log_config{ level = ... }` 只修改 service.lua 一侧，**不影响 libctpc 的
  C 侧日志**；
- 不要在 Lua 中通过 ffi 调用 `setenv` 来修改这两个变量：生效与否取决于哪个
  service 先写第一条日志，而且与其他线程中的 `getenv` 并发属于未定义行为；
- 值无效时两边各打印一条 `ignoring invalid SERVICE_LOG_LEVEL` 警告，并使用默认值。

单独使用 `ctp`（不加载 service.lua）时，C 侧日志照常按上述环境变量工作；
Lua 侧没有日志接口，需要时自行输出。

## CTP SDK 自身的输出

`libctpc` **不会**在运行时修改 CTP SDK 的符号表或拦截其 stdio：Linux 和 macOS 行为一致，
SDK 自身的输出直接写到进程的 `stdout` / `stderr`。

需要注意两点：

- **Linux 穿透式监管采集提示**：Linux 版官方 CTP SDK 采集终端硬件信息时会通过 `popen`
  调用 `dmidecode`、`lshw` 等命令。如果以非 root 运行或未安装对应工具，子进程的报错
  （如 `WARNING: you should run this program as super-user.`、`sh: 1: dmidecode: not found`）
  会直接打印到 `stderr`。这同时也是采集不完整的直接信号；期货公司要求完整上报时，请安装
  对应工具并按要求权限运行。
- **搭配 TUI 或需要统一收口输出时**：应在应用入口层把进程级 fd 1/2 重定向到日志文件，
  而不是在绑定层打补丁——例如搭配 `termbox.luajit` 时调用
  `termbox.redirect_stdio("logs/app.log")`，或在 CLI / systemd 中使用 `>> app.log 2>&1`。
  这样可以一次性接管 `libctpc`、`service.log`、CTP SDK 以及运行时异常输出，且跨平台行为完全一致。

## 与 service.lua 保持一致

`src/log.c` 和 `src/log.h` 是 service.lua 中同名文件的原样副本，**不要在本仓库中
修改**。需要改动时先改 service.lua，再同步过来：

```bash
make sync-log                          # 复制文件，并把上游 commit 写入 src/log.UPSTREAM
make check-log                         # 与上游逐字比较，不一致时失败
make check-log SERVICE_LUA=/path/to/service.lua
```

`SERVICE_LUA` 默认取 `$(HOME)/src/service.lua` 或 `$(HOME)/Develop/service.lua` 中存在的那个。`sync-log` 会拒绝复制上游尚未提交
的修改，保证 `log.UPSTREAM` 中记录的 commit 与文件内容对应。
