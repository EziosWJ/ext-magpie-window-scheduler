<div align="center">
  <img src="web/icon.svg" width="96" height="96" alt="Codex 5 小时窗口图标">
  <h1>Codex 5 小时窗口</h1>
  <p><strong>为 Codex 额度窗口安排每周计划，并验证预热结果。</strong></p>
  <p>一款 Extension Host 插件：通过本机 Magpie 网关检查 Codex 账号的 5 小时额度窗口，在窗口空闲时发送一次固定预热请求。</p>
  <p>
    <a href="https://github.com/EziosWJ/ext-magpie-window-scheduler/releases/tag/v0.1"><img src="https://img.shields.io/badge/version-v0.1-blue" alt="版本 v0.1"></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT 许可证"></a>
    <a href="https://github.com/EziosWJ/Extension-Host"><img src="https://img.shields.io/badge/Extension_Host-%3E%3D0.1.0-5A6CF3" alt="Extension Host 版本 &gt;= 0.1.0"></a>
    <a href="https://github.com/EziosWJ/ext-magpie-window-scheduler/releases"><img src="https://img.shields.io/badge/platform-Linux-FCC624?logo=linux&amp;logoColor=black" alt="Linux"></a>
  </p>
  <p><a href="README.md">English</a> · 简体中文</p>
</div>

![Codex 5 小时窗口概览](docs/screenshots/overview.png)

Codex 5 小时窗口是一个基于 Lua + Web 的 Extension Host 插件。每个 Codex 账号可以配置每周和一次性计划。触发时插件先读取该账号的 5 小时额度窗口，若窗口空闲，就发送一次固定的 `codex/gpt-6-luna` 预热请求，然后再次读取额度，确认新的 5 小时窗口是否真正开始。任务与运行记录保存在插件自己的 SQLite 数据库中。

## 功能

- **按账号的每周计划**：为每个 Codex 账号创建多个宿主本地时间，并分别启用。
- **一次性计划**：选择宿主本地日期和时间，等待期间可改期或取消，已结束的任务归入默认折叠的区域。
- **立即执行**：每周任务可手动触发同一套检查与预热流程，已停用的每周任务也可执行。
- **额度检查与发送后确认**：发送前后各读取一次 5 小时窗口；发送后的结果为「新窗口已确认」「已发送，窗口待确认」「发送结果未知」，发送前也可能因窗口仍在运行而跳过或直接失败。
- **账号级防重叠**：执行中的任务和同一分钟内的触发会被拒绝或记录为重叠，避免同一账号并发预热。
- **持久历史**：任务与运行记录保存在 SQLite，包含触发来源、HTTP 状态、Token 用量、重置时间和推算的窗口开始时间。
- **连接检查**：只读取 Codex 账号与 5 小时 / 7 天额度窗口，不发送对话。

## 前置要求

- Linux 主机，运行 Extension Host `>= 0.1.0`（独立 `ext` 或 GoDesk）。
- 主机安装 `curl >= 8.3`。插件使用 `--variable` 与 `--expand-header`，避免 API 密钥出现在进程参数中。
- 本机 Magpie 网关（默认 `http://127.0.0.1:3425`），且至少有一个已启用的 Codex 账号和可读的额度卡。
- Magpie 与 Extension Host 运行在同一台机器。插件在 Lua 后端调用 Magpie，浏览器只连接 Extension Host。

## 安装与使用

1. 从 [Releases](https://github.com/EziosWJ/ext-magpie-window-scheduler/releases) 下载 `de.jianwang.magpie-window-scheduler-0.1.0.zip`，或在源码目录执行 `ext pkg` 生成到 `dist/`。
2. 在 GoDesk 的「扩展」页或 `ext` 管理页（`/host/`）安装 ZIP，然后启用并启动插件。
3. 在扩展配置中填写 `magpieUrl` 与 `magpieKey`；默认地址为本机网关 `http://127.0.0.1:3425`。
4. 打开插件，进入「账号」，点击「检查连接」，确认目标 Codex 账号及其 5 小时 / 7 天窗口。
5. 进入「定时任务」并选择账号。选择「每周重复」时，填写宿主时间和重复日期，按需启用。选择「仅一次」时，填写宿主本地日期和时间，最早可选下一分钟，然后点击「创建并启用」。

计划时间到点时宿主处于停机状态，或调度回调晚于计划分钟，一次性任务会标记为「已错过」。重启后会恢复已启用的每周任务和未来的一次性任务。中断的运行会按所处阶段标记为已取消、「已发送，窗口待确认」或「发送结果未知」。删除任务后仍可查询运行记录。

## 配置

| 配置项 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `magpieUrl` | string | `http://127.0.0.1:3425` | Magpie 网关的基础地址，末尾的 `/v1` 会被去掉。仅 `127.0.0.1`、`localhost`、`[::1]` 允许明文 HTTP，其他主机必须使用 HTTPS。 |
| `magpieKey` | string（密文） | — | 网关的 Bearer 令牌，不能为空，且不能包含空白或控制字符，以密文保存。 |

两个字段的英文标签与说明写在 `manifest.json` 中，简体中文翻译位于 `locales["zh-CN"]`。

## 触发与窗口确认逻辑

1. **发送前读取**：到点或点击「立即执行」时，插件读取 `/v1/magpie/quotas`，必要时通过 `/v1/magpie/quotas/refresh` 刷新一次。读数必须足够新（不超过 90 秒），只匹配一张 Codex 订阅额度卡和一个 5 小时窗口，且不能处于错误、延迟或缓存（`asOf`）状态。
2. **判断窗口**：剩余额度低于 100% 表示窗口仍在运行，跳过本次；恰好 100%（已用 0）按空闲处理并继续。读数过期、额度卡重名或缺少窗口都会阻止发送。
3. **发送预热**：通过 `X-Magpie-Account` 锁定账号，使用唯一的 `X-Magpie-Session`，向 `/v1/chat/completions` 发送 `model: codex/gpt-6-luna`、`reasoning_effort: low` 和固定消息「只回复 OK」，超时 35 秒。
4. **发送后确认**：再次读取额度。发送后观察到 5 小时额度开始消耗，记录为「新窗口已确认」；若重置时间与本次发送时段吻合，同时展示推算的窗口开始时间。额度尚未更新时保留「已发送，窗口待确认」。超时、传输错误、格式异常的 2xx 响应、HTTP 408 与 5xx 记录为「发送结果未知」。
5. **串行执行**：账号级内存锁与同分钟数据库检查共同防止重叠。定时任务重叠会记录并跳过，手动执行返回冲突。编辑任务或修改网关配置会取消执行中的检查。其他客户端也可能使用同一账号，因此插件只依据可读到的额度状态作判断。

## 开发与验证

构建需要 Go 与 [Extension Host](https://github.com/EziosWJ/Extension-Host) 源码以使用 `ext`；Lua 回归用例需要 Lua 5.1。

```sh
ext dev                 # 在本地开发宿主中运行插件
ext validate --strict . # 校验市场元数据与包结构
ext pkg                 # 生成 dist/de.jianwang.magpie-window-scheduler-0.1.0.zip
lua tests/window.lua    # 额度窗口分类回归用例
```

前端为无构建步骤的原生 HTML、CSS 与 JavaScript：嵌入宿主时跟随宿主主题，独立打开时跟随系统配色。

## 许可证

[MIT](LICENSE)。
