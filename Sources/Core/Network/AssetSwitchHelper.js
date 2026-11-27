// AssetSwitchHelper.js — Executed in WKContentWorld.defaultClient ONLY on manual user tap
// STRICTLY NON-TRADING: Switches chart asset tab only. NEVER interacts with Call/Put or stake inputs.
(function(targetDisplayName, isOTC, addButtonSelector, searchInputSelector) {
  function normalize(str) {
    return String(str || "").replace(/\s+/g, " ").trim().toLowerCase();
  }

  const wanted = normalize(targetDisplayName);
  const addBtn = document.querySelector(addButtonSelector);
  if (!addBtn) {
    return { ok: false, reason: "Asset add button selector not found" };
  }
  addBtn.click();

  return new Promise(function(resolve) {
    setTimeout(function() {
      const input = document.querySelector(searchInputSelector);
      if (input) {
        const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");
        if (setter && setter.set) {
          setter.set.call(input, targetDisplayName.replace(/\s*\(OTC\)\s*/i, "").trim());
        } else {
          input.value = targetDisplayName;
        }
        input.dispatchEvent(new Event("input", { bubbles: true }));
      }

      setTimeout(function() {
        const rows = Array.from(document.querySelectorAll(".assets-table__item, [class*='asset-item'], tr"));
        for (let i = 0; i < rows.length; i++) {
          const text = normalize(rows[i].textContent);
          if (!text) continue;
          const rowHasOTC = text.indexOf("(otc)") !== -1 || text.indexOf(" otc") !== -1;
          if (rowHasOTC !== Boolean(isOTC)) continue;
          if (text.indexOf(wanted) !== -1 || text.indexOf(wanted.replace(/\s*\(otc\)/, "")) !== -1) {
            rows[i].click();
            resolve({ ok: true, matched: text });
            return;
          }
        }
        resolve({ ok: false, reason: "Matching asset row not found" });
      }, 220);
    }, 180);
  });
});
