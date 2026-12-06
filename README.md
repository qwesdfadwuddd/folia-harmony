> [!WARNING]
> **本项目是非官方实验项目。** 它不是官方 HarmonyOS 客户端，也不代表 Folia 主项目的移动端计划；
> 仓库基于 **Folia-major 0.7.29 / 社区版 0.7.29.1** 的 Web 产物，容器侧的做法参考
> [Folia-CE/folia-sonnet](https://github.com/Folia-CE/folia-sonnet)（Android 版）。

# Folia-Harmony

将 Folia 打包到 HarmonyOS NEXT（ArkWeb）平台的实验性项目。应用名 **Folia 音乐**，当前版本 `0.7.29.1`。

> [!IMPORTANT]
> **装上去就能用，不需要自建后端。**
>
> 鸿蒙版沿用 Android 版的思路：网易云、QQ 音乐、酷狗的接口代码都打在 Web 产物里，
> 由原生桥（`FoliaNativeBridge` + ArkTS 侧的 HTTP）直接代发请求。登录后搜索、歌单、歌词、
> 封面、播放地址全部由 App 自己向官方服务器取，**不经过任何第三方中转服务器**。
>
> 源码本身不含任何内置的第三方后端地址。未配置可选的 AI 主题服务时，只有 AI 主题生成与
> 少量歌词代理不可用，听歌、歌词、封面、本地音乐等其余功能不受影响。

## 项目简介

Folia 是一个以全屏沉浸式歌词播放为核心的在线音乐播放器，支持网易云、QQ 音乐、酷狗、汽水音乐、
Navidrome 与本地音乐库，通过智能歌词匹配、AI 生成配色主题以及多种全屏歌词动画提供独特的听歌体验。

这个仓库做的是同一套 Web 代码的 HarmonyOS NEXT 容器（ArkWeb + ArkTS），补齐的是鸿蒙侧才需要的那部分：

| 模块 | 说明 |
| --- | --- |
| 本地源装载 | `onInterceptRequest` 把 `rawfile/web` 以 `https://localhost` 提供给 ArkWeb，按扩展名映射 MIME。用自定义源而不是 `file://`，是为了让页面处于安全上下文——Service Worker、OPFS、剪贴板这些能力在 `file://` 下都不成立。 |
| Capacitor 垫片 | `capacitor-shim.js` 让 Capacitor 内核以为自己在 Android 上，把 `FoliaNative` / `FoliaNativePlayer` / `FoliaPlayback` 的调用转成一次 `FoliaNativeBridge.post(json)`；同步方法直接回 JSON，异步结果与播放事件由 `runJavaScript` 推回 `window.__FOLIA_NATIVE_EMIT__`。 |
| 原生播放器 | 单个 AVPlayer 承载播放；AVSession 把歌曲元数据、播放状态与进度交给系统媒体控制卡片和锁屏；`KEEP_BACKGROUND_RUNNING` 长时任务保证退到后台不断声。 |
| 本地音乐 | 鸿蒙手机没有「选目录树」的等价物，改为多选文件导入：逐个复制进沙盒 `local_audio/`，再由应用内的回环 HTTP 服务以 `/audio/<ref>` 提供，支持 Range 请求。 |
| 远端音频代理 | 音源脚本给的地址常带防盗链头与 CORS 限制；`/proxy/<token>` 由原生代发请求并给回包补 CORS。没有上界的 `Range: bytes=0-` 会收成 1 MiB 窗口——原样转发的话，播放器要等整首歌拉进内存才起播。 |
| 前后台节能 | 切后台时停 Web 的 rAF 与全部 JS 计时器（原生播放不受影响）；停声后再留 90 秒宽限，等 Web 挑完下一首、解析完地址才真正停，避免后台队列断在两首之间。 |
| 文件选择器接管 | 页面里的 `<input type="file">`（例如导入音源脚本）在 ArkWeb 上必须由应用接管 `onShowFileSelector`，否则点了不弹系统选择器。 |
| 移动端 UA | 固定成 Android 14 的 UA 并附 `FoliaHarmony/0.1`，让 Web 侧走移动端分支，同时在日志里能分辨出鸿蒙容器。 |

## 上游 Folia 本身具备的能力

| 模块 | 说明 |
| --- | --- |
| 在线搜索与播放 | 搜索歌曲、歌手或专辑后即可播放，并自动加载相关封面与歌词。 |
| 本地音乐支持 | 可导入本地音频文件，在本地保存索引信息，不上传文件内容。 |
| 智能歌词匹配 | 本地歌曲可自动匹配在线歌词与封面，也支持手动修正匹配结果。 |
| 本地歌词文件识别 | 自动加载同目录同名 `.lrc`、`.vtt`、`.ttml`、`.qrc`、`.yrc`、`.krc` 歌词文件，或音频内嵌歌词。 |
| AI 主题生成 | 基于歌曲情绪与歌词内容生成沉浸式背景与视觉参数。 |
| 模组系统（实验性） | 通过 Folium 模组添加歌词动画、背景、播放页图层等，详见[模组开发与贡献指南](https://github.com/Folia-CE/folia-sonnet/blob/main/docs/folium/contributing.md)。 |
| 多端体验 | 提供 Web 部署方式，同时支持桌面端打包分发。 |

## 与 Android 版的差异

| 能力 | Android（folia-sonnet） | 鸿蒙（本仓库） |
| --- | --- | --- |
| 动态歌词壁纸 / 桌面叠层 | 支持（系统壁纸 + WebView 叠层） | 未实现，本仓库没有壁纸与叠层相关代码 |
| 原生锁屏歌词 | ColorOS 16+ 走 `MediaMetadata["lyricInfo"]` | 未实现，只提供 AVSession 媒体控制卡片 |
| 本地导入 | 可选目录，保留目录结构 | 仅多选文件，导入后平铺在沙盒里 |
| 模组 Node 宿主 | APK 内置 Node.js 运行时 | 未实现，容器里没有 Node 运行时 |
| 汽水音乐 | 不可用（签名依赖 Windows 原生模块） | 同样不可用 |
| 容器技术栈 | Capacitor + Java 插件 | ArkWeb + ArkTS 原生桥 |

## 仓库结构

```
AppScope/                       应用级配置与资源
entry/
  src/main/
    module.json5                模块配置（权限、后台播放、入口 Ability）
    ets/
      entryability/EntryAbility.ets   前后台切换通知
      pages/Index.ets                 ArkWeb 宿主、请求拦截、文件选择器
      player/FoliaNativeBridge.ets    JS ↔ ArkTS 的同步桥
      player/FoliaAudioEngine.ets     AVPlayer + AVSession + 长时任务
      player/FoliaLocalAudio.ets      本地导入与回环 HTTP 服务
    resources/rawfile/web/       Web 产物目录（只入库 capacitor-shim.js）
docs/BUILD.md                    构建与调试说明
tools/serve-web.js               把 rawfile/web 起成本地静态服务，用于浏览器侧排查
```

## 构建

Web 产物与图标位图不入库，需要自己放进去，步骤见 [`docs/BUILD.md`](docs/BUILD.md)。简要流程：

1. 取上游 [Folia-CE/folia-sonnet](https://github.com/Folia-CE/folia-sonnet) `0.7.29.1` 的 `dist/`，整体拷进 `entry/src/main/resources/rawfile/web/`。
2. 在 `index.html` 的入口 module 脚本之前插入 `<script src="./capacitor-shim.js"></script>`。
3. 把应用图标放进 `AppScope/resources/base/media/` 与 `entry/src/main/resources/base/media/`。
4. 用 DevEco Studio 打开工程，配置自己的签名后 Build Hap(s)。

## 参考项目

| 项目 | 关系 |
| --- | --- |
| [chthollyphile/folia-major](https://github.com/chthollyphile/folia-major) | Folia 主线仓库。本仓库的 Web 代码跟随它演进，当前对应 **0.7.29**。 |
| [Folia-CE/folia-sonnet](https://github.com/Folia-CE/folia-sonnet) | 社区版，Android 容器与社区改动都在这里；本仓库的 Web 产物与容器思路来自它。 |
| [chthollyphile/folia-sonnet](https://github.com/chthollyphile/folia-sonnet) | Folia 的 Web / 桌面版本，社区版最初 fork 自它。 |
| [2706521883-lgtm/folia-qishui](https://github.com/2706521883-lgtm/folia-qishui) | 「汽水音乐」在线音源的最初接入实现。 |
| [LBEILC/RhineLabUI](https://github.com/LBEILC/RhineLabUI) | 莱茵生命终端界面复刻，播放页的玻璃质感叠层与档案式排版参考了它。 |
| [852wa/JIZURA](https://github.com/852wa/JIZURA) | 歌词 PV 自动构成工具，逐字歌词动画的表达方式在调优时参考。 |

## 范围与限制

- 本仓库只包含**鸿蒙容器侧**的源码。上游 Web 产物、应用图标位图、第三方音频与歌词内容均不在仓库内。
- 未在华为应用市场上架，也不承诺通过审核；签名、包名、图标请自行替换。
- 鸿蒙端没有实现 Android 版的动态壁纸、桌面叠层与原生锁屏歌词，原因见上方对照表。
- 本仓库是非官方实验项目，不保证跟随 Folia-major 主仓库更新；请自行 fork、审计并维护你的副本。
- 在线音乐、歌词、封面及其他第三方内容的版权归相应权利人所有。请遵守所在地法律及服务条款，并通过官方渠道支持正版内容。

## 法律与免责声明

本项目在 AI 的广泛协助下开发，因此仍可能存在细微或不易察觉的问题。若给你带来不便，敬请理解。

本项目主要用于展示播放动效、界面设计与相关工程实现。本仓库及其源代码仅供个人学习、技术交流与非营利测试使用，请勿将其用于商业盈利用途。

请始终尊重数字版权，并在条件允许时通过官方平台支持正版音乐。

## 许可证

本项目基于 [AGPL-3.0](LICENSE) 许可证开源。使用、修改或分发前请阅读许可证全文。

上游 Folia / Folia-Sonnet 同样以 AGPL-3.0 发布，本工程作为其衍生作品沿用同一许可证，署名见 [NOTICE](NOTICE)。
