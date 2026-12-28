# ctp.luajit

基于上期 CTP 接口、以 LuaJIT 为主力语言的期货交易基础设施：`libctpc.so` 把 CTP 的
C++ API 桥接成 C 接口，Lua 模块 `ctp`（`require "ctp"`）通过 LuaJIT FFI 调用它，
`ctp.templates` 在 service.lua 的 actor 框架上提供行情采集和交易服务模板。

```
lua/ctp/           init.lua（FFI 绑定）、accounts.lua、templates/{collector,trader}.lua
src/               libctpc.so：Spi 回调 → 队列 → uv_async 唤醒 Lua
tools/gen.lua      从 CTP 头文件生成请求包装函数和 Lua 用的 cdefs.lua
lib/<CTP_VER>/     CTP SDK（按 ctp-<版本>-<平台> 存放：ctp-6.7.13-linux、ctp-6.7.13-macos、ctp-6.7.10-linux）
tests/             C 测试、Lua 离线测试
examples/          基于 service.lua 的示例
```

整体设计与改进路线见 [`DESIGN.md`](DESIGN.md)。
交易回报消息 `ctp_rsp_t` 的分配、转交与释放见 [`docs/ctp_rsp.md`](docs/ctp_rsp.md)。

## 发送请求

CTP 交易接口的每个 `ReqXxx` 都有一个由 `tools/gen.lua` 生成的 C 包装函数
`ctp_trader_ReqXxx`，Lua 侧统一用 `trader:req(name, fields)` 调用，`name` 是去掉
`Req` 前缀的 CTP 原名，`fields` 是请求结构体的字段：

```lua
local ctp = require "ctp"
local trader = ctp.new_trader(server)   -- 通常经 ctp.templates.trader 使用，见下文

local req_id, err = trader:req("QryInvestorPosition", { InstrumentID = "rb2601" })
-- 回报是 OnRspQryInvestorPosition，req_id 相同
```

- `BrokerID`、`InvestorID` 默认填当前账户，`fields` 里显式给出的优先。
- 字符串超长、字段名不存在、请求名不存在会直接抛错，不会传到 C 侧。
- 返回值大于 0 是请求号；小于 0 表示请求没有发出去，不会有回报，第二个返回值是原因
  （`ctp.strerror`）：`-1` 网络失败、`-2` 未处理请求过多、`-3` 每秒请求过多、
  `-100` trader 未启动。

## 行情

`ctp.templates.collector` 是行情 service 模板：

```lua
local ok, err = service.call("collector", "start", { timeout = 10000 }) -- 默认 10 秒
service.call("collector", "subscribe", { "rb2601", "au2612" })          -- 启动前后都可以
service.call("collector", "status")  -- state / reconnects / last_error / ticks_dropped ...
```

- `start` 成功返回 `true`；登录被拒、超时或本地初始化失败时返回 `nil, err`，并已自动 stop。
- 启动成功后的断线由 CTP 自动重连、libctpc 自动重新登录，模板按订阅集合重订阅。
- 使用者覆盖 `S.on_tick(tick)`；它抛错只会被计数和记日志，不影响后续 tick。
- 用真实前置检查：`luajit examples/collector_smoke.lua <profile>`。
- `front_addr` 必须带协议，如 `tcp://host:port`；少了 `tcp://` 时 CTP SDK 会直接崩溃，
  所以 `new_collector` / `new_trader` 会先报错。
- openctp 的 TTS 环境（如 `trading.openctp.cn`）需要 openctp 自己的 SDK 库，用官方
  CTP SDK（如 `ctp-6.7.13-linux`）连接会被反复断开。

## 交易

`ctp.templates.trader` 是交易 service 模板：

```lua
local ok, err = service.call("trader", "start", { timeout = 10000 }) -- 认证、登录、结算确认
service.call("trader", "status")  -- state / front_id / session_id / trading_day / reconnects / last_error
```

- `start` 成功返回 `true`；认证、登录、结算确认任一步失败或超时，返回 `nil, err` 并已自动 stop。
  超时的原因（例如 SDK 与前置不匹配导致的握手失败 4040）记在 `status().last_error`。
- 启动成功后的断线由 CTP 自动重连、libctpc 自动重走登录链路；断线时正在执行的查询立即以
  `"disconnected"` 失败，排队中的查询等重新就绪后再发。未启动时查询立即返回 `"not started"`。
- 用真实前置检查（只查询、不下单）：`luajit examples/trader_smoke.lua <profile>`。

`S.query_account` 等查询共用串行队列，两次发送至少间隔 50ms。收到当前请求的 ErrorID 90 后，
模板丢弃本次的部分结果，等待至少 50ms 再发起同一查询。排队、回包和重试共用入队时设置的 10 秒超时。
模板还提供订单簿。

---

## ⚠️ 特别提示：libctpc 会在运行时改造 CTP SDK 库

> **libctpc 在第一次创建 CTP API 之前，会改写 `libthostmduserapi_se.so` /
> `libthosttraderapi_se.so` 在内存中的导入表（GOT），改变 CTP 库自身的输出行为。**
> 这是默认开启的。磁盘上的 SDK 文件不会被修改，进程里 CTP 库以外的代码也不受影响。
> 遇到任何疑似与此有关的问题，先用 `CTPC_OUTPUT=keep` 关掉它对比。

### 为什么

CTP 库会绕过我们的日志系统，直接往 stdout/stderr 写东西，和程序日志混在一起，
也无法按级别过滤：

- 库内的 `fprintf(stderr)`、`printf`、`puts`、`perror`、对 fd 1/2 的 `write`；
- 采集穿透式监管终端信息时，经 `popen` 执行 `lshw`、`dmidecode`，子进程的报错直接写到
  终端，例如：

  ```text
  WARNING: you should run this program as super-user.
  sh: 1: dmidecode: not found
  ```

日志实现（`src/log.c`）与 service.lua 共用、必须保持逐字一致，不能为此改动，因此只能
在 CTP 库这一侧处理。

### 改了什么

| CTP 库导入的符号 | 改造后 |
| --- | --- |
| `stderr`、`stdout`（数据槽） | 指向 libctpc 的流，SDK 对它们的 `fprintf` / `fputs` / `fwrite` / `fputc` / `vfprintf` 全部改道 |
| `printf`、`puts` | 按行写入日志，`INFO  [ctp] ...` |
| `perror`、写 stderr 的上述函数 | 按行写入日志，`WARN  [ctp] ...` |
| `write` | 仅 fd 1/2 改道进日志；其他 fd（流文件、socket）原样交给 libc |
| `popen` | 命令包成 `{ 原命令\n} 2>/dev/null` 执行：stdout 照常交还 SDK，**stderr 丢弃** |

由环境变量 `CTPC_OUTPUT` 控制（只在启动时读取一次，不区分大小写）：

| 取值 | 行为 |
| --- | --- |
| `log`（默认） | 如上，SDK 输出并入日志 |
| `null` | SDK 输出全部丢弃 |
| `keep` | 不做任何改造，与原版 SDK 行为完全相同 |

### macOS 上不支持

改道依赖 ELF 的重定位表，macOS 是 Mach-O，没有对应的槽可改。**macOS 上自动等于
`keep`**，启动时记一条 `info`（不是 `warn`）：SDK 的输出照旧写终端。
见 [`docs/platform-portability.md`](docs/platform-portability.md)。

### 必须知道的后果

- **终端信息采集并没有因此成功。** 丢弃 `lshw` / `dmidecode` 的报错只是不再显示：
  非 root 运行或未安装 dmidecode 时，上报给期货公司的硬盘序列号、BIOS 序列号、CPU ID
  仍然为空。期货公司要求完整采集信息时，需安装 dmidecode 并以其要求的权限运行。
  想看原始报错：`CTPC_OUTPUT=keep`。
- **只支持 Linux x86-64 + glibc**，其他平台（含 macOS）上自动相当于 `keep`。
- 覆盖不到：SDK 加载时就缓存起来的 `FILE *`，以及 libc / libstdc++ 内部的输出
  （`std::terminate`、`abort`、断言失败），它们仍写到原 stderr。

### 升级或更换 CTP SDK 时

改造依赖 SDK 的导入表，换 SDK 版本后务必重新验证：

```bash
make test CTP_VER=<新版本目录>
```

测试会用 `readelf` 独立统计应改的槽数，与实际改动比对。运行时若某个库一个槽都没改成，
会记一条 `warn`；设 `SERVICE_LOG_LEVEL=debug` 可看到每个库实际改了几个槽。
已知各版本的槽数：

| SDK | 槽数 | 说明 |
| --- | --- | --- |
| ctp 6.3.15、6.6.7、6.6.9、6.7.7、6.7.9-p1、6.7.10 | 7 | |
| ctp 6.7.13 | 6（md）/ 7（trader） | 行情库不导入 `popen` |
| ctp 6.7.8、6.7.11 | 6 | 不导入 `write`；依赖 `libssl.so.1.1` |
| openctp 6.7.7、6.7.10 | 1 | 只导入 `write`，不采集终端信息 |

实现在 [`src/ctp_stdio.c`](src/ctp_stdio.c)，测试在 [`tests/c/`](tests/c/)，
完整说明见 [`docs/logging.md`](docs/logging.md#ctp-sdk-自身的输出)。

---

## 构建与安装

依赖：Linux 上 gcc/g++，macOS 上 Apple clang（`cc`/`c++`，随 Xcode 命令行工具）；
libuv、LuaJIT 2.1（同时用于构建期代码生成），以及 `lib/` 下的 CTP SDK。
不同平台和版本的 SDK 统一按 `lib/ctp-<版本>-<平台>/` 存放，用 `CTP_VER` 选择：

- **Linux（`lib/ctp-<版本>-linux/`）**：放入 `ThostFtdc*.h` 以及动态库 `libthostmduserapi_se.so`、`libthosttraderapi_se.so`。注意官方压缩包解压出的文件通常不带 `lib` 前缀（`thost*.so`），入库时需统一改名为 `libthost*.so`，`Makefile` 在构建前会严格校验。
- **macOS（`lib/ctp-<版本>-macos/`）**：放入 `ThostFtdc*.h` 以及 `thostmduserapi_se.framework`、`thosttraderapi_se.framework`（需 6.7.13+）。

```bash
make                              # 默认 SDK：Linux ctp-6.7.13-linux，macOS ctp-6.7.13-macos
make CTP_VER=ctp-6.7.10-linux     # 使用 lib/ 下的其他 SDK
make test                         # C 测试、生成器测试、Lua 离线测试
sudo make install                 # macOS 装到 /usr/local；Linux 装到 PATH 里 luajit 所在前缀
make uninstall PREFIX=...         # 按同一前缀卸载
make help                         # 全部目标和变量，含 PLATFORM
```

平台由 `uname -s` 自动选择，也可以写成 `PLATFORM=linux|macos`：产物分别是
`libctpc.so`（ELF，`$ORIGIN` rpath，RELRO）和 `libctpc.dylib`（Mach-O，
`@loader_path` rpath）；CTP SDK 均在运行时按账号 `provider` 通过 `dlopen` 动态加载，
macOS 上 `make` 会对复制到 `build/` 的 `.framework` 做 ad-hoc 签名，`make install`
直接安装这批已签名副本。两种 SDK 不能混用，目录里没有对应平台的库会直接报错停下。

### macOS

macOS 的 SDK 是 `.framework` 而不是 `.so`，并且要用 **CTP 6.7.13+**。下载、解压、
**签名**（不签会被 dyld 拒绝加载）和常见坑见 [`docs/macos-sdk.md`](docs/macos-sdk.md)，
整体兼容性设计见 [`docs/platform-portability.md`](docs/platform-portability.md)。

```bash
# lib/ctp-6.7.13-macos/{ThostFtdc*.h, thostmduserapi_se.framework, thosttraderapi_se.framework}
make CTP_VER=ctp-6.7.13-macos
make CTP_VER=ctp-6.7.13-macos test
```

macOS 上已知的差异只有两处：CTP SDK 的输出改道不做（等同 `CTPC_OUTPUT=keep`），
以及 flow 文件根目录默认用 `$TMPDIR`（macOS 没有 `/dev/shm`，均可用 `CTPC_FLOW_DIR` 覆盖）。

### Flow 文件目录与同账号多进程

CTP 交易侧不订阅公有流，私有流固定使用 `THOST_TERT_RESUME`，行情和交易实例在 `start()` 时各自独占一个子目录：

```text
<CTPC_FLOW_DIR 或默认根目录>/<ctp_md|ctp_trader>/<broker>/<user>/<pid>-<seq>/
```

- 默认根目录：Linux 为 `/dev/shm`，macOS 为 `$TMPDIR`（兜底 `/tmp`）；`CTPC_FLOW_DIR` 可覆盖根目录（须为绝对路径，不建议指向 NFS）。
- 与 `THOST_TERT_RESUME` 的协同：进程首次 `start()` 时在全新目录初始化 `Private.con`（`Seq = 0`，拉取当日流重建订单簿，无陈旧 `.con` 污染风险）；运行期 TCP 闪断自动重连时复用当前实例目录的 `Private.con`（`Seq = N`），仅断点续传断线期间的增量回报，不会重复回放全天历史流。
- 本机多进程或同进程多实例共用同一账号时无需手动分配不同的 `CTPC_FLOW_DIR`，不会互相写坏 `.con` 文件。
- 每个实例目录通过 `.lock` 的 `flock` 标记存活：正常 `stop()` 后自动清理 `*.con`、`.lock` 及叶子目录；异常崩溃（如 `SIGKILL`）遗留的目录会在下次 `start()` 时按 `flock` 自动回收。
- 同账号多进程同时在线仍受期货公司柜台约束（最大并发会话数、跨进程查询频控 ErrorID 90，以及多写端持仓竞态；辅助/查询/监听进程建议开启 `query_only = true`）。

构建输出在 `build/<CTP_VER>/`：`libctpc.so`/`libctpc.dylib`、与它配套生成的 `cdefs.lua`，
以及复制过来的 CTP 动态库。编译期固定一个 SDK 版本，安装后的目录布局按 `provider` 分层：

```
$(PREFIX)/lib/ctp.luajit/
├── libctpc.so / libctpc.dylib     C 桥接库
├── cdefs.lua                      与 libctpc 同次构建生成的 FFI 声明
└── provider/
    ├── ctp/                       官方 CTP 行情与交易动态库（由本仓库 install）
    └── paperctp/                  可选模拟交易动态库（由 paperctp 等外部仓库 install）
$(PREFIX)/share/lua/5.1/ctp/       Lua 模块；config.lua 记录安装库目录
$(PREFIX)/include/ctp.luajit/      ctpc.h、ctpc_req.h 和 CTP 类型头文件（供 C 使用）
```

`require "ctp"` 先看环境变量 `CTPC_LIBDIR`，没有再用 `ctp/config.lua` 里的库目录，
从中加载 `cdefs.lua` 和 `libctpc.so`/`libctpc.dylib`，并核对两者的 `ctpc_build_info()` 是否来自同一次构建，
不一致直接报错。账号配置通过 `provider` 选择底层实现（默认 `"ctp"`，模拟盘为 `"paperctp"`），
查找顺序为：环境变量 `CTPC_PROVIDER_<PROVIDER>`（开发/测试覆盖）→ `<LIBDIR>/provider/<provider>/`（开发期 `provider = "ctp"` 还会回退到 `<LIBDIR>/`）。
不安装、直接用构建目录：

```bash
export CTPC_LIBDIR=$PWD/build/ctp-6.7.13-linux   # macOS 为 build/ctp-6.7.13-macos
export LUA_PATH="$PWD/lua/?.lua;$PWD/lua/?/init.lua;;"
```

账户配置由 `ctp.accounts` 从 `~/.ctp.luajit/accounts.lua` 读取，不要放进仓库。

## 日志

C 侧（libctpc）与 Lua 侧（`service.log`）使用同一套日志实现，由同一组环境变量控制，
**需在启动前设置**：

```bash
SERVICE_LOG_LEVEL=debug luajit run.lua    # debug|info|warn|error|off，默认 info
```

libctpc 的大部分 C 侧日志是 `debug` 级别，默认看不到。运行中调用 `service.log_config`
只影响 service.lua 一侧，不影响 libctpc。详见 [`docs/logging.md`](docs/logging.md)。

`src/log.c`、`src/log.h` 是 service.lua 中同名文件的原样副本，**不要在本仓库修改**：
先改 service.lua，再 `make sync-log` 同步；`make check-log` 检查两边是否一致。
