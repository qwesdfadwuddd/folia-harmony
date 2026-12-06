/*
 * Local audio import + loopback HTTP server for the Web UI.
 *
 * Android Folia exposes FoliaNative.pickAudioFolder()/pickAudioFiles() and then
 * serves imported tracks from http://127.0.0.1:<port>/audio/<ref>. HarmonyOS
 * phones cannot pick a folder tree (DocumentSelectMode.FOLDER is 2-in-1 only),
 * so this implementation imports a flat multi-file selection instead, copies
 * each pick into the app sandbox and serves it with HTTP Range support.
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { http, socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';

type JsonObject = Record<string, Object>;

const AUDIO_DIR: string = 'local_audio';
const INDEX_FILE: string = 'local_audio_index.json';
const AUDIO_ROUTE: string = '/audio/';
/** 远端音频代理：/proxy/<token>，转发时带上音源脚本给的请求头，回包补 CORS。 */
const PROXY_ROUTE: string = '/proxy/';
const IMPORT_PREFIX: string = 'imported-';
const MAX_HEADER_BYTES: number = 32768;
const CHUNK_SIZE: number = 64 * 1024;
const PROXY_MAX_BYTES: number = 64 * 1024 * 1024;
// AVPlayer 首包几乎总是 Range: bytes=0-，而 NetworkKit 只能整段收包。
// 原样转给上游会先把整首歌拉进内存才回第一个字节，起播慢甚至超时；
// 这里把没有上界的 Range 收成 1MiB 的窗口，播完这一段播放器会接着要下一段。
const PROXY_RANGE_BYTES: number = 1024 * 1024;
const AUDIO_SUFFIX_FILTER: string =
  '音频|.mp3,.flac,.wav,.m4a,.aac,.ogg,.oga,.opus,.wma,.ape,.aiff,.aif,.dsf,.dff';

class RemoteAudioEntry {
  url: string = '';
  headersJson: string = '';
}

class LocalAudioEntry {
  ref: string = '';
  path: string = '';
  fileName: string = '';
  fileSize: number = 0;
  mimeType: string = '';
  addedAt: number = 0;
}

class LocalAudioTrack {
  id: string = '';
  fileName: string = '';
  url: string = '';
  fileSize: number = 0;
  mimeType: string = '';
  duration: number = 0;
  artist: string = '';
  album: string = '';
}

class ImportFailure {
  uri: string = '';
  message: string = '';
}

export class FoliaLocalAudio {
  private context: common.UIAbilityContext;
  private audioDir: string;
  private indexPath: string;
  private entries: LocalAudioEntry[] = [];
  private remoteAudio: Map<string, RemoteAudioEntry> = new Map<string, RemoteAudioEntry>();
  private server: socket.TCPSocketServer | null = null;
  private port: number = 0;
  private starting: Promise<number> | null = null;
  private seq: number = 0;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.audioDir = `${context.filesDir}/${AUDIO_DIR}`;
    this.indexPath = `${context.filesDir}/${INDEX_FILE}`;
    this.loadIndex();
  }

  getPort(): number {
    return this.port;
  }

  /**
   * 登记一个远端音频地址，返回本机回环代理地址。
   * 音源脚本给的播放地址往往不带 CORS 头（部分还要求 Referer / UA），
   * AVPlayer 直连不一定取得到；回环代理把请求头原样带上，回包补齐 CORS 与 Range。
   * 服务还没起来时返回原地址（proxied=false），让播放先按直连试一次。
   */
  registerRemoteAudio(url: string, headersJson: string): string {
    if (this.port <= 0 || url.length === 0) {
      return url;
    }
    const token = `r${Date.now().toString(36)}${Math.random().toString(36).substring(2, 10)}`;
    const entry = new RemoteAudioEntry();
    entry.url = url;
    entry.headersJson = headersJson;
    this.remoteAudio.set(token, entry);
    // 老条目没人撤销时会堆积：只保留最近 64 个。
    if (this.remoteAudio.size > 64) {
      const oldest: string | undefined = this.remoteAudio.keys().next().value;
      if (typeof oldest === 'string') {
        this.remoteAudio.delete(oldest);
      }
    }
    return `http://127.0.0.1:${this.port}${PROXY_ROUTE}${token}`;
  }

  unregisterRemoteAudio(proxyUrl: string): void {
    const index = proxyUrl.indexOf(PROXY_ROUTE);
    if (index < 0) {
      return;
    }
    const token = proxyUrl.substring(index + PROXY_ROUTE.length).split('?')[0];
    this.remoteAudio.delete(token);
  }

  async ensureServer(): Promise<number> {
    if (this.port > 0) {
      return this.port;
    }
    if (this.starting) {
      return this.starting;
    }
    this.starting = this.startServer();
    try {
      return await this.starting;
    } finally {
      this.starting = null;
    }
  }

  destroy(): void {
    const server = this.server;
    this.server = null;
    this.port = 0;
    this.remoteAudio.clear();
    if (server) {
      server.close().catch((err: BusinessError) => {
        console.warn(`[FoliaLocalAudio] close failed: ${err.code} ${err.message}`);
      });
    }
  }

  private async startServer(): Promise<number> {
    const server = socket.constructTCPSocketServerInstance();
    try {
      await server.listen({ address: '127.0.0.1', port: 0, family: 1 });
      const address = await server.getLocalAddress();
      const boundPort = address.port;
      if (boundPort === undefined || boundPort <= 0) {
        throw new Error('local audio server returned no port');
      }
      this.port = boundPort;
      server.on('connect', (connection: socket.TCPSocketConnection) => {
        this.handleConnection(connection);
      });
      server.on('error', (err: BusinessError) => {
        console.error(`[FoliaLocalAudio] server error: ${err.code} ${err.message}`);
      });
      this.server = server;
      console.info(`[FoliaLocalAudio] listening on 127.0.0.1:${this.port}, tracks=${this.entries.length}`);
      return this.port;
    } catch (err) {
      const error = err as BusinessError;
      console.error(`[FoliaLocalAudio] listen failed: ${error.code} ${error.message}`);
      try {
        await server.close();
      } catch (closeErr) {
        // ignore close failure on a server that never started
      }
      throw new Error(`local audio listen failed: ${error.code} ${error.message}`);
    }
  }

  private ensureAudioDir(): void {
    if (!fs.accessSync(this.audioDir)) {
      fs.mkdirSync(this.audioDir, true);
    }
  }

  private loadIndex(): void {
    this.entries = [];
    if (!fs.accessSync(this.indexPath)) {
      return;
    }
    try {
      const text = fs.readTextSync(this.indexPath);
      const parsed = JSON.parse(text) as LocalAudioEntry[];
      if (!Array.isArray(parsed)) {
        return;
      }
      const kept: LocalAudioEntry[] = [];
      for (let i = 0; i < parsed.length; i++) {
        const item = parsed[i];
        if (!item || !item.ref || !item.path) {
          continue;
        }
        if (!fs.accessSync(item.path)) {
          continue;
        }
        kept.push(item);
      }
      this.entries = kept;
      console.info(`[FoliaLocalAudio] index loaded: ${kept.length} of ${parsed.length}`);
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaLocalAudio] index load failed: ${error.message}`);
      this.entries = [];
    }
  }

  private saveIndex(): void {
    try {
      const file = fs.openSync(this.indexPath,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(this.entries));
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaLocalAudio] index save failed: ${error.message}`);
    }
  }

  private findEntry(ref: string): LocalAudioEntry | null {
    for (let i = 0; i < this.entries.length; i++) {
      if (this.entries[i].ref === ref) {
        return this.entries[i];
      }
    }
    return null;
  }

  private trackFor(entry: LocalAudioEntry): LocalAudioTrack {
    const track = new LocalAudioTrack();
    track.id = entry.ref;
    track.fileName = entry.fileName;
    track.url = `http://127.0.0.1:${this.port}${AUDIO_ROUTE}${encodeURIComponent(entry.ref)}`;
    track.fileSize = entry.fileSize;
    track.mimeType = entry.mimeType;
    track.duration = 0;
    track.artist = '';
    track.album = '';
    return track;
  }

  private currentTracks(): Object[] {
    const tracks: Object[] = [];
    for (let i = 0; i < this.entries.length; i++) {
      tracks.push(this.trackFor(this.entries[i]) as Object);
    }
    return tracks;
  }

  async pickAudioFolder(): Promise<JsonObject> {
    return this.pickFiles();
  }

  async pickAudioFiles(): Promise<JsonObject> {
    return this.pickFiles();
  }

  private async pickFiles(): Promise<JsonObject> {
    let port = 0;
    try {
      port = await this.ensureServer();
    } catch (err) {
      const error = err as BusinessError;
      return {
        'cancelled': false,
        'picked': 0,
        'copied': 0,
        'tracks': [] as Object[],
        'port': 0,
        'failures': [] as Object[],
        'resultCode': -1,
        'error': `local audio server failed: ${error.message}`
      } as JsonObject;
    }

    let uris: string[] = [];
    let cancelled = false;
    let pickerError = '';
    try {
      const documentPicker = new picker.DocumentViewPicker(this.context);
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 500;
      options.fileSuffixFilters = [AUDIO_SUFFIX_FILTER];
      uris = await documentPicker.select(options);
    } catch (err) {
      const error = err as BusinessError;
      const message = error && error.message ? error.message : String(err);
      if ((error && error.code === 13900042) || /cancel/i.test(message)) {
        cancelled = true;
      } else {
        pickerError = `${error ? error.code : 0} ${message}`;
      }
      console.warn(`[FoliaLocalAudio] picker result: cancelled=${cancelled} error=${pickerError}`);
    }

    const tracks: Object[] = [];
    const failures: Object[] = [];
    if (!cancelled && uris.length > 0) {
      this.ensureAudioDir();
      for (let i = 0; i < uris.length; i++) {
        try {
          const entry = this.importUri(uris[i], i);
          this.entries.push(entry);
          tracks.push(this.trackFor(entry) as Object);
        } catch (err) {
          const error = err as BusinessError;
          const failure = new ImportFailure();
          failure.uri = uris[i];
          failure.message = error && error.message ? error.message : String(err);
          failures.push(failure as Object);
          console.warn(`[FoliaLocalAudio] import failed: ${failure.uri} ${failure.message}`);
        }
      }
      if (tracks.length > 0) {
        this.saveIndex();
      }
    }

    console.info(`[FoliaLocalAudio] pick done: picked=${uris.length} copied=${tracks.length} ` +
      `failed=${failures.length} port=${port}`);
    return {
      'cancelled': cancelled,
      'picked': uris.length,
      'copied': tracks.length,
      'tracks': tracks,
      'port': port,
      'failures': failures,
      'resultCode': 0,
      'error': pickerError
    } as JsonObject;
  }

  private importUri(uri: string, index: number): LocalAudioEntry {
    this.seq++;
    const name = this.fileNameFromUri(uri);
    let ext = this.extensionOf(name);
    const ref = `${IMPORT_PREFIX}${Date.now().toString(36)}-${this.seq}-${index}`;
    let dest = `${this.audioDir}/${ref}${ext.length > 0 ? ext : '.bin'}`;

    const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    let size = 0;
    try {
      const stat = fs.statSync(src.fd);
      size = stat.size;
      fs.copyFileSync(src.fd, dest);
    } finally {
      fs.closeSync(src);
    }

    if (ext.length === 0) {
      ext = this.sniffExtension(dest);
      if (ext.length > 0) {
        const renamed = `${this.audioDir}/${ref}${ext}`;
        fs.renameSync(dest, renamed);
        dest = renamed;
      }
    }

    let fileName = name;
    if (fileName.length === 0 || this.isPlaceholderName(fileName)) {
      fileName = `track-${this.seq}${ext}`;
    } else if (ext.length > 0 && this.extensionOf(fileName).length === 0) {
      fileName = `${fileName}${ext}`;
    }

    const entry = new LocalAudioEntry();
    entry.ref = ref;
    entry.path = dest;
    entry.fileName = fileName;
    entry.fileSize = size;
    entry.mimeType = this.mimeForExtension(ext);
    entry.addedAt = Date.now();
    console.info(`[FoliaLocalAudio] imported ${fileName} (${size}B) -> ${ref}`);
    return entry;
  }

  deleteImportedAudio(refs: string[]): JsonObject {
    const deleted: string[] = [];
    const failed: string[] = [];
    for (let i = 0; i < refs.length; i++) {
      const ref = refs[i];
      if (!ref.startsWith(IMPORT_PREFIX)) {
        failed.push(ref);
        continue;
      }
      const entry = this.findEntry(ref);
      if (!entry) {
        failed.push(ref);
        continue;
      }
      try {
        if (fs.accessSync(entry.path)) {
          fs.unlinkSync(entry.path);
        }
        const kept: LocalAudioEntry[] = [];
        for (let j = 0; j < this.entries.length; j++) {
          if (this.entries[j].ref !== ref) {
            kept.push(this.entries[j]);
          }
        }
        this.entries = kept;
        deleted.push(ref);
      } catch (err) {
        const error = err as BusinessError;
        console.warn(`[FoliaLocalAudio] delete failed: ${ref} ${error.message}`);
        failed.push(ref);
      }
    }
    if (deleted.length > 0) {
      this.saveIndex();
    }
    return {
      'deleted': deleted,
      'failed': failed
    } as JsonObject;
  }

  copyLocalAudio(ref: string, fileName: string, fileSize: number): JsonObject {
    void fileSize;
    if (ref.length === 0) {
      return { 'copied': false, 'error': 'empty ref' } as JsonObject;
    }
    const existing = this.findEntry(ref);
    if (existing) {
      return { 'copied': true, 'ref': existing.ref } as JsonObject;
    }
    if (!ref.startsWith('file://') && !ref.startsWith('/')) {
      return { 'copied': false, 'error': `unsupported ref: ${ref}` } as JsonObject;
    }
    this.ensureAudioDir();
    this.seq++;
    const name = fileName.length > 0 ? fileName : this.fileNameFromUri(ref);
    let ext = this.extensionOf(name);
    const newRef = `${IMPORT_PREFIX}${Date.now().toString(36)}-${this.seq}-c`;
    let dest = `${this.audioDir}/${newRef}${ext.length > 0 ? ext : '.bin'}`;
    try {
      const src = fs.openSync(ref, fs.OpenMode.READ_ONLY);
      let size = 0;
      try {
        const stat = fs.statSync(src.fd);
        size = stat.size;
        fs.copyFileSync(src.fd, dest);
      } finally {
        fs.closeSync(src);
      }
      if (ext.length === 0) {
        ext = this.sniffExtension(dest);
        if (ext.length > 0) {
          const renamed = `${this.audioDir}/${newRef}${ext}`;
          fs.renameSync(dest, renamed);
          dest = renamed;
        }
      }
      const entry = new LocalAudioEntry();
      entry.ref = newRef;
      entry.path = dest;
      entry.fileName = name.length > 0 ? name : `${newRef}${ext}`;
      entry.fileSize = size;
      entry.mimeType = this.mimeForExtension(ext);
      entry.addedAt = Date.now();
      this.entries.push(entry);
      this.saveIndex();
      return { 'copied': true, 'ref': newRef } as JsonObject;
    } catch (err) {
      const error = err as BusinessError;
      return { 'copied': false, 'error': error.message } as JsonObject;
    }
  }

  scanLocalAudio(): JsonObject {
    // MediaStore-style device scan is not implemented. Return the sandbox
    // library so a manual rescan still refreshes imported tracks.
    return {
      'tracks': this.currentTracks(),
      'needsAllFilesAccess': false
    } as JsonObject;
  }

  takeExternalAudioUris(): JsonObject {
    return {
      'tracks': [] as Object[],
      'port': this.port
    } as JsonObject;
  }

  private fileNameFromUri(uri: string): string {
    let text = uri;
    const query = text.indexOf('?');
    if (query >= 0) {
      text = text.substring(0, query);
    }
    const hash = text.indexOf('#');
    if (hash >= 0) {
      text = text.substring(0, hash);
    }
    let end = text.length;
    while (end > 0 && text.charAt(end - 1) === '/') {
      end--;
    }
    const slash = text.lastIndexOf('/', end - 1);
    let name = text.substring(slash + 1, end);
    try {
      name = decodeURIComponent(name);
    } catch (err) {
      // keep raw name
    }
    return name;
  }

  private extensionOf(name: string): string {
    const dot = name.lastIndexOf('.');
    if (dot <= 0 || dot >= name.length - 1) {
      return '';
    }
    const ext = name.substring(dot).toLowerCase();
    if (ext.length > 6) {
      return '';
    }
    if (this.mimeForExtension(ext) === 'application/octet-stream') {
      return '';
    }
    return ext;
  }

  private isPlaceholderName(name: string): boolean {
    if (name.length === 0) {
      return true;
    }
    let digits = 0;
    for (let i = 0; i < name.length; i++) {
      const code = name.charCodeAt(i);
      if (code >= 48 && code <= 57) {
        digits++;
      }
    }
    if (digits === name.length) {
      return true;
    }
    return name.indexOf('.') < 0 && name.length <= 4;
  }

  private sniffExtension(path: string): string {
    let read = 0;
    const buffer = new ArrayBuffer(12);
    try {
      const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        read = fs.readSync(file.fd, buffer);
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      return '';
    }
    const bytes = new Uint8Array(buffer);
    if (read >= 4) {
      if (bytes[0] === 0x66 && bytes[1] === 0x4c && bytes[2] === 0x61 && bytes[3] === 0x43) {
        return '.flac';
      }
      if (bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46) {
        return '.wav';
      }
      if (bytes[0] === 0x4f && bytes[1] === 0x67 && bytes[2] === 0x67 && bytes[3] === 0x53) {
        return '.ogg';
      }
      if (bytes[0] === 0x49 && bytes[1] === 0x44 && bytes[2] === 0x33) {
        return '.mp3';
      }
      if (bytes[0] === 0x66 && bytes[1] === 0x74 && bytes[2] === 0x79 && bytes[3] === 0x70) {
        return '.m4a';
      }
      if (bytes[0] === 0xff && (bytes[1] & 0xe0) === 0xe0) {
        return '.mp3';
      }
    }
    return '';
  }

  private mimeForExtension(ext: string): string {
    switch (ext) {
      case '.mp3':
        return 'audio/mpeg';
      case '.flac':
        return 'audio/flac';
      case '.wav':
        return 'audio/wav';
      case '.m4a':
        return 'audio/mp4';
      case '.aac':
        return 'audio/aac';
      case '.ogg':
      case '.oga':
      case '.opus':
        return 'audio/ogg';
      case '.wma':
        return 'audio/x-ms-wma';
      case '.ape':
        return 'audio/x-ape';
      case '.aiff':
      case '.aif':
        return 'audio/aiff';
      case '.dsf':
        return 'audio/dsf';
      case '.dff':
        return 'audio/dff';
      default:
        return 'application/octet-stream';
    }
  }

  private handleConnection(connection: socket.TCPSocketConnection): void {
    let received = '';
    let handled = false;
    connection.on('message', (info: socket.SocketMessageInfo) => {
      if (handled) {
        return;
      }
      received += this.decodeMessage(info.message);
      if (received.indexOf('\r\n\r\n') < 0 && received.length < MAX_HEADER_BYTES) {
        return;
      }
      handled = true;
      this.respond(connection, received).catch((err: BusinessError) => {
        console.warn(`[FoliaLocalAudio] respond failed: ${err.message}`);
        connection.close().catch(() => {
          // ignore close failure
        });
      });
    });
  }

  private decodeMessage(message: ArrayBuffer): string {
    const bytes = new Uint8Array(message);
    let text = '';
    for (let i = 0; i < bytes.length; i++) {
      text += String.fromCharCode(bytes[i]);
    }
    return text;
  }

  private async respond(connection: socket.TCPSocketConnection, request: string): Promise<void> {
    const headerEnd = request.indexOf('\r\n\r\n');
    const head = headerEnd >= 0 ? request.substring(0, headerEnd) : request;
    const lines = head.split('\r\n');
    if (lines.length === 0 || lines[0].length === 0) {
      await this.sendPlain(connection, 400, 'Bad Request', 'bad request');
      return;
    }
    const requestLine = lines[0].split(' ');
    const method = requestLine.length > 0 ? requestLine[0].toUpperCase() : 'GET';
    let target = requestLine.length > 1 ? requestLine[1] : '/';
    const headers = new Map<string, string>();
    for (let i = 1; i < lines.length; i++) {
      const colon = lines[i].indexOf(':');
      if (colon > 0) {
        headers.set(lines[i].substring(0, colon).trim().toLowerCase(), lines[i].substring(colon + 1).trim());
      }
    }

    if (method === 'OPTIONS') {
      const response = 'HTTP/1.1 204 No Content\r\n' + this.corsHeaders() +
        'Content-Length: 0\r\nConnection: close\r\n\r\n';
      await connection.send({ data: response });
      await this.closeQuietly(connection);
      return;
    }
    if (method !== 'GET' && method !== 'HEAD') {
      await this.sendPlain(connection, 405, 'Method Not Allowed', 'method not allowed');
      return;
    }

    const query = target.indexOf('?');
    if (query >= 0) {
      target = target.substring(0, query);
    }
    if (target.startsWith(PROXY_ROUTE)) {
      await this.respondProxy(connection, method, target.substring(PROXY_ROUTE.length), headers);
      return;
    }
    if (!target.startsWith(AUDIO_ROUTE)) {
      await this.sendPlain(connection, 404, 'Not Found', 'not found');
      return;
    }
    let ref = target.substring(AUDIO_ROUTE.length);
    try {
      ref = decodeURIComponent(ref);
    } catch (err) {
      // keep raw ref
    }
    const entry = this.findEntry(ref);
    if (!entry || !fs.accessSync(entry.path)) {
      await this.sendPlain(connection, 404, 'Not Found', 'audio not found');
      return;
    }

    let size = entry.fileSize;
    try {
      size = fs.statSync(entry.path).size;
    } catch (err) {
      await this.sendPlain(connection, 404, 'Not Found', 'audio not found');
      return;
    }
    if (size <= 0) {
      await this.sendPlain(connection, 416, 'Range Not Satisfiable', 'empty file');
      return;
    }

    let start = 0;
    let end = size - 1;
    let partial = false;
    const rangeValue = headers.get('range');
    if (rangeValue && rangeValue.toLowerCase().startsWith('bytes=')) {
      const spec = rangeValue.substring(6).split(',')[0].trim();
      const dash = spec.indexOf('-');
      if (dash >= 0) {
        const first = spec.substring(0, dash);
        const second = spec.substring(dash + 1);
        if (first.length === 0) {
          const suffix = Number(second);
          if (Number.isFinite(suffix) && suffix > 0) {
            start = Math.max(0, size - Math.floor(suffix));
            partial = true;
          }
        } else {
          const parsedStart = Number(first);
          if (Number.isFinite(parsedStart)) {
            start = Math.max(0, Math.floor(parsedStart));
            if (second.length > 0) {
              const parsedEnd = Number(second);
              if (Number.isFinite(parsedEnd)) {
                end = Math.min(size - 1, Math.floor(parsedEnd));
              }
            }
            partial = true;
          }
        }
      }
    }
    if (start >= size || end < start) {
      const response = 'HTTP/1.1 416 Range Not Satisfiable\r\n' + this.corsHeaders() +
        `Content-Range: bytes */${size}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n`;
      await connection.send({ data: response });
      await this.closeQuietly(connection);
      return;
    }

    const length = end - start + 1;
    let header = `HTTP/1.1 ${partial ? '206 Partial Content' : '200 OK'}\r\n`;
    header += this.corsHeaders();
    header += `Content-Type: ${entry.mimeType.length > 0 ? entry.mimeType : 'application/octet-stream'}\r\n`;
    header += `Content-Length: ${length}\r\n`;
    header += 'Accept-Ranges: bytes\r\n';
    if (partial) {
      header += `Content-Range: bytes ${start}-${end}/${size}\r\n`;
    }
    header += 'Cache-Control: no-store\r\nConnection: close\r\n\r\n';
    await connection.send({ data: header });

    if (method === 'HEAD') {
      await this.closeQuietly(connection);
      return;
    }
    await this.streamFile(connection, entry.path, start, length);
  }

  private async streamFile(connection: socket.TCPSocketConnection, path: string,
    start: number, length: number): Promise<void> {
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.lseek(file.fd, start, fs.WhenceType.SEEK_SET);
      const buffer = new ArrayBuffer(CHUNK_SIZE);
      let remaining = length;
      while (remaining > 0) {
        const want = Math.min(CHUNK_SIZE, remaining);
        const read = fs.readSync(file.fd, buffer, { length: want });
        if (read <= 0) {
          break;
        }
        await connection.send({ data: buffer.slice(0, read) });
        remaining -= read;
      }
    } finally {
      fs.closeSync(file);
      await this.closeQuietly(connection);
    }
  }

  /**
   * 转发一次远端音频请求（GET/HEAD），Range 原样透传。
   * NetworkKit 的 http 是「整段回包」，所以这里按播放器实际发来的 Range 分片取；
   * 超过 PROXY_MAX_BYTES 直接回 502，避免把整个无损文件吞进内存。
   */
  private async respondProxy(connection: socket.TCPSocketConnection, method: string,
    token: string, headers: Map<string, string>): Promise<void> {
    const entry = this.remoteAudio.get(token);
    if (!entry) {
      await this.sendPlain(connection, 404, 'Not Found', 'proxy entry not found');
      return;
    }
    const requestHeaders: Record<string, string> = {};
    if (entry.headersJson.length > 0) {
      try {
        const parsed = JSON.parse(entry.headersJson) as JsonObject;
        for (const key of Object.keys(parsed)) {
          const value = parsed[key];
          if (typeof value === 'string') {
            requestHeaders[key] = value;
          }
        }
      } catch (err) {
        // 头信息坏了不影响直连转发
      }
    }
    const range = headers.get('range');
    let clientRange = '';
    if (range !== undefined && range.length > 0) {
      clientRange = this.capProxyRange(range);
    } else {
      // 播放器没带 Range（少数解码路径）时也主动只取首段，避免整文件塞进内存。
      clientRange = `bytes=0-${PROXY_RANGE_BYTES - 1}`;
    }
    if (clientRange.length > 0) {
      requestHeaders['Range'] = clientRange;
    }
    const startedAt = Date.now();
    const client = http.createHttp();
    try {
      const response = await client.request(entry.url, {
        method: method === 'HEAD' ? http.RequestMethod.HEAD : http.RequestMethod.GET,
        header: requestHeaders,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 60000,
        usingCache: false,
        maxLimit: PROXY_MAX_BYTES
      });
      const status = response.responseCode;
      const upstream = response.header as Record<string, Object>;
      const contentType = this.headerValue(upstream, 'content-type');
      const contentRange = this.headerValue(upstream, 'content-range');
      const acceptRanges = this.headerValue(upstream, 'accept-ranges');
      const result = response.result;
      const buffer = result instanceof ArrayBuffer ? result as ArrayBuffer : new ArrayBuffer(0);
      const length = buffer.byteLength;
      console.info(`[FoliaLocalAudio] proxy ${method} ${clientRange} -> ${status} ${length}B ` +
        `${Date.now() - startedAt}ms`);
      let header = `HTTP/1.1 ${status} ${status === 206 ? 'Partial Content' : (status === 200 ? 'OK' : 'Upstream')}\r\n`;
      header += this.corsHeaders();
      header += `Content-Type: ${contentType.length > 0 ? contentType : 'application/octet-stream'}\r\n`;
      header += `Content-Length: ${length}\r\n`;
      header += `Accept-Ranges: ${acceptRanges.length > 0 ? acceptRanges : 'bytes'}\r\n`;
      if (contentRange.length > 0) {
        header += `Content-Range: ${contentRange}\r\n`;
      }
      header += 'Cache-Control: no-store\r\nConnection: close\r\n\r\n';
      await connection.send({ data: header });
      if (method !== 'HEAD' && length > 0) {
        let offset = 0;
        while (offset < length) {
          const end = Math.min(offset + CHUNK_SIZE, length);
          await connection.send({ data: buffer.slice(offset, end) });
          offset = end;
        }
      }
    } catch (err) {
      const error = err as BusinessError;
      console.warn(`[FoliaLocalAudio] proxy failed: ${error.code} ${error.message}`);
      await this.sendPlain(connection, 502, 'Bad Gateway', 'remote audio fetch failed');
      return;
    } finally {
      client.destroy();
    }
    await this.closeQuietly(connection);
  }

  /**
   * 把播放器要的 Range 收成一个有上界的窗口。
   * bytes=0-            -> bytes=0-1048575
   * bytes=1000-99999999 -> bytes=1000-1049575
   * 带后缀的 bytes=-N 保持原样（本来就是一段）。
   */
  private capProxyRange(range: string): string {
    const trimmed = range.trim();
    if (!trimmed.toLowerCase().startsWith('bytes=')) {
      return trimmed;
    }
    const spec = trimmed.substring(6).split(',')[0].trim();
    const dash = spec.indexOf('-');
    if (dash < 0) {
      return trimmed;
    }
    const first = spec.substring(0, dash);
    const second = spec.substring(dash + 1);
    if (first.length === 0) {
      return trimmed;
    }
    const start = Number(first);
    if (!Number.isFinite(start)) {
      return trimmed;
    }
    const startInt = Math.max(0, Math.floor(start));
    let endInt = second.length > 0 ? Number(second) : startInt + PROXY_RANGE_BYTES - 1;
    if (!Number.isFinite(endInt) || endInt < startInt) {
      endInt = startInt + PROXY_RANGE_BYTES - 1;
    }
    if (endInt - startInt + 1 > PROXY_RANGE_BYTES) {
      endInt = startInt + PROXY_RANGE_BYTES - 1;
    }
    return `bytes=${startInt}-${endInt}`;
  }

  private headerValue(headers: Record<string, Object>, name: string): string {
    for (const key of Object.keys(headers)) {
      if (key.toLowerCase() !== name) {
        continue;
      }
      const value = headers[key];
      if (typeof value === 'string') {
        return value;
      }
      if (Array.isArray(value)) {
        const list = value as Object[];
        const parts: string[] = [];
        for (let i = 0; i < list.length; i++) {
          if (typeof list[i] === 'string') {
            parts.push(list[i] as string);
          }
        }
        return parts.join(', ');
      }
      return '';
    }
    return '';
  }

  private async sendPlain(connection: socket.TCPSocketConnection, code: number,
    reason: string, body: string): Promise<void> {
    let response = `HTTP/1.1 ${code} ${reason}\r\n`;
    response += this.corsHeaders();
    response += 'Content-Type: text/plain; charset=utf-8\r\n';
    response += `Content-Length: ${body.length}\r\nConnection: close\r\n\r\n`;
    response += body;
    try {
      await connection.send({ data: response });
    } finally {
      await this.closeQuietly(connection);
    }
  }

  private corsHeaders(): string {
    return 'Access-Control-Allow-Origin: *\r\n' +
      'Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n' +
      'Access-Control-Allow-Headers: Range, Content-Type\r\n' +
      'Access-Control-Allow-Private-Network: true\r\n' +
      'Access-Control-Expose-Headers: Content-Range, Content-Length, Accept-Ranges\r\n' +
      'Cross-Origin-Resource-Policy: cross-origin\r\n';
  }

  private async closeQuietly(connection: socket.TCPSocketConnection): Promise<void> {
    try {
      await connection.close();
    } catch (err) {
      // client may have closed the socket first
    }
  }
}
