import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker } from '@kit.CoreFileKit';
import { FoliaNativeBridge } from '../player/FoliaNativeBridge';

const LOCAL_ORIGIN: string = 'https://localhost';
const INDEX_FILE: string = 'index.html';
/**
 * 后台里停声之后，等多久再停 Web 计时器。播完那一下 Web 要挑下一首、经音源解析地址
 * （实测 7～15 秒，网络差时更久）再 prepare；宽限给短了，后台里队列会停在两首之间。
 */
const WEB_PAUSE_GRACE_MS: number = 90000;

@Entry
@Component
struct Index {
  private controller: webview.WebviewController = new webview.WebviewController();
  private context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
  private bridge: FoliaNativeBridge = new FoliaNativeBridge();
  private requestCount: number = 0;
  private missingCount: number = 0;
  private pageBeginAt: number = 0;
  /** 前后台标记（EntryAbility 写）：切后台时暂停 Web 动画；JS 计时器只在后台且没在出声时才停。 */
  @StorageLink('foliaAppInBackground') @Watch('onAppBackgroundChanged') private appInBackground: boolean = false;
  /** Web 计时器现在是不是被这一层停掉的。 */
  private webTimersPaused: boolean = false;
  /** 后台里停声之后，给 Web 留出来处理 ended / 解析下一首地址的宽限计时器（-1 = 没在计时）。 */
  private webPauseTimer: number = -1;

  /**
   * 切后台 → controller.onInactive()（暂停动画等可安全暂停的内容）。
   *
   * JS 计时器（pauseAllTimers）**不能一刀切地停**：切歌是 Web 侧推进的 —— 原生没有队列，
   * FoliaAudioEngine 播完只 emit('ended')，由 Web 挑下一首、解析地址、再 prepare。计时器一停，
   * runJavaScript 就排不上队，这条 ended 永远送不到 Web：歌放完就断在那里，回到前台也不接着放。
   * 所以后台里只要还在出声就让 Web 跑着；停了（队列放完 / 用户暂停）再过一段宽限停表 ——
   * 界面动效、队列轮询、桥接重试这些在后台空跑只会白白发热耗电。
   */
  private onAppBackgroundChanged(): void {
    // 先把前后台状态推给 Web（useBackgroundRenderPause 的 rAF 总闸靠它翻转），再谈停计时器：
    // pauseAllTimers 之后 runJavaScript 就排不上队了。
    this.emitAppBackground(this.appInBackground);
    try {
      if (this.appInBackground) {
        this.controller.onInactive();
      } else {
        this.controller.onActive();
      }
    } catch (err) {
      console.warn(`[FoliaPerf] background pause failed: ${JSON.stringify(err)}`);
    }
    this.syncWebTimers(0);
  }

  /**
   * 让 Web 计时器的停/走跟「在不在后台、有没有在出声」对齐。
   * `graceMs`：此刻不该跑（后台且没出声）时，等多久再停 —— 停声的那一刻 Web 可能正在处理
   * ended、解析下一首的地址（几秒到十几秒），马上停表就前功尽弃。
   */
  private syncWebTimers(graceMs: number): void {
    if (this.webPauseTimer >= 0) {
      clearTimeout(this.webPauseTimer);
      this.webPauseTimer = -1;
    }
    const shouldRun: boolean = !this.appInBackground || this.bridge.isPlayingAudio();
    if (shouldRun) {
      if (!this.webTimersPaused) {
        return;
      }
      this.webTimersPaused = false;
      try {
        webview.WebviewController.resumeAllTimers();
        console.info('[FoliaPerf] web timers resumed');
      } catch (err) {
        console.warn(`[FoliaPerf] resumeAllTimers failed: ${JSON.stringify(err)}`);
      }
      return;
    }
    const pause = () => {
      this.webPauseTimer = -1;
      if (!this.appInBackground || this.bridge.isPlayingAudio()) {
        return;
      }
      this.webTimersPaused = true;
      try {
        webview.WebviewController.pauseAllTimers();
        console.info('[FoliaPerf] web timers paused (app in background, nothing playing)');
      } catch (err) {
        console.warn(`[FoliaPerf] pauseAllTimers failed: ${JSON.stringify(err)}`);
      }
    };
    if (graceMs <= 0) {
      pause();
      return;
    }
    this.webPauseTimer = setTimeout(pause, graceMs);
  }

  /** Web 侧的 Capacitor 事件：plugin=FoliaNative / event=appBackground，payload.background 为是否在后台。 */
  private emitAppBackground(background: boolean): void {
    // ArkTS 不让写无类型的对象字面量，这里直接拼 JSON 字符串。
    const envelope = `{"plugin":"FoliaNative","event":"appBackground","payload":{"background":${background}}}`;
    this.controller.runJavaScript(`window.__FOLIA_NATIVE_EMIT__(${envelope});`)
      .catch((err: BusinessError) => {
        console.warn(`[FoliaPerf] appBackground emit failed: ${err.code} ${err.message}`);
      });
  }

  aboutToAppear(): void {
    try {
      webview.WebviewController.setWebDebuggingAccess(true);
      console.info('[FoliaWeb] web debugging enabled');
    } catch (err) {
      console.error(`[FoliaWeb] setWebDebuggingAccess failed: ${JSON.stringify(err)}`);
    }
    this.bridge.init(this.context, (script: string) => {
      this.controller.runJavaScript(script).catch((err: BusinessError) => {
        console.error(`[FoliaWeb][bridge] runJavaScript failed: ${err.code} ${err.message}`);
      });
    });
    // 出声状态一变就重新对齐 Web 计时器：后台里停声了，过一段宽限再停表。
    this.bridge.setPlayStateSink((playing: boolean) => {
      this.syncWebTimers(playing ? 0 : WEB_PAUSE_GRACE_MS);
    });
  }

  aboutToDisappear(): void {
    this.bridge.dispose();
  }

  onBackPress(): boolean {
    if (this.controller.accessBackward()) {
      this.controller.backward();
      return true;
    }
    return false;
  }

  private resolveLocalPath(url: string): string {
    let raw: string = '';
    if (url === LOCAL_ORIGIN || url === `${LOCAL_ORIGIN}/`) {
      raw = INDEX_FILE;
    } else if (url.startsWith(`${LOCAL_ORIGIN}/`)) {
      raw = url.substring(LOCAL_ORIGIN.length + 1);
    } else if (url.startsWith('http://localhost/')) {
      raw = url.substring('http://localhost/'.length);
    } else {
      return '';
    }

    const hashIndex: number = raw.indexOf('#');
    if (hashIndex >= 0) {
      raw = raw.substring(0, hashIndex);
    }
    const queryIndex: number = raw.indexOf('?');
    if (queryIndex >= 0) {
      raw = raw.substring(0, queryIndex);
    }
    if (raw.length === 0) {
      raw = INDEX_FILE;
    }

    try {
      raw = decodeURIComponent(raw);
    } catch (err) {
      // Keep the raw path when it contains an invalid escape sequence.
    }

    const parts: string[] = raw.split('/');
    const safeParts: string[] = [];
    for (let i = 0; i < parts.length; i++) {
      const part: string = parts[i];
      if (part.length === 0 || part === '.') {
        continue;
      }
      if (part === '..') {
        if (safeParts.length > 0) {
          safeParts.pop();
        }
        continue;
      }
      safeParts.push(part);
    }
    return safeParts.join('/');
  }

  private mimeFor(filePath: string): string {
    const lower: string = filePath.toLowerCase();
    const dot: number = lower.lastIndexOf('.');
    const ext: string = dot >= 0 ? lower.substring(dot) : '';
    if (ext === '.js' || ext === '.mjs') {
      return 'text/javascript';
    }
    if (ext === '.css') {
      return 'text/css';
    }
    if (ext === '.html' || ext === '.htm') {
      return 'text/html';
    }
    if (ext === '.json' || ext === '.map') {
      return 'application/json';
    }
    if (ext === '.svg') {
      return 'image/svg+xml';
    }
    if (ext === '.png') {
      return 'image/png';
    }
    if (ext === '.jpg' || ext === '.jpeg') {
      return 'image/jpeg';
    }
    if (ext === '.webp') {
      return 'image/webp';
    }
    if (ext === '.gif') {
      return 'image/gif';
    }
    if (ext === '.ico') {
      return 'image/x-icon';
    }
    if (ext === '.woff2') {
      return 'font/woff2';
    }
    if (ext === '.woff') {
      return 'font/woff';
    }
    if (ext === '.ttf') {
      return 'font/ttf';
    }
    if (ext === '.otf') {
      return 'font/otf';
    }
    if (ext === '.mp3') {
      return 'audio/mpeg';
    }
    if (ext === '.ogg') {
      return 'audio/ogg';
    }
    if (ext === '.wav') {
      return 'audio/wav';
    }
    if (ext === '.mp4') {
      return 'video/mp4';
    }
    if (ext === '.glb') {
      return 'model/gltf-binary';
    }
    if (ext === '.wasm') {
      return 'application/wasm';
    }
    if (ext === '.txt' || ext === '.md') {
      return 'text/plain';
    }
    return 'application/octet-stream';
  }

  private isTextMime(mime: string): boolean {
    return mime.startsWith('text/') || mime === 'application/json' || mime === 'application/javascript' ||
      mime === 'image/svg+xml';
  }

  private readRawFile(filePath: string): Uint8Array | null {
    try {
      return this.context.resourceManager.getRawFileContentSync(`web/${filePath}`);
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaWeb][rawfile] miss ${filePath}: ${error.code} ${error.message}`);
      return null;
    }
  }

  /**
   * 性能实测（HBN-AL00 / HarmonyOS 7.0.0.111，4 次冷启动均值）：
   * - 基线（本实现，no-cache）：pageEnd ≈ 396ms；
   * - 追加 ResponseDataID（官方 JS 字节码缓存方案）：pageEnd 恶化到 ≈900-1400ms，
   *   该响应头在此版本反而触发每次启动全量编译/回写缓存，故不启用；
   * - 追加 assets immutable 缓存：pageEnd ≈ 433ms，无收益，不启用。
   */
  private makeResponse(filePath: string, bytes: Uint8Array): WebResourceResponse {
    const mime: string = this.mimeFor(filePath);
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType(mime);
    response.setResponseEncoding(this.isTextMime(mime) ? 'utf-8' : 'binary');
    let body: ArrayBuffer;
    if (bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength) {
      body = bytes.buffer as ArrayBuffer;
    } else {
      body = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
    }
    response.setResponseData(body);
    response.setResponseCode(200);
    response.setReasonMessage('OK');
    response.setResponseHeader([
      { headerKey: 'Cache-Control', headerValue: 'no-cache' },
      { headerKey: 'Access-Control-Allow-Origin', headerValue: '*' },
      { headerKey: 'Cross-Origin-Resource-Policy', headerValue: 'cross-origin' }
    ]);
    return response;
  }

  private makeNotFound(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType('text/plain');
    response.setResponseEncoding('utf-8');
    response.setResponseData('Folia Web asset not found');
    response.setResponseCode(404);
    response.setReasonMessage('Not Found');
    response.setResponseHeader([
      { headerKey: 'Cache-Control', headerValue: 'no-cache' }
    ]);
    return response;
  }

  private intercept(request: WebResourceRequest): WebResourceResponse | null {
    const url: string = request.getRequestUrl();
    const localPath: string = this.resolveLocalPath(url);
    if (localPath.length === 0) {
      return null;
    }

    this.requestCount++;
    let bytes: Uint8Array | null = this.readRawFile(localPath);
    let servedPath: string = localPath;
    if (bytes === null && request.isMainFrame()) {
      bytes = this.readRawFile(INDEX_FILE);
      servedPath = INDEX_FILE;
    }
    if (bytes === null) {
      this.missingCount++;
      console.error(`[FoliaWeb][404] ${url} -> ${localPath} (missing=${this.missingCount})`);
      return this.makeNotFound();
    }

    if (this.requestCount <= 160 || this.requestCount % 100 === 0) {
      console.info(`[FoliaWeb][200] #${this.requestCount} ${servedPath} ${bytes.byteLength}B ${this.mimeFor(servedPath)}`);
    }
    return this.makeResponse(servedPath, bytes);
  }

  /**
   * 兜底：把主框架导航到应用之外（非 https://localhost）的 http(s) 跳转一律拦下，交给系统浏览器。
   * multiWindowAccess(false) 时 ArkWeb 把 window.open / target="_blank" 当成同窗口跳转，
   * 应用自己的页面会被外站整页替换，且 history 里没有上一条，回不来。
   */
  private interceptNavigation(request: WebResourceRequest): boolean {
    if (!request.isMainFrame()) {
      return false;
    }
    const url: string = request.getRequestUrl();
    if (!/^https?:\/\//i.test(url) || this.resolveLocalPath(url).length > 0) {
      return false;
    }
    console.info(`[FoliaWeb][external] ${url}`);
    this.bridge.openExternalUrl(url).catch((err: BusinessError) => {
      console.error(`[FoliaWeb][external] failed: ${err.code} ${err.message}`);
    });
    return true;
  }

  private probe(tag: string): void {
    const script: string = `(function(){
      try {
        var root = document.getElementById('root') || document.getElementById('app');
        return JSON.stringify({
          href: location.href,
          title: document.title,
          readyState: document.readyState,
          bodyText: (document.body ? document.body.innerText : '').slice(0, 300),
          rootChildren: root ? root.children.length : -1,
          platform: window.Capacitor && window.Capacitor.getPlatform ? window.Capacitor.getPlatform() : 'none',
          native: window.Capacitor && window.Capacitor.isNativePlatform ? window.Capacitor.isNativePlatform() : false,
          nativeBridge: !!window.FoliaNativeBridge,
          nativeEvents: window.__FOLIA_NATIVE_EVENTS__ ? window.__FOLIA_NATIVE_EVENTS__.length : 0,
          splash: !!document.getElementById('app-splash'),
          viewport: [window.innerWidth, window.innerHeight],
          ua: navigator.userAgent
        });
      } catch (e) {
        return JSON.stringify({ probeError: String(e) });
      }
    })()`;
    this.controller.runJavaScript(script).then((result: string) => {
      console.info(`[FoliaWeb][probe:${tag}] ${result}`);
    }).catch((err: BusinessError) => {
      console.error(`[FoliaWeb][probe:${tag}] failed: ${err.code} ${err.message}`);
    });
  }

  build() {
    Column() {
      Web({ src: `${LOCAL_ORIGIN}/${INDEX_FILE}`, controller: this.controller })
        .width('100%')
        .height('100%')
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .databaseAccess(true)
        .fileAccess(true)
        .onlineImageAccess(true)
        .imageAccess(true)
        .mixedMode(MixedMode.All)
        .darkMode(WebDarkMode.On)
        .forceDarkAccess(false)
        .zoomAccess(false)
        .horizontalScrollBarAccess(false)
        .verticalScrollBarAccess(false)
        .multiWindowAccess(false)
        .mediaPlayGestureAccess(true)
        .onControllerAttached(() => {
          try {
            this.controller.setCustomUserAgent(
              'Mozilla/5.0 (Linux; Android 14; HUAWEI Pura 70 Pro) AppleWebKit/537.36 ' +
              '(KHTML, like Gecko) Chrome/141.0.0.0 Mobile Safari/537.36 FoliaHarmony/0.1'
            );
          } catch (err) {
            console.error(`[FoliaWeb] setCustomUserAgent failed: ${JSON.stringify(err)}`);
          }
        })
        .onInterceptRequest((event) => {
          return this.intercept(event.request);
        })
        .onLoadIntercept((event) => {
          // 本 SDK 的回调参数是 OnLoadInterceptEvent：请求挂在它的 data 上，拦不拦用返回值回。
          return this.interceptNavigation(event.data);
        })
        .onPageBegin((event) => {
          this.pageBeginAt = Date.now();
          console.info(`[FoliaPerf] pageBegin ${event.url}`);
        })
        .onFirstMeaningfulPaint(() => {
          console.info(`[FoliaPerf] fmp ${Date.now() - this.pageBeginAt}ms`);
        })
        .onPageEnd((event) => {
          console.info(`[FoliaPerf] pageEnd ${Date.now() - this.pageBeginAt}ms ${event.url}`);
          this.probe('1.5s');
          setTimeout(() => {
            this.probe('6s');
          }, 4500);
        })
        .onConsole((event) => {
          const message = event.message;
          console.info(`[FoliaWeb][console] ${message.getMessage()} @ ${message.getSourceId()}:${message.getLineNumber()}`);
          return false;
        })
        .onErrorReceive((event) => {
          const error = event.error;
          console.error(`[FoliaWeb][webError] ${event.request.getRequestUrl()} code=${error.getErrorCode()} info=${error.getErrorInfo()}`);
        })
        .onHttpErrorReceive((event) => {
          console.error(`[FoliaWeb][httpError] ${event.request.getRequestUrl()} status=${event.response.getResponseCode()}`);
        })
        .onRenderExited((event) => {
          console.error(`[FoliaWeb][renderExited] reason=${event.renderExitReason}`);
        })
        .onShowFileSelector((event: OnShowFileSelectorEvent) => {
          // 洛雪音源「本地文件」导入依赖 <input type="file">；ArkWeb 必须由应用接管选择器，
          // 否则点击后不弹系统文件选择框。
          try {
            const options = new picker.DocumentSelectOptions();
            options.maxSelectNumber = 1;
            options.fileSuffixFilters = ['脚本文件|.js,.json', '全部文件|.*'];
            const documentPicker = new picker.DocumentViewPicker(this.context);
            documentPicker.select(options).then((uris: Array<string>) => {
              const picked: Array<string> = uris ? uris : [];
              console.info(`[FoliaWeb][fileSelector] picked=${picked.length} ${picked.length > 0 ? picked[0] : ''}`);
              event.result.handleFileList(picked);
            }).catch((err: BusinessError) => {
              console.warn(`[FoliaWeb][fileSelector] picker failed: ${err.code} ${err.message}`);
              event.result.handleFileList([]);
            });
          } catch (err) {
            console.error(`[FoliaWeb][fileSelector] error: ${JSON.stringify(err)}`);
            event.result.handleFileList([]);
          }
          return true;
        })
        .javaScriptProxy({
          object: this.bridge,
          name: 'FoliaNativeBridge',
          methodList: ['post'],
          controller: this.controller,
          permission: 'https://localhost'
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#09090b')
  }
}
