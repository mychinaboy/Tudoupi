import { HomeCard } from '../feed/HomeSnapshot';
import { SUB_API, SUB_PRESS, SUB_STATE } from '../feed/SubscribeScript';

export interface WebComment {
  id: string;
  avatar: string;
  repliesLabel: string;
  liked: boolean;
  disliked: boolean;
  author: string;
  message: string;
  date: string;
  likes: string;
}

export interface RelatedVideo extends HomeCard {}

export interface WatchDetails {
  title: string;
  channel: string;
  channelAvatar: string;
  channelPath: string;
  /** UP 主订阅数文案（如 "21.5m subscribers"），空串 = 未知。 */
  subscriberCount: string;
  description: string;
  subscribed: boolean;
  disliked: boolean;
  liveChat: boolean;
  related: RelatedVideo[];
  views: string;
  likes: string;
  liked: boolean;
  videoAspect: number;
  commentCount: string;
  commentNotice: string;
  comments: WebComment[];
  storyboard: string;
}

const WATCH_DOM = `
(() => {
  const videoId = VIDEO_ID;
  if (location.origin !== 'https://www.youtube.com' || location.pathname !== '/watch'
      || new URLSearchParams(location.search).get('v') !== videoId) return '';
  const label = (node, limit = 240) => (node?.innerText || node?.textContent || '').trim().slice(0, limit);
  const visibleButton = selector => {
    const buttons = [...document.querySelectorAll(selector)];
    return buttons.find(button => button.getBoundingClientRect().width > 0) || buttons[0];
  };
  const like = visibleButton('ytd-watch-metadata #top-level-buttons-computed like-button-view-model button')
    || visibleButton('ytd-watch-metadata like-button-view-model button');
  const dislike = visibleButton('ytd-watch-metadata #top-level-buttons-computed dislike-button-view-model button')
    || visibleButton('ytd-watch-metadata dislike-button-view-model button');
  const subscribe = document.querySelector('ytd-watch-metadata ytd-subscribe-button-renderer');
  const subscribeButton = subscribe?.querySelector('button, [role="button"]');
  const subscribed = subscribe?.hasAttribute('subscribed') || Boolean(subscribe?.querySelector('[subscribed]'));
  const avatar = image => {
    const src = image?.currentSrc || image?.src || '';
    return ['https://yt3.googleusercontent.com/', 'https://yt3.ggpht.com/'].some(prefix => src.startsWith(prefix)) ? src : '';
  };
  const signedIn = window.ytcfg?.get?.('LOGGED_IN') === true;
  COMMENT_TOOLS
  SUB_TOOLS
  ACTION
})();
`;

const COMMENT_TOOLS = `
  const commentId = row => {
    const link = row?.querySelector('#published-time-text a')?.href;
    return row?.data?.commentId || (link ? new URL(link).searchParams.get('lc') : '') || '';
  };
  const rootComment = thread => thread.querySelector('#comment, ytd-comment-view-model, ytd-comment-renderer');
  const repliesFor = thread => thread.querySelector('ytd-comment-replies-renderer');
  const replyButton = replies => replies?.querySelector('#more-replies button, #more-replies-sub-thread button');
  const readComment = (row, replies) => ({
    id: commentId(row),
    author: label(row?.querySelector('#author-text')),
    avatar: avatar(row?.querySelector('#author-thumbnail img, #author-avatar img')),
    message: label(row?.querySelector('#content-text'), 4500),
    date: label(row?.querySelector('#published-time-text')),
    likes: label(row?.querySelector('#vote-count-middle')),
    liked: row?.querySelector('#like-button button')?.getAttribute('aria-pressed') === 'true',
    disliked: row?.querySelector('#dislike-button button')?.getAttribute('aria-pressed') === 'true',
    repliesLabel: label(replyButton(replies))
  });
  const readRows = (rows, threads) => {
    const seen = new Set();
    const data = [];
    for (const row of rows) {
      const comment = readComment(threads ? rootComment(row) : row, threads ? repliesFor(row) : undefined);
      if (!comment.id || !comment.message || seen.has(comment.id)) continue;
      seen.add(comment.id);
      data.push(comment);
    }
    return data;
  };
`;

function watchScript(id: string, action: string, subTools: string = ''): string {
  const encoded = JSON.stringify(id);
  return WATCH_DOM.replace('VIDEO_ID', () => encoded).replace('COMMENT_TOOLS', () => COMMENT_TOOLS)
    .replace('SUB_TOOLS', () => subTools).replace('ACTION', () => action);
}

export function readWatchDetails(id: string): string {
  return watchScript(id, `
    const comments = document.querySelector('ytd-watch-flexy ytd-comments#comments');
    const title = label(document.querySelector('ytd-watch-metadata #title h1'))
      || document.querySelector('meta[property="og:title"]')?.content || '';
    const related = [];
    const seen = new Set([videoId]);
    for (const card of document.querySelectorAll('ytd-watch-next-secondary-results-renderer yt-lockup-view-model, '
        + 'ytd-watch-next-secondary-results-renderer ytd-compact-video-renderer')) {
      const link = card.querySelector('a[href^="/watch?"]');
      const id = link && new URL(link.href, location.href).searchParams.get('v');
      const name = label(card.querySelector('.ytLockupMetadataViewModelTitle, #video-title'));
      if (!/^[A-Za-z0-9_-]{11}$/.test(id || '') || !name || seen.has(id)) continue;
      const author = label(card.querySelector('#channel-name, .ytContentMetadataViewModelMetadataText a, '
        + '.ytContentMetadataViewModelMetadataText'));
      const poster = card.querySelector('img[src*="i.ytimg.com/"]');
      const image = poster?.currentSrc || poster?.src || '';
      const fields = [...card.querySelectorAll('.ytContentMetadataViewModelMetadataText, #metadata-line span')];
      const stats = label(fields.find(field => /观看|觀看|views?/i.test(label(field))));
      const duration = label(card.querySelector('yt-thumbnail-overlay-time-status-renderer, .ytThumbnailOverlayBadgeViewModelBadge'), 22);
      related.push({ id, title: name, author, avatar: avatar(card.querySelector('yt-avatar-shape img, #avatar img')),
        stats, image: image.startsWith('https://i.ytimg.com/') ? image : 'https://i.ytimg.com/vi/' + id + '/mqdefault.jpg',
        duration, shorts: false });
      seen.add(id);
      if (related.length >= 12) break;
    }
    const video = document.querySelector('ytd-watch-flexy #movie_player video');
    const count = text => text?.match(/[0-9]+(?:[.,，][0-9]+)*(?:\\s*[万萬亿億KMB])?/i)?.[0] || '';
    const commentCount = label(comments?.querySelector('ytd-comments-header-renderer #count')) ||
      label(document.querySelector('ytd-comments-entry-point-header-renderer #comment-count, ' +
        'ytd-comments-entry-point-header-renderer #count'));
    const owner = document.querySelector('ytd-watch-metadata ytd-video-owner-renderer');
    const secondaryRow = window.ytInitialData?.contents?.twoColumnWatchNextResults?.results?.results?.contents
      ?.find(row => row?.videoSecondaryInfoRenderer)?.videoSecondaryInfoRenderer;
    const initialOwner = secondaryRow?.owner?.videoOwnerRenderer;
    const textOf = node => node?.simpleText
      || (node?.runs || []).map(run => run?.text || '').join('')
      || node?.accessibility?.accessibilityData?.label || '';
    let subscriberCount = textOf(initialOwner?.subscriberCountText);
    if (!subscriberCount) {
      // 合作视频：订阅数在频道切换 dialog 的首个条目副标题（"@handle • 21.5m subscribers"，含 bidi 控制符）。
      const dialogSubtitle = (initialOwner?.navigationEndpoint?.showDialogCommand?.panelLoadingStrategy
        ?.inlineContent?.dialogViewModel?.customContent?.listViewModel?.listItems || [])
        .map(item => item?.listItemViewModel?.subtitle?.content || '').find(Boolean) || '';
      const clean = dialogSubtitle.replace(/[\\u200e\\u200f\\u2066-\\u2069]/g, '');
      const part = clean.split(/[•·]/).map(piece => piece.trim())
        .find(piece => /[0-9]/.test(piece) && !piece.startsWith('@') && /subscri|订阅|訂閱/i.test(piece));
      if (part) subscriberCount = part;
    }
    // ytInitialData 里的订阅按钮态由服务端按登录态渲染，先于 DOM 水合即可读，已订阅免等按钮出现。
    const serverSubscribed = secondaryRow?.subscribeButton?.subscribeButtonRenderer?.subscribed;
    const publishedAvatar = [...(initialOwner?.thumbnail?.thumbnails || [])]
      .reverse().map(thumb => avatar({src: thumb.url})).find(Boolean) || '';
    const ownerLink = owner?.querySelector('#channel-name a, a[href^="/@"], a[href^="/channel/"]')?.href;
    const ownerPath = ownerLink ? new URL(ownerLink, location.href).pathname :
      initialOwner?.navigationEndpoint?.browseEndpoint?.canonicalBaseUrl ||
      (initialOwner?.navigationEndpoint?.browseEndpoint?.browseId
        ? '/channel/' + initialOwner.navigationEndpoint.browseEndpoint.browseId : '') ||
      (window.ytInitialPlayerResponse?.videoDetails?.channelId
        ? '/channel/' + window.ytInitialPlayerResponse.videoDetails.channelId : '');
    const ownerImage = [...(owner?.querySelectorAll('img') || [])].map(avatar).find(Boolean) || publishedAvatar;
    return JSON.stringify({
      title,
      storyboard: window.ytInitialPlayerResponse?.storyboards?.playerStoryboardSpecRenderer?.spec || '',
      videoAspect: video?.videoWidth && video?.videoHeight ? video.videoWidth / video.videoHeight : 0,
      related,
      channelAvatar: ownerImage,
      channelPath: ownerPath,
      subscriberCount: subscriberCount,
      subscribed: typeof serverSubscribed === 'boolean' ? serverSubscribed : Boolean(subscribed),
      description: label(document.querySelector('ytd-watch-metadata #description-inline-expander #expanded '
        + 'yt-attributed-string, ytd-watch-metadata #description-inline-expander #description, '
        + 'ytd-watch-metadata #description-inline-expander #snippet yt-attributed-string'), 6000)
        || (window.ytInitialPlayerResponse?.videoDetails?.shortDescription || '').slice(0, 6000),
      disliked: dislike?.getAttribute('aria-pressed') === 'true',
      liveChat: Boolean(document.querySelector('ytd-live-chat-frame:not([hidden])')),
      channel: label(document.querySelector('ytd-watch-metadata ytd-video-owner-renderer #channel-name')),
      views: label(document.querySelector('ytd-watch-metadata ytd-watch-info-text'))
        || label(document.querySelector('ytd-watch-info-text, yt-watch-info-text'))
        || (window.ytInitialData?.contents?.twoColumnWatchNextResults?.results?.results?.contents || [])
          .map(row => row?.videoPrimaryInfoRenderer?.viewCount?.videoViewCountRenderer?.viewCount?.simpleText)
          .find(Boolean)
        || (window.ytInitialPlayerResponse?.videoDetails?.viewCount
          ? Number(window.ytInitialPlayerResponse.videoDetails.viewCount).toLocaleString() : ''),
      likes: count(label(like)) || count(like?.getAttribute('aria-label')),
      liked: like?.getAttribute('aria-pressed') === 'true',
      commentCount: count(commentCount) ? commentCount : '',
      commentNotice: label(comments?.querySelector('ytd-message-renderer #message, ytd-message-renderer #text')),
      comments: readRows(comments?.querySelectorAll('ytd-comment-thread-renderer') || [], true).slice(0, 1)
    });
  `);
}

export function requestWatchComments(id: string): string {
  return watchScript(id, `
    const comments = document.querySelector('ytd-watch-flexy ytd-comments#comments');
    if (!comments) return false;
    comments.scrollIntoView({ block: 'start' });
    return true;
  `);
}

/**
 * 评论区加载失败时的现场取证脚本：页面 URL/readyState、评论容器与 header 是否存在、
 * 已渲染 thread 数、占位提示文案、评论数、登录态。ArkTS 侧在评论区空结果放弃时
 * 执行并写日志，用于区分"页面未就绪/不在 watch URL"、"评论区 DOM 结构变更"、
 * "未登录/被移除"等失败原因。空串返回 = 页面不在目标 watch URL（watchScript 守卫）。
 */
export function readCommentsDiag(id: string): string {
  return watchScript(id, `
    const comments = document.querySelector('ytd-watch-flexy ytd-comments#comments');
    const header = comments?.querySelector('ytd-comments-header-renderer');
    return JSON.stringify({
      url: location.pathname + location.search,
      readyState: document.readyState,
      hasComments: Boolean(comments),
      hasHeader: Boolean(header),
      threads: (comments?.querySelectorAll('ytd-comment-thread-renderer').length || 0),
      pageThreads: (document.querySelectorAll('ytd-comment-thread-renderer').length || 0),
      notice: label(comments?.querySelector('ytd-message-renderer #message, ytd-message-renderer #text'), 80),
      count: label(header?.querySelector('#count'), 30)
        || label(document.querySelector('ytd-comments-entry-point-header-renderer #comment-count, '
          + 'ytd-comments-entry-point-header-renderer #count'), 30),
      signedIn: window.ytcfg?.get?.('LOGGED_IN') === true
    });
  `);
}

export interface WatchCommentsPage {
  comments: WebComment[];
  hasMore: boolean;
  /** 去 web M1：原生 Innertube 评论 continuation 的下一页 token（Web 流不写此字段）。 */
  nextToken?: string;
}

export function readWatchComments(id: string, limit: number, requestMore: boolean): string {
  return watchScript(id, `
    const comments = document.querySelector('ytd-watch-flexy ytd-comments#comments');
    if (!comments) return '';
    const section = comments.querySelector('ytd-item-section-renderer#sections');
    const next = section?.querySelector('#contents > ytd-continuation-item-renderer');
    const rows = [...(section || comments).querySelectorAll('ytd-comment-thread-renderer')];
    const parsed = readRows(rows, true);
    const hasMore = parsed.length > ${limit} || Boolean(next);
    if (${requestMore} && parsed.length < ${limit}) {
      if (next) next.scrollIntoView({ block: 'center' });
      else if (!parsed.length) comments.scrollIntoView({ block: 'start' });
    }
    return JSON.stringify({ comments: parsed.slice(0, ${limit}), hasMore });
  `);
}

export function readWatchReplies(id: string, parent: WebComment, limit: number, requestMore: boolean): string {
  return watchScript(id, `
    const thread = [...document.querySelectorAll('ytd-comments#comments ytd-comment-thread-renderer')]
      .find(row => commentId(rootComment(row)) === ${JSON.stringify(parent.id)});
    const replies = thread && repliesFor(thread);
    if (!replies) return '';
    const nodes = replies.querySelectorAll('ytd-comment-view-model, ytd-comment-renderer');
    const parsed = readRows(nodes, false);
    const next = [...replies.querySelectorAll('ytd-continuation-item-renderer')]
      .find(item => item.getClientRects().length && (item.data?.continuationEndpoint || item.querySelector('button')));
    const labelText = ${JSON.stringify(parent.repliesLabel)}.replace(/[,.，]/g, '');
    const advertised = /^[^0-9]*([0-9]+)[^0-9]*$/.exec(labelText);
    const total = advertised ? Number(advertised[1]) : 0;
    if (${requestMore} && parsed.length < ${limit}) {
      if (next && (!total || parsed.length < total)) {
        next.scrollIntoView({ block: 'center' });
        next.querySelector('button')?.click();
      } else if (!parsed.length) {
        (replyButton(replies) || replies.querySelector('#more-replies-sub-thread button'))?.click();
      }
    }
    return JSON.stringify({ comments: parsed.slice(0, ${limit}),
      hasMore: !parsed.length || parsed.length > ${limit} || Boolean(next && (!total || parsed.length < total)) });
  `);
}

export function decodeWatchComments(result: string): WatchCommentsPage | undefined {
  try {
    const text = result.startsWith('"') ? JSON.parse(result) as string : result;
    return text ? JSON.parse(text) as WatchCommentsPage : undefined;
  } catch (_) {
    return undefined;
  }
}

export function watchCommentAction(id: string, commentIdValue: string, action: string): string {
  return watchScript(id, `
    if (!signedIn) return 'sign-in';
    const row = [...document.querySelectorAll('ytd-comments#comments ytd-comment-view-model, '
      + 'ytd-comments#comments ytd-comment-renderer')].find(item => commentId(item) === ${JSON.stringify(commentIdValue)});
    const button = row?.querySelector(${JSON.stringify(action === 'like' ? '#like-button button' : '#dislike-button button')});
    if (!button || button.disabled) return 'unavailable';
    button.click();
    return 'sent';
  `);
}

/**
 * 评论区代发回复（kick 脚本，结果写入 window.watchReplyResult）。
 * runJavaScriptExt 不等待脚本返回的 Promise，因此脚本立即返回 'kicked'，
 * 结果通过 window 变量中转由 ArkTS 侧轮询读取。
 * 文本注入优先用合成 paste 事件（隐藏 WebView 无焦点时 execCommand 不可靠），
 * 失败再回退 execCommand / textContent；编辑器定位在目标评论所在 thread 内，
 * 避免误取评论区其他已打开的编辑框。
 */
export function postWatchReply(id: string, commentIdValue: string, message: string): string {
  return watchScript(id, `
    const token = 'watchReplyResult';
    window[token] = '';
    const seq = window.appReplySeq = (window.appReplySeq || 0) + 1;
    const guard = value => { if (window.appReplySeq === seq) window[token] = value; };
    if (!signedIn) { guard('sign-in'); return 'kicked'; }
    const thread = [...document.querySelectorAll('ytd-comments#comments ytd-comment-thread-renderer')]
      .find(item => { const root = rootComment(item); return root && commentId(root) === ${JSON.stringify(commentIdValue)}; });
    if (!thread) { guard('unavailable'); return 'kicked'; }
    const row = rootComment(thread) || thread;
    const editor = () => thread.querySelector('#reply-dialog [contenteditable="true"], '
      + 'ytd-commentbox [contenteditable="true"]');
    if (!editor()) {
      row.querySelector('#reply-button-end button, #reply-button button')?.click();
    }
    setTimeout(() => {
        if (window.appReplySeq !== seq) return;
        const input = editor();
        if (!input) { guard('unavailable'); return; }
        const text = ${JSON.stringify(message)};
        const read = () => (input.innerText || input.textContent || '').trim();
        try {
          input.focus();
          const data = new DataTransfer();
          data.setData('text/plain', text);
          input.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }));
        } catch (_) {}
        setTimeout(() => {
          if (window.appReplySeq !== seq) return;
          if (read() !== text) {
            try {
              input.focus();
              const selection = getSelection();
              selection?.selectAllChildren(input);
              try {
                if (!document.execCommand('insertText', false, text)) {
                  input.textContent = text;
                }
              } catch (_) {
                input.textContent = text;
              }
              input.dispatchEvent(new InputEvent('input', { bubbles: true, cancelable: false,
                inputType: 'insertText', data: text }));
            } catch (_) {}
          }
          setTimeout(() => {
            if (window.appReplySeq !== seq) return;
            const button = thread.querySelector('#reply-dialog #submit-button button, '
              + 'ytd-commentbox #submit-button button');
            if (!button || button.disabled || button.getAttribute('aria-disabled') === 'true') {
              guard('unavailable');
              return;
            }
            button.click();
            guard('sent');
          }, 250);
        }, 250);
      }, 300);
    return 'kicked';
  `);
}

/**
 * 评论区顶层代发评论（kick 脚本，结果写入 window.watchCommentResult）。
 * 先点开 ytd-comments-header-renderer 内的 simplebox 占位框，再注入文本并点发送；
 * 编辑器定位限定在 header 内，避免误取某条评论的回复框。
 */
export function postWatchComment(id: string, message: string): string {
  return watchScript(id, `
    const token = 'watchCommentResult';
    window[token] = '';
    const seq = window.appCommentSeq = (window.appCommentSeq || 0) + 1;
    const guard = value => { if (window.appCommentSeq === seq) window[token] = value; };
    if (!signedIn) { guard('sign-in'); return 'kicked'; }
    const comments = document.querySelector('ytd-watch-flexy ytd-comments#comments');
    const header = comments && comments.querySelector('ytd-comments-header-renderer');
    if (!header) { guard('unavailable'); return 'kicked'; }
    const editor = () => header.querySelector('ytd-commentbox [contenteditable="true"], '
      + '#comment-dialog [contenteditable="true"]');
    if (!editor()) {
      const opener = header.querySelector('ytd-comment-simplebox-renderer, ytd-commentbox-renderer, '
        + 'ytd-create-comment-renderer');
      if (!opener) { guard('unavailable'); return 'kicked'; }
      (opener.querySelector('#simplebox-button, #placeholder-area, [role="button"]') || opener).click();
    }
    setTimeout(() => {
        if (window.appCommentSeq !== seq) return;
        const input = editor();
        if (!input) { guard('unavailable'); return; }
        const text = ${JSON.stringify(message)};
        const read = () => (input.innerText || input.textContent || '').trim();
        try {
          input.focus();
          const data = new DataTransfer();
          data.setData('text/plain', text);
          input.dispatchEvent(new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true }));
        } catch (_) {}
        setTimeout(() => {
          if (window.appCommentSeq !== seq) return;
          if (read() !== text) {
            try {
              input.focus();
              const selection = getSelection();
              selection?.selectAllChildren(input);
              try {
                if (!document.execCommand('insertText', false, text)) {
                  input.textContent = text;
                }
              } catch (_) {
                input.textContent = text;
              }
              input.dispatchEvent(new InputEvent('input', { bubbles: true, cancelable: false,
                inputType: 'insertText', data: text }));
            } catch (_) {}
          }
          setTimeout(() => {
            if (window.appCommentSeq !== seq) return;
            const button = header.querySelector('ytd-commentbox #submit-button button, '
              + '#comment-dialog #submit-button button, #submit-button button');
            if (!button || button.disabled || button.getAttribute('aria-disabled') === 'true') {
              guard('unavailable');
              return;
            }
            button.click();
            guard('sent');
          }, 250);
        }, 250);
      }, 300);
    return 'kicked';
  `);
}

export function toggleWatchAction(id: string, action: string): string {
  const target = action === 'subscribe' ? 'subscribeButton' : (action === 'dislike' ? 'dislike' : 'like');
  return watchScript(id, `
    if (!signedIn) return 'sign-in';
    const target = ${target};
    if (!target || target.disabled || (${target === 'subscribeButton'} && subscribed)) return 'unavailable';
    target.click();
    return 'sent';
  `);
}

/** 观看页订阅双向切换：先 DOM 按压（含完整指针事件序列），失败后降级 Innertube API，与频道页同一套方案。 */
export function toggleWatchSubscribe(id: string, subscribe: boolean): string {
  return watchScript(id, `
    if (!signedIn) return 'sign-in';
    const wantSub = ${String(subscribe)};
    const statusKey = '__tdSubStatus';
    if (window[statusKey] === 'ok') { window[statusKey] = ''; window.__tdDomStale = 1; return 'api-ok'; }
    if (window[statusKey] === 'pending') return 'api-pending';
    window.__tdSubTries = (window.__tdSubTries || 0) + 1;
    if (String(window[statusKey] || '').indexOf('error') === 0 && window.__tdSubTries >= 5) return 'api-error:dead';
    if (window.__tdSubTries <= 2 && !window.__tdDomStale) {
      const current = Boolean(subscribed) || isSubscribed() === true;
      if (current === wantSub) return wantSub ? 'already-subscribed' : 'not-subscribed';
      const host = document.querySelector('ytd-watch-metadata ytd-subscribe-button-renderer, '
        + 'ytd-watch-metadata yt-subscribe-button-view-model, ytd-watch-metadata .ytSubscribeButtonViewModelHost')
        || subHost();
      if (!host) return 'no-button';
      press(host.querySelector('button') || host);
      return 'clicked';
    }
    return tdApi(wantSub ? 'subscribe' : 'unsubscribe', statusKey);
  `, SUB_PRESS + SUB_STATE + SUB_API);
}

/**
 * 读取观看数文案（同步脚本，runJavaScript 直接返回原始字符串）：
 * 热门普通视频为“N人正在观看”（并发徽标），普通为“N次观看 · 日期”；
 * 与 readWatchDetails 的 views 抓取同选择器链，供“正在观看”徽标 30s 轮询复用。
 */
export function readWatchViewsText(): string {
  return `(() => {
  const label = (node, limit = 240) => (node?.innerText || node?.textContent || '').trim().slice(0, limit);
  return label(document.querySelector('ytd-watch-metadata ytd-watch-info-text'))
    || label(document.querySelector('ytd-watch-info-text, yt-watch-info-text'))
    || (window.ytInitialData?.contents?.twoColumnWatchNextResults?.results?.results?.contents || [])
      .map(row => row?.videoPrimaryInfoRenderer?.viewCount?.videoViewCountRenderer?.viewCount?.simpleText)
      .find(Boolean)
    || '';
})()`;
}

export function decodeWatchDetails(result: string): WatchDetails | undefined {
  try {
    const text = result.startsWith('"') ? JSON.parse(result) as string : result;
    return text ? JSON.parse(text) as WatchDetails : undefined;
  } catch (_) {
    return undefined;
  }
}
