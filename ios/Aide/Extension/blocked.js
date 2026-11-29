// The page shown instead of a held one (background.js): what holds it and till when, in Pebble's words (the Mac's
// nudge says the same). When it's free again (it ended, or Pebble opened it anyway) the page comes back by itself.
(() => {
  const api = globalThis.browser ?? globalThis.chrome;
  const url = decodeURIComponentSafe(location.hash.slice(1));
  const $ = (id) => document.getElementById(id);

  function decodeURIComponentSafe(text) {
    // The network rule puts the address after # as it was; a listener too. Only a %-encoded one needs decoding.
    if (/^https?%3A/i.test(text)) { try { return decodeURIComponent(text); } catch {} }
    return text;
  }

  function show(hold) {
    const said = globalThis.AideHeld.words(hold);
    $("headline").textContent = said.headline;
    document.title = said.headline + " · Aide";
    $("detail").textContent = said.detail;
    $("hint").textContent = said.hint;
    $("page").textContent = url;
  }

  async function check() {
    if (!url) return;
    let answer;
    try { answer = await api.runtime.sendMessage({ type: "check", url }); } catch { return; }
    if (!answer) return;
    if (!answer.blocked) {
      location.replace(url);
      return;
    }
    show(answer);
    offerHome();
  }

  /** The site's home page, when only a part of it is held. */
  async function offerHome() {
    let home;
    try { home = new URL("/", url).href; } catch { return; }
    if (home === url) return;
    let answer;
    try { answer = await api.runtime.sendMessage({ type: "check", url: home }); } catch { return; }
    const link = $("home");
    if (answer && !answer.blocked) {
      link.href = home;
      link.textContent = "Go to " + new URL(home).hostname.replace(/^www\./, "");
      link.hidden = false;
    }
  }

  $("close").addEventListener("click", () => {
    api.runtime.sendMessage({ type: "close" }).catch(() => window.close());
  });

  // New rules from Aide: maybe it's free.
  api.storage.onChanged.addListener((changes) => { if (changes.rules) check(); });
  setInterval(check, 15000);
  api.runtime.sendMessage({ type: "refresh" }).catch(() => {});
  check();
})();
