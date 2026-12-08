/*
 * 字幕客户端翻译：YouTube timedtext 的 tlang 服务端翻译在设备上被
 * 429 风控硬拒（含播放器自身请求），改在客户端分批翻译 cues。
 * 引擎调度（参考 YourPipe TranslationService.translateBatch）：
 * - LLM（OpenAI 兼容端点，用户在设置页自带 key）优先；
 * - 未配置 LLM 时回退 Google 免费端点 gtx（translate.googleapis.com）。
 * 共用批协议（移植自 YourPipe SubtitleTranslationService / LlmClient）：
 * - 批格式 "序号\t文本"（≤50 条；gtx ≤1200 字符 / LLM ≤3000 字符）；
 * - 并发 2 worker，批级重试一次，失败批回填原文；
 * - 全部批次失败抛错（调用方走原声轨回退）。
 */

import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { hilog } from '../utils/AppHilog';
import { BusinessError } from '@kit.BasicServicesKit';
import { ProxyHttp } from '../network/ProxyHttp';
import { SubtitleLlmConfig } from './SubtitleLlmConfig';
import { SubtitleCue } from './SubtitleParser';

const TAG = 'Subtitles';
const GTX_URL = 'https://translate.googleapis.com/translate_a/single';
const MAX_BATCH_CUES = 50;
const GTX_BATCH_CHARS = 1200;
const LLM_BATCH_CHARS = 3000;

interface TranslateBatch {
  start: number;
  texts: string[];
}

interface CueGroup {
  start: number;
  end: number;
  text: string;
}

/**
 * 相邻 cue 聚成翻译块：只在句末终止标点处断块——LLM 见到句中断裂的相邻行会把
 * 续接行合并翻译，编号整体错位（真机实测 5 行并成 3 行、30/31 缺行）。句中即使
 * 超过软上限（800 字符）或 cue 间隙 >1000ms 也继续并入，直到句末再断。仅两种
 * 失控保护：无标点 ASR 流在软上限+大间隙处断块；1600 字符绝对上限。
 */
function groupCuesForTranslation(cues: SubtitleCue[]): CueGroup[] {
  const groups: CueGroup[] = [];
  const sentenceEnd = /[.!?。！？…"']$/;
  const anySentenceEnd = /[.!?。！？…]/;
  let start = -1;
  let text = '';
  let sawSentenceEnd = false;
  for (let i = 0; i < cues.length; i++) {
    const piece = cues[i].text.replace(/\s+/g, ' ').trim();
    if (piece.length === 0) {
      continue;
    }
    if (text.length === 0) {
      start = i;
      text = piece;
      sawSentenceEnd = anySentenceEnd.test(piece);
      continue;
    }
    const gap = cues[i].startMs - cues[i - 1].endMs;
    if (sentenceEnd.test(text) ||
      (text.length >= 800 && !sawSentenceEnd && gap > 1000) ||
      text.length >= 1600) {
      groups.push({ start: start, end: i - 1, text: text });
      start = i;
      text = piece;
      sawSentenceEnd = anySentenceEnd.test(piece);
    } else {
      text += ' ' + piece;
      if (anySentenceEnd.test(piece)) {
        sawSentenceEnd = true;
      }
    }
  }
  if (start >= 0 && text.length > 0) {
    groups.push({ start: start, end: cues.length - 1, text: text });
  }
  return groups;
}

interface ChatMessage {
  role: string;
  content: string;
}

interface ChatCompletionRequest {
  model: string;
  temperature: number;
  max_tokens: number;
  stream: boolean;
  messages: ChatMessage[];
}

interface LlmChatResult {
  content: string;
  finishReason: string;
}

/** gtx 目标语言码：zh-Hans→zh-CN、zh-Hant→zh-TW，其余取主码。 */
export function toGtxTarget(tlang: string): string {
  const lower = tlang.trim().toLowerCase();
  if (lower === 'zh-hant' || lower === 'zh-tw' || lower === 'zh-hk') {
    return 'zh-TW';
  }
  if (lower.startsWith('zh')) {
    return 'zh-CN';
  }
  const dash = lower.indexOf('-');
  return dash > 0 ? lower.substring(0, dash) : lower;
}

/** LLM 提示词里的目标语言名（比语言码更稳）。 */
function toLlmTargetName(tlang: string): string {
  const lower = tlang.trim().toLowerCase();
  if (lower.startsWith('zh-hans') || lower === 'zh-cn' || lower === 'zh') {
    return '简体中文';
  }
  if (lower.startsWith('zh-hant') || lower === 'zh-tw') {
    return '繁体中文';
  }
  if (lower === 'zh-hk') {
    return '繁体中文（香港）';
  }
  if (lower.startsWith('en')) {
    return 'English';
  }
  if (lower.startsWith('ja')) {
    return '日本語';
  }
  if (lower.startsWith('ko')) {
    return '한국어';
  }
  if (lower.startsWith('vi')) {
    return 'Tiếng Việt';
  }
  if (lower.startsWith('id')) {
    return 'Bahasa Indonesia';
  }
  if (lower.startsWith('ms')) {
    return 'Bahasa Melayu';
  }
  if (lower.startsWith('th')) {
    return 'ภาษาไทย';
  }
  if (lower.startsWith('lo')) {
    return 'Lao (ພາສາລາວ)';
  }
  if (lower.startsWith('km')) {
    return 'Khmer (ភាសាខ្មែរ)';
  }
  if (lower.startsWith('my')) {
    return 'Burmese (မြန်မာ)';
  }
  return toGtxTarget(tlang);
}

/**
 * 客户端批量翻译字幕 cues。targetLang 为应用目标语言（如 zh-Hans）。
 * ASR 逐条 cue 常为无标点句子片段，LLM（尤其 9B 级）对碎片会擅自合并/省略导致
 * 输出行数对不上（实测 24 行片段只回 19 行）——先把片段聚成整句块（见
 * groupCuesForTranslation），按块 1:1 翻译后回填块内全部 cue。
 * 返回新数组（时间轴不变，文本替换为译文）；全部批次失败时抛错。
 * onPartial 非空时，每完成若干批回调一次"已完成翻译的 cues 前缀"（按时间顺序，
 * 未完成的批不包含），调用方可渐进上屏实现准实时字幕。
 */
export async function translateSubtitleCues(cues: SubtitleCue[], targetLang: string,
  onPartial?: (partial: SubtitleCue[]) => void): Promise<SubtitleCue[]> {
  if (cues.length === 0 || targetLang.trim().length === 0) {
    return cues;
  }
  const llm = SubtitleLlmConfig.load().snapshot();
  const useLlm = llm.isReady();
  const charBudget = useLlm ? LLM_BATCH_CHARS : GTX_BATCH_CHARS;
  const groups = groupCuesForTranslation(cues);
  const groupTexts: string[] = groups.map((group: CueGroup) => group.text);
  const batches = splitBatches(groupTexts, charBudget);
  const translations: string[] = new Array<string>(cues.length).fill('');
  let doneUntil = 0;
  let nextBatch = 0;
  let failedBatches = 0;
  const emitPartial = (): void => {
    // 只输出从开头连续完成的块，保证 partial 是时间有序前缀。
    while (doneUntil < translations.length &&
      (translations[doneUntil].length > 0 || cues[doneUntil].text.trim().length === 0)) {
      doneUntil++;
    }
    if (doneUntil > 0 && onPartial) {
      const partial: SubtitleCue[] = [];
      for (let i = 0; i < doneUntil; i++) {
        const cue = cues[i];
        partial.push({ startMs: cue.startMs, endMs: cue.endMs, text: translations[i] });
      }
      onPartial(partial);
    }
  };
  const worker = async (): Promise<void> => {
    while (nextBatch < batches.length) {
      const batch = batches[nextBatch++];
      const out = await translateBatchWithRetry(batch.texts, targetLang, useLlm ? llm : undefined);
      if (out === null) {
        failedBatches++;
        continue;
      }
      for (let i = 0; i < out.length && batch.start + i < groups.length; i++) {
        const group = groups[batch.start + i];
        // 块译文回填到块内每条非空 cue：整句在块的时间跨度内持续显示。
        for (let c = group.start; c <= group.end; c++) {
          if (cues[c].text.trim().length > 0) {
            translations[c] = out[i];
          }
        }
      }
      emitPartial();
    }
  };
  const startedAt = Date.now();
  await Promise.all([worker(), worker()]);
  if (failedBatches === batches.length) {
    throw new Error('subtitle translation failed');
  }
  hilog.info(0x0, TAG, 'Translated %{public}d cues in %{public}d groups / %{public}d batches (%{public}d failed) engine=%{public}s tl=%{public}s, %{public}dms',
    cues.length, groups.length, batches.length, failedBatches, useLlm ? 'llm:' + llm.model : 'gtx',
    targetLang, Date.now() - startedAt);
  let untranslated = 0;
  const out: SubtitleCue[] = [];
  for (let i = 0; i < cues.length; i++) {
    const cue = cues[i];
    let text = cue.text;
    if (translations[i].length > 0) {
      text = translations[i];
    } else {
      untranslated++;
    }
    const translated: SubtitleCue = { startMs: cue.startMs, endMs: cue.endMs, text: text };
    out.push(translated);
  }
  if (untranslated > 0) {
    hilog.warn(0x0, TAG, '%{public}d cues untranslated (kept original text)', untranslated);
  }
  return out;
}

/** 设置页"测试连接"：发一条最小翻译请求验证端点/key 可用。 */
export async function testLlmConnection(): Promise<void> {
  const cfg = SubtitleLlmConfig.load().snapshot();
  if (!cfg.isReady()) {
    throw new Error('llm not configured');
  }
  await translateLlmBatch(['hello'], 'zh-Hans', cfg);
}

/** 评论区复用（参考 YourPipe 评论翻译共用引擎配置）：按当前 LLM 配置批量翻译文本。
 *  未配置时抛错，由调用方回退 gtx。 */
export async function translateTextsWithLlm(texts: string[], targetLang: string): Promise<string[]> {
  const cfg = SubtitleLlmConfig.load().snapshot();
  if (!cfg.isReady() || texts.length === 0) {
    throw new Error('llm not configured');
  }
  return translateLlmBatch(texts, targetLang, cfg);
}

function splitBatches(texts: string[], charBudget: number): TranslateBatch[] {
  const batches: TranslateBatch[] = [];
  let cur: string[] = [];
  let curChars = 0;
  let start = 0;
  for (let i = 0; i < texts.length; i++) {
    const text = texts[i];
    if (cur.length > 0 && (curChars + text.length > charBudget || cur.length >= MAX_BATCH_CUES)) {
      const batch: TranslateBatch = { start: start, texts: cur };
      batches.push(batch);
      start = i;
      cur = [];
      curChars = 0;
    }
    cur.push(text);
    curChars += text.length + 8;
  }
  if (cur.length > 0) {
    const batch: TranslateBatch = { start: start, texts: cur };
    batches.push(batch);
  }
  return batches;
}

/** 批级重试一次；两次都失败返回 null（调用方回填原文并记失败）。 */
async function translateBatchWithRetry(texts: string[], targetLang: string,
  llm?: SubtitleLlmConfig): Promise<string[] | null> {
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      if (llm) {
        return await translateLlmBatch(texts, targetLang, llm);
      }
      return await translateGtxBatch(texts, toGtxTarget(targetLang));
    } catch (error) {
      const err = error as BusinessError;
      hilog.warn(0x0, TAG, 'Batch attempt %{public}d failed engine=%{public}s (%{public}d lines): %{public}s',
        attempt, llm ? 'llm' : 'gtx', texts.length, err.message ?? `${err.code}`);
    }
  }
  return null;
}

/** OpenAI 兼容端点批量翻译（移植 YourPipe LlmClient.translateBatch）。 */
async function translateLlmBatch(texts: string[], targetLang: string, cfg: SubtitleLlmConfig): Promise<string[]> {
  if (texts.length === 0) {
    return [];
  }
  const endpoint = llmEndpointOf(cfg.baseUrl);
  const numbered: string[] = [];
  for (let i = 0; i < texts.length; i++) {
    numbered.push(`${i + 1}\t${texts[i].replace(/\r?\n/g, ' ')}`);
  }
  const targetName = toLlmTargetName(targetLang);
  const body: ChatCompletionRequest = {
    model: cfg.model.trim(),
    temperature: 0.2,
    // 不设时端点按默认截断输出，长批译文被截尾（丢失的行此前被静默回填英文原文）。
    max_tokens: 4096,
    stream: false,
    messages: [
      {
        role: 'system',
        content: `你是翻译引擎。将用户给出的带编号文本行翻译为 ${targetName}。`
          + '严格逐行输出 "<编号>\t<译文>"，格式与输入完全一致；编号与输入一一对应；'
          + '不得合并、拆分或增删行；不输出任何解释、注释或 Markdown 代码块。'
      },
      { role: 'user', content: numbered.join('\n') }
    ]
  };
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'Authorization': `Bearer ${cfg.apiKey.trim()}`
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      extraData: JSON.stringify(body),
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 10000,
      readTimeout: 60000
    };
    ProxyHttp.applyProxyToOptions(options, endpoint);
    const response = await client.request(endpoint, options).catch((error: BusinessError) => Promise.reject(error));
    if (response.responseCode === 401 || response.responseCode === 403) {
      throw new Error(`llm auth failed (http ${response.responseCode})`);
    }
    if (response.responseCode === 429) {
      throw new Error('llm rate limited (http 429)');
    }
    if (response.responseCode !== 200) {
      throw new Error(`llm http ${response.responseCode}`);
    }
    const chat = extractLlmContent(response.result);
    const lines = parseNumberedLines(chat.content, texts.length);
    let missing = 0;
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].length === 0) {
        missing++;
      }
    }
    if (missing > 0) {
      // 输出截断/丢行：整批判失败走重试，不再静默回填原文（曾导致中英混杂字幕上屏）。
      throw new Error(`llm parse incomplete (${texts.length - missing}/${texts.length} lines)`);
    }
    let echoed = 0;
    for (let i = 0; i < texts.length; i++) {
      if (lines[i] === texts[i]) {
        echoed++;
      }
    }
    if (echoed === texts.length) {
      // 整批原样回显（未翻译）：视为失败重试，避免整批外语原文混入译文。
      throw new Error(`llm echoed input untranslated (${texts.length} lines)`);
    }
    return lines;
  } finally {
    client.destroy();
  }
}

function llmEndpointOf(baseUrl: string): string {
  const trimmed = baseUrl.trim().replace(/\/+$/, '');
  if (trimmed.endsWith('/chat/completions')) {
    return trimmed;
  }
  if (trimmed.endsWith('/v1')) {
    return trimmed + '/chat/completions';
  }
  return trimmed + '/v1/chat/completions';
}

function extractLlmContent(result: string | Object | ArrayBuffer): LlmChatResult {
  let text: string;
  if (typeof result === 'string') {
    text = result;
  } else if (result instanceof ArrayBuffer) {
    text = new util.TextDecoder('utf-8').decodeToString(new Uint8Array(result));
  } else {
    text = JSON.stringify(result);
  }
  const parsed = JSON.parse(text) as Record<string, Object>;
  const choices = parsed['choices'] as Array<Record<string, Object>>;
  if (!choices || choices.length === 0) {
    throw new Error('empty llm choices');
  }
  const message = choices[0]['message'] as Record<string, Object>;
  const content = message ? message['content'] : undefined;
  if (typeof content !== 'string' || content.trim().length === 0) {
    throw new Error('empty llm response content');
  }
  const rawFinish = choices[0]['finish_reason'];
  const finishReason = typeof rawFinish === 'string' ? rawFinish : '?';
  const chatResult: LlmChatResult = { content: content, finishReason: finishReason };
  return chatResult;
}

/** 解析 "<编号><分隔><译文>" 行；分隔兼容 tab/空格/冒号/顿号/点。缺失编号按顺序填充空串。 */
function parseNumberedLines(content: string, expected: number): string[] {
  // 模型会模仿提示词输出字面 "\t"（反斜杠+t 两字符），先归一为真 TAB 再解析。
  const normalized = content.replace(/\\t/g, '\t');
  const out: string[] = new Array<string>(expected).fill('');
  const lineRe = /^(\d+)[\t :：.、]+([\s\S]+)$/;
  const lines = normalized.split(/\r?\n/);
  let nextSeq = 0;
  for (const raw of lines) {
    const line = raw.trim();
    if (line.length === 0) {
      continue;
    }
    const m = lineRe.exec(line);
    if (m) {
      const id = parseInt(m[1], 10);
      if (id >= 1 && id <= expected && out[id - 1].length === 0) {
        out[id - 1] = m[2].trim();
        nextSeq = Math.max(nextSeq, id);
        continue;
      }
    }
    while (nextSeq < expected && out[nextSeq].length > 0) {
      nextSeq++;
    }
    if (nextSeq < expected) {
      out[nextSeq] = line;
      nextSeq++;
    }
  }
  return out;
}

/** gtx 批量：POST 表单提交 "序号\t文本" 块，响应按编号对齐译文。 */
async function translateGtxBatch(texts: string[], gtxTarget: string): Promise<string[]> {
  const block: string[] = [];
  for (let i = 0; i < texts.length; i++) {
    block.push(`${i + 1}\t${texts[i].replace(/\r?\n/g, ' ')}`);
  }
  const url = GTX_URL + '?client=gtx&sl=auto&dt=t&tl=' + encodeURIComponent(gtxTarget);
  const body = 'q=' + encodeURIComponent(block.join('\n'));
  const client = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
      'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
    };
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: 8000,
      readTimeout: 20000,
      extraData: body
    };
    ProxyHttp.applyProxyToOptions(options, url);
    const response = await client.request(url, options).catch((error: BusinessError) => Promise.reject(error));
    if (response.responseCode !== 200) {
      throw new Error('http ' + response.responseCode);
    }
    const raw = typeof response.result === 'string' ? response.result : '';
    if (raw.length === 0) {
      throw new Error('empty gtx response');
    }
    return alignGtxSegments(parseGtxSegments(raw), texts);
  } finally {
    client.destroy();
  }
}

/** gtx 返回 [[[译文,原文,...], ...], null, "srcLang", ...]，取所有段首元素。 */
function parseGtxSegments(body: string): string[] {
  const parsed = JSON.parse(body) as Object;
  const rows = (parsed as Array<Object>)[0] as Array<Array<string>>;
  if (!rows || !Array.isArray(rows)) {
    return [];
  }
  const segments: string[] = [];
  for (const row of rows) {
    if (row && typeof row[0] === 'string') {
      segments.push(row[0]);
    }
  }
  return segments;
}

/** 段 → 输入行对齐：编号优先；无编号段视为上一编号行的续译（gtx 把长文本拆成多段返回），
 *  拼回该行防截断；缺失过多时顺序兜底，未覆盖回填原文。 */
function alignGtxSegments(segments: string[], texts: string[]): string[] {
  const byId: Map<number, string> = new Map();
  const lineRe = /^(\d+)[\t ]+([\s\S]*)$/;
  let lastId = 0;
  for (const seg of segments) {
    const trimmed = seg.trim();
    if (trimmed.length === 0) {
      continue;
    }
    const m = lineRe.exec(trimmed);
    if (m) {
      const id = parseInt(m[1], 10);
      if (id >= 1 && id <= texts.length) {
        byId.set(id, byId.has(id) ? `${byId.get(id)} ${m[2].trim()}` : m[2].trim());
        lastId = id;
        continue;
      }
    }
    if (lastId >= 1) {
      byId.set(lastId, byId.has(lastId) ? `${byId.get(lastId)} ${trimmed}` : trimmed);
    }
  }
  if (byId.size >= Math.ceil(texts.length * 0.6)) {
    const out: string[] = [];
    for (let i = 0; i < texts.length; i++) {
      out.push(byId.get(i + 1) ?? texts[i]);
    }
    return out;
  }
  const stripped = segments.map((s: string) => s.replace(/^(\d+)[\t ]+/, '').trim());
  const out: string[] = [];
  for (let i = 0; i < texts.length; i++) {
    out.push(i < stripped.length && stripped[i].length > 0 ? stripped[i] : texts[i]);
  }
  return out;
}
