# AI 快速接手入口

“猛人快传”是基于 Flutter 的 **Android + Windows** 传输工具：局域网优先高速直传文字、图片、视频、语音与大文件，可选接入自建 `wss://` VPS 进行端到端加密（E2EE）公网传输。

## 必读顺序

1. `AGENTS.md`（产品边界、架构红线、更新与构建规范）
2. `CHANGELOG.md`（版本演进记录）
3. `docs/architecture.md`（系统架构）

> 历史交接与旧发布说明已归档至 `docs/archive/`（仅追溯历史现场时按需单篇查阅，勿全量通读）。机器可检硬约束由 `app/test/engineering_invariants_test.dart` 自动守门。

## 当前状态（`v1.13.0+49`）

- 协议与端口：配对协议 `v2`，公网协议 `v3`，UDP 发现 `53317`，TCP/HTTP/WS `53318`。
- 核心能力：全天候秒连（历史地址记忆 + `/v1/ping` 探活 + `/24` 换 IP 自愈 + 直连→配对→公网→离线排队无缝降级）、类微信好友随时可发、离线双档语音识别（Qwen3-ASR 0.6B 热词 + SenseVoice Small，支持 Windows 跨软件只读共用）、电脑独立进程看图与内置图片编辑、UI 热路径零同步磁盘 I/O（`LocalFileProbeCache`）、GitHub Release 一键校验更新（含 Windows `.mrcupdate` 精简包）。

## 常用入口

- 主协调：`app/lib/src/app.dart`（含 `part 'app_remote_transfer.dart'`）
- 聊天与文件探测：`app/lib/src/chat/chat_page.dart`（含 `part 'chat_page_widgets.dart'`）、`local_file_probe_cache.dart`
- 发现/配对/传输：`app/lib/src/discovery/`、`pairing/`、`transfer/`
- 语音与更新：`app/lib/src/voice/`、`update/`
- 原生层：`app/windows/runner/`（纯 ASCII）、`app/android/`
- 公网与服务端：`packages/remote_protocol/`、`relay_server/`
- 测试套件：`app/test/`（含 `engineering_invariants_test.dart`）

## 安全底线

严禁提交或删除 `private-signing/debug.keystore`，严禁提交真实 VPS 域名/令牌/口令。构建走 `.\scripts\flutter.ps1`，清缓存走 `.\scripts\clean_dev_cache.ps1`。
