# Glaze

家族入口：用 `{skills_root}/tlai-product/SKILL.md` 定位当前任务规则；家族交付标准、文档语言政策与产品组合决策见产品总仓 `turlamai.github.io` 的 `docs/PRODUCT-STANDARD.md`、`docs/DOCUMENTATION-LANGUAGES.md`、`PORTFOLIO.md`。本文件只回答「去哪找」和「什么不能碰」。

## 定位

Glaze 是只面向桌面的 Racket 应用框架（Tauri-like）：Racket 写业务逻辑与本地 API，HTML/CSS/JS 写界面，界面运行在真正的原生桌面窗口里（Windows WebView2、macOS WKWebView、Linux WebKitGTK），平台层用纯 Racket FFI，不要求用户安装 C/C++ 编译器。它以现有 LICENSE 开源，不是产品付费墙或定价权威。

## 源码地图

- `glaze/app.rkt` — 默认应用入口 `run-app`（起 server → 开 Native WebView → 阻塞到关窗 → 停 server）
- `glaze/native-transport.rkt`、`glaze/private/bridge-dispatch.rkt` — GLZ1 原生传输与桥分发
- `glaze/webview/` — 公开层 `main.rkt`、启动反馈与三平台后端；`glaze/tray/`、`glaze/sys/` — 可选能力
- `glaze/server.rkt`、`api.rkt`、`api-macros.rkt`、`events.rkt` — 本地 HTTP 适配层、路由声明、SSE
- `glaze/build.rkt`、`update.rkt`、`dialogs.rkt`、`deeplink.rkt`、`autolaunch.rkt` — 打包、更新与系统集成
- `glaze-cli/` — `raco glaze` 分发表与各命令实现；`glaze-doc/` — Scribble API 手册
- `glaze-test/` — 单元、契约与真窗口 e2e；`examples/`、`scripts/` — 示例与 e2e 脚本
- 根 `info.rkt` 是 `collection 'multi` 包；`scribblings`、`raco-commands` 放在对应 collection 的 `info.rkt`

## 必须通过的验证

```sh
raco pkg install --auto --no-docs --link "$PWD"   # 首次
raco make glaze/main.rkt glaze-cli/cli.rkt
raco test glaze-test/
```

改动 WebView / tray / 平台 FFI 后，三平台 CI 的真窗口 e2e 必须全绿；改动 CLI scaffold / build 后，三平台 package job 的 `raco glaze init sampleapp` + build 必须全绿；公共 API 变更同步 `glaze-test/public-api-test.rkt`、`docs/api-stability.md` 与 `CHANGELOG.md`。

## 本仓不变式

- 主应用界面 = Native WebView；WebView 起不来就明确失败并给出安装指引，先停 server 再抛真实异常。禁止浏览器 fallback、`#:fallback-browser?`、browser-only `dev`/`serve`（`docs/gui-first.md`，`glaze-test/gui-first-test.rkt` 守护）。
- 永不引入移动端构建目标、移动运行时适配器或仅为移动端兼容的抽象（`docs/architecture.md#product-and-trust-boundary`）。
- 不拥有 entitlement、trial、activation、seat、subscription、payment、checkout、account；签名权益归 Permit，在线商业编排归 Commerce，二者由产品组合，永远不是 Glaze 的依赖，不重新加入 `glaze/license`、授权 CLI、支付 route。
- 缺失的原生依赖是可降级能力（`supported?` 为 `#f` 并给出原因），不是启动崩溃；tray/sys 允许降级到 stub，主 WebView 必须成功。
- 更新制品签名、OS 代码签名、Permit 凭证签名与 Commerce secrets 是不同信任域，分钥分轮换。
- 本地 server 只绑 loopback 并按 `docs/platform-pitfalls.md`「Local HTTP adapter hardening」执行 token、Host 与 capability 检查。
- 打包、签名、更新校验失败不能假装成功；`verify-file-sha256` 返回 `#f` 不是通过。
- 文档、示例、CLI scaffold 与真实运行行为保持一致；不能通过修改快照掩盖公共 API 的意外扩张。
- 仓库状态是 agent 间交接：一次只实现 `docs/1.0-plan.md` 中一个有边界的 slice，完成后更新证据与「Next implementation handoff」。

## 家族契约

- 依赖图、职责路由、发布顺序与信任边界以 Keel 的 [`docs/family-architecture.md`](https://github.com/turlamai-labs/keel/blob/main/docs/family-architecture.md) 为准；实现队列只由 `docs/1.0-plan.md` 管理，不复制到家族文档。
- Glaze 与 Rivet 共享契约包 `keel`，二者互不依赖。家族包只经 catalog 发布包消费，禁止 vendor 或手抄；每个家族依赖的 `#:version` 下限 = 本仓测试套件实际覆盖的最低版本，抬下限与对应 CHANGELOG 条目同一次落地。每周 `family-compat.yml` 升家族包并跑全量测试，红了先修绿 `main`。
- 权益契约真源：Permit [`docs/framework-integration.md`](https://github.com/turlamai-labs/permit/blob/main/docs/framework-integration.md)。

## 当前决策

- 当前阶段、退出条件与下一项 handoff：`docs/1.0-plan.md`；单 slice 的所有权与验证阶梯：`docs/agent-handoff.md`。被取代的决策只留在 issue。
- 架构 `docs/architecture.md` · 原生宿主踩坑与打包规则 `docs/platform-pitfalls.md` · API 稳定性 `docs/api-stability.md` · 发布 `docs/RELEASING.md`、`docs/release-and-updates.md` · 文档总图 `docs/README.md`。
- 公开文档英文默认，README / getting started 等用户路径提供完整中文对照并互链；技术参考保持单一英文真源。
