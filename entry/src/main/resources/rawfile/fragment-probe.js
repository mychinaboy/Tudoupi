(() => {
  const appOrigin = 'https://com.cex.tudoupi';
  const rolling = globalThis.appRolling === true;
  const audioRelay = globalThis.appAudioRelay === true;
  const clipPath = '/embed/aqz-KE-bpKQ';
  const testPage = 'http://127.0.0.1:39334/app-mse-control.html';
  const isEmbed = path => rolling ? /^\/embed\/[A-Za-z0-9_-]{11}$/.test(path) : path === clipPath;
  const isClip = location.origin === 'https://www.youtube.com' && isEmbed(location.pathname) &&
    parent !== window && new URLSearchParams(location.search).get('origin') === appOrigin;
  const isPlayer = parent === window && (location.href === testPage ||
    (location.origin === appOrigin && location.pathname === '/watch-player'));
  // /watch?v=<shortId> 在手机 UA 下被 YouTube 302 到 /shorts/<shortId>，
  // 源页面判定需同时覆盖两种路径，否则探针在 shorts 页不装 videoLinkPlayer。
  const isWatchSource = parent === window && location.origin === 'https://www.youtube.com' &&
    (location.pathname === '/watch' || /^\/shorts\/[A-Za-z0-9_-]+$/.test(location.pathname)) &&
    globalThis.appWatchSource === true;
  if (!isClip && !isPlayer && !isWatchSource) return;

  // Startup diagnostics: attribute the tap-to-first-frame time to page load,
  // player boot, pre-roll ads or first-segment delivery. Bounded, gated to the
  // watch source, printed through ARKWEB-CONSOLE into hilog.
  let diagT0 = 0;
  let diagAppends = 0;
  // APPDIAG 行同时进队列，由 app 侧 READ_PLAYER 轮询排水（window.__appDiagDrain），
  // 经应用内 hilog 落入「记录日志」导出文件——只走 console.log 的话行只进系统
  // hilog（ARKWEB-CONSOLE），应用内日志面板/导出看不到。
  const diagSink = [];
  const diagLog = msg => {
    console.log('[APPDIAG] ' + msg);
    diagSink.push(msg);
    if (diagSink.length > 120) diagSink.shift();
  };
  window.__appDiagDrain = () => {
    const out = diagSink.join('\n');
    diagSink.length = 0;
    return out;
  };
  // 页面播放器脚本（base.js）的下载耗时与字节数：冷缓存首次加载 20s 超时的
  // 头号嫌疑，resource timing 能直接给出答案（transfer=0 即命中缓存）。
  let diagBaseJsLogged = false;
  const diagDumpBaseJs = () => {
    if (diagBaseJsLogged || typeof performance === 'undefined' ||
        typeof performance.getEntriesByType !== 'function') return;
    const entries = performance.getEntriesByType('resource');
    for (const entry of entries) {
      if (/player_ias\.vflset\/.*base\.js/.test(entry.name)) {
        diagBaseJsLogged = true;
        diagLog('base.js dur=' + Math.round(entry.duration) + 'ms transfer=' +
          Math.round(entry.transferSize) + 'B');
        return;
      }
    }
  };

  if (isWatchSource) {
    // 去广告（v2）：贴片由 SABR 服务端插播——带广告的视频首个 /videoplayback
    // 流只返回 ~104 字节协议 stub，随后播放器盲等整支贴片时长才请求正片。
    // 实测（7/7）证明客户端剥 adSlots 拦不住服务端，只会让「可见可跳的贴片」
    // 变成「不可跳的静默等待」。因此不再修改 ytInitialPlayerResponse，改为
    // 保留贴片 UI，出现「跳过」按钮时自动点击（见下方 adSkipTimer）。MSE
    // 捕获本来就会跳过 ad-showing 期间的分片，mpv 内容不受贴片影响。
    const params = new URLSearchParams(location.search);
    const isOtherVideoCodec = type => typeof type === 'string' &&
      (/^video\/webm(?:\s*;|\s*$)/i.test(type) ||
        /(?:^|[\s,="'])(?:vp0?[89]|av01|av1)(?=[.\s,"';]|$)/i.test(type));
    const isOtherAudioCodec = type => typeof type === 'string' &&
      (/^audio\/webm/i.test(type) || /^audio\/mp4;[^]*opus/i.test(type));
    const blocked = type => isOtherVideoCodec(type) || isOtherAudioCodec(type);
    const mediaSource = window.MediaSource;
    const isTypeSupported = mediaSource?.isTypeSupported;
    if (typeof isTypeSupported === 'function') {
      mediaSource.isTypeSupported = function(type) {
        return !blocked(type) && isTypeSupported.apply(this, arguments);
      };
    }
    const media = HTMLMediaElement.prototype;
    const canPlayType = media.canPlayType;
    media.canPlayType = function(type) {
      return blocked(type) ? '' : canPlayType.apply(this, arguments);
    };
    const capabilities = navigator.mediaCapabilities;
    const decodingInfo = capabilities?.decodingInfo;
    if (typeof decodingInfo === 'function') {
      capabilities.decodingInfo = function(config) {
        if (blocked(config?.video?.contentType) || blocked(config?.audio?.contentType)) {
          return Promise.resolve({ supported: false, smooth: false, powerEfficient: false,
            keySystemAccess: null, configuration: config });
        }
        return decodingInfo.apply(this, arguments);
      };
    }
    const play = media.play;
    media.play = function() {
      if (this.tagName === 'VIDEO' && typeof this.closest === 'function' && this.closest('#movie_player')) {
        this.muted = true;
      }
      return play.apply(this, arguments);
    };
    window.appRequestedVideoStart = Number(params.get('appStart')) || 0;
    window.appRequestedVideoHeight = Number(params.get('appHeight')) || 0;
    // 画质偏好泄漏修复：YouTube 页面播放器把用户选的清晰度持久化到
    // localStorage（yt-player-quality / yt-player-format），ArkWeb 所有
    // WebView 共享同一存储 → 下一个视频的新页面会恢复上一个视频设置的
    // 清晰度。无显式 appQuality 固定（新视频首次打开）时清掉持久值，
    // 让每个新视频都从应用级偏好（auto）重新决策；显式切换仍经
    // appQuality + setPlaybackQualityRange 固定，不受影响。
    const pinnedAppQuality = params.get('appQuality') || '';
    let storedYtQuality = '';
    try {
      storedYtQuality = String(localStorage.getItem('yt-player-quality') || '');
    } catch (_) {}
    if (!pinnedAppQuality) {
      try { localStorage.removeItem('yt-player-quality'); } catch (_) {}
      try { localStorage.removeItem('yt-player-format'); } catch (_) {}
    }
    diagLog('yt quality store=' + (storedYtQuality ? storedYtQuality.slice(0, 140) : '-') +
      (pinnedAppQuality ? ' pin=' + pinnedAppQuality : ' cleared'));
    diagT0 = Date.now();
    // 启动归因：page load、首个 googlevideo（SABR 流）/youtubei 请求的发出与
    // 响应头时刻。只观察不改动请求；base.js 计时在 6s/15s/append#1 时采样。
    // 关键判别：gv 首请求若 t≈10s 才发出 → 黑洞在 player JS/bootguard；
    // 若 t≈2s 发出、响应晚 → 黑洞在 SABR 握手/网络。
    addEventListener('load', () => diagLog('page load t=' + (Date.now() - diagT0) + 'ms'));
    let diagGv = 0;
    let diagYti = 0;
    let diagXhr = 0;
    // uBlock 系扩展的核心原理：贴片广告由页面播放器向广告服务器拉取
    // （doubleclick/googlesyndication 的 VAST + /api/stats/ads 打点），请求在
    // 网络层失败后播放器判定「无广告可放」直接播正片。ArkWeb 无扩展系统，
    // 在 document-start 的 fetch/XHR/beacon hook 里实现同等网络拦截。
    // 黑名单只覆盖 YouTube 专项广告端点：/youtubei/v1/player（种子捕获）与
    // googlevideo 视频流绝不在列；实测（7/7）改写 adSlots/adPlacements 拦不住
    // 服务端下发，必须拦请求本身。广告请求一律模拟网络失败（reject/abort），
    // 假 200/204 响应可能被广告 SDK 当作可解析的 VAST 继续走。
    const AD_HOST = /(^|\.)(doubleclick\.net|googlesyndication\.com|googleadservices\.com|adservice\.google\.com)(:|\/)/;
    const AD_PATH = /^https:\/\/(www\.|m\.|music\.|tv\.)?youtube\.com(:443)?\/(api\/stats\/ads|api\/stats\/atr|pagead\/|ptracking|get_midroll_info)([\/?]|$)/;
    function adBlockedUrl(url) {
      return AD_HOST.test(url) || AD_PATH.test(url);
    }
    const diagFetch = window.fetch;
    if (typeof diagFetch === 'function') {
      window.fetch = function() {
        const url = typeof arguments[0] === 'string' ? arguments[0] : (arguments[0] && arguments[0].url) || '';
        if (adBlockedUrl(url)) {
          return Promise.reject(new TypeError('blocked'));
        }
        const isGv = /googlevideo\.com\//.test(url);
        const isYti = /\/youtubei\/v1\//.test(url);
        if (!diagT0 || (!isGv && !isYti)) return diagFetch.apply(this, arguments);
        const gvSeq = isGv ? ++diagGv : 0;
        const ytiSeq = isYti ? ++diagYti : 0;
        if (gvSeq > 0 && gvSeq <= 3) {
          diagLog('gv fetch#' + gvSeq + ' start t=' + (Date.now() - diagT0) + 'ms ' +
            (url.indexOf('/videoplayback') >= 0 ? 'vp' : 'other'));
        }
        if (ytiSeq > 0 && ytiSeq <= 12) {
          diagLog('yti fetch#' + ytiSeq + ' ' + ((url.match(/\/v1\/[a-z_]+/) || ['?'])[0]) +
            ' start t=' + (Date.now() - diagT0) + 'ms');
        }
        return diagFetch.apply(this, arguments).then(res => {
          if (gvSeq > 0 && gvSeq <= 3) {
            diagLog('gv fetch#' + gvSeq + ' headers t=' + (Date.now() - diagT0) + 'ms status=' + res.status);
          }
          if (gvSeq > 0 && gvSeq <= 3 && res.body && typeof res.body.getReader === 'function') {
            // SABR 流 body 首块到达时刻：区分「服务端不发数据（重试才能救）」
            // 与「播放器拿到数据不 append（页面逻辑问题）」。只观察不改读取。
            const diagBody = res.body;
            const diagGetReader = diagBody.getReader.bind(diagBody);
            let diagReaderSeen = false;
            diagBody.getReader = function() {
              const reader = diagGetReader();
              if (diagReaderSeen) return reader;
              diagReaderSeen = true;
              const diagRead = reader.read.bind(reader);
              let diagFirst = false;
              let diagEnd = false;
              reader.read = function() {
                return diagRead().then(result => {
                  if (!diagFirst) {
                    diagFirst = true;
                    diagLog('gv fetch#' + gvSeq + ' body first t=' + (Date.now() - diagT0) +
                      'ms bytes=' + (result.value ? result.value.byteLength : 0) +
                      ' done=' + (result.done ? 1 : 0));
                  } else if (result.done && !diagEnd) {
                    diagEnd = true;
                    diagLog('gv fetch#' + gvSeq + ' body end t=' + (Date.now() - diagT0) + 'ms');
                  }
                  return result;
                }, err => {
                  if (!diagFirst) {
                    diagFirst = true;
                    diagLog('gv fetch#' + gvSeq + ' read fail t=' + (Date.now() - diagT0) + 'ms');
                  }
                  throw err;
                });
              };
              return reader;
            };
          }
          if (ytiSeq > 0 && ytiSeq <= 12) {
            diagLog('yti fetch#' + ytiSeq + ' headers t=' + (Date.now() - diagT0) + 'ms status=' + res.status);
          }
          return res;
        }, err => {
          if ((gvSeq > 0 && gvSeq <= 3) || (ytiSeq > 0 && ytiSeq <= 12)) {
            diagLog('fetch fail t=' + (Date.now() - diagT0) + 'ms');
          }
          throw err;
        });
      };
    }
    const diagXhrOpen = XMLHttpRequest.prototype.open;
    const diagXhrSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function() {
      this.__appDiagUrl = typeof arguments[1] === 'string' ? arguments[1] : '';
      this.__appAdBlocked = adBlockedUrl(this.__appDiagUrl);
      return diagXhrOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function() {
      if (this.__appAdBlocked) {
        const self = this;
        // 不发送，异步派发 error + abort 模拟网络失败，触发广告 SDK 降级。
        setTimeout(() => {
          try { self.dispatchEvent(new Event('error')); } catch (_) {}
          try { self.abort(); } catch (_) {}
        }, 0);
        return;
      }
      const url = this.__appDiagUrl;
      if (diagT0 && url && diagXhr < 6 && /googlevideo\.com\/|\/youtubei\/v1\//.test(url)) {
        diagXhr++;
        diagLog('xhr ' + (url.indexOf('googlevideo') >= 0 ? 'gv' : 'yti') +
          ' start t=' + (Date.now() - diagT0) + 'ms');
      }
      return diagXhrSend.apply(this, arguments);
    };
    const diagBeacon = typeof navigator.sendBeacon === 'function' ?
      navigator.sendBeacon.bind(navigator) : undefined;
    if (diagBeacon) {
      navigator.sendBeacon = function() {
        const url = typeof arguments[0] === 'string' ? arguments[0] : String(arguments[0] || '');
        if (adBlockedUrl(url)) {
          return true;
        }
        return diagBeacon.apply(navigator, arguments);
      };
    }
    setTimeout(diagDumpBaseJs, 6000);
    setTimeout(diagDumpBaseJs, 15000);
    const diagSeen = { ad: -1, state: -9, ipr: false, player: false };
    const diagTimer = setInterval(() => {
      if (!diagSeen.ipr && globalThis.ytInitialPlayerResponse?.videoDetails) {
        diagSeen.ipr = true;
        const ipr = globalThis.ytInitialPlayerResponse;
        diagLog('ipr ready t=' + (Date.now() - diagT0) + 'ms status=' +
          (ipr?.playabilityStatus?.status ?? '?') + ' adPlacements=' +
          ((ipr?.adPlacements || []).length) + ' adSlots=' +
          ((ipr?.adSlots || []).length) + ' playerAds=' + ((ipr?.playerAds || []).length));
      }
      const player = playerOf();
      if (!diagSeen.player && player) {
        diagSeen.player = true;
        diagLog('movie_player node t=' + (Date.now() - diagT0) + 'ms');
      }
      const ad = adShowing() ? 1 : 0;
      const state = player && typeof player.getPlayerState === 'function' ? player.getPlayerState() : -9;
      if (ad !== diagSeen.ad || state !== diagSeen.state) {
        diagSeen.ad = ad;
        diagSeen.state = state;
        diagLog('ad=' + ad + ' state=' + state + ' t=' + (Date.now() - diagT0) + 'ms');
      }
      if (Date.now() - diagT0 > 60000 || (diagAppends >= 32 && state !== 3 && state !== 5)) {
        clearInterval(diagTimer);
      }
    }, 200);
    for (const type of ['loadeddata', 'playing', 'waiting', 'pause']) {
      addEventListener(type, event => {
        if (event.target instanceof HTMLVideoElement && event.target.closest('#movie_player') &&
            diagT0 && Date.now() - diagT0 < 60000) {
          diagLog('video ' + type + ' t=' + (Date.now() - diagT0) + 'ms ad=' +
            (adShowing() ? 1 : 0));
        }
      }, true);
    }
    // 自动跳贴片（v2）+ 贴片遥测：仅在真实贴片显示（ad-showing）期间寻找
    // 「跳过」按钮并点击。v1.0.7 教训：播放器里有常驻隐藏跳过按钮元素，
    // 无广告时 querySelector 也会命中且 getClientRects 非零，导致每轮 ~1s
    // 误点。因此 querySelectorAll 全匹配 + adShowing 门控 + checkVisibility
    // 真可见（Chromium 105+）+ 非 disabled，点击记录 className。
    // 同时维护 window.__appAdInfo = '<贴片已持续ms>,<是否见过跳过按钮>,<贴片总长ms>'，
    // 无贴片时为空串；经 READ_PLAYER 信封带给 app 侧。不可跳贴片（>6s 且
    // 从无跳过按钮）由 app 提前静默重载，不再死等 21s 超时；贴片总长取自
    // #movie_player video 的 duration（CSAI 时为贴片自身长度；SSAI/直播拼流
    // 时为拼接流长度或非有限值，app 侧按"不可信"回退原判定）。
    let adSkipClicks = 0;
    let adShowSince = 0;
    let adSkipSeen = 0;
    const adSkipTimer = setInterval(() => {
      const showing = adShowing();
      if (showing) {
        if (!adShowSince) adShowSince = Date.now();
      } else {
        adShowSince = 0;
      }
      let adDurMs = '';
      if (showing) {
        const adVideo = document.querySelector('#movie_player video');
        if (adVideo && Number.isFinite(adVideo.duration) && adVideo.duration > 0) {
          adDurMs = String(Math.round(adVideo.duration * 1000));
        }
      }
      window.__appAdInfo = showing ?
        String(Date.now() - adShowSince) + ',' + adSkipSeen + ',' + adDurMs : '';
      if (!diagT0 || Date.now() - diagT0 > 60000) {
        clearInterval(adSkipTimer);
        return;
      }
      if (!showing) return;
      const buttons = document.querySelectorAll('.ytp-ad-skip-button-modern,' +
        '.ytp-ad-skip-button,.ytp-ad-skip-button-container button');
      for (const btn of buttons) {
        if (btn.disabled) continue;
        const visible = typeof btn.checkVisibility === 'function' ?
          btn.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }) :
          btn.getClientRects().length > 0;
        if (!visible) continue;
        adSkipSeen = 1;
        if (adSkipClicks >= 3) break;
        btn.click();
        adSkipClicks++;
        diagLog('ad skip clicked #' + adSkipClicks + ' <' + String(btn.className) +
          '> t=' + (Date.now() - diagT0) + 'ms');
        break;
      }
    }, 250);
    const playerOf = () => document.getElementById('movie_player');
    const adShowing = () => playerOf()?.classList.contains('ad-showing') === true;
    const seekSource = seconds => {
      const player = playerOf();
      if (player && typeof player.seekTo === 'function' && Number.isFinite(seconds)) {
        try { player.seekTo(seconds, true); } catch (_) {}
      }
    };
    let refillTimer;
    window.appRequestMore = (seconds, refill = false, live = false) => {
      const player = playerOf();
      if (!player || typeof player.seekTo !== 'function' || !Number.isFinite(seconds)) return;
      // 直播不做 seekTo：live 播放器 seek 后从新位置重新 append，会与探针
      // videoEnd 产生 0.14s 以上缺口，makePacket 容差放行前直接死锁断流
      // （r21 实测所有直播恰好在首次 demand 后冻结在 2 个分片）。直播靠
      // refill 保持页面播放器在 live edge 持续 append 即可。
      if (!live) seekSource(seconds);
      if (refill) {
        try { player.playVideo(); } catch (_) {}
        clearTimeout(refillTimer);
        refillTimer = setTimeout(() => {
          const current = playerOf();
          if (current && !adShowing()) {
            try { current.pauseVideo(); } catch (_) {}
          }
        }, 1800);
      }
    };
    window.appSeekSourceForQuality = seconds => seekSource(seconds);
    window.appIdleSource = () => {
      const player = playerOf();
      if (player) {
        try { player.pauseVideo(); } catch (_) {}
      }
    };
    window.appCommitBackground = () => {
      window.appIdleSource();
      return true;
    };
    const qualityTokens = ['highres', 'hd2160', 'hd1440', 'hd1080', 'hd720',
      'large', 'medium', 'small', 'tiny'];
    const qualityHeights = [4320, 2160, 1440, 1080, 720, 480, 360, 240, 144];
    const preferredQuality = params.get('appQuality') || globalThis.appPreferredQuality || '';
    let selectedQuality = '';
    let qualities = [];
    let videoFormats = [];
    const qualityOfFormat = (fmt) => {
      if (typeof fmt?.quality === 'string' && qualityTokens.includes(fmt.quality)) {
        return fmt.quality;
      }
      const w = Number(fmt?.width) || 0;
      const h = Number(fmt?.height) || 0;
      if (w <= 0 || h <= 0) return '';
      const shortSide = Math.min(w, h);
      const longSide = Math.max(w, h);
      const nominalHeight = Math.max(shortSide, longSide * 9 / 16);
      const idx = qualityHeights.findIndex(level => nominalHeight >= level * 0.96);
      return idx >= 0 ? qualityTokens[idx] : '';
    };
    const readAdaptiveVideoFormats = () => {
      const player = playerOf();
      const resp = player?.getPlayerResponse?.() || globalThis.ytInitialPlayerResponse;
      const raw = resp?.streamingData?.adaptiveFormats;
      if (!Array.isArray(raw) || !raw.length) return [];
      const seen = new Set();
      const result = [];
      for (const item of raw) {
        const itag = Number(item?.itag) || 0;
        if (itag <= 0 || seen.has(itag)) continue;
        const mime = typeof item?.mimeType === 'string' ? item.mimeType : '';
        const containerMatch = /^video\/(mp4|webm)\b/i.exec(mime);
        if (!containerMatch) continue;
        const container = containerMatch[1].toLowerCase();
        let codec = '';
        if (/\bavc[13]\b/i.test(mime)) codec = 'avc';
        else if (/\b(vp0?9|vpc1)\b/i.test(mime)) codec = 'vp9';
        else if (/\bav01\b/i.test(mime)) codec = 'av1';
        if (!codec) continue;
        const quality = qualityOfFormat(item);
        if (!quality) continue;
        seen.add(itag);
        const h = Number(item?.height) || qualityHeights[qualityTokens.indexOf(quality)] || 0;
        const fps = Number(item?.fps) || 30;
        const transfer = String(item?.colorInfo?.transferCharacteristics || '');
        const qualityLabel = String(item?.qualityLabel || '');
        const hdr = /PQ|HLG|SMPTEST2084|ARIB_STD_B67/i.test(transfer) || /\bHDR\b/i.test(qualityLabel);
        const lastModified = item?.lastModified !== undefined && item?.lastModified !== null
          ? String(item.lastModified) : '';
        const xtags = typeof item?.xtags === 'string' ? item.xtags : '';
        result.push({ itag, quality, qualityLabel, height: h, fps, codec, container, hdr, lastModified, xtags });
      }
      return result;
    };
    const refreshVideoFormats = () => {
      const parsed = readAdaptiveVideoFormats();
      if (parsed.length && parsed.length !== videoFormats.length) {
        videoFormats = parsed;
      }
      const merged = new Set(qualities);
      for (const fmt of videoFormats) {
        merged.add(fmt.quality);
      }
      const ordered = qualityTokens.filter(level => merged.has(level));
      if (ordered.length && ordered.join(',') !== qualities.join(',')) {
        qualities = ordered;
      }
    };
    const selectQuality = () => {
      refreshVideoFormats();
      const player = playerOf();
      if (!player || typeof player.getAvailableQualityLevels !== 'function') return;
      const available = player.getAvailableQualityLevels();
      if (!Array.isArray(available) || !available.length) return;
      const merged = new Set(qualities);
      for (const level of available) {
        if (qualityTokens.includes(level)) merged.add(level);
      }
      const allowed = qualityTokens.filter(level => merged.has(level));
      if (allowed.length && allowed.join(',') !== qualities.join(',')) {
        qualities = allowed;
      }
      if (!preferredQuality || preferredQuality === 'auto') return;
      const index = qualityTokens.indexOf(preferredQuality);
      if (index < 0) return;
      const selected = qualityTokens.slice(index).find(level => available.includes(level));
      if (selected && selected !== selectedQuality && typeof player.setPlaybackQualityRange === 'function') {
        try {
          player.setPlaybackQualityRange(selected, selected);
          selectedQuality = selected;
          const appliedHeight = qualityHeights[qualityTokens.indexOf(selected)];
          // 目标档位不可用时会回退到最近的较低档；同步采集高度，避免滚动采集一直等待而卡死。
          if (window.appRequestedVideoHeight > 0 && window.appRequestedVideoHeight !== appliedHeight) {
            window.appRequestedVideoHeight = appliedHeight;
          }
        } catch (_) {}
      }
    };
    addEventListener('loadedmetadata', selectQuality, true);
    addEventListener('canplay', selectQuality, true);
    addEventListener('playing', selectQuality, true);
    let autoplayStarted = false;
    const autoplayTimer = setInterval(() => {
      const player = playerOf();
      if (!player || typeof player.getPlayerState !== 'function') return;
      const video = document.querySelector('#movie_player video');
      if (video) video.muted = true;
      if (!player.getPlayerResponse?.()?.videoDetails) return;
      const state = player.getPlayerState();
      if (state === 1 || state === 3) autoplayStarted = true;
      if (autoplayStarted) {
        clearInterval(autoplayTimer);
        return;
      }
      try { player.playVideo(); } catch (_) {}
    }, 400);
    let videoError = 0;
    addEventListener('error', event => {
      const target = event.target;
      if (target instanceof HTMLVideoElement && target.closest('#movie_player') && !adShowing()) {
        videoError = target.error?.code || 0;
      }
    }, true);
    window.videoLinkPlayer = {
      state() {
        const player = playerOf();
        const ready = !!(player && typeof player.getPlayerState === 'function' &&
          player.getPlayerResponse?.()?.videoDetails);
        if (ready) selectQuality();
        refreshVideoFormats();
        let error = videoError;
        if (ready && !error) {
          const status = player.getPlayerResponse?.()?.playabilityStatus?.status;
          if (status === 'ERROR' || status === 'LOGIN_REQUIRED') error = 150;
          else if (status === 'UNPLAYABLE' || status === 'LIVE_STREAM_OFFLINE') error = 100;
        }
        return { ready, state: ready ? player.getPlayerState() ?? -1 : -1,
          seconds: ready ? player.getCurrentTime?.() || 0 : 0,
          duration: ready ? player.getDuration?.() || 0 : 0,
          error, rate: ready ? player.getPlaybackRate?.() || 1 : 1,
          rates: ready ? player.getAvailablePlaybackRates?.() || [1] : [1],
          captionSize: -9, qualities, videoFormats, pipReady: false, videoCodec: 'avc',
          pipStatus: '', pipDetail: '', pipSequence: 0 };
      },
      toggle() {
        const player = playerOf();
        if (!player) return false;
        const state = player.getPlayerState?.();
        if (state === 1 || state === 3) player.pauseVideo();
        else player.playVideo();
        return true;
      },
      setPlaying(playing) {
        const player = playerOf();
        if (!player) return false;
        const state = player.getPlayerState?.();
        if (playing && state !== 1 && state !== 3) player.playVideo();
        if (!playing && (state === 1 || state === 3)) player.pauseVideo();
        return true;
      },
      setRate(rate) {
        const player = playerOf();
        if (!player || !(player.getAvailablePlaybackRates?.() || []).includes(rate)) return false;
        player.setPlaybackRate(rate);
        return true;
      },
      seek(seconds) { seekSource(seconds); return true; },
      setCaptionSize() { return false; },
      requestPip() {}
    };
  }

  const limit = 12 * 1024 * 1024;
  const tracks = { audio: [], video: [] };
  const sizes = { audio: 0, video: 0 };
  let stopped = false;

  function stopCapture() {
    stopped = true;
    tracks.audio = [];
    tracks.video = [];
  }

  function accept(kind, bytes) {
    if (stopped || (kind !== 'audio' && kind !== 'video') || !(bytes instanceof ArrayBuffer) ||
        bytes.byteLength === 0) return;
    if (bytes.byteLength >= 8 && ascii(new Uint8Array(bytes), 4) === 'ftyp') {
      if (isWatchSource && diagT0) {
        diagLog('capture reset kind=' + kind + ' bytes=' + bytes.byteLength);
      }
      tracks[kind] = [];
      sizes[kind] = 0;
    }
    if (sizes[kind] + bytes.byteLength > limit) return;
    tracks[kind].push(new Uint8Array(bytes));
    sizes[kind] += bytes.byteLength;
  }

  function installCapture() {
    const kinds = new WeakMap();
    const source = MediaSource.prototype;
    const sourceBuffer = SourceBuffer.prototype;
    const add = source.addSourceBuffer;
    const append = sourceBuffer.appendBuffer;
    const changeType = sourceBuffer.changeType;
    const kind = type => /^video\/mp4;.*avc[13]/i.test(type) ? 'video' :
      /^audio\/mp4;.*mp4a/i.test(type) ? 'audio' : undefined;

    // Keep both test tracks in ISO BMFF. This runs only in the diagnostic clip.
    if (isClip) {
      const otherAudio = type => /^audio\/webm/i.test(type) || /^audio\/mp4;[^]*opus/i.test(type);
      const isTypeSupported = MediaSource.isTypeSupported;
      MediaSource.isTypeSupported = function(type) {
        return !otherAudio(type) && isTypeSupported.call(this, type);
      };
      const canPlayType = HTMLMediaElement.prototype.canPlayType;
      HTMLMediaElement.prototype.canPlayType = function(type) {
        return otherAudio(type) ? '' : canPlayType.call(this, type);
      };
    }
    source.addSourceBuffer = function(type) {
      const track = add.call(this, type);
      kinds.set(track, kind(type));
      return track;
    };
    if (changeType) {
      sourceBuffer.changeType = function(type) {
        changeType.call(this, type);
        kinds.set(this, kind(type));
      };
    }
    sourceBuffer.appendBuffer = function(data) {
      const part = kinds.get(this);
      if (isWatchSource && diagT0 && diagAppends < 36) {
        diagAppends++;
        diagLog('append#' + diagAppends + ' t=' + (Date.now() - diagT0) + 'ms kind=' +
          (part || '?') + ' bytes=' + data.byteLength + ' ad=' +
          (document.getElementById('movie_player')?.classList.contains('ad-showing') ? 1 : 0));
        if (diagAppends === 1) diagDumpBaseJs();
      }
      append.call(this, data);
      if ((isClip || isWatchSource) && rolling &&
          document.getElementById('movie_player')?.classList.contains('ad-showing')) return;
      if (!part || (audioRelay && part !== 'audio') || stopped || data.byteLength === 0 || data.byteLength > limit) return;
      const view = ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength) :
        new Uint8Array(data);
      const bytes = view.slice().buffer;
      if (isClip) parent.postMessage({ appTestTrack: part, bytes }, appOrigin, [bytes]);
      else accept(part, bytes);
    };
  }

  if (isClip || isWatchSource || location.href === testPage) {
    installCapture();
    addEventListener('encrypted', () => {
      stopCapture();
      if (isClip) parent.postMessage({ appEncryptedProbe: true }, appOrigin);
    }, true);
  }
  if (!isPlayer && !isWatchSource) return;
  if (isPlayer) {
    addEventListener('message', event => {
      const frame = document.querySelector('#player');
      if (event.origin !== 'https://www.youtube.com' || !frame || event.source !== frame.contentWindow ||
          !isEmbed(new URL(frame.src).pathname)) return;
      if (event.data?.appEncryptedProbe) stopCapture();
      if (event.data?.appTestTrack) accept(event.data.appTestTrack, event.data.bytes);
    });
  }

  function ascii(bytes, start) {
    return String.fromCharCode(...bytes.subarray(start, start + 4));
  }
  function view(bytes) {
    return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }
  function concat(parts) {
    const result = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
    let offset = 0;
    for (const part of parts) {
      result.set(part, offset);
      offset += part.length;
    }
    return result;
  }
  function box(type, parts) {
    const data = concat([new Uint8Array(8), ...parts]);
    view(data).setUint32(0, data.length);
    for (let n = 0; n < 4; n++) data[4 + n] = type.charCodeAt(n);
    return data;
  }
  function parse(bytes, start = 0, allowPartial = false) {
    const result = [];
    for (let offset = start; offset < bytes.length;) {
      if (bytes.length - offset < 8 && allowPartial) break;
      const size = view(bytes).getUint32(offset);
      if (size < 8) throw Error('Unsupported box size');
      if (offset + size > bytes.length) {
        if (allowPartial) break;
        throw Error('Incomplete box');
      }
      result.push({ type: ascii(bytes, offset + 4), data: bytes.subarray(offset, offset + size) });
      offset += size;
    }
    return result;
  }
  function one(boxes, type) {
    const matches = boxes.filter(item => item.type === type);
    if (matches.length !== 1) throw Error('Expected one ' + type);
    return matches[0].data;
  }
  function children(data) { return parse(data, 8); }
  function setDuration(data, shortOffset, longOffset, ticks) {
    if (!Number.isSafeInteger(ticks) || ticks < 0) throw Error('Invalid media duration');
    if (data[8] === 1) {
      view(data).setBigUint64(longOffset, BigInt(ticks));
    } else {
      if (ticks > 0xffffffff) throw Error('Duration needs a 64-bit box');
      view(data).setUint32(shortOffset, ticks);
    }
  }

  function fragmentDuration(frag, tfhd, trex) {
    const fields = view(tfhd).getUint32(8);
    const defaultDuration = fields & 8 ? view(tfhd).getUint32(16 + (fields & 2 ? 4 : 0)) :
      view(trex).getUint32(20);
    let duration = 0;
    for (const { type, data } of frag) {
      if (type !== 'trun') continue;
      const entries = view(data);
      const flags = entries.getUint32(8);
      const count = entries.getUint32(12);
      if (count > 65536) throw Error('Too many samples in a fragment');
      if (!(flags & 0x100)) {
        duration += count * defaultDuration;
        continue;
      }
      const start = 16 + ((flags & 1) ? 4 : 0) + ((flags & 4) ? 4 : 0);
      const size = 4 + ((flags & 0x200) ? 4 : 0) + ((flags & 0x400) ? 4 : 0) + ((flags & 0x800) ? 4 : 0);
      if (start + count * size > data.length) throw Error('Invalid sample duration table');
      for (let n = 0; n < count; n++) duration += entries.getUint32(start + n * size);
    }
    if (!duration) throw Error('Missing sample duration');
    return duration;
  }

  function setTrackDuration(track, seconds, movieTicks) {
    setDuration(track.clock, 24, 32, Math.ceil(seconds * track.scale));
    setDuration(track.header, 28, 36, movieTicks);
    const edit = children(track.trak).find(item => item.type === 'edts');
    if (edit) {
      const list = one(children(edit.data), 'elst');
      const data = view(list);
      const count = data.getUint32(12);
      const long = list[8] === 1;
      const stride = long ? 20 : 12;
      if (!count || 16 + count * stride > list.length) throw Error('Invalid edit list');
      let remaining = movieTicks;
      for (let n = 0; n < count; n++) {
        const offset = 16 + n * stride;
        const previous = long ? Number(data.getBigUint64(offset)) : data.getUint32(offset);
        const duration = n === count - 1 ? remaining : Math.min(remaining, previous);
        setDuration(list, offset, offset, duration);
        remaining -= duration;
      }
    }
  }

  function readTrack(bytes, id, kind) {
    const stream = parse(bytes, 0, true);
    const init = children(one(stream, 'moov'));
    if (init.some(item => item.type === 'pssh')) throw Error('Encrypted initialization');
    const trak = one(init, 'trak').slice();
    const header = one(children(trak), 'tkhd');
    const idOffset = header[8] === 1 ? 28 : 20;
    const oldId = view(header).getUint32(idOffset);
    view(header).setUint32(idOffset, id);
    const media = children(one(children(trak), 'mdia'));
    const handler = one(media, 'hdlr');
    if (ascii(handler, 16) !== (kind === 'video' ? 'vide' : 'soun')) throw Error('Wrong track type');
    const table = children(one(children(one(media, 'minf')), 'stbl'));
    const description = parse(one(table, 'stsd'), 16);
    if (!description.length || description.some(entry =>
        !(kind === 'video' ? ['avc1', 'avc3'] : ['mp4a']).includes(entry.type))) throw Error('Unsupported sample format');
    const clock = one(media, 'mdhd');
    const scale = view(clock).getUint32(clock[8] === 1 ? 28 : 20);
    if (!scale) throw Error('Missing track time scale');
    const trex = one(children(one(init, 'mvex')), 'trex').slice();
    if (view(trex).getUint32(12) !== oldId) throw Error('Invalid fragment defaults');
    view(trex).setUint32(12, id);
    const parts = [];
    for (let n = 0; n + 1 < stream.length; n++) {
      if (stream[n].type !== 'moof') continue;
      if (stream[n + 1].type !== 'mdat') throw Error('Missing fragment payload');
      const moof = stream[n].data.slice();
      const frag = children(one(children(moof), 'traf'));
      if (frag.some(item => ['senc', 'saiz', 'saio'].includes(item.type))) throw Error('Encrypted media fragment');
      const head = one(frag, 'tfhd');
      if ((view(head).getUint32(8) & 1) !== 0 || view(head).getUint32(12) !== oldId ||
          !frag.some(item => item.type === 'trun' && (view(item.data).getUint32(8) & 1) !== 0)) {
        throw Error('Unsupported sample offsets');
      }
      view(head).setUint32(12, id);
      const tfdt = one(frag, 'tfdt');
      const time = tfdt[8] === 1 ? Number(view(tfdt).getBigUint64(12)) : view(tfdt).getUint32(12);
      if (!Number.isSafeInteger(time)) throw Error('Invalid fragment timestamp');
      const at = time / scale;
      if (!rolling && parts.length && parts[parts.length - 1].at >= at) throw Error('Discontinuous fragment timestamps');
      const end = (time + fragmentDuration(frag, head, trex)) / scale;
      parts.push({ at, end, moof, mdat: stream[n + 1].data,
        offset: stream[n].data.byteOffset - bytes.byteOffset });
      n++;
    }
    if (rolling) parts.sort((left, right) => left.at - right.at);
    const ordered = rolling ? parts.filter((part, index) => !index || part.at !== parts[index - 1].at) : parts;
    return { stream, init, trak, trex, parts: ordered, clock, header, scale, bytes };
  }

  window.appFragmentProbe = {
    state() { return { audioBytes: sizes.audio, videoBytes: sizes.video, stopped, error: this.error || '' }; },
    prepare() {
      if (this.output) return this.output.length;
      if (stopped || !sizes.audio || !sizes.video) return 0;
      try {
        const video = readTrack(concat(tracks.video), 1, 'video');
        const audio = readTrack(concat(tracks.audio), 2, 'audio');
        if (!video.parts.length || !audio.parts.length) return 0;
        const end = Math.min(video.parts[video.parts.length - 1].end, audio.parts[audio.parts.length - 1].end);
        if (end < 20 || video.parts[0].at > 1 || audio.parts[0].at > 1) return 0;
        const mvhd = one(video.init, 'mvhd').slice();
        const movieScale = view(mvhd).getUint32(mvhd[8] === 1 ? 28 : 20);
        if (!movieScale) throw Error('Missing movie time scale');
        const ticks = Math.ceil(end * movieScale);
        setDuration(mvhd, 24, 32, ticks);
        setTrackDuration(video, end, ticks);
        setTrackDuration(audio, end, ticks);
        view(mvhd).setUint32(mvhd.length - 4, 3);
        const duration = new Uint8Array(8);
        view(duration).setUint32(4, ticks);
        const mvex = box('mvex', [box('mehd', [duration]), video.trex, audio.trex]);
        const moov = box('moov', [mvhd, video.trak, audio.trak, mvex]);
        const fragments = [...video.parts, ...audio.parts].filter(part => part.at < end).sort((a, b) => a.at - b.at);
        const result = [one(video.stream, 'ftyp'), moov];
        fragments.forEach((part, index) => {
          view(one(children(part.moof), 'mfhd')).setUint32(12, index + 1);
          result.push(part.moof, part.mdat);
        });
        this.output = concat(result);
        stopCapture();
        this.error = '';
        return this.output.length;
      } catch (error) {
        this.error = String(error.message);
        return 0;
      }
    },
    read(offset, length) { return this.output?.slice(offset, offset + length).buffer; }
  };
  if (!rolling) return;
  let sequence = 0;
  let moofSequence = 1;
  let videoEnd = 0;
  let audioEnd = 0;
  let lastDemand = 0;
  let lastDemandAt = 0;
  let peakDuration = 0;
  let initial = true;
  let packet;
  let done = false;
  let audioStats;
  let audioSegments = 0;
    let qualitySeekAt = 0;
    let qualityWait = "";
    let qualityMismatchAt = 0;
    let liveMode = false;
    // 中继（重标记）时间线游标：发布链按内容时长累加、不含捕获侧空洞。
    // relayVideoEnd 恒等于「已发布内容的合成时间线终点」，与
    // FragmentPlaylist 的 sourceEnd（T0 + Σseconds）严格一致。
    let relayVideoEnd = 0;
    let relayAudioEnd = 0;

  if (audioRelay) {
    addEventListener('message', event => {
      const frame = document.querySelector('#player');
      if (frame && event.source === frame.contentWindow && event.origin === 'https://www.youtube.com' &&
          event.data?.appAudioOnlyStats) audioStats = event.data.appAudioOnlyStats;
    });
  }

  function trimTrack(track, kind, previousEnd) {
    const remaining = track.parts.filter(part => part.end > previousEnd + 0.001);
    const next = remaining.reduce((offset, part) => Math.min(offset, part.offset), Infinity);
    const movie = one(track.stream, 'moov');
    const last = track.stream[track.stream.length - 1];
    const unprocessed = last.data.byteOffset - track.bytes.byteOffset + (last.type === 'moof' ? 0 : last.data.length);
    const offset = Number.isFinite(next) ? next : unprocessed;
    const keep = [one(track.stream, 'ftyp'), movie, track.bytes.subarray(offset),
      ...tracks[kind].slice(track.chunkCount)];
    tracks[kind] = keep;
    sizes[kind] = keep.reduce((total, bytes) => total + bytes.length, 0);
  }

  // 就地改写分片 tfdt 基准媒体时间：v1 在偏移 12 用 BigUint64，v0 用 Uint32
  // （与 readTrack 读取侧 761-762 行对称）。deltaSeconds 为中继时间线相对
  // 内容时间线的偏移，按轨道 timescale 取整。moof 为 slice 副本，不影响
  // 原始 MSE 存储与后续 readTrack 重解析。
  function restampPart(part, scale, deltaSeconds) {
    const tfdt = one(children(one(children(part.moof), 'traf')), 'tfdt');
    const data = view(tfdt);
    const delta = Math.round(deltaSeconds * scale);
    if (tfdt[8] === 1) {
      data.setBigUint64(12, BigInt(Number(data.getBigUint64(12)) + delta));
    } else {
      data.setUint32(12, data.getUint32(12) + delta);
    }
  }

  function makeAudioPacket(duration) {
    const audio = readTrack(concat(tracks.audio), 2, 'audio');
    audio.chunkCount = tracks.audio.length;
    if (initial) {
      if (!audio.parts.length) return;
      audioEnd = audio.parts[0].at;
      const mvhd = one(audio.init, 'mvhd').slice();
      setDuration(mvhd, 24, 32, 0);
      view(mvhd).setUint32(mvhd.length - 4, 3);
      setDuration(audio.header, 28, 36, 0);
      setDuration(audio.clock, 24, 32, 0);
      const trak = box('trak', children(audio.trak).filter(item => item.type !== 'edts').map(item => item.data));
      packet = { init: true, seconds: 0, end: false, timelineStart: audioEnd, bytes: concat([one(audio.stream, 'ftyp'),
        box('moov', [mvhd, trak, box('mvex', [audio.trex])])]) };
      return;
    }
    const parts = audio.parts.filter(part => part.at >= audioEnd - 0.045 && part.end > audioEnd + 0.02);
    const first = parts[0];
    if (!first || first.at > audioEnd + 0.18 || first.end - audioEnd > 20) return;
    view(one(children(first.moof), 'mfhd')).setUint32(12, moofSequence++);
    // 媒体包携带真实时间线起点：直播跳变后首个媒体分片可能晚于 init 包
    // 发布的 timelineStart，页面据此对齐 FragmentPlaylist 合成时间线。
    packet = {init:false, seconds:first.end - audioEnd, end:first.end >= duration - 0.25,
      bytes:concat([first.moof, first.mdat]), cut:first.end, audioCursor:first.end,
      timelineStart:first.at, audio };
  }

  function makePacket(duration) {
    if (packet || stopped || done || !sizes.audio) return;
    if (audioRelay) {
      makeAudioPacket(duration);
      return;
    }
    if (!sizes.video) return;
    if (Number.isFinite(duration) && duration > peakDuration) peakDuration = duration;
    if (!initial && peakDuration > 0 && videoEnd >= peakDuration - 0.65 && audioEnd >= peakDuration - 0.65) {
      // IFrame duration may be rounded upward relative to both encoded tracks.
      packet = { finish:true, init:false, seconds:0, end:true, bytes:new Uint8Array(0) };
      return;
    }
    const video = readTrack(concat(tracks.video), 1, 'video');
    const audio = readTrack(concat(tracks.audio), 2, 'audio');
    // The embed can append a low-resolution startup representation before the
    // quality request takes effect. Publish only the requested representation.
    // A mismatch persisting >8s means the page cannot apply the requested
    // quality (live ABR ignores setPlaybackQualityRange etc.): accept the
    // captured quality and keep publishing — low-res mpv beats no mpv. The
    // page-side selectQuality() only resyncs to the applied (captured) height,
    // so this settles instead of flapping.
    const requestedHeight = window.appRequestedVideoHeight;
    if (requestedHeight > 0) {
      const header = view(video.header);
      const width = header.getUint32(header.byteLength - 8) / 65536;
      const height = header.getUint32(header.byteLength - 4) / 65536;
      const shortSide = Math.min(width, height);
      const longSide = Math.max(width, height);
      const nominalHeight = Math.max(shortSide, longSide * 9 / 16);
      const quality = [4320, 2160, 1440, 1080, 720, 480, 360, 240, 144]
        .find(level => nominalHeight >= level * 0.96);
      if (quality !== requestedHeight) {
        if (!qualityMismatchAt) {
          qualityMismatchAt = Date.now();
        } else if (Date.now() - qualityMismatchAt > 8000) {
          qualityMismatchAt = 0;
          window.appRequestedVideoHeight = quality || 0;
          diagLog('rolling quality gate accepted capture=' + (quality || 0) +
              ' requested=' + requestedHeight);
        }
      } else {
        qualityMismatchAt = 0;
      }
      if (quality !== window.appRequestedVideoHeight) {
        qualityWait = 'capture=' + (quality || 0);
        return;
      }
    }
    video.chunkCount = tracks.video.length;
    audio.chunkCount = tracks.audio.length;
    if (initial) {
      if (!video.parts.length || !audio.parts.length) return;
      const target = window.appRequestedVideoStart;
      if (requestedHeight > 0 && target >= 0 &&
          (video.parts[0].at > target + 0.35 || audio.parts[0].at > target + 0.35)) {
        if (Date.now() - qualitySeekAt >= 6000) {
          qualitySeekAt = Date.now();
          window.appSeekSourceForQuality?.(Math.max(0, target - 12));
        }
        qualityWait = 'capture begins at ' + Math.round(video.parts[0].at) + '/' + Math.round(audio.parts[0].at);
        return;
      }
      qualityWait = '';
      videoEnd = video.parts[0].at;
      audioEnd = audio.parts[0].at;
      relayVideoEnd = videoEnd;
      relayAudioEnd = audioEnd;
      const mvhd = one(video.init, 'mvhd').slice();
      setDuration(mvhd, 24, 32, 0);
      view(mvhd).setUint32(mvhd.length - 4, 3);
      for (const track of [video, audio]) {
        setDuration(track.header, 28, 36, 0);
        setDuration(track.clock, 24, 32, 0);
        track.trak = box('trak', children(track.trak).filter(item => item.type !== 'edts').map(item => item.data));
      }
      packet = { init: true, seconds: 0, end: false, timelineStart: videoEnd, bytes: concat([one(video.stream, 'ftyp'),
        box('moov', [mvhd, video.trak, audio.trak, box('mvex', [video.trex, audio.trex])])]) };
      return;
    }

    const nextVideo = video.parts.filter(part => part.at >= videoEnd - 0.035 && part.end > videoEnd + 0.02);
    const nextAudio = audio.parts.filter(part => part.at >= audioEnd - 0.045 && part.end > audioEnd + 0.02);
    if (!nextVideo.length) return;
    if (liveMode && nextVideo[0].at > videoEnd + 8) {
      // 直播页画质切换/追帧可能以新 init 重开 MSE 并直接落到直播边缘，捕获
      // 位置远超探针游标。8s 容差外硬等分片会永久死锁（v1.0.14 CTITV NEWS
      // 实测 init 后 0 分片、mpv 21s 超时）。跳到捕获位置续传。
      videoEnd = nextVideo[0].at - 0.001;
      audioEnd = Math.max(audioEnd, videoEnd);
      diagLog('rolling live jump to ' + Math.round(videoEnd));
    }
    if (nextVideo[0].at > videoEnd + (liveMode ? 8 : 0.14)) return;
    const audioAvailable = Math.max(audioEnd, nextAudio[nextAudio.length - 1]?.end ?? 0);
    const videoGroup = [];
    for (const part of nextVideo) {
      if (videoGroup.length && part.end - nextVideo[0].at > 8) break;
      if (part.end - nextVideo[0].at > 19 || part.end > audioAvailable + 0.2) break;
      if (videoGroup.length && part.at > videoGroup[videoGroup.length - 1].end + 0.14) break;
      videoGroup.push(part);
      if (part.end - nextVideo[0].at >= 4) break;
    }
    if (!videoGroup.length) return;
    const cut = videoGroup[videoGroup.length - 1].end;
    const audioGroup = [];
    let audioCursor = audioEnd;
    for (const part of nextAudio) {
      if (part.at >= cut || part.at > audioCursor + (liveMode ? 8 : 0.14)) break;
      audioGroup.push(part);
      audioCursor = part.end;
    }
    if (audioCursor + 0.2 < cut) return;
    // tfdt 重标记：把本组分片的时间基准平移到中继时间线（relayVideoEnd 起
    // 连续累加内容时长、不含捕获侧空洞），发布链 PTS 严格连续，mpv 不再因
    // 5-6s 内容空洞触发 audio timestamp reset。videoGap/audioGap 仍按内容
    // 时间线记录（捕获侧空洞的可见性诊断）。秒数为内容时长（cut - 组首
    // content at），中继 sourceEnd 与 FragmentPlaylist 合成时间线逐包一致，
    // alignTimeline 增量归零，r28 重建仅作兜底。
    const videoDelta = relayVideoEnd - videoGroup[0].at;
    const audioDelta = audioGroup.length ? relayAudioEnd - audioGroup[0].at : 0;
    for (const part of videoGroup) restampPart(part, video.scale, videoDelta);
    for (const part of audioGroup) restampPart(part, audio.scale, audioDelta);
    const ordered = [...videoGroup, ...audioGroup].sort((a, b) => a.at - b.at);
    const bytes = [];
    for (const part of ordered) {
      view(one(children(part.moof), 'mfhd')).setUint32(12, moofSequence++);
      bytes.push(part.moof, part.mdat);
    }
    const finished = Number.isFinite(peakDuration) && peakDuration > 0 && cut >= peakDuration - 0.3;
    // 媒体包携带真实时间线起点：直播跳变（rolling live jump）后首个媒体
    // 分片落在跳变后的位置，晚于 init 包的 timelineStart（跳变前的位置）。
    // 页面用该值把 FragmentPlaylist 的合成时间线对齐到真实内容位置。
    // 重标记后 timelineStart/relayVideoEnd 为中继时间线（含跳变则被压缩回
    // 连续位置），页面 align 天然对齐。
    packet = {init:false, seconds:cut - videoGroup[0].at, end:finished, bytes:concat(bytes),
      cut, audioCursor, video, audio, videoGap:videoGroup[0].at - videoEnd,
      timelineStart:relayVideoEnd,
      relayVideoEnd:relayVideoEnd + cut - videoGroup[0].at,
      audioGap:audioGroup.length ? audioGroup[0].at - audioEnd : 0,
      relayAudioEnd:audioGroup.length ? audioCursor + audioDelta : relayAudioEnd };
  }

  window.appRollingProbe = {
    restart(seconds) {
      if (stopped) return;
      // Keep the initialization boxes and the data collected around the resumed playhead.
      for (const kind of ['video', 'audio']) {
        if (!sizes[kind]) continue;
        try {
          const track = readTrack(concat(tracks[kind]), kind === 'video' ? 1 : 2, kind);
          track.chunkCount = tracks[kind].length;
          trimTrack(track, kind, Math.max(0, seconds - 3));
        } catch (_) {
          // A new initialization segment can still arrive from the embed.
        }
      }
      initial = true;
      done = false;
      packet = undefined;
      lastDemand = 0;
      lastDemandAt = 0;
      peakDuration = 0;
      // 中继游标清零：下一个 init 包重新对齐（requestMore 门控暂回退内容游标）。
      relayVideoEnd = 0;
      relayAudioEnd = 0;
    },
    state() { return { videoEnd, audioEnd, lastDemand, sequence, done, audioStats, audioSegments, qualityWait, error: this.error || '' }; },
    diag() {
      const r2 = (n) => Math.round(n * 100) / 100;
      const out = { initial: initial ? 1 : 0,
        packet: packet ? (packet.init ? 'init' : packet.finish ? 'finish' : 'media') : '',
        liveMode: liveMode ? 1 : 0, stopped: stopped ? 1 : 0, done: done ? 1 : 0,
        peakDuration: r2(peakDuration), videoEnd: r2(videoEnd), audioEnd: r2(audioEnd),
        relayEnd: r2(relayVideoEnd), drift: r2(videoEnd - relayVideoEnd),
        lastDemand: r2(lastDemand), sequence, moofSequence,
        sizes: { audio: sizes.audio, video: sizes.video },
        reqH: window.appRequestedVideoHeight || 0, qualityWait, error: this.error || '' };
      try {
        const v = readTrack(concat(tracks.video), 1, 'video');
        out.vParts = v.parts.length;
        out.vFirst = v.parts.length ? [r2(v.parts[0].at), r2(v.parts[0].end)] : null;
        out.vLast = v.parts.length ? [r2(v.parts[v.parts.length - 1].at), r2(v.parts[v.parts.length - 1].end)] : null;
      } catch (error) { out.vError = String(error.message || error); }
      try {
        const a = readTrack(concat(tracks.audio), 2, 'audio');
        out.aParts = a.parts.length;
        out.aFirst = a.parts.length ? [r2(a.parts[0].at), r2(a.parts[0].end)] : null;
        out.aLast = a.parts.length ? [r2(a.parts[a.parts.length - 1].at), r2(a.parts[a.parts.length - 1].end)] : null;
      } catch (error) { out.aError = String(error.message || error); }
      return out;
    },
    next(duration, live) {
      // live 必须在此设置（而非仅 requestMore）：usingFragments 在原生启动前为
      // false，requestMore 不会被调用，liveMode 恒 0，直播跳转修复无法生效
      // （LL 直播每 append 含 ftyp，轨道仅存最新段，切画质重载必然死锁）。
      liveMode = !!live;
      try {
        makePacket(duration);
        this.error = '';
        return packet ? [packet.bytes.length, packet.seconds, packet.init, packet.end,
          !packet.init && !packet.finish && !packet.video, packet.timelineStart || 0,
          packet.videoGap || 0, packet.audioGap || 0] : [];
      } catch (error) {
        this.error = String(error.message);
        return [];
      }
    },
    read(offset, length) { return packet?.bytes.slice(offset, offset + length).buffer; },
    commit() {
      if (!packet) return;
      if (packet.finish) {
        done = true;
      } else if (packet.init) {
        initial = false;
      } else {
        videoEnd = packet.cut;
        audioEnd = packet.audioCursor;
        if (packet.relayVideoEnd !== undefined) relayVideoEnd = packet.relayVideoEnd;
        if (packet.relayAudioEnd !== undefined) relayAudioEnd = packet.relayAudioEnd;
        if (packet.video) trimTrack(packet.video, 'video', videoEnd);
        else audioSegments++;
        trimTrack(packet.audio, 'audio', audioEnd);
        sequence++;
        done = packet.end;
      }
      packet = undefined;
    },
    requestMore(nativeTime, duration, live) {
      liveMode = !!live;
      const backgroundAudio = audioRelay && document.hidden;
      const lead = audioRelay && !backgroundAudio ? 13 : 46;
      // lead 门控用中继游标（nativeTime 是 mpv 在中继时间线上的播放头；
      // 重标记压缩空洞后内容游标超前中继游标，用内容游标会永久压制 demand
      // 造成断供）。target 保持内容锚定（VOD seekTo 必须落在内容时间线上）。
      const gateEnd = relayVideoEnd > 0 ? Math.max(relayVideoEnd, relayAudioEnd) : videoEnd;
      const bufferedEnd = backgroundAudio ? Math.max(videoEnd, audioEnd) : gateEnd;
      const limit = peakDuration || duration;
      // mpv 未启动（nativeTime=0）时直播仍需续源：直播游标常在 DVR 深处
      // （如 3450s），lead 门控会永久压制 demand（v1.0.14 实测 lastDemand=0
      // 卡到 21s 超时）。仅 VOD 保持原压制。
      if (stopped || done || bufferedEnd <= 0 || !limit ||
        (nativeTime > 0 ? bufferedEnd - nativeTime > lead : !live) ||
        (!live && bufferedEnd >= limit - 0.12)) return;
      if (Date.now() - lastDemandAt < (lastDemand === bufferedEnd && !live ? 6900 : 2500)) return;
      lastDemand = bufferedEnd;
      lastDemandAt = Date.now();
      const target = Math.min(limit - 0.12, (backgroundAudio ? bufferedEnd : videoEnd) + 0.16);
      if (backgroundAudio) {
        document.querySelector('#player')?.contentWindow?.postMessage(
          { appAudioOnly:true, targetMs:Math.round(target * 1000), nearEnd:limit - bufferedEnd < 25 }, 'https://www.youtube.com');
      }
      window.appRequestMore?.(target, !audioRelay && bufferedEnd - nativeTime <= 14, live);
    }
  };

})();
