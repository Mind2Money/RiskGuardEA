# RiskGuard — 辅助风控 EA

一个用于 MetaTrader 5 的独立「看门狗」EA。它**监控整个账户的净值(equity)**，当触及日损 / 总损 / 净值盈利目标其中任意一项时：

1. 先平掉**账户全部持仓**（可选同时删除全部挂单）；
2. 确认已平干净后，按设置决定是否**停止所有 EA 交易**（切换终端顶部的「算法交易 / AutoTrading」总开关）；
3. 可选通过 ServerChan（Server 酱）把触发事件推送到微信。

> 面向 prop-firm（资金考核）风格的风控：用净值口径做日内 / 整体回撤限制与盈利目标。

## 推荐交易商

推荐使用 Bybit 作为交易商。如果你通过以下链接注册，可以申请返佣：

[通过 Bybit 合作注册链接注册](https://partner.bybit.com/b/159687)

注册完成后，请将你的 Bybit UID 发送至 `redstarcheng@gmail.com`，我会为你开通返佣。

## 功能

- 净值监控：以账户净值为口径，浮亏 / 浮盈都纳入计算。
- 三类阈值：日损、总损、净值盈利目标，均为起始余额的百分比，可分别启用或禁用（填 0 禁用）。
- 自动平仓：触发时平掉账户全部持仓，可选同时删除全部挂单，带重试与「平干净」校验。
- 一键停止：可选关闭终端「算法交易」总开关，阻止所有 EA 继续交易（kill switch）。
- 跨 EA 协作：触发时设置全局标志 `RG_STOP_ALL=1`，其它 EA 可自行检查并自停。
- 状态持久化：起始余额、日基线、各 latch 写入 GlobalVariable，跨重启 / 重编译保留。
- 微信推送：可选 ServerChan 推送触发 / 失败 / 停止事件，支持 Turbo 和 SC3 两种地址。
- 图表信息面板：实时显示净值、各阈值状态与开关状态。

## 工作原理

| 项目 | 触发条件 | 基线 |
| --- | --- | --- |
| 日损 | `(日起始净值 - 当前净值) ≥ 日损% × 起始余额` | 当日开始时的净值（每个服务器日 0 点重置） |
| 总损 | `(起始余额 - 当前净值) ≥ 总损% × 起始余额` | 起始余额 |
| 盈利目标 | `(当前净值 - 起始余额) ≥ 盈利% × 起始余额` | 起始余额 |

- 检查在每个 tick 和每秒定时器中进行——即使没有新 tick，也能完成开关校验、日切换与面板刷新。
- 平仓会把浮亏「实现」为余额损失，之后净值条件仍然成立，因此用 latch 防止每 tick 重复触发：日损 latch 每个服务器日清除（每天只触发一次），总损 / 盈利 latch 永久保留直到手动 `InpResetState` 重置。

## 目录结构

```text
MQL5/
  RiskGuard.mq5   # EA 源码
  README.md       # 本文档
```

## 安装

1. 打开 MT5，进入 `文件 -> 打开数据文件夹`。
2. 将 `MQL5/RiskGuard.mq5` 复制到 MT5 数据目录下的 `MQL5/Experts/`。
3. 使用 MetaEditor 打开并编译（F7），确认 **0 errors / 0 warnings**。
4. 在 MT5 中刷新「导航器 -> 专家顾问」，把 EA 挂到任意一个图表（挂在哪个品种都行，它监控的是账户净值）。
5. 开启 MT5 的 Algo Trading / 自动交易。
6. 若要使用「停止所有 EA 交易」功能，附加 EA 时务必勾选 **允许 DLL 导入 (Allow DLL imports)**。

## ServerChan 配置

如需微信推送，先在 MT5 中进入：

`工具 -> 选项 -> EA 交易`

勾选 `允许 WebRequest 用于列出的 URL`，然后按使用的模式添加 URL：

```text
https://sctapi.ftqq.com
```

如果使用 `sc3` 模式，还需要添加（把 `<UID>` 替换为你的 ServerChan UID）：

```text
https://<UID>.push.ft07.com
```

然后把 `InpEnableServerChan` 设为 `true`、填入 `InpSendKey`。建议先把 `InpNotifyOnStart` 设为 `true` 启动一次，确认能收到测试推送。

## 输入参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `InpStartBalance` | `0.0` | 起始余额。`0` = 自动取当前余额并记忆 |
| `InpDailyLossPct` | `0.0` | 日损限制 %（占起始余额；`0`=禁用） |
| `InpTotalLossPct` | `0.0` | 总损限制 %（占起始余额；`0`=禁用） |
| `InpProfitPct` | `0.0` | 净值盈利目标 %（占起始余额；`0`=禁用） |
| `InpStopOnLoss` | `false` | 回撤（日损 / 总损）触发后是否停止所有 EA 交易 |
| `InpStopOnProfit` | `true` | 盈利目标触发后是否停止所有 EA 交易 |
| `InpEnableKillSwitch` | `true` | 允许切换「算法交易」总开关（需允许 DLL） |
| `InpDeletePendings` | `true` | 触发平仓时同时删除账户全部挂单 |
| `InpSlippage` | `20` | 平仓滑点（点） |
| `InpCloseRetries` | `5` | 单 tick 内平仓重试次数 |
| `InpResetState` | `false` | 重置记忆状态（含 `RG_STOP_ALL`）；用完请改回 `false` |
| `InpShowPanel` | `true` | 显示图表信息面板 |
| `InpEnableServerChan` | `false` | 启用 ServerChan 微信推送 |
| `InpServerChanMode` | `turbo` | 推送模式，支持 `turbo` 或 `sc3` |
| `InpSendKey` | `PUT_YOUR_SENDKEY_HERE` | ServerChan SendKey。不要把真实 SendKey 提交到公开仓库 |
| `InpServerChanUID` | 空 | `sc3` 模式使用，`turbo` 模式无需填写 |
| `InpHttpTimeoutMs` | `5000` | WebRequest 超时时间，单位毫秒 |
| `InpNotifyOnStart` | `false` | 启动时发一条测试推送，验证配置 |

## 停止开关（按触发类型独立）

停止「所有 EA 交易」的开关按触发类型拆成两个，互相独立：

- `InpStopOnLoss`：回撤（日损 / 总损）触发后是否停 EA。
- `InpStopOnProfit`：盈利目标触发后是否停 EA。

无论哪种触发，都会**先平掉账户全部持仓**；上面两个开关只决定平仓之后是否再关闭算法交易总开关。

典型用法（默认值）：`InpStopOnLoss = false` + `InpStopOnProfit = true`——

- **回撤时只平仓**：日损 / 总损触发后清空持仓，但不停 EA，策略可继续运行（日损 latch 当天只触发一次）。
- **到达盈利目标才真正停止**：盈利达标后平仓并关闭算法交易总开关，锁定利润、当天不再交易（需要「允许 DLL 导入」）。

若想回撤也硬停，把 `InpStopOnLoss` 设为 `true` 即可。

## 推送内容

触发时会推送一条带账户上下文的通知，标题示例：

```text
🔴RiskGuard 已触发平仓
🛑RiskGuard 已停止所有EA交易
⚠RiskGuard 平仓未完成
⚠RiskGuard 关闭算法交易疑似失败
```

正文包含：触发原因、账户、服务器、当前净值、起始余额与时间。

## 编译

推荐使用 MetaEditor 编译：

1. 打开 `MQL5/RiskGuard.mq5`。
2. 点击 `编译`（F7）。
3. 确认没有 error / warning。

也可以在 Windows 命令行中使用 MetaEditor：

```powershell
& "C:\Program Files\MetaTrader 5\MetaEditor64.exe" /compile:"<repo-path>\MQL5\RiskGuard.mq5"
```

## 常见问题

### WebRequest failed / 收不到推送

- 检查 `工具 -> 选项 -> EA 交易 -> 允许 WebRequest 用于列出的 URL`，白名单是否包含当前模式的 ServerChan 域名。
- `InpEnableServerChan` 是否为 `true`、`InpSendKey` 是否正确。
- 查看 MT5 日志是否有 `WebRequest 失败` 或 `Server酱 status=` 记录。

### 无法关闭「算法交易」总开关

- 附加 EA 时是否勾选了「允许 DLL 导入」。
- 即使切换命令失败也是 fail-safe：持仓此时已平、`RG_STOP_ALL=1` 已置并告警；面板上「算法交易」仍显示「开启」即说明需手动关闭。

### 触发后误平了其它单

RiskGuard 作用于**整个账户**，触发即平全部持仓、删全部挂单。如果账户上还跑着别的策略或手动单，也会一并被平——这是「整账户风控」的预期行为。

## 风险声明

本项目用于账户风控辅助，不构成投资建议。请在模拟账户上充分测试后再用于真实账户。由于网络、平台、经纪商实现差异等原因，平仓与推送可能延迟、重复或失败；切换「算法交易」总开关依赖终端命令 ID（`32851`），不同终端版本可能存在差异，请自行验证。

## License

USE MIT LICENSE FOR ANY CASE. USE OR FORK THIS PROJECT MEANS YOU AGREED THIS STATEMENT.
