# Uaena Music 安全审计（2026-12-13）

基座来源：Wow-CaiCai/Coda 恢复版单提交 575e364（AGPL-3.0），私密镜像 coda-mirror 未改动；改版在私密仓 coda-build。私人使用，不分发。

## 结论

未发现真后门：无作者服务器、无遥测/统计/崩溃上报、无广告 SDK、无远程配置、无硬编码密钥、无混淆代码与加密字符串。凭据存 Keychain，插件 secrets 隔离，日志不打印 token/Cookie。

## 外联分类（保留）

- 平台官方域：网易云/QQ/酷狗/汽水/波点（经五插件）、喜马拉雅（相声）。
- 歌词：AMLL TTML DB（amlldb.bikonoo.com / raw.githubusercontent.com/amll-dev，CC0）、LRCLIB（lrclib.net）——逐字歌词功能，只发歌名/歌手查询。
- 插件源订阅：cdn.jsdelivr.net/gh/GJY1026/coda-plugins（预置，五插件更新）。
- 音源订阅：cdn.jsdelivr.net/gh/pdone/lx-music-source（19 音源更新）。
- Apple 域：itunes.apple.com（识曲跳转）、developer.apple.com（文档注释）。

## 切除/关闭

- 更新检查：仓库指向改为 iuypf001126uk-dotcom/coda-build（私密仓），自动检查更新默认关闭。
- 关于页：移除官网与作者 Telegram 交流群链接；仓库/反馈/发布链接指向私密仓。
- App 内开源许可与致谢入口移除（LICENSE/COPYING 文件保留包内，来源记本文档）。

## 混淆/动态执行/二进制

- JS 动态执行仅两处受控运行时：插件宿主（JavaScriptCore，权限+hosts 白名单+secrets 隔离）与 LX 音源运行时（无文件/凭据权限）。预载脚本逐个看过，为桥接层。
- 二进制：BeatNet CoreML 模型（CC BY 4.0，节拍检测）与图片资源；无不明二进制。
- 19 音源中野花/野草为混淆脚本（上游形态），在 LX 沙箱内运行，无凭据权限；其外联为音源解析服务，属音源功能本身。
- 五插件 1.0.1 哈希与 GJY1026 索引一致，外联与声明平台一致。

## 汽水签名风险

汽水公共签名路径明文 HTTP 发 Cookie 的风险保持原门控并在预置安装日志明示，未放宽。

## 全面改名清单

- App 显示名 Uaena Music，Bundle ID app.uaena.music，开发者 Uaena。
- 工程/Target/模块/目录/类型：Coda→Uaena（Sources/Uaena、ios/UaenaIOS、UaenaApp、UaenaIdentity 等），配置键 UAENA_*，标识 app.uaena.music.*，URL scheme uaena://。
- 界面文案与本地化字符串 Coda→Uaena，图标红底白应援棒，UaenaLogo 同图。
- 插件扩展名 .uaenaplugin，保留 .codaplugin 兼容读取（UTType 双扩展名）；插件 JS API 为 uaena.*，保留 coda 全局别名作协议兼容（非界面）。
- 残留 Coda 字样：LICENSE/COPYING 原文、预置插件/音源脚本内部（第三方原样）、.codaplugin 兼容扩展名、coda JS 别名、仓库名 coda-build、本文档与台账的来源事实记录。界面无 Coda。

## 开屏

黑底金色 UAENA 大字浮现+倒影渐隐（主主题），深红底白应援棒备选，右下跳过，2.2 秒自动进首页，支持自定义启动图与关闭（设置▸开屏设置）。文案「Uaena Music · 自定义启动图」/「Uaena Music · 只为知恩」。
