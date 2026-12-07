import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { hilog } from '../utils/AppHilog';
import { ProxyHttp } from '../network/ProxyHttp';
import { RelatedVideo, WatchCommentsPage, WatchDetails, WebComment } from './WatchDetails';

/**
 * 去 web M1：原生 Innertube /next 读取观看页元数据与评论。
 * 去 web M2：登录态评论写操作原生直发（发评/回复/点赞/点踩）。
 *
 * 初始 /next（WEB client，www.youtube.com → youtubei.googleapis.com 兜底）返回
 * twoColumnWatchNextResults：标题/观看数/点赞数（videoPrimaryInfoRenderer）、
 * 频道与简介（videoSecondaryInfoRenderer）、相关视频（secondaryResults）、
 * 评论 section 的 continuation token（itemSectionRenderer 'comment-item-section'）。
 *
 * 评论分页 POST {continuation}：首页 reloadContinuationItemsCommand =
 * commentsHeaderRenderer（评论数）+ commentThreadRenderer×N + 尾部下一页 token；
 * 评论文本本体在 frameworkUpdates.entityBatchUpdate.mutations[].payload.commentEntityPayload，
 * 以 commentKey 关联。回复页为 appendContinuationItemsAction 扁平 commentViewModel。
 *
 * M2：登录态响应同时下发写操作参数（零解码中继，服务端 protobuf 原样回传）——
 * mutations 含 engagementToolbarSurfaceEntityPayload（likeCommand/unlikeCommand/
 * dislikeCommand/undislikeCommand 的 performCommentActionEndpoint.action、
 * replyCommand 的 createCommentReplyEndpoint.createReplyParams）、
 * engagementToolbarStateEntityPayload（likeState 点赞态）；viewModel 的
 * toolbarSurfaceKey/toolbarStateKey 与 mutation entityKey（URL 编码形式）直接相等。
 * commentsHeaderRenderer.createRenderer.commentSimpleboxRenderer.submitButton.
 * buttonRenderer.serviceEndpoint.createCommentEndpoint.createCommentParams 为发评参数。
 * 写请求带 ArkWeb cookie store 全量 cookie + SAPISIDHASH Authorization：
 * POST /youtubei/v1/comment/create_comment {context, createCommentParams, commentText}、
 * comment/create_comment_reply {context, createReplyParams, commentText}、
 * comment/perform_comment_action {context, actions:[action]}。
 *
 * 解析失败/网络失败一律返回 undefined，调用方回退 WebView 轮询（Web 兜底保留）。
 */

const TAG = 'InnertubeNext';
export const WEB_KEY = 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';
export const WEB_CLIENT_VERSION = '2.20250312.04.00';
const NEXT_HOSTS: string[] = ['https://www.youtube.com', 'https://youtubei.googleapis.com'];
const DESKTOP_UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/122.0.0.0 Safari/537.36';

export interface NativeWatchDetails {
  details: WatchDetails;
  commentsToken: string;
  /** 批4：视频级点赞写参数（/next 服务端下发，Shorts 原生点赞用）。 */
  likeParams: VideoLikeParams;
  /** 服务端渲染的订阅态（登录会话时响应即含）；无按钮/合作视频时缺省，调用方沿用当前值。 */
  serverSubscribed?: boolean;
}

/** 批4：视频级点赞四态写参数（URL 编码 protobuf，服务端下发，/like/* 原样中继）。 */
export interface VideoLikeParams {
  like: string;
  dislike: string;
  removeLike: string;
  removeDislike: string;
}

export interface NativeCommentPageResult {
  page: WatchCommentsPage;
  replyTokens: Record<string, string>;
  commentCount: string;
  /** M2：评论 id → 写操作参数（点赞四态 action / createReplyParams），按页合并。 */
  commentActions: Record<string, CommentWriteActions>;
  /** M2：评论区 header 下发的发评参数（登录态时有效）。 */
  createCommentParams: string;
}

/** M2：登录态 Innertube 会话（cookie 全量 + SAPISIDHASH Authorization）。 */
export interface InnertubeSession {
  cookie: string;
  authorization: string;
}

/** M2：单条评论的写操作参数（URL 编码 protobuf，由服务端下发，原样中继）。 */
export interface CommentWriteActions {
  like: string;
  unlike: string;
  dislike: string;
  undislike: string;
  replyParams: string;
}

/**
 * /next 中继传输：宿主为观看页自带的 details WebView（www.youtube.com 同源、
 * 非隐身保持登录、每个观看页必加载）。部分设备上原生 @ohos http 对 youtubei 的
 * POST 一律 400（PC 同请求 200、页面内 fetch 正常），故读写优先走页面内同源 fetch。
 */
export interface NextRelayTransport {
  /** 页面内同源 POST /youtubei/v1/<path>；成功返回响应 body 文本，失败抛 Error。 */
  postInnertube: (path: string, payload: string, session: InnertubeSession | undefined) => Promise<string>;
}

let nextRelay: NextRelayTransport | undefined = undefined;

export function setNextRelayTransport(transport: NextRelayTransport): void {
  nextRelay = transport;
}

/** 仅清除自身注册的传输（新实例先注册、旧实例后注销时避免误清）。 */
export function clearNextRelayTransport(transport: NextRelayTransport): void {
  if (nextRelay === transport) {
    nextRelay = undefined;
  }
}

interface NextClientContext {
  clientName: string;
  clientVersion: string;
  hl?: string;
  gl?: string;
}

interface NextContext {
  client: NextClientContext;
}

interface NextRequestBody {
  context: NextContext;
  videoId?: string;
  continuation?: string;
}

function asRecord(value: Object | undefined): Record<string, Object> | undefined {
  if (value !== undefined && value !== null && typeof value === 'object' && !Array.isArray(value)) {
    return value as Record<string, Object>;
  }
  return undefined;
}

function asArray(value: Object | undefined): Object[] | undefined {
  if (Array.isArray(value)) {
    return value as Object[];
  }
  return undefined;
}

function readString(node: Record<string, Object> | undefined, key: string): string {
  if (!node) {
    return '';
  }
  const value = node[key];
  return typeof value === 'string' ? value : '';
}

/** 从 {simpleText} 或 {runs:[{text}...]} 节点读纯文本。 */
function readRunsText(node: Object | undefined): string {
  const record = asRecord(node);
  if (!record) {
    return '';
  }
  const simple = readString(record, 'simpleText');
  if (simple.length > 0) {
    return simple;
  }
  const content = readString(record, 'content');
  if (content.length > 0) {
    return content;
  }
  const runs = asArray(record['runs']);
  if (!runs) {
    return '';
  }
  let text = '';
  for (const run of runs) {
    const runRecord = asRecord(run);
    text += readString(runRecord, 'text');
  }
  return text;
}

/** 提取文案中的计数字符串："1,843,868,358次观看" → "1,843,868,358"；"1952万" → "1952万"。 */
function extractCount(text: string): string {
  const match = text.match(/[0-9]+(?:[.,，][0-9]+)*(?:\s*[万萬亿億KMB])?/i);
  return match && match.length > 0 ? match[0] : '';
}

/** continuationItemRenderer → continuation token（continuationEndpoint 或按钮 command 两个路径）。 */
function readContinuationToken(item: Record<string, Object>): string {
  const endpoint = asRecord(item['continuationEndpoint']);
  const command = endpoint ? asRecord(endpoint['continuationCommand']) : undefined;
  const token = readString(command, 'token');
  if (token.length > 0) {
    return token;
  }
  const button = asRecord(item['button']);
  const buttonRenderer = button ? asRecord(button['buttonRenderer']) : undefined;
  const buttonCommand = buttonRenderer ? asRecord(buttonRenderer['command']) : undefined;
  const buttonToken = readString(buttonCommand, 'token');
  if (buttonToken.length > 0) {
    return buttonToken;
  }
  const nested = buttonCommand ? asRecord(buttonCommand['continuationCommand']) : undefined;
  return readString(nested, 'token');
}

async function postNextText(url: string, payload: string,
  session: InnertubeSession | undefined): Promise<string> {
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'User-Agent': DESKTOP_UA,
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      'Cookie': 'SOCS=CAISAiAD',
      'X-Youtube-Client-Name': '1',
      'X-Youtube-Client-Version': WEB_CLIENT_VERSION
    };
    if (session) {
      headers['Cookie'] = session.cookie;
      headers['Origin'] = 'https://www.youtube.com';
      if (session.authorization.length > 0) {
        headers['Authorization'] = session.authorization;
      }
    }
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      extraData: payload,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 8000,
      readTimeout: 15000
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const response = await client.request(url, options).catch((error: BusinessError) => Promise.reject(error));
    if (response.responseCode !== 200) {
      throw new Error('http ' + response.responseCode);
    }
    return typeof response.result === 'string' ? response.result : '';
  } finally {
    client.destroy();
  }
}

/** host 链式兜底 POST /next；全部失败返回 undefined（调用方走 Web 兜底）。 */
async function postNextBody(body: NextRequestBody,
  session: InnertubeSession | undefined): Promise<Record<string, Object> | undefined> {
  const payload = JSON.stringify(body);
  // 设备原生 http 对 youtubei 一律 400 时，details WebView 就绪后优先页面内同源 fetch 中继。
  if (nextRelay) {
    try {
      const relayText = await nextRelay.postInnertube('next', payload, session);
      if (relayText.length > 0) {
        hilog.info(0x0, TAG, 'next via relay ok len=%{public}d auth=%{public}s',
          relayText.length, session ? 'yes' : 'no');
        return JSON.parse(relayText) as Record<string, Object>;
      }
    } catch (relayError) {
      const relayErr = relayError as BusinessError;
      hilog.warn(0x0, TAG, 'next relay fail, fallback native: %{public}s',
        relayErr.message ?? String(relayError));
    }
  }
  let lastError = '';
  for (const host of NEXT_HOSTS) {
    const url = host + '/youtubei/v1/next?key=' + WEB_KEY + '&prettyPrint=false';
    try {
      const text = await postNextText(url, payload, session);
      if (text.length === 0) {
        lastError = host + ' empty body';
        continue;
      }
      return JSON.parse(text) as Record<string, Object>;
    } catch (error) {
      const err = error as BusinessError;
      const msg = err.message ?? String(error);
      hilog.warn(0x0, TAG, 'next %{public}s fail: %{public}s', host, msg);
      lastError = host + ' ' + msg;
      // 会话失效（SAPISID 轮换/过期 YouTube 对登录态请求回 400）：降级匿名重试，
      // 保住原生读数据（头像/订阅/观看数），写参数缺失时调用方走 Web 兜底。
      if (session && msg.startsWith('http 400')) {
        try {
          const anonText = await postNextText(url, payload, undefined);
          if (anonText.length > 0) {
            hilog.warn(0x0, TAG, 'stale session, anonymous fallback ok len=%{public}d', anonText.length);
            return JSON.parse(anonText) as Record<string, Object>;
          }
        } catch (anonError) {
          const anonErr = anonError as BusinessError;
          hilog.warn(0x0, TAG, 'anonymous fallback fail: %{public}s', anonErr.message ?? String(anonError));
        }
      }
    }
  }
  hilog.warn(0x0, TAG, 'next request failed: %{public}s', lastError);
  return undefined;
}

/** 点赞数：videoActions.menuRenderer.topLevelButtons[0] 的 segmentedLikeDislike → buttonViewModel.title。 */
function readLikeCount(primary: Record<string, Object>): string {
  const actions = asRecord(primary['videoActions']);
  const menu = actions ? asRecord(actions['menuRenderer']) : undefined;
  const buttons = menu ? asArray(menu['topLevelButtons']) : undefined;
  if (!buttons) {
    return '';
  }
  for (const button of buttons) {
    const buttonRecord = asRecord(button);
    if (!buttonRecord) {
      continue;
    }
    const segmented = asRecord(buttonRecord['segmentedLikeDislikeButtonViewModel']);
    if (segmented) {
      const outerLike = asRecord(segmented['likeButtonViewModel']);
      const innerLike = outerLike ? asRecord(outerLike['likeButtonViewModel']) : undefined;
      const outerToggle = innerLike ? asRecord(innerLike['toggleButtonViewModel']) : undefined;
      const innerToggle = outerToggle ? asRecord(outerToggle['toggleButtonViewModel']) : undefined;
      const defaultViewModel = innerToggle ? asRecord(innerToggle['defaultButtonViewModel']) : undefined;
      const buttonViewModel = defaultViewModel ? asRecord(defaultViewModel['buttonViewModel']) : undefined;
      const title = readString(buttonViewModel, 'title');
      if (title.length > 0) {
        return extractCount(title);
      }
    }
    const toggle = asRecord(buttonRecord['toggleButtonViewModel']);
    if (toggle) {
      const defaultViewModel = asRecord(toggle['defaultButtonViewModel']);
      const buttonViewModel = defaultViewModel ? asRecord(defaultViewModel['buttonViewModel']) : undefined;
      const title = readString(buttonViewModel, 'title');
      if (title.length > 0) {
        return extractCount(title);
      }
    }
  }
  return '';
}

/** 批4：递归收集 videoActions 子树 likeEndpoint 写参数（新 segmentedLikeDislikeButtonViewModel
 * 与旧 likeButton/dislikeButton toggleButtonRenderer 均覆盖）。like 侧与 dislike 侧的取消
 * 参数同用 removeLikeParams 字段，按所处子树区分。
 * 深度上限 20：新 segmented 结构的 likeEndpoint 埋在 ~12 层
 * （videoActions→menuRenderer→topLevelButtons→item→segmented→likeButtonViewModel×2→
 * toggleButtonViewModel×2→defaultButtonViewModel→buttonViewModel→onTap→likeEndpoint），
 * 旧上限 8 会整树截断致 likeParams 恒空、点赞请求永远发不出。 */
function collectLikeEndpoints(node: Object | undefined, likeCtx: boolean, dislikeCtx: boolean,
  depth: number, out: VideoLikeParams): void {
  if (depth > 20 || node === undefined || node === null) {
    return;
  }
  const items = asArray(node);
  if (items) {
    for (const item of items) {
      collectLikeEndpoints(item, likeCtx, dislikeCtx, depth + 1, out);
    }
    return;
  }
  const record = asRecord(node);
  if (!record) {
    return;
  }
  const endpoint = asRecord(record['likeEndpoint']);
  if (endpoint) {
    const status = readString(endpoint, 'status');
    const likeParams = readString(endpoint, 'likeParams');
    const dislikeParams = readString(endpoint, 'dislikeParams');
    const removeParams = readString(endpoint, 'removeLikeParams');
    if (status === 'LIKE' && likeParams.length > 0) {
      out.like = likeParams;
    } else if (status === 'DISLIKE' && dislikeParams.length > 0) {
      out.dislike = dislikeParams;
    } else if (status === 'INDIFFERENT' && removeParams.length > 0) {
      if (likeCtx && out.removeLike.length === 0) {
        out.removeLike = removeParams;
      } else if (dislikeCtx && out.removeDislike.length === 0) {
        out.removeDislike = removeParams;
      }
    }
  }
  const childLikeCtx = likeCtx || record['likeButtonViewModel'] !== undefined ||
    record['likeButton'] !== undefined;
  const childDislikeCtx = dislikeCtx || record['dislikeButtonViewModel'] !== undefined ||
    record['dislikeButton'] !== undefined;
  for (const key of Object.keys(record)) {
    collectLikeEndpoints(record[key], childLikeCtx, childDislikeCtx, depth + 1, out);
  }
}

/** 相关视频单个条目：优先新 lockupViewModel，兼容旧 compactVideoRenderer；无法解析返回 undefined。 */
function parseRelatedItem(item: Object, seen: Set<string>): RelatedVideo | undefined {
  const record = asRecord(item);
  if (!record) {
    return undefined;
  }
  const lockup = asRecord(record['lockupViewModel']);
  if (lockup) {
    const id = readString(lockup, 'contentId');
    if (!/^[A-Za-z0-9_-]{11}$/.test(id) || seen.has(id)) {
      return undefined;
    }
    const metadata = asRecord(lockup['metadata']);
    const lockupMetadata = metadata ? asRecord(metadata['lockupMetadataViewModel']) : undefined;
    const titleNode = lockupMetadata ? lockupMetadata['title'] : undefined;
    const title = readRunsText(titleNode);
    if (title.length === 0) {
      return undefined;
    }
    const innerMetadata = lockupMetadata ? asRecord(lockupMetadata['metadata']) : undefined;
    const contentMetadata = innerMetadata ? asRecord(innerMetadata['contentMetadataViewModel']) : undefined;
    const rows = contentMetadata ? asArray(contentMetadata['metadataRows']) : undefined;
    let author = '';
    const statsParts: string[] = [];
    if (rows) {
      for (const row of rows) {
        const rowRecord = asRecord(row);
        const parts = rowRecord ? asArray(rowRecord['metadataParts']) : undefined;
        if (!parts) {
          continue;
        }
        for (const part of parts) {
          const partRecord = asRecord(part);
          const textNode = partRecord ? asRecord(partRecord['text']) : undefined;
          const text = readString(textNode, 'content');
          if (text.length === 0) {
            continue;
          }
          if (author.length === 0) {
            author = text;
          } else {
            statsParts.push(text);
          }
        }
      }
    }
    const stats = statsParts.join(' · ');
    let duration = '';
    let image = '';
    const contentImage = asRecord(lockup['contentImage']);
    const thumbnailViewModel = contentImage ? asRecord(contentImage['thumbnailViewModel']) : undefined;
    if (thumbnailViewModel) {
      const imageNode = asRecord(thumbnailViewModel['image']);
      const sources = imageNode ? asArray(imageNode['sources']) : undefined;
      if (sources) {
        for (const source of sources) {
          const sourceRecord = asRecord(source);
          const url = readString(sourceRecord, 'url');
          if (url.length > 0) {
            image = url;
          }
        }
      }
      const overlays = asArray(thumbnailViewModel['overlays']);
      if (overlays) {
        for (const overlay of overlays) {
          const overlayRecord = asRecord(overlay);
          const bottom = overlayRecord ? asRecord(overlayRecord['thumbnailBottomOverlayViewModel']) : undefined;
          const badges = bottom ? asArray(bottom['badges']) : undefined;
          if (!badges) {
            continue;
          }
          for (const badge of badges) {
            const badgeRecord = asRecord(badge);
            const badgeViewModel = badgeRecord ? asRecord(badgeRecord['thumbnailBadgeViewModel']) : undefined;
            const text = readString(badgeViewModel, 'text');
            if (text.length > 0 && /[0-9]+:[0-9]/.test(text)) {
              duration = text;
              break;
            }
          }
          if (duration.length > 0) {
            break;
          }
        }
      }
    }
    if (image.indexOf('https://') !== 0) {
      image = 'https://i.ytimg.com/vi/' + id + '/mqdefault.jpg';
    }
    seen.add(id);
    const related: RelatedVideo = {
      id: id, title: title, author: author, avatar: '', stats: stats,
      image: image, duration: duration, shorts: false
    };
    return related;
  }
  const compact = asRecord(record['compactVideoRenderer']);
  if (compact) {
    const id = readString(compact, 'videoId');
    if (!/^[A-Za-z0-9_-]{11}$/.test(id) || seen.has(id)) {
      return undefined;
    }
    const title = readRunsText(compact['title']);
    if (title.length === 0) {
      return undefined;
    }
    let image = '';
    const thumbnail = asRecord(compact['thumbnail']);
    const thumbnails = thumbnail ? asArray(thumbnail['thumbnails']) : undefined;
    if (thumbnails) {
      for (const thumb of thumbnails) {
        const thumbRecord = asRecord(thumb);
        const url = readString(thumbRecord, 'url');
        if (url.length > 0) {
          image = url;
        }
      }
    }
    if (image.indexOf('https://') !== 0) {
      image = 'https://i.ytimg.com/vi/' + id + '/mqdefault.jpg';
    }
    seen.add(id);
    const related: RelatedVideo = {
      id: id, title: title, author: readRunsText(compact['shortBylineText']), avatar: '',
      stats: readRunsText(compact['shortViewCountText']), image: image,
      duration: readRunsText(compact['lengthText']), shorts: false
    };
    return related;
  }
  return undefined;
}

function parseRelatedResults(twoColumn: Record<string, Object>, videoId: string): RelatedVideo[] {
  const related: RelatedVideo[] = [];
  const secondaryResultsWrapper = asRecord(twoColumn['secondaryResults']);
  const secondaryResults = secondaryResultsWrapper ? asRecord(secondaryResultsWrapper['secondaryResults']) : undefined;
  const results = secondaryResults ? asArray(secondaryResults['results']) : undefined;
  if (!results) {
    return related;
  }
  const seen = new Set<string>();
  seen.add(videoId);
  for (const item of results) {
    const parsed = parseRelatedItem(item, seen);
    if (parsed) {
      related.push(parsed);
      if (related.length >= 20) {
        break;
      }
    }
  }
  return related;
}

/** frameworkUpdates 实体索引：comment 按 key、toolbar surface/state 按 entityKey（URL 编码形式）。 */
interface CommentEntityIndex {
  comments: Map<string, Record<string, Object>>;
  surfaces: Map<string, Record<string, Object>>;
  states: Map<string, Record<string, Object>>;
}

/** 一次遍历 mutations 建 comment/surface/state 三表索引。 */
function buildEntityIndex(root: Record<string, Object>): CommentEntityIndex {
  const index: CommentEntityIndex = {
    comments: new Map<string, Record<string, Object>>(),
    surfaces: new Map<string, Record<string, Object>>(),
    states: new Map<string, Record<string, Object>>()
  };
  const frameworkUpdates = asRecord(root['frameworkUpdates']);
  const entityBatchUpdate = frameworkUpdates ? asRecord(frameworkUpdates['entityBatchUpdate']) : undefined;
  const mutations = entityBatchUpdate ? asArray(entityBatchUpdate['mutations']) : undefined;
  if (!mutations) {
    return index;
  }
  for (const mutation of mutations) {
    const mutationRecord = asRecord(mutation);
    const payload = mutationRecord ? asRecord(mutationRecord['payload']) : undefined;
    if (!payload) {
      continue;
    }
    const comment = asRecord(payload['commentEntityPayload']);
    if (comment) {
      const key = readString(comment, 'key');
      if (key.length > 0) {
        index.comments.set(key, comment);
      }
      continue;
    }
    const surface = asRecord(payload['engagementToolbarSurfaceEntityPayload']);
    if (surface) {
      const key = readString(surface, 'key');
      if (key.length > 0) {
        index.surfaces.set(key, surface);
      }
      continue;
    }
    const state = asRecord(payload['engagementToolbarStateEntityPayload']);
    if (state) {
      const key = readString(state, 'key');
      if (key.length > 0) {
        index.states.set(key, state);
      }
    }
  }
  return index;
}

/** M2：surface 命令（likeCommand 等）→ innertubeCommand.performCommentActionEndpoint.action。 */
function readVoteActionParam(surface: Record<string, Object> | undefined, commandName: string): string {
  const command = surface ? asRecord(surface[commandName]) : undefined;
  const innertube = command ? asRecord(command['innertubeCommand']) : undefined;
  const endpoint = innertube ? asRecord(innertube['performCommentActionEndpoint']) : undefined;
  return readString(endpoint, 'action');
}

/** M2：surface.replyCommand → createCommentReplyDialogEndpoint…createCommentReplyEndpoint.createReplyParams。 */
function readReplyCreateParams(surface: Record<string, Object> | undefined): string {
  const command = surface ? asRecord(surface['replyCommand']) : undefined;
  const innertube = command ? asRecord(command['innertubeCommand']) : undefined;
  const dialogEndpoint = innertube ? asRecord(innertube['createCommentReplyDialogEndpoint']) : undefined;
  const dialog = dialogEndpoint ? asRecord(dialogEndpoint['dialog']) : undefined;
  const renderer = dialog ? asRecord(dialog['commentReplyDialogRenderer']) : undefined;
  const replyButton = renderer ? asRecord(renderer['replyButton']) : undefined;
  const buttonRenderer = replyButton ? asRecord(replyButton['buttonRenderer']) : undefined;
  const serviceEndpoint = buttonRenderer ? asRecord(buttonRenderer['serviceEndpoint']) : undefined;
  const replyEndpoint = serviceEndpoint ? asRecord(serviceEndpoint['createCommentReplyEndpoint']) : undefined;
  return readString(replyEndpoint, 'createReplyParams');
}

/** M2：commentsHeaderRenderer.createRenderer…createCommentEndpoint.createCommentParams。 */
function readHeaderCreateParams(header: Record<string, Object>): string {
  const createRenderer = asRecord(header['createRenderer']);
  const simplebox = createRenderer ? asRecord(createRenderer['commentSimpleboxRenderer']) : undefined;
  const submitButton = simplebox ? asRecord(simplebox['submitButton']) : undefined;
  const buttonRenderer = submitButton ? asRecord(submitButton['buttonRenderer']) : undefined;
  const serviceEndpoint = buttonRenderer ? asRecord(buttonRenderer['serviceEndpoint']) : undefined;
  const createEndpoint = serviceEndpoint ? asRecord(serviceEndpoint['createCommentEndpoint']) : undefined;
  return readString(createEndpoint, 'createCommentParams');
}

/**
 * commentViewModel（thread 内层或回复页扁平项）+ 实体索引 → WebComment；实体缺失返回 undefined。
 * M2：toolbarStateKey → likeState 还原点赞态；toolbarSurfaceKey → 收集写操作参数（actionsOut 非空时）。
 */
function parseCommentViewModel(viewModel: Record<string, Object>, index: CommentEntityIndex,
  topLevel: boolean, actionsOut: Record<string, CommentWriteActions> | undefined): WebComment | undefined {
  const key = readString(viewModel, 'commentKey');
  const entity = key.length > 0 ? index.comments.get(key) : undefined;
  if (!entity) {
    return undefined;
  }
  const properties = asRecord(entity['properties']);
  const author = asRecord(entity['author']);
  const toolbar = asRecord(entity['toolbar']);
  const content = properties ? asRecord(properties['content']) : undefined;
  let id = readString(properties, 'commentId');
  if (id.length === 0) {
    id = readString(viewModel, 'commentId');
  }
  const message = readString(content, 'content');
  if (id.length === 0 || message.length === 0) {
    return undefined;
  }
  const stateKey = readString(viewModel, 'toolbarStateKey');
  const state = stateKey.length > 0 ? index.states.get(stateKey) : undefined;
  const likeState = readString(state, 'likeState');
  const liked = likeState === 'TOOLBAR_LIKE_STATE_LIKED';
  const disliked = likeState === 'TOOLBAR_LIKE_STATE_DISLIKED';
  if (actionsOut) {
    const surfaceKey = readString(viewModel, 'toolbarSurfaceKey');
    const surface = surfaceKey.length > 0 ? index.surfaces.get(surfaceKey) : undefined;
    if (surface) {
      const writeActions: CommentWriteActions = {
        like: readVoteActionParam(surface, 'likeCommand'),
        unlike: readVoteActionParam(surface, 'unlikeCommand'),
        dislike: readVoteActionParam(surface, 'dislikeCommand'),
        undislike: readVoteActionParam(surface, 'undislikeCommand'),
        replyParams: readReplyCreateParams(surface)
      };
      if (writeActions.like.length > 0 || writeActions.replyParams.length > 0) {
        actionsOut[id] = writeActions;
      }
    }
  }
  let likes = readString(toolbar, 'likeCountNotliked');
  if (likes.length === 0) {
    likes = readString(toolbar, 'likeCountLiked');
  }
  let repliesLabel = '';
  if (topLevel) {
    repliesLabel = readString(toolbar, 'replyCountA11y');
  }
  const comment: WebComment = {
    id: id,
    avatar: readString(author, 'avatarThumbnailUrl'),
    repliesLabel: repliesLabel,
    liked: liked,
    disliked: disliked,
    author: readString(author, 'displayName'),
    message: message,
    date: readString(properties, 'publishedTime'),
    likes: likes
  };
  return comment;
}

/** 顶层评论线程：解析根评论 + replies.commentRepliesRenderer 里的回复 continuation token。 */
function parseCommentThread(thread: Record<string, Object>, index: CommentEntityIndex,
  replyTokens: Record<string, string>,
  actionsOut: Record<string, CommentWriteActions> | undefined): WebComment | undefined {
  const outerViewModel = asRecord(thread['commentViewModel']);
  const innerViewModel = outerViewModel ? asRecord(outerViewModel['commentViewModel']) : undefined;
  if (!innerViewModel) {
    return undefined;
  }
  const comment = parseCommentViewModel(innerViewModel, index, true, actionsOut);
  if (!comment) {
    return undefined;
  }
  const replies = asRecord(thread['replies']);
  const repliesRenderer = replies ? asRecord(replies['commentRepliesRenderer']) : undefined;
  const contents = repliesRenderer ? asArray(repliesRenderer['contents']) : undefined;
  if (contents) {
    for (const item of contents) {
      const itemRecord = asRecord(item);
      const continuationItem = itemRecord ? asRecord(itemRecord['continuationItemRenderer']) : undefined;
      const token = continuationItem ? readContinuationToken(continuationItem) : '';
      if (token.length > 0) {
        replyTokens[comment.id] = token;
        break;
      }
    }
  }
  return comment;
}

function parseCommentPage(root: Record<string, Object>): NativeCommentPageResult | undefined {
  const index = buildEntityIndex(root);
  const endpoints = asArray(root['onResponseReceivedEndpoints']);
  if (!endpoints) {
    return undefined;
  }
  const comments: WebComment[] = [];
  const replyTokens: Record<string, string> = {};
  const commentActions: Record<string, CommentWriteActions> = {};
  let commentCount = '';
  let createCommentParams = '';
  let nextToken = '';
  let itemCount = 0;
  for (const endpoint of endpoints) {
    const endpointRecord = asRecord(endpoint);
    if (!endpointRecord) {
      continue;
    }
    const reload = asRecord(endpointRecord['reloadContinuationItemsCommand']);
    const append = reload ? undefined : asRecord(endpointRecord['appendContinuationItemsAction']);
    const command = reload ?? append;
    const items = command ? asArray(command['continuationItems']) : undefined;
    if (!items) {
      continue;
    }
    for (const item of items) {
      const itemRecord = asRecord(item);
      if (!itemRecord) {
        continue;
      }
      itemCount++;
      const header = asRecord(itemRecord['commentsHeaderRenderer']);
      if (header) {
        commentCount = extractCount(readRunsText(header['countText']));
        createCommentParams = readHeaderCreateParams(header);
        continue;
      }
      const thread = asRecord(itemRecord['commentThreadRenderer']);
      if (thread) {
        const comment = parseCommentThread(thread, index, replyTokens, commentActions);
        if (comment) {
          comments.push(comment);
        }
        continue;
      }
      const viewModel = asRecord(itemRecord['commentViewModel']);
      if (viewModel) {
        const comment = parseCommentViewModel(viewModel, index, false, commentActions);
        if (comment) {
          comments.push(comment);
        }
        continue;
      }
      const continuationItem = asRecord(itemRecord['continuationItemRenderer']);
      if (continuationItem) {
        const token = readContinuationToken(continuationItem);
        if (token.length > 0) {
          nextToken = token;
        }
      }
    }
  }
  if (itemCount === 0) {
    return undefined;
  }
  const page: WatchCommentsPage = {
    comments: comments,
    hasMore: nextToken.length > 0,
    nextToken: nextToken
  };
  const result: NativeCommentPageResult = {
    page: page,
    replyTokens: replyTokens,
    commentCount: commentCount,
    commentActions: commentActions,
    createCommentParams: createCommentParams
  };
  return result;
}

/** 合作视频 owner 兜底：avatarStack.avatarStackViewModel 内取首个头像（主频道）。 */
function readCollabAvatar(owner: Record<string, Object>): string {
  const avatarStack = asRecord(owner['avatarStack']);
  const stackViewModel = avatarStack ? asRecord(avatarStack['avatarStackViewModel']) : undefined;
  const avatars = stackViewModel ? asArray(stackViewModel['avatars']) : undefined;
  if (!avatars) {
    return '';
  }
  for (const avatar of avatars) {
    const avatarRecord = asRecord(avatar);
    const viewModel = avatarRecord ? asRecord(avatarRecord['avatarViewModel']) : undefined;
    const image = viewModel ? asRecord(viewModel['image']) : undefined;
    const sources = image ? asArray(image['sources']) : undefined;
    if (!sources) {
      continue;
    }
    let url = '';
    for (const source of sources) {
      const sourceRecord = asRecord(source);
      const candidate = readString(sourceRecord, 'url');
      if (candidate.length > 0) {
        url = candidate;
      }
    }
    if (url.length > 0) {
      return url;
    }
  }
  return '';
}

/**
 * 合作视频 owner 兜底：频道切换 dialog 首条目副标题 "@handle • 21.5m subscribers"
 * （含 bidi 控制符）→ 订阅数文案；取首个含数字、不以 @ 开头且带订阅关键词的片段。
 */
function readCollabSubscriberCount(owner: Record<string, Object>): string {
  const navigationEndpoint = asRecord(owner['navigationEndpoint']);
  const showDialogCommand = navigationEndpoint ? asRecord(navigationEndpoint['showDialogCommand']) : undefined;
  const panelLoadingStrategy = showDialogCommand ? asRecord(showDialogCommand['panelLoadingStrategy']) : undefined;
  const inlineContent = panelLoadingStrategy ? asRecord(panelLoadingStrategy['inlineContent']) : undefined;
  const dialogViewModel = inlineContent ? asRecord(inlineContent['dialogViewModel']) : undefined;
  const customContent = dialogViewModel ? asRecord(dialogViewModel['customContent']) : undefined;
  const listViewModel = customContent ? asRecord(customContent['listViewModel']) : undefined;
  const listItems = listViewModel ? asArray(listViewModel['listItems']) : undefined;
  if (!listItems) {
    return '';
  }
  for (const item of listItems) {
    const itemRecord = asRecord(item);
    const listItemViewModel = itemRecord ? asRecord(itemRecord['listItemViewModel']) : undefined;
    const subtitle = listItemViewModel ? asRecord(listItemViewModel['subtitle']) : undefined;
    const content = readString(subtitle, 'content');
    if (content.length === 0) {
      continue;
    }
    const clean = content.replace(/[\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, '');
    const segments = clean.split(/[•·]/);
    for (const segment of segments) {
      const piece = segment.trim();
      if (/[0-9]/.test(piece) && !piece.startsWith('@') && /subscri|订阅|訂閱/i.test(piece)) {
        return piece;
      }
    }
  }
  return '';
}

/**
 * 服务端渲染的订阅按钮态（登录会话时 /next 响应即含，免等 DOM 水合）。
 * 无按钮或无布尔字段（合作视频）返回 undefined，调用方沿用当前值。
 */
function readServerSubscribed(secondary: Record<string, Object>): boolean | undefined {
  const subscribeButton = asRecord(secondary['subscribeButton']);
  const renderer = subscribeButton ? asRecord(subscribeButton['subscribeButtonRenderer']) : undefined;
  if (!renderer) {
    return undefined;
  }
  const value = renderer['subscribed'];
  return typeof value === 'boolean' ? value : undefined;
}

const RELATED_ROW_KEYS: string[] = [
  'lockupViewModel', 'compactVideoRenderer', 'videoRenderer', 'richItemRenderer',
  'continuationItemRenderer', 'itemSectionRenderer', 'reelItemRenderer',
  'shortsLockupViewModel', 'gridVideoRenderer', 'compactPlaylistRenderer'
];

/**
 * related 解析为 0 时记录设备实际响应的结构指纹：
 * secondaryResults 行 renderer 键分布、首行 lockup 字段可用性、engagementPanels targetId、
 * secondaryResults 原始 JSON 前 1200 字符（定位 continuation token 位置）。
 */
function logRelatedMiss(root: Record<string, Object>): void {
  const contents = asRecord(root['contents']);
  const twoColumn = contents ? asRecord(contents['twoColumnWatchNextResults']) : undefined;
  if (!twoColumn) {
    hilog.warn(0x0, TAG, 'related miss: no twoColumn');
    return;
  }
  const parts: string[] = [];
  const wrapper = asRecord(twoColumn['secondaryResults']);
  if (!wrapper) {
    parts.push('noSecondary');
  } else {
    const inner = asRecord(wrapper['secondaryResults']);
    const results = inner ? asArray(inner['results']) : asArray(wrapper['results']);
    if (!results) {
      parts.push('noResults');
    } else {
      parts.push('rows=' + results.length.toString());
      const counts: string[] = [];
      for (const key of RELATED_ROW_KEYS) {
        let count = 0;
        for (const row of results) {
          const rowRecord = asRecord(row);
          if (rowRecord && rowRecord[key] !== undefined) {
            count++;
          }
        }
        if (count > 0) {
          counts.push(key + ':' + count.toString());
        }
      }
      parts.push(counts.length > 0 ? counts.join(' ') : 'unknownRows');
    }
  }
  hilog.warn(0x0, TAG, 'related miss: %{public}s', parts.join(' | '));
  if (wrapper) {
    try {
      hilog.warn(0x0, TAG, 'related miss raw: %{public}s', JSON.stringify(wrapper).substring(0, 1200));
    } catch (_) {
      // 序列化失败忽略
    }
  }
}

/** continuation 响应解析为 0 时记录 onResponseReceivedEndpoints 的结构指纹。 */
function logContinuationMiss(root: Record<string, Object>): void {
  const parts: string[] = [];
  const endpoints = asArray(root['onResponseReceivedEndpoints']);
  if (endpoints) {
    for (const endpoint of endpoints) {
      const endpointRecord = asRecord(endpoint);
      const append = endpointRecord ? asRecord(endpointRecord['appendContinuationItemsAction']) : undefined;
      const items = append ? asArray(append['continuationItems']) : undefined;
      parts.push('items=' + (items ? items.length.toString() : '0'));
      if (items) {
        const counts: string[] = [];
        for (const key of RELATED_ROW_KEYS) {
          let count = 0;
          for (const item of items) {
            const itemRecord = asRecord(item);
            if (itemRecord && itemRecord[key] !== undefined) {
              count++;
            }
          }
          if (count > 0) {
            counts.push(key + ':' + count.toString());
          }
        }
        parts.push(counts.length > 0 ? counts.join(' ') : 'unknownItems');
      }
    }
  }
  hilog.warn(0x0, TAG, 'related continuation miss: %{public}s',
    parts.length > 0 ? parts.join(' | ') : 'noEndpoints');
}

/**
 * 标签实验版型：初始响应 secondaryResults 无相关视频，只有 chips/continuation 行。
 * 从 secondaryResults 行（直接 continuationItemRenderer 或 itemSectionRenderer 内嵌）取 token。
 */
function findRelatedContinuation(root: Record<string, Object>): string {
  const contents = asRecord(root['contents']);
  const twoColumn = contents ? asRecord(contents['twoColumnWatchNextResults']) : undefined;
  if (!twoColumn) {
    return '';
  }
  const wrapper = asRecord(twoColumn['secondaryResults']);
  if (!wrapper) {
    return '';
  }
  const inner = asRecord(wrapper['secondaryResults']);
  const results = inner ? asArray(inner['results']) : asArray(wrapper['results']);
  if (!results) {
    return '';
  }
  for (const row of results) {
    const rowRecord = asRecord(row);
    if (!rowRecord) {
      continue;
    }
    const direct = asRecord(rowRecord['continuationItemRenderer']);
    if (direct) {
      const token = readContinuationToken(direct);
      if (token.length > 0) {
        return token;
      }
    }
    const section = asRecord(rowRecord['itemSectionRenderer']);
    const sectionContents = section ? asArray(section['contents']) : undefined;
    if (sectionContents) {
      for (const item of sectionContents) {
        const itemRecord = asRecord(item);
        const continuationItem = itemRecord ? asRecord(itemRecord['continuationItemRenderer']) : undefined;
        if (continuationItem) {
          const token = readContinuationToken(continuationItem);
          if (token.length > 0) {
            return token;
          }
        }
      }
    }
  }
  return '';
}

/** continuation 响应：appendContinuationItemsAction.continuationItems 逐行解析；兜底重扫 secondaryResults。 */
function parseRelatedContinuationItems(root: Record<string, Object>, videoId: string): RelatedVideo[] {
  const related: RelatedVideo[] = [];
  const seen = new Set<string>();
  seen.add(videoId);
  const endpoints = asArray(root['onResponseReceivedEndpoints']);
  if (endpoints) {
    for (const endpoint of endpoints) {
      const endpointRecord = asRecord(endpoint);
      const append = endpointRecord ? asRecord(endpointRecord['appendContinuationItemsAction']) : undefined;
      const items = append ? asArray(append['continuationItems']) : undefined;
      if (!items) {
        continue;
      }
      for (const item of items) {
        const parsed = parseRelatedItem(item, seen);
        if (parsed) {
          related.push(parsed);
          if (related.length >= 20) {
            return related;
          }
        }
      }
    }
  }
  if (related.length === 0) {
    const contents = asRecord(root['contents']);
    const twoColumn = contents ? asRecord(contents['twoColumnWatchNextResults']) : undefined;
    if (twoColumn) {
      return parseRelatedResults(twoColumn, videoId);
    }
  }
  return related;
}

/** 用 continuation token 再请求一次 /next 取相关视频（标签实验版型）。 */
async function fetchRelatedContinuation(token: string, videoId: string, hl: string, gl: string,
  session: InnertubeSession | undefined): Promise<RelatedVideo[]> {
  const body: NextRequestBody = {
    context: {
      client: buildNextClientContext(hl, gl)
    },
    continuation: token
  };
  const root = await postNextBody(body, session);
  if (!root) {
    return [];
  }
  try {
    const related = parseRelatedContinuationItems(root, videoId);
    if (related.length === 0) {
      logContinuationMiss(root);
    }
    return related;
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'parse related continuation failed: %{public}s', err.message ?? String(error));
    return [];
  }
}

function parseWatchNext(root: Record<string, Object>, videoId: string): NativeWatchDetails | undefined {
  const contents = asRecord(root['contents']);
  const twoColumn = contents ? asRecord(contents['twoColumnWatchNextResults']) : undefined;
  if (!twoColumn) {
    return undefined;
  }
  const resultsWrapper = asRecord(twoColumn['results']);
  const resultsRoot = resultsWrapper ? asRecord(resultsWrapper['results']) : undefined;
  const rows = resultsRoot ? asArray(resultsRoot['contents']) : undefined;
  if (!rows) {
    return undefined;
  }
  let primary: Record<string, Object> | undefined;
  let secondary: Record<string, Object> | undefined;
  let commentsToken = '';
  for (const row of rows) {
    const rowRecord = asRecord(row);
    if (!rowRecord) {
      continue;
    }
    if (!primary) {
      const candidate = asRecord(rowRecord['videoPrimaryInfoRenderer']);
      if (candidate) {
        primary = candidate;
        continue;
      }
    }
    if (!secondary) {
      const candidate = asRecord(rowRecord['videoSecondaryInfoRenderer']);
      if (candidate) {
        secondary = candidate;
        continue;
      }
    }
    const section = asRecord(rowRecord['itemSectionRenderer']);
    if (section && readString(section, 'sectionIdentifier') === 'comment-item-section') {
      const sectionContents = asArray(section['contents']);
      if (sectionContents && sectionContents.length > 0) {
        const first = asRecord(sectionContents[0]);
        const continuationItem = first ? asRecord(first['continuationItemRenderer']) : undefined;
        const token = continuationItem ? readContinuationToken(continuationItem) : '';
        if (token.length > 0) {
          commentsToken = token;
        }
      }
    }
  }
  if (!primary || !secondary) {
    return undefined;
  }
  const viewCountNode = asRecord(primary['viewCount']);
  const viewCountRenderer = viewCountNode ? asRecord(viewCountNode['videoViewCountRenderer']) : undefined;
  const viewCountTextNode = viewCountRenderer ? asRecord(viewCountRenderer['viewCount']) : undefined;
  const ownerNode = asRecord(secondary['owner']);
  const owner = ownerNode ? asRecord(ownerNode['videoOwnerRenderer']) : undefined;
  let channel = '';
  let channelAvatar = '';
  let channelPath = '';
  if (owner) {
    channel = readRunsText(owner['title']);
    const thumbnail = asRecord(owner['thumbnail']);
    const thumbnails = thumbnail ? asArray(thumbnail['thumbnails']) : undefined;
    if (thumbnails) {
      for (const thumb of thumbnails) {
        const thumbRecord = asRecord(thumb);
        const url = readString(thumbRecord, 'url');
        if (url.length > 0) {
          channelAvatar = url;
        }
      }
    }
    // 合作视频：owner 无 title/thumbnail，频道名在 attributedTitle、头像在 avatarStack（取主频道第一枚）。
    if (channel.length === 0) {
      const attributedTitle = asRecord(owner['attributedTitle']);
      channel = readString(attributedTitle, 'content');
    }
    if (channelAvatar.length === 0) {
      channelAvatar = readCollabAvatar(owner);
    }
    const navigationEndpoint = asRecord(owner['navigationEndpoint']);
    const browseEndpoint = navigationEndpoint ? asRecord(navigationEndpoint['browseEndpoint']) : undefined;
    channelPath = readString(browseEndpoint, 'canonicalBaseUrl');
    if (channelPath.length === 0) {
      const browseId = readString(browseEndpoint, 'browseId');
      if (browseId.length > 0) {
        channelPath = '/channel/' + browseId;
      }
    }
  }
  const attributedDescription = asRecord(secondary['attributedDescription']);
  const related = parseRelatedResults(twoColumn, videoId);
  // UP 主订阅数：普通视频 owner.subscriberCountText；合作视频（双 UP 主）走频道切换 dialog 兜底。
  let subscriberCount = '';
  if (owner) {
    subscriberCount = readRunsText(owner['subscriberCountText']);
    if (subscriberCount.length === 0) {
      subscriberCount = readCollabSubscriberCount(owner);
    }
  }
  const serverSubscribed = readServerSubscribed(secondary);
  const likeParams: VideoLikeParams = { like: '', dislike: '', removeLike: '', removeDislike: '' };
  collectLikeEndpoints(primary['videoActions'], false, false, 0, likeParams);
  const details: WatchDetails = {
    title: readRunsText(primary['title']),
    channel: channel,
    channelAvatar: channelAvatar,
    channelPath: channelPath,
    subscriberCount: subscriberCount,
    description: readString(attributedDescription, 'content'),
    subscribed: false,
    disliked: false,
    liveChat: asRecord(twoColumn['conversationBar']) !== undefined,
    related: related,
    views: readString(viewCountTextNode, 'simpleText'),
    likes: readLikeCount(primary),
    liked: false,
    videoAspect: 0,
    commentCount: '',
    commentNotice: '',
    comments: [],
    storyboard: ''
  };
  const result: NativeWatchDetails = {
    details: details,
    commentsToken: commentsToken,
    likeParams: likeParams,
    serverSubscribed: serverSubscribed
  };
  return result;
}

/**
 * WEB client context：hl/gl 为空时省略字段——gRPC 后端对空串可选字段回
 * 400 INVALID_ARGUMENT（空 hl/gl 曾导致设备上 /next 读写全 400）。
 */
function buildNextClientContext(hl: string, gl: string): NextClientContext {
  const client: NextClientContext = { clientName: 'WEB', clientVersion: WEB_CLIENT_VERSION };
  if (hl.length > 0) {
    client.hl = hl;
  }
  if (gl.length > 0) {
    client.gl = gl;
  }
  return client;
}

export async function fetchNativeWatchDetails(videoId: string, hl: string, gl: string,
  session: InnertubeSession | undefined): Promise<NativeWatchDetails | undefined> {
  const body: NextRequestBody = {
    context: {
      client: buildNextClientContext(hl, gl)
    },
    videoId: videoId
  };
  const root = await postNextBody(body, session);
  if (!root) {
    return undefined;
  }
  try {
    const result = parseWatchNext(root, videoId);
    if (result && result.details.related.length === 0) {
      // 标签实验版型：初始响应无相关视频，取 secondaryResults 里的 continuation 再请求一次。
      const token = findRelatedContinuation(root);
      if (token.length > 0) {
        const related = await fetchRelatedContinuation(token, videoId, hl, gl, session);
        if (related.length > 0) {
          result.details.related = related;
          return result;
        }
      } else {
        logRelatedMiss(root);
      }
    }
    return result;
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'parse watch next failed: %{public}s', err.message ?? String(error));
    return undefined;
  }
}

interface LikeRequestBody {
  context: NextContext;
  params: string;
}

/**
 * 批4：视频级点赞写操作。/watch 被 302 到 /shorts 时 DOM 按压不可用，
 * Shorts 点赞走 /youtubei/v1/like/{like|dislike|removelike}，params 为
 * /next 下发的服务端参数（fetchNativeWatchDetails → likeParams）。
 * 返回 200 成功；失败返回最后一位 HTTP 状态码（0=传输失败）。
 */
export async function performNativeVideoLike(command: 'like' | 'dislike' | 'removelike', params: string,
  hl: string, gl: string, session: InnertubeSession | undefined): Promise<number> {
  const body: LikeRequestBody = {
    context: {
      client: buildNextClientContext(hl, gl)
    },
    params: params
  };
  const payload = JSON.stringify(body);
  const path = 'like/' + command;
  let lastStatus = 0;
  if (nextRelay) {
    try {
      const relayText = await nextRelay.postInnertube(path, payload, session);
      if (relayText.length > 0) {
        return 200;
      }
    } catch (relayError) {
      const relayErr = relayError as BusinessError;
      const msg = relayErr.message ?? String(relayError);
      const relayMatch = msg.match(/^http (\d+)/);
      if (relayMatch && relayMatch.length > 1) {
        lastStatus = Number(relayMatch[1]);
      }
      hilog.warn(0x0, TAG, 'like relay fail, fallback native: %{public}s', msg);
    }
  }
  for (const host of NEXT_HOSTS) {
    const url = host + '/youtubei/v1/' + path + '?key=' + WEB_KEY + '&prettyPrint=false';
    try {
      await postNextText(url, payload, session);
      return 200;
    } catch (error) {
      const err = error as BusinessError;
      const msg = err.message ?? String(error);
      const statusMatch = msg.match(/^http (\d+)/);
      if (statusMatch && statusMatch.length > 1) {
        lastStatus = Number(statusMatch[1]);
      }
      hilog.warn(0x0, TAG, 'like %{public}s fail: %{public}s', host, msg);
    }
  }
  return lastStatus;
}

export async function fetchNativeCommentPage(continuation: string, hl: string, gl: string,
  session: InnertubeSession | undefined): Promise<NativeCommentPageResult | undefined> {
  const body: NextRequestBody = {
    context: {
      client: buildNextClientContext(hl, gl)
    },
    continuation: continuation
  };
  const root = await postNextBody(body, session);
  if (!root) {
    return undefined;
  }
  try {
    return parseCommentPage(root);
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'parse comment page failed: %{public}s', err.message ?? String(error));
    return undefined;
  }
}

// ---------------------------------------------------------------------------
// M2：登录态写操作（发评/回复/点赞四态），凭 ArkWeb cookie store + SAPISIDHASH。
// ---------------------------------------------------------------------------

/** SHA-1 摘要 → 小写十六进制（SAPISIDHASH 计算）。 */
function sha1Hex(input: string): string {
  const md = cryptoFramework.createMd('SHA1');
  const bytes = new util.TextEncoder().encodeInto(input);
  md.updateSync({ data: bytes });
  const digest = md.digestSync();
  let hex = '';
  for (const byte of digest.data) {
    hex += byte < 16 ? '0' + byte.toString(16) : byte.toString(16);
  }
  return hex;
}

/**
 * M2：从 ArkWeb 全局 cookie store 取 youtube.com 登录 cookie，现算 SAPISIDHASH。
 * 未登录（无 SAPISID/__Secure-3PAPISID）返回 undefined，调用方走 Web 兜底。
 */
export function loadInnertubeSession(): InnertubeSession | undefined {
  try {
    const cookie = webview.WebCookieManager.fetchCookieSync('https://www.youtube.com');
    if (cookie.length === 0) {
      return undefined;
    }
    const match = cookie.match(/(?:^|;\s*)(?:SAPISID|__Secure-3PAPISID)=([^;]+)/);
    if (!match || match.length < 2) {
      hilog.info(0x0, TAG, 'no sapisid cookie, anonymous session');
      return undefined;
    }
    const seconds = Math.floor(Date.now() / 1000).toString();
    // SAPISIDHASH 格式：<seconds>_<sha1(seconds + ' ' + sid + ' ' + origin)>，缺秒戳前缀会被 400。
    const authorization = 'SAPISIDHASH ' + seconds + '_' +
      sha1Hex(seconds + ' ' + match[1] + ' https://www.youtube.com');
    const session: InnertubeSession = { cookie: cookie, authorization: authorization };
    return session;
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'load session failed: %{public}s', err.message ?? String(error));
    return undefined;
  }
}

interface WriteRequestBody {
  context: NextContext;
  createCommentParams?: string;
  createReplyParams?: string;
  commentText?: string;
  actions?: string[];
}

/** 登录态 POST /youtubei/v1/<path>（仅 www.youtube.com，cookie 域绑定）；HTTP 200 即成功。 */
async function postAuthorizedText(session: InnertubeSession, path: string, payload: string): Promise<boolean> {
  // 写操作同样中继优先：设备原生 http 对 youtubei 一律 400，页面内 fetch 正常。
  if (nextRelay) {
    try {
      await nextRelay.postInnertube(path, payload, session);
      hilog.info(0x0, TAG, 'write %{public}s via relay ok', path);
      return true;
    } catch (relayError) {
      const relayErr = relayError as BusinessError;
      hilog.warn(0x0, TAG, 'write %{public}s relay fail, fallback native: %{public}s',
        path, relayErr.message ?? String(relayError));
    }
  }
  const url = 'https://www.youtube.com/youtubei/v1/' + path + '?key=' + WEB_KEY + '&prettyPrint=false';
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'User-Agent': DESKTOP_UA,
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      'Cookie': session.cookie,
      'Authorization': session.authorization,
      'Origin': 'https://www.youtube.com',
      'X-Youtube-Client-Name': '1',
      'X-Youtube-Client-Version': WEB_CLIENT_VERSION
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      extraData: payload,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 8000,
      readTimeout: 15000
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const response = await client.request(url, options).catch((error: BusinessError) => Promise.reject(error));
    if (response.responseCode !== 200) {
      const body = typeof response.result === 'string' ? response.result.substring(0, 160) : '';
      hilog.warn(0x0, TAG, 'write %{public}s http %{public}d %{public}s', path, response.responseCode, body);
      return false;
    }
    return true;
  } catch (error) {
    const err = error as BusinessError;
    hilog.warn(0x0, TAG, 'write %{public}s failed: %{public}s', path, err.message ?? String(error));
    return false;
  } finally {
    client.destroy();
  }
}

function buildWriteContext(hl: string, gl: string): NextContext {
  const context: NextContext = {
    client: buildNextClientContext(hl, gl)
  };
  return context;
}

/** M2：发表顶层评论（createCommentParams 来自评论 header 的 createRenderer）。 */
export async function nativeCreateComment(session: InnertubeSession, createCommentParams: string,
  commentText: string, hl: string, gl: string): Promise<boolean> {
  const body: WriteRequestBody = {
    context: buildWriteContext(hl, gl),
    createCommentParams: createCommentParams,
    commentText: commentText
  };
  return await postAuthorizedText(session, 'comment/create_comment', JSON.stringify(body));
}

/** M2：发表回复（createReplyParams 来自目标评论 toolbarSurface 的 replyCommand）。 */
export async function nativeCreateCommentReply(session: InnertubeSession, createReplyParams: string,
  commentText: string, hl: string, gl: string): Promise<boolean> {
  const body: WriteRequestBody = {
    context: buildWriteContext(hl, gl),
    createReplyParams: createReplyParams,
    commentText: commentText
  };
  return await postAuthorizedText(session, 'comment/create_comment_reply', JSON.stringify(body));
}

/** M2：点赞/点踩四态（action 参数来自 toolbarSurface 的对应 command，原样中继）。 */
export async function nativePerformCommentAction(session: InnertubeSession, action: string,
  hl: string, gl: string): Promise<boolean> {
  const actions: string[] = [action];
  const body: WriteRequestBody = {
    context: buildWriteContext(hl, gl),
    actions: actions
  };
  return await postAuthorizedText(session, 'comment/perform_comment_action', JSON.stringify(body));
}
