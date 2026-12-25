// On YouTube: tells background.js which channel the video in this tab is from ("youtube.com/@name"), so a list can
// hold or let through one channel's videos (`site:youtube.com/@name`, `allow:youtube.com/@name`). YouTube changes
// page without loading one, so it looks after each of its navigations and every second; a page with no channel found
// in 6 s is reported without one (decided by its address alone). Said again when background.js asks ("whose").
(() => {
  const api = globalThis.browser ?? globalThis.chrome;
  let sent = "";
  let since = { url: location.href, at: Date.now() };

  function isVideo() { return location.pathname === "/watch" || location.pathname.startsWith("/shorts/"); }

  /** The handle in a channel link ("/@name", "https://www.youtube.com/@name/videos"), or null. */
  function handle(href) {
    if (!href) return null;
    let path;
    try { path = new URL(href, location.origin).pathname; } catch { return null; }
    const m = path.match(/^\/(@[^/]+)/);
    if (!m) return null;
    let name = m[1];
    try { name = decodeURIComponent(name); } catch {}
    return "youtube.com/" + name.toLowerCase();
  }

  function channel() {
    const selectors = location.pathname.startsWith("/shorts/")
      ? ["ytd-reel-video-renderer[is-active] ytd-channel-name a", "ytd-reel-video-renderer[is-active] a[href^='/@']",
         ".reel-video-in-sequence[is-active] a[href^='/@']", "ytd-shorts a[href^='/@']"]
      : ["ytd-watch-metadata #owner ytd-channel-name a", "ytd-watch-metadata #owner a[href^='/@']",
         "#owner ytd-channel-name a", "ytd-video-owner-renderer a[href^='/@']"];
    for (const s of selectors) {
      for (const a of document.querySelectorAll(s)) {
        const found = handle(a.getAttribute("href"));
        if (found) return found;
      }
    }
    // The first load's own data (stale after YouTube changes page, so only for the page it came with).
    if (since.first) {
      const link = document.querySelector("span[itemprop='author'] link[itemprop='url']");
      const found = link && handle(link.getAttribute("href"));
      if (found) return found;
    }
    return null;
  }

  function look() {
    const url = location.href;
    if (since.url !== url) since = { url, at: Date.now() };
    if (!isVideo()) return;
    let found = channel();
    if (!found && Date.now() - since.at < 6000) return;
    const key = url + "|" + found;
    if (key === sent) return;
    sent = key;
    try { api.runtime.sendMessage({ type: "channel", url, channel: found }).catch?.(() => {}); } catch {}
  }

  // background.js lost it (the browser had stopped it), or never heard: said again.
  api.runtime.onMessage.addListener((m, sender, reply) => {
    if (!m || m.type !== "whose") return;
    sent = "";
    look();
    reply({ here: true });
  });

  since.first = true;
  document.addEventListener("yt-navigate-finish", () => { since = { url: location.href, at: Date.now() }; setTimeout(look, 250); });
  setInterval(look, 1000);
  look();
})();
