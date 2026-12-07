import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '../utils/AppHilog';
import { ProxyHttp } from '../network/ProxyHttp';
import { SubtitleLlmConfig } from './SubtitleLlmConfig';
import { translateTextsWithLlm } from './SubtitleTranslator';

const TAG = 'Comments';
/** 主端点被 429 风控时换备用前端，两域名各自重试后再放弃。 */
const GTX_ENDPOINTS: string[] = [
  'https://translate.googleapis.com/translate_a/single',
  'https://clients5.google.com/translate_a/single'
];
const MAX_TEXT_LENGTH = 4800;
const MAX_CACHE_ENTRIES = 400;
const MAX_BATCH_ITEMS = 50;
const BATCH_CHAR_BUDGET = 1200;
const MAX_ATTEMPTS_PER_ENDPOINT = 3;
const RETRY_DELAY_MS = 800;
/** 429/403 风控：按尝试次数指数退避（1s/2s/…），比普通网络抖动等待更长。 */
const RATE_LIMIT_RETRY_BASE_MS = 1000;

const translationCache: Map<string, string> = new Map<string, string>();

/** App UI locale (zh-Hans / zh-Hant / en-US / fr-FR ...) → Google Translate target code. */
export function googleLanguageOf(uiLocale: string): string {
  if (uiLocale.startsWith('zh-Hant')) {
    return 'zh-TW';
  }
  if (uiLocale.startsWith('zh')) {
    return 'zh-CN';
  }
  const dash = uiLocale.indexOf('-');
  const primary = dash > 0 ? uiLocale.substring(0, dash) : uiLocale;
  return primary.toLowerCase();
}

/**
 * 评论批量翻译，引擎调度参考 YourPipe TranslationService：
 * - 已配置 AI 端点（SubtitleLlmConfig，OpenAI 兼容、用户自带 key）时优先 LLM，
 *   出口 IP 被 Google 风控（gtx 429/403）也能正常翻译；
 * - 未配置或 LLM 失败时回退 Google 免费端点 gtx（主站 + clients5 备用）。
 * 批格式与字幕翻译一致："序号\t文本" 逐行拼接；
 * 单条评论已是目标语言（或译文与原文一致）时返回空串（调用方展示原文）。
 */
export async function translateCommentBatch(texts: string[], target: string): Promise<string[]> {
  const out: string[] = [];
  for (const text of texts) {
    out.push('');
  }
  const pendingIndexes: number[] = [];
  for (let i = 0; i < texts.length; i++) {
    const trimmed = texts[i].trim();
    if (!trimmed || trimmed.length > MAX_TEXT_LENGTH) {
      continue;
    }
    const hit = translationCache.get(target + '|' + trimmed);
    if (hit !== undefined) {
      out[i] = hit;
      continue;
    }
    pendingIndexes.push(i);
  }
  const useLlm = SubtitleLlmConfig.load().snapshot().isReady();
  let start = 0;
  let failedChunks = 0;
  let llmChunks = 0;
  while (start < pendingIndexes.length) {
    let chars = 0;
    let end = start;
    while (end < pendingIndexes.length && end - start < MAX_BATCH_ITEMS) {
      const len = texts[pendingIndexes[end]].trim().length + 8;
      if (chars > 0 && chars + len > BATCH_CHAR_BUDGET) {
        break;
      }
      chars += len;
      end++;
    }
    const batchIndexes = pendingIndexes.slice(start, end);
    start = end;
    const chunkTexts: string[] = [];
    const lines: string[] = [];
    for (let j = 0; j < batchIndexes.length; j++) {
      const normalized = texts[batchIndexes[j]].trim().replace(/\r?\n/g, ' ');
      chunkTexts.push(normalized);
      lines.push((j + 1) + '\t' + normalized);
    }
    let translated: string[] | undefined = undefined;
    if (useLlm) {
      try {
        translated = await translateTextsWithLlm(chunkTexts, target);
        llmChunks++;
      } catch (error) {
        const err = error as BusinessError;
        hilog.warn(0x0, TAG, 'LLM comment chunk failed, falling back to gtx: %{public}s',
          err.message ?? `${err.code}`);
      }
    }
    if (translated === undefined) {
      for (const endpoint of GTX_ENDPOINTS) {
        translated = await translateChunkWithRetry(endpoint, lines, target);
        if (translated !== undefined) {
          break;
        }
      }
    }
    if (translated === undefined) {
      failedChunks++;
      hilog.warn(0x0, TAG, 'Comment chunk failed on all engines (%{public}d items)',
        batchIndexes.length);
      continue;
    }
    for (let j = 0; j < batchIndexes.length && j < translated.length; j++) {
      let value = translated[j] ?? '';
      value = value.trim();
      // 评论已是应用语言（或译文与原文一致）时不展示翻译。
      if (value === chunkTexts[j]) {
        value = '';
      }
      out[batchIndexes[j]] = value;
      rememberTranslation(target + '|' + chunkTexts[j], value);
    }
  }
  if (pendingIndexes.length > 0) {
    hilog.info(0x0, TAG, 'Translated %{public}d of %{public}d comments tl=%{public}s engine=%{public}s (%{public}d chunks failed)',
      pendingIndexes.length - failedChunks, pendingIndexes.length, target,
      useLlm ? (llmChunks > 0 ? 'llm-first' : 'llm-failed-gtx') : 'gtx', failedChunks);
  }
  return out;
}

/**
 * 长文本（视频简介）翻译：按行拆分逐行走评论批量管线（LLM 优先/gtx 兜底/缓存复用），
 * 超长行按空格边界二次切分；译文为空（已是目标语言/引擎失败）的行回退原文，保留原行结构。
 */
export async function translateLongText(text: string, target: string): Promise<string> {
  const lines = text.split(/\r?\n/);
  const piecesPerLine: string[][] = [];
  const flat: string[] = [];
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line) {
      piecesPerLine.push([]);
      continue;
    }
    const pieces = line.length > MAX_TEXT_LENGTH ? splitLongLine(line) : [line];
    piecesPerLine.push(pieces);
    for (const piece of pieces) {
      flat.push(piece);
    }
  }
  if (flat.length === 0) {
    return '';
  }
  const translated = await translateCommentBatch(flat, target);
  const outLines: string[] = [];
  let cursor = 0;
  for (const pieces of piecesPerLine) {
    if (pieces.length === 0) {
      outLines.push('');
      continue;
    }
    const parts: string[] = [];
    for (let k = 0; k < pieces.length; k++) {
      const value = cursor + k < translated.length ? translated[cursor + k] : '';
      parts.push(value ? value : pieces[k]);
      cursor++;
    }
    outLines.push(parts.join(' '));
  }
  return outLines.join('\n');
}

/** 超长行按空格边界切分为引擎单条上限内的多段。 */
function splitLongLine(line: string): string[] {
  const parts: string[] = [];
  let rest = line;
  while (rest.length > MAX_TEXT_LENGTH) {
    let cut = rest.lastIndexOf(' ', MAX_TEXT_LENGTH);
    if (cut < Math.floor(MAX_TEXT_LENGTH / 2)) {
      cut = MAX_TEXT_LENGTH;
    }
    parts.push(rest.substring(0, cut).trim());
    rest = rest.substring(cut).trim();
  }
  if (rest.length > 0) {
    parts.push(rest);
  }
  return parts;
}

/** 单端点退避重试（429 风控指数退避/网络抖动短退避），全部失败返回 undefined 由调用方换端点。 */
async function translateChunkWithRetry(endpoint: string, lines: string[], target: string): Promise<string[] | undefined> {
  for (let attempt = 0; attempt < MAX_ATTEMPTS_PER_ENDPOINT; attempt++) {
    try {
      return await requestGtxChunk(endpoint, lines, target);
    } catch (error) {
      const err = error as BusinessError;
      const message = err.message ?? `${err.code}`;
      const rateLimited = message.indexOf('http 429') >= 0 || message.indexOf('http 403') >= 0;
      hilog.warn(0x0, TAG, 'gtx chunk failed (attempt %{public}d/%{public}d, %{public}s): %{public}s',
        attempt + 1, MAX_ATTEMPTS_PER_ENDPOINT, rateLimited ? 'rate-limited' : 'network', message);
      if (attempt + 1 < MAX_ATTEMPTS_PER_ENDPOINT) {
        await new Promise<void>(resolve => {
          setTimeout(resolve, rateLimited ? RATE_LIMIT_RETRY_BASE_MS * (attempt + 1) : RETRY_DELAY_MS);
        });
      }
    }
  }
  return undefined;
}

async function requestGtxChunk(endpoint: string, lines: string[], target: string): Promise<string[]> {
  const url = endpoint + '?client=gtx&sl=auto&dt=t&tl=' + encodeURIComponent(target);
  const request = http.createHttp();
  try {
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: {
        'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
      },
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 10000,
      readTimeout: 15000,
      extraData: 'q=' + encodeURIComponent(lines.join('\n'))
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const response = await request.request(url, options).catch((error: BusinessError) => Promise.reject(error));
    if (response.responseCode !== 200) {
      throw new Error('gtx http ' + response.responseCode);
    }
    const body = typeof response.result === 'string' ? response.result : '';
    return alignGtxSegments(parseGtxSegments(body), lines.length);
  } finally {
    request.destroy();
  }
}

function rememberTranslation(key: string, translated: string): void {
  if (translationCache.size >= MAX_CACHE_ENTRIES) {
    let dropped = 0;
    for (const cached of translationCache.keys()) {
      translationCache.delete(cached);
      if (++dropped >= MAX_CACHE_ENTRIES / 2) {
        break;
      }
    }
  }
  translationCache.set(key, translated);
}

/** gtx returns [[[译文,原文,...], ...], null, "detectedLang", ...]，取所有段首元素。 */
function parseGtxSegments(body: string): string[] {
  const raw = JSON.parse(body) as Array<Object>;
  const rows = raw.length > 0 ? raw[0] as Array<Array<string>> : [];
  const segments: string[] = [];
  if (Array.isArray(rows)) {
    for (const row of rows) {
      if (Array.isArray(row) && typeof row[0] === 'string') {
        segments.push(row[0]);
      }
    }
  }
  return segments;
}

/** 段 → 输入行对齐：编号优先；无编号段视为上一编号行的续译（gtx 把长文本拆成多段返回），
 *  拼回该行防止多句标题/评论译文被截断；缺失过多时顺序兜底，未覆盖留空（调用方展示原文）。 */
function alignGtxSegments(segments: string[], count: number): string[] {
  const byId: Map<number, string> = new Map<number, string>();
  const lineRe = /^(\d+)[\t ]+([\s\S]*)$/;
  let lastId = 0;
  for (const segment of segments) {
    const trimmed = segment.trim();
    if (trimmed.length === 0) {
      continue;
    }
    const match = lineRe.exec(trimmed);
    if (match) {
      const id = parseInt(match[1], 10);
      if (id >= 1 && id <= count) {
        byId.set(id, byId.has(id) ? `${byId.get(id)} ${match[2].trim()}` : match[2].trim());
        lastId = id;
        continue;
      }
    }
    if (lastId >= 1) {
      byId.set(lastId, byId.has(lastId) ? `${byId.get(lastId)} ${trimmed}` : trimmed);
    }
  }
  const out: string[] = [];
  if (byId.size >= Math.ceil(count * 0.6)) {
    for (let i = 0; i < count; i++) {
      out.push(byId.get(i + 1) ?? '');
    }
    return out;
  }
  for (let i = 0; i < count; i++) {
    out.push(i < segments.length ? segments[i] : '');
  }
  return out;
}
