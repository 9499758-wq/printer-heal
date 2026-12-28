# printer-heal

Windows 打印机端口转发自愈脚本：局域网隔离环境下，打印主机用 netsh portproxy 把 9100 转发给打印机，转发规则会莫名丢失，本脚本每 5 分钟巡检、自动重建。

## 经验
- 计划任务必须用 Interactive 登录身份跑，SYSTEM/S4U 身份下 portproxy add 报成功但规则不落地
- 动态取当前 Tailscale IP，不写死地址，变了自动删旧建新
- 永不重启 iphlpsvc（Tailscale 依赖它）
- TCP 实连验证监听与打印机可达，最多重试 6 次

把脚本里的 `<TAILSCALE_IP>`、`<PRINTER_IP>` 换成你的地址，跑 install-tasks.ps1 注册计划任务。
