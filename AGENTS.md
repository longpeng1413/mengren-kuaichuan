# 猛人快传项目代理说明

本文件适用于整个项目。任何编程 AI 或自动化代理在修改代码前，必须按顺序完整阅读：

1. `AI_HANDOFF.md`
2. `docs/开发交接说明-v1.12.1.md`、`docs/开发交接说明-v1.12.0.md`、`docs/开发交接说明-v1.11.0.md`、`docs/开发交接说明-v1.10.0.md`、`docs/开发交接说明-v1.9.0.md`、`docs/开发交接说明-v1.8.1.md`、`docs/开发交接说明-v1.8.0.md`，再读 `docs/开发交接说明-v1.7.8.md`、`docs/开发交接说明-v1.7.7.md`（v1.7.5 文档保留为历史资料）
3. `CHANGELOG.md`
4. 与任务相关的源文件和测试

## 产品边界

- 目标平台只有 Android 和 Windows。
- v1.7.0 在保留纯局域网能力的同时允许接入用户自有 VPS，但不引入 S3、公共账号系统或剪贴板同步。
- 必须保留文字、链接、图片、视频、大文件、二维码配对、自动发现、诊断日志和发送取消能力。
- 不能破坏 Android 已安装版本的升级签名。

## 当前基线

- 当前双端正式版：`1.12.8+48`（2026-12-16），离线语音识别升级接入 Qwen3-ASR 0.6B int8 高精度热词模型（与 SenseVoice Small 双档可选），支持 Windows 跨软件只读复用模型与猛人输入法词库热词注入、国内镜像测速续传与反回声拦截。
- 上一个 Android 正式版：`1.12.7+47`（2026-12-09），手机聊天拍摄支持前后摄像头切换。Windows 上一个正式包为 `1.12.6+46`。
- v1.12.6+46（2026-12-08，手机和电脑）：Windows 更新器支持匹配基础版本的精简包，Android 随版提供正式 APK。见 `docs/开发交接说明-v1.12.1.md` 的 v1.12.6 更新说明。
- 上一个正式版：`1.12.5+45` / `v1.12.5`（2026-12-08，手机和电脑）：Android 聊天栏「＋」可发送附件或拍摄，Windows 二维码优先选择物理局域网地址。
- 上一个正式版：`1.12.4+44` / `v1.12.4`（2026-12-02，手机和电脑）：记住设备最后一个局域网地址，点发送时先尝试直连；公告增加单播保活。见 `docs/开发交接说明-v1.12.1.md` 的「v1.12.4 补丁」。
- 上一个正式版：`1.12.3+43` / `v1.12.3`（2026-12-01 发布）：只换图标，中间的「猛」字换成同风格的红宝石「龙」字（源图和生成脚本在 `design/icon/`）。见 `docs/开发交接说明-v1.12.1.md` 的「v1.12.3 补丁」。
- 上一个正式版：`1.12.2+42` / `v1.12.2`（2026-12-01 发布，手机和电脑都发布）：聊天时间改按 UTC 保存，电脑换时区后旧消息不会再跳到对话最新（`chat/chat_message.dart`）；同时包含 v1.12.1 的聊天倒序、打开停在最新、未读提示、被清理文件灰色「已清理」。见 `docs/开发交接说明-v1.12.1.md` 的「v1.12.2 补丁」。
- 更早的正式版：`1.12.1+41` / `v1.12.1`（2026-12-01 发布）：聊天列表倒序、打开对话直接停在最新消息，未读消息用「N 条新消息」标记，被清理的接收文件改成灰色「已清理」（`chat/chat_page.dart`、`chat/chat_read_store.dart`）。见 `docs/开发交接说明-v1.12.1.md`。
- 更早的正式版：`1.12.0+40` / `v1.12.0`（2026-11-11 发布，手机和电脑都发布）：电脑图片在单独的「图片查看」窗口打开（`image_view/`，同一程序带 `--image-viewer` 再启动）、手机单击关闭预览、图片编辑（`image_edit/`）。见 `docs/开发交接说明-v1.12.0.md`。
- 更早的正式版：`1.11.3+39` / `v1.11.3`（2026-11-11 发布，手机和电脑都发布）：图片在软件内预览（`chat/image_viewer.dart`，同一时间只开一个）、设置页版本信息移到最上面。见 `docs/开发交接说明-v1.11.0.md` 的「v1.11.3 补丁」。
- 更早的正式版：`1.11.2+38` / `v1.11.2`（2026-11-09 发布，手机和电脑都发布）：语音录完自动调整音量（`voice/voice_level.dart`，平均 -20 dBFS、峰值 ≤ -1 dBFS、最多 +24 dB）。见 `docs/开发交接说明-v1.11.0.md` 的「v1.11.2 补丁」。
- 更早的正式版：`1.11.1+37` / `v1.11.1`（2026-11-09 发布，**只发布了 Windows 包**）：修复电脑端无法录语音（录音中文件名必须以 `.wav` 结尾，Windows 按扩展名选格式）。见 `docs/开发交接说明-v1.11.0.md` 的「v1.11.1 补丁」。
- 更早的正式版：`1.11.0+36` / `v1.11.0`（2026-11-09 发布，发布前按用户要求更新了 README、架构说明和包内使用说明）：语音消息、离线语音转文字与语音输入（模型首次使用时从 GitHub 预发布 `asr-model-sensevoice-2024-07-17` 下载）。见 `docs/开发交接说明-v1.11.0.md`。
- 上一个正式版：`1.10.1+35` / `v1.10.1`（2026-11-09 发布，用户要求直接发布、自己手动更新测试）：聊天每日日期间隔、发送被 AdGuard 等软件掐断时的中文提示与自动重试。见 `docs/开发交接说明-v1.10.0.md` 的「v1.10.1 补丁」。
- 更早的正式版：`1.10.0+34` / `v1.10.0`（2026-11-09 发布，用户要求直接发布双端更新；聊天操作和 Android 原生部分尚未实机验证）：消息长按复制/转发/引用/删除、输入框粘贴图片和文件（发送缓存 30 天 / 1 GiB）、图片只显示小缩略图、Windows 静默启动（Run 项带 `--silent`）。见 `docs/开发交接说明-v1.10.0.md`。
- 更早的正式版：`1.9.1+33` / `v1.9.1`（2026-11-05 发布），离线排队发送（对方上线自动发出）、电脑端回车后保持输入焦点、「系统后台设置」入口（华为等需手动允许自启动/后台活动）。用户实测：电脑与手机互发在对方不在前台时也能送达；华为→魅族需确认是因为魅族保持默认「只限连接过的设备」（按设计）。用户不开通知权限，前台服务照常运行。
- 更早的正式版：`1.9.0+32` / `v1.9.0`（2026-11-05 发布），新增「设置 → 接收」：自动接收文件（默认只限连接过的设备）和手机后台持续接收（默认关闭，前台服务+常驻通知）。用户实测电脑和手机双向自动接收通过。
- 更早的正式版：`1.8.4+31` / `v1.8.4`（2026-11-04 发布），修复手机端一键更新下载不动（Android 改为读取系统代理，Dart `HttpClient` 默认不读）、进度显示速度。用户实测：真正原因是手机代理软件的「分应用代理」没包含猛人快传，加入后 v1.8.3 直接一键更新到 v1.8.4 成功。
- 更早的正式版：`1.8.3+30` / `v1.8.3`（2026-11-03 发布），设置页底部显示作者 longpeng1413 与 GitHub 链接，「默认纯局域网传输」说明移到首页。
- 更早的正式版：`1.8.2+29` / `v1.8.2`（2026-11-03 发布），二维码永远白底黑码（修复深色模式扫不出）、Windows 记住窗口大小（首次默认 750×760）、设置「使用帮助」新增公网远程传输配置步骤。
- 更早的正式版：`1.8.1+28` / `v1.8.1`（2026-11-03 发布，用户看过界面预览后确认），界面升级（小窗口居中、主界面/设置页/聊天页重新设计、宝石红默认强调色、Windows 微软雅黑）、`创建桌面快捷方式.cmd`、GitHub 附件改用拼音名。用户确认两台电脑都已从 v1.8.0 一键更新到本版成功。
- 更早的正式版：`1.8.0+27` / `v1.8.0`（2026-11-03 发布），新增检查更新与一键自动更新；用户已实测 Windows 一键更新（下载、替换、自动重启）通过。Android 一键更新尚未实机验证。
- 更早的正式版：`1.7.8+26` / `v1.7.8`，功能代码与 rc.2 相同，只更换了图标（红宝石配色，源图 `app/assets/icon/mengren_icon.png`）。
- 上一个修复候选版：`1.7.7+25` / `v1.7.7-rc.2`；用户已确认本轮交互修复可用，且上次 Windows 后台卡死修复已连续使用几天正常。历史 rc.1 保留。
- 实机验收：2026-10-14 用户确认 v1.7.8 实机验收通过：电脑休眠/唤醒、断网/切换 Wi-Fi 恢复、Android 后台返回与双向文字/文件/停止发送、Android 长按拖选复制均正常。
- 更早的正式版：`1.7.6+23` / `v1.7.6`。
- 本机正在使用的程序固定在 `dist\猛人快传`（文件夹名不带版本号，2026-11-03 起），桌面快捷方式永远指向这里。Windows 防火墙放行按程序完整路径记录，换文件夹就会重新弹「是否允许访问此应用」，所以新版本一律原地升级（软件内一键更新，或退出程序后把新包文件覆盖进去），不换文件夹、不改快捷方式。`dist` 里另外只保留最新版本的 apk、zip 和校验清单；打包生成的带版本号临时文件夹打包后可删，**不要删 `dist\猛人快传`**。
- 配对协议：`protocolVersion = 2`
- 公网协议：`protocolVersion = 3`，与局域网协议独立；发送成功必须收到接收端处理确认
- 测试数量：应用 177 项（新增 6 项 Qwen3-ASR 0.6B 校验/国内镜像断点续传/双档切换/跨软件只读共用/猛人输入法词库热词与防回声/设置页交互回归，另含前后镜头切换与前摄录像回归、精简包选择/回退与校验回归等全部原有回归；另有 1 项需 `MENGREN_LIVE_UPDATE_TEST=1` 手动运行的真实 GitHub 更新测试及 1 项需 `MENGREN_LOCAL_QWEN_TEST=1` 手动运行的本机真实 Qwen3-ASR C-API 语音测试）、远程协议 5 项、中转服务 7 项
- Windows 隐藏到托盘后必须保持 UDP 监听、公告、新设备发现和已知设备单播保活；不得复用 Android 的后台暂停策略。新增设备回归必须同时验证已有设备仍被保活。
- UDP 发现：53317
- TCP/HTTP/WebSocket：53318
- 所有参与传输的设备必须使用相同协议版本。
- 公网传输必须明确显示实际路线，局域网优先；任意单文件上限 200 MiB，发送必须允许停止并清理未完成文件。
- 公网客户端只接受 `wss://`，家庭加密口令不得发送到 VPS 或写入普通 SharedPreferences。

## 接收规则（v1.9.0 起）

- 收文件是否确认由接收端本地决定（`AutoAcceptMode`），不改协议。可信设备只能由用户自己的操作加入（发送、配对、手动接收），不能因为收到对方消息而加入。
- 后台持续接收必须保持默认关闭、可随时关；只有前台服务真正启动成功时才在后台继续局域网发现（失去组播锁会引起套接字重启循环）。服务不能自启（`START_NOT_STICKY`），Activity 结束时要停止服务，避免通知显示在接收而实际没有在接收。
- 华为、荣耀等手机会冻结不在白名单里的后台应用（前台服务、唤醒锁都无效），只能引导用户在「系统后台设置」里手动允许；新增厂商页面时要同时加 Manifest `<queries>`。
- 离线排队（v1.9.1 起）：只有 `TransferException.unreachable` 且一个字节都没发出时才排队，拒绝、取消、中途失败不能排队（否则会重复发送或违背对方意愿）。排队项就是聊天消息，最多 100 条、7 天过期，不另建存储。

## 自动更新规则（v1.8.0 起）

- 客户端只读取 `longpeng1413/mengren-kuaichuan` 的 GitHub `releases/latest`：标签必须是 `vX.Y.Z` 正式版且高于当前版本；预发布、草稿和 `-rc` 标签不会推送给用户。
- 从 v1.8.1 起发布附件文件名必须是 `mengren-kuaichuan-android-vX.Y.Z.apk`、`mengren-kuaichuan-windows-x64-vX.Y.Z.zip`、`SHA256SUMS-vX.Y.Z.txt`（与仓库名一致；GitHub 会把中文文件名改成点号，所以不能用中文）。v1.8.0 客户端只认旧名 `mengren-transfer-…`，但在找不到时会退回「该 Release 中唯一的 .apk / 唯一含 windows 的 .zip」，所以每个 Release 里每个平台只能有一个安装包。客户端同时认新旧两种名字。
- Windows ZIP 根目录必须直接包含 `猛人快传.exe` 和 `data/app.so`（`scripts/package_windows.ps1` 已保证）。
- 从 v1.12.6 起，Windows 可附带精简更新资源 `mengren-kuaichuan-windows-x64-v目标版本-from-v基础版本.mrcupdate`。用 `scripts/package_windows_delta.ps1` 从两份正式 ZIP 生成并纳入 SHA-256 清单。它只供兼容更新器读取，正式 Release 继续保留一个完整 Windows ZIP。
- 发布正式 Release 即等于向所有已安装用户推送更新：必须先完成全部验证；APK 必须使用原签名。用户 2026-11-11 要求：验证通过后**直接发布**，不用再问（他靠一键更新拿到新版做实机测试）；只发布改动涉及的平台；验证没通过时才停下来说明。
- 不要更改 `update_cache` 的位置或启动清理逻辑而不同步测试；不要让自动检查上传任何用户数据。
- Windows 替换脚本不要用 Dart 的 `ProcessStartMode.detached` 启动：PowerShell 5.1 在无控制台模式下会立刻退出、什么都不执行（2026-11-03 实测出过问题）。保持中转 `Start-Process` + 「已启动」标记的方式，并保留按真实启动方式运行的测试。

## 开发规则

- 不要把 `dist` 中的安装包当作源代码。
- 不要提交或公开 `private-signing/debug.keystore`。
- 不要删除聊天历史、用户文件或签名密钥来解决构建问题。
- 使用 `scripts/flutter.ps1`，因为原项目路径包含中文；运行时确保 `L:` 未被占用。编译带原生插件的 Windows 版需要系统打开“开发人员模式”（Flutter 要建符号链接）。
- 录音文件名（包括录音中的临时文件）必须以 `.wav` 结尾：`record_windows` 用 Media Foundation 按扩展名选文件格式，其他扩展名报 0xC00D36D5。改动录音相关代码后要用真实麦克风验证（单元测试用的是假录音器）。
- 语音识别模型发布页 `asr-model-sensevoice-2024-07-17` 必须保持“预发布、非最新”，否则会干扰一键更新；模型哈希写死在 `voice/speech_service.dart`，换模型要换新标签和新哈希。Android 包用 `packaging.jniLibs.excludes` 去掉 x86，不要删掉（否则 APK 增大约 55 MB）。
- 修改配对、传输或取消协议时，必须同时修改 Android/Windows 共用代码和集成测试。
- 优先修复稳定性，不要在实机回归完成前扩展无关功能。
- Windows runner 编译开着 `/W4 /WX` 且没有 `/utf-8`：`app/windows/runner` 下的源文件必须保持纯 ASCII（中文注释会触发 C4819 编译失败），中文字符串用 `\u` 转义。
- 聊天引用不改协议，按微信复制格式拼进文字（`chat/chat_quote.dart`）；粘贴/转发产生的临时文件只能放 `OutgoingCache`（启动清理），不要另建缓存目录。
- 电脑「图片查看」窗口是同一程序带 `--image-viewer` 启动的第二个进程（`image_view/`）：跳过单实例检查、标题不能以「猛人快传 v」开头、不记忆窗口大小、不初始化网络/托盘/日志；与聊天进程只通过标准输入/输出的 `MRKC:` JSON 行通信，标准输入关闭就退出。编辑产生的文件只放 `OutgoingCache`，原图永远不改。
- 正式版里新加的图标显示空白时，先删 `app/.dart_tool/flutter_build` 和 `app/build/flutter_assets` 再编译（图标字体瘦身缓存可能没更新，2026-11-11 遇到过）。
- Windows 窗口大小记忆在 `app/windows/runner/window_size_store.cpp`（注册表 `HKCU\Software\MengrenKuaichuan`），首次默认 750×760。
- 界面统一用 `app/lib/src/ui/app_theme.dart` 的主题；主界面布局在 `app/lib/src/ui/device_home_view.dart`（纯展示组件，状态仍在 `DeviceListPage`）。Windows 默认窗口尺寸和居中逻辑在 `app/windows/runner/main.cpp`，最小尺寸在 `desktop_tray_service.dart`。
- Windows 便携包不做安装程序（用户 2026-11-03 决定）；包内 `创建桌面快捷方式.cmd` + `create_desktop_shortcut.ps1` 负责建桌面快捷方式，源文件在 `packaging/windows/`。

## 必须执行的验证

```powershell
.\scripts\flutter.ps1 analyze
.\scripts\flutter.ps1 test
.\scripts\flutter.ps1 build apk --release
.\scripts\flutter.ps1 build windows --release
```

修改公网协议或中转服务时，还必须分别在 `packages/remote_protocol` 和 `relay_server` 执行 `dart analyze` 与 `dart test`。

发布前还要验证 APK 签名、Manifest、Windows 单实例、TCP 53318 监听和 ZIP 文件完整性（含 3 个 VC++ 运行库 DLL；本机编译环境为 Visual Studio 2026 生成工具，已补装 C++ ATL 组件）。

## 版本更新位置

发布新版本时至少同步更新：

- `app/pubspec.yaml`
- `app/lib/src/app_version.dart`
- `app/windows/runner/main.cpp`
- `CHANGELOG.md`
- 对应版本交接文档（当前 `docs/开发交接说明-v1.12.1.md`）
- 安装测试说明和最终安装包文件名

发布完成后最后一步：`.\scripts\clean_dev_cache.ps1 -Mode AfterRelease`（见下方「开发缓存清理规则」）。

完成工作后记录：问题原因、修改文件、验证结果、未实机验证部分和新安装包 SHA-256。

## 开发缓存清理规则（2026-11-12 起）

开发文件夹曾涨到约 19 GB（编译产物和 Gradle 加工缓存各约 3 GB，会随每次编译累积）。清理统一用 `scripts/clean_dev_cache.ps1`，不要手动 `Remove-Item -Recurse` 这些目录：`app\windows\flutter\ephemeral` 里有指向依赖包缓存的符号链接，Windows PowerShell 5.1 递归删除会顺着链接把 `.tools\pub-cache` 里的真实文件删掉；脚本只删链接本身。

```powershell
.\scripts\clean_dev_cache.ps1 -Mode Report          # 只看占用，不删
.\scripts\clean_dev_cache.ps1                        # 定量清理（随时可跑）
.\scripts\clean_dev_cache.ps1 -Mode AfterRelease     # 发布后一键清空可重建的部分
加 -DryRun 只列出会删什么
```

- **定量清理（自动）**：`scripts/flutter.ps1` 每次运行前调用，距上次超过 20 小时才真正执行（标记文件 `.tools\.cache-cleanup-last-run`），失败只警告不影响编译。上限：Gradle 后台日志 7 天且总共 ≤ 50 MB、Gradle `.tmp` 残留 1 天、Gradle `transforms` > 4 GB 整个删、`app\build` > 5 GB 整个删、`app\build\test_cache` > 1 GB 删、Flutter 崩溃日志 7 天、旧版本 Gradle 的缓存/本体、安卓 SDK `.temp`、`dist` 里旧版本的安装包（保留 pubspec 当前版本和 dist 中最新版本）。
- **Gradle 自带清理**：脚本在 `.tools\gradle-home\init.d\mengren-cache-retention.gradle` 写入保留期限（编译生成的缓存 7 天、下载的依赖 30 天没用就删）。
- **发布后清理（必须做）**：GitHub Release 发布成功、本机 `dist\猛人快传` 已原地升级之后，最后一步运行 `-Mode AfterRelease`。它会停掉空闲的 Gradle 后台进程，删除 `app\build`、`app\windows\flutter\ephemeral`、`app\.dart_tool\flutter_build`、Gradle `transforms`、全部 Gradle 日志和残留、`dist` 里带版本号的打包临时文件夹，约释放 6–7 GB。下次编译会慢几分钟，但不需要联网。在给用户的总结里写上释放了多少空间。
- **永远不清理**：`.tools` 里的 Flutter SDK、安卓 SDK、JDK、`pub-cache`、Gradle 下载的依赖（`caches\modules-2`）和当前版本 Gradle 本体；`dist\猛人快传`；`dist` 里最新版的 apk/zip/校验清单；`private-signing`；源代码；`.git`。脚本里有保护名单，新增要保护的目录时同步加进去。
- 新增会产生缓存、日志或临时文件的开发工具时，同时把它的清理规则加进这个脚本。
