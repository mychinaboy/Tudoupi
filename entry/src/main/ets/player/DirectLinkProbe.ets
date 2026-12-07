/*
 * 直链起播可行性探针 v2（一次性验证，不影响正常播放链路）。
 *
 * 背景（v1 实测）：本出口 IP 下所有免 PoT innertube 客户端（ANDROID_VR/IOS/ANDROID）
 * 均返回 LOGIN_REQUIRED "Sign in to confirm you're not a bot"，TVHTML5 嵌入式旧版
 * 直接 ERROR——裸协议直连已被全面风控，直链引擎必须解决 PO token。
 *
 * v2 借主播放器 WebView 里活的 YouTube 页面会话做对照实验：
 * 1. 纯 HTTP 4 客户端基线（同 v1）；
 * 2. 页内同源 WEB player POST（浏览器会话，ytcfg 上下文 + signatureTimestamp）；
 * 3. 页内同源 ANDROID_VR player POST（浏览器会话 + visitorData + STS，无 pot）；
 * 4. hook 捕获播放器自身 /youtubei/v1/player 请求体（含 serviceIntegrityDimensions.poToken）；
 * 5. 拿到 pot 后重放：页内 ANDROID_VR+pot、纯 HTTP ANDROID_VR+pot、纯 HTTP IOS+pot；
 *    返回直连 url 时做 Range 限速实测（512KB），判断 403/限流。
 * 6. D4：SABR/UMP 协议消费原型（SmartTube exoplayer-amzn-2.10.6 参考）——页内
 *    protobuf 编码 VideoPlaybackAbrRequest → POST serverAbrStreamingUrl（兜底真实
 *    sabr=1 mu URL）→ UMP 前缀 varint 帧解析，验证本 IP 上 UMP 通路是否可通。
 * 7. D5：SABR 会话原型（生产化路线：本地 HTTP 流式服务）——外科手术构造（ZERO
 *    配方参数化 ptm）多轮请求 → UMP segment 重组（MEDIA 20/21/22 累积）→
 *    ArkTS fMP4 mux（fragment-probe.js muxer 移植）→ FragmentPlaylist 本地 HLS
 *    中继（mpv 只吃 127.0.0.1 URL 的现有架构）。
 * 8. M2：SabrStreamSession——生产化 SABR 流式会话（Watch 原生播放数据源）：
 *    页内 SABR POST 为种子（hook 常开捕获）→ start() 首轮 + pump() 增量补流
 *    （ptm=视频末尾续传，每轮解析即出库控内存）→ FragmentPlaylist 中继。
 *
 * 注意：ArkWeb runJavaScriptExt 与应用内其他 WebView 调用（pollPlayer 轮询等）并发时
 * 存在偶发回调丢失（Promise 永不 settle，已实测踩坑）。因此：
 * - 触发类脚本一律走 evalKick（runJavaScript fire-and-forget）；
 * - 所有桥调用包 Promise.race 超时 + 重试，保证探针必然推进到收尾日志。
 */

import { http } from '@kit.NetworkKit';
import { webview } from '@kit.ArkWeb';
import { buffer } from '@kit.ArkTS';
import { hilog } from '../utils/AppHilog';
import { BusinessError } from '@kit.BasicServicesKit';
import { ProxyHttp } from '../network/ProxyHttp';
import { HttpProxyOptions } from '../network/HttpProxyOptions';
import { PotTokenProvider } from './PotTokenProvider';
import { buildYoutubeCookie } from './SubtitleTracks';
import { FragmentPlaylist } from './FragmentPlaylist';
import { SabrMediaSink, StreamSession } from './ShortsMediaCache';
import {
  cancelNativeUmpRound,
  finishPushStream,
  flushPushStreamWebm,
  NativeUmpEvent,
  pushStreamData,
  registerPushStream,
  startNativeUmpRound,
  unregisterStream,
  updateStreamProxy
} from '@yourpipe/libmpv-napi';

const TAG = 'DirectLink';
const DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/120.0.0.0 Safari/537.36';
const SPEED_TEST_BYTES = 512 * 1024;
const WEB_PLAYER_URL_PREFIX = 'https://www.youtube.com/youtubei/v1/player?key=';
const EVAL_TIMEOUT_MS = 6000;
const POST_TIMEOUT_MS = 20000;

/**
 * player 请求捕获 hook v4（fetch + XHR）：
 * - __appDlPlayerReqs：/youtubei/v1/player 请求体（cap 12，含 GET 空体）；
 * - __appDlResps：所有响应 {u,s,t,b}（cap 8，b 为对应请求体；不被后续请求覆盖——
 *   上一版 last-write-wins 把页面播放器真实响应盖掉了，教训）；
 * - __appDlMediaUrls：googlevideo.com/videoplayback 媒体请求 URL（cap 8）——播放器
 *   正在真实拉流的 URL（v4 证实：本 IP 上所有 fetch 可见的 player 响应都是投毒假数据
 *   （clen===dur、mt===expire、vid=ux），页面 403；真数据只有 HTML 内嵌的
 *   ytInitialPlayerResponse 与播放器实际发出的媒体请求）；
 * - __appDlMediaH：最近一次媒体 fetch 的请求头（Range 等）；
 * - __appDlLastReqH：最近一次带体请求的 headers（值截断 40 字符）；
 * - __appDlUmpReqs/__appDlUmpResps：页内播放器自己的 SABR UMP POST 请求体/响应头
 *   （{u,s,b}，b 为 b64；M2 起常开捕获——SabrStreamSession 以页内 POST 为种子）；
 * - fetch 拒绝 / XHR error / clone 失败均记录负状态码文本。
 * 由 Watch 主 WebView javaScriptOnDocumentStart 注入（导航后仍在页面脚本之前就位），
 * 探针再装一次幂等。fetch(Request 对象) 形式经 clone().text() 异步补捕请求体。
 */
export const PLAYER_CAPTURE_HOOK_SCRIPT: string =
  `(function(){if(window.__appDlInstalled)return 'already';window.__appDlInstalled=true;`
  + `window.__appDlPlayerReqs=[];window.__appDlPlayerHits=0;window.__appDlResps=[];window.__appDlLastReqH='';`
  + `window.__appDlMediaUrls=[];window.__appDlMediaH='';`
  + `window.__appDlUmpReqs=[];window.__appDlUmpResps=[];window.__appDlUmpCapture=1;window.__appDlUmpMM='';`
  + `var push=function(u,b){try{window.__appDlPlayerReqs.push({u:String(u),b:String(b)});`
  + `if(window.__appDlPlayerReqs.length>12)window.__appDlPlayerReqs.shift();}catch(e){}};`
  + `var pushMedia=function(u){try{window.__appDlMediaUrls.push(String(u));`
  + `if(window.__appDlMediaUrls.length>8)window.__appDlMediaUrls.shift();}catch(e){}};`
  + `var saveResp=function(u,s,t,b){try{window.__appDlResps.push({u:String(u),s:s,t:String(t),b:String(b||'')});`
  + `if(window.__appDlResps.length>8)window.__appDlResps.shift();}catch(e){}};`
  + `var b64new=function(u8){var s2='';var CH=0x8000;for(var i2=0;i2<u8.length;i2+=CH){`
  + `s2+=String.fromCharCode.apply(null,u8.subarray(i2,i2+CH));}return btoa(s2);};`
  + `var of=window.fetch;if(of){window.fetch=function(a,b){`
  + `var s='';try{s=(typeof a==='string')?a:((a&&a.url)||'');}catch(e){}`
  + `var isM=false;try{isM=s.indexOf('googlevideo.com/videoplayback')>=0;}catch(e){}`
  + `if(isM){pushMedia(s);try{var mh='';if(b&&b.headers){`
  + `if(typeof b.headers.forEach==='function'){var mo={};b.headers.forEach(function(v,k){mo[k]=String(v).substring(0,60);});mh=JSON.stringify(mo);}`
  + `else{mh=JSON.stringify(b.headers);}}window.__appDlMediaH=mh.substring(0,400);}catch(e5){}`
  + `try{if(window.__appDlUmpCapture){var mm=String((b&&b.method)||((a&&typeof a!=='string'&&a.method)||'')).toUpperCase();`
  + `window.__appDlUmpMM=(window.__appDlUmpMM||'')+mm.substring(0,4)+'|';`
  + `if(mm==='POST'){var ub='';var abP=null;`
  + `try{var bb2=(b&&b.body)||((a&&typeof a!=='string')?a.body:'')||'';`
  + `if(bb2){if(bb2 instanceof ArrayBuffer){ub=b64new(new Uint8Array(bb2));}`
  + `else if(bb2&&bb2.buffer instanceof ArrayBuffer){ub=b64new(new Uint8Array(bb2.buffer,bb2.byteOffset||0,bb2.byteLength));}`
  + `else if(typeof bb2==='string'){ub=btoa(bb2);}`
  + `else if(typeof Blob!=='undefined'&&bb2 instanceof Blob){abP=bb2.arrayBuffer();}`
  + `else if(a&&typeof a!=='string'&&typeof a.clone==='function'){abP=a.clone().arrayBuffer();}}`
  + `else if(a&&typeof a!=='string'&&typeof a.clone==='function'){abP=a.clone().arrayBuffer();}}catch(e6){}`
  + `if(ub){window.__appDlUmpReqs.push({u:s.substring(0,1400),b:ub.substring(0,30000)});`
  + `if(window.__appDlUmpReqs.length>6)window.__appDlUmpReqs.shift();}`
  + `if(abP&&abP.then){abP.then(function(ab2){try{var u8b=new Uint8Array(ab2);`
  + `var bx=b64new(u8b.subarray(0,Math.min(24000,u8b.length)));`
  + `window.__appDlUmpReqs.push({u:s.substring(0,1400),b:bx});`
  + `if(window.__appDlUmpReqs.length>6)window.__appDlUmpReqs.shift();}catch(e6b){}}).catch(function(){});}`
  + `var pr2=of.apply(this,arguments);`
  + `try{if(pr2&&pr2.then){pr2.then(function(rp){try{if(rp&&rp.clone){`
  + `rp.clone().arrayBuffer().then(function(ab){try{var u8r=new Uint8Array(ab);var n2=Math.min(2048,u8r.length);`
  + `window.__appDlUmpResps.push({u:s.substring(0,300),s:rp.status||0,b:b64new(u8r.subarray(0,n2))});`
  + `if(window.__appDlUmpResps.length>4)window.__appDlUmpResps.shift();}catch(e7){}}).catch(function(){});}`
  + `else{window.__appDlUmpResps.push({u:s.substring(0,300),s:rp.status||0,b:''});`
  + `if(window.__appDlUmpResps.length>4)window.__appDlUmpResps.shift();}}catch(e8){}}).catch(function(){});}}catch(e9){}`
  + `return pr2;}}}catch(eA){}}`
  + `var isP=false;try{isP=s.indexOf('/youtubei/v1/player')>=0;}catch(e){}`
  + `if(!isP){return of.apply(this,arguments);}`
  + `try{window.__appDlPlayerHits++;}catch(e){}`
  + `var bd='';var bp=null;try{bd=(b&&b.body)||'';}catch(e){}`
  + `if(bd){push(s,bd);try{var hd=b&&b.headers;var h='';`
  + `if(hd){if(typeof hd.forEach==='function'){var o={};hd.forEach(function(v,k){o[k]=String(v).substring(0,40);});h=JSON.stringify(o);}`
  + `else{h=JSON.stringify(hd);}}window.__appDlLastReqH=h.substring(0,400);}catch(e){}}`
  + `else if(a&&typeof a!=='string'&&a.clone){try{var cl=a.clone();bp=cl.text();bp.then(function(t){push(s,t);}).catch(function(){});}catch(e){}}`
  + `var pr=of.apply(this,arguments);`
  + `try{if(pr&&pr.then){pr.then(function(resp){try{`
  + `if(resp&&resp.clone){resp.clone().text().then(function(t){`
  + `if(bd){saveResp(s,resp.status||0,t,bd);}`
  + `else if(bp){bp.then(function(tb){saveResp(s,resp.status||0,t,tb);}).catch(function(){saveResp(s,resp.status||0,t,'');});}`
  + `else{saveResp(s,resp.status||0,t,'');}})`
  + `.catch(function(e2){saveResp(s,-1,'CLONE_ERR');});}else{saveResp(s,-2,'NO_CLONE');}`
  + `}catch(e){}}).catch(function(e){saveResp(s,-3,'FETCH_REJECT:'+(e&&e.message?e.message:e));});}}catch(e){}`
  + `return pr;};}`
  + `var oo=XMLHttpRequest.prototype.open;XMLHttpRequest.prototype.open=function(m,u){`
  + `try{var s=String(u||'');this.__appDlU=s.indexOf('/youtubei/v1/player')>=0?s:'';`
  + `if(s.indexOf('googlevideo.com/videoplayback')>=0){this.__appDlMU=s;pushMedia(s);`
  + `if(window.__appDlUmpCapture)window.__appDlUmpMM=(window.__appDlUmpMM||'')+'XHR:'+String(m||'').substring(0,4)+'|';}}catch(e){}`
  + `return oo.apply(this,arguments);};`
  + `var osd=XMLHttpRequest.prototype.send;XMLHttpRequest.prototype.send=function(bd){`
  + `try{var x=this;if(x.__appDlU){try{window.__appDlPlayerHits++;}catch(e){}if(bd)push(x.__appDlU,bd);`
  + `try{x.addEventListener('load',function(){try{saveResp(x.__appDlU,x.status||0,x.responseText,bd);}catch(e){}});}catch(e){}`
  + `try{x.addEventListener('error',function(){try{saveResp(x.__appDlU,-4,'XHR_ERROR');}catch(e){}});}catch(e){}}`
  + `if(x.__appDlMU&&window.__appDlUmpCapture&&bd){var ub2='';`
  + `try{if(bd instanceof ArrayBuffer){ub2=b64new(new Uint8Array(bd));}`
  + `else if(bd&&bd.buffer instanceof ArrayBuffer){ub2=b64new(new Uint8Array(bd.buffer,bd.byteOffset||0,bd.byteLength));}`
  + `else if(typeof bd==='string'){ub2=btoa(bd);}}catch(eA1){}`
  + `if(ub2){window.__appDlUmpReqs.push({u:x.__appDlMU.substring(0,1400),b:ub2.substring(0,30000)});`
  + `if(window.__appDlUmpReqs.length>6)window.__appDlUmpReqs.shift();`
  + `try{x.addEventListener('load',function(){try{var rb=x.response;var rb64='';`
  + `if(rb instanceof ArrayBuffer){var u8x=new Uint8Array(rb);rb64=b64new(u8x.subarray(0,Math.min(2048,u8x.length)));}`
  + `window.__appDlUmpResps.push({u:x.__appDlMU.substring(0,300),s:x.status||0,b:rb64});`
  + `if(window.__appDlUmpResps.length>4)window.__appDlUmpResps.shift();}catch(eB){}});}catch(eC){}}}}catch(e){}`
  + `return osd.apply(this,arguments);};return 'installed';})()`;

/**
 * 主播放器 WebView 桥：post/fetch 为页面内同源请求，evalJs 返回字符串结果，
 * evalKick 为 fire-and-forget 脚本提交（不等待执行结果）。
 */
export interface ProbeWebViewBridge {
  post: (url: string, jsonBody: string) => Promise<string>;
  fetchUrl: (url: string) => Promise<string>;
  evalJs: (js: string) => Promise<string>;
  evalKick: (js: string) => Promise<void>;
}

interface ProbeThirdParty {
  embedUrl: string;
}

interface ProbeClient {
  clientName: string;
  clientVersion: string;
  hl: string;
  gl: string;
  visitorData?: string;
}

interface ProbeContext {
  client: ProbeClient;
  thirdParty?: ProbeThirdParty;
}

interface ProbeContentPlaybackContext {
  signatureTimestamp: number;
  html5Preference?: string;
}

interface ProbePlaybackContext {
  contentPlaybackContext: ProbeContentPlaybackContext;
}

interface ProbeServiceIntegrity {
  poToken: string;
}

interface ProbeRequest {
  context: ProbeContext;
  videoId: string;
  cpn?: string;
  params?: string;
  contentCheckOk: boolean;
  racyCheckOk: boolean;
  playbackContext?: ProbePlaybackContext;
  serviceIntegrityDimensions?: ProbeServiceIntegrity;
}

interface ProbePlayability {
  status?: string;
  reason?: string;
}

interface ProbeFormat {
  itag?: number;
  url?: string;
  signatureCipher?: string;
  mimeType?: string;
  bitrate?: number;
  contentLength?: string;
  qualityLabel?: string;
  audioQuality?: string;
}

interface ProbeStreamingData {
  adaptiveFormats?: ProbeFormat[];
  hlsManifestUrl?: string;
}

interface ProbeVideoDetails {
  videoId?: string;
  title?: string;
  lengthSeconds?: string;
}

interface ProbePlayerResponse {
  playabilityStatus?: ProbePlayability;
  streamingData?: ProbeStreamingData;
  videoDetails?: ProbeVideoDetails;
}

interface ProbeClientConfig {
  name: string;
  version: string;
  url: string;
  ua: string;
  cookie: string;
  embedUrl: string;
  clientId?: string;
}

/** 捕获的页面自身 player 请求（含 pot）。 */
interface HarvestedClient {
  clientName?: string;
  clientVersion?: string;
  visitorData?: string;
  hl?: string;
  gl?: string;
}

interface HarvestedContext {
  client?: HarvestedClient;
}

interface HarvestedConfig {
  key?: string;
  ver?: string;
  ctx?: HarvestedContext;
  pjs?: string;
}

interface CapturedIntegrity {
  poToken?: string;
}

interface CapturedPlayerRequest {
  context?: HarvestedContext;
  serviceIntegrityDimensions?: CapturedIntegrity;
}

/** 捕获诊断（页内 JSON：hits 命中数 / n 已捕获条目 / heads 请求体头 / resps 响应摘要 / pot 带 pot 条目）。 */
interface CapturedEntryJson {
  u?: string;
  b?: string;
}

/** 单条 player 响应摘要（页内提取，避免大响应过桥）。 */
interface RespDiag {
  u?: string;
  s?: number;
  status?: string;
  reason?: string;
  vid?: string;
  f?: number;
  direct?: number;
  cipher?: number;
  potUrls?: number;
}

/** 页面 HTML 内嵌 ytInitialPlayerResponse 摘要（真实播放数据的唯一来源）。 */
interface InitialPlayerDiag {
  status?: string;
  vid?: string;
  f?: number;
  direct?: number;
  cipher?: number;
  hls?: string;
}

/** 页内成功（200/OK/带直链、vid 非投毒标记）的 player 响应及其原始请求（复刻重放用）。 */
interface OkPreviewDiag {
  u?: string;
  b?: string;
  fmt?: string;
  itag?: number;
  vid?: string;
  cn?: string;
  pm?: number;
}

interface CaptureDiag {
  hits?: number;
  n?: number;
  pot?: CapturedEntryJson | null;
  heads?: string[];
  resps?: RespDiag[];
  ok?: OkPreviewDiag | null;
  ipr?: InitialPlayerDiag;
  mu?: string;
  mh?: string;
  ua?: string;
  h?: string;
}

/** D4 UMP 帧流里的单个 part 摘要。 */
interface UmpPartDiag {
  id?: number;
  sz?: number;
  trunc?: number;
}

/** D4 页内 SABR/UMP 实验结果（页内提取 JSON 过桥）。 */
interface UmpResultDiag {
  err?: string;
  msg?: string;
  status?: number;
  ct?: string;
  reqLen?: number;
  bodyLen?: number;
  headHex?: string;
  sabrUrlLen?: number;
  uconfLen?: number;
  tSrc?: string;
  uSrc?: string;
  muLen?: number;
  targetHead?: string;
  aIts?: string;
  vIts?: string;
  parts?: UmpPartDiag[];
  redirect?: string;
  errType?: string;
  errCode?: number;
  cookie?: number;
  mediaBytes?: number;
  headerItags?: string;
}

/** D4.2 页内播放器自己的 SABR UMP POST 捕获（hook 记录的 {u,b}）。 */
export interface UmpPageReqDiag {
  u?: string;
  s?: number;
  b?: string;
}

/** D4.2 解剖页内 VideoPlaybackAbrRequest 的产出：uconf/pot/cookie/字段清单 + 原始子字段字节。 */
interface AbrDissectDiag {
  fields: string;
  uconfB64: string;
  potLen: number;
  cookieLen: number;
  clientInfo: string;
  clientInfoBytes: Uint8Array;
  potBytes: Uint8Array;
  cookieBytes: Uint8Array;
  clientAbrStateInfo: string;
  f16Entries: Uint8Array[];
  f2Entries: Uint8Array[];
  audio140Entry: Uint8Array;
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>(resolve => { setTimeout(resolve, ms); });
}

/** evalJs + 超时 + 重试：桥回调偶发丢失时保证推进。 */
async function bridgeEval(bridge: ProbeWebViewBridge, js: string, label: string, attempts: number): Promise<string> {
  for (let i = 0; i < attempts; i++) {
    try {
      return await Promise.race([
        bridge.evalJs(js),
        new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
          setTimeout(() => { reject(new Error('eval timeout')); }, EVAL_TIMEOUT_MS);
        })
      ]);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[WV] eval %{public}s attempt %{public}d failed: %{public}s',
        label, i, err.message ?? `${err.code}`);
      await sleep(1000);
    }
  }
  throw new Error(`eval ${label} failed`);
}

/** fire-and-forget kick（runJavaScript）+ 超时 + 重试。 */
async function bridgeKick(bridge: ProbeWebViewBridge, js: string, label: string): Promise<void> {
  for (let i = 0; i < 3; i++) {
    try {
      await Promise.race([
        bridge.evalKick(js),
        new Promise<void>((_resolve: (value: void) => void, reject: (reason: Error) => void) => {
          setTimeout(() => { reject(new Error('kick timeout')); }, EVAL_TIMEOUT_MS);
        })
      ]);
      return;
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[WV] kick %{public}s attempt %{public}d failed: %{public}s',
        label, i, err.message ?? `${err.code}`);
      await sleep(800);
    }
  }
  throw new Error(`kick ${label} failed`);
}

/** 页内同源 POST + 超时 + 重试。 */
async function bridgePost(bridge: ProbeWebViewBridge, url: string, jsonBody: string, label: string): Promise<string> {
  let lastError = 'unknown';
  for (let i = 0; i < 3; i++) {
    try {
      return await Promise.race([
        bridge.post(url, jsonBody),
        new Promise<string>((_resolve: (value: string) => void, reject: (reason: Error) => void) => {
          setTimeout(() => { reject(new Error('post timeout')); }, POST_TIMEOUT_MS);
        })
      ]);
    } catch (error) {
      const err = error as BusinessError;
      lastError = err.message ?? `${err.code}`;
      hilog.warn(0x0, TAG, '[WV] post %{public}s attempt %{public}d failed: %{public}s', label, i, lastError);
      await sleep(1000);
    }
  }
  throw new Error(`post ${label} failed: ${lastError}`);
}

function probeClientConfigs(): ProbeClientConfig[] {
  const list: ProbeClientConfig[] = [];
  list.push({
    name: 'ANDROID_VR',
    version: '1.60.19',
    url: 'https://youtubei.googleapis.com/youtubei/v1/player?key=AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w&prettyPrint=false',
    ua: 'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    cookie: '',
    embedUrl: '',
    clientId: '28'
  });
  list.push({
    name: 'IOS',
    version: '20.26.4',
    url: 'https://youtubei.googleapis.com/youtubei/v1/player?key=AIzaSyB-63vPrdThhKuerbB2N_l7Kwwcxj6yUAc&prettyPrint=false',
    ua: 'com.google.ios.youtube/20.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X)',
    cookie: '',
    embedUrl: '',
    clientId: '5'
  });
  list.push({
    name: 'ANDROID',
    version: '20.10.38',
    url: 'https://www.youtube.com/youtubei/v1/player?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8&prettyPrint=false',
    ua: 'com.google.android.youtube/20.10.38 (Linux; U; Android 11; US) gzip',
    cookie: 'SOCS=CAISAiAD',
    embedUrl: ''
  });
  list.push({
    name: 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
    version: '2.0',
    url: 'https://www.youtube.com/youtubei/v1/player?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8&prettyPrint=false',
    ua: 'Mozilla/5.0 (PlayStation; PlayStation 4/12.00) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/13.0 Safari/605.1.15',
    cookie: '',
    embedUrl: 'https://www.google.com/'
  });
  return list;
}

/** 生成 16 位 Content Playback Nonce（YourPipe/NewPipe generateContentPlaybackNonce）。 */
function generateCpn(): string {
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  let result = '';
  for (let i = 0; i < 16; i++) {
    result += chars.charAt(Math.floor(Math.random() * chars.length));
  }
  return result;
}

/** 构造 player 请求体：可选 visitorData / signatureTimestamp / poToken / params。 */
function buildPlayerRequest(clientName: string, clientVersion: string, videoId: string, visitorData: string,
  sts: number, pot: string, hl: string, gl: string, params: string = ''): string {
  const client: ProbeClient = {
    clientName: clientName,
    clientVersion: clientVersion,
    hl: hl.length > 0 ? hl : 'en',
    gl: gl.length > 0 ? gl : 'US'
  };
  if (visitorData.length > 0) {
    client.visitorData = visitorData;
  }
  const context: ProbeContext = { client: client };
  const request: ProbeRequest = {
    context: context,
    videoId: videoId,
    cpn: generateCpn(),
    contentCheckOk: true,
    racyCheckOk: true
  };
  if (sts > 0) {
    const cpc: ProbeContentPlaybackContext = {
      signatureTimestamp: sts,
      html5Preference: 'HTML5_PREF_WANTS'
    };
    const playback: ProbePlaybackContext = { contentPlaybackContext: cpc };
    request.playbackContext = playback;
  }
  if (pot.length > 0) {
    const integrity: ProbeServiceIntegrity = { poToken: pot };
    request.serviceIntegrityDimensions = integrity;
  }
  if (params.length > 0) {
    request.params = params;
  }
  return JSON.stringify(request);
}

function probePayload(cfg: ProbeClientConfig, videoId: string): string {
  const client: ProbeClient = {
    clientName: cfg.name,
    clientVersion: cfg.version,
    hl: 'en',
    gl: 'US'
  };
  const context: ProbeContext = cfg.embedUrl.length > 0
    ? { client: client, thirdParty: { embedUrl: cfg.embedUrl } }
    : { client: client };
  const request: ProbeRequest = {
    context: context,
    videoId: videoId,
    contentCheckOk: true,
    racyCheckOk: true
  };
  return JSON.stringify(request);
}

async function postPlayerJson(cfg: ProbeClientConfig, jsonBody: string): Promise<string> {
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'User-Agent': cfg.ua
    };
    if (cfg.clientId && cfg.clientId.length > 0) {
      headers['X-YouTube-Client-Name'] = cfg.clientId;
      headers['X-YouTube-Client-Version'] = cfg.version;
    }
    if (cfg.cookie.length > 0) {
      headers['Cookie'] = cfg.cookie;
    }
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 8000,
      readTimeout: 15000,
      extraData: jsonBody
    };
    ProxyHttp.applyProxyToOptions(options, cfg.url);
    const started = Date.now();
    const response = await client.request(cfg.url, options);
    const elapsed = Date.now() - started;
    const body = typeof response.result === 'string' ? response.result : '';
    hilog.info(0x0, TAG, '[http] %{public}s http=%{public}d bytes=%{public}d ms=%{public}d',
      cfg.name, response.responseCode, body.length, elapsed);
    if (response.responseCode !== 200) {
      return '';
    }
    return body;
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, '[http] %{public}s failed: %{public}s', cfg.name, err.message ?? `${err.code}`);
    return '';
  } finally {
    client.destroy();
  }
}

/** Range 拉取直链前 512KB，实测状态码与吞吐（判断 403/限流）。browserLike 补浏览器头。 */
async function testDirectUrl(label: string, url: string, browserLike: boolean, wvUa: string): Promise<void> {
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'User-Agent': browserLike && wvUa.length > 0 ? wvUa : DESKTOP_UA,
      'Range': `bytes=0-${SPEED_TEST_BYTES - 1}`
    };
    if (browserLike) {
      headers['Origin'] = 'https://www.youtube.com';
      headers['Referer'] = 'https://www.youtube.com/';
      headers['Accept'] = '*/*';
      headers['Accept-Language'] = 'zh-CN,zh;q=0.9';
    }
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: headers,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      connectTimeout: 8000,
      readTimeout: 20000
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const started = Date.now();
    const response = await client.request(url, options);
    const elapsed = Date.now() - started;
    let bytes = 0;
    if (response.result instanceof ArrayBuffer) {
      bytes = response.result.byteLength;
    }
    const kbps = elapsed > 0 ? Math.round(bytes * 8 / elapsed) : 0;
    hilog.info(0x0, TAG, '[SPEED] %{public}s http=%{public}d bytes=%{public}d ms=%{public}d kbps=%{public}d',
      label, response.responseCode, bytes, elapsed, kbps);
    if (response.responseCode !== 200 && response.responseCode !== 206) {
      const headerJson = JSON.stringify(response.header);
      if (typeof headerJson === 'string' && headerJson.length > 0) {
        logChunked(`[SPEED] ${label} respH`, headerJson);
      }
    }
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, '[SPEED] %{public}s failed: %{public}s', label, err.message ?? `${err.code}`);
  } finally {
    client.destroy();
  }
}

/** 页内 fetch 同一条直链：页面上下文（浏览器头/cookie/网络栈）下的状态码对照。
 * tag 用于隔离 window 轮询变量，避免并发页内测试互相覆盖。 */
async function testPageFetch(bridge: ProbeWebViewBridge, url: string, tag: string): Promise<string> {
  const varName = `__appDlPt${tag}`;
  const kick = `(function(){window.${varName}='PENDING';`
    + `fetch(${JSON.stringify(url)},{headers:{'Range':'bytes=0-131071'}})`
    + `.then(function(r){return r.arrayBuffer().then(function(b){`
    + `window.${varName}=String(r.status)+':'+b.byteLength;});})`
    + `.catch(function(e){window.${varName}='ERR:'+(e&&e.message?e.message:e);});})()`;
  await bridgeKick(bridge, kick, 'page-fetch');
  try {
    for (let i = 0; i < 20; i++) {
      await sleep(1000);
      const v = await bridgeEval(bridge, `String(window.${varName}||'')`, 'page-fetch-poll', 2);
      if (v.startsWith('ERR')) {
        return v.slice(0, 120);
      }
      if (v.length > 0 && v !== 'PENDING') {
        return v;
      }
    }
  } catch (_) {
    return 'EVAL_FAIL';
  }
  return 'TIMEOUT';
}

/** 直链 URL 追加 pot= 参数（YourPipe DASH URL 注入方式）。pot 为 base64url，无需编码。 */
function appendPotToUrl(url: string, pot: string): string {
  if (pot.length === 0) {
    return url;
  }
  return url + (url.includes('?') ? '&' : '?') + 'pot=' + pot;
}

/** 摘要一条 player 响应：playability、formats 直连/加密占比、样例、限速实测。
 * pot 非空时给直链 URL 注入 pot= 后再实测（对照不带 pot 的裸链路）。 */
function summarizeResponse(label: string, body: string, pot: string = ''): void {
  if (body.length === 0) {
    hilog.warn(0x0, TAG, '[%{public}s] empty body', label);
    return;
  }
  let parsed: ProbePlayerResponse | undefined = undefined;
  try {
    parsed = JSON.parse(body) as ProbePlayerResponse;
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, '[%{public}s] parse failed: %{public}s body head=%{public}s',
      label, err.message ?? `${err.code}`, body.slice(0, 120));
    return;
  }
  const status = parsed?.playabilityStatus?.status ?? '(none)';
  const reason = parsed?.playabilityStatus?.reason ?? '';
  const title = parsed?.videoDetails?.title ?? '';
  hilog.info(0x0, TAG, '[%{public}s] status=%{public}s reason=%{public}s title=%{public}s len=%{public}s',
    label, status, reason, title.slice(0, 60), parsed?.videoDetails?.lengthSeconds ?? '');
  const streaming = parsed?.streamingData;
  const formats = streaming?.adaptiveFormats ?? [];
  let direct = 0;
  let ciphered = 0;
  for (const fmt of formats) {
    if (fmt.url && fmt.url.length > 0) {
      direct++;
    } else if (fmt.signatureCipher && fmt.signatureCipher.length > 0) {
      ciphered++;
    }
  }
  const hls = streaming?.hlsManifestUrl ?? '';
  hilog.info(0x0, TAG, '[%{public}s] formats=%{public}d direct=%{public}d ciphered=%{public}d hlsLen=%{public}d',
    label, formats.length, direct, ciphered, hls.length);
  if (hls.length > 0) {
    hilog.info(0x0, TAG, '[%{public}s] hlsUrl=%{public}s', label, hls.slice(0, 120));
  }
  const limit = formats.length > 6 ? 6 : formats.length;
  for (let i = 0; i < limit; i++) {
    const fmt = formats[i];
    hilog.info(0x0, TAG, '[%{public}s] fmt[%{public}d] itag=%{public}d mime=%{public}s q=%{public}s audioQ=%{public}s url=%{public}s len=%{public}s',
      label, i, fmt.itag ?? -1, fmt.mimeType ?? '', fmt.qualityLabel ?? '', fmt.audioQuality ?? '',
      (fmt.url ?? '').length > 0 ? 'direct' : ((fmt.signatureCipher ?? '').length > 0 ? 'cipher' : 'none'),
      fmt.contentLength ?? '');
  }
  if (direct > 0) {
    const audio = formats.find((f: ProbeFormat): boolean =>
      (f.mimeType ?? '').startsWith('audio/') && (f.url ?? '').length > 0);
    if (audio && audio.url) {
      testDirectUrl(`${label}-audio-itag${audio.itag ?? -1}`, appendPotToUrl(audio.url, pot), false, '').catch(() => {});
    }
    const video = formats.find((f: ProbeFormat): boolean =>
      (f.mimeType ?? '').startsWith('video/') && (f.url ?? '').length > 0);
    if (video && video.url) {
      testDirectUrl(`${label}-video-itag${video.itag ?? -1}`, appendPotToUrl(video.url, pot), false, '').catch(() => {});
    }
  }
}

/** 取响应中首个带直链 URL 的 format（用于页内 fetch 对照实测）。 */
function firstDirectUrl(body: string): string {
  if (body.length === 0) {
    return '';
  }
  try {
    const parsed = JSON.parse(body) as ProbePlayerResponse;
    const formats = parsed?.streamingData?.adaptiveFormats ?? [];
    for (const fmt of formats) {
      if ((fmt.url ?? '').length > 0) {
        return fmt.url ?? '';
      }
    }
  } catch (_) {
    // 解析失败按无直链处理。
  }
  return '';
}

/** 等待主 WebView 到达 youtube 同源页。 */
async function waitYoutubeOrigin(bridge: ProbeWebViewBridge): Promise<boolean> {
  for (let i = 0; i < 20; i++) {
    try {
      const origin = await bridgeEval(bridge, 'document.location.origin', 'origin', 1);
      if (origin === 'https://www.youtube.com') {
        hilog.info(0x0, TAG, '[WV] origin ready after %{public}d polls', i);
        return true;
      }
      hilog.info(0x0, TAG, '[WV] origin not ready: %{public}s', origin.slice(0, 60));
    } catch (error) {
      const err = error as BusinessError;
      hilog.info(0x0, TAG, '[WV] origin poll %{public}d: %{public}s', i, err.message ?? `${err.code}`);
    }
    await sleep(1000);
  }
  hilog.warn(0x0, TAG, '[WV] origin wait timeout');
  return false;
}

/** 安装 player 请求捕获 hook（fetch + XHR，记录请求体）。 */
async function installPlayerCaptureHook(bridge: ProbeWebViewBridge): Promise<void> {
  try {
    const r = await bridgeEval(bridge, PLAYER_CAPTURE_HOOK_SCRIPT, 'hook', 3);
    hilog.info(0x0, TAG, '[WV] player hook: %{public}s', r);
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, '[WV] player hook failed: %{public}s', err.message ?? `${err.code}`);
  }
}

/** 抓取页面 ytcfg（API key、WEB 客户端版本、INNERTUBE_CONTEXT、播放器 JS 路径）。 */
async function harvestPageConfig(bridge: ProbeWebViewBridge): Promise<HarvestedConfig | undefined> {
  const js = `(function(){try{if(!window.ytcfg)return 'NO_YTCFG';`
    + `return JSON.stringify({key:ytcfg.get('INNERTUBE_API_KEY'),ver:ytcfg.get('INNERTUBE_CLIENT_VERSION'),`
    + `ctx:ytcfg.get('INNERTUBE_CONTEXT'),pjs:ytcfg.get('PLAYER_JS_URL')});}catch(e){return 'ERR:'+e.message;}})()`;
  for (let i = 0; i < 15; i++) {
    try {
      const raw = await bridgeEval(bridge, js, 'ytcfg', 1);
      if (raw.startsWith('{')) {
        const cfg = JSON.parse(raw) as HarvestedConfig;
        hilog.info(0x0, TAG, '[WV] ytcfg key=%{public}s ver=%{public}s visitor=%{public}s hl=%{public}s pjs=%{public}s',
          cfg.key ?? '', cfg.ver ?? '', cfg.ctx?.client?.visitorData?.slice(0, 24) ?? '',
          cfg.ctx?.client?.hl ?? '', cfg.pjs ?? '');
        return cfg;
      }
      if (i % 5 === 0) {
        hilog.info(0x0, TAG, '[WV] ytcfg not ready: %{public}s', raw.slice(0, 40));
      }
    } catch (_) {
      // 继续等。
    }
    await sleep(1000);
  }
  hilog.warn(0x0, TAG, '[WV] ytcfg harvest timeout');
  return undefined;
}

/** 页内抓播放器 base.js 并提取 signatureTimestamp（避免 MB 级 JS 过桥）。
 * kick 结果可能被页面导航清掉（探针启动早于 WebView 跳转）：轮询为空时重新 kick。 */
async function harvestSignatureTimestamp(bridge: ProbeWebViewBridge, playerJs: string): Promise<number> {
  if (playerJs.length === 0) {
    return 0;
  }
  let url = playerJs;
  if (url.startsWith('//')) {
    url = 'https:' + url;
  } else if (url.startsWith('/')) {
    url = 'https://www.youtube.com' + url;
  }
  const kick = `(fetch(${JSON.stringify(url)},{credentials:'include'}).then(r=>r.text())`
    + `.then(t=>{var m=t.match(/signatureTimestamp"?\]?\s*[:=,]\s*(\\d+)/);`
    + `window.__appDlSts=m?m[1]:'NOMATCH:'+t.length;})`
    + `.catch(e=>{window.__appDlSts='ERR:'+(e&&e.message?e.message:e);}))`;
  let kicked = false;
  for (let i = 0; i < 24; i++) {
    if (i % 6 === 0) {
      // kick 结果可能被页面导航清掉：每 ~5s 重新 kick（幂等，重复 fetch base.js）。
      try {
        await bridgeKick(bridge, kick, 'sts');
        kicked = true;
      } catch (error) {
        if (!kicked) {
          const err = error as BusinessError;
          hilog.warn(0x0, TAG, '[WV] sts kick failed: %{public}s', err.message ?? `${err.code}`);
        }
      }
    }
    await sleep(800);
    try {
      const v = await bridgeEval(bridge, 'window.__appDlSts', 'sts-poll', 1);
      if (v.length > 0) {
        if (v.startsWith('ERR') || v === 'undefined') {
          hilog.warn(0x0, TAG, '[WV] sts fetch failed: %{public}s', v.slice(0, 60));
          return 0;
        }
        if (v.startsWith('NOMATCH')) {
          hilog.warn(0x0, TAG, '[WV] sts regex miss, base.js len=%{public}s', v.substring('NOMATCH:'.length));
          return 0;
        }
        const sts = parseInt(v);
        hilog.info(0x0, TAG, '[WV] signatureTimestamp=%{public}d', sts);
        return isNaN(sts) ? 0 : sts;
      }
    } catch (_) {
      // 继续轮询。
    }
  }
  hilog.warn(0x0, TAG, '[WV] sts harvest timeout');
  return 0;
}

/**
 * 等待捕获播放器自身的媒体拉流 URL（真实数据）；每 5 轮输出捕获诊断。
 * v5：v4 证实本 IP 上所有 fetch 可见的 player 响应均为投毒假数据（页面 fetch 也 403），
 * 页面 ANDROID 兜底重放也是 LOGIN_REQUIRED。因此：
 * - mu = 播放器实际发出的 googlevideo 媒体请求 URL（hook v4 捕获，真实无疑），
 *   出现即跑三路对照（app-HTTP 裸头 / app-HTTP 浏览器头 / 页内 fetch）；
 * - ipr = HTML 内嵌 ytInitialPlayerResponse 摘要（真实播放数据来源）；
 * - pot 捕获保留（万一页面开始带 pot 可提前返回）；
 * - ok = 页内成功（200/OK/带直链、vid 非投毒标记）的 player 响应及其原始请求：
 *   其直链做 Range 实测（真数据则可拉流，投毒假数据则 403/空），并仅换 videoId
 *   在页内复刻重放（WV-PAGEBODY），验证该通道能否拿到目标视频直链。
 */
async function waitCapturedPlayerRequest(bridge: ProbeWebViewBridge,
  iterations: number, videoId: string): Promise<CapturedPlayerRequest | undefined> {
  const js = `(function(){var a=window.__appDlPlayerReqs||[];var pot=null;var heads=[];`
    + `for(var i=0;i<a.length;i++){var b=a[i].b||'';heads.push(String(b).substring(0,90));`
    + `if(!pot&&b.indexOf('poToken')>=0)pot=a[i];}`
    + `var rs=window.__appDlResps||[];var rr=[];var ok=null;`
    + `for(var j=0;j<rs.length;j++){var e=rs[j];`
    + `var d={u:String(e.u||'').substring(0,50),s:e.s||0,status:'',reason:'',vid:'',f:0,direct:0,cipher:0,potUrls:0};`
    + `try{var pj=JSON.parse(e.t);d.status=String((pj.playabilityStatus||{}).status||'');`
    + `d.reason=String((pj.playabilityStatus||{}).reason||'').substring(0,50);`
    + `d.vid=String((pj.videoDetails||{}).videoId||'').substring(0,16);`
    + `var af=((pj.streamingData||{}).adaptiveFormats)||[];d.f=af.length;`
    + `for(var k=0;k<af.length;k++){var fm=af[k];`
    + `if(fm.url){d.direct++;if(fm.url.indexOf('pot=')>=0)d.potUrls++;}else if(fm.signatureCipher){d.cipher++;}}}catch(x2){}`
    + `if(!ok&&e.s===200&&d.status==='OK'&&d.direct>0&&d.vid.length>=8){`
    + `var pb2='';try{pb2=String(e.b||'');}catch(e7){}`
    + `if(!pb2){var eu=String(e.u||'');for(var pi=0;pi<a.length;pi++){var pu=String(a[pi].u||'');var pbt=String(a[pi].b||'');if(eu&&pu===eu&&pbt){pb2=pbt;break;}}}`
    + `var fu='',fit=-1;try{var af2=((pj.streamingData||{}).adaptiveFormats)||[];`
    + `for(var k2=0;k2<af2.length;k2++){if(af2[k2].url){fu=String(af2[k2].url);fit=af2[k2].itag||-1;break;}}}catch(e9){}`
    + `var cn='';try{cn=String((((JSON.parse(pb2)||{}).context||{}).client||{}).clientName||'');}catch(e8){}`
    + `ok={u:String(e.u||''),b:pb2,fmt:fu,itag:fit,vid:d.vid,cn:cn,pm:(pb2.indexOf('"params"')>=0)?1:0};}`
    + `rr.push(d);}`
    + `var ipr={};try{var y=window.ytInitialPlayerResponse;if(y){`
    + `ipr.status=String((y.playabilityStatus||{}).status||'');`
    + `ipr.vid=String((y.videoDetails||{}).videoId||'').substring(0,16);`
    + `ipr.hls=String(((y.streamingData||{}).hlsManifestUrl)||'').substring(0,600);`
    + `var yaf=((y.streamingData||{}).adaptiveFormats)||[];ipr.f=yaf.length;ipr.direct=0;ipr.cipher=0;`
    + `for(var q=0;q<yaf.length;q++){if(yaf[q].url)ipr.direct++;else if(yaf[q].signatureCipher)ipr.cipher++;}}}catch(e6){}`
    + `var mus=window.__appDlMediaUrls||[];var mu=mus.length?String(mus[0]):'';`
    + `return JSON.stringify({hits:window.__appDlPlayerHits||0,n:a.length,pot:pot,heads:heads,resps:rr,ok:ok,`
    + `ipr:ipr,mu:mu.substring(0,1000),mh:window.__appDlMediaH||'',ua:navigator.userAgent.substring(0,160),`
    + `h:window.__appDlLastReqH||''});})()`;
  let lastDiag: CaptureDiag | undefined = undefined;
  const testedMus: string[] = [];
  let wvUa = '';
  let lastIprVid = '';
  let handledOk = '';
  let testedOkFmt = '';
  let warnedEmptyOkBody = false;
  let evalFails = 0;
  for (let i = 0; i < iterations; i++) {
    await sleep(2000);
    try {
      const raw = await bridgeEval(bridge, js, 'cap-poll', 1);
      evalFails = 0;
      if (!raw.startsWith('{')) {
        continue;
      }
      const diag = JSON.parse(raw) as CaptureDiag;
      lastDiag = diag;
      if (wvUa.length === 0 && (diag.ua ?? '').length > 0) {
        wvUa = diag.ua ?? '';
        hilog.info(0x0, TAG, '[WV] wv ua=%{public}s', wvUa);
      }
      const ipr = diag.ipr;
      if (ipr && (ipr.vid ?? '') !== lastIprVid) {
        lastIprVid = ipr.vid ?? '';
        hilog.info(0x0, TAG,
          '[WV] initialPlayerResp status=%{public}s vid=%{public}s f=%{public}d direct=%{public}d cipher=%{public}d hlsLen=%{public}d',
          ipr.status ?? '', ipr.vid ?? '', ipr.f ?? 0, ipr.direct ?? 0, ipr.cipher ?? 0,
          (ipr.hls ?? '').length);
        if ((ipr.hls ?? '').length > 0) {
          logChunked('[WV] ipr hls url', ipr.hls ?? '');
          testPageFetch(bridge, ipr.hls ?? '', 'IPRHLS').then((result: string) => {
            hilog.info(0x0, TAG, '[SPEED] IPR-HLS-page result=%{public}s', result);
          }).catch(() => {});
        }
      }
      const mu = diag.mu ?? '';
      if (mu.length > 0 && testedMus.length < 2 && !testedMus.includes(mu)) {
        testedMus.push(mu);
        hilog.info(0x0, TAG, '[WV] page player media url captured, count=%{public}d', testedMus.length);
        logChunked('[WV] mu url', mu);
        if ((diag.mh ?? '').length > 0) {
          hilog.info(0x0, TAG, '[WV] media req headers=%{public}s', diag.mh ?? '');
        }
        testDirectUrl('PAGEPLAYER-media-min', mu, false, wvUa).catch(() => {});
        testDirectUrl('PAGEPLAYER-media-br', mu, true, wvUa).catch(() => {});
        testPageFetch(bridge, mu, 'MU').then((result: string) => {
          hilog.info(0x0, TAG, '[SPEED] PAGEPLAYER-media-page result=%{public}s', result);
        }).catch(() => {});
      }
      // 页内成功请求（OK + 直链，vid 非投毒标记）：实测其直链可拉流性（判断真数据 vs
      // 投毒假数据），并仅换 videoId 在页内复刻重放（验证该通道能否拿到目标视频直链）。
      const okDiag = diag.ok;
      if (okDiag) {
        const okFmt = okDiag.fmt ?? '';
        if (okFmt.length > 0 && okFmt !== testedOkFmt) {
          testedOkFmt = okFmt;
          testDirectUrl('PAGEPREVIEW-fmt', okFmt, false, wvUa).catch(() => {});
          testPageFetch(bridge, okFmt, 'OKF').then((result: string) => {
            hilog.info(0x0, TAG, '[SPEED] PAGEPREVIEW-fmt-page result=%{public}s', result);
          }).catch(() => {});
        }
        const okBody = okDiag.b ?? '';
        if (okBody.length > 0 && okBody !== handledOk) {
          handledOk = okBody;
          hilog.info(0x0, TAG,
            '[WV] ok page req: client=%{public}s vid=%{public}s params=%{public}d itag=%{public}d fmtLen=%{public}d urlLen=%{public}d bodyLen=%{public}d',
            okDiag.cn ?? '', okDiag.vid ?? '', okDiag.pm ?? 0, okDiag.itag ?? -1,
            okFmt.length, (okDiag.u ?? '').length, okBody.length);
          if ((okDiag.u ?? '').length > 0) {
            try {
              const req = JSON.parse(okBody) as ProbeRequest;
              req.videoId = videoId;
              const body = await bridgePost(bridge, okDiag.u ?? '', JSON.stringify(req), 'WV-PAGEBODY');
              summarizeResponse('WV-PAGEBODY', body);
            } catch (error) {
              const err = error as BusinessError;
              hilog.warn(0x0, TAG, '[WV-PAGEBODY] replay failed: %{public}s', err.message ?? `${err.code}`);
            }
          }
        } else if (okBody.length === 0 && okFmt.length > 0 && !warnedEmptyOkBody) {
          warnedEmptyOkBody = true;
          hilog.warn(0x0, TAG, '[WV] ok page req body not captured, skip replay (vid=%{public}s client=%{public}s)',
            okDiag.vid ?? '', okDiag.cn ?? '');
        }
      }
      if (i % 5 === 0) {
        logCapDiag(i, diag);
      }
      const potEntry = diag.pot;
      if (potEntry && potEntry.b) {
        const bodyObj = JSON.parse(potEntry.b) as CapturedPlayerRequest;
        const pot = bodyObj.serviceIntegrityDimensions?.poToken ?? '';
        const visitorData = bodyObj.context?.client?.visitorData ?? '';
        const clientName = bodyObj.context?.client?.clientName ?? '';
        hilog.info(0x0, TAG,
          '[WV] captured player req: client=%{public}s visitor=%{public}s potLen=%{public}d potHead=%{public}s',
          clientName, visitorData.slice(0, 24), pot.length, pot.slice(0, 16));
        return bodyObj;
      }
    } catch (_) {
      // bridgeEval 内部已重试；此处只累计连续失败（如 WebView 已离开 youtube origin），
      // 连续多次即放弃轮询，避免长时间空转刷日志。
      evalFails++;
      if (evalFails >= 5) {
        hilog.warn(0x0, TAG, '[WV] cap-poll eval failed %{public}d times consecutively, stop polling', evalFails);
        break;
      }
    }
  }
  hilog.warn(0x0, TAG, '[WV] captured player req timeout');
  if (lastDiag) {
    logCapDiag(iterations, lastDiag);
  }
  return undefined;
}

/** hilog 单行长度有限，长文本分片输出。 */
function logChunked(prefix: string, text: string): void {
  const step = 280;
  for (let i = 0; i < text.length; i += step) {
    hilog.info(0x0, TAG, '%{public}s[%{public}d]=%{public}s', prefix, i / step, text.substring(i, i + step));
  }
}

/** 输出一次捕获诊断：命中/条目/请求体头/全部响应摘要/最近请求头。 */
function logCapDiag(poll: number, diag: CaptureDiag): void {
  hilog.info(0x0, TAG, '[WV] cap diag poll=%{public}d hits=%{public}d n=%{public}d heads=%{public}s',
    poll, diag.hits ?? -1, diag.n ?? -1, (diag.heads ?? []).join(' ~ ').slice(0, 240));
  const resps = diag.resps ?? [];
  for (let i = 0; i < resps.length; i++) {
    const r = resps[i];
    hilog.info(0x0, TAG,
      '[WV] resp[%{public}d] s=%{public}d status=%{public}s vid=%{public}s reason=%{public}s f=%{public}d direct=%{public}d cipher=%{public}d potUrls=%{public}d u=%{public}s',
      i, r.s ?? -9, r.status ?? '', r.vid ?? '', r.reason ?? '', r.f ?? 0, r.direct ?? 0,
      r.cipher ?? 0, r.potUrls ?? 0, r.u ?? '');
  }
  if ((diag.h ?? '').length > 0) {
    hilog.info(0x0, TAG, '[WV] last req headers=%{public}s', (diag.h ?? '').slice(0, 240));
  }
}

/**
 * D4 SABR/UMP 原型脚本（页内执行，SmartTube exoplayer-amzn-2.10.6 参考实现）：
 * - 数据源：ytInitialPlayerResponse.streamingData（serverAbrStreamingUrl /
 *   videoPlaybackUstreamerConfig / adaptive itags），兜底扫 __appDlResps，再兜底
 *   __appDlMediaUrls 里真实 sabr=1 的 mu URL 作 POST 目标；ustreamerConfig 优先用
 *   uconfOverride（D4.2 从页内播放器自己的 SABR POST 解剖提取——ipr/resps 均无
 *   此字段，缺它必报 sabr.malformed_config）；
 * - 请求：手写 protobuf 编码 VideoPlaybackAbrRequest{ clientAbrState / preferred
 *   audio+video FormatIds / ustreamerConfig / streamerContext(clientInfo+可选 pot) }，
 *   POST 目标 + "&rn=N"，头 application/x-protobuf + Accept: application/vnd.yt-ump；
 * - 响应：UMP 前缀 varint 帧流（首字节高位定长：<128=1B、<192=2B、<224=3B、<240=4B、
 *   其余 5B），解析 part 清单与 SABR_REDIRECT(43)/SABR_ERROR(44)/MEDIA(21)/
 *   NEXT_REQUEST_POLICY(35)/MEDIA_HEADER(20) 细节；
 * - 双通道：body b64/目标/构建信息存 __appDlUmpReqB64/__appDlUmpTarget/
 *   __appDlUmpInfo（原生 POST 绕开 CORS 预检，rn+10），就绪标记
 *   __appDlUmpReadyR{rn}；页内同时发 text/plain 简单请求（无预检，rn+20），
 *   结果存 __appDlUmpR{rn}（JSON），原生侧轮询取回。
 */
function buildUmpProbeScript(pot: string, webVersion: string, rn: number, uconfOverride: string): string {
  return `var POT=${JSON.stringify(pot)};var WEBVER=${JSON.stringify(webVersion)};var RN=${rn};`
  + `var OCONF=${JSON.stringify(uconfOverride)};`
  + `(function(){var VN='__appDlUmpR'+RN;window[VN]='PENDING';`
  + `var out=function(o){try{window[VN]=JSON.stringify(o);}catch(e){}};`
  + `var fail=function(o){out(o);try{window['__appDlUmpReadyR'+RN]='ERR';}catch(e2){}};`
  + `try{`
  + `var y=window.ytInitialPlayerResponse;var sd=(y&&y.streamingData)||{};`
  + `var sabrUrl=String(sd.serverAbrStreamingUrl||'');`
  + `var uconf=OCONF||String(sd.videoPlaybackUstreamerConfig||'');`
  + `var af=sd.adaptiveFormats||[];var tSrc=sabrUrl?'ipr':'';var uSrc=OCONF?'page':(uconf?'ipr':'');`
    + `var rs=window.__appDlResps||[];`
    + `if((!sabrUrl||!uconf)&&rs.length){for(var j=rs.length-1;j>=0;j--){`
    + `var rt=String((rs[j]&&rs[j].t)||'');if(rt.indexOf('serverAbrStreamingUrl')<0)continue;`
    + `try{var pj=JSON.parse(rt);var psd=(pj&&pj.streamingData)||{};`
    + `if(!sabrUrl&&psd.serverAbrStreamingUrl){sabrUrl=String(psd.serverAbrStreamingUrl);if(!tSrc)tSrc='resp';}`
    + `if(!uconf&&psd.videoPlaybackUstreamerConfig){uconf=String(psd.videoPlaybackUstreamerConfig);if(!uSrc)uSrc='resp';}`
    + `if(!af.length&&psd.adaptiveFormats)af=psd.adaptiveFormats;`
    + `if(sabrUrl&&uconf)break;}catch(e3){}}}`
    + `var mus=window.__appDlMediaUrls||[];var mu=(mus&&mus.length)?String(mus[mus.length-1]):'';`
    + `var target=sabrUrl||mu;`
    + `if(!target){fail({err:'NO_TARGET',sabrUrlLen:0,uconfLen:uconf.length,muLen:mu.length});return;}`
    + `var aIts=[],vIts=[];`
    + `for(var i=0;i<af.length;i++){var fm=af[i]||{};var it=fm.itag;if(!it)continue;`
    + `var mt=String(fm.mimeType||'');`
    + `if(mt.indexOf('audio/')===0){if(aIts.indexOf(it)<0)aIts.push(it);}`
    + `else if(mt.indexOf('video/')===0){if(vIts.indexOf(it)<0)vIts.push(it);}}`
    + `var enc=new TextEncoder();`
    + `function vi(n){var r=[];n=Math.floor(n);do{var b=n&127;n=Math.floor(n/128);if(n>0)b|=128;r.push(b);}while(n>0);return r;}`
    + `function tg(f,w){return vi((f<<3)|w);}`
    + `function by(f,b){return tg(f,2).concat(vi(b.length),b);}`
    + `function st(f,s){return by(f,Array.prototype.slice.call(enc.encode(String(s||''))));}`
    + `function vf(f,n){return tg(f,0).concat(vi(n));}`
    + `function fx(f,x){var bb=new ArrayBuffer(4);new DataView(bb).setFloat32(0,x,true);`
    + `return tg(f,5).concat(Array.prototype.slice.call(new Uint8Array(bb)));}`
    + `function ids(field,its){var r=[];for(var k=0;k<its.length&&k<8;k++)r=r.concat(by(field,vf(1,its[k])));return r;}`
    + `function b64u(s){s=String(s||'').replace(/-/g,'+').replace(/_/g,'/');while(s.length%4)s+='=';`
    + `var bin=atob(s),r=new Array(bin.length);for(var q=0;q<bin.length;q++)r[q]=bin.charCodeAt(q);return r;}`
    + `var cas=vf(28,0).concat(fx(35,1),vf(40,2),vf(46,0),vf(68,0),vf(22,0),vf(23,2000000));`
    + `var ci=vf(16,1).concat(st(17,WEBVER),st(18,'Windows'),st(19,'10.0'));`
    + `var scx=by(1,ci);var POTB=b64u(POT);if(POTB.length)scx=scx.concat(by(2,POTB));`
    + `var req=by(1,cas).concat(ids(16,aIts),ids(17,vIts));`
    + `if(uconf)req=req.concat(by(5,b64u(uconf)));`
    + `req=req.concat(by(19,scx));`
    + `var body=new Uint8Array(req);`
    // body 就绪：b64/目标/构建信息交原生 POST（绕开 CORS 预检），页内同时发
    // text/plain 简单请求对照（无预检，验证 x-protobuf 失败是否 CORS 所致）。
    + `try{window.__appDlUmpReqB64=btoa(String.fromCharCode.apply(null,body));}catch(e4){window.__appDlUmpReqB64='';}`
    + `window.__appDlUmpTarget=target;`
    + `window.__appDlUmpInfo=JSON.stringify({reqLen:body.length,sabrUrlLen:sabrUrl.length,uconfLen:uconf.length,`
    + `muLen:mu.length,tSrc:tSrc,uSrc:uSrc,aIts:aIts.join(','),vIts:vIts.join(',')});`
    + `try{window['__appDlUmpReadyR'+RN]='BUILT';}catch(e5){}`
    + `var url2=target+(target.indexOf('?')>=0?'&':'?')+'rn='+(RN+20);`
    + `fetch(url2,{method:'POST',headers:{'Content-Type':'text/plain','Accept':'application/vnd.yt-ump'},body:body})`
    + `.then(function(r){var ct=r.headers.get('content-type')||'';`
    + `return r.arrayBuffer().then(function(buf){`
    + `var u8=new Uint8Array(buf);var hx='';`
    + `for(var h=0;h<Math.min(16,u8.length);h++){hx+=('0'+u8[h].toString(16)).slice(-2);}`
    + `var res={status:r.status,ct:ct,reqLen:body.length,bodyLen:u8.length,headHex:hx,`
    + `sabrUrlLen:sabrUrl.length,uconfLen:uconf.length,tSrc:tSrc,uSrc:uSrc,muLen:mu.length,`
    + `targetHead:target.substring(0,80),aIts:aIts.join(','),vIts:vIts.join(','),`
    + `parts:[],redirect:'',errType:'',errCode:-1,cookie:0,mediaBytes:0,headerItags:''};`
    + `function rvp(a,p){var first=a[p.i];p.i++;`
    + `var sz=first<128?1:first<192?2:first<224?3:first<240?4:5;`
    + `var result=0,shift;if(sz===5){shift=3;}else{shift=8-sz;result=first&((1<<shift)-1);}`
    + `for(var k=1;k<sz;k++){var b=a[p.i];p.i++;`
    + `if(shift<26){result=result|(b<<shift);}else{result=result+b*Math.pow(2,shift);}`
    + `shift+=8;}return result;}`
    + `function svp(a,p){var r2=0,s2=0,b2;do{b2=a[p.i];p.i++;r2+=(b2&127)*Math.pow(2,s2);s2+=7;}while(b2&128);return r2;}`
    + `function flds(a){var o={};var p={i:0};`
    + `while(p.i<a.length){var t2=svp(a,p);var fn=t2>>3,wt=t2&7;`
    + `if(wt===0){o[fn]=svp(a,p);}`
    + `else if(wt===2){var l2=svp(a,p);o[fn]=a.subarray(p.i,p.i+l2);p.i+=l2;}`
    + `else if(wt===5){p.i+=4;}`
    + `else if(wt===1){p.i+=8;}`
    + `else{break;}}return o;}`
    + `function ab2s(b){var s='';for(var q2=0;q2<b.length;q2++)s+=String.fromCharCode(b[q2]);return s;}`
    + `var p={i:0},guard=0;`
    + `while(p.i<u8.length&&guard<40){guard++;`
    + `var pt=rvp(u8,p),sz=rvp(u8,p);`
    + `if(p.i+sz>u8.length){res.parts.push({id:pt,sz:sz,trunc:1});break;}`
    + `var pl=u8.subarray(p.i,p.i+sz);p.i+=sz;`
    + `res.parts.push({id:pt,sz:sz});`
    + `if(pt===43){res.redirect=ab2s(flds(pl)[1]||[]);}`
    + `else if(pt===44){var ef=flds(pl);res.errType=ab2s(ef[1]||[]);`
    + `var ee=ef[3];if(ee&&ee.length){var sc=flds(ee)[1];if(typeof sc==='number')res.errCode=sc;}}`
    + `else if(pt===21){res.mediaBytes+=sz;}`
    + `else if(pt===20){var mi=flds(pl)[3];if(typeof mi==='number'){`
    + `res.headerItags+=(res.headerItags?',':'')+mi;}}`
    + `else if(pt===35){var ck=flds(pl)[7];if(ck&&ck.length)res.cookie=ck.length;}}`
    + `out(res);});})`
    + `.catch(function(e){out({err:'FETCH_ERR',msg:String(e&&e.message?e.message:e),reqLen:body.length,`
    + `sabrUrlLen:sabrUrl.length,uconfLen:uconf.length,muLen:mu.length,targetHead:target.substring(0,80)});});`
    + `}catch(e2){fail({err:'SCRIPT_ERR',msg:String(e2&&e2.message?e2.message:e)});}})()`;
}

/** 输出一次 D4 UMP 实验结果。 */
function logUmpDiag(tag: string, diag: UmpResultDiag): void {
  if ((diag.err ?? '').length > 0) {
    hilog.warn(0x0, TAG, '[%{public}s] err=%{public}s msg=%{public}s reqLen=%{public}d sabrUrlLen=%{public}d uconfLen=%{public}d muLen=%{public}d',
      tag, diag.err ?? '', (diag.msg ?? '').slice(0, 100), diag.reqLen ?? 0,
      diag.sabrUrlLen ?? 0, diag.uconfLen ?? 0, diag.muLen ?? 0);
    if ((diag.targetHead ?? '').length > 0) {
      hilog.info(0x0, TAG, '[%{public}s] target=%{public}s', tag, diag.targetHead ?? '');
    }
    return;
  }
  hilog.info(0x0, TAG,
    '[%{public}s] status=%{public}d ct=%{public}s reqLen=%{public}d bodyLen=%{public}d headHex=%{public}s tSrc=%{public}s uSrc=%{public}s',
    tag, diag.status ?? -1, diag.ct ?? '', diag.reqLen ?? 0, diag.bodyLen ?? 0,
    diag.headHex ?? '', diag.tSrc ?? '', diag.uSrc ?? '');
  hilog.info(0x0, TAG,
    '[%{public}s] sabrUrlLen=%{public}d uconfLen=%{public}d muLen=%{public}d aIts=%{public}s vIts=%{public}s',
    tag, diag.sabrUrlLen ?? 0, diag.uconfLen ?? 0, diag.muLen ?? 0,
    diag.aIts ?? '', diag.vIts ?? '');
  const parts = diag.parts ?? [];
  let partsStr = '';
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i];
    partsStr += `${p.id ?? -1}:${p.sz ?? 0}${p.trunc === 1 ? '!' : ''} `;
  }
  logChunked(`[${tag}] parts`, partsStr);
  hilog.info(0x0, TAG,
    '[%{public}s] mediaBytes=%{public}d cookie=%{public}d headerItags=%{public}s redirectLen=%{public}d',
    tag, diag.mediaBytes ?? 0, diag.cookie ?? 0, diag.headerItags ?? '', (diag.redirect ?? '').length);
  if ((diag.redirect ?? '').length > 0) {
    logChunked(`[${tag}] redirect`, diag.redirect ?? '');
  }
  if ((diag.errType ?? '').length > 0) {
    hilog.warn(0x0, TAG, '[%{public}s] SABR_ERROR type=%{public}s code=%{public}d',
      tag, diag.errType ?? '', diag.errCode ?? -1);
  }
}

/** UMP 前缀 varint 读取（SmartTube UMPDecoder 语义）：首字节高位定长。pos[0] 为读指针。 */
function umpReadPrefixVarint(data: Uint8Array, pos: number[]): number {
  const first = data[pos[0]];
  pos[0]++;
  const size = first < 128 ? 1 : first < 192 ? 2 : first < 224 ? 3 : first < 240 ? 4 : 5;
  let result = 0;
  let shift = 0;
  if (size === 5) {
    shift = 3;
  } else {
    shift = 8 - size;
    result = first & ((1 << shift) - 1);
  }
  for (let k = 1; k < size; k++) {
    const b = data[pos[0]];
    pos[0]++;
    if (shift < 26) {
      result = result | (b << shift);
    } else {
      result = result + b * Math.pow(2, shift);
    }
    shift += 8;
  }
  return result;
}

/** 标准 protobuf varint 读取。 */
function pbReadStdVarint(data: Uint8Array, pos: number[]): number {
  let result = 0;
  let shift = 0;
  let b = 0;
  do {
    b = data[pos[0]];
    pos[0]++;
    result += (b & 0x7f) * Math.pow(2, shift);
    shift += 7;
  } while ((b & 0x80) !== 0);
  return result;
}

/** 标准 protobuf 消息中找指定 wire-2 字段的 bytes 载荷，找不到返回 undefined。 */
function pbFindBytesField(data: Uint8Array, want: number): Uint8Array | undefined {
  const pos: number[] = [0];
  while (pos[0] < data.length) {
    const tag = pbReadStdVarint(data, pos);
    const field = Math.floor(tag / 8);
    const wire = tag % 8;
    if (wire === 0) {
      pbReadStdVarint(data, pos);
    } else if (wire === 2) {
      const len = pbReadStdVarint(data, pos);
      const start = pos[0];
      if (start + len > data.length) {
        return undefined;
      }
      pos[0] += len;
      if (field === want) {
        return data.subarray(start, start + len);
      }
    } else if (wire === 5) {
      pos[0] += 4;
    } else if (wire === 1) {
      pos[0] += 8;
    } else {
      return undefined;
    }
  }
  return undefined;
}

/** 标准 protobuf 消息中找指定 varint 字段值，找不到返回 -1。 */
function pbFindVarintField(data: Uint8Array, want: number): number {
  const pos: number[] = [0];
  while (pos[0] < data.length) {
    const tag = pbReadStdVarint(data, pos);
    const field = Math.floor(tag / 8);
    const wire = tag % 8;
    if (wire === 0) {
      const value = pbReadStdVarint(data, pos);
      if (field === want) {
        return value;
      }
    } else if (wire === 2) {
      const len = pbReadStdVarint(data, pos);
      pos[0] += len;
      if (pos[0] > data.length) {
        return -1;
      }
    } else if (wire === 5) {
      pos[0] += 4;
    } else if (wire === 1) {
      pos[0] += 8;
    } else {
      return -1;
    }
  }
  return -1;
}

/** bytes 转 ASCII 字符串（redirect URL / 错误 type 均为 ASCII）。 */
function umpBytesToAscii(data: Uint8Array): string {
  let s = '';
  for (let i = 0; i < data.length; i++) {
    s += String.fromCharCode(data[i]);
  }
  return s;
}

/** 原生解析 UMP 帧流并输出诊断（与页内解析同构，CORS 之外的兜底通道）。 */
function parseUmpNative(tag: string, httpCode: number, data: Uint8Array): void {
  let hx = '';
  const hxLen = data.length < 16 ? data.length : 16;
  for (let i = 0; i < hxLen; i++) {
    hx += ('0' + data[i].toString(16)).slice(-2);
  }
  hilog.info(0x0, TAG, '[%{public}s] natv parse http=%{public}d len=%{public}d head=%{public}s',
    tag, httpCode, data.length, hx);
  const pos: number[] = [0];
  let partsStr = '';
  let mediaBytes = 0;
  let redirect = '';
  let errType = '';
  let errCode = -1;
  let cookieLen = 0;
  let headerItags = '';
  let mhDetail = '';
  let mhCount = 0;
  let guard = 0;
  while (pos[0] < data.length && guard < 40) {
    guard++;
    const pt = umpReadPrefixVarint(data, pos);
    const sz = umpReadPrefixVarint(data, pos);
    if (pos[0] + sz > data.length) {
      partsStr += `${pt}:${sz}! `;
      break;
    }
    const payload = data.subarray(pos[0], pos[0] + sz);
    pos[0] += sz;
    partsStr += `${pt}:${sz} `;
    if (pt === 43) {
      const urlBytes = pbFindBytesField(payload, 1);
      if (urlBytes) {
        redirect = umpBytesToAscii(urlBytes);
      }
    } else if (pt === 44) {
      const typeBytes = pbFindBytesField(payload, 1);
      if (typeBytes) {
        errType = umpBytesToAscii(typeBytes);
      }
      const errBytes = pbFindBytesField(payload, 3);
      if (errBytes) {
        errCode = pbFindVarintField(errBytes, 1);
      }
    } else if (pt === 21) {
      mediaBytes += sz;
    } else if (pt === 20) {
      // MediaHeader：itag(3)/isInitSeg(8)/seq(9)/startMs(11)/durationMs(12)。
      const itag = pbFindVarintField(payload, 3);
      if (itag >= 0) {
        headerItags += `${itag} `;
      }
      const isInit = pbFindVarintField(payload, 8);
      const seq = pbFindVarintField(payload, 9);
      const startMs = pbFindVarintField(payload, 11);
      const durMs = pbFindVarintField(payload, 12);
      if (mhCount < 10) {
        mhDetail += `i${itag}${isInit === 1 ? 'init' : ''} seq${seq} @${startMs}+${durMs} | `;
        mhCount++;
      }
    } else if (pt === 35) {
      const ck = pbFindBytesField(payload, 7);
      if (ck) {
        cookieLen = ck.length;
      }
    }
  }
  logChunked(`[${tag}] natv parts`, partsStr);
  hilog.info(0x0, TAG, '[%{public}s] natv mediaBytes=%{public}d cookieLen=%{public}d headerItags=%{public}s',
    tag, mediaBytes, cookieLen, headerItags);
  if (mhDetail.length > 0) {
    logChunked(`[${tag}] natv mediaHeaders`, mhDetail);
  }
  if (redirect.length > 0) {
    logChunked(`[${tag}] natv redirect`, redirect);
  }
  if (errType.length > 0) {
    hilog.warn(0x0, TAG, '[%{public}s] natv SABR_ERROR type=%{public}s code=%{public}d', tag, errType, errCode);
  }
}

interface UmpHttpPostResult {
  httpCode: number;
  data: Uint8Array; // 空 = 失败/空响应。
}

interface UmpStreamPostResult {
  httpCode: number;
  totalBytes: number;
}

/**
 * 增量 UMP 流式解析器：在 requestInStream 的 dataReceive 回调中逐块消费前缀 varint 帧，
 * 每完成一个 MEDIA_END（part 22）即刻回调 onSegment，避免整轮 60~130MB 全部落完才吐流。
 */
class UmpStreamParser {
  private buf: Uint8Array = new Uint8Array(65536);
  private head: number = 0;
  private tail: number = 0;
  private peekLen: number = 0;
  private partsCount: number = 0;
  private readonly tag: string;
  private readonly store: SabrUmpStore;
  private readonly onSegment: () => void;
  nHdr: number = 0;
  nMed: number = 0;
  nEnd: number = 0;
  mediaBytes: number = 0;
  totalBytes: number = 0;

  constructor(tag: string, store: SabrUmpStore, onSegment: () => void) {
    this.tag = tag;
    this.store = store;
    this.onSegment = onSegment;
    this.store.pending.clear();
    this.store.backoffMs = 0;
    this.store.targetVideoAheadMs = 0;
    this.store.targetAudioAheadMs = 0;
    this.store.errorType = '';
    this.store.errorCode = -1;
    this.store.redirect = '';
  }

  private peekPrefixVarint(offset: number): number {
    if (offset >= this.tail) {
      this.peekLen = 0;
      return -1;
    }
    const first = this.buf[offset];
    const size = first < 128 ? 1 : first < 192 ? 2 : first < 224 ? 3 : first < 240 ? 4 : 5;
    if (offset + size > this.tail) {
      this.peekLen = 0;
      return -1;
    }
    let result = 0;
    let shift = 0;
    if (size === 5) {
      shift = 3;
    } else {
      shift = 8 - size;
      result = first & ((1 << shift) - 1);
    }
    for (let k = 1; k < size; k++) {
      const b = this.buf[offset + k];
      if (shift < 26) {
        result = result | (b << shift);
      } else {
        result = result + b * Math.pow(2, shift);
      }
      shift += 8;
    }
    this.peekLen = size;
    return result;
  }

  push(incoming: Uint8Array): void {
    const addLen = incoming.length;
    if (addLen === 0) {
      return;
    }
    this.totalBytes += addLen;
    if (this.head === this.tail) {
      this.head = 0;
      this.tail = 0;
    }
    const avail = this.tail - this.head;
    if (this.tail + addLen > this.buf.length) {
      if (avail + addLen <= this.buf.length) {
        if (avail > 0) {
          this.buf.copyWithin(0, this.head, this.tail);
        }
        this.head = 0;
        this.tail = avail;
      } else {
        let cap = this.buf.length;
        while (cap < avail + addLen) {
          cap *= 2;
        }
        const grown = new Uint8Array(cap);
        if (avail > 0) {
          grown.set(this.buf.subarray(this.head, this.tail), 0);
        }
        this.buf = grown;
        this.head = 0;
        this.tail = avail;
      }
    }
    this.buf.set(incoming, this.tail);
    this.tail += addLen;

    while (this.head < this.tail && this.partsCount < 500000) {
      const pt = this.peekPrefixVarint(this.head);
      if (pt < 0) {
        break;
      }
      const ptLen = this.peekLen;
      const sz = this.peekPrefixVarint(this.head + ptLen);
      if (sz < 0) {
        break;
      }
      const szLen = this.peekLen;
      const payloadStart = this.head + ptLen + szLen;
      if (payloadStart + sz > this.tail) {
        break;
      }
      this.partsCount++;
      const payload = this.buf.subarray(payloadStart, payloadStart + sz);
      this.head = payloadStart + sz;
      this.handlePart(pt, payload);
    }
    if (this.head === this.tail) {
      this.head = 0;
      this.tail = 0;
    }
  }

  private handlePart(pt: number, payload: Uint8Array): void {
    if (pt === 20) {
      this.nHdr++;
      const seg: SabrUmpSeg = {
        headerId: pbFindVarintField(payload, 1),
        itag: pbFindVarintField(payload, 3),
        isInit: pbFindVarintField(payload, 8) === 1,
        seq: pbFindVarintField(payload, 9),
        startMs: pbFindVarintField(payload, 11),
        durMs: pbFindVarintField(payload, 12),
        chunks: [],
        total: 0
      };
      if (seg.headerId >= 0 && (seg.itag === this.store.video.itag || seg.itag === this.store.audio.itag)) {
        this.store.pending.set(seg.headerId, seg);
      }
    } else if (pt === 21) {
      this.nMed++;
      this.mediaBytes += payload.length;
      const p2: number[] = [0];
      const hid = pbReadStdVarint(payload, p2);
      const seg = this.store.pending.get(hid);
      if (seg !== undefined) {
        const mediaLen = payload.length - p2[0];
        if (mediaLen > 0) {
          const copy = new Uint8Array(mediaLen);
          copy.set(payload.subarray(p2[0]));
          seg.chunks.push(copy);
          seg.total += mediaLen;
        }
      }
    } else if (pt === 22) {
      this.nEnd++;
      const p2: number[] = [0];
      const hid = pbReadStdVarint(payload, p2);
      const seg = this.store.pending.get(hid);
      if (seg !== undefined) {
        this.store.pending.delete(hid);
        sabrStoreSegment(this.store, seg);
        this.onSegment();
      }
    } else if (pt === 35) {
      this.store.targetAudioAheadMs = pbFindVarintField(payload, 1);
      this.store.targetVideoAheadMs = pbFindVarintField(payload, 2);
      this.store.backoffMs = pbFindVarintField(payload, 4);
      hilog.info(0x0, TAG,
        '[%{public}s] NEXT_REQUEST_POLICY backoff=%{public}dms targetAhead a=%{public}dms v=%{public}dms',
        this.tag, this.store.backoffMs, this.store.targetAudioAheadMs, this.store.targetVideoAheadMs);
    } else if (pt === 43) {
      const urlBytes = pbFindBytesField(payload, 1);
      if (urlBytes) {
        this.store.redirect = umpBytesToAscii(urlBytes);
      }
    } else if (pt === 44) {
      const typeBytes = pbFindBytesField(payload, 1);
      if (typeBytes) {
        this.store.errorType = umpBytesToAscii(typeBytes);
      }
      const errBytes = pbFindBytesField(payload, 3);
      if (errBytes) {
        this.store.errorCode = pbFindVarintField(errBytes, 1);
      }
    } else if (pt === 62) {
      this.store.endOfTrack = true;
    }
  }

  logSummary(): void {
    hilog.info(0x0, TAG,
      '[%{public}s] stream acc hdr=%{public}d med=%{public}d end=%{public}d mediaBytes=%{public}d pending=%{public}d eot=%{public}s err=%{public}s',
      this.tag, this.nHdr, this.nMed, this.nEnd, this.mediaBytes, this.store.pending.size,
      `${this.store.endOfTrack}`, this.store.errorType);
    if (this.store.redirect.length > 0) {
      logChunked(`[${this.tag}] acc redirect`, this.store.redirect);
    }
  }
}

/** 流式 UMP POST：边收 dataReceive 边喂给 UmpStreamParser，不缓存整个 60~130MB 响应体。 */
async function umpHttpPostStream(tag: string, url: string, bodyB64: string, wvUa: string,
  parser: UmpStreamParser, onClient?: (client?: http.HttpRequest) => void): Promise<UmpStreamPostResult> {
  const client = http.createHttp();
  onClient?.(client);
  try {
    const bodyBuf = buffer.from(bodyB64, 'base64');
    const bodyAb = new ArrayBuffer(bodyBuf.length);
    const bodyView = new Uint8Array(bodyAb);
    for (let bi = 0; bi < bodyBuf.length; bi++) {
      bodyView[bi] = bodyBuf[bi];
    }
    const headers: Record<string, string> = {
      'Content-Type': 'application/x-protobuf',
      'Accept': 'application/vnd.yt-ump',
      'User-Agent': wvUa,
      'Origin': 'https://www.youtube.com',
      'Referer': 'https://www.youtube.com/'
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      connectTimeout: 8000,
      readTimeout: 45000,
      extraData: bodyAb
    };
    ProxyHttp.applyProxyToOptions(options, url);
    client.on('dataReceive', (chunk: ArrayBuffer) => {
      if (chunk.byteLength > 0) {
        parser.push(new Uint8Array(chunk));
      }
    });
    const started = Date.now();
    hilog.info(0x0, TAG, '[%{public}s] natv stream POST start len=%{public}d url=%{public}s',
      tag, bodyBuf.length, url.slice(0, 110));
    const responseCode = await client.requestInStream(url, options);
    const elapsed = Date.now() - started;
    hilog.info(0x0, TAG, '[%{public}s] natv stream POST http=%{public}d ms=%{public}d bodyLen=%{public}d',
      tag, responseCode, elapsed, parser.totalBytes);
    parser.logSummary();
    return { httpCode: responseCode, totalBytes: parser.totalBytes };
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, '[%{public}s] natv stream POST failed: code=%{public}d msg=%{public}s',
      tag, err.code, err.message ?? '');
    return { httpCode: 0, totalBytes: parser.totalBytes };
  } finally {
    onClient?.(undefined);
    try {
      client.off('dataReceive');
    } catch (_) {
    }
    try {
      client.destroy();
    } catch (_) {
    }
  }
}

/**
 * 原生 UMP POST（绕开页内 CORS 预检）：b64 body → x-protobuf 头 POST → 原始响应字节。
 * 显式拷贝到全新 ArrayBuffer：run 17 里 Buffer.buffer.slice 的产物在 >1KB body
 * 上触发 http.request 401 Parameter error（小 body 正常），疑似底层 buffer 池化/
 * resizable ArrayBuffer 兼容问题。
 */
async function umpHttpPostRaw(tag: string, url: string, bodyB64: string, wvUa: string): Promise<UmpHttpPostResult> {
  const client = http.createHttp();
  try {
    const bodyBuf = buffer.from(bodyB64, 'base64');
    const bodyAb = new ArrayBuffer(bodyBuf.length);
    const bodyView = new Uint8Array(bodyAb);
    for (let bi = 0; bi < bodyBuf.length; bi++) {
      bodyView[bi] = bodyBuf[bi];
    }
    const headers: Record<string, string> = {
      'Content-Type': 'application/x-protobuf',
      'Accept': 'application/vnd.yt-ump',
      'User-Agent': wvUa,
      'Origin': 'https://www.youtube.com',
      'Referer': 'https://www.youtube.com/'
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      connectTimeout: 8000,
      readTimeout: 45000,
      extraData: bodyAb
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const chunks: Uint8Array[] = [];
    let totalLen = 0;
    client.on('dataReceive', (chunk: ArrayBuffer) => {
      if (chunk.byteLength > 0) {
        const copy = new Uint8Array(chunk.byteLength);
        copy.set(new Uint8Array(chunk));
        chunks.push(copy);
        totalLen += copy.byteLength;
      }
    });
    const started = Date.now();
    hilog.info(0x0, TAG, '[%{public}s] natv POST start len=%{public}d abLen=%{public}d url=%{public}s',
      tag, bodyBuf.length, bodyAb.byteLength, url.slice(0, 110));
    const responseCode = await client.requestInStream(url, options);
    const elapsed = Date.now() - started;
    const data = new Uint8Array(totalLen);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      data.set(chunks[i], offset);
      offset += chunks[i].byteLength;
    }
    hilog.info(0x0, TAG, '[%{public}s] natv POST http=%{public}d ms=%{public}d bodyLen=%{public}d',
      tag, responseCode, elapsed, data.length);
    return { httpCode: responseCode, data: data };
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, '[%{public}s] natv POST failed: code=%{public}d msg=%{public}s',
      tag, err.code, err.message ?? '');
    return { httpCode: 0, data: new Uint8Array(0) };
  } finally {
    try {
      client.off('dataReceive');
    } catch (_) {
    }
    client.destroy();
  }
}

/** 原生 UMP POST + 解析诊断（D4.3 变体通道）。 */
async function umpPostNative(tag: string, url: string, bodyB64: string, wvUa: string): Promise<void> {
  const result = await umpHttpPostRaw(tag, url, bodyB64, wvUa);
  if (result.data.length > 0) {
    parseUmpNative(tag, result.httpCode, result.data);
  }
}

/** D4.2：解剖页内播放器的 VideoPlaybackAbrRequest（标准 protobuf 顶层字段遍历）。 */
function dissectAbrRequest(tag: string, data: Uint8Array): AbrDissectDiag {
  const pos: number[] = [0];
  let fields = '';
  let uconfB64 = '';
  let potLen = 0;
  let cookieLen = 0;
  let clientInfo = '';
  let clientInfoBytes: Uint8Array = new Uint8Array(0);
  let potBytes: Uint8Array = new Uint8Array(0);
  let cookieBytes: Uint8Array = new Uint8Array(0);
  let clientAbrStateInfo = '';
  const f16Entries: Uint8Array[] = [];
  const f2Entries: Uint8Array[] = [];
  let audio140Entry: Uint8Array = new Uint8Array(0);
  let guard = 0;
  while (pos[0] < data.length && guard < 64) {
    guard++;
    const tagv = pbReadStdVarint(data, pos);
    const field = Math.floor(tagv / 8);
    const wire = tagv % 8;
    if (wire === 0) {
      const v = pbReadStdVarint(data, pos);
      fields += `${field}:v${v} `;
    } else if (wire === 2) {
      const ln = pbReadStdVarint(data, pos);
      const start = pos[0];
      if (start + ln > data.length) {
        fields += `${field}:${ln}! `;
        break;
      }
      pos[0] += ln;
      fields += `${field}:${ln} `;
      const payload = data.subarray(start, start + ln);
      if (field === 1) {
        // ClientAbrState：playerTimeMs(28)/bandwidthEstimate(23)/audioTrackId(69)。
        const ptm = pbFindVarintField(payload, 28);
        const bwe = pbFindVarintField(payload, 23);
        const ati = pbFindBytesField(payload, 69);
        clientAbrStateInfo = `ptm=${ptm} bwe=${bwe} audioTrackIdLen=${ati ? ati.length : 0}`;
      } else if (field === 2) {
        f2Entries.push(payload);
      } else if (field === 5) {
        uconfB64 = buffer.from(payload).toString('base64');
      } else if (field === 16) {
        f16Entries.push(payload);
      } else if (field === 19) {
        // StreamerContext：clientInfo(1)/poToken(2)/playbackCookie(3)。
        const ciB = pbFindBytesField(payload, 1);
        if (ciB) {
          clientInfoBytes = ciB;
          const cn = pbFindVarintField(ciB, 16);
          const cvBytes = pbFindBytesField(ciB, 17);
          clientInfo = `cn=${cn} cvLen=${cvBytes ? cvBytes.length : 0}`;
        }
        const ptB = pbFindBytesField(payload, 2);
        if (ptB) {
          potLen = ptB.length;
          potBytes = ptB;
        }
        const ckB = pbFindBytesField(payload, 3);
        if (ckB) {
          cookieLen = ckB.length;
          cookieBytes = ckB;
        }
      }
    } else if (wire === 5) {
      pos[0] += 4;
    } else if (wire === 1) {
      pos[0] += 8;
    } else {
      break;
    }
  }
  logChunked(`[${tag}] dissect fields`, fields);
  hilog.info(0x0, TAG, '[%{public}s] dissect uconfB64Len=%{public}d potLen=%{public}d cookieLen=%{public}d clientInfo=%{public}s clientAbrState=%{public}s',
    tag, uconfB64.length, potLen, cookieLen, clientInfo, clientAbrStateInfo);
  let f16s = '';
  for (let i = 0; i < f16Entries.length && i < 12; i++) {
    f16s += decodeFormatId(f16Entries[i]) + ' | ';
  }
  logChunked(`[${tag}] dissect f16 audio prefs (${f16Entries.length})`, f16s);
  let f2s = '';
  for (let i = 0; i < f2Entries.length && i < 4; i++) {
    f2s += decodeFormatId(f2Entries[i]) + ' | ';
  }
  logChunked(`[${tag}] dissect f2 selected (${f2Entries.length})`, f2s);
  for (let i = 0; i < f16Entries.length; i++) {
    if (pbFormatIdItag(f16Entries[i]) === 140) {
      audio140Entry = f16Entries[i];
      break;
    }
  }
  return {
    fields: fields,
    uconfB64: uconfB64,
    potLen: potLen,
    cookieLen: cookieLen,
    clientInfo: clientInfo,
    clientInfoBytes: clientInfoBytes,
    potBytes: potBytes,
    cookieBytes: cookieBytes,
    clientAbrStateInfo: clientAbrStateInfo,
    f16Entries: f16Entries,
    f2Entries: f2Entries,
    audio140Entry: audio140Entry
  };
}

function pbAppendTag(out: number[], field: number, wire: number): void {
  let v = field * 8 + wire;
  while (v > 127) {
    out.push((v & 127) | 128);
    v = Math.floor(v / 128);
  }
  out.push(v);
}

function pbAppendLen(out: number[], ln: number): void {
  let v = ln;
  while (v > 127) {
    out.push((v & 127) | 128);
    v = Math.floor(v / 128);
  }
  out.push(v);
}

function pbAppendVarint(out: number[], v: number): void {
  let x = v;
  while (x > 127) {
    out.push((x & 127) | 128);
    x = Math.floor(x / 128);
  }
  out.push(x);
}

function pbAppendVarintField(out: number[], field: number, v: number): void {
  pbAppendTag(out, field, 0);
  pbAppendVarint(out, v);
}

function pbAppendFixed32Field(out: number[], field: number, v: number): void {
  pbAppendTag(out, field, 5);
  out.push(v & 0xff);
  out.push((v >>> 8) & 0xff);
  out.push((v >>> 16) & 0xff);
  out.push((v >>> 24) & 0xff);
}

function pbAppendBytesField(out: number[], field: number, payload: Uint8Array): void {
  pbAppendTag(out, field, 2);
  pbAppendLen(out, payload.length);
  for (let i = 0; i < payload.length; i++) {
    out.push(payload[i]);
  }
}

function pbAppendVarintBig(out: number[], v: bigint): void {
  let n = v;
  if (n < 0n) {
    n = 0n;
  }
  while (n >= 0x80n) {
    out.push(Number((n & 0x7fn) | 0x80n));
    n >>= 7n;
  }
  out.push(Number(n));
}

/** FormatId { itag=1, last_modified=2, xtags=3 }。 */
function pbBuildFormatId(itag: number, lastModified?: string, xtags?: string): Uint8Array {
  const out: number[] = [];
  pbAppendVarintField(out, 1, itag);
  if (lastModified && /^\d+$/.test(lastModified)) {
    try {
      const lm = BigInt(lastModified);
      if (lm > 0n) {
        pbAppendTag(out, 2, 0);
        pbAppendVarintBig(out, lm);
      }
    } catch (_) {
    }
  }
  if (xtags && xtags.length > 0) {
    const xb = new Uint8Array(buffer.from(xtags, 'utf-8').buffer);
    pbAppendBytesField(out, 3, xb);
  }
  return new Uint8Array(out);
}

/** FormatId { itag=1, xtags=3 } 的 itag。 */
function pbFormatIdItag(fm: Uint8Array): number {
  const itag = pbFindVarintField(fm, 1);
  return itag;
}

/** FormatId 可读化：itag + xtags（截断）。 */
function decodeFormatId(fm: Uint8Array): string {
  const itag = pbFormatIdItag(fm);
  const xt = pbFindBytesField(fm, 3);
  if (xt && xt.length > 0) {
    return `itag=${itag} xtags=${umpBytesToAscii(xt).slice(0, 48)}`;
  }
  return `itag=${itag}`;
}

/** 消息内单 varint 字段重写（其余保留），用于 clientAbrState.playerTimeMs=0 等。 */
function pbSetVarintField(msg: Uint8Array, field: number, v: number): Uint8Array {
  const out = pbStripTopFields(msg, [field]);
  pbAppendVarintField(out, field, v);
  return new Uint8Array(out);
}

/** 顶层字段重写：剥掉指定字段，其余原样保留（返回可继续 append 的字节流）。 */
function pbStripTopFields(data: Uint8Array, strip: number[]): number[] {
  const out: number[] = [];
  const pos: number[] = [0];
  let guard = 0;
  while (pos[0] < data.length && guard < 128) {
    guard++;
    const tagStart = pos[0];
    const tagv = pbReadStdVarint(data, pos);
    const field = Math.floor(tagv / 8);
    const wire = tagv % 8;
    if (wire === 0) {
      pbReadStdVarint(data, pos);
      if (strip.indexOf(field) < 0) {
        for (let i = tagStart; i < pos[0]; i++) {
          out.push(data[i]);
        }
      }
    } else if (wire === 2) {
      const ln = pbReadStdVarint(data, pos);
      const start = pos[0];
      if (start + ln > data.length) {
        break;
      }
      pos[0] += ln;
      if (strip.indexOf(field) < 0) {
        for (let i = tagStart; i < pos[0]; i++) {
          out.push(data[i]);
        }
      }
    } else if (wire === 5) {
      pos[0] += 4;
      if (strip.indexOf(field) < 0) {
        for (let i = tagStart; i < pos[0]; i++) {
          out.push(data[i]);
        }
      }
    } else if (wire === 1) {
      pos[0] += 8;
      if (strip.indexOf(field) < 0) {
        for (let i = tagStart; i < pos[0]; i++) {
          out.push(data[i]);
        }
      }
    } else {
      break;
    }
  }
  return out;
}

function u8ToB64(d: Uint8Array): string {
  return buffer.from(d).toString('base64');
}

/** SABR URL 的 rn 参数 +bump（页内 URL 已含 rn，逐请求递增避免 rn 重复被拒）。 */
function nextUmpUrl(url: string, bump: number): string {
  const q = url.indexOf('?rn=');
  const a = url.indexOf('&rn=');
  let idx = -1;
  if (q >= 0) {
    idx = q + 1;
  } else if (a >= 0) {
    idx = a + 1;
  }
  if (idx >= 0) {
    let end = idx + 3;
    while (end < url.length && url.charCodeAt(end) >= 48 && url.charCodeAt(end) <= 57) {
      end++;
    }
    const n = parseInt(url.substring(idx + 3, end)) + bump;
    return url.substring(0, idx) + `rn=${n}` + url.substring(end);
  }
  return url + (url.includes('?') ? '&' : '?') + `rn=${bump}`;
}

// ===================== D5：SABR → UMP segment → fMP4 mux → 本地中继 =====================

interface SabrUmpFrag {
  seq: number;
  startMs: number;
  durMs: number;
  bytes: Uint8Array; // 完整 segment（moof+mdat）。
}

/** UMP segment 重组中间态：MEDIA_HEADER(20) 建立，MEDIA(21) 追加，MEDIA_END(22) 完成。 */
interface SabrUmpSeg {
  headerId: number;
  itag: number;
  isInit: boolean;
  seq: number;
  startMs: number;
  durMs: number;
  chunks: Uint8Array[];
  total: number;
}

interface SabrUmpFormat {
  itag: number;
  init: Uint8Array;
  frags: SabrUmpFrag[];
  lastEndMs: number;
}

interface SabrUmpStore {
  audio: SabrUmpFormat;
  video: SabrUmpFormat;
  pending: Map<number, SabrUmpSeg>;
  endOfTrack: boolean;
  errorType: string;
  errorCode: number;
  redirect: string;
  // NextRequestPolicy（UMP part 35）：本次响应的退避与目标预读（每响应重置）。
  backoffMs: number;
  targetVideoAheadMs: number;
  targetAudioAheadMs: number;
}

function newSabrFormat(itag: number): SabrUmpFormat {
  const fmt: SabrUmpFormat = { itag: itag, init: new Uint8Array(0), frags: [], lastEndMs: 0 };
  return fmt;
}

function newSabrStore(audioItag: number, videoItag: number): SabrUmpStore {
  const store: SabrUmpStore = {
    audio: newSabrFormat(audioItag),
    video: newSabrFormat(videoItag),
    pending: new Map<number, SabrUmpSeg>(),
    endOfTrack: false,
    errorType: '',
    errorCode: -1,
    redirect: '',
    backoffMs: 0,
    targetVideoAheadMs: 0,
    targetAudioAheadMs: 0
  };
  return store;
}

/** MEDIA_END 到达：拼 chunk → 按 itag 归入 init/fragment（seq 去重防轮次重叠）。 */
function sabrStoreSegment(store: SabrUmpStore, seg: SabrUmpSeg): void {
  let target: SabrUmpFormat | undefined = undefined;
  if (seg.itag === store.video.itag) {
    target = store.video;
  } else if (seg.itag === store.audio.itag) {
    target = store.audio;
  }
  if (target === undefined) {
    return;
  }
  const bytes = new Uint8Array(seg.total);
  let off = 0;
  for (let i = 0; i < seg.chunks.length; i++) {
    bytes.set(seg.chunks[i], off);
    off += seg.chunks[i].length;
  }
  if (seg.isInit) {
    target.init = bytes;
    return;
  }
  for (let i = 0; i < target.frags.length; i++) {
    if (target.frags[i].seq === seg.seq) {
      return;
    }
  }
  const frag: SabrUmpFrag = { seq: seg.seq, startMs: seg.startMs, durMs: seg.durMs, bytes: bytes };
  target.frags.push(frag);
  if (seg.startMs + seg.durMs > target.lastEndMs) {
    target.lastEndMs = seg.startMs + seg.durMs;
  }
}

function sabrCoverage(f: SabrUmpFormat): string {
  let s = '';
  for (let i = 0; i < f.frags.length && i < 10; i++) {
    s += `seq${f.frags[i].seq}@${f.frags[i].startMs}+${f.frags[i].durMs} `;
  }
  return s;
}

function sabrTrackBytes(f: SabrUmpFormat): Uint8Array {
  const chunks: Uint8Array[] = [f.init];
  for (let i = 0; i < f.frags.length; i++) {
    chunks.push(f.frags[i].bytes);
  }
  return mp4Concat(chunks);
}

/**
 * 完整遍历一次 UMP 响应并累积 segment（SmartTube SabrStream 语义：21 payload =
 * [headerId std varint][媒体字节]，22 payload = [headerId std varint]，一个
 * segment 可由多个 32KB MEDIA part 组成）。
 */
function umpAccumulate(tag: string, data: Uint8Array, store: SabrUmpStore): void {
  const pos: number[] = [0];
  let nHdr = 0;
  let nMed = 0;
  let nEnd = 0;
  let mediaBytes = 0;
  let guard = 0;
  // NextRequestPolicy 为"本响应"的指示，逐响应重置。
  store.backoffMs = 0;
  store.targetVideoAheadMs = 0;
  store.targetAudioAheadMs = 0;
  while (pos[0] < data.length) {
    guard++;
    if (guard > 500000) {
      hilog.warn(0x0, TAG, '[%{public}s] acc guard break at %{public}d', tag, pos[0]);
      break;
    }
    const pt = umpReadPrefixVarint(data, pos);
    const sz = umpReadPrefixVarint(data, pos);
    if (pos[0] + sz > data.length) {
      break;
    }
    const payload = data.subarray(pos[0], pos[0] + sz);
    pos[0] += sz;
    if (pt === 20) {
      nHdr++;
      const seg: SabrUmpSeg = {
        headerId: pbFindVarintField(payload, 1),
        itag: pbFindVarintField(payload, 3),
        isInit: pbFindVarintField(payload, 8) === 1,
        seq: pbFindVarintField(payload, 9),
        startMs: pbFindVarintField(payload, 11),
        durMs: pbFindVarintField(payload, 12),
        chunks: [],
        total: 0
      };
      if (seg.headerId >= 0) {
        store.pending.set(seg.headerId, seg);
      }
    } else if (pt === 21) {
      nMed++;
      mediaBytes += sz;
      const p2: number[] = [0];
      const hid = pbReadStdVarint(payload, p2);
      const seg = store.pending.get(hid);
      if (seg !== undefined) {
        const chunk = payload.subarray(p2[0]);
        seg.chunks.push(chunk);
        seg.total += chunk.length;
      }
    } else if (pt === 22) {
      nEnd++;
      const p2: number[] = [0];
      const hid = pbReadStdVarint(payload, p2);
      const seg = store.pending.get(hid);
      if (seg !== undefined) {
        store.pending.delete(hid);
        sabrStoreSegment(store, seg);
      }
    } else if (pt === 35) {
      // NEXT_REQUEST_POLICY：backoff_time_ms(4) 等——空媒体响应携带的节流指示。
      store.targetAudioAheadMs = pbFindVarintField(payload, 1);
      store.targetVideoAheadMs = pbFindVarintField(payload, 2);
      store.backoffMs = pbFindVarintField(payload, 4);
      hilog.info(0x0, TAG,
        '[%{public}s] NEXT_REQUEST_POLICY backoff=%{public}dms targetAhead a=%{public}dms v=%{public}dms',
        tag, store.backoffMs, store.targetAudioAheadMs, store.targetVideoAheadMs);
    } else if (pt === 43) {
      const urlBytes = pbFindBytesField(payload, 1);
      if (urlBytes) {
        store.redirect = umpBytesToAscii(urlBytes);
      }
    } else if (pt === 44) {
      const typeBytes = pbFindBytesField(payload, 1);
      if (typeBytes) {
        store.errorType = umpBytesToAscii(typeBytes);
      }
      const errBytes = pbFindBytesField(payload, 3);
      if (errBytes) {
        store.errorCode = pbFindVarintField(errBytes, 1);
      }
    } else if (pt === 62) {
      store.endOfTrack = true;
    }
  }
  hilog.info(0x0, TAG,
    '[%{public}s] acc hdr=%{public}d med=%{public}d end=%{public}d mediaBytes=%{public}d pending=%{public}d vFrags=%{public}d aFrags=%{public}d eot=%{public}s err=%{public}s',
    tag, nHdr, nMed, nEnd, mediaBytes, store.pending.size, store.video.frags.length, store.audio.frags.length,
    `${store.endOfTrack}`, store.errorType);
  if (store.redirect.length > 0) {
    logChunked(`[${tag}] acc redirect`, store.redirect);
  }
}

// ---- mp4 工具：fragment-probe.js muxer 的 ArkTS 移植（box = {type, data=完整 box 字节}）。

interface Mp4Box {
  type: string;
  data: Uint8Array; // 完整 box 字节（含 size+type 头）。
}

interface Mp4Part {
  at: number; // 秒（tfdt/scale）。
  end: number; // 秒（(tfdt+fragmentDuration)/scale）。
  moof: Uint8Array;
  mdat: Uint8Array;
}

interface Mp4Track {
  stream: Mp4Box[];
  init: Mp4Box[]; // moov children。
  trak: Uint8Array; // 已重写 track id 的 trak 副本。
  trex: Uint8Array; // 已重写 track id 的 trex 副本。
  parts: Mp4Part[];
  clock: Uint8Array; // mdhd。
  header: Uint8Array; // tkhd。
  scale: number;
}

function mp4Ascii(bytes: Uint8Array, start: number): string {
  let s = '';
  for (let i = 0; i < 4; i++) {
    s += String.fromCharCode(bytes[start + i]);
  }
  return s;
}

function mp4View(bytes: Uint8Array): DataView {
  return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
}

function mp4Copy(bytes: Uint8Array): Uint8Array {
  const copy = new Uint8Array(bytes.length);
  copy.set(bytes, 0);
  return copy;
}

function mp4Concat(parts: Uint8Array[]): Uint8Array {
  let total = 0;
  for (let i = 0; i < parts.length; i++) {
    total += parts[i].length;
  }
  const result = new Uint8Array(total);
  let offset = 0;
  for (let i = 0; i < parts.length; i++) {
    result.set(parts[i], offset);
    offset += parts[i].length;
  }
  return result;
}

function mp4BuildBox(type: string, payload: Uint8Array): Uint8Array {
  const data = new Uint8Array(8 + payload.length);
  const view = new DataView(data.buffer);
  view.setUint32(0, data.length);
  for (let n = 0; n < 4; n++) {
    data[4 + n] = type.charCodeAt(n);
  }
  data.set(payload, 8);
  return data;
}

function mp4Parse(bytes: Uint8Array, start: number, allowPartial: boolean): Mp4Box[] {
  const result: Mp4Box[] = [];
  const view = mp4View(bytes);
  let offset = start;
  while (offset < bytes.length) {
    if (bytes.length - offset < 8 && allowPartial) {
      break;
    }
    const size = view.getUint32(offset);
    if (size < 8) {
      throw new Error(`Unsupported box size ${size} at ${offset}`);
    }
    if (offset + size > bytes.length) {
      if (allowPartial) {
        break;
      }
      throw new Error(`Incomplete box ${mp4Ascii(bytes, offset + 4)} at ${offset}`);
    }
    const box: Mp4Box = { type: mp4Ascii(bytes, offset + 4), data: bytes.subarray(offset, offset + size) };
    result.push(box);
    offset += size;
  }
  return result;
}

function mp4One(boxes: Mp4Box[], type: string): Uint8Array {
  let found: Uint8Array = new Uint8Array(0);
  let count = 0;
  for (let i = 0; i < boxes.length; i++) {
    if (boxes[i].type === type) {
      count++;
      found = boxes[i].data;
    }
  }
  if (count !== 1) {
    throw new Error(`Expected one ${type} got ${count}`);
  }
  return found;
}

function mp4Children(data: Uint8Array): Mp4Box[] {
  return mp4Parse(data, 8, false);
}

/** u64 读（tfdt v1 的 baseMediaDecodeTime 等），避免 BigInt 依赖。 */
function mp4GetU64(data: Uint8Array, offset: number): number {
  const view = mp4View(data);
  return view.getUint32(offset) * 4294967296 + view.getUint32(offset + 4);
}

function mp4SetDuration(data: Uint8Array, shortOffset: number, longOffset: number, ticks: number): void {
  if (ticks < 0) {
    throw new Error('Invalid media duration');
  }
  const view = mp4View(data);
  if (data[8] === 1) {
    const hi = Math.floor(ticks / 4294967296);
    const lo = ticks - hi * 4294967296;
    view.setUint32(longOffset, hi);
    view.setUint32(longOffset + 4, lo);
  } else {
    if (ticks > 4294967295) {
      throw new Error('Duration needs a 64-bit box');
    }
    view.setUint32(shortOffset, ticks);
  }
}

function mp4FragmentDuration(frag: Mp4Box[], tfhd: Uint8Array, trex: Uint8Array): number {
  const tfhdView = mp4View(tfhd);
  const fields = tfhdView.getUint32(8);
  const defaultDuration = (fields & 8) !== 0
    ? tfhdView.getUint32(16 + ((fields & 2) !== 0 ? 4 : 0))
    : mp4View(trex).getUint32(20);
  let duration = 0;
  for (let i = 0; i < frag.length; i++) {
    if (frag[i].type !== 'trun') {
      continue;
    }
    const data = frag[i].data;
    const entries = mp4View(data);
    const flags = entries.getUint32(8);
    const count = entries.getUint32(12);
    if (count > 65536) {
      throw new Error('Too many samples in a fragment');
    }
    if ((flags & 0x100) === 0) {
      duration += count * defaultDuration;
      continue;
    }
    const start = 16 + ((flags & 1) !== 0 ? 4 : 0) + ((flags & 4) !== 0 ? 4 : 0);
    const size = 4 + ((flags & 0x200) !== 0 ? 4 : 0) + ((flags & 0x400) !== 0 ? 4 : 0) + ((flags & 0x800) !== 0 ? 4 : 0);
    if (start + count * size > data.length) {
      throw new Error('Invalid sample duration table');
    }
    for (let n = 0; n < count; n++) {
      duration += entries.getUint32(start + n * size);
    }
  }
  if (!duration) {
    throw new Error('Missing sample duration');
  }
  return duration;
}

/**
 * 解析一条 init+fragments 字节流（ftyp+moov+moof/mdat...）为单轨 track：
 * 重写 tkhd/trex/tfhd 的 track id，校验 hdlr/stsd/加密标记，计算每 fragment
 * 的 at/end 秒。rolling=true 时排序并按 at 去重（跨请求轮次重叠容忍）。
 */
function mp4ReadTrack(bytes: Uint8Array, id: number, isVideo: boolean, rolling: boolean): Mp4Track {
  const stream = mp4Parse(bytes, 0, true);
  const init = mp4Children(mp4One(stream, 'moov'));
  let hasPssh = false;
  for (let i = 0; i < init.length; i++) {
    if (init[i].type === 'pssh') {
      hasPssh = true;
    }
  }
  if (hasPssh) {
    throw new Error('Encrypted initialization');
  }
  const trak = mp4Copy(mp4One(init, 'trak'));
  const trakBoxes = mp4Children(trak);
  const header = mp4One(trakBoxes, 'tkhd');
  const idOffset = header[8] === 1 ? 28 : 20;
  const oldId = mp4View(header).getUint32(idOffset);
  mp4View(header).setUint32(idOffset, id);
  const media = mp4Children(mp4One(trakBoxes, 'mdia'));
  const handler = mp4One(media, 'hdlr');
  if (mp4Ascii(handler, 16) !== (isVideo ? 'vide' : 'soun')) {
    throw new Error('Wrong track type');
  }
  const table = mp4Children(mp4One(mp4Children(mp4One(media, 'minf')), 'stbl'));
  const description = mp4Parse(mp4One(table, 'stsd'), 16, false);
  if (description.length === 0) {
    throw new Error('Unsupported sample format');
  }
  for (let i = 0; i < description.length; i++) {
    const t = description[i].type;
    // 视频：AVC(avc1/avc3)、VP9(vpc1/vp09)、AV1(av01)；音频：AAC(mp4a)。stsd 原样透传。
    if (isVideo ? (t !== 'avc1' && t !== 'avc3' && t !== 'vpc1' && t !== 'vp09' && t !== 'av01')
      : t !== 'mp4a') {
      throw new Error(`Unsupported sample format ${t}`);
    }
  }
  const clock = mp4One(media, 'mdhd');
  const scale = mp4View(clock).getUint32(clock[8] === 1 ? 28 : 20);
  if (!scale) {
    throw new Error('Missing track time scale');
  }
  const trex = mp4Copy(mp4One(mp4Children(mp4One(init, 'mvex')), 'trex'));
  if (mp4View(trex).getUint32(12) !== oldId) {
    throw new Error('Invalid fragment defaults');
  }
  mp4View(trex).setUint32(12, id);
  const parts: Mp4Part[] = [];
  for (let n = 0; n + 1 < stream.length; n++) {
    if (stream[n].type !== 'moof') {
      continue;
    }
    if (stream[n + 1].type !== 'mdat') {
      throw new Error('Missing fragment payload');
    }
    const moof = mp4Copy(stream[n].data);
    const frag = mp4Children(mp4One(mp4Children(moof), 'traf'));
    let encrypted = false;
    for (let i = 0; i < frag.length; i++) {
      const t = frag[i].type;
      if (t === 'senc' || t === 'saiz' || t === 'saio') {
        encrypted = true;
      }
    }
    if (encrypted) {
      throw new Error('Encrypted media fragment');
    }
    const head = mp4One(frag, 'tfhd');
    let hasOffsetTrun = false;
    for (let i = 0; i < frag.length; i++) {
      if (frag[i].type === 'trun' && (mp4View(frag[i].data).getUint32(8) & 1) !== 0) {
        hasOffsetTrun = true;
      }
    }
    if ((mp4View(head).getUint32(8) & 1) !== 0 || mp4View(head).getUint32(12) !== oldId || !hasOffsetTrun) {
      throw new Error('Unsupported sample offsets');
    }
    mp4View(head).setUint32(12, id);
    const tfdt = mp4One(frag, 'tfdt');
    const time = tfdt[8] === 1 ? mp4GetU64(tfdt, 12) : mp4View(tfdt).getUint32(12);
    if (time < 0 || time > 9007199254740991) {
      throw new Error('Invalid fragment timestamp');
    }
    const at = time / scale;
    if (!rolling && parts.length > 0 && parts[parts.length - 1].at >= at) {
      throw new Error('Discontinuous fragment timestamps');
    }
    const end = (time + mp4FragmentDuration(frag, head, trex)) / scale;
    const part: Mp4Part = { at: at, end: end, moof: moof, mdat: stream[n + 1].data };
    parts.push(part);
    n++;
  }
  if (rolling) {
    parts.sort((left: Mp4Part, right: Mp4Part) => left.at - right.at);
  }
  const ordered: Mp4Part[] = [];
  for (let i = 0; i < parts.length; i++) {
    if (ordered.length === 0 || parts[i].at !== ordered[ordered.length - 1].at) {
      ordered.push(parts[i]);
    }
  }
  const track: Mp4Track = {
    stream: stream,
    init: init,
    trak: trak,
    trex: trex,
    parts: ordered,
    clock: clock,
    header: header,
    scale: scale
  };
  return track;
}

function logMp4Track(tag: string, track: Mp4Track): void {
  const headerView = mp4View(track.header);
  const width = headerView.getUint32(track.header.length - 8) / 65536;
  const height = headerView.getUint32(track.header.length - 4) / 65536;
  let gaps = 0;
  let gapDetail = '';
  for (let i = 1; i < track.parts.length; i++) {
    const gap = track.parts[i].at - track.parts[i - 1].end;
    if (gap > 0.05) {
      gaps++;
      if (gapDetail.length < 180) {
        gapDetail += `${track.parts[i - 1].end.toFixed(2)}-${track.parts[i].at.toFixed(2)} `;
      }
    }
  }
  const first = track.parts.length > 0 ? track.parts[0].at.toFixed(2) : '-';
  const lastEnd = track.parts.length > 0 ? track.parts[track.parts.length - 1].end.toFixed(2) : '-';
  hilog.info(0x0, TAG,
    '[%{public}s] track parts=%{public}d scale=%{public}d size=%{public}dx%{public}d first=%{public}s lastEnd=%{public}s gaps=%{public}d %{public}s',
    tag, track.parts.length, track.scale, Math.round(width), Math.round(height), first, lastEnd, gaps, gapDetail);
}

function mp4ChildrenExcept(boxes: Mp4Box[], skip: string): Uint8Array {
  const chunks: Uint8Array[] = [];
  for (let i = 0; i < boxes.length; i++) {
    if (boxes[i].type !== skip) {
      chunks.push(boxes[i].data);
    }
  }
  return mp4Concat(chunks);
}

interface SabrOrderedPart {
  part: Mp4Part;
  isVideo: boolean;
}

interface SabrRelayPacket {
  bytes: Uint8Array;
  seconds: number;
  end: boolean;
}

/** 一组 part → 交错字节（moof+mdat，mfhd 从 startSeq 连续重编号）。 */
function sabrBuildRelayPacket(parts: Mp4Part[], startSeq: number, seconds: number): SabrRelayPacket {
  const chunks: Uint8Array[] = [];
  let seq = startSeq;
  for (let i = 0; i < parts.length; i++) {
    const mfhd = mp4One(mp4Children(parts[i].moof), 'mfhd');
    mp4View(mfhd).setUint32(12, seq);
    seq++;
    chunks.push(parts[i].moof);
    chunks.push(parts[i].mdat);
  }
  const packet: SabrRelayPacket = { bytes: mp4Concat(chunks), seconds: seconds, end: false };
  return packet;
}

/** live 形态 init（对齐 appRollingProbe 首包）：时长清零、去 edts、mvhd nextId=3、mvex 双 trex。 */
function sabrBuildLiveInit(video: Mp4Track, audio: Mp4Track): Uint8Array {
  const mvhd = mp4Copy(mp4One(video.init, 'mvhd'));
  mp4SetDuration(mvhd, 24, 32, 0);
  mp4View(mvhd).setUint32(mvhd.length - 4, 3);
  mp4SetDuration(video.header, 28, 36, 0);
  mp4SetDuration(video.clock, 24, 32, 0);
  mp4SetDuration(audio.header, 28, 36, 0);
  mp4SetDuration(audio.clock, 24, 32, 0);
  const vTrak = mp4BuildBox('trak', mp4ChildrenExcept(mp4Children(video.trak), 'edts'));
  const aTrak = mp4BuildBox('trak', mp4ChildrenExcept(mp4Children(audio.trak), 'edts'));
  const mvex = mp4BuildBox('mvex', mp4Concat([video.trex, audio.trex]));
  return mp4Concat([mp4One(video.stream, 'ftyp'),
    mp4BuildBox('moov', mp4Concat([mvhd, vTrak, aTrak, mvex]))]);
}

/** 仅音频 fMP4 live init（供 WebM 视频双轨播放时作为独立音频 HLS 轨）。 */
function sabrBuildAudioOnlyInit(audio: Mp4Track): Uint8Array {
  const mvhd = mp4Copy(mp4One(audio.init, 'mvhd'));
  mp4SetDuration(mvhd, 24, 32, 0);
  mp4View(mvhd).setUint32(mvhd.length - 4, 3);
  mp4SetDuration(audio.header, 28, 36, 0);
  mp4SetDuration(audio.clock, 24, 32, 0);
  const aTrak = mp4BuildBox('trak', mp4ChildrenExcept(mp4Children(audio.trak), 'edts'));
  const mvex = mp4BuildBox('mvex', audio.trex);
  return mp4Concat([mp4One(audio.stream, 'ftyp'),
    mp4BuildBox('moov', mp4Concat([mvhd, aTrak, mvex]))]);
}

/**
 * D5 会话探针：ZERO 配方参数化 ptm 多轮请求 → 累积 → mux（live 形态 init +
 * 交错 packet，对齐 appRollingProbe 首包/续包语义）→ FragmentPlaylist 喂流。
 */
async function runSabrRelayProbe(seed: Uint8Array, cas: Uint8Array, audioEntry: Uint8Array,
  pageUmpUrl: string, wvUa: string, startRn: number): Promise<void> {
  hilog.info(0x0, TAG, '[D5] start rn=%{public}d audioEntryLen=%{public}d', startRn, audioEntry.length);
  const store = newSabrStore(140, 137);
  let rn = startRn;
  let rounds = 0;
  for (let i = 0; i < 3; i++) {
    const ptmMs = i === 0 ? 0 : store.video.lastEndMs;
    const casN = pbSetVarintField(cas, 28, ptmMs);
    const out: number[] = pbStripTopFields(seed, [1, 2, 3, 4, 16, 17, 18]);
    pbAppendBytesField(out, 1, casN);
    pbAppendBytesField(out, 16, audioEntry);
    pbAppendBytesField(out, 17, pbBuildFormatId(137));
    const tag = `D5-R${i}`;
    const result = await umpHttpPostRaw(tag, nextUmpUrl(pageUmpUrl, rn), u8ToB64(new Uint8Array(out)), wvUa);
    rn++;
    if (result.data.length === 0) {
      hilog.warn(0x0, TAG, '[%{public}s] no response body, stop', tag);
      break;
    }
    rounds++;
    umpAccumulate(tag, result.data, store);
    hilog.info(0x0, TAG, '[%{public}s] ptm=%{public}d vCover=%{public}s', tag, ptmMs, sabrCoverage(store.video));
    hilog.info(0x0, TAG, '[%{public}s] ptm=%{public}d aCover=%{public}s', tag, ptmMs, sabrCoverage(store.audio));
    if (store.errorType.length > 0) {
      hilog.warn(0x0, TAG, '[%{public}s] SABR_ERROR type=%{public}s code=%{public}d, stop',
        tag, store.errorType, store.errorCode);
      break;
    }
    if (store.endOfTrack) {
      hilog.info(0x0, TAG, '[%{public}s] END_OF_TRACK, stop', tag);
      break;
    }
    if (store.video.lastEndMs >= 60000) {
      hilog.info(0x0, TAG, '[%{public}s] video lastEnd=%{public}d >= 60s, stop', tag, store.video.lastEndMs);
      break;
    }
  }
  hilog.info(0x0, TAG, '[D5] rounds=%{public}d vInit=%{public}d aInit=%{public}d vFrags=%{public}d aFrags=%{public}d',
    rounds, store.video.init.length, store.audio.init.length, store.video.frags.length, store.audio.frags.length);
  if (store.video.init.length === 0 || store.audio.init.length === 0 ||
    store.video.frags.length === 0 || store.audio.frags.length === 0) {
    hilog.warn(0x0, TAG, '[D5] incomplete segments (init/frag missing), skip mux');
    return;
  }
  const video = mp4ReadTrack(sabrTrackBytes(store.video), 1, true, true);
  const audio = mp4ReadTrack(sabrTrackBytes(store.audio), 2, false, true);
  logMp4Track('D5-V', video);
  logMp4Track('D5-A', audio);
  // live 形态 init（对齐 appRollingProbe 首包）：时长清零、去 edts、mvhd nextId=3、mvex 双 trex。
  const initBytes = sabrBuildLiveInit(video, audio);
  const initBoxes = mp4Parse(initBytes, 0, false);
  let tree = '';
  for (let i = 0; i < initBoxes.length; i++) {
    tree += initBoxes[i].type + ' ';
  }
  const moovChildren = mp4Children(mp4One(initBoxes, 'moov'));
  let inner = '';
  for (let i = 0; i < moovChildren.length; i++) {
    inner += moovChildren[i].type + ' ';
  }
  hilog.info(0x0, TAG, '[D5] mux init=%{public}d boxes=[%{public}s] moov=[%{public}s]',
    initBytes.length, tree, inner);
  // 分组：视频累计 ≥4s 切包（对齐 makePacket videoGroup 语义），音视频按 at 交错。
  const ordered: SabrOrderedPart[] = [];
  for (let i = 0; i < video.parts.length; i++) {
    ordered.push({ part: video.parts[i], isVideo: true });
  }
  for (let i = 0; i < audio.parts.length; i++) {
    ordered.push({ part: audio.parts[i], isVideo: false });
  }
  ordered.sort((a: SabrOrderedPart, b: SabrOrderedPart) => a.part.at - b.part.at);
  const packets: SabrRelayPacket[] = [];
  let group: Mp4Part[] = [];
  let groupVideoSec = 0;
  let groupAudioSec = 0;
  let seq = 1;
  for (let i = 0; i < ordered.length; i++) {
    group.push(ordered[i].part);
    if (ordered[i].isVideo) {
      groupVideoSec += ordered[i].part.end - ordered[i].part.at;
    } else {
      groupAudioSec += ordered[i].part.end - ordered[i].part.at;
    }
    if (ordered[i].isVideo && groupVideoSec >= 4) {
      packets.push(sabrBuildRelayPacket(group, seq, groupVideoSec));
      seq += group.length;
      group = [];
      groupVideoSec = 0;
      groupAudioSec = 0;
    }
  }
  if (group.length > 0) {
    packets.push(sabrBuildRelayPacket(group, seq, groupVideoSec > 0 ? groupVideoSec : groupAudioSec));
  }
  if (packets.length === 0) {
    hilog.warn(0x0, TAG, '[D5] no relay packets');
    return;
  }
  const lastP = packets[packets.length - 1];
  const closedLast: SabrRelayPacket = { bytes: lastP.bytes, seconds: lastP.seconds, end: true };
  packets[packets.length - 1] = closedLast;
  let totalBytes = initBytes.length;
  let secondsTotal = 0;
  for (let i = 0; i < packets.length; i++) {
    totalBytes += packets[i].bytes.length;
    secondsTotal += packets[i].seconds;
  }
  const p0 = mp4Parse(packets[0].bytes, 0, false);
  let p0tree = '';
  for (let i = 0; i < p0.length; i++) {
    p0tree += p0[i].type + ' ';
  }
  hilog.info(0x0, TAG, '[D5] mux packets=%{public}d totalBytes=%{public}d seconds=%{public}s packet0=%{public}d boxes=[%{public}s]',
    packets.length, totalBytes, secondsTotal.toFixed(1), packets[0].bytes.length, p0tree);
  const relay = new FragmentPlaylist();
  const relayUrl = await relay.open();
  relay.setInit(initBytes, video.parts[0].at);
  for (let i = 0; i < packets.length; i++) {
    await relay.append(packets[i].bytes, packets[i].seconds, packets[i].end);
  }
  hilog.info(0x0, TAG, '[D5] relay url=%{public}s published=%{public}d timelineEnd=%{public}s startup12=%{public}s',
    relayUrl, relay.publishedCount(), relay.timelineEnd().toFixed(1), `${relay.hasStartupWindow(12)}`);
}

/** 从页内 SABR POST 种子提取音频 itag=140 的 xtagged FormatId（无则裸 140）。 */
function sabrAudioEntryFromSeed(seed: Uint8Array): Uint8Array {
  const pos: number[] = [0];
  let guard = 0;
  while (pos[0] < seed.length && guard < 128) {
    guard++;
    const tagv = pbReadStdVarint(seed, pos);
    const field = Math.floor(tagv / 8);
    const wire = tagv % 8;
    if (wire === 0) {
      pbReadStdVarint(seed, pos);
    } else if (wire === 2) {
      const ln = pbReadStdVarint(seed, pos);
      const start = pos[0];
      if (start + ln > seed.length) {
        break;
      }
      pos[0] += ln;
      if (field === 16 && ln > 0) {
        const entry = seed.subarray(start, start + ln);
        if (pbFormatIdItag(entry) === 140) {
          return mp4Copy(entry);
        }
      }
    } else if (wire === 5) {
      pos[0] += 4;
    } else if (wire === 1) {
      pos[0] += 8;
    } else {
      break;
    }
  }
  return pbBuildFormatId(140);
}

/** Pattern-B 合成种子：页面 12s 内只发 continuation、init(cas) 始终缺席时（r10
 *  JPTY2KiZYzM：4 请求全 cont，field 6 证据命中而 cas 永不到来，只能 12s 兜底走
 *  MSE，总启动 17~21s），以归属命中的 continuation 体为底合成 init 种子：
 *  - 保留 cont 的 field 5 ustreamerConfig 与 field 19 streamerContext——两者页内
 *    player response 均无（D4.2 实证缺 uconf 必报 sabr.malformed_config），只能取
 *    自页面自己的 POST；若 continuation 不携带则返回 undefined，行为退回原兜底；
 *  - 剥会话状态字段（1 cas/2 selected/3 buffered/4 ptm/6 last-segment/16-18
 *    preferred/21-23/1000 clip 状态），重填合成 ClientAbrState（D4/SmartTube 最小
 *    配方：ptm 0、field 35 fixed32=1、40=2、46=0、68=0、22 停顿 0、23 带宽 2Mbps）
 *    与 itag=140 音频 FormatId（优先复用 cont 自带 field 16 xtag 条目）；
 *  - field 17 视频 FormatId 无需预置：SabrStreamSession 每轮按调用方 spec 重写。
 *  合成体与真实 init 同构，SabrStreamSession 构造（要求 field 1）与逐轮请求全兼容。 */
export function sabrSynthSeedFromCont(cont: Uint8Array): Uint8Array | undefined {
  const uconf = pbFindBytesField(cont, 5);
  const ctx = pbFindBytesField(cont, 19);
  if (!uconf || uconf.length === 0 || !ctx || ctx.length === 0) {
    hilog.info(0x0, TAG, 'SABR synth diag: cont uconfLen=%{public}d ctxLen=%{public}d len=%{public}d',
      uconf ? uconf.length : -1, ctx ? ctx.length : -1, cont.length);
    return undefined;
  }
  const audioEntry = sabrAudioEntryFromSeed(cont);
  const out: number[] = pbStripTopFields(cont, [1, 2, 3, 4, 6, 16, 17, 18, 21, 22, 23, 1000]);
  const cas: number[] = [];
  pbAppendVarintField(cas, 28, 0);
  pbAppendFixed32Field(cas, 35, 1);
  pbAppendVarintField(cas, 40, 2);
  pbAppendVarintField(cas, 46, 0);
  pbAppendVarintField(cas, 68, 0);
  pbAppendVarintField(cas, 22, 0);
  pbAppendVarintField(cas, 23, 2000000);
  pbAppendBytesField(out, 1, new Uint8Array(cas));
  pbAppendBytesField(out, 16, audioEntry);
  return new Uint8Array(out);
}

// ===================== M2：SABR 流式会话（Watch 原生播放数据源） =====================

/**
 * SABR 流式会话：以页内播放器的 SABR POST 为种子，原生续打 UMP 请求（ptm =
 * 已收视频末尾 ms，run 24 验证零 gap 续传），逐轮解析新增分片并按视频 ≥4s 切包
 * 喂入 FragmentPlaylist 本地中继。每轮解析后已解析分片即时出库（store.frags 清
 * 空 + tfdt 去重集），内存只保留 init 与待发布残余；moof 跨包连续重编号。
 */
/**
 * 解码 hook 捕获的 UMP POST base64 体（init/continuation 皆可），失败返回
 * undefined。continuation 请求不带 cas 不能作种子，但其 field 6 format_id 仍是
 * 会话归属证据（v5），解码不能以 cas 为前提。
 */
export function umpBodyBytes(b64: string): Uint8Array | undefined {
  try {
    const buf = buffer.from(b64, 'base64');
    return new Uint8Array(buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.length));
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'umpBodyBytes failed len=%{public}d head=%{public}s tail=%{public}s err=%{public}s',
      b64.length, b64.slice(0, 24), b64.slice(Math.max(0, b64.length - 24)),
      err.message ?? String(error));
    return undefined;
  }
}

/**
 * 解码 hook 捕获的 SABR POST base64 体；仅当含 clientAbrState（field 1，会话 init
 * 请求特征——continuation 请求不带）时返回字节，否则 undefined。
 */
export function sabrDecodeSeed(b64: string): Uint8Array | undefined {
  const raw = umpBodyBytes(b64);
  if (raw === undefined) {
    return undefined;
  }
  const cas = pbFindBytesField(raw, 1);
  if (!cas || cas.length === 0) {
    return undefined;
  }
  return raw;
}

/** UMP 会话键：URL 的 id= 参数（服务端会话号 o-xxx）。rn 每请求递增，完整 URL
 *  不能做聚合键；同一会话的 init 与 continuation 共享 id=。取不到返回空串。 */
export function umpSessionKey(url: string): string {
  const m = url.match(/[?&]id=([^&]+)/);
  return m && m[1] ? m[1] : '';
}

/** UMP init 种子里的 FormatId 条目（VideoPlaybackAbrRequest 的 field 2 selected /
 *  16 preferred audio / 17 preferred video / 18 preferred subtitle，
 *  FormatId {itag=1, last_modified=2, xtags=3}）。 */
export interface SabrSeedFormat {
  itag: number;
  lastModified: string;
  xtags: string;
}

/** FormatId 子消息 {itag=1, last_modified=2, xtags=3} 解析；itag 无效返回 undefined。 */
function parseSeedFormatId(entry: Uint8Array): SabrSeedFormat | undefined {
  const itag = pbFindVarintField(entry, 1);
  if (itag <= 0) {
    return undefined;
  }
  const lm = pbFindVarintField(entry, 2);
  const xt = pbFindBytesField(entry, 3);
  return {
    itag: itag,
    lastModified: lm > 0 ? `${lm}` : '',
    xtags: xt ? umpBytesToAscii(xt) : ''
  };
}

/** 解析 UMP 请求体里全部格式条目。视频身份不在 UMP 请求 proto 里（URL 的 id=o- 是
 *  服务端会话号，VideoPlaybackAbrRequest 也没有 videoId 字段），归属只能靠
 *  (itag,lastModified) 与当前视频页内格式集比对——lastModified 是媒体文件级唯一，
 *  广告/预加载 short 会话对不上，误喂会导致 sabr.no_video_selected。
 *  v5：field 6（UnknownMessage1{format_id=1, lmt=2(sint64 zigzag)}）continuation
 *  请求也携带，其嵌套 FormatId 同样入表——ladder 为空的 init 会话可凭 continuation
 *  的 field 6 证据归属，纯音频/广告/预加载会话则因证据不匹配被排除。 */
export function sabrSeedFormats(body: Uint8Array): SabrSeedFormat[] {
  const out: SabrSeedFormat[] = [];
  const pos: number[] = [0];
  let guard = 0;
  while (pos[0] < body.length && guard < 256) {
    guard++;
    const tagv = pbReadStdVarint(body, pos);
    const field = Math.floor(tagv / 8);
    const wire = tagv % 8;
    if (wire === 0) {
      pbReadStdVarint(body, pos);
    } else if (wire === 2) {
      const ln = pbReadStdVarint(body, pos);
      const start = pos[0];
      if (!(ln >= 0) || start + ln > body.length) {
        break;
      }
      pos[0] += ln;
      if (field === 6 && ln > 0) {
        const entry = body.subarray(start, start + ln);
        const fid = pbFindBytesField(entry, 1);
        if (fid && fid.length > 0) {
          const sf = parseSeedFormatId(fid);
          if (sf !== undefined) {
            if (sf.lastModified.length === 0) {
              const lmt = pbFindVarintField(entry, 2);
              if (lmt > 0) {
                sf.lastModified = `${lmt % 2 === 0 ? lmt / 2 : -(lmt + 1) / 2}`;
              }
            }
            out.push(sf);
          }
        }
      } else if ((field === 2 || field === 16 || field === 17 || field === 18) && ln > 0) {
        const sf = parseSeedFormatId(body.subarray(start, start + ln));
        if (sf !== undefined) {
          out.push(sf);
        }
      }
    } else if (wire === 5) {
      pos[0] += 4;
    } else if (wire === 1) {
      pos[0] += 8;
    } else {
      break;
    }
  }
  return out;
}

export interface SabrVideoSpec {
  itag: number;
  height: number;
  fps?: number;
  hdr?: boolean;
  container: string;
  codec: string;
  lastModified: string;
  xtags: string;
}

export class SabrStreamSession implements StreamSession {
  private readonly seed: Uint8Array;
  private readonly casTemplate: Uint8Array;
  private readonly audioEntry: Uint8Array;
  private readonly videoEntry: Uint8Array;
  private pageUmpUrl: string;
  private readonly wvUa: string;
  private readonly videoItag: number;
  private readonly videoHeight: number;
  private readonly videoFps: number;
  private readonly videoCodec: string;
  private readonly videoHdr: boolean;
  private readonly isWebm: boolean;
  private durationMs: number;
  private readonly cacheDir?: string;
  private readonly rnBase: number;
  private readonly store: SabrUmpStore;
  relay?: FragmentPlaylist;
  relayUrl: string = '';
  audioRelayUrl: string = '';
  cacheWriter?: SabrMediaSink;
  private rounds: number = 0;
  private rnBumps: number = 0;
  private redirectFollows: number = 0;
  private moofSeq: number = 1;
  private pendingVideo: Mp4Part[] = [];
  private pendingAudio: Mp4Part[] = [];
  private publishedVideoAts: Set<number> = new Set<number>();
  private publishedAudioAts: Set<number> = new Set<number>();
  private publishedWebmSeqs: Set<number> = new Set<number>();
  private bufferedWebmFrags: Map<number, SabrUmpFrag> = new Map<number, SabrUmpFrag>();
  private nextWebmSeq: number = -1;
  private webmVideoLeadSec: number = 0;
  private publishedVideoEnd: number = 0;
  private started: boolean = false;
  private closed: boolean = false;
  private relayReady: boolean = false;
  private roundInFlight: boolean = false;
  private pumping: boolean = false;
  private broken: boolean = false;
  private failedRounds: number = 0;
  // v2.1.2 提速：降级实例挂起后台下载（取消在飞轮次，保留中继/缓冲），回滑晋升恢复续传。
  private downloadSuspended: boolean = false;
  private lastRoundAborted: boolean = false;
  private activeClient?: http.HttpRequest;
  private activeNativeRoundHandle: number = 0;
  private nativeWebmPushUrl: string = '';
  private nativeWebmInitLen: number = 0;
  private nativeWebmFragCount: number = 0;
  private nativeWebmFirstStartMs: number = -1;
  private nativeWebmSeqs: Set<number> = new Set<number>();
  private nativeUmpDisabled: boolean = false;
  private publishChain: Promise<void> = Promise.resolve();
  private cacheWriterDone: boolean = false;
  // 服务器 NextRequestPolicy 退避：在此时刻前不发下一轮请求。
  private nextRequestAt: number = 0;

  constructor(seed: Uint8Array, pageUmpUrl: string, wvUa: string, videoItag: number, durationMs: number,
    cacheDir?: string, videoSpec?: SabrVideoSpec) {
    const cas = pbFindBytesField(seed, 1);
    if (!cas || cas.length === 0) {
      throw new Error('SABR seed missing clientAbrState');
    }
    this.casTemplate = mp4Copy(cas);
    this.seed = mp4Copy(seed);
    this.audioEntry = sabrAudioEntryFromSeed(seed);
    this.pageUmpUrl = pageUmpUrl;
    this.wvUa = wvUa.length > 0 ? wvUa : DESKTOP_UA;
    this.videoItag = videoSpec ? videoSpec.itag : videoItag;
    this.videoHeight = videoSpec && videoSpec.height > 0 ? videoSpec.height : 1080;
    this.videoFps = videoSpec?.fps && videoSpec.fps > 0 ? videoSpec.fps : 0;
    this.videoCodec = videoSpec?.codec || '';
    this.videoHdr = videoSpec?.hdr === true;
    this.isWebm = videoSpec?.container === 'webm';
    this.videoEntry = pbBuildFormatId(this.videoItag, videoSpec?.lastModified, videoSpec?.xtags);
    this.durationMs = Math.max(0, Math.round(durationMs));
    this.cacheDir = cacheDir;
    // rn 偏移避开页内自己的请求序列（页内逐次 +1）与探针的 +20 段。
    this.rnBase = 20 + Math.floor(Math.random() * 4000);
    this.store = newSabrStore(140, this.videoItag);
    if (this.isWebm) {
      try {
        const pushUrl = registerPushStream('video.webm');
        if (pushUrl.startsWith('ypstream://')) {
          this.nativeWebmPushUrl = pushUrl;
        }
      } catch (_) {
        this.nativeWebmPushUrl = '';
      }
    }
    hilog.info(0x0, TAG,
      '[SABR] session seed=%{public}d itags a=140 v=%{public}d(%{public}s/%{public}s/%{public}dp) rnBase=%{public}d dur=%{public}dms nativeWebm=%{public}s',
      this.seed.length, this.videoItag, this.isWebm ? 'webm' : 'mp4', this.videoCodec || 'auto',
      this.videoHeight, this.rnBase, this.durationMs, this.nativeWebmPushUrl ? 'ypstream' : 'http');
  }

  isBroken(): boolean {
    return this.broken;
  }

  getVideoHeight(): number {
    return this.videoHeight;
  }

  getVideoFps(): number {
    return this.videoFps;
  }

  getVideoCodec(): string {
    return this.videoCodec;
  }

  isVideoHdr(): boolean {
    return this.videoHdr;
  }

  getWebmVideoLeadSec(): number {
    return this.webmVideoLeadSec;
  }

  /** 已发布媒体前沿（秒）——原生下载循环以此驱动 pump 与进度。 */
  getPublishedVideoEnd(): number {
    return this.publishedVideoEnd;
  }

  /** 中继是否已收尾（ENDLIST/近尾判定）——下载 EOF 判定。 */
  isRelayFinished(): boolean {
    const relay = this.relay;
    return relay !== undefined && relay.isFinished();
  }

  updateDurationMs(ms: number): void {
    if (ms > this.durationMs) {
      this.durationMs = ms;
    }
  }

  /** 首轮流式请求：收到首批可读分片即刻开中继起播，余下分片在后台边下边喂。 */
  async start(startSeconds: number): Promise<boolean> {
    if (this.started) {
      return this.relay !== undefined;
    }
    this.started = true;
    const startMs = Math.max(0, Math.round(startSeconds * 1000));
    let notifyReady: (() => void) | undefined = undefined;
    let readyResolved = false;
    const firstReady = new Promise<void>((resolve: () => void) => {
      notifyReady = resolve;
    });
    const resolveReady = (): void => {
      if (!readyResolved) {
        readyResolved = true;
        notifyReady?.();
      }
    };
    const hasVideoInit = (): boolean => this.nativeWebmInitLen > 0 || this.store.video.init.length > 0;
    const videoFragCount = (): number => this.nativeWebmFragCount + this.store.video.frags.length;
    const hasInitialWindow = (): boolean => {
      if (!hasVideoInit() || this.store.audio.init.length === 0 ||
        this.store.audio.frags.length === 0) {
        return false;
      }
      // 首片视频分片到达即开中继（fMP4 ~5s；WebM 原要求 2 片防饿死，M3 批1
      // 下调到 1 片）：本门槛只影响暂停态 mpv 预热与 relay 开启时机，实际放行
      // 仍由 FragmentPlaylist 启动窗口把关（ahead = window - preroll ≥ target
      // 不变量防护），不会起播即饿死。回退值：webm 且未收尾时 2 片。
      return videoFragCount() >= 1;
    };

    // 后台流式跑首轮：收到首批可播分片立即唤醒 start()，其余分片持续在后台推流。
    this.runRoundStreaming(startMs, () => {
      if (hasInitialWindow()) {
        resolveReady();
      }
    }).then(() => {
      resolveReady();
    }).catch(() => {
      resolveReady();
    });

    await firstReady;
    if (this.closed || this.broken ||
      !hasVideoInit() || this.store.audio.init.length === 0 ||
      videoFragCount() === 0 || this.store.audio.frags.length === 0) {
      hilog.warn(0x0, TAG, '[SABR] start incomplete vFrag=%{public}d aFrag=%{public}d broken=%{public}s',
        videoFragCount(), this.store.audio.frags.length, `${this.broken}`);
      this.broken = true;
      return false;
    }
    if (this.isWebm) {
      const audio = mp4ReadTrack(sabrTrackBytes(this.store.audio), 2, false, true);
      this.store.audio.frags = [];
      logMp4Track('SABR-A', audio);
      const audioInit = sabrBuildAudioOnlyInit(audio);
      const firstAudioAt = audio.parts[0].at;
      const useNativeWebm = this.nativeWebmPushUrl.length > 0 && this.nativeWebmInitLen > 0;
      let firstVideoStartMs = useNativeWebm ? this.nativeWebmFirstStartMs : -1;
      if (!useNativeWebm) {
        for (let i = 0; i < this.store.video.frags.length; i++) {
          const sMs = this.store.video.frags[i].startMs;
          if (firstVideoStartMs < 0 || sMs < firstVideoStartMs) {
            firstVideoStartMs = sMs;
          }
        }
      }
      if (firstVideoStartMs >= 0) {
        this.webmVideoLeadSec = Math.max(0, firstVideoStartMs / 1000 - firstAudioAt);
      }
      const relay = new FragmentPlaylist(this.cacheDir);
      let audioUrl = '';
      try {
        audioUrl = await relay.open();
      } catch (error) {
        const err = error as BusinessError;
        hilog.warn(0x0, TAG, '[SABR] relay open failed: %{public}s', err.message ?? `${err.code}`);
        relay.close();
        this.broken = true;
        return false;
      }
      if (this.closed) {
        relay.close();
        return false;
      }
      relay.setInit(audioInit, firstAudioAt);
      let webmUrl = '';
      if (useNativeWebm) {
        webmUrl = this.nativeWebmPushUrl;
        flushPushStreamWebm(this.nativeWebmPushUrl, !this.roundInFlight);
      } else {
        if (this.nativeWebmPushUrl.length > 0) {
          unregisterStream(this.nativeWebmPushUrl);
          this.nativeWebmPushUrl = '';
        }
        webmUrl = relay.setWebmInit(this.store.video.init);
      }
      this.relay = relay;
      this.relayUrl = webmUrl;
      this.audioRelayUrl = audioUrl;
      this.relayReady = true;
      hilog.info(0x0, TAG,
        '[SABR] webm relay=%{public}s audio=%{public}s vInit=%{public}d aInit=%{public}d lead=%{public}ss inFlight=%{public}s nativeDirect=%{public}s',
        webmUrl, audioUrl, useNativeWebm ? this.nativeWebmInitLen : this.store.video.init.length,
        audioInit.length, this.webmVideoLeadSec.toFixed(2), `${this.roundInFlight}`, `${useNativeWebm}`);
      const freshAudio = this.takeFreshParts(audio.parts, this.publishedAudioAts);
      await this.enqueuePublish(!this.roundInFlight, [], freshAudio);
      return true;
    }
    const video = mp4ReadTrack(sabrTrackBytes(this.store.video), 1, true, true);
    const audio = mp4ReadTrack(sabrTrackBytes(this.store.audio), 2, false, true);
    this.store.video.frags = [];
    this.store.audio.frags = [];
    logMp4Track('SABR-V', video);
    logMp4Track('SABR-A', audio);
    const initBytes = sabrBuildLiveInit(video, audio);
    const relay = new FragmentPlaylist(this.cacheDir);
    let url = '';
    try {
      url = await relay.open();
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[SABR] relay open failed: %{public}s', err.message ?? `${err.code}`);
      relay.close();
      this.broken = true;
      return false;
    }
    if (this.closed) {
      relay.close();
      return false;
    }
    relay.setInit(initBytes, video.parts[0].at);
    if (this.cacheWriter) {
      await this.cacheWriter.setInit(initBytes, video.parts[0].at);
    }
    this.relay = relay;
    this.relayUrl = url;
    this.audioRelayUrl = '';
    this.relayReady = true;
    hilog.info(0x0, TAG, '[SABR] relay=%{public}s init=%{public}d timelineStart=%{public}s inFlight=%{public}s',
      url, initBytes.length, video.parts[0].at.toFixed(2), `${this.roundInFlight}`);
    const freshVideo = this.takeFreshParts(video.parts, this.publishedVideoAts);
    const freshAudio = this.takeFreshParts(audio.parts, this.publishedAudioAts);
    await this.enqueuePublish(!this.roundInFlight, freshVideo, freshAudio);
    return true;
  }

  /** 将 WebM 视频分片严格按 seq 顺序推入中继并更新 publishedVideoEnd。 */
  private publishWebmFrags(flushOutOfOrder: boolean): number {
    const relay = this.relay;
    if (relay === undefined) {
      return 0;
    }
    if (this.store.video.frags.length > 0) {
      const incoming = this.store.video.frags.slice();
      this.store.video.frags = [];
      for (let i = 0; i < incoming.length; i++) {
        const frag = incoming[i];
        if (!this.publishedWebmSeqs.has(frag.seq) && !this.bufferedWebmFrags.has(frag.seq)) {
          this.bufferedWebmFrags.set(frag.seq, frag);
        }
      }
    }
    if (this.bufferedWebmFrags.size === 0) {
      return 0;
    }
    if (this.nextWebmSeq < 0) {
      let minSeq = Number.MAX_SAFE_INTEGER;
      this.bufferedWebmFrags.forEach((_val: SabrUmpFrag, seq: number) => {
        if (seq < minSeq) {
          minSeq = seq;
        }
      });
      if (minSeq < Number.MAX_SAFE_INTEGER) {
        this.nextWebmSeq = minSeq;
      }
    }
    let pushed = 0;
    while (this.bufferedWebmFrags.has(this.nextWebmSeq)) {
      const frag = this.bufferedWebmFrags.get(this.nextWebmSeq);
      this.bufferedWebmFrags.delete(this.nextWebmSeq);
      this.nextWebmSeq++;
      if (frag === undefined || this.publishedWebmSeqs.has(frag.seq) || this.nativeWebmSeqs.has(frag.seq)) {
        continue;
      }
      this.publishedWebmSeqs.add(frag.seq);
      if (this.nativeWebmPushUrl.length > 0) {
        pushStreamData(this.nativeWebmPushUrl, frag.bytes.buffer as ArrayBuffer, frag.bytes.byteOffset, frag.bytes.byteLength);
      } else {
        relay.appendWebmChunk(frag.bytes);
      }
      pushed++;
      const endSec = (frag.startMs + frag.durMs) / 1000;
      if (endSec > this.publishedVideoEnd) {
        this.publishedVideoEnd = endSec;
      }
    }
    if (flushOutOfOrder && this.bufferedWebmFrags.size > 0) {
      const rem: SabrUmpFrag[] = [];
      this.bufferedWebmFrags.forEach((frag: SabrUmpFrag) => {
        rem.push(frag);
      });
      this.bufferedWebmFrags.clear();
      rem.sort((left: SabrUmpFrag, right: SabrUmpFrag) => left.seq - right.seq);
      for (let i = 0; i < rem.length; i++) {
        const frag = rem[i];
        if (this.publishedWebmSeqs.has(frag.seq) || this.nativeWebmSeqs.has(frag.seq)) {
          continue;
        }
        this.publishedWebmSeqs.add(frag.seq);
        if (this.nativeWebmPushUrl.length > 0) {
          pushStreamData(this.nativeWebmPushUrl, frag.bytes.buffer as ArrayBuffer, frag.bytes.byteOffset, frag.bytes.byteLength);
        } else {
          relay.appendWebmChunk(frag.bytes);
        }
        pushed++;
        const endSec = (frag.startMs + frag.durMs) / 1000;
        if (endSec > this.publishedVideoEnd) {
          this.publishedVideoEnd = endSec;
        }
        if (frag.seq + 1 > this.nextWebmSeq) {
          this.nextWebmSeq = frag.seq + 1;
        }
      }
    }
    return pushed;
  }

  /** 串行化增量推流，避免流式 dataReceive 回调并发写入 FragmentPlaylist。 */
  private enqueuePublish(roundEnded: boolean, preParsedVideo?: Mp4Part[], preParsedAudio?: Mp4Part[]): Promise<void> {
    this.publishChain = this.publishChain.then(async () => {
      if (this.closed || this.broken || !this.relayReady || this.relay === undefined) {
        return;
      }
      if (this.isWebm) {
        this.publishWebmFrags(roundEnded);
        const moreAudio = this.parseTrackParts(false);
        let audioParts: Mp4Part[] = [];
        if (preParsedAudio && preParsedAudio.length > 0) {
          for (let i = 0; i < preParsedAudio.length; i++) {
            audioParts.push(preParsedAudio[i]);
          }
        }
        for (let i = 0; i < moreAudio.length; i++) {
          audioParts.push(moreAudio[i]);
        }
        if (audioParts.length > 0) {
          await this.publishParts([], audioParts, true, this.store.endOfTrack && roundEnded);
        }
      } else {
        const moreVideo = this.parseTrackParts(true);
        const moreAudio = this.parseTrackParts(false);
        let videoParts: Mp4Part[] = [];
        let audioParts: Mp4Part[] = [];
        if (preParsedVideo && preParsedVideo.length > 0) {
          for (let i = 0; i < preParsedVideo.length; i++) {
            videoParts.push(preParsedVideo[i]);
          }
        }
        for (let i = 0; i < moreVideo.length; i++) {
          videoParts.push(moreVideo[i]);
        }
        if (preParsedAudio && preParsedAudio.length > 0) {
          for (let i = 0; i < preParsedAudio.length; i++) {
            audioParts.push(preParsedAudio[i]);
          }
        }
        for (let i = 0; i < moreAudio.length; i++) {
          audioParts.push(moreAudio[i]);
        }
        if (videoParts.length > 0 || audioParts.length > 0) {
          await this.publishParts(videoParts, audioParts, false, this.store.endOfTrack && roundEnded);
        }
      }
      if (roundEnded) {
        await this.finalizeIfEnded();
      }
    }).catch((error: BusinessError) => {
      hilog.warn(0x0, TAG, '[SABR] publishChain error: %{public}s', error.message ?? `${error}`);
    });
    return this.publishChain;
  }

  private async finalizeIfEnded(): Promise<void> {
    const relay = this.relay;
    if (this.closed || this.broken || relay === undefined || relay.isFinished()) {
      return;
    }
    if (this.store.endOfTrack) {
      if (this.pendingVideo.length > 0 || this.pendingAudio.length > 0) {
        await this.publishParts([], [], true, true);
      }
      if (this.pendingVideo.length === 0 && this.pendingAudio.length === 0 && !relay.isFinished()) {
        if (this.nativeWebmPushUrl.length > 0) {
          flushPushStreamWebm(this.nativeWebmPushUrl, true);
          finishPushStream(this.nativeWebmPushUrl);
        }
        relay.finish();
        this.completeCacheWriter(Math.max(this.publishedVideoEnd, this.durationMs / 1000));
        hilog.info(0x0, TAG, '[SABR] END_OF_TRACK relay finished published=%{public}d',
          relay.publishedCount());
      }
      return;
    }
    if (this.durationMs > 0 && this.store.video.lastEndMs > 0 &&
      this.store.video.lastEndMs >= this.durationMs - 800) {
      hilog.info(0x0, TAG, '[SABR] media reached video end lastEnd=%{public}dms duration=%{public}dms',
        this.store.video.lastEndMs, this.durationMs);
      if (this.pendingVideo.length > 0 || this.pendingAudio.length > 0) {
        await this.publishParts([], [], true, true);
      }
      if (this.pendingVideo.length === 0 && this.pendingAudio.length === 0 && !relay.isFinished()) {
        if (this.nativeWebmPushUrl.length > 0) {
          flushPushStreamWebm(this.nativeWebmPushUrl, true);
          finishPushStream(this.nativeWebmPushUrl);
        }
        relay.finish();
        this.completeCacheWriter(Math.max(this.publishedVideoEnd, this.durationMs / 1000));
        hilog.info(0x0, TAG, '[SABR] near-end relay finished published=%{public}d', relay.publishedCount());
      }
    }
  }

  /** 媒体已完整发布：落盘缓存 meta（幂等，之后 close 不再 abort）。 */
  private completeCacheWriter(durationSec: number): void {
    const writer = this.cacheWriter;
    if (!writer || this.cacheWriterDone) {
      return;
    }
    this.cacheWriterDone = true;
    this.cacheWriter = undefined;
    writer.finish(durationSec).catch(() => {});
  }

  /** 补流：目标预加载窗口提升至 45s（上限 60s），边下边喂；首轮尚未收尾时避免重叠发请求。 */
  async pump(currentSeconds: number): Promise<void> {
    if (this.broken || this.closed || this.pumping || this.roundInFlight || this.downloadSuspended ||
      this.relay === undefined) {
      return;
    }
    this.pumping = true;
    try {
      const effectiveCurrent = this.isWebm ? currentSeconds + this.webmVideoLeadSec : currentSeconds;
      if (Date.now() < this.nextRequestAt) {
        await this.flushStarvedTail(effectiveCurrent); // 退避期：饥饿时先把残余尾包发出去。
        return; // 服务器要求退避中。
      }
      // 提高预加载水位到 45s（夹在 45~60s），避免高码率 4K60/HDR 单轮 50~130MB 下载期间耗尽缓冲。
      const serverAheadSec = this.store.targetVideoAheadMs > 0 ? this.store.targetVideoAheadMs / 1000 : 45;
      const aheadSec = Math.min(60, Math.max(45, serverAheadSec));
      let guard = 0;
      while (!this.broken && !this.closed && this.relay !== undefined &&
        !this.store.endOfTrack && !this.relay.isFinished() &&
        this.publishedVideoEnd - effectiveCurrent < aheadSec && guard < 3) {
        guard++;
        const prevEndMs = this.store.video.lastEndMs;
        const ok = await this.runRoundStreaming(this.store.video.lastEndMs);
        await this.publishChain;
        if (!ok || Date.now() < this.nextRequestAt) {
          break;
        }
        if (this.store.video.lastEndMs <= prevEndMs && !this.store.endOfTrack) {
          break; // 本轮无新增：等下个 pump 周期。
        }
      }
      await this.finalizeIfEnded();
      await this.flushStarvedTail(effectiveCurrent);
    } finally {
      this.pumping = false;
    }
  }

  /** 饥饿（缓冲前沿 <3s）时提前发布分组残余尾包；end=false 不关闭中继。 */
  private async flushStarvedTail(currentSeconds: number): Promise<void> {
    const relay = this.relay;
    if (this.broken || this.closed || relay === undefined || this.store.endOfTrack || relay.isFinished() ||
      this.publishedVideoEnd - currentSeconds >= 3) {
      return;
    }
    if (this.pendingVideo.length === 0 && this.pendingAudio.length === 0) {
      return;
    }
    hilog.info(0x0, TAG, '[SABR] starving tail flush pendingV=%{public}d pendingA=%{public}d pubEnd=%{public}s',
      this.pendingVideo.length, this.pendingAudio.length, this.publishedVideoEnd.toFixed(1));
    await this.publishParts([], [], true, false);
  }

  /** 挂起后台下载（v2.1.2 提速）：取消在飞的 UMP 轮次（C++ 侧 abort 后仍回
   *  Done 事件，runRoundStreaming 正常收尾、不计失败轮），保留中继/已缓冲数据
   *  供回滑重播；pump() 挂起期间不发起任何请求，resumeDownload() 后恢复续传。 */
  suspendDownload(): void {
    if (this.closed) {
      return;
    }
    this.downloadSuspended = true;
    if (this.activeNativeRoundHandle > 0) {
      const handle = this.activeNativeRoundHandle;
      this.activeNativeRoundHandle = 0;
      try {
        cancelNativeUmpRound(handle);
      } catch (_) {
      }
    }
    const client = this.activeClient;
    this.activeClient = undefined;
    if (client !== undefined) {
      try {
        client.off('dataReceive');
      } catch (_) {
      }
      try {
        client.destroy();
      } catch (_) {
      }
    }
    hilog.info(0x0, TAG, '[SABR] download suspended at %{public}ss (relayed)', this.publishedVideoEnd.toFixed(1));
  }

  resumeDownload(): void {
    if (!this.downloadSuspended && this.failedRounds === 0) {
      return;
    }
    this.downloadSuspended = false;
    // 旧 .so 无 aborted 封送时挂起可能累计了失败轮，恢复时一并清零防误判 broken。
    this.failedRounds = 0;
    this.lastRoundAborted = false;
    hilog.info(0x0, TAG, '[SABR] download resumed');
  }

  close(): void {
    this.closed = true;
    this.relayReady = false;
    if (this.activeNativeRoundHandle > 0) {
      const h = this.activeNativeRoundHandle;
      this.activeNativeRoundHandle = 0;
      try {
        cancelNativeUmpRound(h);
      } catch (_) {
      }
    }
    if (this.nativeWebmPushUrl.length > 0) {
      const pushUrl = this.nativeWebmPushUrl;
      this.nativeWebmPushUrl = '';
      try {
        unregisterStream(pushUrl);
      } catch (_) {
      }
    }
    const client = this.activeClient;
    this.activeClient = undefined;
    if (client !== undefined) {
      try {
        client.off('dataReceive');
      } catch (_) {
      }
      try {
        client.destroy();
      } catch (_) {
      }
    }
    const relay = this.relay;
    this.relay = undefined;
    this.relayUrl = '';
    this.audioRelayUrl = '';
    const writer = this.cacheWriter;
    this.cacheWriter = undefined;
    if (writer && !this.cacheWriterDone) {
      writer.abort();
    }
    this.bufferedWebmFrags.clear();
    relay?.close();
  }

  /** 将应用代理快照同步到 C++ NativeHttpTransport；遇到 librcp_c 暂不支持的代理形态返回 false 以平滑回退 JS。 */
  private syncNativeProxyForUrl(targetUrl: string): boolean {
    if (this.nativeUmpDisabled) {
      return false;
    }
    try {
      const snap = HttpProxyOptions.getSnapshot();
      HttpProxyOptions.assertAvailable(targetUrl, snap, false);
      if (!HttpProxyOptions.isActive(snap) || HttpProxyOptions.shouldBypass(targetUrl, snap)) {
        updateStreamProxy({
          kind: 'none',
          host: '',
          port: 0,
          exclusions: HttpProxyOptions.defaultExclusions()
        });
        return true;
      }
      if (snap.kind === 'http') {
        const bridgePort = snap.socks5LocalPort ?? 0;
        if (snap.username.length > 0 && bridgePort <= 0) {
          return false;
        }
        updateStreamProxy({
          kind: 'http',
          host: snap.host.trim(),
          port: snap.port,
          username: snap.username,
          password: snap.password,
          bridgePort,
          exclusions: snap.exclusionList
        });
        return true;
      }
      if (snap.kind === 'socks5') {
        const bridgePort = snap.socks5LocalPort ?? 0;
        if (bridgePort <= 0) {
          return false;
        }
        updateStreamProxy({
          kind: 'socks5',
          host: snap.host.trim(),
          port: snap.port,
          username: snap.username,
          password: snap.password,
          bridgePort,
          exclusions: snap.exclusionList
        });
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /** 在 C++ librcp_c 后台线程执行整轮 UMP POST + 解析（WebM 视频全程零进 JS 堆、直喂 ypstream://）。 */
  private runRoundNativeCpp(tag: string, targetUrl: string, bodyAb: ArrayBuffer,
    onEarlyCheck?: () => void): Promise<UmpStreamPostResult | undefined> {
    this.store.pending.clear();
    this.store.backoffMs = 0;
    this.store.targetVideoAheadMs = 0;
    this.store.targetAudioAheadMs = 0;
    this.store.errorType = '';
    this.store.errorCode = -1;
    this.store.redirect = '';

    return new Promise<UmpStreamPostResult | undefined>((resolve: (v: UmpStreamPostResult | undefined) => void) => {
      let settled = false;
      const finish = (res: UmpStreamPostResult | undefined): void => {
        if (!settled) {
          settled = true;
          this.activeNativeRoundHandle = 0;
          resolve(res);
        }
      };
      try {
        const handle = startNativeUmpRound({
          tag,
          url: targetUrl,
          userAgent: this.wvUa,
          videoItag: this.videoItag,
          audioItag: 140,
          isWebm: this.isWebm,
          webmPushUrl: this.isWebm ? this.nativeWebmPushUrl : '',
          connectTimeoutMs: 8000,
          readTimeoutMs: 45000
        }, bodyAb, (ev: NativeUmpEvent) => {
          if (ev.kind === 1) {
            // WebM 视频 init/fragment 已直接写入 C++ PushStreamSource（零字节进 JS 堆）。
            if (this.closed) {
              return;
            }
            if (ev.isInit) {
              this.nativeWebmInitLen = Math.max(this.nativeWebmInitLen, ev.byteLength ?? 0);
            } else {
              const seq = ev.seq ?? -1;
              const startMs = ev.startMs ?? -1;
              const durMs = ev.durMs ?? 0;
              if (seq >= 0 && !this.nativeWebmSeqs.has(seq)) {
                this.nativeWebmSeqs.add(seq);
                this.nativeWebmFragCount++;
              }
              if (startMs >= 0 && (this.nativeWebmFirstStartMs < 0 || startMs < this.nativeWebmFirstStartMs)) {
                this.nativeWebmFirstStartMs = startMs;
              }
              const endMs = startMs >= 0 ? startMs + Math.max(0, durMs) : 0;
              if (endMs > this.store.video.lastEndMs) {
                this.store.video.lastEndMs = endMs;
              }
              if (endMs / 1000 > this.publishedVideoEnd) {
                this.publishedVideoEnd = endMs / 1000;
              }
              if (this.relayReady && this.nativeWebmPushUrl.length > 0) {
                flushPushStreamWebm(this.nativeWebmPushUrl, false);
              }
            }
            onEarlyCheck?.();
            return;
          }
          if (ev.kind === 2) {
            // 已在 C++ 拼装完成的单段音频或 fMP4 视频。
            if (this.closed || !ev.data) {
              return;
            }
            const chunk = new Uint8Array(ev.data);
            const seg: SabrUmpSeg = {
              headerId: 0,
              itag: ev.isVideo ? this.videoItag : 140,
              isInit: ev.isInit === true,
              seq: ev.seq ?? -1,
              startMs: ev.startMs ?? -1,
              durMs: ev.durMs ?? -1,
              chunks: [chunk],
              total: chunk.byteLength
            };
            sabrStoreSegment(this.store, seg);
            onEarlyCheck?.();
            if (this.relayReady) {
              this.enqueuePublish(false);
            }
            return;
          }
          // kind === 3: Done
          if ((ev.backoffMs ?? 0) > 0) {
            this.store.backoffMs = ev.backoffMs ?? 0;
          }
          if ((ev.targetAudioAheadMs ?? 0) > 0) {
            this.store.targetAudioAheadMs = ev.targetAudioAheadMs ?? 0;
          }
          if ((ev.targetVideoAheadMs ?? 0) > 0) {
            this.store.targetVideoAheadMs = ev.targetVideoAheadMs ?? 0;
          }
          if (ev.endOfTrack) {
            this.store.endOfTrack = true;
          }
          if (ev.redirect && ev.redirect.length > 0) {
            this.store.redirect = ev.redirect;
          }
          if (ev.errorType && ev.errorType.length > 0) {
            this.store.errorType = ev.errorType;
            this.store.errorCode = ev.errorCode ?? -1;
          }
          if (ev.aborted === true) {
            this.lastRoundAborted = true;
          }
          if (!this.closed && this.relayReady && this.nativeWebmPushUrl.length > 0) {
            flushPushStreamWebm(this.nativeWebmPushUrl, true);
          }
          finish({ httpCode: ev.httpCode ?? 0, totalBytes: ev.totalBytes ?? 0 });
        });
        if (handle <= 0) {
          finish(undefined);
          return;
        }
        this.activeNativeRoundHandle = handle;
      } catch (_) {
        finish(undefined);
      }
    });
  }

  /** 单轮流式外科手术请求：清理 WebView 侧 ClientAbrState 的编码/分辨率/轨道限制，边收边推流。 */
  private async runRoundStreaming(ptmMs: number, onEarlyCheck?: () => void): Promise<boolean> {
    if (this.broken || this.closed) {
      return false;
    }
    this.roundInFlight = true;
    this.lastRoundAborted = false;
    this.rounds++;
    this.rnBumps++;
    const tag = 'SABR-R' + this.rounds;
    try {
      // 清理 WebView 残留限制：16=last_manual_selected_resolution, 18/19=viewport, 20=bitrate_cap,
      // 21=sticky_resolution, 28=player_time_ms, 38=media_capabilities(WebView 屏蔽了 VP9/AV1),
      // 40=enabled_track_types_bitfield(若抓到纯音频 seed=1 会导致 sabr.no_video_selected),
      // 58=prefer_vp9, 59=av1_quality_threshold。
      const casOut: number[] = pbStripTopFields(this.casTemplate, [16, 18, 19, 20, 21, 28, 38, 40, 58, 59]);
      pbAppendVarintField(casOut, 16, this.videoHeight);
      pbAppendVarintField(casOut, 21, this.videoHeight);
      pbAppendVarintField(casOut, 28, ptmMs);
      pbAppendVarintField(casOut, 40, 0);
      if (this.videoCodec === 'vp9' || this.isWebm) {
        pbAppendVarintField(casOut, 58, 1);
      }
      pbAppendVarintField(casOut, 59, 4320);
      const casN = new Uint8Array(casOut);
      // 剥 [1 cas,2 selected,3 buffered,4 ptm,6 last-segment,16/17/18 preferred,21/22/23 未知,1000 clip 状态]，
      // 保留 5 ustreamer config / 19 streamer_context，再以我们的 cas/audio/video 重填。
      const out: number[] = pbStripTopFields(this.seed, [1, 2, 3, 4, 6, 16, 17, 18, 21, 22, 23, 1000]);
      pbAppendBytesField(out, 1, casN);
      pbAppendBytesField(out, 16, this.audioEntry);
      pbAppendBytesField(out, 17, this.videoEntry);
      const roundUrl = nextUmpUrl(this.pageUmpUrl, this.rnBase + this.rnBumps);
      const bodyBytes = new Uint8Array(out);
      let result: UmpStreamPostResult | undefined = undefined;

      if (this.syncNativeProxyForUrl(roundUrl)) {
        const bodyAb = new ArrayBuffer(bodyBytes.length);
        new Uint8Array(bodyAb).set(bodyBytes);
        result = await this.runRoundNativeCpp(tag, roundUrl, bodyAb, onEarlyCheck);
        // 首轮若因特殊网络/代理环境导致 C++ librcp_c 零字节失败，无缝切回 JS http 模块重试一次。
        if (!this.closed && (result === undefined || (this.rounds === 1 && result.httpCode === 0 && result.totalBytes === 0))) {
          hilog.warn(0x0, TAG, '[%{public}s] native C++ UMP unavailable/empty, falling back to JS stream', tag);
          this.nativeUmpDisabled = true;
          result = undefined;
        }
      }
      if (result === undefined && !this.closed) {
        const parser = new UmpStreamParser(tag, this.store, () => {
          if (this.closed) {
            return;
          }
          onEarlyCheck?.();
          if (this.relayReady) {
            this.enqueuePublish(false);
          }
        });
        result = await umpHttpPostStream(tag, roundUrl, u8ToB64(bodyBytes), this.wvUa, parser,
          (client?: http.HttpRequest) => {
            this.activeClient = client;
          });
      }
      if (this.closed || result === undefined) {
        return false;
      }
      if (result.totalBytes === 0) {
        if (this.lastRoundAborted) {
          // suspendDownload 主动取消（C++ 回 Done(aborted)）：非失败轮，resume 后续传。
          return false;
        }
        this.failedRounds++;
        hilog.warn(0x0, TAG, '[%{public}s] empty stream response http=%{public}d failed=%{public}d',
          tag, result.httpCode, this.failedRounds);
        if (this.failedRounds >= 3) {
          this.broken = true;
        }
        return false;
      }
      this.failedRounds = 0;
      if (this.store.backoffMs > 0) {
        // 空媒体 + 退避指示：按服务器节奏等待（上限 10s），不算失败。
        this.nextRequestAt = Date.now() + Math.min(this.store.backoffMs, 10000);
      }
      if (this.store.errorType.length > 0) {
        hilog.warn(0x0, TAG, '[%{public}s] SABR_ERROR type=%{public}s code=%{public}d, session broken',
          tag, this.store.errorType, this.store.errorCode);
        this.broken = true;
        return false;
      }
      if (this.store.redirect.length > 0) {
        // SABR_REDIRECT：服务器把会话迁移到新端点（cms_redirect，URL 内含新 id=），
        // 客户端只需换请求 URL 继续同会话——seed/cas 全部不变（SmartTube
        // SabrStream.processSabrRedirect 的 setUrl 同款语义）。此前直接判 broken，
        // 靠已发布缓冲撑播，缓冲耗尽即播放卡死（v6 实测单轮 20 次）。
        const target = this.store.redirect;
        this.store.redirect = '';
        if (this.relayReady) {
          this.enqueuePublish(true);
        }
        if (this.redirectFollows < 5 && target.startsWith('https://') &&
          target.includes('googlevideo.com/') && target.includes('id=')) {
          this.redirectFollows++;
          const hostMatch = /^[a-z]+:\/\/([^/?]+)/.exec(target);
          hilog.info(0x0, TAG, '[%{public}s] SABR_REDIRECT; following #%{public}d to host=%{public}s',
            tag, this.redirectFollows, hostMatch !== null ? hostMatch[1] : '?');
          this.pageUmpUrl = target;
          return true;
        }
        logChunked(`[${tag}] SABR_REDIRECT unsupported, session broken`, target);
        this.broken = true;
        return false;
      }
      if (this.relayReady) {
        this.enqueuePublish(true);
      }
      return true;
    } finally {
      this.roundInFlight = false;
    }
  }

  /** 解析一条轨当前未处理的分片（init+frags），按 tfdt 去重后返回新增 part。 */
  private parseTrackParts(isVideo: boolean): Mp4Part[] {
    const fmt = isVideo ? this.store.video : this.store.audio;
    const ats = isVideo ? this.publishedVideoAts : this.publishedAudioAts;
    if (fmt.frags.length === 0 || fmt.init.length === 0) {
      return [];
    }
    let track: Mp4Track | undefined = undefined;
    try {
      track = mp4ReadTrack(sabrTrackBytes(fmt), isVideo ? 1 : 2, isVideo, true);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[SABR] %{public}s parse failed: %{public}s', isVideo ? 'video' : 'audio',
        err.message ?? `${err.code}`);
      this.broken = true;
    }
    fmt.frags = [];
    if (track === undefined) {
      return [];
    }
    return this.takeFreshParts(track.parts, ats);
  }

  private takeFreshParts(parts: Mp4Part[], ats: Set<number>): Mp4Part[] {
    const fresh: Mp4Part[] = [];
    for (let i = 0; i < parts.length; i++) {
      const atMs = Math.round(parts[i].at * 1000);
      if (!ats.has(atMs)) {
        ats.add(atMs);
        fresh.push(parts[i]);
      }
    }
    return fresh;
  }

  /** 携带残余 + 新增按 at 交错，视频累计 ≥4s 切包发布；flush 时收尾包带 end。 */
  private async publishParts(newVideo: Mp4Part[], newAudio: Mp4Part[], flush: boolean, end: boolean): Promise<void> {
    const relay = this.relay;
    if (relay === undefined) {
      return;
    }
    const ordered: SabrOrderedPart[] = [];
    for (let i = 0; i < this.pendingVideo.length; i++) {
      ordered.push({ part: this.pendingVideo[i], isVideo: true });
    }
    for (let i = 0; i < newVideo.length; i++) {
      ordered.push({ part: newVideo[i], isVideo: true });
    }
    for (let i = 0; i < this.pendingAudio.length; i++) {
      ordered.push({ part: this.pendingAudio[i], isVideo: false });
    }
    for (let i = 0; i < newAudio.length; i++) {
      ordered.push({ part: newAudio[i], isVideo: false });
    }
    if (ordered.length === 0) {
      return;
    }
    ordered.sort((left: SabrOrderedPart, right: SabrOrderedPart) => left.part.at - right.part.at);
    let group: SabrOrderedPart[] = [];
    let groupVideoSec = 0;
    for (let i = 0; i < ordered.length; i++) {
      group.push(ordered[i]);
      if (ordered[i].isVideo) {
        groupVideoSec += ordered[i].part.end - ordered[i].part.at;
      }
      const cut = ordered[i].isVideo && groupVideoSec >= 4;
      if (cut || (flush && i === ordered.length - 1)) {
        await this.appendGroup(relay, group, end && i === ordered.length - 1);
        group = [];
        groupVideoSec = 0;
      }
    }
    this.pendingVideo = [];
    this.pendingAudio = [];
    for (let i = 0; i < group.length; i++) {
      if (group[i].isVideo) {
        this.pendingVideo.push(group[i].part);
      } else {
        this.pendingAudio.push(group[i].part);
      }
    }
  }

  /** 一组 part → 中继分片；时长超 9.5s 时内部再切（relay.append 拒绝 >20s）。 */
  private async appendGroup(relay: FragmentPlaylist, group: SabrOrderedPart[], end: boolean): Promise<void> {
    let chunk: Mp4Part[] = [];
    let videoSec = 0;
    let audioSec = 0;
    let videoEnd = 0;
    for (let i = 0; i < group.length; i++) {
      chunk.push(group[i].part);
      if (group[i].isVideo) {
        videoSec += group[i].part.end - group[i].part.at;
        videoEnd = Math.max(videoEnd, group[i].part.end);
      } else {
        audioSec += group[i].part.end - group[i].part.at;
      }
      const seconds = videoSec > 0 ? videoSec : audioSec;
      if (seconds >= 9.5 || i === group.length - 1) {
        if (seconds > 0) {
        const packet = sabrBuildRelayPacket(chunk, this.moofSeq, seconds);
        this.moofSeq += chunk.length;
        const clipped = seconds > 19.9 ? 19.9 : seconds;
        await relay.append(packet.bytes, clipped, end && i === group.length - 1);
        if (videoSec > 0) {
          this.publishedVideoEnd = Math.max(this.publishedVideoEnd, videoEnd);
        }
        if (this.cacheWriter) {
          const lastPart = i === group.length - 1;
          if (!await this.cacheWriter.appendPacket(packet.bytes, clipped)) {
            this.cacheWriter = undefined;
          } else if (end && lastPart) {
            this.completeCacheWriter(Math.max(this.publishedVideoEnd, this.durationMs / 1000));
          }
        }
          hilog.info(0x0, TAG,
            '[SABR] packet parts=%{public}d bytes=%{public}d sec=%{public}s end=%{public}s pubEnd=%{public}s',
            chunk.length, packet.bytes.length, seconds.toFixed(1), `${end && i === group.length - 1}`,
            this.publishedVideoEnd.toFixed(1));
        }
        chunk = [];
        videoSec = 0;
        audioSec = 0;
        videoEnd = 0;
      }
    }
  }
}

/**
 * D4：跑 SABR/UMP 原型实验。变体 1 不带 pot（rn=1），变体 2 带 pot（rn=2）。
 * 双通道：页内构建 body → 原生 x-protobuf POST（rn+10，无 CORS）+ 页内 text/plain
 * 简单请求（rn+20，无预检）。kick 可能丢失（ArkWeb 并发回调坑）：就绪标记为空
 * 8s 后补 kick 一次。
 */
async function runUmpExperiment(bridge: ProbeWebViewBridge, webVersion: string, pot: string): Promise<void> {
  let wvUa = '';
  try {
    wvUa = await bridgeEval(bridge, 'navigator.userAgent', 'ump-ua', 2);
  } catch (_) {
    wvUa = '';
  }
  if (wvUa.length === 0) {
    wvUa = DESKTOP_UA;
  }
  hilog.info(0x0, TAG, '[UMP] D4 dual-transport start wvUa=%{public}s', wvUa.slice(0, 80));
  // D4.2：arm 捕获开关 → 等页内播放器自己的 SABR POST → 字段解剖 + 字节级重放
  // → 提取其 ustreamerConfig 供后续变体复用（run 13 证实无 uconf 必报
  // sabr.malformed_config，而 ipr/resps 里都没有该字段，只有页内请求体里有）。
  let pageUconf = '';
  try {
    await bridgeKick(bridge, `window.__appDlUmpCapture=1;`, 'ump-arm');
  } catch (_) {
    // fire-and-forget：kick 偶发丢失，下方轮询兜底重 arm。
  }
  let pageUmpUrl = '';
  let pageUmpB64 = '';
  for (let w = 0; w < 40; w++) {
    await sleep(1000);
    try {
      if (w === 20) {
        await bridgeKick(bridge, `window.__appDlUmpCapture=1;`, 'ump-arm');
      }
      const raw = await bridgeEval(bridge,
        `(function(){var a=window.__appDlUmpReqs||[];return a.length?JSON.stringify(a[a.length-1]):'';})()`,
        'ump-cap', 1);
      if (raw.startsWith('{')) {
        const cap = JSON.parse(raw) as UmpPageReqDiag;
        pageUmpUrl = cap.u ?? '';
        pageUmpB64 = cap.b ?? '';
        break;
      }
    } catch (_) {
      // 继续等待页内播放器发 SABR POST。
    }
  }
  try {
    const mm = await bridgeEval(bridge, `String(window.__appDlUmpMM||'')`, 'ump-mm', 1);
    hilog.info(0x0, TAG, '[UMP-PAGE] media fetch methods=%{public}s', mm.slice(0, 200));
  } catch (_) {
    // 诊断信息，缺省无碍。
  }
  if (pageUmpB64.length > 0) {
    hilog.info(0x0, TAG, '[UMP-PAGE] captured req urlLen=%{public}d b64Len=%{public}d',
      pageUmpUrl.length, pageUmpB64.length);
    const buf = buffer.from(pageUmpB64, 'base64');
    const data = new Uint8Array(buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.length));
    const dissect = dissectAbrRequest('UMP-PAGE', data);
    pageUconf = dissect.uconfB64;
    if (pageUmpUrl.length > 0) {
      await umpPostNative('UMP-REPLAY', pageUmpUrl, pageUmpB64, wvUa);
    }
    // 页内自己的 UMP 响应头部参考（成功响应的 part 形态）：响应异步落库，轮询等待。
    for (let pw = 0; pw < 10; pw++) {
      await sleep(1000);
      try {
        const respRaw = await bridgeEval(bridge,
          `(function(){var a=window.__appDlUmpResps||[];return a.length?JSON.stringify(a[a.length-1]):'';})()`,
          'ump-capresp', 1);
        if (respRaw.startsWith('{')) {
          const capResp = JSON.parse(respRaw) as UmpPageReqDiag;
          if ((capResp.b ?? '').length > 0) {
            const rbuf = buffer.from(capResp.b ?? '', 'base64');
            const rdata = new Uint8Array(rbuf.buffer.slice(rbuf.byteOffset, rbuf.byteOffset + rbuf.length));
            parseUmpNative('UMP-PAGERESP', capResp.s ?? 0, rdata);
            break;
          }
        }
      } catch (_) {
        // 继续等页内响应捕获落库。
      }
    }
    // D4.3：外科手术变体——基于页内 body 只改个别字段后重发（发页内 URL，rn 递增），
    // 定位 run 18 里“整体重放 200 / 自建请求 403”的差异字段。
    let rnBump = 1;
    if (pot.length > 0 && dissect.clientInfoBytes.length > 0) {
      // V1：pot 换我们铸造的，clientInfo/cookie 保留页内原样。
      const out1 = pbStripTopFields(data, [19]);
      const ctx1: number[] = [];
      pbAppendBytesField(ctx1, 1, dissect.clientInfoBytes);
      const ourPot = buffer.from(pot, 'base64');
      const ourPotBytes = new Uint8Array(ourPot.buffer.slice(ourPot.byteOffset, ourPot.byteOffset + ourPot.length));
      pbAppendBytesField(ctx1, 2, ourPotBytes);
      if (dissect.cookieBytes.length > 0) {
        pbAppendBytesField(ctx1, 3, dissect.cookieBytes);
      }
      pbAppendBytesField(out1, 19, new Uint8Array(ctx1));
      await umpPostNative('UMP-MOD-POT', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out1)), wvUa);
      rnBump++;
      // V2：pot 换我们的且去掉 playbackCookie（测 cookie 必要性）。
      const out2 = pbStripTopFields(data, [19]);
      const ctx2: number[] = [];
      pbAppendBytesField(ctx2, 1, dissect.clientInfoBytes);
      pbAppendBytesField(ctx2, 2, ourPotBytes);
      pbAppendBytesField(out2, 19, new Uint8Array(ctx2));
      await umpPostNative('UMP-MOD-NOCK', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out2)), wvUa);
      rnBump++;
    }
    // V3：16/17/18 换成纯 itag（音频 140 / 视频 137），pot/cookie/其余字段保留页内。
    const out3 = pbStripTopFields(data, [16, 17, 18]);
    pbAppendBytesField(out3, 16, pbBuildFormatId(140));
    pbAppendBytesField(out3, 17, pbBuildFormatId(137));
    await umpPostNative('UMP-MOD-ITAGS', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out3)), wvUa);
    rnBump++;
    // V4：再剥掉 2/3/4（selectedFormats/bufferedRanges/playerTime），只留页内
    // clientAbrState(1)/uconf(5)/ctx(19)+我们的 itags——最小自建请求形态。
    const out4 = pbStripTopFields(data, [2, 3, 4, 16, 17, 18]);
    pbAppendBytesField(out4, 16, pbBuildFormatId(140));
    pbAppendBytesField(out4, 17, pbBuildFormatId(137));
    await umpPostNative('UMP-MOD-BARE', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out4)), wvUa);
    rnBump++;
    // V5：页内 field16 音频偏好（含 xtags）原样保留，仅视频偏好换裸 137。
    const out5 = pbStripTopFields(data, [17, 18]);
    pbAppendBytesField(out5, 17, pbBuildFormatId(137));
    await umpPostNative('UMP-MOD-KEEP16', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out5)), wvUa);
    rnBump++;
    // V6：最小自建 + 音频用页内 itag=140 原条目（含 xtags，无则裸 itag），视频裸 137。
    {
      const a140 = dissect.audio140Entry.length > 0 ? dissect.audio140Entry : pbBuildFormatId(140);
      const out6 = pbStripTopFields(data, [2, 3, 4, 16, 17, 18]);
      pbAppendBytesField(out6, 16, a140);
      pbAppendBytesField(out6, 17, pbBuildFormatId(137));
      await umpPostNative('UMP-MOD-A140', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out6)), wvUa);
      rnBump++;
      // V7：V6 基础上把 clientAbrState.playerTimeMs 置 0（从头要媒体）。
      const cas = pbFindBytesField(data, 1);
      if (cas && cas.length > 0) {
        const cas0 = pbSetVarintField(cas, 28, 0);
        const out7 = pbStripTopFields(data, [1, 2, 3, 4, 16, 17, 18]);
        pbAppendBytesField(out7, 1, cas0);
        pbAppendBytesField(out7, 16, a140);
        pbAppendBytesField(out7, 17, pbBuildFormatId(137));
        await umpPostNative('UMP-MOD-ZERO', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out7)), wvUa);
        rnBump++;
        // V8：同会话续传（ptm=15s），验证持续请求拿后续分片。
        const cas15 = pbSetVarintField(cas, 28, 15000);
        const out8 = pbStripTopFields(data, [1, 2, 3, 4, 16, 17, 18]);
        pbAppendBytesField(out8, 1, cas15);
        pbAppendBytesField(out8, 16, a140);
        pbAppendBytesField(out8, 17, pbBuildFormatId(137));
        await umpPostNative('UMP-MOD-CONT15', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out8)), wvUa);
        rnBump++;
        // V9：同会话跳跃（ptm=120s），验证 seek。
        const cas120 = pbSetVarintField(cas, 28, 120000);
        const out9 = pbStripTopFields(data, [1, 2, 3, 4, 16, 17, 18]);
        pbAppendBytesField(out9, 1, cas120);
        pbAppendBytesField(out9, 16, a140);
        pbAppendBytesField(out9, 17, pbBuildFormatId(137));
        await umpPostNative('UMP-MOD-SEEK120', nextUmpUrl(pageUmpUrl, rnBump), u8ToB64(new Uint8Array(out9)), wvUa);
        // D5：SABR 会话 → UMP segment 重组 → fMP4 mux → FragmentPlaylist 本地中继。
        try {
          await runSabrRelayProbe(data, cas, a140, pageUmpUrl, wvUa, rnBump + 20);
        } catch (error) {
          const d5err = error as BusinessError;
          hilog.warn(0x0, TAG, '[D5] relay probe failed: %{public}s', d5err.message ?? `${d5err.code}`);
        }
      }
    }
  } else {
    hilog.warn(0x0, TAG, '[UMP-PAGE] no page SABR POST captured in 40s');
  }
  const variants: string[] = pot.length > 0 ? ['', pot] : [''];
  for (let vi = 0; vi < variants.length; vi++) {
    const tag = vi === 0 ? 'UMP-NOPOT' : 'UMP-POT';
    const rn = vi + 1;
    hilog.info(0x0, TAG, '[%{public}s] D4 kick rn=%{public}d potLen=%{public}d webVer=%{public}s',
      tag, rn, variants[vi].length, webVersion);
    const script = buildUmpProbeScript(variants[vi], webVersion, rn, pageUconf);
    try {
      await bridgeKick(bridge, script, tag);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[%{public}s] kick failed: %{public}s', tag, err.message ?? `${err.code}`);
      continue;
    }
    // 等 body 构建就绪标记。
    let ready = '';
    let reKicked = false;
    for (let i = 0; i < 12; i++) {
      await sleep(1000);
      try {
        ready = await bridgeEval(bridge, `String(window.__appDlUmpReadyR${rn}||'')`, 'ump-ready', 1);
      } catch (_) {
        ready = '';
      }
      if (ready === 'BUILT' || ready === 'ERR') {
        break;
      }
      if (ready.length === 0 && !reKicked && i >= 8) {
        reKicked = true;
        hilog.warn(0x0, TAG, '[%{public}s] ready marker empty, re-kick once', tag);
        bridgeKick(bridge, script, tag).catch(() => {});
      }
    }
    if (ready !== 'BUILT') {
      try {
        const rawRes = await bridgeEval(bridge, `String(window.__appDlUmpR${rn}||'')`, 'ump-res', 1);
        if (rawRes.startsWith('{')) {
          logUmpDiag(tag, JSON.parse(rawRes) as UmpResultDiag);
        } else {
          hilog.warn(0x0, TAG, '[%{public}s] body build not ready (ready=%{public}s)', tag, ready);
        }
      } catch (_) {
        hilog.warn(0x0, TAG, '[%{public}s] body build not ready (ready=%{public}s)', tag, ready);
      }
      continue;
    }
    // body 就绪：构建信息 + 原生 POST。
    try {
      const infoRaw = await bridgeEval(bridge, `String(window.__appDlUmpInfo||'')`, 'ump-info', 2);
      if (infoRaw.startsWith('{')) {
        const info = JSON.parse(infoRaw) as UmpResultDiag;
        hilog.info(0x0, TAG,
          '[%{public}s] built reqLen=%{public}d sabrUrlLen=%{public}d uconfLen=%{public}d muLen=%{public}d tSrc=%{public}s uSrc=%{public}s aIts=%{public}s vIts=%{public}s',
          tag, info.reqLen ?? 0, info.sabrUrlLen ?? 0, info.uconfLen ?? 0, info.muLen ?? 0,
          info.tSrc ?? '', info.uSrc ?? '', info.aIts ?? '', info.vIts ?? '');
      }
      const target = await bridgeEval(bridge, `String(window.__appDlUmpTarget||'')`, 'ump-target', 2);
      const bodyB64 = await bridgeEval(bridge, `String(window.__appDlUmpReqB64||'')`, 'ump-b64', 2);
      if (target.length > 0 && bodyB64.length > 0) {
        const postUrl = target + (target.includes('?') ? '&' : '?') + `rn=${rn + 10}`;
        await umpPostNative(tag, postUrl, bodyB64, wvUa);
      } else {
        hilog.warn(0x0, TAG, '[%{public}s] target/b64 empty (targetLen=%{public}d b64Len=%{public}d)',
          tag, target.length, bodyB64.length);
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[%{public}s] native post stage failed: %{public}s', tag, err.message ?? `${err.code}`);
    }
    // 页内 text/plain fetch（无预检）结果。
    let pageDone = false;
    for (let i = 0; i < 20; i++) {
      await sleep(1000);
      try {
        const v = await bridgeEval(bridge, `String(window.__appDlUmpR${rn}||'')`, 'ump-res', 1);
        if (v.length > 0 && v !== 'PENDING' && v !== 'undefined') {
          pageDone = true;
          if (v.startsWith('{')) {
            logUmpDiag(`${tag}-PAGE`, JSON.parse(v) as UmpResultDiag);
          } else {
            hilog.warn(0x0, TAG, '[%{public}s] bad page result: %{public}s', tag, v.slice(0, 120));
          }
          break;
        }
      } catch (_) {
        // bridgeEval 内部已重试，继续轮询。
      }
    }
    if (!pageDone) {
      hilog.warn(0x0, TAG, '[%{public}s] page text/plain fetch result timeout', tag);
    }
  }
}

async function runProbe(videoId: string, bridge?: ProbeWebViewBridge): Promise<void> {
  hilog.info(0x0, TAG, '=== Direct link probe v2 start, videoId=%{public}s ===', videoId);
  let cfg: HarvestedConfig | undefined = undefined;
  let sts = 0;
  if (bridge) {
    const ready = await waitYoutubeOrigin(bridge);
    if (ready) {
      await installPlayerCaptureHook(bridge);
      // D4.2：尽早 arm 页内 SABR POST 捕获（播放器起播即发 UMP 请求，晚 arm 会
      // 错过全部请求——run 14 教训：D4 时才 arm，24s 内零捕获）。
      try {
        await bridgeKick(bridge, `window.__appDlUmpCapture=1;`, 'ump-arm-early');
      } catch (_) {
        // fire-and-forget：D4 阶段会重试 arm。
      }
      cfg = await harvestPageConfig(bridge);
      if (cfg) {
        sts = await harvestSignatureTimestamp(bridge, cfg.pjs ?? '');
      }
    }
  }
  // 基线：纯 HTTP 4 客户端（无 pot）。
  const configs = probeClientConfigs();
  for (const clientCfg of configs) {
    const body = await postPlayerJson(clientCfg, probePayload(clientCfg, videoId));
    summarizeResponse(clientCfg.name, body);
  }
  // 本地 BotGuard 铸币 pot 探测（YourPipe 匿名直连链路）：隐藏 WebView 内
  // 解析首页 attestation → BotGuard → GenerateIT → 自建 minter 铸 pot；
  // WEB/ANDROID_VR/IOS 带 pot + bootstrap visitorData 请求 player，
  // 直链 URL 注入 pot= 后 Range 实测（对照裸链路的 LOGIN_REQUIRED/403）。
  const potProvider = PotTokenProvider.getInstance();
  const ownPot = await potProvider.getPoToken(videoId);
  const potVisitor = potProvider.getVisitorData();
  if (ownPot && ownPot.length > 0) {
    hilog.info(0x0, TAG,
      '[OWNPOT] minted visitor=%{public}s potLen=%{public}d webVer=%{public}s sts=%{public}d',
      potVisitor.slice(0, 24), ownPot.length, potProvider.getWebClientVersion(), sts);
    const harvestedVer = cfg?.ver ?? '';
    const webVer = harvestedVer.length > 0 ? harvestedVer : potProvider.getWebClientVersion();
    hilog.info(0x0, TAG, '[OWNPOT] web probe start ver=%{public}s sts=%{public}d', webVer, sts);
    // HTTP-WEB + pot（纯 HTTP，桌面 UA + WEB 客户端版本；对齐 YourPipe
    // ConfiguredPlayerClient：无 key 参数、cpn、html5Preference、
    // X-YouTube-Client-* 头）。
    const webPotCfg: ProbeClientConfig = {
      name: 'WEB',
      version: webVer,
      url: 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
      ua: DESKTOP_UA,
      cookie: '',
      embedUrl: '',
      clientId: '1'
    };
    const bodyWeb = await postPlayerJson(webPotCfg, buildPlayerRequest('WEB', webVer, videoId,
      potVisitor, sts, ownPot, 'en', 'US'));
    summarizeResponse('HTTP-WEB-OWNPOT', bodyWeb, ownPot);
    // HTTP-ANDROID_VR + pot（mpv 直链引擎目标通道）。
    const bodyVr = await postPlayerJson(configs[0], buildPlayerRequest('ANDROID_VR', '1.60.19', videoId,
      potVisitor, sts, ownPot, 'en', 'US'));
    summarizeResponse('HTTP-ANDROID_VR-OWNPOT', bodyVr, ownPot);
    // HTTP-IOS + pot。
    const bodyIos = await postPlayerJson(configs[1], buildPlayerRequest('IOS', '20.26.4', videoId,
      potVisitor, sts, ownPot, 'en', 'US'));
    summarizeResponse('HTTP-IOS-OWNPOT', bodyIos, ownPot);
    // HTTP-WEB + pot + WebView 会话 cookie：裸 API（pot + 客户端头）在本出口 IP 被
    // 会话级风控拦截（LOGIN_REQUIRED 0 formats），补上页面会话 cookie
    // （VISITOR_INFO1_LIVE/YSC/SOCS 等）对照实测，验证解锁是否只差会话标识。
    try {
      const rawCookie = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com/');
      const sessionCookie = buildYoutubeCookie(typeof rawCookie === 'string' ? rawCookie : '');
      const potUa = potProvider.getUserAgent();
      const cookieUa = potUa.length > 0 ? potUa : DESKTOP_UA;
      hilog.info(0x0, TAG,
        '[OWNPOT] web cookie probe start cookieLen=%{public}d hasVisitorCookie=%{public}s ua=%{public}s',
        sessionCookie.length, `${sessionCookie.includes('VISITOR_INFO1_LIVE=')}`, cookieUa.slice(0, 72));
      const webPotCookieCfg: ProbeClientConfig = {
        name: 'WEB',
        version: webVer,
        url: 'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
        ua: cookieUa,
        cookie: sessionCookie,
        embedUrl: '',
        clientId: '1'
      };
      const bodyWebCookie = await postPlayerJson(webPotCookieCfg,
        buildPlayerRequest('WEB', webVer, videoId, potVisitor, sts, ownPot, 'en', 'US'));
      summarizeResponse('HTTP-WEB-OWNPOT-COOKIE', bodyWebCookie, ownPot);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[OWNPOT] web cookie probe failed: %{public}s',
        err.message ?? `${err.code}`);
    }
  } else {
    hilog.warn(0x0, TAG, '[OWNPOT] mint unavailable (visitorLen=%{public}d), skip own-pot probes',
      potVisitor.length);
  }
  if (bridge && cfg) {
    const apiKey = cfg.key ?? 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';
    const webUrl = `${WEB_PLAYER_URL_PREFIX}${encodeURIComponent(apiKey)}&prettyPrint=false`;
    const visitorData = cfg.ctx?.client?.visitorData ?? '';
    const hl = cfg.ctx?.client?.hl ?? 'en';
    const gl = cfg.ctx?.client?.gl ?? 'US';
    const webVersion = cfg.ver ?? '2.20241202.00.00';
    // C：页内 WEB（浏览器会话 + STS，无 pot）。
    try {
      const body = await bridgePost(bridge, webUrl, buildPlayerRequest('WEB', webVersion, videoId,
        visitorData, sts, '', hl, gl), 'WV-WEB');
      summarizeResponse('WV-WEB', body);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[WV-WEB] post failed: %{public}s', err.message ?? `${err.code}`);
    }
    // D：页内 ANDROID_VR（浏览器会话 + visitorData + STS，无 pot）。
    try {
      const body = await bridgePost(bridge, webUrl, buildPlayerRequest('ANDROID_VR', '1.60.19', videoId,
        visitorData, sts, '', hl, gl), 'WV-ANDROID_VR');
      summarizeResponse('WV-ANDROID_VR', body);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[WV-ANDROID_VR] post failed: %{public}s', err.message ?? `${err.code}`);
    }
    // D2：页内 ANDROID 20.10.38 en/US 复刻重放。run 10 证实页面 preview 请求用该
    // 客户端形态拿到 OK+22 直链；形态已知，无需依赖响应体捕获，直接构造请求体。
    try {
      const bodyD2 = await bridgePost(bridge, webUrl, buildPlayerRequest('ANDROID', '20.10.38',
        videoId, visitorData, sts, '', 'en', 'US'), 'WV-ANDROID-ENUS');
      summarizeResponse('WV-ANDROID-ENUS', bodyD2);
      const d2Url = firstDirectUrl(bodyD2);
      if (d2Url.length > 0) {
        testPageFetch(bridge, d2Url, 'ENUS').then((result: string) => {
          hilog.info(0x0, TAG, '[SPEED] ENUS-fmt-page result=%{public}s', result);
        }).catch(() => {});
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[WV-ANDROID-ENUS] post failed: %{public}s', err.message ?? `${err.code}`);
    }
    // D3：同 D2 + params "8AEB"（preview 模式原样复刻）。
    try {
      const bodyD3 = await bridgePost(bridge, webUrl, buildPlayerRequest('ANDROID', '20.10.38',
        videoId, visitorData, sts, '', 'en', 'US', '8AEB'), 'WV-ANDROID-ENUS-PREVIEW');
      summarizeResponse('WV-ANDROID-ENUS-PREVIEW', bodyD3);
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[WV-ANDROID-ENUS-PREVIEW] post failed: %{public}s', err.message ?? `${err.code}`);
    }
    // 等待捕获播放器的真实媒体拉流 URL（最长 90s）；期间对页内成功请求
    // （OK+直链）做直链实测与仅换 videoId 的页内复刻重放。
    const captured = await waitCapturedPlayerRequest(bridge, 45, videoId);
    const pot = captured?.serviceIntegrityDimensions?.poToken ?? '';
    if (pot.length > 0) {
      // F：页内 ANDROID_VR + pot。
      try {
        const body = await bridgePost(bridge, webUrl, buildPlayerRequest('ANDROID_VR', '1.60.19', videoId,
          visitorData, sts, pot, hl, gl), 'WV-ANDROID_VR-POT');
        summarizeResponse('WV-ANDROID_VR-POT', body);
      } catch (error) {
        const err = error as BusinessError;
        hilog.warn(0x0, TAG, '[WV-ANDROID_VR-POT] post failed: %{public}s', err.message ?? `${err.code}`);
      }
      // G：纯 HTTP ANDROID_VR + pot（mpv 直链引擎的目标通道）。
      const vrCfg = configs[0];
      const bodyG = await postPlayerJson(vrCfg, buildPlayerRequest('ANDROID_VR', '1.60.19', videoId,
        visitorData, sts, pot, hl, gl));
      summarizeResponse('HTTP-ANDROID_VR-POT', bodyG);
      // G2：纯 HTTP IOS + pot。
      const iosCfg = configs[1];
      const bodyG2 = await postPlayerJson(iosCfg, buildPlayerRequest('IOS', '20.26.4', videoId,
        visitorData, sts, pot, hl, gl));
      summarizeResponse('HTTP-IOS-POT', bodyG2);
    } else {
      hilog.warn(0x0, TAG, 'no pot captured, skip pot replay tests');
    }
    // D4：SABR/UMP 协议消费原型（方案 A 窄目标验证，SmartTube 参考实现）：
    // 页内手写 protobuf 编码 VideoPlaybackAbrRequest，POST serverAbrStreamingUrl
    // （兜底真实 sabr=1 mu URL），解析 UMP 帧流，验证本出口 IP 上 UMP 请求是否
    // 可通（MEDIA 数据 / SABR_REDIRECT / SABR_ERROR 错误码）；带/不带 pot 对照。
    try {
      await runUmpExperiment(bridge, cfg.ver ?? '2.20241202.00.00', ownPot ?? '');
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, '[UMP] D4 failed: %{public}s', err.message ?? `${err.code}`);
    }
  }
  hilog.info(0x0, TAG, '=== Direct link probe v2 end ===');
}

let probeDone = false;

/** 每个应用会话只跑一次；fire-and-forget，内部自捕获异常。 */
export function runDirectLinkProbeOnce(videoId: string, bridge?: ProbeWebViewBridge): void {
  if (probeDone || videoId.length === 0) {
    return;
  }
  probeDone = true;
  runProbe(videoId, bridge).catch((error: BusinessError) => {
    hilog.warn(0x0, TAG, 'probe failed: %{public}s', error.message ?? `${error.code}`);
  });
}
