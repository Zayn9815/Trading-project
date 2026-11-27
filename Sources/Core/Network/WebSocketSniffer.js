// WebSocketSniffer.js — Injected in WKContentWorld.page at .atDocumentStart
// STRICTLY PASSIVE READ-ONLY OBSERVER: Never mutates outbound frames, never synthesizes clicks or order actions.
(function() {
  if (window.__kryosSnifferInstalled) return;
  window.__kryosSnifferInstalled = true;

  const OriginalWebSocket = window.WebSocket;
  if (!OriginalWebSocket) return;

  function postTelemetry(payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.qxTelemetry) {
        window.webkit.messageHandlers.qxTelemetry.postMessage(payload);
      }
    } catch (_) {}
  }

  function arrayBufferToBase64(buffer) {
    const bytes = new Uint8Array(buffer);
    let binary = "";
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(binary);
  }

  function KryosWebSocketProxy(url, protocols) {
    const ws = protocols !== undefined
      ? new OriginalWebSocket(url, protocols)
      : new OriginalWebSocket(url);

    const urlStr = String(url || "");
    const isQuotexSocket = urlStr.indexOf("socket.io") !== -1 || urlStr.indexOf("qxbroker") !== -1;

    if (isQuotexSocket) {
      ws.addEventListener("open", function() {
        postTelemetry({ type: "ws_open", url: urlStr, ts: Date.now() / 1000.0 });
      });

      ws.addEventListener("close", function(ev) {
        postTelemetry({ type: "ws_close", code: ev.code || 0, ts: Date.now() / 1000.0 });
      });

      ws.addEventListener("message", function(event) {
        try {
          const data = event.data;
          if (typeof data === "string") {
            postTelemetry({ type: "text", data: data, ts: Date.now() / 1000.0 });
          } else if (data instanceof ArrayBuffer) {
            postTelemetry({ type: "binary", base64: arrayBufferToBase64(data), ts: Date.now() / 1000.0 });
          } else if (typeof Blob !== "undefined" && data instanceof Blob) {
            data.arrayBuffer().then(function(buf) {
              postTelemetry({ type: "binary", base64: arrayBufferToBase64(buf), ts: Date.now() / 1000.0 });
            }).catch(function() {});
          }
        } catch (_) {}
      });
    }

    // Outbound ws.send is left 100% untouched on the native WebSocket instance.
    return ws;
  }

  KryosWebSocketProxy.prototype = OriginalWebSocket.prototype;
  KryosWebSocketProxy.CONNECTING = OriginalWebSocket.CONNECTING;
  KryosWebSocketProxy.OPEN = OriginalWebSocket.OPEN;
  KryosWebSocketProxy.CLOSING = OriginalWebSocket.CLOSING;
  KryosWebSocketProxy.CLOSED = OriginalWebSocket.CLOSED;
  Object.defineProperty(window, "WebSocket", {
    value: KryosWebSocketProxy,
    writable: true,
    configurable: true
  });

  // Passive DOM sentiment observer (reads crowd call % bar if present; never clicks or modifies DOM)
  let lastSentimentPush = 0;
  setInterval(function() {
    const now = Date.now();
    if (now - lastSentimentPush < 4000) return;
    lastSentimentPush = now;
    try {
      const greenBar = document.querySelector(".sentiment__green, .deal-sentiment__up, [class*='sentiment'] [style*='width']");
      const titleEl = document.querySelector(".tab__label, .asset-select__title, [class*='asset-title']");
      if (greenBar && titleEl) {
        const match = (greenBar.style.width || greenBar.textContent || "").match(/(\d+(?:\.\d+)?)\s*%/);
        if (match) {
          const pct = parseFloat(match[1]);
          if (isFinite(pct) && pct >= 0 && pct <= 100) {
            postTelemetry({
              type: "dom_sentiment",
              symbol: (titleEl.textContent || "").trim(),
              callRatio: pct / 100.0,
              ts: now / 1000.0
            });
          }
        }
      }
    } catch (_) {}
  }, 4000);
})();
