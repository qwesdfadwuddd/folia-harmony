# 构建与调试

仓库只放鸿蒙容器侧的源码。Web 产物、应用图标位图、签名材料都不入库，需要自己补齐。

## 环境要求

- DevEco Studio 6.1.1 或更新版本
- HarmonyOS SDK，`compatibleSdkVersion` / `targetSdkVersion` 均为 `6.1.1(24)`
- 真机或模拟器（API 24+）
- 无第三方 ohpm 依赖，工程可直接 Sync

## 一、放入 Web 产物

容器本身不生成界面，界面来自上游 Folia 的 Web 构建产物。

1. 取 [Folia-CE/folia-sonnet](https://github.com/Folia-CE/folia-sonnet) `0.7.29.1` 的 `dist/`（或按上游说明自行 `npm run build` 得到）。
2. 整体拷进 `entry/src/main/resources/rawfile/web/`：

```bash
cp -r <dist>/* entry/src/main/resources/rawfile/web/
```

3. 拷贝会覆盖掉仓库里的垫片，把它取回来：

```bash
git checkout -- entry/src/main/resources/rawfile/web/capacitor-shim.js
```

`.gitignore` 已经把 `rawfile/web/` 下的产物排除，只跟踪这一个文件，所以拷进来之后 `git status` 不会变脏。

## 二、挂上垫片

`capacitor-shim.js` 必须是**经典脚本**，并且要在入口 module 脚本之前执行。在 `index.html` 里找到入口那一行：

```html
<script type="module" crossorigin src="./assets/main-XXXXXXXX.js"></script>
```

在它**上面**插入一行：

```html
<script src="./capacitor-shim.js"></script>
```

`main-XXXXXXXX.js` 的哈希随构建变化，用脚本插更稳：

```bash
python - <<'PY'
import re, pathlib
p = pathlib.Path('entry/src/main/resources/rawfile/web/index.html')
s = p.read_text(encoding='utf-8')
if 'capacitor-shim.js' not in s:
    s = re.sub(r'(\s*)(<script type="module"[^>]*src="\./assets/main-)',
               r'\1<script src="./capacitor-shim.js"></script>\1\2', s, count=1)
    p.write_text(s, encoding='utf-8')
    print('inserted')
else:
    print('already present')
PY
```

垫片做的事情：把 Capacitor 内核伪装成 Android 环境，并把 `FoliaNative` / `FoliaNativePlayer` /
`FoliaPlayback` 三个插件的调用转给 `window.FoliaNativeBridge.post(json)`。桥由 `Index.ets` 的
`javaScriptProxy` 注入，只对 `https://localhost` 这个源开放。

## 三、放入应用图标

以下四个位图不在仓库内，请自行准备后放入对应目录（尺寸按华为规范）：

| 路径 | 用途 |
| --- | --- |
| `AppScope/resources/base/media/app_icon.png` | 应用图标（`app.json5` 的 `icon`） |
| `entry/src/main/resources/base/media/icon.png` | Ability 图标（`module.json5` 的 `icon`） |
| `entry/src/main/resources/base/media/startIcon.png` | 启动页图标（`startWindowIcon`） |
| `entry/src/main/resources/base/media/cover_placeholder.png` | 封面占位图 |

缺少这些文件时资源编译会直接失败，报 `$media:xxx` 找不到。

## 四、签名

仓库里的 `build-profile.json5` **不含任何签名配置**，请用 DevEco Studio 生成自己的：

`File → Project Structure → Signing Configs → Automatically generate signature`

生成后 DevEco 会往 `build-profile.json5` 里写入 `signingConfigs`（含 p12 路径与口令）。
**不要提交这段配置**——`.gitignore` 已经排除了 `*.p12` / `*.p7b` / `*.cer`，但 json 里的口令仍需自己留意。

## 五、构建与安装

DevEco Studio：`Build → Build Hap(s)/APP(s) → Build Hap(s)`，产物在 `entry/build/default/outputs/default/`。

命令行（需先配好 `hvigorw` 与 SDK 环境变量）：

```bash
./hvigorw --mode module -p product=default assembleHap
```

安装到真机：

```bash
hdc install -r entry/build/default/outputs/default/entry-default-signed.hap
```

## 六、调试

**看 Web 侧日志**：`Index.ets` 把 `onConsole`、`onErrorReceive`、`onHttpErrorReceive` 都转到了 hilog，
过滤 `FoliaWeb` 即可：

```bash
hdc hilog | grep -E "FoliaWeb|FoliaPerf"
```

**在浏览器里排查界面**：`tools/serve-web.js` 用与拦截器相同的 MIME 映射把 `rawfile/web` 起成本地静态服务，
方便在断真机的时候查 DOM 与命中测试：

```bash
node tools/serve-web.js          # http://127.0.0.1:8765
```

注意它只起静态文件，没有原生桥——涉及播放、本地导入的路径仍然要上真机。

**性能计时**：`onPageBegin` / `onFirstMeaningfulPaint` / `onPageEnd` 会打印 `[FoliaPerf]` 行，
首屏耗时以 `pageBegin` 为基准。

## 已知取舍

- `EntryAbility.onCreate` 里**没有**调用 `webview.WebviewController.initializeWebEngine()`。按华为文档它是预启动
  渲染进程的优化，但在 HBN-AL00 / HarmonyOS 7.0.0.111 上实测反而让 `contentLoaded→pageBegin` 从约 570ms
  涨到约 900ms，故保持默认启动路径。
- 鸿蒙手机不支持选目录树（`DocumentSelectMode.FOLDER` 只在 2-in-1 设备可用），所以本地音乐改成多选文件导入，
  导入后平铺在沙盒 `local_audio/` 里，不再保留原始目录层级。
