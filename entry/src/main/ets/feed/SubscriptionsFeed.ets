import { HomeCard } from './HomeSnapshot';
import { BrowseLink } from './NativeBrowseData';

/**
 * 订阅页首屏加速：在隐藏 WebView 的页面上下文内直接 fetch Innertube browse API
 * （FEsubscriptions 视频流 + FEchannels 头像行，含频道分页），不等待 DOM 渲染完成；
 * 结果经 window 全局中转，原生侧轮询取回精简 JSON。失败时由调用方回落 DOM 抓取。
 */

export interface FastSubsPayload {
  cards: HomeCard[];
  guide: BrowseLink[];
  token: string;
  signedIn: boolean;
  via?: string;
  dbgSubs?: string;
  dbgChan?: string;
}

export interface FastSubsPage {
  cards: HomeCard[];
  token: string;
}

/** 注入脚本共享片段：深度遍历响应 JSON，收集各 renderer、构建精简卡片/头像行数据。 */
const FAST_SUBS_HELPERS: string = `
  const walk = (node, visit, depth) => {
    if (!node || typeof node !== 'object' || depth > 20) return;
    if (Array.isArray(node)) {
      for (const item of node) walk(item, visit, depth + 1);
      return;
    }
    visit(node);
    for (const key of Object.keys(node)) walk(node[key], visit, depth + 1);
  };
  const collect = (root, keys) => {
    const found = [];
    walk(root, node => {
      for (const key of keys) if (node[key]) found.push(node[key]);
    }, 0);
    return found;
  };
  const runs = node => {
    if (!node) return '';
    if (typeof node === 'string') return node;
    if (node.runs) return node.runs.map(item => item.text || '').join('');
    return node.simpleText || node.content || '';
  };
  const imageUrl = list => {
    let url = '';
    for (const item of (list || [])) url = item && item.url ? item.url : url;
    if (!url) return '';
    if (url.indexOf('//') === 0) return 'https:' + url;
    return url.indexOf('http') === 0 ? url : '';
  };
  const lockupSources = item => {
    const holders = [item.thumbnail, item.contentImage];
    for (const holder of holders) {
      const host = holder ? (holder.content || holder) : null;
      const view = host ? host.thumbnailViewModel : null;
      if (view && view.image && view.image.sources) return view.image.sources;
    }
    return null;
  };
  const lockupDuration = item => {
    const holders = [item.thumbnail, item.contentImage];
    for (const holder of holders) {
      const host = holder ? (holder.content || holder) : null;
      const view = host ? host.thumbnailViewModel : null;
      for (const overlay of ((view && view.overlays) || [])) {
        const badge = (overlay.thumbnailOverlayBadgeViewModel
          ? overlay.thumbnailOverlayBadgeViewModel.thumbnailBadgeViewModel : null)
          || (((overlay.thumbnailBottomOverlayViewModel || {}).badges) || [])
            .map(entry => entry && entry.thumbnailBadgeViewModel).filter(Boolean)[0]
          || null;
        const value = badge && badge.text ? runs(badge.text) : '';
        if (value) return value;
      }
    }
    return '';
  };
  const buildCard = item => {
    if (!item) return null;
    if (item.videoId) {
      const title = runs(item.title) || runs(item.headline);
      if (!title || !/^[A-Za-z0-9_-]{11}$/.test(item.videoId)) return null;
      const stats = [runs(item.viewCountText), runs(item.publishedTimeText)].filter(Boolean).join(' · ');
      return { id: item.videoId, title: title.slice(0, 230),
        author: runs(item.ownerText || item.longBylineText || item.shortBylineText).slice(0, 100),
        avatar: '', stats: stats.slice(0, 100),
        image: imageUrl(item.thumbnail ? item.thumbnail.thumbnails : null),
        duration: runs(item.lengthText).slice(0, 22), shorts: false };
    }
    if (item.entityId) {
      const id = String(item.entityId).replace('shorts-shelf-item-', '');
      if (!/^[A-Za-z0-9_-]{11}$/.test(id)) return null;
      const overlay = item.overlayMetadata || {};
      const views = (overlay.secondaryText && overlay.secondaryText.content) || item.accessibilityText || '';
      return { id: id, title: ((overlay.primaryText && overlay.primaryText.content) || 'Shorts').slice(0, 230),
        author: '', avatar: '', stats: String(views).slice(0, 100),
        image: imageUrl(item.thumbnail ? item.thumbnail.sources : null), duration: '', shorts: true };
    }
    if (item.contentId) {
      const type = String(item.contentType || '');
      if ((type.indexOf('VIDEO') < 0 && type.indexOf('SHORTS') < 0) ||
        !/^[A-Za-z0-9_-]{11}$/.test(item.contentId)) return null;
      const meta = (item.metadata || {}).lockupMetadataViewModel || {};
      const title = (meta.title || {}).content || '';
      if (!title) return null;
      const parts = [];
      const rows = (((meta.metadata || {}).contentMetadataViewModel || {}).metadataRows) || [];
      for (const row of rows) {
        for (const part of (row.metadataParts || [])) {
          const text = (part.text || {}).content || '';
          if (text) parts.push(text);
        }
      }
      const author = parts.length ? parts[0] : '';
      let stats = parts.slice(1).join(' · ');
      if (/^[\\d.,]+\\s*[kKmMbB]?$/.test(author.trim())) {
        stats = (author + (stats ? ' · ' + stats : '')).slice(0, 100);
      }
      return { id: item.contentId, title: title.slice(0, 230),
        author: author && !/^[\\d.,]+\\s*[kKmMbB]?$/.test(author.trim()) ? author.slice(0, 100) : '',
        avatar: '', stats: stats.slice(0, 100), image: imageUrl(lockupSources(item)),
        duration: lockupDuration(item).slice(0, 22), shorts: type.indexOf('SHORTS') >= 0 };
    }
    return null;
  };
  const buildGuide = item => {
    if (!item) return null;
    if (item.contentId) {
      const meta = (item.metadata || {}).lockupMetadataViewModel || {};
      const title = (meta.title || {}).content || '';
      if (!title) return null;
      const command = (((item.rendererContext || {}).commandContext || {}).onTap || {}).innertubeCommand || {};
      const endpoint = command.browseEndpoint || {};
      const base = endpoint.canonicalBaseUrl || '';
      const id = endpoint.browseId || item.contentId || '';
      const path = /^\\/(?:@|channel\\/|c\\/|user\\/)/.test(base) ? base
        : (/^UC[\\w-]+$/.test(id) ? '/channel/' + id : '');
      if (!path) return null;
      return { title: title.slice(0, 60), path: path, avatar: imageUrl(lockupSources(item)) };
    }
    const title = runs(item.title);
    if (!title) return null;
    const endpoint = (item.navigationEndpoint || {}).browseEndpoint || {};
    const base = endpoint.canonicalBaseUrl || '';
    const path = /^\\/(?:@|channel\\/|c\\/|user\\/)/.test(base) ? base
      : (item.channelId ? '/channel/' + item.channelId : '');
    if (!path) return null;
    return { title: title.slice(0, 60), path: path,
      avatar: imageUrl(item.thumbnail ? item.thumbnail.thumbnails : null) };
  };
  const signature = data => {
    if (!data) return 'null';
    if (data.error) return 'err:' + String(data.error.code || data.error.message || 'unknown').slice(0, 60);
    const names = new Set();
    walk(data, node => {
      for (const key of Object.keys(node)) {
        if (/(Renderer|ViewModel)$/.test(key)) names.add(key);
      }
    }, 0);
    const list = Array.from(names).sort();
    return list.slice(0, 30).join(',');
  };
  const cardsOf = data => {
    const cards = [];
    const seen = new Set();
    for (const item of collect(data, ['videoRenderer', 'gridVideoRenderer', 'reelItemRenderer', 'shortsLockupViewModel', 'lockupViewModel'])) {
      const card = buildCard(item);
      if (!card || seen.has(card.id)) continue;
      seen.add(card.id);
      cards.push(card);
    }
    return cards;
  };
  const tailToken = data => {
    const items = collect(data, ['continuationItemRenderer']);
    const tail = items.length ? items[items.length - 1] : null;
    return tail && tail.continuationEndpoint && tail.continuationEndpoint.continuationCommand
      ? (tail.continuationEndpoint.continuationCommand.token || '') : '';
  };
`;

/**
 * 首屏拉取：并行请求 FEsubscriptions（视频流+continuation token）与 FEchannels（头像行，
 * 最多 8 页/300 个频道），两者就绪后写入 window.__tdFastResult 并置 __tdFastSubs='done'。
 * 返回值：'no-cfg'（ytcfg 未就绪/页面未到位，可重试）、'pending'、'error:*'（回落 DOM）、精简 JSON。
 */
export const FETCH_SUBSCRIPTIONS_FEED: string = `
(() => {
  if (!['www.youtube.com', 'm.youtube.com'].includes(location.hostname)) return 'no-cfg';
  if (location.pathname.indexOf('/feed/subscriptions') !== 0) return 'no-cfg';
  const cfg = window.ytcfg;
  if (!cfg || !cfg.get || !cfg.get('INNERTUBE_CONTEXT') || !cfg.get('INNERTUBE_API_KEY')) return 'no-cfg';
  const state = window.__tdFastSubs || '';
  if (state === 'done') return window.__tdFastResult;
  if (state === 'running') return 'pending';
  if (state.indexOf('error') === 0) return state;
${FAST_SUBS_HELPERS}
  window.__tdFastSubs = 'running';
  const api = body => fetch('/youtubei/v1/browse?key=' + encodeURIComponent(cfg.get('INNERTUBE_API_KEY'))
    + '&prettyPrint=false', {
    method: 'POST', credentials: 'include', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify(body)
  }).then(resp => {
    if (!resp.ok) throw new Error('http' + resp.status);
    return resp.json();
  });
  const initial = window.ytInitialData;
  const initialCards = initial ? cardsOf(initial) : [];
  const cardsTask = initialCards.length
    ? Promise.resolve({cards: initialCards, token: tailToken(initial), raw: initial, via: 'initial'})
    : api({context: cfg.get('INNERTUBE_CONTEXT'), browseId: 'FEsubscriptions'})
      .then(data => ({cards: cardsOf(data), token: tailToken(data), raw: data, via: 'api'}));
  const guideTask = api({context: cfg.get('INNERTUBE_CONTEXT'), browseId: 'FEchannels'})
    .then(first => {
      const list = [];
      const seen = new Set();
      const push = item => {
        const link = buildGuide(item);
        if (link && !seen.has(link.path)) {
          seen.add(link.path);
          list.push(link);
        }
      };
      collect(first, ['gridChannelRenderer', 'lockupViewModel']).forEach(push);
      let token = tailToken(first);
      const page = depth => {
        if (!token || list.length >= 300 || depth >= 8) return Promise.resolve();
        return api({context: cfg.get('INNERTUBE_CONTEXT'), continuation: token}).then(next => {
          collect(next, ['gridChannelRenderer', 'lockupViewModel']).forEach(push);
          token = tailToken(next);
          return page(depth + 1);
        });
      };
      return page(0).then(() => ({list: list, raw: first}));
    }).catch(() => ({list: [], raw: null}));
  Promise.all([cardsTask, guideTask]).then(result => {
    const feed = result[0];
    const guide = result[1];
    window.__tdFastToken = feed.token;
    const payload = {cards: feed.cards, guide: guide.list || [], token: feed.token,
      signedIn: cfg.get('LOGGED_IN') === true, via: feed.via || ''};
    if (!payload.cards.length) payload.dbgSubs = (signature(feed.raw) + ' via:' + payload.via).slice(0, 400);
    if (!payload.guide.length) payload.dbgChan = signature(guide.raw).slice(0, 400);
    window.__tdFastResult = JSON.stringify(payload);
    window.__tdFastSubs = 'done';
  }).catch(err => {
    window.__tdFastSubs = 'error:' + String(err && err.message ? err.message : err).slice(0, 40);
  });
  return 'pending';
})();
`;

/**
 * 翻页拉取：用 window.__tdFastToken 作为 continuation 请求下一页视频流，
 * 成功后原子更新 token 与结果，返回 'pending' / 'error:*' / 精简 JSON。
 */
export const FETCH_SUBSCRIPTIONS_CONTINUATION: string = `
(() => {
  if (!['www.youtube.com', 'm.youtube.com'].includes(location.hostname)) return 'error:host';
  const cfg = window.ytcfg;
  if (!cfg || !cfg.get || !cfg.get('INNERTUBE_CONTEXT') || !cfg.get('INNERTUBE_API_KEY')) return 'error:no-cfg';
  const token = window.__tdFastToken || '';
  if (!token) return 'error:no-token';
  const state = window.__tdFastCont || '';
  if (state === 'done') {
    window.__tdFastCont = '';
    return window.__tdFastContResult;
  }
  if (state === 'running') return 'pending';
  if (state.indexOf('error') === 0) {
    window.__tdFastCont = '';
    return state;
  }
${FAST_SUBS_HELPERS}
  window.__tdFastCont = 'running';
  fetch('/youtubei/v1/browse?key=' + encodeURIComponent(cfg.get('INNERTUBE_API_KEY'))
    + '&prettyPrint=false', {
    method: 'POST', credentials: 'include', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({context: cfg.get('INNERTUBE_CONTEXT'), continuation: token})
  }).then(resp => {
    if (!resp.ok) throw new Error('http' + resp.status);
    return resp.json();
  }).then(data => {
    const next = tailToken(data);
    window.__tdFastToken = next;
    window.__tdFastContResult = JSON.stringify({cards: cardsOf(data), token: next});
    window.__tdFastCont = 'done';
  }).catch(err => {
    window.__tdFastCont = 'error:' + String(err && err.message ? err.message : err).slice(0, 40);
  });
  return 'pending';
})();
`;

export function decodeFastSubs(reply: string): FastSubsPayload | undefined {
  try {
    const decoded = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
    if (!decoded || decoded.charAt(0) !== '{') {
      return undefined;
    }
    const payload = JSON.parse(decoded) as FastSubsPayload;
    return Array.isArray(payload.cards) && Array.isArray(payload.guide) ? payload : undefined;
  } catch (_) {
    return undefined;
  }
}

export function decodeFastSubsPage(reply: string): FastSubsPage | undefined {
  try {
    const decoded = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
    if (!decoded || decoded.charAt(0) !== '{') {
      return undefined;
    }
    const page = JSON.parse(decoded) as FastSubsPage;
    return Array.isArray(page.cards) ? page : undefined;
  } catch (_) {
    return undefined;
  }
}

export interface FastChannelPayload {
  title: string;
  subtitle: string;
  description: string;
  avatar: string;
  cards: HomeCard[];
  tabs: BrowseLink[];
  token: string;
  subscribed?: boolean;
}

/**
 * 频道页快路径：校验当前页面 pathname 与目标频道一致后，直接解析 window.ytInitialData
 * （HTML 解析期即存在，不等 DOM 水合），提取频道标题/头像/订阅数/描述/tab/视频流与
 * continuation token。返回 'nav'（页面未就绪，可继续轮询）或精简 JSON。
 */
export function channelFastScript(path: string): string {
  return `
(() => {
  if (!['www.youtube.com', 'm.youtube.com'].includes(location.hostname)) return 'nav';
  const norm = value => String(value || '').replace(/\\/+$/, '').replace(/\\/(?:videos|featured)$/, '');
  if (norm(location.pathname) !== norm(${JSON.stringify(path)})) return 'nav';
  const data = window.ytInitialData;
  if (!data) return 'nav';
${FAST_SUBS_HELPERS}
  const meta = (data.metadata || {}).channelMetadataRenderer || {};
  let subtitle = '';
  const SUB_RE = /(?:subscriber|subscri|订阅|訂閱|구독|購読|登録者|abonn|suscriptor|подписчик|подписан|suscrito)/i;
  for (const row of collect(data, ['contentMetadataViewModel'])) {
    for (const line of (row.metadataRows || [])) {
      for (const part of (line.metadataParts || [])) {
        const text = String((part.text || {}).content || '');
        const label = String(part.accessibilityLabel || '');
        let piece = '';
        if (SUB_RE.test(label)) {
          piece = label.split(/[,，;；]/).filter(seg => SUB_RE.test(seg))[0] || label;
          piece = piece.replace(/[（(][^)）]*[)）]/g, '').trim();
        } else if (SUB_RE.test(text)) {
          piece = text;
        }
        if (piece) {
          subtitle = piece.trim().slice(0, 80);
          break;
        }
      }
      if (subtitle) break;
    }
    if (subtitle) break;
  }
  let fastSubscribed = null;
  for (const btn of collect(data.header || {}, ['subscribeButtonRenderer'])) {
    if (typeof btn.subscribed === 'boolean') {
      fastSubscribed = btn.subscribed;
      break;
    }
  }
  if (fastSubscribed === null) {
    for (const vm of collect(data.header || {}, ['buttonViewModel'])) {
      const cmd = ((vm.onTap || {}).innertubeCommand || {});
      if (cmd.unsubscribeEndpoint) { fastSubscribed = true; break; }
      if (cmd.subscribeEndpoint) { fastSubscribed = false; break; }
      if (cmd.modalEndpoint) { break; }
      const title = (String(vm.title || '') + ' ' + String(vm.accessibilityText || '')).trim();
      if (/(?:已订阅|已訂閱|購読済み|구독 중|подписка оформлена|подписан|subskrybowano|geabonneerd)/i.test(title) ||
        /^subscribed$/i.test(title)) { fastSubscribed = true; break; }
    }
  }
  const tabs = [];
  const seenTabs = new Set();
  for (const tab of collect(data, ['tabRenderer'])) {
    const tabTitle = String(tab.title || '');
    const endpoint = tab.endpoint || {};
    const url = String(((endpoint.commandMetadata || {}).webCommandMetadata || {}).url
      || (endpoint.browseEndpoint || {}).canonicalBaseUrl || '');
    const clean = url.split('?')[0];
    if (!tabTitle || !/^\\/(?:@[^/?#\\s]+|channel\\/[A-Za-z0-9_.%-]+|c\\/[A-Za-z0-9_.%-]+|user\\/[A-Za-z0-9_.%-]+)(?:\\/(?:videos|shorts|streams|playlists|featured|releases|podcasts|live))?\\/?$/.test(clean)) continue;
    if (seenTabs.has(clean)) continue;
    seenTabs.add(clean);
    tabs.push({title: tabTitle.slice(0, 40), path: clean, avatar: ''});
  }
  const token = tailToken(data);
  window.__tdFastToken = token;
  const channelAvatar = imageUrl(meta.avatar ? meta.avatar.thumbnails : null);
  const channelAuthor = String(meta.title || '').slice(0, 100);
  const cards = cardsOf(data).map(card => Object.assign({}, card, {
    author: channelAuthor || card.author, avatar: channelAvatar || card.avatar}));
  return JSON.stringify({title: String(meta.title || '').slice(0, 120),
    subtitle: subtitle, description: String(meta.description || '').slice(0, 1200),
    avatar: channelAvatar,
    cards: cards, tabs: tabs, token: token,
    subscribed: fastSubscribed === null ? undefined : fastSubscribed});
})();
`;
}

export function decodeFastChannel(reply: string): FastChannelPayload | undefined {
  try {
    const decoded = reply.startsWith('"') ? JSON.parse(reply) as string : reply;
    if (!decoded || decoded.charAt(0) !== '{') {
      return undefined;
    }
    const payload = JSON.parse(decoded) as FastChannelPayload;
    return Array.isArray(payload.cards) && Array.isArray(payload.tabs) ? payload : undefined;
  } catch (_) {
    return undefined;
  }
}
