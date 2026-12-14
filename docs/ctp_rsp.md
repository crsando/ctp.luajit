# ctp_rsp_t 的生命周期

`ctp_rsp_t` 是从 CTP 回调线程传给 Lua 的消息，交易侧（trader）和行情侧（md）都用它。
两侧的分配、队列（`src/msgq.c` 链表）和释放都相同，区别只在于行情侧的 tick 有积压上限，
交易侧的消息永不丢弃（见第 2 节）。

## 一句话

**CTP 回调线程分配，经队列转交，在 Lua 线程释放；一条消息只有一块内存，只 `free`
一次。** 所有权在任一时刻只属于一方：回调线程 → 队列 → 取出它的人。

```text
 CTP 回调线程                         队列                      Lua（service 线程）
 ────────────                        ────                      ──────────────────
 OnRspXxx / OnRtnXxx
   └ send_rsp
       └ ctp_rsp_new   ── 分配 ──┐
   └ ctp_trader_send   ── 入队 ──┼──> [ ctp_rsp_t * ... ] ──> ctp_trader_recv  ── 出队
       └ uv_async_send ── 唤醒 ──┘                              └ cast_rsp        ── 复制成 Lua table
                                                               └ ctp_rsp_free    ── 释放
                                                               └ R[func_name] / query:update(table)
```

## 内存布局

`ctp_rsp_new`（`src/trader.c`）用一次 `calloc` 分配整块内存，回调参数紧跟在头部之后：

```text
┌──────────────────────┬─────┬──────────────────────┬─────┬──────────────────────┐
│ ctp_rsp_t（头部）    │ pad │ field（size 字节）   │ pad │ rsp_info             │
│ func_name/field_name │     │ 例如 CThostFtdc-     │     │ CThostFtdcRspInfo-   │
│ req_id/is_last/...   │     │ OrderField 的副本    │     │ Field 的副本         │
│ field ───────────────┼─────┼─>                    │     │                      │
│ rsp_info ────────────┼─────┼──────────────────────┼─────┼─>                    │
└──────────────────────┴─────┴──────────────────────┴─────┴──────────────────────┘
```

- `field`、`rsp_info` 仍是指针，只是指向同一块内存内部；对应参数为 NULL 时指针为 NULL，
  不占空间。两段都按 `max_align_t` 对齐，与 `malloc` 的返回值一致。
- `func_name`、`field_name`、`desc` 是定长 `char` 数组，用 `snprintf` 写入，过长截断。
- 因此 `ctp_rsp_free` 只是一次 `free(r)`。**不要单独释放 `r->field` 或 `r->rsp_info`。**

`ctp_rsp_t` 的结构体布局与 Lua 侧 `ffi.cdef` 加载的 `cdefs.lua`（由 `tools/gen.lua` 从 `ctpc.h` 生成）一致，Lua 通过
`rsp.field` / `rsp.rsp_info` 指针读取，不关心它们是否在同一块内存。

## 1. 创建：CTP 回调线程

CTP 的回调在 SDK 自己的线程里执行，回调参数只在回调期间有效，所以必须立刻复制一份。
`src/CustomTradeSpi.cpp` 里所有需要通知 Lua 的回调都经 `send_rsp` → `ctp_rsp_new`：

| 回调 | `req_id` | `field` | `rsp_info` |
| --- | --- | --- | --- |
| `OnRspQryTradingAccount` / `QryInvestorPosition` / `QryInstrument` / `QryInstrumentMarginRate` / `QryOrder` / `QryTrade` / `QryDepthMarketData` | 请求的 req_id | 对应结构体 | 有则复制 |
| `OnRspOrderInsert` / `OnRspOrderAction` | 请求的 req_id | 对应结构体 | 有则复制 |
| `OnErrRtnOrderInsert` / `OnErrRtnOrderAction` | `-1`，`is_last = true` | 对应结构体 | 有则复制 |
| `OnRspSettlementInfoConfirm` / `OnRspUserLogout` / `OnRspUserPasswordUpdate` | 请求的 req_id | 对应结构体 | 有则复制 |
| `OnRtnOrder` / `OnRtnTrade`（`ON_RSP_THEN_SEND_COMPACT`） | `-1`，`is_last = true` | 对应结构体 | 无 |
| `OnRspError` | 请求的 req_id | 无 | 有则复制 |
| `OnFrontDisconnected` | `-1`，`is_last = true` | 无 | 有（`ErrorID` 为断线原因码） |

登录链路同样产生消息，并更新 `state`：`OnFrontConnected`、`OnRspAuthenticate`、
`OnRspUserLogin`、`OnRspSettlementInfoConfirm`；链路中的请求发不出时，libctpc 补发一条该步骤的
失败消息（负错误码）。`OnFrontDisconnected` 的原因码在 `rsp_info.ErrorID`。
`OnHeartBeatWarning` 不产生消息，只写日志。

分配失败时 `send_rsp` 记一条 `error` 日志并丢弃这条回调，不会崩溃。

## 2. 入队：`ctp_trader_send`

`ctp_trader_send`（`src/trader.c`）在 `msgq` 的锁内把消息挂到链表尾部，通知可能阻塞在
`recv` 上的线程，然后在锁外调用 `uv_async_send` 唤醒该 service 的 libuv 循环。
入队成功后，所有权交给队列，回调线程不再碰这条消息。交易侧的消息都是 `CTPC_RSP_EVENT`，
链表没有容量上限，**交易回报永不丢弃**。

### 行情侧：`ctp_md_send`

`ctp_md_send`（`src/md.c`）把消息挂到 `msgq` 链表尾部（经 `ctp_rsp_t._next` 链接），
同样在锁外 `uv_async_send`。`rsp_typ` 区分两类消息：

- `CTPC_RSP_EVENT`（登录、断线、订阅回报等）：**总是入队**，链表没有容量上限；
- `CTPC_RSP_TICK`（`OnRtnDepthMarketData`）：已有 `CTPC_MD_TICK_LIMIT` 条 tick 排队时，
  新 tick 被拒绝，`ctp_md_send` 立即 `ctp_rsp_free` 并计数（`ctp_md_ticks_dropped`），
  第 1 次及每 10000 次记一条 `warn`。

事件和 tick 在同一个队列里，Lua 看到的先后顺序与回调顺序一致，例如重连后的登录事件
一定排在之后的 tick 之前。

## 3. 出队与释放：Lua 线程

正常路径是 `ctp` 的 `trader:recv(false)`（`lua/ctp/init.lua`），由模板的
`service.on_idle` 循环调用，直到队列为空：

1. `ctp_trader_recv` 在锁内取出指针，所有权转给调用方；
2. `cast_rsp` 把 `field` / `rsp_info` 按头文件元数据**逐字段复制**成 Lua table，
   字符串用 `ffi.string` 复制；
3. 立即 `ctp_rsp_free`。此后 Lua 拿到的只是普通 table，不再引用 C 内存；
4. 模板按 `func_name` 分发：`R.OnRtnOrder` 等进入订单簿，其余进入 `query:update`。

所以一条消息在 Lua 线程上从出队到释放只跨越 `recv` 这一个函数调用。

行情侧相同：`collector:recv(false)` → `ctp_md_recv` → 转成 table → `ctp_rsp_free`，
模板 `ctp.templates.collector` 按 `func_name` 分发事件和 tick。

## 4. 其他出口

| 出口 | 位置 | 说明 |
| --- | --- | --- |
| 停止时清空 | `ctp_trader_stop` → `ctp_trader_drain` | `Release()` 返回后不再有回调，队列里剩余的都属于刚结束的会话，全部释放 |
| 原始接口 | `trader:recv_raw()` | 直接返回 `ctp_rsp_t *`，**由调用方负责 `ctp_rsp_free`**；目前没有代码使用 |
| tick 积压 | `ctp_md_send` | 超过 `CTPC_MD_TICK_LIMIT` 的 tick 立即释放并计数；事件不受影响 |
| 行情停止时清空 | `ctp_md_stop` → `ctp_md_drain` | 同交易侧 |
| 进程退出 | — | 队列中尚未取出的消息不释放，由操作系统回收 |

## 测试

`tests/c/ctp_rsp_test.c`（`make test`，以 ASan + UBSan + LeakSanitizer 编译）覆盖布局与
内容、空 `field` / `rsp_info`、名字截断、`ctp_trader_drain`；`tests/c/msgq_test.c`
覆盖行情队列的先后顺序、tick 上限与计数、事件不受上限影响、`ctp_md_drain`。任何越界或
漏释放都会让测试失败。
