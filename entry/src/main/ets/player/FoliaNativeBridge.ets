/*
 * Synchronous Java->JS entry point used by capacitor-shim.js.
 *
 * Web --post(json)--> ArkTS: synchronous JSON reply for state getters, or an
 * accepted marker for async commands. Async completions and player events are
 * pushed back through WebviewController.runJavaScript into
 * window.__FOLIA_NATIVE_RESOLVE__ / window.__FOLIA_NATIVE_EMIT__.
 */
import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { AudioEvent, AudioOpenSpec, FoliaAudioEngine, MediaMetadata } from './FoliaAudioEngine';
import { FoliaLocalAudio } from './FoliaLocalAudio';

export type SendToWeb = (script: string) => void;

type Args = Record<string, Object>;
type JsonObject = Record<string, Object>;

class NativeInvocation {
  id: string = '';
  plugin: string = '';
  method: string = '';
  args: Args = {};
}

export class FoliaNativeBridge {
  private engine: FoliaAudioEngine | null = null;
  private localAudio: FoliaLocalAudio | null = null;
  private context: common.UIAbilityContext | null = null;
  private sendToWeb: SendToWeb | null = null;
  private commandChain: Promise<void> = Promise.resolve();
  private queueJson: string = '';
  private queueIndex: number = -1;
  private queueSongKey: string = '';
  private likeOverridesJson: string = '[]';
  private lastCommand: string = '';
  /** 出声状态翻转时通知页面（后台里 Web 计时器停不停跟着它走）。 */
  private playStateSink: ((playing: boolean) => void) | null = null;
  private lastNotifiedPlaying: boolean = false;

  setPlayStateSink(sink: (playing: boolean) => void): void {
    this.playStateSink = sink;
  }

  isPlayingAudio(): boolean {
    return this.isEnginePlaying();
  }

  init(context: common.UIAbilityContext, sendToWeb: SendToWeb): void {
    this.sendToWeb = sendToWeb;
    this.context = context;
    if (!this.engine) {
      this.engine = new FoliaAudioEngine(context);
      this.engine.setEventSink((event: AudioEvent) => {
        this.onAudioEvent(event);
      });
      this.engine.setControlSink((command: string, positionMs: number) => {
        this.onNativeControl(command, positionMs);
      });
    }
    if (!this.localAudio) {
      this.localAudio = new FoliaLocalAudio(context);
      this.localAudio.ensureServer().catch((err: BusinessError) => {
        console.error(`[FoliaBridge] local audio server failed: ${err.code} ${err.message}`);
      });
    }
  }

  dispose(): void {
    const engine = this.engine;
    this.engine = null;
    const localAudio = this.localAudio;
    this.localAudio = null;
    if (engine) {
      engine.destroy();
    }
    if (localAudio) {
      localAudio.destroy();
    }
  }

  /** Called synchronously from JavaScript through the ArkWeb javaScriptProxy. */
  post(message: string): string {
    let id: string = '';
    try {
      const msg = JSON.parse(message) as JsonObject;
      id = this.readString(msg, 'id');
      const plugin = this.readString(msg, 'plugin');
      const method = this.readString(msg, 'method');
      const args = this.readArgs(msg, 'args');
      // getSpectrum / getSnapshot 在播放页每帧都会调用，逐条打日志会明显拖慢渲染。
      if (!this.isHotMethod(plugin, method)) {
        console.info(`[FoliaBridge] ${plugin}.${method} id=${id}`);
      }

      if (plugin === 'FoliaNativePlayer' || plugin === 'FoliaPlayback' || plugin === 'FoliaNative') {
        if (this.isSync(plugin, method)) {
          const result = this.handleSync(plugin, method, args);
          return JSON.stringify({
            'id': id,
            'sync': true,
            'ok': true,
            'result': result
          } as JsonObject);
        }
        const invocation = new NativeInvocation();
        invocation.id = id;
        invocation.plugin = plugin;
        invocation.method = method;
        invocation.args = args;
        if (plugin === 'FoliaNative') {
          // 网络 / Cookie / 回环代理都是纯 I/O，不能和播放器命令挤同一条串行队列：
          // 一旦 AVPlayer 卡在某个不可达的音源上，排在后面的所有请求都会饿死，
          // 表现就是音源脚本「全部超时」。这里直接并发执行，谁先完成谁先回包。
          if (!this.isQueuedLocalMethod(method)) {
            void this.handleAsync(invocation);
            return JSON.stringify({
              'id': id,
              'sync': false,
              'accepted': true
            } as JsonObject);
          }
        }
        this.commandChain = this.commandChain.then(() => {
          return this.handleAsync(invocation);
        }).catch((err: BusinessError) => {
          console.error(`[FoliaBridge] command chain failed: ${err.code} ${err.message}`);
        });
        return JSON.stringify({
          'id': id,
          'sync': false,
          'accepted': true
        } as JsonObject);
      }

      return JSON.stringify({
        'id': id,
        'sync': true,
        'ok': false,
        'error': `unsupported plugin ${plugin}`
      } as JsonObject);
    } catch (err) {
      const error = err as BusinessError;
      console.error(`[FoliaBridge] post failed: ${error.message}`);
      return JSON.stringify({
        'id': id,
        'sync': true,
        'ok': false,
        'error': error.message
      } as JsonObject);
    }
  }

  private readString(source: JsonObject, key: string): string {
    const value = source[key];
    if (typeof value === 'string') {
      return value;
    }
    return '';
  }

  private readNumber(source: JsonObject, key: string): number {
    const value = source[key];
    if (typeof value === 'number') {
      return value;
    }
    return 0;
  }

  private readBoolean(source: JsonObject, key: string): boolean {
    const value = source[key];
    if (typeof value === 'boolean') {
      return value;
    }
    return false;
  }

  private readObject(source: JsonObject, key: string): JsonObject | null {
    const value = source[key];
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      return value as JsonObject;
    }
    return null;
  }

  private readArgs(message: JsonObject, key: string): Args {
    const value = message[key];
    if (value && typeof value === 'object') {
      return value as Args;
    }
    const empty: Args = {};
    return empty;
  }

  private readStringArray(source: JsonObject, key: string): string[] {
    const value = source[key];
    const out: string[] = [];
    if (Array.isArray(value)) {
      const items = value as Object[];
      for (let i = 0; i < items.length; i++) {
        if (typeof items[i] === 'string') {
          out.push(items[i] as string);
        }
      }
    }
    return out;
  }

  /** 高频、无副作用的同步查询：不逐条打日志。 */
  private isHotMethod(plugin: string, method: string): boolean {
    return (plugin === 'FoliaNativePlayer' && (method === 'getSpectrum' || method === 'getSnapshot')) ||
      (plugin === 'FoliaPlayback' && method === 'getQueueState');
  }

  /** 会改动本地曲库文件的方法仍保持串行，避免两次复制互相踩踏。 */
  private isQueuedLocalMethod(method: string): boolean {
    return method === 'pickAudioFolder' || method === 'pickAudioFiles' ||
      method === 'copyLocalAudio' || method === 'deleteImportedAudio' || method === 'scanLocalAudio';
  }

  private isSync(plugin: string, method: string): boolean {
    if (plugin === 'FoliaNativePlayer') {
      return method === 'getSnapshot' || method === 'getAudioPipelineDiagnostics' ||
        method === 'getEqualizerState' || method === 'getInstrumentalState' ||
        method === 'getSpectrum';
    }
    if (plugin === 'FoliaPlayback') {
      return method === 'getQueueState' || method === 'consumeLikeOverrides';
    }
    return false;
  }

  private handleSync(plugin: string, method: string, args: Args): JsonObject {
    const engine = this.engine;
    if (plugin === 'FoliaNativePlayer') {
      if (method === 'getSnapshot') {
        return this.parseObject(engine ? engine.getSnapshotJson() : '{}');
      }
      if (method === 'getAudioPipelineDiagnostics') {
        return this.parseObject(engine ? engine.getDiagnosticsJson() : '{}');
      }
      if (method === 'getEqualizerState') {
        return {
          'preset': 'flat',
          'gains': [],
          'effects': this.emptyObject(),
          'available': false
        } as JsonObject;
      }
      if (method === 'getInstrumentalState') {
        return {
          'state': 'idle',
          'available': false,
          'cached': false
        } as JsonObject;
      }
      if (method === 'getSpectrum') {
        return {
          'bands': [],
          'timestamp': Date.now()
        } as JsonObject;
      }
    }
    if (plugin === 'FoliaPlayback') {
      if (method === 'getQueueState') {
        return {
          'songKey': this.queueSongKey,
          'lyrics': '',
          'queueJson': this.queueJson,
          'index': this.queueIndex,
          'playing': this.isEnginePlaying()
        } as JsonObject;
      }
      if (method === 'consumeLikeOverrides') {
        const overrides = this.parseObject(`{"overrides":${this.likeOverridesJson}}`);
        this.likeOverridesJson = '[]';
        return overrides;
      }
    }
    void args;
    return {} as JsonObject;
  }

  private parseObject(text: string): JsonObject {
    if (text.length === 0) {
      return this.emptyObject();
    }
    return JSON.parse(text) as JsonObject;
  }

  private emptyObject(): JsonObject {
    return {} as JsonObject;
  }

  private isEnginePlaying(): boolean {
    const engine = this.engine;
    if (!engine) {
      return false;
    }
    const snapshot = this.parseObject(engine.getSnapshotJson());
    return snapshot['playing'] === true;
  }

  private async handleAsync(invocation: NativeInvocation): Promise<void> {
    try {
      const result = await this.dispatch(invocation);
      this.resolve(invocation.id, true, result, '');
    } catch (err) {
      const error = err as BusinessError;
      console.error(`[FoliaBridge] ${invocation.plugin}.${invocation.method} failed: ${error.message}`);
      this.resolve(invocation.id, false, {} as JsonObject, error.message);
    }
  }

  private async dispatch(invocation: NativeInvocation): Promise<JsonObject> {
    if (invocation.plugin === 'FoliaNative') {
      return this.dispatchLocalAudio(invocation.method, invocation.args);
    }

    const engine = this.engine;
    if (!engine) {
      throw new Error('audio engine not initialized');
    }
    const method = invocation.method;
    const args = invocation.args;

    if (invocation.plugin === 'FoliaNativePlayer') {
      if (method === 'prepare') {
        const spec = new AudioOpenSpec();
        spec.url = this.readString(args, 'url');
        spec.filePath = this.readString(args, 'filePath');
        spec.startPositionMs = this.readNumber(args, 'startPositionMs');
        spec.volume = this.readNumber(args, 'volume');
        if (spec.volume <= 0) {
          spec.volume = 1;
        }
        spec.speed = this.readNumber(args, 'speed');
        if (spec.speed <= 0) {
          spec.speed = 1;
        }
        spec.repeatMode = this.readNumber(args, 'repeatMode');
        spec.songKey = this.readString(args, 'songKey');
        spec.sourceToken = this.readString(args, 'sourceToken');
        spec.autoplay = false;
        this.queueSongKey = spec.songKey;
        await engine.open(spec);
        return { 'ok': true } as JsonObject;
      }
      if (method === 'play') {
        await engine.play();
        return { 'ok': true } as JsonObject;
      }
      if (method === 'pause') {
        await engine.pause();
        return { 'ok': true } as JsonObject;
      }
      if (method === 'stop') {
        await engine.stop();
        return { 'ok': true } as JsonObject;
      }
      if (method === 'seek') {
        engine.seek(this.readNumber(args, 'positionMs'));
        return { 'ok': true } as JsonObject;
      }
      if (method === 'setVolume') {
        engine.setVolume(this.readNumber(args, 'volume'));
        return {} as JsonObject;
      }
      if (method === 'setSpeed') {
        engine.setSpeed(this.readNumber(args, 'speed'));
        return {} as JsonObject;
      }
      if (method === 'setRepeatMode') {
        engine.setRepeatMode(this.readNumber(args, 'repeatMode'));
        return {} as JsonObject;
      }
      if (method === 'release') {
        engine.release();
        return {} as JsonObject;
      }
      if (method === 'setEqualizer' || method === 'setSpectrumEnabled' ||
        method === 'setVocalCancelEnabled' || method === 'setVocalOnlyEnabled' ||
        method === 'setVocalTrackMode' || method === 'clearSeparationCache' ||
        method === 'setPrebuildTracksEnabled') {
        return { 'ok': false, 'reason': 'not implemented on HarmonyOS AVPlayer' } as JsonObject;
      }
      if (method === 'prepareSongTracks') {
        return { 'ok': false, 'reason': 'track separation unavailable' } as JsonObject;
      }
      return {} as JsonObject;
    }

    if (invocation.plugin === 'FoliaPlayback') {
      if (method === 'update') {
        const metadata = new MediaMetadata();
        metadata.title = this.readString(args, 'title');
        metadata.artist = this.readString(args, 'artist');
        metadata.album = this.readString(args, 'album');
        metadata.artworkUrl = this.readString(args, 'artworkUrl');
        metadata.songKey = this.readString(args, 'songKey');
        engine.setMetadata(metadata);
        return {} as JsonObject;
      }
      if (method === 'setState') {
        const state = this.readString(args, 'state');
        engine.setMirrorState(state, this.readNumber(args, 'positionMs'), this.readNumber(args, 'speed'));
        return {} as JsonObject;
      }
      if (method === 'setQueueMirror') {
        this.queueJson = this.readString(args, 'queueJson');
        this.queueIndex = this.readNumber(args, 'index');
        return {} as JsonObject;
      }
      if (method === 'setQueueMirrorIndex') {
        this.queueIndex = this.readNumber(args, 'index');
        return {} as JsonObject;
      }
      if (method === 'stop') {
        await engine.stop();
        return {} as JsonObject;
      }
      if (method === 'playFromQueue') {
        this.queueSongKey = this.readString(args, 'songKey');
        this.queueIndex = this.readNumber(args, 'index');
        return { 'ok': false, 'reason': 'queue playback uses the Web player' } as JsonObject;
      }
      if (method === 'requestSkip') {
        return { 'skipped': false } as JsonObject;
      }
      if (method === 'setLoopMode') {
        engine.setLoopMode(this.readString(args, 'mode'), this.readBoolean(args, 'shuffle'));
        return {} as JsonObject;
      }
      return {} as JsonObject;
    }

    return {} as JsonObject;
  }

  private async dispatchLocalAudio(method: string, args: Args): Promise<JsonObject> {
    const localAudio = this.localAudio;
    if (!localAudio) {
      throw new Error('local audio service not initialized');
    }
    if (method === 'localAudioServerPort') {
      return { 'port': await localAudio.ensureServer() } as JsonObject;
    }
    if (method === 'pickAudioFolder' || method === 'pickAudioFiles') {
      return localAudio.pickAudioFolder();
    }
    if (method === 'deleteImportedAudio') {
      return localAudio.deleteImportedAudio(this.readStringArray(args, 'refs'));
    }
    if (method === 'copyLocalAudio') {
      return localAudio.copyLocalAudio(this.readString(args, 'ref'),
        this.readString(args, 'fileName'), this.readNumber(args, 'fileSize'));
    }
    if (method === 'scanLocalAudio') {
      return localAudio.scanLocalAudio();
    }
    if (method === 'takeExternalAudioUris') {
      return localAudio.takeExternalAudioUris();
    }
    if (method === 'requestAllFilesAccess') {
      return { 'granted': false } as JsonObject;
    }
    if (method === 'httpRequest') {
      return this.handleHttpRequest(args);
    }
    if (method === 'registerRemoteAudio') {
      const audioUrl = this.readString(args, 'url');
      const headerSource = this.readObject(args, 'headers');
      const headerJson = headerSource ? JSON.stringify(headerSource) : '';
      const proxyUrl = localAudio.registerRemoteAudio(audioUrl, headerJson);
      return {
        'url': proxyUrl,
        'proxied': proxyUrl !== audioUrl
      } as JsonObject;
    }
    if (method === 'unregisterRemoteAudio') {
      localAudio.unregisterRemoteAudio(this.readString(args, 'url'));
      return { 'ok': true } as JsonObject;
    }
    if (method === 'openExternalUrl') {
      return this.openExternalUrl(this.readString(args, 'url'));
    }
    return { 'ok': false, 'reason': `unsupported FoliaNative.${method}` } as JsonObject;
  }

  /**
   * 外链交给系统浏览器。App 自己的页面是 https://localhost：文档 / 仓库 / 官网这类链接
   * 如果留在 ArkWeb 里跳，整个应用会被外站顶掉，而且 history 里没有上一条，回不来。
   * Index.ets 的 onLoadIntercept 也直接调它，所以不设 private。
   */
  async openExternalUrl(url: string): Promise<JsonObject> {
    if (!/^https?:\/\//i.test(url)) {
      return { 'ok': false, 'reason': `unsupported scheme: ${url}` } as JsonObject;
    }
    const context = this.context;
    if (!context) {
      throw new Error('openExternalUrl: context not initialized');
    }
    try {
      await context.openLink(url);
      return { 'ok': true, 'via': 'openLink' } as JsonObject;
    } catch (err) {
      // 没有能接这个地址的应用时 openLink 会抛；退回隐式 want 再试一次。
      const error = err as BusinessError;
      console.warn(`[FoliaBridge] openLink failed: ${error.code} ${error.message}`);
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: url
      };
      await context.startAbility(want);
      return { 'ok': true, 'via': 'startAbility' } as JsonObject;
    }
  }

  /**
   * 网页侧的原生 HTTP 桥（FoliaNative.httpRequest）。
   * 契约与安卓插件一致：文本响应回 bodyText，二进位回 bodyBase64，headers 统一成对象。
   * 音源脚本、在线导入都靠它绕开 ArkWeb 的 CORS。
   */
  private async handleHttpRequest(args: Args): Promise<JsonObject> {
    const url = this.readString(args, 'url');
    if (url.length === 0) {
      throw new Error('httpRequest: missing url');
    }
    const method = this.readString(args, 'method').toUpperCase();
    const headerSource = this.readObject(args, 'headers');
    const header: Record<string, string> = {};
    if (headerSource) {
      const keys = Object.keys(headerSource);
      for (let i = 0; i < keys.length; i++) {
        const value = headerSource[keys[i]];
        if (typeof value === 'string') {
          header[keys[i]] = value;
        }
      }
    }
    const bodyText = this.readString(args, 'bodyText');
    const bodyBase64 = this.readString(args, 'bodyBase64');
    let extraData: string | ArrayBuffer | undefined = undefined;
    if (bodyBase64.length > 0) {
      const decoded = new util.Base64Helper().decodeSync(bodyBase64, util.Type.BASIC);
      extraData = decoded.buffer as ArrayBuffer;
    } else if (bodyText.length > 0) {
      extraData = bodyText;
    }
    const requestedTimeout = this.readNumber(args, 'timeoutMs');
    const timeout = requestedTimeout > 0 ? Math.min(Math.max(requestedTimeout, 5000), 60000) : 20000;
    const startedAt = Date.now();
    const request = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: method === 'POST' ? http.RequestMethod.POST :
          method === 'PUT' ? http.RequestMethod.PUT :
            method === 'DELETE' ? http.RequestMethod.DELETE :
              method === 'HEAD' ? http.RequestMethod.HEAD : http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: timeout,
        readTimeout: timeout,
        usingCache: false,
        maxLimit: 8 * 1024 * 1024
      };
      if (extraData !== undefined) {
        options.extraData = extraData;
      }
      const response = await request.request(url, options);
      const upstream = response.header as Record<string, Object>;
      const outHeaders: JsonObject = {};
      const headerKeys = Object.keys(upstream);
      for (let i = 0; i < headerKeys.length; i++) {
        const value = upstream[headerKeys[i]];
        if (typeof value === 'string') {
          outHeaders[headerKeys[i]] = value;
        }
      }
      const result = response.result;
      const buffer = result instanceof ArrayBuffer ? result as ArrayBuffer : new ArrayBuffer(0);
      const contentType = this.findHeader(outHeaders, 'content-type').toLowerCase();
      const isText = contentType.length === 0 || contentType.startsWith('text/') ||
        contentType.includes('json') || contentType.includes('xml') ||
        contentType.includes('javascript') || contentType.includes('x-www-form-urlencoded');
      const out: JsonObject = {
        'status': response.responseCode,
        'headers': outHeaders,
        'byteLength': buffer.byteLength
      } as JsonObject;
      if (isText) {
        const decoder = util.TextDecoder.create('utf-8');
        out['bodyText'] = decoder.decodeToString(new Uint8Array(buffer));
      } else {
        out['bodyBase64'] = new util.Base64Helper().encodeToStringSync(new Uint8Array(buffer));
      }
      console.info(`[FoliaBridge][http] ${method} ${this.hostOf(url)} ${response.responseCode} ` +
        `${buffer.byteLength}B ${Date.now() - startedAt}ms`);
      return out;
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaBridge][http] ${method} ${this.hostOf(url)} failed after ` +
        `${Date.now() - startedAt}ms: ${error.code} ${error.message}`);
      throw new Error(`${error.code} ${error.message}`);
    } finally {
      request.destroy();
    }
  }

  /** 日志只留主机名：查询串里可能有登录凭据。 */
  private hostOf(url: string): string {
    let raw = url;
    const scheme = raw.indexOf('://');
    if (scheme >= 0) {
      raw = raw.substring(scheme + 3);
    }
    const slash = raw.indexOf('/');
    if (slash >= 0) {
      raw = raw.substring(0, slash);
    }
    const at = raw.lastIndexOf('@');
    if (at >= 0) {
      raw = raw.substring(at + 1);
    }
    return raw;
  }

  private findHeader(headers: JsonObject, name: string): string {
    const keys = Object.keys(headers);
    for (let i = 0; i < keys.length; i++) {
      if (keys[i].toLowerCase() === name) {
        const value = headers[keys[i]];
        return typeof value === 'string' ? value as string : '';
      }
    }
    return '';
  }

  private resolve(id: string, ok: boolean, result: JsonObject, error: string): void {
    const envelope: JsonObject = {
      'id': id,
      'ok': ok,
      'result': result,
      'error': error
    };
    this.runScript(`window.__FOLIA_NATIVE_RESOLVE__(${JSON.stringify(envelope)});`);
  }

  private onAudioEvent(event: AudioEvent): void {
    const envelope: JsonObject = {
      'plugin': 'FoliaNativePlayer',
      'event': 'foliaNativePlayer',
      'payload': event as Object
    };
    this.runScript(`window.__FOLIA_NATIVE_EMIT__(${JSON.stringify(envelope)});`);
    /*
     * 推进队列在 Web 那边（原生没有队列，播完只发 ended）。页面在后台会停掉 Web 的计时器，
     * 停了这条 ended 就送不到 —— 所以出声状态一变就告诉页面：还在出声，Web 得继续跑。
     */
    const playing = this.isEnginePlaying();
    if (playing !== this.lastNotifiedPlaying) {
      this.lastNotifiedPlaying = playing;
      if (this.playStateSink) {
        this.playStateSink(playing);
      }
    }
  }

  private onNativeControl(command: string, positionMs: number): void {
    this.lastCommand = command;
    const payload: JsonObject = {
      'command': command,
      'positionMs': positionMs
    };
    const envelope: JsonObject = {
      'plugin': 'FoliaPlayback',
      'event': 'foliaPlaybackCommand',
      'payload': payload
    };
    this.runScript(`window.__FOLIA_NATIVE_EMIT__(${JSON.stringify(envelope)});`);
  }

  private runScript(script: string): void {
    const send = this.sendToWeb;
    if (!send) {
      return;
    }
    try {
      send(script);
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaBridge] runJavaScript failed: ${error.code} ${error.message}`);
    }
  }
}
