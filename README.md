# dsh-status-hud

一个 [DeepSeek Harness](https://github.com/deepseek-ai)（DSH）插件：把「正在跑」和「刚跑完还没看」的会话放进一个**独立于 DSH 界面的桌面悬浮窗**。

不是页面角落的浮层——悬浮窗是一个单独的原生 Windows 窗口，可以放在任何位置、始终置顶、在 DSH 最小化以后仍然可见。

![悬浮窗预览](docs/preview.png)

## 它显示什么

只列两类会话，语义和 DSH 侧栏的提醒一致：

1. **进行中**：正在思考、调用工具、等待审批／回答的会话（蓝点，等待确认是橙点）；
2. **完成但还没有点开查看**：就是侧栏里前面带**小绿点**的那种会话（绿点）。

空闲的、已读的、子代理会话不会出现。点悬浮窗里的一行，会在 DSH 中打开那个会话，同时清掉它的未读小绿点。

## 悬浮窗

- 无边框、圆角、半透明卡片，深色／浅色／跟随系统；
- 默认右上角出现，拖标题区移动，位置自动记住（换显示器、改分辨率后会自动拉回屏内）；
- 「始终置顶」可关；
- 「—」收成一个 52×52 的小圆点，点圆点任意位置展开；
- 「↻」（右上角，唯一的按钮）：重新启动悬浮窗 + 刷新 DSH 页面。显示器插拔后卡片卡住、或刚更新过插件，点它一次即可；
- **左键点一行**：在 DSH 中打开该会话；
- **右键点「已完成，待查看」的行**：直接清掉它的未读小绿点，不切换当前会话；
- 点击悬浮窗不会把键盘焦点抢走（窗口不激活）；左键打开会话时 DSH 才会切到前台，且不会改变它原来的最大化状态；
- 标题右边的数字是列出的会话数；
- 列表超过 8 行后滚动，右侧是细滚动条，底部一行渐隐提示还有内容；
- 每 0.9 秒同步一次；DSH 退出约 10 秒后窗口自行关闭；
- 窗口进程意外退出会自动重启（最多 6 次，间隔 2/4/8/16/30 秒），会话式、长时间使用不会「自己不见了」。
- DSH 不在前台时完成的会话，即使当时正好开着（DSH 默认可视为已读），也会留在列表里等你处理：回到 DSH 只是把窗口切到前台，不算已读；真正切到别的会话、在 HUD 里点开它，或右键标记已读，才会消失（0.2.6 起；Web 版按标签页焦点判断，行为一致）。

| 浅色 | 收起 | 长列表 |
| :---: | :---: | :---: |
| ![浅色](docs/preview-light.png) | ![收起](docs/preview-collapsed.png) | ![长列表](docs/preview-scroll.png) |

## 安装

```bash
# 打包（仓库里没有构建步骤，直接 pack）
npm install
npm pack

# 装进 desktop profile
dsh plugin --profile desktop add ./dsh-status-hud-0.2.14.tgz
```

然后在 DSH 的「设置 → 插件」里启用 `dsh-status-hud`（等价于在 profile 的 `cordis.patch.yml` 里插入）：

```yaml
- insert:
    - id: dsh-status-hud
      name: dsh-status-hud
      config:
        enabled: true
        showWindow: true
        alwaysOnTop: true
        theme: auto
        position: top-right
```

## 设置

| 设置 | 默认 | 说明 |
| --- | --- | --- |
| 启用悬浮窗 | 开 | 总开关；关闭后不收集数据，也不创建窗口 |
| 显示悬浮窗 | 开 | 单独控制窗口是否在运行（关掉只是隐藏，不丢状态） |
| 始终置顶 | 开 | 让窗口浮在其他窗口之上 |
| 外观 | 跟随系统 | 跟随系统／深色／浅色 |
| 初始位置 | 右上 | 第一次出现的位置；拖动过以后以记住的位置为准 |

设置改动实时生效：窗口每 0.9 秒轮询一次 Host 状态，外观与置顶会即时应用。

## 工作原理

- **Web 客户端半**（`lib/client.js`）：读 `ctx.sessions.list` 与 `ctx.uiSession.sessionStatus`，挑出 `running` 和 `completionUnread` 的会话，POST 给 Host；同时订阅 Host 的 SSE 事件：`open` 用 `ctx.uiWorkspace.openSession()` 打开会话，`dismiss` 直接清掉该会话的未读提醒（绿点是 ui-session 服务的私有集合，公开 API 只有在会话成为主视图时才会清它，所以这里直接删集合并重发状态）。快照只在内容变化时上报，另有 15 秒心跳。
- **Host 半**（`src/plugin.js`）：保存快照，对外提供 `/state` 供悬浮窗轮询、`/open` 接收点击，并负责拉起／结束 PowerShell 窗口进程。
- **悬浮窗**（`lib/hud-window.ps1`）：Windows PowerShell 5.1 + WPF 原生窗口，独立进程；不截屏、不注入 DSH 页面，只读一个本机 HTTP 接口。

接口（全部只接受本机回环请求）：

| 路径 | 方法 | 用途 |
| --- | --- | --- |
| `/plugins/dsh-status-hud/config` | GET / PATCH | 读写设置 |
| `/plugins/dsh-status-hud/state` | GET | 悬浮窗轮询的完整状态 |
| `/plugins/dsh-status-hud/snapshot` | POST | Web 客户端上报会话快照 |
| `/plugins/dsh-status-hud/open` | POST | 悬浮窗请求打开会话 |
| `/plugins/dsh-status-hud/dismiss` | POST | 悬浮窗请求清除某会话的未读提醒（不切换视图） |
| `/plugins/dsh-status-hud/events` | GET | SSE：`open` / `config` |
| `/plugins/dsh-status-hud/window` | GET / POST | 窗口状态、打开／隐藏／重启 |

## 开发

```bash
git clone git@github.com:CuSO4Gem/dsh-status-hud.git
cd dsh-status-hud
npm install
npm pack                                  # 产出 dsh-status-hud-0.2.14.tgz
node test/client-reminder.cjs            # 后台完成提醒的行为测试（stub 服务，无需 DSH）
dsh plugin --profile desktop add ./dsh-status-hud-0.2.14.tgz
```

改了代码要重新 `npm pack` 再安装，profile 里指向的是 tgz。

两个容易踩的坑：

- `lib/hud-window.ps1` 由 Windows PowerShell 5.1 执行，含中文，必须保存成 **UTF-8 with BOM**，否则中文会乱码、脚本直接报错；换行 LF/CRLF 都行。
- 窗口是独立进程，跟 DSH 主窗口没有关系；它只认 `-BaseUrl` 指向的 Host 端口。单独调试：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File lib\hud-window.ps1 `
  -BaseUrl http://127.0.0.1:<port> -Theme dark -Position top-left
```

## 排查

窗口日志：`%USERPROFILE%\.dsh\status-hud\window.log`。常见情况：

- 日志里连续出现 `poll failed`：Host 没起来或端口变了，窗口会在约 10 秒后自己退出；
- 窗口不出现：看设置卡里的「窗口状态」，或点「重启窗口」；
- 想恢复默认位置：删掉 `%USERPROFILE%\.dsh\status-hud\window.json`；
- 窗口「自己不见了」：0.2.3 起进程意外退出会被 Host 自动重启（DSH 日志里会出现 `悬浮窗意外退出…秒后重启`），连续失败 6 次才停手；停手后在设置卡里点「打开窗口」即可再试；
- 窗口还在、却看不见：0.2.4/0.2.5 起每约 4.5 秒自检置顶状态：会被隐藏的顶层辅助窗口（输入法、硬件监视器之类）骗过去，0.2.5 改成沿 z 序整条链往上找，只要有可见的普通窗口压住卡片就重新置顶，日志写 `topmost re-asserted`（同一分钟内只记一次）；
- 崩溃现场：`window.log` 里出现 `dispatcher exception:` / `unhandled exception:` 说明是异常退出，`process exiting` 说明进程被外部结束（例如 DSH 重启或插件重载）；
- DSH 0.3 的客户端服务要按名字声明 inject（例如 `uiSession.sessionStatus`），否则读取服务属性会抛 `cannot get property ... without inject`；0.2.14 已按 0.3 声明。
- DSH 0.3 起 Web 服务器的路由默认要求登录身份，独立进程的悬浮窗没有 Peer；本插件把自己的路由声明为 `anonymous`，仍由 `isLocalRequest` 只放行回环与本机桥接请求（0.2.11 起）。升级 DSH 后如果悬浮窗起不来、日志里是 `poll failed: (401)`，装 0.2.11 并重启一次 DSH 即可。- 改过 `lib/hud-window.ps1` 再打包：`npm pack` 会自动补回 UTF-8 BOM。PowerShell 5.1 读无 BOM 的脚本会按 ANSI 解码，中文全变乱码、窗口直接起不来。

## 许可

MIT。见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。

## English

A DeepSeek Harness plugin that shows running sessions and finished-but-unread ones (the green-dot entries in DSH's sidebar) in a standalone, always-on-top Windows floating window — independent of the DSH UI, so it stays visible while DSH is minimised or behind other windows.

Clicking a row opens that session in DSH and clears its unread dot. The window is a separate PowerShell/WPF process that polls a loopback-only HTTP endpoint on the plugin host; it never screenshots the desktop or injects into the DSH page.
