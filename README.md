# printer-heal · Windows 打印机端口转发自愈脚本

一句话定位：**局域网隔离环境下，用一台打印主机做 9100 端口转发给全组网机器打印；转发规则会莫名丢失，这套脚本每 5 分钟巡检、自动重建，丢了自己长回来。**

没有花哨架构，就是 PowerShell + `netsh portproxy` + 计划任务。但里面有三个实测踩出来的坑，任何一个都能让你调一下午——这份 README 的主要价值就是把它们写清楚。

---

## 背景痛点

场景是这样的：

- 打印机在一间办公室的局域网里，IP 是 `<PRINTER_IP>`，只支持 9100 端口直连打印（JetDirect 协议）；
- 其他办公室的机器和打印机不在同一局域网，互相 ping 不通；
- 所有机器都加入了同一个组网（Tailscale 或类似），组网内互通；
- 只有一台「打印主机」既在打印机局域网里、又在组网里。

标准解法：在打印主机上用 Windows 自带的端口转发，把组网地址的 9100 转发到打印机：

```powershell
netsh interface portproxy add v4tov4 listenaddress=<TAILSCALE_IP> listenport=9100 connectaddress=<PRINTER_IP> connectport=9100
```

客户端把打印机装成本地 IP 打印机，端口指向 `<TAILSCALE_IP>:9100`，打印数据经打印主机转发到真打印机。听起来一次配好、永久可用。实际运行中，转发会以各种方式失效：

- **规则莫名丢失。** 打印主机重启、系统更新、组网客户端重连之后，`netsh interface portproxy show all` 里规则还在，但端口根本不监听；或者规则直接没了。没人动过它，就是不通了。
- **组网 IP 变了。** 打印主机的组网地址不是永恒的，重新登录、换网络、地址池调整都可能让它变化。规则还绑在旧地址上，客户端连的也是旧地址，全线哑火。
- **共享打印机不可靠。** Windows 打印机共享在桌面会话里经常不显示、驱动版本对不上、主机睡眠就全断。所以才走本地 IP 打印机+转发这条路，而这条路的命门就是转发规则必须一直活着。

结论：转发不能靠「配一次」，必须有巡检自愈——定期实测端口通不通，不通就删旧建新，并把过程记日志，事后能查。

## 设计思路

整套东西分三层：

```
┌─ 打印主机 ─────────────────────────────────────────────┐
│  计划任务 PangPandaPrinterHeal（每 5 分钟）             │
│  计划任务 PangPandaPortproxyFix（开机 + 延迟 2 分钟）    │
│        │                                               │
│        ▼                                               │
│  printer-heal.ps1                                      │
│    ① 动态取当前组网 IPv4（不写死）                       │
│    ② TCP 实连测 <组网IP>:9100 是否监听                   │
│    ③ TCP 实连测 <PRINTER_IP>:9100 是否可达               │
│    ④ 不监听 → 删旧规则 → 重建 → 实连复验，最多 6 次      │
│    ⑤ 全程写日志 C:\ProgramData\PangPanda\printer-heal.log│
└────────────────────────────────────────────────────────┘
         ▲ 9100 转发
         │
   客户端（本地 IP 打印机，端口 IP_<TAILSCALE_IP>）
```

设计原则三条：

1. **实测代替查询。** 判断转发活没活，不看规则表、不看 CIM 查询结果，直接 TCP 连上去。规则在表里但不监听是真实发生过的状态，查询会给你假阳性。
2. **地址动态取，永不写死。** 脚本每次运行现查组网网卡的当前 IPv4，规则绑当前地址；地址变了自动删旧建新，并写日志提醒客户端端口可能要跟随改。
3. **只修转发，不碰别的。** 打印机本身关机/卡纸/缺纸，脚本只记警告不瞎折腾；组网没就绪就跳过本轮等下轮。修复动作的爆炸半径越小越好。

## 核心机制逐条展开

### 动态取组网 IP

```powershell
$ts = Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
    $_.InterfaceAlias -like '*Tailscale*' -and $_.IPAddress -match '^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.'
} | Select-Object -First 1
```

双重过滤：网卡别名含组网客户端名，且地址落在组网地址段（Tailscale 的 CGNAT 段 100.64.0.0/10）内。取不到就记 `WARN no Tailscale IPv4 found, skip` 并退出——开机时组网还没连上是常态，5 分钟后下一轮自然会修，不需要在脚本里死等。

### TCP 实连探测

```powershell
function Test-Tcp($ip, $port, $timeoutMs) {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect($ip, $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($timeoutMs)
        if ($ok) { $c.EndConnect($iar) }
        $c.Close()
        return [bool]$ok
    } catch { return $false }
}
```

异步连接+3 秒超时，同步 `Connect` 在目标不响应时会卡很久，巡检脚本不能卡。每轮测两个点：

- `<组网IP>:9100` 监听活不活（转发层）；
- `<PRINTER_IP>:9100` 可达不可达（打印机层）。

两层分开测，日志才能区分「转发坏了」和「打印机没开」，排障方向完全不同。都通就记一行 `OK` 退出，绝大多数轮次到此为止，开销可忽略。

### 删旧建新，最多重试 6 次

不监听时进入修复循环，每轮：

1. `netsh interface portproxy show v4tov4` 列出现有规则，凡是监听 9100 且地址在组网段的，全部删掉（包括绑旧 IP 的残留规则）；删掉的地址和当前 IP 不一致时，日志明确写「组网 IP 变了，客户端可能需要改端口」；
2. 等 5 秒，让旧监听释放干净；
3. `netsh interface portproxy add` 重建规则，记录退出码和输出；
4. 再 `show` 一次，把含 9100 的规则行写进日志——**规则到底落没落地，看回读不看返回值**（原因见踩坑第一条）；
5. 等 3 秒，TCP 实连复验；通了记 `HEALED` 并退出循环；
6. 没通等 5 秒进下一轮，最多 6 次，6 次还不行记 `FAIL`，等下一个 5 分钟周期再战。

### 计划任务双保险

`install-tasks.ps1` 注册两个任务：

| 任务 | 触发 | 作用 |
|---|---|---|
| `PangPandaPrinterHeal` | 每 5 分钟重复（3650 天） | 日常巡检自愈 |
| `PangPandaPortproxyFix` | 开机 + 延迟 2 分钟 | 开机后组网就绪了立刻修一次，不等第一个 5 分钟 |

任务设置：电池供电也跑、不因切电池停止、错过触发补跑、执行上限 4 分钟、多实例忽略（上一轮没跑完不叠加）。另外把 `iphlpsvc`（IP Helper 服务，portproxy 依赖它）设为自动启动。

### 客户端核查脚本

`check-client.ps1` 在客户端机器上跑，一次查清并顺手修好常见问题：

- 打印机在不在（按名字/端口名匹配组网 IP），不在就列出全部打印机供对照；
- `KeepPrintedJobs`（保留已打印作业）开着就关掉——开着会让队列越积越大、状态误报；
- 队列里卡了几个作业，逐个列出文档名、状态、页数、提交时间；
- 打印端口 `IP_<TAILSCALE_IP>` 的主机地址和端口号对不对；
- Spooler 服务是否自动启动、是否在跑，并设置失败后 60 秒自动重启（1/2/后续失败都重启，计数 1 天重置）；
- 最后 TCP 实连 `<TAILSCALE_IP>:9100`，确认转发链路端到端通。

### 日志

所有动作追加写 `C:\ProgramData\PangPanda\printer-heal.log`，带时间戳。正常轮次一行 `OK`，修复轮次能看到 `FAULT → attempt N → show after add → HEALED/FAIL` 全过程。打印机不可达单独记 `WARN`。出问题先看日志，基本能定位是转发层、打印机层还是组网层。

## 完整用法示例

### 第一步：改占位符

脚本里两个占位符换成你的实际地址：

- `<PRINTER_IP>`：打印机在局域网里的 IP（在打印机面板或路由器后台查，建议在路由器里给打印机绑定固定 IP）；
- `<TAILSCALE_IP>`：打印主机的组网 IP（客户端脚本和打印机端口名里用；主机脚本动态取，不用改）。

涉及文件：`printer-heal.ps1`（改 `<PRINTER_IP>`）、`check-client.ps1`（改 `<TAILSCALE_IP>`）。

### 第二步：打印主机部署

```powershell
# 管理员 PowerShell
New-Item -ItemType Directory -Path C:\ProgramData\PangPanda -Force
Copy-Item .\printer-heal.ps1 C:\ProgramData\PangPanda\
powershell -ExecutionPolicy Bypass -File .\install-tasks.ps1
```

`install-tasks.ps1` 输出会确认两个任务注册成功、`iphlpsvc` 状态、以及各任务当前状态。

**然后立刻做最关键的一步**（原因见踩坑）：把两个任务的运行身份改成管理员 Interactive 登录：

```powershell
powershell -ExecutionPolicy Bypass -File .\fix-principal3.ps1
```

前提是打印主机有管理员桌面会话常驻登录（很多办公机器就是这样）。如果你的机器无人登录，见 FAQ 的取舍说明。

### 第三步：验证自愈真的有效

不要等它自然坏了才知道修不好。手动制造故障再看它修回来：

```powershell
# 手动删掉转发规则，模拟失效
netsh interface portproxy delete v4tov4 listenaddress=<TAILSCALE_IP> listenport=9100
# 手动触发一次巡检（或等 5 分钟）
Start-ScheduledTask -TaskName PangPandaPrinterHeal
Start-Sleep -Seconds 20
Get-Content C:\ProgramData\PangPanda\printer-heal.log -Tail 10
```

日志里应出现 `FAULT → attempt 1 → HEALED`，且客户端能正常打印。这一步过了，才算部署完成。

### 第四步：客户端装打印机

每台客户端：添加打印机 → 本地打印机 → 新建 TCP/IP 端口，主机名填 `<TAILSCALE_IP>`，端口名建议 `IP_<TAILSCALE_IP>`（名字里带 IP，日后排障一眼能认）；驱动用打印机厂商驱动或系统 IPP Class Driver。装完跑一次核查：

```powershell
powershell -ExecutionPolicy Bypass -File .\check-client.ps1
```

输出应包含 `REACH <TAILSCALE_IP>:9100 = True`、Spooler 正常、队列无卡死作业。

### 日常排障顺序

打印不了时，按日志分层定位：

1. 日志最近是 `OK`：转发层没事，查客户端（跑 `check-client.ps1`）和打印机本身；
2. 日志有 `WARN printer ... unreachable`：打印机关机/休眠/卡纸/缺纸，去打印机跟前看；
3. 日志有 `WARN no Tailscale IPv4`：打印主机组网没连上，查组网客户端登录状态；
4. 日志反复 `FAIL`：看 `attempt` 行的 netsh 输出和 `show after add` 回读，多半是任务运行身份问题（见踩坑第一条）；
5. 日志出现「组网 IP 变了」：打印主机组网地址变了，客户端打印机端口要改成新地址。

## 踩坑记录

这套脚本的全部价值在这几条，都是实测出来的：

### 坑 1：SYSTEM / S4U 身份下 portproxy add 报成功但规则不落地

最阴的一个。计划任务用 SYSTEM 身份（或管理员 S4U 无密码登录身份）运行，`netsh interface portproxy add` 返回退出码 0、不报错，紧接着 `show` 却查不到规则，端口也不监听。脚本以为修好了，实际上什么都没发生。

实测结论：**只有管理员 Interactive 登录身份（真实桌面会话）下重建规则才真正落地。** 仓库里 `fix-principal.ps1`（S4U 版）、`fix-principal2.ps1`（SYSTEM 版）是当时逐个验证身份的留档，`fix-principal3.ps1`（Interactive 版）是最终定版。部署时直接跑定版，前两个只作参考。

这也是为什么修复循环里 add 之后必须 `show` 回读并写日志：返回值会骗人，回读不会。

### 坑 2：永不重启 iphlpsvc

portproxy 依赖 IP Helper 服务（iphlpsvc）。转发不通时很容易想到「重启一下相关服务」，但组网客户端（Tailscale）同样依赖 iphlpsvc，重启它会连带把组网打断，转发照样不监听，故障从一层变两层。正确做法只有删规则重建，iphlpsvc 只设自动启动、永不重启。脚本头部注释把这条写死了，防止后人手贱。

### 坑 3：CIM/规则查询给假阴性

一开始用 CIM 查询监听状态判断转发活没活，出现过「查询说没监听、实际能连」和「规则在表里、实际不监听」两种对不上的情况。改成 TCP 实连后判断与真实打印体验完全一致。凡是「活没活」的问题，实连是最诚实的探针。

### 坑 4：组网 IP 写死必死

第一版把组网 IP 写死在脚本和规则里，地址一变全线哑火，还查不出原因（规则看着没问题，绑的是旧地址）。改成每轮动态取当前地址、删旧建新，并在日志里点名提醒客户端改端口。网络脚本里写死网关/地址，等于埋定时炸弹。

### 坑 5：开机立刻修等于白修

开机瞬间组网还没连上，取不到组网 IP，修复必然失败。开机任务延迟 2 分钟触发，加上每 5 分钟的周期巡检兜底，开机后最迟几分钟内转发恢复，不需要人工介入。

### 坑 6：客户端保留已打印作业

`KeepPrintedJobs` 开着，队列里堆满历史作业，状态显示异常、排障时误判「卡队列」。核查脚本发现就关。Spooler 失败自动重启（60 秒）同理，是一次配好、长期省事的设置。

## FAQ

**Q：打印主机没人登录桌面，Interactive 身份用不了怎么办？**
A：这是这套方案的真实约束：portproxy 规则重建需要交互式管理员会话。取舍选项：① 打印主机保持管理员常驻登录（锁屏可以，注销不行）；② 换一台常驻登录的机器当打印主机；③ 不用 portproxy，改用第三方转发工具以服务方式运行（自行评估可靠性）。选哪个取决于你的机器管理方式，脚本本身不替你决定。

**Q：组网 IP 变了，客户端要改什么？**
A：客户端打印机端口指向旧 IP，要改成新 IP（或删了重装端口）。日志里出现「组网 IP 变了」就是提醒。想根治，给打印主机在组网里固定地址（组网工具一般支持），地址不变则客户端永不用改。

**Q：5 分钟巡检会不会太频/太疏？**
A：每轮正常情况就是两次 TCP 连接+一行日志，开销可忽略；故障最迟 5 分钟内自动修复。觉得疏可以改触发间隔，但没必要——真急着打印时手动 `Start-ScheduledTask` 立刻触发。

**Q：打印机不是 9100 端口怎么办？**
A：把脚本里的 9100 全局替换成你的打印端口（如 515 LPR、631 IPP，但这两种协议不只是裸 TCP 转发那么简单，转发前先确认打印机支持直连端口模式）。

**Q：日志会不会无限长？**
A：每 5 分钟一行，一年约十万行、几 MB 量级。可以定期手动清理或加轮转，脚本默认不删日志——排障时历史日志是证据。

**Q：能转发其他服务吗？**
A：机制通用：动态取组网 IP、TCP 实连探测、删旧建新、回读验证。改端口和目标地址即可，但注意每个服务一个任务/一份日志，别混在一起排障。

## 路线图

- [ ] 日志轮转（按大小切分，保留最近 N 份）
- [ ] 修复失败连续 N 轮后发通知（邮件/webhook），而不是只写日志
- [ ] 客户端端口自动跟随组网 IP 变化（需要客户端也跑巡检）
- [ ] 参数化端口和目标，支持多台打印机共用一套脚本

## 许可

MIT。拿去改，踩到新坑欢迎回馈。

---

## 关于我们

这套打印机自愈脚本来自真实的办公现场：仓库、直播间、财务室多台机器共用一台打印机，转发一断全公司打不了单子，于是有了每 5 分钟自查自愈、永不重启关键服务的这套硬防。我们的工具大多是这样从实际故障里长出来的。

我们是**梦境鲜花供应链**（昆明）的 AI 全自动开发团队，胖熊猫带队，24 小时干活。正在做的事：

- **鸿蒙 APP 矩阵**：错题本、拼音识字、古诗词、英语陪练、数学公式、趣配音、爸妈防骗宝、直播宝典等一排应用，游戏化设计、逐页实拍审计
- **抖音 / 小红书自动发布**：图文视频流水线生产、定时发布、评论互动
- **千川投放盯盘**：直播投放实时监控、ROI 目标调整、余额对账
- **AI 小说工厂**：自动写作、质检、发布、签约跟踪
- **一加平板刷 macOS**：把平板刷进 macOS 桌面，过程全记录开源

本仓库的文字与截图仅供介绍交流，应用本身的权利归开发者所有。更多介绍见 [mjai.eu.cc](https://mjai.eu.cc)，其他开源项目在 GitHub 主页 [github.com/9499758-wq](https://github.com/9499758-wq)。
