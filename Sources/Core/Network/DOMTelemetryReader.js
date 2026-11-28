// DOMTelemetryReader.js — Injected in WKContentWorld.page at .atDocumentEnd
// STRICTLY PASSIVE READ-ONLY OBSERVER: Never clicks Call/Put, never modifies inputs, never mutates DOM or WS frames.
(function() {
  "use strict";
  if (window.__kryosDOMReaderInstalled) return;
  window.__kryosDOMReaderInstalled = true;

  const MIN_PUSH_INTERVAL_MS = 2000;
  const HEARTBEAT_INTERVAL_MS = 10000;
  const MAX_DEALS_SUMMARY = 6;

  function postTelemetry(payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.qxTelemetry) {
        window.webkit.messageHandlers.qxTelemetry.postMessage(payload);
      }
    } catch (_) {}
  }

  function cleanText(raw) {
    if (raw === null || raw === undefined) return "";
    return String(raw).replace(/\s+/g, " ").trim();
  }

  function isElementVisible(el) {
    if (!el || el.nodeType !== 1) return false;
    try {
      const style = window.getComputedStyle(el);
      if (!style || style.display === "none" || style.visibility === "hidden" || parseFloat(style.opacity) === 0) return false;
      const rect = el.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    } catch (_) { return false; }
  }

  function queryFirstVisible(selectors, root) {
    const scope = root || document;
    for (let i = 0; i < selectors.length; i++) {
      try {
        const nodes = scope.querySelectorAll(selectors[i]);
        for (let j = 0; j < nodes.length; j++) {
          if (isElementVisible(nodes[j])) return nodes[j];
        }
      } catch (_) {}
    }
    return null;
  }

  function queryFirstAny(selectors, root) {
    const scope = root || document;
    for (let i = 0; i < selectors.length; i++) {
      try {
        const el = scope.querySelector(selectors[i]);
        if (el) return el;
      } catch (_) {}
    }
    return null;
  }

  function readElementTextOrValue(el) {
    if (!el) return "";
    if (el.tagName === "INPUT" || el.tagName === "TEXTAREA" || el.tagName === "SELECT") return cleanText(el.value);
    return cleanText(el.textContent);
  }

  function parseLocaleNumber(text) {
    if (!text) return null;
    let cleaned = String(text).replace(/[\u00A0\s]/g, "").replace(/[^0-9.,\-]/g, "");
    if (!cleaned) return null;
    const lastComma = cleaned.lastIndexOf(",");
    const lastDot = cleaned.lastIndexOf(".");
    if (lastComma !== -1 && lastDot !== -1) {
      cleaned = lastComma > lastDot ? cleaned.replace(/\./g, "").replace(",", ".") : cleaned.replace(/,/g, "");
    } else if (lastComma !== -1) {
      const parts = cleaned.split(",");
      cleaned = (parts.length === 2 && parts[1].length <= 2) ? cleaned.replace(",", ".") : cleaned.replace(/,/g, "");
    }
    const num = Number(cleaned);
    return Number.isFinite(num) ? num : null;
  }

  const ASSET_SELECTORS = [
    ".tab.active .tab__label", ".tab--active .tab__label", ".tabs__item--active .tab__label",
    ".asset-select__button .tab__label", ".asset-select__title", ".header__asset .tab__label",
    "[class*='tab'][class*='active'] [class*='label']", "[class*='tab'][class*='active'] [class*='title']",
    "[class*='asset-select'] [class*='title']", "[class*='asset-title']", "[class*='active-asset']", ".tab__label"
  ];

  function normalizeSymbol(rawName, explicitOTC) {
    const text = cleanText(rawName);
    if (!text) return { activeAssetName: null, normalizedSymbol: null, isOTC: false };
    const isOTC = Boolean(explicitOTC || /\(\s*otc\s*\)|\botc\b|_otc\b/i.test(text));
    let base = text.replace(/\d+(?:\.\d+)?\s*%/g, "").replace(/\(\s*otc\s*\)/gi, "").replace(/\botc\b/gi, "").replace(/_otc\b/gi, "").trim();
    let compact = base.replace(/[\/\-\s]+/g, "").toUpperCase().replace(/[^A-Z0-9]/g, "");
    if (!compact) return { activeAssetName: text, normalizedSymbol: null, isOTC: isOTC };
    return {
      activeAssetName: text.replace(/\s+\d+(?:\.\d+)?\s*%$/, "").trim(),
      normalizedSymbol: isOTC ? compact + "_otc" : compact,
      isOTC: isOTC
    };
  }

  function extractActiveAsset() {
    const el = queryFirstVisible(ASSET_SELECTORS) || queryFirstAny(ASSET_SELECTORS);
    if (el) {
      const text = cleanText(el.textContent);
      let siblingOTC = false;
      try {
        const tabContainer = el.closest("[class*='tab'], [class*='asset']");
        if (tabContainer && /\botc\b/i.test(cleanText(tabContainer.textContent))) siblingOTC = true;
      } catch (_) {}
      const parsed = normalizeSymbol(text, siblingOTC);
      if (parsed.normalizedSymbol) return parsed;
    }
    try {
      const candidates = document.querySelectorAll("header span, header div, [class*='header'] span, [class*='tab'] span");
      const pairPattern = /^([A-Z]{2,5}\s*\/\s*[A-Z]{2,5}(?:\s*\(OTC\))?)$/i;
      for (let i = 0; i < candidates.length && i < 120; i++) {
        if (!isElementVisible(candidates[i])) continue;
        const txt = cleanText(candidates[i].textContent);
        if (txt.length >= 5 && txt.length <= 28 && pairPattern.test(txt)) return normalizeSymbol(txt, false);
      }
    } catch (_) {}
    return { activeAssetName: null, normalizedSymbol: null, isOTC: false };
  }

  const PRICE_SELECTORS = [
    ".chart-price", ".current-price", ".quote-value", ".price-badge", ".deal-price__value",
    "[class*='current-price']", "[class*='last-price']", "[class*='quote-price']",
    "[class*='price-label']", "[class*='price-badge']", "[data-testid*='price']", "[aria-label*='current price' i]"
  ];

  function extractDisplayedPrice() {
    for (let i = 0; i < PRICE_SELECTORS.length; i++) {
      try {
        const nodes = document.querySelectorAll(PRICE_SELECTORS[i]);
        for (let j = 0; j < nodes.length; j++) {
          const el = nodes[j];
          if (!isElementVisible(el)) continue;
          const txt = readElementTextOrValue(el);
          if (!txt || txt.indexOf("%") !== -1 || /[$€£¥₹]/.test(txt) || txt.indexOf(":") !== -1) continue;
          const val = parseLocaleNumber(txt);
          if (val !== null && val > 0 && val < 10000000) return val;
        }
      } catch (_) {}
    }
    try {
      const chartRoots = document.querySelectorAll("[class*='chart'], [id*='chart']");
      const decimalPattern = /^\d{1,6}\.\d{2,6}$/;
      for (let r = 0; r < chartRoots.length && r < 6; r++) {
        const spans = chartRoots[r].querySelectorAll("span, div");
        for (let i = 0; i < spans.length && i < 150; i++) {
          const el = spans[i];
          if (el.children.length > 0 || !isElementVisible(el)) continue;
          const txt = cleanText(el.textContent);
          if (decimalPattern.test(txt)) {
            const val = parseLocaleNumber(txt);
            if (val !== null && val > 0) return val;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  const PAYOUT_SELECTORS = [
    ".section-deal__percent", ".section-deal__payout", ".deal-profit__percent",
    ".tab.active .tab__payout", ".tab--active .tab__payout", ".asset-select__payout", ".payout-value",
    "[class*='section-deal'] [class*='percent']", "[class*='section-deal'] [class*='payout']",
    "[class*='deal-profit'] [class*='percent']", "[class*='payout']", "[data-testid*='payout']"
  ];

  function extractPayoutPercent() {
    for (let i = 0; i < PAYOUT_SELECTORS.length; i++) {
      try {
        const nodes = document.querySelectorAll(PAYOUT_SELECTORS[i]);
        for (let j = 0; j < nodes.length; j++) {
          const el = nodes[j];
          if (!isElementVisible(el)) continue;
          if (String(el.className || "").toLowerCase().indexOf("sentiment") !== -1) continue;
          const match = readElementTextOrValue(el).match(/(?:\+?\s*)(\d{2,3}(?:\.\d+)?)\s*%/);
          if (match) {
            const pct = parseFloat(match[1]);
            if (Number.isFinite(pct) && pct >= 10 && pct <= 100) return pct;
          }
        }
      } catch (_) {}
    }
    return null;
  }

  const EXPIRY_COUNTDOWN_SELECTORS = [
    ".section-deal__time .countdown", "[class*='deal-time'] [class*='countdown']",
    "[class*='expiration'] [class*='timer']", "[class*='expiry'] [class*='countdown']", "[class*='time-left']", "[class*='countdown']"
  ];
  const EXPIRY_INPUT_SELECTORS = [
    ".section-deal__time .input-control__input", ".section-deal__time input", ".section-deal__time [class*='value']",
    ".deal-time__value", ".expiration-time", "[class*='deal-time'] input", "[class*='expiration'] input",
    "[class*='expiry'] input", "[class*='section-deal'] [class*='time'] [class*='value']", "[aria-label*='expir' i]"
  ];

  function parseExpiryToSeconds(rawText, treatHHMMAsWallClock) {
    const txt = cleanText(rawText);
    if (!txt) return null;
    let m = txt.match(/\b(\d{1,2}):(\d{2}):(\d{2})\b/);
    if (m) {
      const h = parseInt(m[1], 10), min = parseInt(m[2], 10), sec = parseInt(m[3], 10);
      if (treatHHMMAsWallClock && h < 24 && min < 60 && sec < 60) {
        const now = new Date(), target = new Date(now.getTime());
        target.setHours(h, min, sec, 0);
        let diff = Math.round((target.getTime() - now.getTime()) / 1000);
        if (diff < -60) diff += 86400;
        if (diff >= 0 && diff <= 86400) return diff;
      }
      return h * 3600 + min * 60 + sec;
    }
    m = txt.match(/\b(\d{1,2}):(\d{2})\b/);
    if (m) {
      const a = parseInt(m[1], 10), b = parseInt(m[2], 10);
      if (treatHHMMAsWallClock && a < 24 && b < 60) {
        const now = new Date(), target = new Date(now.getTime());
        target.setHours(a, b, 0, 0);
        let diff = Math.round((target.getTime() - now.getTime()) / 1000);
        if (diff < -60) diff += 86400;
        if (diff >= 0 && diff <= 86400) return diff;
      }
      return a * 60 + b;
    }
    m = txt.match(/\b(\d+)\s*(s|sec|m|min|h|hr)\b/i);
    if (m) {
      const val = parseInt(m[1], 10), unit = m[2].toLowerCase();
      if (unit.startsWith("s")) return val;
      if (unit.startsWith("m")) return val * 60;
      if (unit.startsWith("h")) return val * 3600;
    }
    return null;
  }

  function extractExpiry() {
    let expiryText = null, expirySecondsRemaining = null;
    const countdownEl = queryFirstVisible(EXPIRY_COUNTDOWN_SELECTORS);
    if (countdownEl) {
      const txt = readElementTextOrValue(countdownEl);
      const secs = parseExpiryToSeconds(txt, false);
      if (secs !== null) { expiryText = txt; expirySecondsRemaining = secs; }
    }
    const inputEl = queryFirstVisible(EXPIRY_INPUT_SELECTORS) || queryFirstAny(EXPIRY_INPUT_SELECTORS);
    if (inputEl) {
      const txt = readElementTextOrValue(inputEl);
      if (txt) {
        if (!expiryText) expiryText = txt;
        if (expirySecondsRemaining === null) {
          const looksLikeDuration = /^\d{2}:\d{2}:\d{2}$/.test(txt) && txt.startsWith("00:");
          const treatAsClock = !looksLikeDuration && /^\d{2}:\d{2}$/.test(txt);
          const secs = parseExpiryToSeconds(txt, treatAsClock);
          if (secs !== null) expirySecondsRemaining = secs;
        }
      }
    }
    return { expiryText: expiryText, expirySecondsRemaining: expirySecondsRemaining };
  }

  const TIMEFRAME_SELECTORS = [
    ".chart-timeframe__current", ".timeframe-select__value", ".trading-chart-settings__item--active",
    "[class*='timeframe'][class*='active']", "[class*='timeframe'] [class*='current']",
    "[class*='timeframe'] [class*='value']", "[class*='period'][class*='active']", "[data-testid*='timeframe']"
  ];
  const TIMEFRAME_TOKEN_REGEX = /^(5s|10s|15s|30s|1m|2m|3m|5m|10m|15m|30m|1h|4h|1d)$/i;

  function extractChartTimeframe() {
    for (let i = 0; i < TIMEFRAME_SELECTORS.length; i++) {
      try {
        const nodes = document.querySelectorAll(TIMEFRAME_SELECTORS[i]);
        for (let j = 0; j < nodes.length; j++) {
          if (!isElementVisible(nodes[j])) continue;
          const txt = cleanText(nodes[j].textContent);
          if (TIMEFRAME_TOKEN_REGEX.test(txt)) return txt.toLowerCase();
        }
      } catch (_) {}
    }
    return null;
  }

  const SENTIMENT_CALL_SELECTORS = [
    ".sentiment__green", ".deal-sentiment__up", ".traders-sentiment__green", ".sentiment-bar__up",
    "[class*='sentiment'] [class*='green']", "[class*='sentiment'] [class*='up']", "[class*='sentiment'] [style*='width']"
  ];
  const SENTIMENT_PUT_SELECTORS = [
    ".sentiment__red", ".deal-sentiment__down", ".traders-sentiment__red", ".sentiment-bar__down",
    "[class*='sentiment'] [class*='red']", "[class*='sentiment'] [class*='down']"
  ];

  function extractPercentFromElement(el) {
    if (!el) return null;
    const candidates = [el.style ? el.style.width : "", el.style ? el.style.height : "", el.getAttribute ? el.getAttribute("aria-valuenow") : "", el.textContent || ""];
    for (let i = 0; i < candidates.length; i++) {
      const raw = cleanText(candidates[i]);
      if (!raw) continue;
      const match = raw.match(/(\d+(?:\.\d+)?)\s*%?/);
      if (match) {
        const pct = parseFloat(match[1]);
        if (Number.isFinite(pct) && pct >= 0 && pct <= 100) return pct / 100.0;
      }
    }
    return null;
  }

  function extractSentimentCallRatio() {
    const callRatio = extractPercentFromElement(queryFirstVisible(SENTIMENT_CALL_SELECTORS) || queryFirstAny(SENTIMENT_CALL_SELECTORS));
    if (callRatio !== null) return Math.round(callRatio * 1000) / 1000;
    const putRatio = extractPercentFromElement(queryFirstVisible(SENTIMENT_PUT_SELECTORS) || queryFirstAny(SENTIMENT_PUT_SELECTORS));
    if (putRatio !== null) return Math.round((1.0 - putRatio) * 1000) / 1000;
    return null;
  }

  const ACCOUNT_MODE_SELECTORS = [".usermenu__info-name", ".header__usermenu .usermenu__title", ".account-type", "[class*='usermenu'] [class*='name']", "[class*='account-mode']"];
  const BALANCE_SELECTORS = [".usermenu__info-balance", ".header__usermenu .usermenu__balance", ".account-balance", "[class*='usermenu'] [class*='balance']", "[class*='balance-value']"];

  function extractAccountInfo() {
    let accountMode = "unknown", displayedBalance = null;
    const modeEl = queryFirstVisible(ACCOUNT_MODE_SELECTORS) || queryFirstAny(ACCOUNT_MODE_SELECTORS);
    if (modeEl) {
      const txt = cleanText(modeEl.textContent).toLowerCase();
      if (/\b(demo|practice|training)\b/.test(txt)) accountMode = "demo";
      else if (/\b(live|real)\b/.test(txt)) accountMode = "live";
    }
    if (accountMode === "unknown") {
      try { if (String((window.location && window.location.pathname) || "").toLowerCase().indexOf("demo") !== -1) accountMode = "demo"; } catch (_) {}
    }
    const balEl = queryFirstVisible(BALANCE_SELECTORS) || queryFirstAny(BALANCE_SELECTORS);
    if (balEl) {
      const val = parseLocaleNumber(readElementTextOrValue(balEl));
      if (val !== null && val >= 0) displayedBalance = val;
    }
    return { accountMode: accountMode, displayedBalance: displayedBalance };
  }

  function extractDealsAndOpenTrades() {
    let openTradesCount = 0;
    const recentDealsSummary = [];
    const openSelectors = [".deals-list__item--active", ".trades-list__item--open", ".open-trades__item", "[class*='deals-list'] [class*='open']"];
    for (let i = 0; i < openSelectors.length; i++) {
      try { const n = document.querySelectorAll(openSelectors[i]); if (n.length > 0) { openTradesCount = n.length; break; } } catch (_) {}
    }
    const rowSelectors = [".deals-list__item", ".trades-list__item", "[class*='deals-list'] [class*='item']"];
    let rows = [];
    for (let i = 0; i < rowSelectors.length; i++) {
      try { const f = document.querySelectorAll(rowSelectors[i]); if (f.length > 0) { rows = Array.prototype.slice.call(f, 0, MAX_DEALS_SUMMARY); break; } } catch (_) {}
    }
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i];
      if (!isElementVisible(row)) continue;
      const text = cleanText(row.textContent);
      if (!text) continue;
      const cls = String(row.className || "").toLowerCase();
      const direction = (cls.indexOf("up") !== -1 || cls.indexOf("call") !== -1) ? "call" : ((cls.indexOf("down") !== -1 || cls.indexOf("put") !== -1) ? "put" : null);
      const status = (cls.indexOf("active") !== -1 || cls.indexOf("open") !== -1) ? "open" : ((cls.indexOf("win") !== -1 || /\+\s*[$€£]?\d/.test(text)) ? "win" : ((cls.indexOf("loss") !== -1 || /-\s*[$€£]?\d/.test(text)) ? "loss" : "closed"));
      const assetMatch = text.match(/([A-Z]{2,5}\s*\/\s*[A-Z]{2,5}(?:\s*\(OTC\))?)/i);
      const amountMatch = text.match(/[$€£¥₹]\s*(\d[\d.,]*)/);
      const resultMatch = text.match(/([+\-]\s*[$€£¥₹]?\s*\d[\d.,]*)/);
      recentDealsSummary.push({
        asset: assetMatch ? cleanText(assetMatch[1]) : text.slice(0, 24),
        direction: direction,
        amount: amountMatch ? parseLocaleNumber(amountMatch[1]) : null,
        resultText: resultMatch ? cleanText(resultMatch[1]) : null,
        status: status
      });
    }
    return { openTradesCount: openTradesCount, recentDealsSummary: recentDealsSummary };
  }

  function detectStatusBanners() {
    let isMarketClosedBannerVisible = Boolean(queryFirstVisible([".market-closed", ".asset-closed", "[class*='market-closed']", "[class*='asset-closed']"]));
    let isConnectionWarningVisible = Boolean(queryFirstVisible([".connection-lost", ".reconnect-banner", "[class*='reconnect']", "[class*='connection-lost']"]));
    if (!isMarketClosedBannerVisible || !isConnectionWarningVisible) {
      try {
        const banners = document.querySelectorAll("[role='alert'], [class*='alert'], [class*='banner'], [class*='toast']");
        const closedRx = /market\s+is\s+closed|asset\s+is\s+closed|trading\s+is\s+closed|closed\s+for\s+trading/i;
        const connRx = /reconnecting|connection\s+lost|no\s+internet|disconnected|network\s+error/i;
        for (let i = 0; i < banners.length && i < 40; i++) {
          if (!isElementVisible(banners[i])) continue;
          const txt = cleanText(banners[i].textContent);
          if (!txt || txt.length > 260) continue;
          if (!isMarketClosedBannerVisible && closedRx.test(txt)) isMarketClosedBannerVisible = true;
          if (!isConnectionWarningVisible && connRx.test(txt)) isConnectionWarningVisible = true;
        }
      } catch (_) {}
    }
    return { isMarketClosedBannerVisible: isMarketClosedBannerVisible, isConnectionWarningVisible: isConnectionWarningVisible };
  }

  function readDOMSnapshot() {
    const asset = extractActiveAsset();
    const displayedPrice = extractDisplayedPrice();
    const payoutPercent = extractPayoutPercent();
    const expiry = extractExpiry();
    const chartTimeframeText = extractChartTimeframe();
    const sentimentCallRatio = extractSentimentCallRatio();
    const account = extractAccountInfo();
    const deals = extractDealsAndOpenTrades();
    const banners = detectStatusBanners();

    const coreHits = [
      asset.normalizedSymbol !== null, displayedPrice !== null, payoutPercent !== null,
      expiry.expiryText !== null || expiry.expirySecondsRemaining !== null,
      chartTimeframeText !== null, sentimentCallRatio !== null,
      account.accountMode !== "unknown", account.displayedBalance !== null
    ];
    let hitCount = 0;
    for (let i = 0; i < coreHits.length; i++) { if (coreHits[i]) hitCount++; }
    const selectorHealthScore = Math.round((hitCount / coreHits.length) * 1000) / 1000;

    return {
      activeAssetName: asset.activeAssetName,
      normalizedSymbol: asset.normalizedSymbol,
      isOTC: asset.isOTC,
      displayedPrice: displayedPrice,
      payoutPercent: payoutPercent,
      expiryText: expiry.expiryText,
      expirySecondsRemaining: expiry.expirySecondsRemaining,
      chartTimeframeText: chartTimeframeText,
      sentimentCallRatio: sentimentCallRatio,
      accountMode: account.accountMode,
      displayedBalance: account.displayedBalance,
      openTradesCount: deals.openTradesCount,
      recentDealsSummary: deals.recentDealsSummary,
      isMarketClosedBannerVisible: banners.isMarketClosedBannerVisible,
      isConnectionWarningVisible: banners.isConnectionWarningVisible,
      domTimestamp: Date.now() / 1000.0,
      selectorHealthScore: selectorHealthScore
    };
  }

  let lastPushMs = 0, scheduledTimer = null;
  function pushSnapshotNow() {
    scheduledTimer = null;
    if (document.visibilityState === "hidden") return;
    lastPushMs = Date.now();
    try { postTelemetry({ type: "dom_snapshot", snapshot: readDOMSnapshot() }); } catch (_) {}
  }

  function scheduleThrottledPush() {
    if (scheduledTimer !== null) return;
    const elapsed = Date.now() - lastPushMs;
    scheduledTimer = setTimeout(pushSnapshotNow, elapsed >= MIN_PUSH_INTERVAL_MS ? 120 : MIN_PUSH_INTERVAL_MS - elapsed);
  }

  function startObserver() {
    const target = document.body || document.documentElement;
    if (!target || typeof MutationObserver === "undefined") return;
    const observer = new MutationObserver(function() { scheduleThrottledPush(); });
    observer.observe(target, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ["class", "style", "aria-valuenow", "value"] });
    setTimeout(pushSnapshotNow, 650);
    setInterval(function() {
      if (document.visibilityState === "hidden") return;
      if (Date.now() - lastPushMs >= HEARTBEAT_INTERVAL_MS) pushSnapshotNow();
    }, HEARTBEAT_INTERVAL_MS);
  }

  window.__kryosReadDOMSnapshot = function() {
    const snap = readDOMSnapshot();
    lastPushMs = Date.now();
    return snap;
  };

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", startObserver, { once: true });
  else startObserver();
})();
