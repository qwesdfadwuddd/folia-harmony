/*
 * Folia HarmonyOS Capacitor shim (stage 1)
 *
 * The original Android app runs inside a Capacitor WebView. The Web bundle
 * imports Capacitor core itself, so this file only has to:
 *   1. make the core think it is on Android,
 *   2. provide harmless stubs for the Folia native plugins,
 *   3. keep the page offline (no aistudiocdn / CDN requests).
 *
 * It intentionally runs as a classic script before the module entry.
 */
(function () {
  'use strict';

  var LOG_PREFIX = '[CapShim]';
  var errors = [];
  window.__FOLIA_SHIM__ = { version: 'stage2', errors: errors, native: false };
  window.__FOLIA_JS_ERRORS__ = errors;

  var nativePending = {};
  var nativeSeq = 0;
  var nativeEventLog = [];
  var nativeListeners = { FoliaNativePlayer: {}, FoliaPlayback: {}, FoliaNative: {} };
  window.__FOLIA_NATIVE_EVENTS__ = nativeEventLog;

  // FoliaNative methods that are implemented by the HarmonyOS bridge. Other
  // FoliaNative calls keep using the harmless JS stubs below.
  var NATIVE_FOLIA_METHODS = {
    pickAudioFolder: true,
    pickAudioFiles: true,
    localAudioServerPort: true,
    copyLocalAudio: true,
    deleteImportedAudio: true,
    scanLocalAudio: true,
    takeExternalAudioUris: true,
    requestAllFilesAccess: true,
    httpRequest: true,
    registerRemoteAudio: true,
    unregisterRemoteAudio: true,
    openExternalUrl: true
  };

  function nativeBridge() {
    var bridge = window.FoliaNativeBridge;
    if (bridge && typeof bridge.post === 'function') {
      window.__FOLIA_SHIM__.native = true;
      return bridge;
    }
    window.__FOLIA_SHIM__.native = false;
    return null;
  }

  function nativeAvailable() {
    return nativeBridge() !== null;
  }

  function addNativeListener(plugin, eventName, callback) {
    var group = nativeListeners[plugin];
    if (!group) {
      group = {};
      nativeListeners[plugin] = group;
    }
    var list = group[eventName];
    if (!list) {
      list = [];
      group[eventName] = list;
    }
    list.push(callback);
    return {
      remove: function () {
        var index = list.indexOf(callback);
        if (index >= 0) {
          list.splice(index, 1);
        }
        return Promise.resolve();
      }
    };
  }

  function callNative(plugin, method, args) {
    var bridge = nativeBridge();
    if (!bridge) {
      return null;
    }
    var id = 'n' + (++nativeSeq) + '.' + Date.now().toString(36);
    var message = {
      id: id,
      plugin: plugin,
      method: method,
      args: args === undefined || args === null ? {} : args
    };
    var text;
    try {
      text = bridge.post(JSON.stringify(message));
    } catch (e) {
      warn('native post failed', method, e);
      return Promise.reject(e);
    }
    var response;
    try {
      response = JSON.parse(text);
    } catch (e) {
      warn('native response parse failed', method, text, e);
      return Promise.reject(new Error('bad native response'));
    }
    if (response && response.sync) {
      if (response.ok === false) {
        return Promise.reject(new Error(response.error || 'native error'));
      }
      return Promise.resolve(response.result === undefined ? {} : response.result);
    }
    if (!response || !response.accepted) {
      return Promise.reject(new Error('native rejected ' + method));
    }
    return new Promise(function (resolve, reject) {
      var timeoutMs = plugin === 'FoliaNative' ? 180000 : 20000;
      var timer = setTimeout(function () {
        delete nativePending[id];
        reject(new Error('native timeout: ' + plugin + '.' + method));
      }, timeoutMs);
      nativePending[id] = { resolve: resolve, reject: reject, timer: timer };
    });
  }

  window.__FOLIA_NATIVE_RESOLVE__ = function (envelope) {
    if (!envelope || !envelope.id) {
      return;
    }
    var pending = nativePending[envelope.id];
    if (!pending) {
      return;
    }
    delete nativePending[envelope.id];
    clearTimeout(pending.timer);
    if (envelope.ok) {
      pending.resolve(envelope.result === undefined ? {} : envelope.result);
    } else {
      pending.reject(new Error(envelope.error || 'native error'));
    }
  };

  window.__FOLIA_NATIVE_EMIT__ = function (envelope) {
    if (!envelope || !envelope.plugin || !envelope.event) {
      return;
    }
    var entry = {
      t: Date.now(),
      plugin: envelope.plugin,
      event: envelope.event,
      payload: envelope.payload
    };
    nativeEventLog.push(entry);
    if (nativeEventLog.length > 200) {
      nativeEventLog.splice(0, nativeEventLog.length - 200);
    }
    var group = nativeListeners[envelope.plugin];
    if (!group) {
      return;
    }
    var list = group[envelope.event];
    if (!list) {
      return;
    }
    list.slice().forEach(function (callback) {
      try {
        callback(envelope.payload);
      } catch (e) {
        warn('native listener failed', envelope.plugin, envelope.event, e);
      }
    });
  };

  function log() {
    try {
      var args = Array.prototype.slice.call(arguments);
      args.unshift(LOG_PREFIX);
      console.log.apply(console, args);
    } catch (e) {
      /* ignore */
    }
  }

  function warn() {
    try {
      var args = Array.prototype.slice.call(arguments);
      args.unshift(LOG_PREFIX);
      console.warn.apply(console, args);
    } catch (e) {
      /* ignore */
    }
  }

  function short(value) {
    try {
      if (value === undefined) return 'undefined';
      var text = JSON.stringify(value);
      if (text === undefined) return String(value);
      return text.length > 500 ? text.slice(0, 500) + '...' : text;
    } catch (e) {
      return String(value);
    }
  }

  function insets() {
    return { top: 0, right: 0, bottom: 0, left: 0, statusBarHeight: 0, navigationBarHeight: 0 };
  }

  function deviceInfo() {
    return {
      platform: 'android',
      isAndroid: true,
      isCapacitorAndroid: true,
      manufacturer: 'HUAWEI',
      model: 'Pura 70 Pro',
      osVersion: '12',
      sdkInt: 31,
      appId: 'top.izuna.foliamajor',
      version: '0.7.29.1',
      build: '7290001'
    };
  }

  function emptyQueue() {
    return {
      songs: [],
      queue: [],
      currentIndex: -1,
      index: -1,
      currentSong: null,
      isPlaying: false,
      playing: false,
      position: 0,
      positionMs: 0,
      duration: 0,
      durationMs: 0,
      loopMode: 'list',
      shuffle: false
    };
  }

  function resultFor(name, method, args) {
    var first = args && args.length > 0 ? args[0] : undefined;

    if (name === 'FoliaNative') {
      switch (method) {
        case 'getPhoneInsets':
          return insets();
        case 'getStatusBarHeight':
          return { height: 0 };
        case 'getNavigationBarHeight':
          return { height: 0 };
        case 'localAudioServerPort':
          return { port: 0 };
        case 'getBackgroundThemeResult':
          return null;
        case 'getVideoLayerFile':
          return { has: false };
        case 'pickVideoLayerFile':
          return { picked: false };
        case 'downloadVideoLayerFile':
          return { stored: false, error: 'not available on HarmonyOS' };
        case 'getAppInfo':
        case 'getDeviceInfo':
          return deviceInfo();
        case 'getDeviceType':
          return { type: 'phone' };
        case 'getPlatform':
          return { platform: 'android' };
        case 'isTablet':
          return false;
        case 'isPhone':
          return true;
        case 'exitApp':
          return {};
        case 'openUrl':
          return { opened: (first && first.url) || '', fellBack: true };
        case 'showToast':
        case 'setImmersive':
        case 'setPhoneFitLayout':
        case 'syncNow':
        case 'clearCache':
        case 'setGatewayCredentials':
          return {};
        case 'getPhoneFitLayout':
          return { enabled: false, orientation: 'portrait' };
        case 'setAiConfig':
          return { ok: true };
        case 'getAiConfig':
          return null;
        case 'httpRequest':
          return { status: 0, bodyText: '', bodyBase64: '', headers: {} };
        case 'cacheAudioFromUrl':
          return { stored: 0 };
        case 'getCacheInfo':
          return { size: 0, count: 0 };
        case 'getGatewayCredentials':
          return null;
        case 'cookiesSet':
        case 'cookiesRemove':
          return {};
        case 'cookiesGetAll':
          return {};
        default:
          return {};
      }
    }

    if (name === 'FoliaMods') {
      switch (method) {
        case 'getState':
        case 'list':
        case 'getStatus':
          return { available: false, path: null, version: null, candidates: [], mods: [], installed: [] };
        default:
          return {};
      }
    }

    if (name === 'FoliaPlayback' || name === 'FoliaNativePlayer') {
      switch (method) {
        case 'getQueueState':
          return {
            songKey: null,
            lyrics: null,
            queueJson: '',
            index: -1,
            queue: [],
            playing: false
          };
        case 'getSnapshot':
          return {
            url: '',
            songKey: null,
            sourceToken: null,
            positionMs: 0,
            durationMs: 0,
            playing: false,
            buffering: false,
            speed: 1,
            hasSource: false,
            nativeMediaLive: false
          };
        case 'getAudioPipelineDiagnostics':
        case 'getEqualizerState':
        case 'getInstrumentalState':
        case 'getSpectrum':
          return {};
        case 'consumeLikeOverrides':
          return { overrides: [] };
        case 'requestSkip':
          return { skipped: false };
        case 'playFromQueue':
          return { ok: false };
        case 'getState':
        case 'getPlaybackState':
          return {
            isPlaying: false,
            playing: false,
            position: 0,
            positionMs: 0,
            duration: 0,
            durationMs: 0,
            currentSong: null
          };
        default:
          return {};
      }
    }

    if (name === 'FoliaAutomixModels') {
      return { models: [], beat_this: false, scnet: false, available: false };
    }
    if (name === 'FoliaLyricon') {
      return { enabled: false, connected: false, supported: false };
    }
    if (name === 'FoliaColorOsLyrics') {
      return { supported: false, enabled: false };
    }
    if (name === 'FoliaQishui' || name === 'FoliaBilibili' || name === 'FoliaSpotify' ||
        name === 'FoliaYtm' || name === 'FoliaLanCast') {
      return { ok: false, error: { code: 'unavailable', message: 'Not available in this build' } };
    }
    if (name === 'FoliaWallpaper') {
      return {};
    }

    if (name === 'App') {
      switch (method) {
        case 'getInfo':
          return {
            appId: 'top.izuna.foliamajor',
            name: 'Folia',
            version: '0.7.29.1',
            build: '7290001',
            platform: 'android'
          };
        case 'getState':
          return { isActive: true };
        case 'getLaunchUrl':
          return { url: '' };
        default:
          return {};
      }
    }

    if (name === 'Browser') {
      return { opened: (first && first.url) || '' };
    }

    if (name === 'Filesystem') {
      switch (method) {
        case 'readFile':
          return { data: '' };
        case 'writeFile':
          return { uri: 'folia://stub' };
        case 'mkdir':
        case 'rmdir':
        case 'deleteFile':
          return { uri: 'folia://stub' };
        case 'stat':
          return { type: 'file', size: 0, mtime: 0, uri: 'folia://stub' };
        default:
          return {};
      }
    }

    if (name === 'Preferences') {
      switch (method) {
        case 'get':
          return { value: null };
        case 'keys':
          return { keys: [] };
        case 'remove':
        case 'clear':
        case 'set':
          return {};
        default:
          return {};
      }
    }

    return {};
  }

  function makeStub(name) {
    var target = {};
    return new Proxy(target, {
      get: function (t, prop) {
        if (prop === 'then') {
          return undefined;
        }
        if (prop === 'toJSON') {
          return function () {
            return {};
          };
        }
        if (prop === Symbol.toStringTag) {
          return name;
        }
        if (prop === 'addListener') {
          return function (eventName, callback) {
            log(name + '.addListener', eventName);
            if ((name === 'FoliaNativePlayer' || name === 'FoliaPlayback') && nativeAvailable() &&
                typeof callback === 'function') {
              return Promise.resolve(addNativeListener(name, String(eventName), callback));
            }
            if (name === 'FoliaNative' && typeof callback === 'function') {
              if (eventName === 'phoneInsets') {
                setTimeout(function () {
                  try {
                    callback(insets());
                  } catch (e) {
                    warn('phoneInsets listener failed', e);
                  }
                }, 0);
              }
              // 前后台事件（appBackground）由 Index.ets 用 __FOLIA_NATIVE_EMIT__ 推过来，
              // 必须真的挂上监听，否则 Web 侧永远收不到。
              return Promise.resolve(addNativeListener(name, String(eventName), callback));
            }
            if (name === 'App' && eventName === 'appStateChange' && typeof callback === 'function') {
              setTimeout(function () {
                try {
                  callback({ isActive: true });
                } catch (e) {
                  /* ignore */
                }
              }, 0);
            }
            return Promise.resolve({
              remove: function () {
                return Promise.resolve();
              }
            });
          };
        }
        if (prop === 'removeListener' || prop === 'removeAllListeners') {
          return function () {
            return Promise.resolve();
          };
        }
        if (typeof prop === 'string' && prop.charAt(0) === '_') {
          return undefined;
        }
        return function () {
          var args = Array.prototype.slice.call(arguments);
          var method = String(prop);
          if ((name === 'FoliaNativePlayer' || name === 'FoliaPlayback') && nativeAvailable()) {
            var arg = args.length > 0 ? args[0] : {};
            if (typeof arg === 'number') {
              arg = method === 'seek' ? { positionMs: arg } : { value: arg };
            }
            var hot = isHotCall(name, method);
            var promise = hot
              ? callHotNative(name, method, arg === undefined ? {} : arg)
              : callNative(name, method, arg === undefined ? {} : arg);
            if (promise) {
              // 播放页每帧都会拉 getSpectrum/getSnapshot：序列化结果再写一条控制台日志，
              // 在手机上等于每帧多一次 JSON.stringify + 一次跨进程日志，纯属拖慢渲染。
              if (hot) {
                return promise;
              }
              return promise.then(function (result) {
                log(name + '.' + method, short(args), '->', short(result));
                return result;
              }, function (err) {
                warn(name + '.' + method + ' failed', err && err.message ? err.message : err);
                throw err;
              });
            }
          }
          if (name === 'FoliaNative' && nativeAvailable() && NATIVE_FOLIA_METHODS[method]) {
            var nativeArg = args.length > 0 && args[0] !== undefined ? args[0] : {};
            var nativePromise = callNative(name, method, nativeArg);
            if (nativePromise) {
              return nativePromise.then(function (result) {
                log(name + '.' + method, short(args), '->', short(result));
                return result;
              }, function (err) {
                warn(name + '.' + method + ' failed', err && err.message ? err.message : err);
                throw err;
              });
            }
          }
          // 外链要走系统浏览器。下面的 Browser.open 桩只会回一个「打开了」的假结果 —— 用户点了
          // 什么都没发生；而留在 ArkWeb 里跳会把应用自己的页面整页换成外站，还回不来。
          if (name === 'Browser' && method === 'open' && nativeAvailable() && args.length > 0 && args[0]) {
            var link = args[0].url;
            return callNative('FoliaNative', 'openExternalUrl', { url: link }).then(function () {
              log('Browser.open ->', link);
              return { opened: link };
            }, function (err) {
              warn('Browser.open failed', err && err.message ? err.message : err);
              return { opened: '' };
            });
          }
          var result = resultFor(name, method, args);
          log(name + '.' + method, short(args), '->', short(result));
          return Promise.resolve(result);
        };
      }
    });
  }

  function isHotCall(name, method) {
    return (name === 'FoliaNativePlayer' && (method === 'getSpectrum' || method === 'getSnapshot')) ||
      (name === 'FoliaPlayback' && method === 'getQueueState');
  }

  // 播放页以 ~60Hz 轮询 getSpectrum/getSnapshot。32ms 内的重复调用直接复用上一次
  // 未完成的 Promise，调用方仍可逐帧拿数据，但跨 JSBridge（CEF IPC）调用量减半，
  // 减少渲染线程的序列化与日志开销。
  //
  // 「低功耗模式」打开时把窗口拉到 96ms（≈10Hz）：频谱/快照只用来驱动背景动效，
  // 10Hz 的更新肉眼几乎无感，但跨桥 IPC 与渲染线程唤醒次数再降一个数量级。
  // 开关标记由 Web 设置页写进同一个 localStorage（键 low_power_mode），这里每秒读一次。
  //
  // 「120 帧档位」单独压一档到 48ms（≈21Hz）：这一档每帧都去要频谱，跨桥调用是别的档位的
  // 两倍，而背景动效并不需要跟着翻倍。档位同样从 localStorage 读（键 visualizer_frame_rate）。
  var hotCallCache = {};
  var HOT_CALL_MIN_INTERVAL_MS = 32;
  var HOT_CALL_MIN_INTERVAL_HIGH_REFRESH_MS = 48;
  var HOT_CALL_MIN_INTERVAL_LOW_POWER_MS = 96;
  var lowPowerFlagCache = { at: 0, enabled: false };
  var highRefreshFlagCache = { at: 0, enabled: false };

  function isLowPowerMode() {
    var now = Date.now();
    if (now - lowPowerFlagCache.at < 1000) {
      return lowPowerFlagCache.enabled;
    }
    var enabled = false;
    try {
      enabled = window.localStorage.getItem('low_power_mode') === '1';
    } catch (error) {
      enabled = false;
    }
    lowPowerFlagCache = { at: now, enabled: enabled };
    return enabled;
  }

  function isHighRefreshTier() {
    var now = Date.now();
    if (now - highRefreshFlagCache.at < 1000) {
      return highRefreshFlagCache.enabled;
    }
    var enabled = false;
    try {
      enabled = window.localStorage.getItem('visualizer_frame_rate') === '120';
    } catch (error) {
      enabled = false;
    }
    highRefreshFlagCache = { at: now, enabled: enabled };
    return enabled;
  }

  function hotCallMinIntervalMs() {
    if (isLowPowerMode()) {
      return HOT_CALL_MIN_INTERVAL_LOW_POWER_MS;
    }
    return isHighRefreshTier() ? HOT_CALL_MIN_INTERVAL_HIGH_REFRESH_MS : HOT_CALL_MIN_INTERVAL_MS;
  }

  function callHotNative(plugin, method, args) {
    var key = plugin + '.' + method;
    var now = Date.now();
    var minInterval = hotCallMinIntervalMs();
    var entry = hotCallCache[key];
    if (entry && now - entry.at < minInterval) {
      return entry.promise;
    }
    var promise = callNative(plugin, method, args);
    if (!promise) {
      return null;
    }
    hotCallCache[key] = { at: now, promise: promise };
    return promise;
  }

  var KNOWN_PLUGINS = {
    App: true,
    Browser: true,
    CapacitorCookies: true,
    CapacitorHttp: true,
    Device: true,
    Filesystem: true,
    Haptics: true,
    Keyboard: true,
    Network: true,
    Preferences: true,
    ScreenOrientation: true,
    Share: true,
    SplashScreen: true,
    StatusBar: true,
    Toast: true,
    FoliaAutomixModels: true,
    FoliaBilibili: true,
    FoliaColorOsLyrics: true,
    FoliaEngines: true,
    FoliaLanCast: true,
    FoliaLyricon: true,
    FoliaMods: true,
    FoliaNative: true,
    FoliaNativePlayer: true,
    FoliaPlayback: true,
    FoliaQishui: true,
    FoliaSpotify: true,
    FoliaWallpaper: true,
    FoliaYtm: true
  };

  var WEB_ALLOWED = {
    App: true,
    CapacitorCookies: true,
    CapacitorHttp: true,
    Device: true,
    Filesystem: true,
    Network: true,
    Preferences: true
  };

  var stubCache = {};
  function installStub(name) {
    if (!stubCache[name]) {
      stubCache[name] = makeStub(name);
    }
    try {
      cap.Plugins[name] = stubCache[name];
    } catch (e) {
      /* ignore */
    }
    return stubCache[name];
  }

  var cap = window.Capacitor = window.Capacitor || {};
  window.CapacitorCustomPlatform = window.CapacitorCustomPlatform || { name: 'android' };

  var plugins = {};
  var pluginsProxy = new Proxy(plugins, {
    get: function (target, prop) {
      if (typeof prop !== 'string') {
        return target[prop];
      }
      if (target[prop]) {
        return target[prop];
      }
      if (KNOWN_PLUGINS[prop]) {
        return installStub(prop);
      }
      return undefined;
    },
    set: function (target, prop, value) {
      target[prop] = value;
      return true;
    },
    has: function (target, prop) {
      return (typeof prop === 'string' && (!!target[prop] || !!KNOWN_PLUGINS[prop]));
    }
  });
  cap.Plugins = pluginsProxy;

  var nativeRegister = null;
  function registerPlugin(name, impl) {
    if (typeof name !== 'string') {
      return installStub('UnknownPlugin');
    }
    if (name.indexOf('Folia') === 0) {
      log('register', name, '(stub)');
      return installStub(name);
    }
    if (nativeRegister && impl && WEB_ALLOWED[name] && (impl.web || impl.android)) {
      try {
        var proxy = nativeRegister(name, impl);
        log('register', name, '(web implementation)');
        return proxy;
      } catch (e) {
        warn('register ' + name + ' failed, using stub', e);
      }
    }
    log('register', name, '(stub)');
    return installStub(name);
  }

  Object.defineProperty(cap, 'registerPlugin', {
    configurable: true,
    enumerable: true,
    get: function () {
      return registerPlugin;
    },
    set: function (fn) {
      nativeRegister = fn;
    }
  });

  Object.defineProperty(cap, 'getPlatform', {
    configurable: true,
    enumerable: true,
    get: function () {
      return function () {
        return 'android';
      };
    },
    set: function () {
      /* core assignment is intentionally ignored */
    }
  });

  Object.defineProperty(cap, 'isNativePlatform', {
    configurable: true,
    enumerable: true,
    get: function () {
      return function () {
        return true;
      };
    },
    set: function () {
      /* core assignment is intentionally ignored */
    }
  });

  Object.defineProperty(cap, 'isPluginAvailable', {
    configurable: true,
    enumerable: true,
    get: function () {
      return function () {
        return true;
      };
    },
    set: function () {
      /* core assignment is intentionally ignored */
    }
  });

  function showFatal(title, detail) {
    try {
      var id = '__folia_shim_error__';
      var box = document.getElementById(id);
      if (!box) {
        box = document.createElement('div');
        box.id = id;
        box.style.cssText = [
          'position:fixed', 'z-index:2147483647', 'left:8px', 'right:8px', 'top:8px',
          'max-height:45vh', 'overflow:auto', 'padding:10px 12px', 'border-radius:10px',
          'background:rgba(127,29,29,.94)', 'color:#fff', 'font:12px/1.45 monospace',
          'white-space:pre-wrap', 'box-shadow:0 8px 30px rgba(0,0,0,.45)',
          'pointer-events:none'
        ].join(';');
        (document.body || document.documentElement).appendChild(box);
      }
      box.textContent = title + '\n' + (detail || '');
    } catch (e) {
      /* ignore */
    }
  }

  window.addEventListener('error', function (event) {
    var message = event && event.message ? event.message : 'Unknown script error';
    var source = event && event.filename ? event.filename : '';
    var line = event && event.lineno ? event.lineno : 0;
    errors.push(message + ' @ ' + source + ':' + line);
    console.error('[CapShim][jsError]', message, source, line);
    if (/Failed to fetch dynamically imported module|Importing a module script failed|Unable to resolve module|is not defined/i.test(message)) {
      showFatal('Folia Web boot error', message + '\n' + source + ':' + line);
    }
  });

  window.addEventListener('unhandledrejection', function (event) {
    var reason = event && event.reason;
    var message = reason && reason.message ? reason.message : String(reason);
    errors.push('unhandledrejection: ' + message);
    console.error('[CapShim][rejection]', reason);
  });

  setTimeout(function () {
    var root = document.getElementById('root') || document.getElementById('app');
    var splash = document.getElementById('app-splash');
    if (splash && (!root || root.children.length === 0)) {
      showFatal('Folia did not mount within 12s', 'rootChildren=' + (root ? root.children.length : -1) +
        '\njsErrors=' + errors.length + '\n' + errors.slice(-5).join('\n'));
    }
  }, 12000);

  window.__FOLIA_TEST__ = {
    native: nativeAvailable,
    playTone: function (url, songKey, token) {
      if (!nativeAvailable()) {
        return Promise.reject(new Error('FoliaNativeBridge is unavailable'));
      }
      var key = songKey || 'diag-tone';
      var sourceToken = token || ('w:diag.' + Date.now().toString(36));
      return callNative('FoliaNativePlayer', 'prepare', {
        url: url,
        startPositionMs: 0,
        repeatMode: 0,
        songKey: key,
        sourceToken: sourceToken
      }).then(function () {
        return callNative('FoliaNativePlayer', 'play', {});
      });
    },
    pause: function () {
      return callNative('FoliaNativePlayer', 'pause', {});
    },
    stop: function () {
      return callNative('FoliaNativePlayer', 'stop', {});
    },
    snapshot: function () {
      return callNative('FoliaNativePlayer', 'getSnapshot', {});
    },
    events: function () {
      return nativeEventLog.slice(0);
    },
    addListener: function (plugin, event, callback) {
      return addNativeListener(plugin, event, callback);
    },
    call: function (plugin, method, args) {
      return callNative(plugin, method, args || {});
    },
    pickAudio: function () {
      return callNative('FoliaNative', 'pickAudioFiles', {});
    },
    localPort: function () {
      return callNative('FoliaNative', 'localAudioServerPort', {});
    },
    importedTracks: function () {
      return callNative('FoliaNative', 'scanLocalAudio', {});
    },
    nativeInfo: function () {
      return {
        available: nativeAvailable(),
        shim: window.__FOLIA_SHIM__,
        events: nativeEventLog.length,
        last: nativeEventLog.length > 0 ? nativeEventLog[nativeEventLog.length - 1] : null
      };
    }
  };

  log('shim ready; platform=android; plugins=' + Object.keys(KNOWN_PLUGINS).length +
    '; native=' + nativeAvailable());
})();
