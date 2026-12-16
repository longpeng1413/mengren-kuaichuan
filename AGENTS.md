# 猛人快传项目代理说明

修改代码前按序阅读：`AI_HANDOFF.md` → `CHANGELOG.md` → 相关源码与 `app/test/engineering_invariants_test.dart`（机器可检硬约束由该测试自动守门；历史交接归档于 `docs/archive/`，勿全量加载）。

## 产品边界与基线

- **平台与边界**：仅 Android + Windows。局域网优先高速直传，可选接入用户自建 `wss://` E2EE VPS；无 S3、公共账号、公共中转或剪贴板同步。保留文字、链接、图片、视频、语音、大文件、二维码配对、自动发现、诊断日志及收发随时停止清理能力。
- **当前基线**：`1.13.0+49`；配对协议 `protocolVersion = 2`；公网协议 `protocolVersion = 3`（须收到接收端解密处理确认才算送达）；UDP `53317`，TCP/HTTP/WS `53318`；互传设备协议版本须一致。
- **安全与保活**：明确显示实际传输路线，局域网优先；公网单文件上限 **200 MiB**，仅接受 `wss://`；家庭加密口令不发 VPS、不写普通 `SharedPreferences`；严禁提交或破坏 `private-signing/debug.keystore`。Windows 隐藏到托盘后必须保持 UDP 监听、公告、新设备发现与单播保活，禁止套用 Android 后台暂停策略。

## 接收、可信设备与离线排队

- **可信与确认**：自动接收策略（`AutoAcceptMode`）由接收端本地决定。可信设备仅由用户主动操作加入（发送、配对、手动接收），绝不因收到消息自动加入。
- **手机后台接收**：默认关闭、随时可关；仅前台服务启动成功才在后台维持局域网发现（防丢组播锁致 socket 重启循环）；`START_NOT_STICKY` 不自启，Activity 结束即停服务。厂商后台冻结通过「系统后台设置」引导放行，新增入口同步加 Manifest `<queries>`。
- **离线排队**：仅当 `TransferException.unreachable` 且 **0 字节发出**时才入队（拒绝、取消、中途断线绝不入队）。排队项即聊天消息，上限 100 条、7 天过期，且在聊天历史 1000 条裁剪时受保护不丢失。

## 自动更新与本机目录保护

- **源与附件名**：只读 `longpeng1413/mengren-kuaichuan` 的 `releases/latest` 正式标签 `vX.Y.Z`（语音模型页 `asr-model-*` 必须保持预发布非最新）。标准附件名：`mengren-kuaichuan-android-vX.Y.Z.apk`、`mengren-kuaichuan-windows-x64-vX.Y.Z.zip`、`SHA256SUMS-vX.Y.Z.txt`（每平台仅一个完整包；Windows 可附 `mengren-kuaichuan-windows-x64-v目标版本-from-v基础版本.mrcupdate` 精简包，由 `scripts/package_windows_delta.ps1` 生成）。
- **Windows 包与脚本**：便携包 ZIP 根目录直含 `猛人快传.exe`、`data/app.so` 与 3 个 VC++ DLL。替换脚本纯 ASCII，**严禁**用 `ProcessStartMode.detached` 启动（PowerShell 5.1 无控制台会秒退），保持 `Start-Process` 中转 + 启动标记。不擅改 `update_cache` 清理逻辑，不上传用户数据。
- **`dist\猛人快传` 保护**：本机常用程序固定在 `dist\猛人快传`（无版本号，绑定桌面快捷方式与防火墙路径规则），只原地覆盖或软件内一键升级，**严禁删除 `dist\猛人快传`**。

## 开发硬规范

- **构建包装**：路径含中文，统一用 `.\scripts\flutter.ps1`（自动映射 `L:`，需开启系统开发人员模式）。勿把 `dist` 当源码，勿删聊天历史或用户文件。
- **原生与看图子进程**：`app/windows/runner/` 开启 `/W4 /WX` 无 `/utf-8`，`.cpp`/`.h` 须纯 ASCII（中文用 `\uXXXX`）；`Runner.rc` 的 `CompanyName` (`com.personal.lantransfer`) 与 `ProductName` (`lan_transfer`) 决定存储目录身份，不可更改。`--image-viewer` 子进程跳过单实例、标题不以 `猛人快传 v` 开头、不记尺寸、不启网络/托盘/日志，经标准流 `MRKC:` JSON 通信；编辑与粘贴/转发临时文件仅放 `OutgoingCache`，原图不改。
- **语音、包体积与热路径**：录音及临时文件须 `.wav` 结尾（防 `0xC00D36D5`），改录音需真机验证；Android `build.gradle.kts` 排除 `lib/x86/**` 与 `lib/x86_64/**`，内部组件显式 `exported="false"`；UI 热路径（`chat/`、`ui/`、`image_edit/`）禁用 `existsSync`/`lengthSync`，统一走 `LocalFileProbeCache`。新图标空白时清 `app/.dart_tool/flutter_build` 与 `app/build/flutter_assets` 重编。
- **受保护文档**：`docs/architecture.md`、`docs/自建VPS中转指南-v1.7.2.md`、`docs/猛人快传-安装测试说明.txt`、`docs/公网远程功能设计-v1.7.0.md`、`docs/开发资料包说明.txt` 被代码或打包脚本引用，严禁移走。

## 验证、发版同步与缓存清理

```powershell
.\scripts\flutter.ps1 analyze
.\scripts\flutter.ps1 test
.\scripts\flutter.ps1 build apk --release
.\scripts\flutter.ps1 build windows --release
```

- 改公网协议或中转服务时，在 `packages/remote_protocol` 与 `relay_server` 跑 `dart analyze` 和 `dart test`。发版前核验 APK 签名/Manifest、Windows 单实例、TCP 53318 监听及 ZIP 完整性。
- **发版同步位置**：`app/pubspec.yaml`、`app/lib/src/app_version.dart`、`app/windows/runner/main.cpp`、`CHANGELOG.md`、`docs/猛人快传-vX.Y.Z-安装与测试说明.md`。
- **缓存清理**：统一用 `.\scripts\clean_dev_cache.ps1`（`-Mode Report` 查看、默认定量清理、发布并完成本机升级后跑 `-Mode AfterRelease` 释放约 6–7 GB）；**严禁**手动 `Remove-Item -Recurse` 含符号链接的 `ephemeral`/`build`（防误删 `.tools\pub-cache`）。
