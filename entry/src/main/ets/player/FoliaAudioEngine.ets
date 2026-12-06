/*
 * Folia HarmonyOS audio engine.
 *
 * Owns the single AVPlayer instance used by the Web UI and translates the
 * Android plugin contract (FoliaNativePlayer / FoliaPlayback) into AVPlayer
 * state, progress and media-session events.
 */
import { media } from '@kit.MediaKit';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import resourceManager from '@ohos.resourceManager';
import { BusinessError } from '@kit.BasicServicesKit';

export class MediaMetadata {
  title: string = '';
  artist: string = '';
  album: string = '';
  artworkUrl: string = '';
  songKey: string = '';
}

export class AudioOpenSpec {
  url: string = '';
  filePath: string = '';
  startPositionMs: number = 0;
  autoplay: boolean = false;
  volume: number = 1;
  speed: number = 1;
  repeatMode: number = 0;
  songKey: string = '';
  sourceToken: string = '';
}

export class AudioEvent {
  type: string = '';
  songKey: string = '';
  sourceToken: string = '';
  positionMs: number = 0;
  durationMs: number = 0;
  wallMs: number = 0;
  playing: boolean = false;
  buffering: boolean = false;
  message: string = '';
  url: string = '';
}

export type AudioEventSink = (event: AudioEvent) => void;
export type AudioControlSink = (command: string, positionMs: number) => void;

const LOCAL_HTTPS: string = 'https://localhost/';
const LOCAL_HTTP: string = 'http://localhost/';
const FILE_SCHEME: string = 'file://';

export class FoliaAudioEngine {
  private context: common.UIAbilityContext;
  private player: media.AVPlayer | null = null;
  private openFile: fs.File | null = null;
  private rawFdPath: string = '';
  private session: avSession.AVSession | null = null;
  private sessionStarted: boolean = false;
  private backgroundActive: boolean = false;
  private eventSink: AudioEventSink = (event: AudioEvent): void => {
  };
  private controlSink: AudioControlSink = (command: string, positionMs: number): void => {
  };

  private metadata: MediaMetadata = new MediaMetadata();
  private playerGeneration: number = 0;
  private pendingSeekMs: number = -1;
  private autoPlayPending: boolean = false;
  private playAfterSeek: boolean = false;
  private tickTimer: number = -1;

  private currentUrl: string = '';
  private currentFilePath: string = '';
  private currentSongKey: string = '';
  private currentSourceToken: string = '';
  private durationMs: number = 0;
  private positionMs: number = 0;
  private volume: number = 1;
  private speed: number = 1;
  private repeatMode: number = 0;
  private isPlaying: boolean = false;
  private isBuffering: boolean = false;
  private lastError: string = '';

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.setupSession();
  }

  setEventSink(sink: AudioEventSink): void {
    this.eventSink = sink;
  }

  setControlSink(sink: AudioControlSink): void {
    this.controlSink = sink;
  }

  private setupSession(): void {
    avSession.createAVSession(this.context, 'folia-harmony', 'audio').then((session: avSession.AVSession) => {
      this.session = session;
      this.sessionStarted = true;
      session.on('play', () => {
        this.play().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] session play failed: ${err.code} ${err.message}`);
        });
        this.controlSink('play', 0);
      });
      session.on('pause', () => {
        this.pause().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] session pause failed: ${err.code} ${err.message}`);
        });
        this.controlSink('pause', 0);
      });
      session.on('stop', () => {
        this.stop().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] session stop failed: ${err.code} ${err.message}`);
        });
        this.controlSink('stop', 0);
      });
      session.on('playNext', () => {
        this.controlSink('next', 0);
      });
      session.on('playPrevious', () => {
        this.controlSink('previous', 0);
      });
      session.on('seek', (timeMs: number) => {
        this.seek(timeMs);
        this.controlSink('seek', timeMs);
      });
      session.activate().then(() => {
        this.updateSessionMetadata();
        this.updateSessionState();
        console.info('[FoliaAudio] AVSession ready');
      }).catch((err: BusinessError) => {
        console.warn(`[FoliaAudio] AVSession activate failed: ${err.code} ${err.message}`);
      });
    }).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] AVSession create failed: ${err.code} ${err.message}`);
    });
  }

  private emit(type: string): void {
    const event = new AudioEvent();
    event.type = type;
    event.songKey = this.currentSongKey;
    event.sourceToken = this.currentSourceToken;
    event.positionMs = Math.max(0, Math.round(this.positionMs));
    event.durationMs = Math.max(0, Math.round(this.durationMs));
    event.wallMs = Date.now();
    event.playing = this.isPlaying;
    event.buffering = this.isBuffering;
    event.url = this.currentUrl;
    if (type === 'error') {
      event.message = this.lastError;
    }
    try {
      this.eventSink(event);
    } catch (err) {
      console.warn(`[FoliaAudio] event sink failed: ${JSON.stringify(err)}`);
    }
    this.updateSessionState();
  }

  private startTicker(): void {
    if (this.tickTimer >= 0) {
      return;
    }
    this.tickTimer = setInterval(() => {
      this.tick();
    }, 250);
  }

  private stopTicker(): void {
    if (this.tickTimer >= 0) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
  }

  private tick(): void {
    const player = this.player;
    if (!player || !this.isPlaying) {
      return;
    }
    try {
      this.positionMs = player.currentTime;
      if (player.duration > 0) {
        this.durationMs = player.duration;
      }
    } catch (err) {
      return;
    }
    this.emit('playing');
  }

  async open(spec: AudioOpenSpec): Promise<void> {
    const generation = ++this.playerGeneration;
    this.currentUrl = spec.url;
    this.currentFilePath = spec.filePath;
    this.currentSongKey = spec.songKey;
    this.currentSourceToken = spec.sourceToken;
    this.positionMs = Math.max(0, spec.startPositionMs);
    this.pendingSeekMs = spec.startPositionMs > 0 ? Math.round(spec.startPositionMs) : -1;
    this.autoPlayPending = spec.autoplay;
    this.playAfterSeek = false;
    this.volume = Math.min(1, Math.max(0, spec.volume));
    this.speed = Math.min(4, Math.max(0.1, spec.speed));
    this.repeatMode = spec.repeatMode;
    this.durationMs = 0;
    this.isPlaying = false;
    this.isBuffering = true;
    this.lastError = '';

    await this.closePlayer();
    if (generation !== this.playerGeneration) {
      return;
    }

    console.info(`[FoliaAudio] open url=${spec.url} file=${spec.filePath} songKey=${spec.songKey} ` +
      `token=${spec.sourceToken} start=${spec.startPositionMs} autoplay=${spec.autoplay}`);

    let player: media.AVPlayer;
    try {
      player = await media.createAVPlayer();
    } catch (err) {
      const error = err as BusinessError;
      this.fail(generation, `createAVPlayer failed: ${error.code} ${error.message}`);
      return;
    }
    if (generation !== this.playerGeneration) {
      try {
        await player.release();
      } catch (err) {
        // ignore stale release errors
      }
      return;
    }
    this.player = player;
    this.bindPlayer(player, generation);

    try {
      if (spec.filePath.length > 0) {
        this.openLocalFile(player, spec.filePath);
      } else if (spec.url.startsWith(LOCAL_HTTPS) || spec.url.startsWith(LOCAL_HTTP)) {
        this.openRawFile(player, spec.url);
      } else if (spec.url.startsWith(FILE_SCHEME)) {
        this.openLocalFile(player, this.decodeFileUrl(spec.url));
      } else if (spec.url.length > 0) {
        player.url = spec.url;
      } else {
        this.fail(generation, 'prepare called without url or filePath');
        return;
      }
      this.emit('buffering');
    } catch (err) {
      const error = err as BusinessError;
      this.fail(generation, `open source failed: ${error.code} ${error.message}`);
    }
  }

  private decodeFileUrl(url: string): string {
    let path = url.substring(FILE_SCHEME.length);
    try {
      path = decodeURIComponent(path);
    } catch (err) {
      // keep path as is
    }
    return path;
  }

  private localRawPath(url: string): string {
    let raw = '';
    if (url.startsWith(LOCAL_HTTPS)) {
      raw = url.substring(LOCAL_HTTPS.length);
    } else if (url.startsWith(LOCAL_HTTP)) {
      raw = url.substring(LOCAL_HTTP.length);
    }
    const hashIndex = raw.indexOf('#');
    if (hashIndex >= 0) {
      raw = raw.substring(0, hashIndex);
    }
    const queryIndex = raw.indexOf('?');
    if (queryIndex >= 0) {
      raw = raw.substring(0, queryIndex);
    }
    try {
      raw = decodeURIComponent(raw);
    } catch (err) {
      // keep raw path
    }
    const parts: string[] = raw.split('/');
    const safe: string[] = [];
    for (let i = 0; i < parts.length; i++) {
      const part = parts[i];
      if (part.length === 0 || part === '.') {
        continue;
      }
      if (part === '..') {
        if (safe.length > 0) {
          safe.pop();
        }
        continue;
      }
      safe.push(part);
    }
    return safe.join('/');
  }

  private openRawFile(player: media.AVPlayer, url: string): void {
    const relative = this.localRawPath(url);
    if (relative.length === 0) {
      throw new Error(`invalid local url: ${url}`);
    }
    const rawPath = `web/${relative}`;
    const raw: resourceManager.RawFileDescriptor = this.context.resourceManager.getRawFdSync(rawPath);
    this.rawFdPath = rawPath;
    const descriptor: media.AVFileDescriptor = {
      fd: raw.fd,
      offset: raw.offset,
      length: raw.length
    };
    player.fdSrc = descriptor;
  }

  private openLocalFile(player: media.AVPlayer, filePath: string): void {
    if (filePath.length === 0) {
      throw new Error('empty local file path');
    }
    const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
    const stat = fs.statSync(filePath);
    this.openFile = file;
    const descriptor: media.AVFileDescriptor = {
      fd: file.fd,
      offset: 0,
      length: stat.size
    };
    player.fdSrc = descriptor;
  }

  private bindPlayer(player: media.AVPlayer, generation: number): void {
    player.on('stateChange', (state: media.AVPlayerState) => {
      this.onStateChange(player, generation, state);
    });
    player.on('timeUpdate', (timeMs: number) => {
      if (generation !== this.playerGeneration) {
        return;
      }
      this.positionMs = timeMs;
    });
    player.on('durationUpdate', (durationMs: number) => {
      if (generation !== this.playerGeneration) {
        return;
      }
      if (durationMs > 0) {
        this.durationMs = durationMs;
      }
    });
    player.on('seekDone', (timeMs: number) => {
      if (generation !== this.playerGeneration) {
        return;
      }
      this.positionMs = timeMs;
      this.isBuffering = false;
      this.emit('seeked');
      if (this.playAfterSeek) {
        this.playAfterSeek = false;
        this.play().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] play after seek failed: ${err.code} ${err.message}`);
        });
      }
    });
    player.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
      if (generation !== this.playerGeneration) {
        return;
      }
      if (infoType === media.BufferingInfoType.BUFFERING_START) {
        this.isBuffering = true;
        this.emit('buffering');
      } else if (infoType === media.BufferingInfoType.BUFFERING_END) {
        this.isBuffering = false;
        this.emit('ready');
      } else if (infoType === media.BufferingInfoType.CACHED_DURATION) {
        if (value > this.durationMs) {
          this.durationMs = value;
        }
      }
    });
    player.on('error', (err: BusinessError) => {
      this.fail(generation, `AVPlayer error: ${err.code} ${err.message}`);
    });
  }

  private onStateChange(player: media.AVPlayer, generation: number, state: media.AVPlayerState): void {
    if (generation !== this.playerGeneration) {
      return;
    }
    console.info(`[FoliaAudio] state=${state}`);
    if (state === 'initialized') {
      player.prepare().catch((err: BusinessError) => {
        this.fail(generation, `prepare failed: ${err.code} ${err.message}`);
      });
      return;
    }
    if (state === 'prepared') {
      const duration = player.duration;
      this.durationMs = duration > 0 ? duration : 0;
      this.isBuffering = false;
      this.applyPlaybackParams(player);
      this.updateSessionMetadata();
      this.emit('ready');
      if (this.pendingSeekMs >= 0) {
        const seekTo = this.pendingSeekMs;
        this.pendingSeekMs = -1;
        this.playAfterSeek = this.autoPlayPending;
        this.autoPlayPending = false;
        try {
          player.seek(seekTo);
        } catch (err) {
          const error = err as BusinessError;
          this.fail(generation, `seek before play failed: ${error.code} ${error.message}`);
        }
      } else if (this.autoPlayPending) {
        this.autoPlayPending = false;
        this.play().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] autoplay failed: ${err.code} ${err.message}`);
        });
      }
      return;
    }
    if (state === 'playing') {
      this.isPlaying = true;
      this.isBuffering = false;
      this.startTicker();
      this.ensureBackground();
      this.positionMs = player.currentTime;
      this.emit('playing');
      return;
    }
    if (state === 'paused') {
      this.isPlaying = false;
      this.isBuffering = false;
      this.stopTicker();
      this.stopBackground();
      this.positionMs = player.currentTime;
      this.emit('paused');
      return;
    }
    if (state === 'completed') {
      this.isPlaying = false;
      this.isBuffering = false;
      this.stopTicker();
      this.stopBackground();
      this.positionMs = this.durationMs;
      this.emit('ended');
      return;
    }
    if (state === 'stopped') {
      this.isPlaying = false;
      this.isBuffering = false;
      this.stopTicker();
      this.stopBackground();
      this.emit('idle');
      return;
    }
    if (state === 'error') {
      this.isPlaying = false;
      this.isBuffering = false;
      this.stopTicker();
      this.stopBackground();
      if (this.lastError.length === 0) {
        this.lastError = 'AVPlayer entered error state';
      }
      this.emit('error');
    }
  }

  private applyPlaybackParams(player: media.AVPlayer): void {
    try {
      player.setVolume(this.volume);
    } catch (err) {
      console.warn(`[FoliaAudio] setVolume failed: ${JSON.stringify(err)}`);
    }
    const speed: media.PlaybackSpeed = this.toPlaybackSpeed(this.speed);
    try {
      player.setSpeed(speed);
    } catch (err) {
      console.warn(`[FoliaAudio] setSpeed failed: ${JSON.stringify(err)}`);
    }
    try {
      player.loop = this.repeatMode === 1;
    } catch (err) {
      console.warn(`[FoliaAudio] set loop failed: ${JSON.stringify(err)}`);
    }
  }

  private toPlaybackSpeed(speed: number): media.PlaybackSpeed {
    if (speed <= 0.75) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    }
    if (speed < 1.25) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
    }
    if (speed < 1.75) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    }
    return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
  }

  private fail(generation: number, message: string): void {
    if (generation !== this.playerGeneration && generation !== 0) {
      console.warn(`[FoliaAudio] stale failure ignored: ${message}`);
      return;
    }
    this.lastError = message;
    console.error(`[FoliaAudio] ${message}`);
    this.isPlaying = false;
    this.isBuffering = false;
    this.stopTicker();
    this.stopBackground();
    this.emit('error');
  }

  async play(): Promise<void> {
    const player = this.player;
    if (!player) {
      this.autoPlayPending = true;
      return;
    }
    const state = player.state;
    if (state === 'prepared' || state === 'paused') {
      await player.play();
      return;
    }
    if (state === 'completed') {
      this.positionMs = 0;
      player.seek(0);
      await player.play();
      return;
    }
    if (state === 'playing') {
      this.isPlaying = true;
      this.emit('playing');
      return;
    }
    this.autoPlayPending = true;
  }

  async pause(): Promise<void> {
    this.autoPlayPending = false;
    this.playAfterSeek = false;
    const player = this.player;
    if (!player) {
      return;
    }
    if (player.state === 'playing') {
      await player.pause();
    } else if (player.state === 'prepared') {
      this.isPlaying = false;
      this.isBuffering = false;
      this.emit('paused');
    }
  }

  async stop(): Promise<void> {
    this.playerGeneration++;
    this.autoPlayPending = false;
    this.playAfterSeek = false;
    await this.closePlayer();
    this.isPlaying = false;
    this.isBuffering = false;
    this.positionMs = 0;
    this.durationMs = 0;
    this.emit('idle');
  }

  seek(positionMs: number): void {
    const target = Math.max(0, Math.round(positionMs));
    this.positionMs = target;
    const player = this.player;
    if (!player) {
      this.pendingSeekMs = target;
      return;
    }
    const state = player.state;
    if (state === 'prepared' || state === 'playing' || state === 'paused' || state === 'completed') {
      this.isBuffering = false;
      player.seek(target);
    } else {
      this.pendingSeekMs = target;
    }
  }

  setVolume(volume: number): void {
    this.volume = Math.min(1, Math.max(0, volume));
    const player = this.player;
    if (!player) {
      return;
    }
    /*
     * 还没 prepared 的播放器不支持设音量：AVPlayer 会异步报 5400102（Operate Not Permit）。
     * 那一下要是当成 error 事件发出去，Web 侧会把一次正常的起播当成「装源失败」去重装。
     * 这里只记下音量 —— prepared 时 applyPlaybackParams 会统一应用。
     */
    const state = player.state;
    if (state !== 'prepared' && state !== 'playing' && state !== 'paused' && state !== 'completed') {
      return;
    }
    try {
      player.setVolume(this.volume);
    } catch (err) {
      console.warn(`[FoliaAudio] setVolume failed: ${JSON.stringify(err)}`);
    }
  }

  setSpeed(speed: number): void {
    this.speed = Math.min(4, Math.max(0.1, speed));
    const player = this.player;
    if (player) {
      try {
        player.setSpeed(this.toPlaybackSpeed(this.speed));
      } catch (err) {
        console.warn(`[FoliaAudio] setSpeed failed: ${JSON.stringify(err)}`);
      }
    }
  }

  setRepeatMode(repeatMode: number): void {
    this.repeatMode = repeatMode;
    const player = this.player;
    if (player) {
      try {
        player.loop = repeatMode === 1;
      } catch (err) {
        console.warn(`[FoliaAudio] setRepeatMode failed: ${JSON.stringify(err)}`);
      }
    }
  }

  setMetadata(metadata: MediaMetadata): void {
    this.metadata = metadata;
    if (metadata.songKey.length > 0) {
      this.currentSongKey = metadata.songKey;
    }
    this.updateSessionMetadata();
    this.updateSessionState();
  }

  setMirrorState(state: string, positionMs: number, speed: number): void {
    if (positionMs >= 0) {
      this.positionMs = positionMs;
    }
    if (speed > 0) {
      this.speed = speed;
    }
    this.updateSessionState(state);
  }

  setLoopMode(mode: string, shuffle: boolean): void {
    if (mode === 'one') {
      this.repeatMode = 1;
    } else {
      this.repeatMode = 0;
    }
    const player = this.player;
    if (player) {
      try {
        player.loop = this.repeatMode === 1;
      } catch (err) {
        console.warn(`[FoliaAudio] loop update failed: ${JSON.stringify(err)}`);
      }
    }
    this.updateSessionState();
  }

  getSnapshotJson(): string {
    const snapshot: Record<string, Object> = {
      'url': this.currentUrl,
      'filePath': this.currentFilePath,
      'songKey': this.currentSongKey,
      'sourceToken': this.currentSourceToken,
      'positionMs': Math.max(0, Math.round(this.positionMs)),
      'durationMs': Math.max(0, Math.round(this.durationMs)),
      'playing': this.isPlaying,
      'buffering': this.isBuffering,
      'speed': this.speed,
      'volume': this.volume,
      'repeatMode': this.repeatMode,
      'state': this.player ? this.player.state : 'idle',
      'hasSource': this.player !== null,
      'nativeMediaLive': this.player !== null
    };
    return JSON.stringify(snapshot);
  }

  getDiagnosticsJson(): string {
    let mime = 'audio/*';
    const lower = this.currentUrl.toLowerCase();
    if (lower.endsWith('.wav')) {
      mime = 'audio/wav';
    } else if (lower.endsWith('.mp3')) {
      mime = 'audio/mpeg';
    } else if (lower.endsWith('.flac')) {
      mime = 'audio/flac';
    } else if (lower.endsWith('.m4a') || lower.endsWith('.aac')) {
      mime = 'audio/mp4';
    }
    const diagnostics: Record<string, Object> = {
      'cpuMs': 0,
      'positionTicks': 0,
      'inputMime': mime,
      'inputCodecs': 'AVPlayer',
      'inputBitrateKbps': 0,
      'inputSampleRate': 0,
      'inputPcm': 0,
      'inputChannels': 0,
      'dspActive': false,
      'dspFrames': 0,
      'dspBypassCount': 0,
      'dspCostP50Us': 0,
      'dspCostP99Us': 0,
      'dspLoadPercent': 0,
      'trackSampleRate': 0,
      'trackPcm': 0,
      'trackBufferMs': 0,
      'trackOffload': false,
      'trackTunneling': false,
      'underrunCount': 0,
      'underrunBytes': 0,
      'sinkErrorCount': this.lastError.length > 0 ? 1 : 0,
      'lastSinkError': this.lastError,
      'engine': 'HarmonyOS AVPlayer'
    };
    return JSON.stringify(diagnostics);
  }

  private updateSessionMetadata(): void {
    const session = this.session;
    if (!session) {
      return;
    }
    const metadata: avSession.AVMetadata = {
      assetId: this.metadata.songKey.length > 0 ? this.metadata.songKey :
        (this.currentSongKey.length > 0 ? this.currentSongKey : 'folia-current'),
      title: this.metadata.title.length > 0 ? this.metadata.title : 'Folia',
      artist: this.metadata.artist,
      album: this.metadata.album
    };
    if (this.metadata.artworkUrl.startsWith('http://') || this.metadata.artworkUrl.startsWith('https://')) {
      if (!this.metadata.artworkUrl.startsWith(LOCAL_HTTPS) && !this.metadata.artworkUrl.startsWith(LOCAL_HTTP)) {
        metadata.mediaImage = this.metadata.artworkUrl;
      }
    }
    session.setAVMetadata(metadata).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] setAVMetadata failed: ${err.code} ${err.message}`);
    });
  }

  private updateSessionState(forceState?: string): void {
    const session = this.session;
    if (!session) {
      return;
    }
    let state = avSession.PlaybackState.PLAYBACK_STATE_INITIAL;
    if (this.isPlaying) {
      state = avSession.PlaybackState.PLAYBACK_STATE_PLAY;
    } else if (forceState === 'paused' || this.positionMs > 0) {
      state = avSession.PlaybackState.PLAYBACK_STATE_PAUSE;
    } else if (forceState === 'stopped' || forceState === 'idle') {
      state = avSession.PlaybackState.PLAYBACK_STATE_STOP;
    }
    const playbackState: avSession.AVPlaybackState = {
      state: state,
      speed: this.speed,
      position: {
        elapsedTime: Math.max(0, Math.round(this.positionMs)),
        updateTime: Date.now()
      },
      loopMode: this.repeatMode === 1 ? avSession.LoopMode.LOOP_MODE_SINGLE : avSession.LoopMode.LOOP_MODE_LIST
    };
    session.setAVPlaybackState(playbackState).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] setAVPlaybackState failed: ${err.code} ${err.message}`);
    });
  }

  private ensureBackground(): void {
    if (this.backgroundActive) {
      return;
    }
    const info: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: 'com.foliaharmony.player',
        abilityName: 'EntryAbility'
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 1,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    wantAgent.getWantAgent(info).then((agent: WantAgent) => {
      backgroundTaskManager.startBackgroundRunning(this.context, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, agent)
        .then(() => {
          this.backgroundActive = true;
          console.info('[FoliaAudio] background audio task started');
        })
        .catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] startBackgroundRunning failed: ${err.code} ${err.message}`);
        });
    }).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] getWantAgent failed: ${err.code} ${err.message}`);
    });
  }

  private stopBackground(): void {
    if (!this.backgroundActive) {
      return;
    }
    this.backgroundActive = false;
    backgroundTaskManager.stopBackgroundRunning(this.context).then(() => {
      console.info('[FoliaAudio] background audio task stopped');
    }).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] stopBackgroundRunning failed: ${err.code} ${err.message}`);
    });
  }

  /**
   * AVPlayer 在拉一个迟迟不响应的网络流时，stop()/release() 可能永远不返回。
   * 换歌 / 音源重试都从 closePlayer 开始，一旦这里挂住，整条播放命令队列就死掉了
   * （表现为 prepare 之后再没有任何回包）。给两步都设上限，超时就继续往下走。
   */
  private waitBounded(work: Promise<void>, ms: number, label: string): Promise<void> {
    let timer: number | null = null;
    return Promise.race([
      work,
      new Promise<void>((resolve) => {
        timer = setTimeout(() => {
          console.warn(`[FoliaAudio] player ${label} exceeded ${ms}ms; continuing`);
          resolve();
        }, ms);
      })
    ]).finally(() => {
      if (timer !== null) {
        clearTimeout(timer);
      }
    });
  }

  private async closePlayer(): Promise<void> {
    this.stopTicker();
    const player = this.player;
    this.player = null;
    if (player) {
      try {
        if (player.state === 'playing' || player.state === 'paused' || player.state === 'prepared') {
          await this.waitBounded(player.stop().catch((err: BusinessError) => {
            console.warn(`[FoliaAudio] player stop failed: ${JSON.stringify(err)}`);
          }), 1500, 'stop');
        }
      } catch (err) {
        console.warn(`[FoliaAudio] player stop failed: ${JSON.stringify(err)}`);
      }
      try {
        await this.waitBounded(player.release().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] player release failed: ${JSON.stringify(err)}`);
        }), 1500, 'release');
      } catch (err) {
        console.warn(`[FoliaAudio] player release failed: ${JSON.stringify(err)}`);
      }
    }
    if (this.openFile) {
      try {
        fs.closeSync(this.openFile);
      } catch (err) {
        console.warn(`[FoliaAudio] close file failed: ${JSON.stringify(err)}`);
      }
      this.openFile = null;
    }
    if (this.rawFdPath.length > 0) {
      try {
        this.context.resourceManager.closeRawFdSync(this.rawFdPath);
      } catch (err) {
        console.warn(`[FoliaAudio] close raw fd failed: ${JSON.stringify(err)}`);
      }
      this.rawFdPath = '';
    }
    this.isPlaying = false;
    this.isBuffering = false;
    this.stopBackground();
  }

  release(): void {
    this.playerGeneration++;
    this.closePlayer().then(() => {
      this.emit('idle');
    }).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] release failed: ${err.code} ${err.message}`);
    });
  }

  destroy(): void {
    this.playerGeneration++;
    this.stopTicker();
    this.closePlayer().then(() => {
      this.stopBackground();
      const session = this.session;
      this.session = null;
      if (session && this.sessionStarted) {
        session.destroy().catch((err: BusinessError) => {
          console.warn(`[FoliaAudio] AVSession destroy failed: ${err.code} ${err.message}`);
        });
      }
    }).catch((err: BusinessError) => {
      console.warn(`[FoliaAudio] destroy failed: ${err.code} ${err.message}`);
    });
  }
}
