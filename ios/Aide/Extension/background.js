// Aide's browser extension (Mac/MacExtension.swift): stops the pages Aide's Screen Time holds before they load,
// and shows blocked.html instead. The rules come from Aide on the Mac: Chrome, Arc and Brave through a native
// messaging port to Aide Guard (kept open: it beats for the browser while it's open), Safari through the app
// extension's handler (a message each time). Matching is MacSites's (ScreenTime/SiteRule.swift), the same here.
(() => {
  const api = globalThis.browser ?? globalThis.chrome;
  const VERSION = api.runtime.getManifest().version;
  const HOST = "app.aide.guard";
  // Safari has no native messaging port: it answers one message at a time.
  const SAFARI = typeof api.runtime.connectNative !== "function" || /^safari-web-extension:/.test(api.runtime.getURL(""));
  const BLOCKED = api.runtime.getURL("blocked.html");

  let rules = { holds: [] };
  let port = null;
  let loaded = null;

  // MARK: Matching (MacSites)

  /** A page as host and path: "youtube.com" and "/shorts/abc" (lowercase, no www., no query, no dot at the host's
   * end: "youtube.com." is the same site), or null. */
  function pageOf(url) {
    let u;
    try { u = new URL(url); } catch { return null; }
    if (u.protocol !== "http:" && u.protocol !== "https:") return null;
    let host = u.hostname.toLowerCase().replace(/\.+$/, "");
    for (const prefix of ["www.", "m.", "mobile."]) if (host.startsWith(prefix)) host = host.slice(prefix.length);
    if (!host.includes(".")) return null;
    let path = u.pathname || "/";
    try { path = decodeURIComponent(path); } catch {}
    return pattern(host + path);
  }

  /** "youtube.com", "youtube.com/shorts", "youtube.com/" as a host and a path (null: the whole site). */
  function pattern(text) {
    text = String(text).toLowerCase();
    const slash = text.indexOf("/");
    const host = slash < 0 ? text : text.slice(0, slash);
    if (!host) return null;
    let path = slash < 0 ? null : text.slice(slash);
    if (path && path.length > 1 && path.endsWith("/")) path = path.slice(0, -1);
    return { host, path };
  }

  function takes(p, page) {
    if (!p || !(page.host === p.host || page.host.endsWith("." + p.host))) return false;
    if (p.path === null) return true;
    if (page.path === null) return false;
    if (p.path === "/") return page.path === "/";
    return page.path === p.path || page.path.startsWith(p.path + "/");
  }

  /** A YouTube video page (a watch page or a Short), whose channel decides when a list names channels. */
  function isVideo(page) {
    return page && page.host === "youtube.com" && page.path !== null
      && (page.path === "/watch" || page.path.startsWith("/watch/") || page.path.startsWith("/shorts/"));
  }

  /** A hold that names a YouTube channel ("youtube.com/@name"): its video pages wait for the channel. */
  function namesChannels(hold) {
    return [...(hold.block || []), ...(hold.allow || [])].some((s) => /^youtube\.com\/@/i.test(s));
  }

  /** The channel each video page showed ("youtube.com/@name"), from the content script (youtube.js). Kept for the
   * browser's session too: the browser stops this script when it likes, and a video whose channel was forgotten waited
   * for it for good, playing. */
  const channels = new Map();

  function learn(url, channel) {
    const key = pageKey(url);
    // None found now, but known before: Safari draws a held page over, and its channel's link goes with it.
    if (!channel && channels.get(key)) return;
    channels.delete(key);
    channels.set(key, channel);
    if (channels.size > 500) channels.delete(channels.keys().next().value);
    // One with no channel found isn't kept: next time it's looked for again.
    if (channel) api.storage.session?.set({ channels: [...channels].filter(([, c]) => c) }).catch(() => {});
  }

  function pageKey(url) {
    try { const u = new URL(url); return u.origin + u.pathname + (u.pathname === "/watch" ? "?v=" + u.searchParams.get("v") : ""); }
    catch { return url; }
  }

  /** The hold that stops this page (the one that ends last) and the site it names, or null. A video page counts as
   * its channel's too, once known (`channel`, or seen before). An `only` hold stops every page but what it allows. */
  function blockedBy(url, channel) {
    const page = pageOf(url);
    if (!page) return null;
    const known = channel !== undefined ? channel : channels.get(pageKey(url));
    const pages = [page];
    if (known && isVideo(page)) { const c = pattern(known); if (c) pages.push(c); }
    const any = (list) => (list || []).find((s) => pages.some((p) => takes(pattern(s), p)));
    const now = Date.now();
    let found = null;
    for (const hold of rules.holds || []) {
      if (hold.until != null && hold.until <= now) continue;
      let site;
      if (hold.only) {
        if (any(hold.allow)) continue;
        site = page.host;
      } else {
        site = any(hold.block);
        if (!site || any(hold.allow)) continue;
      }
      if (!found || (hold.until ?? Infinity) > (found.hold.until ?? Infinity)) found = { hold, site };
    }
    return found;
  }

  /** A video page whose channel isn't known yet, while a hold names channels: decided once youtube.js says. */
  function waitsForChannel(url) {
    const page = pageOf(url);
    if (!isVideo(page) || channels.has(pageKey(url))) return false;
    const now = Date.now();
    return (rules.holds || []).some((h) => (h.until == null || h.until > now) && namesChannels(h));
  }

  const WAIT_STEP = 4000;   // between looks at a video whose channel isn't known
  const WAIT_AT_MOST = 30000;
  /** The video each tab is waiting to know the channel of. */
  const waiting = new Map();
  const pause = (ms) => new Promise((done) => setTimeout(done, ms));

  /** youtube.js in this tab, asked to say the channel again: false when it isn't there (or the tab is frozen). */
  async function askChannel(tabId) {
    try {
      const answer = await Promise.race([api.tabs.sendMessage(tabId, { type: "whose" }), pause(2000)]);
      return !!(answer && answer.here);
    } catch { return false; }
  }

  /** Sees to it that a video waiting for its channel is decided: youtube.js is asked again; a page without it (open
   * since before the extension) is loaded again, once; and after `WAIT_AT_MOST` it's decided without the channel. */
  async function waitFor(tabId, url) {
    const key = pageKey(url);
    if (waiting.get(tabId)?.key === key) return;
    const mine = { key };
    waiting.set(tabId, mine);
    const since = Date.now();
    try {
      for (;;) {
        await pause(WAIT_STEP);
        if (waiting.get(tabId) !== mine || !waitsForChannel(url)) return;
        const tab = await api.tabs.get(tabId);
        if (!tab || !tab.url || pageKey(tab.url) !== key || tab.discarded || tab.frozen) return;
        const here = await askChannel(tabId);
        if (waiting.get(tabId) !== mine || !waitsForChannel(url)) return;
        if (Date.now() - since < WAIT_AT_MOST) {
          if (here || tab.status === "loading") continue;
          if ((reloaded.get(tabId) || 0) < Date.now() - 60000) {
            reloaded.set(tabId, Date.now());
            waiting.delete(tabId); // the page coming back waits anew
            await api.tabs.reload(tabId);
            return;
          }
        }
        learn(url, null);
        stop(tabId, url, false);
        return;
      }
    } catch {
      // The tab closed.
    } finally {
      if (waiting.get(tabId) === mine) waiting.delete(tabId);
    }
  }

  // MARK: Rules from Aide

  let profile = null; // this browser profile's own ID: each profile runs its own copy of the extension

  async function load() {
    try {
      const got = await api.storage.local.get(["rules", "profile"]);
      if (got && got.rules) rules = got.rules;
      profile = (got && got.profile) || crypto.randomUUID();
      if (!got || !got.profile) await api.storage.local.set({ profile });
    } catch {}
    try {
      const got = await api.storage.session.get("channels");
      for (const [key, channel] of (got && got.channels) || []) if (!channels.has(key)) channels.set(key, channel);
    } catch {}
  }

  function setRules(next) {
    rules = next && Array.isArray(next.holds) ? next : { holds: [] };
    api.storage.local.set({ rules, at: Date.now() }).catch(() => {});
    updateNetRules();
    sweep();
  }

  async function incognito() {
    try { return await api.extension.isAllowedIncognitoAccess(); } catch { return undefined; }
  }

  let refreshed = 0; // when a page last asked for a beat

  /** Which profile it is goes with it in the Chromium browsers, where each runs its own copy beside the others. */
  async function about() {
    const allowed = await incognito();
    if (!SAFARI && loaded) await loaded;
    return { version: VERSION, incognito: allowed, ...(SAFARI || !profile ? {} : { profile }) };
  }

  async function message(type, extra = {}) {
    const body = { type, ...await about(), ...(front === null ? {} : { front }), ...extra };
    if (SAFARI) {
      try {
        const reply = await api.runtime.sendNativeMessage(HOST, body);
        if (reply && reply.type === "rules") setRules(reply.rules);
      } catch {}
      return;
    }
    if (!port) connect();
    try { port && port.postMessage(body); } catch { port = null; }
  }

  function connect() {
    if (SAFARI || port) return;
    try {
      port = api.runtime.connectNative(HOST);
    } catch {
      port = null;
      return;
    }
    port.onMessage.addListener((m) => { if (m && m.type === "rules") setRules(m.rules); });
    port.onDisconnect.addListener(() => {
      port = null;
      setTimeout(() => message("hello"), 5000);
    });
    about().then((me) => {
      try { port && port.postMessage({ type: "hello", ...me }); } catch {}
    });
  }

  // MARK: Stopping pages

  const lastTried = new Map();

  function blockURL(url) { return BLOCKED + "#" + url; }

  const reloaded = new Map();

  function tell(url) {
    const now = Date.now();
    if ((lastTried.get(url) || 0) < now - 2000) {
      lastTried.set(url, now);
      message("tried", { url });
    }
  }

  /** `report`: a page being opened (Aide's Pebble says why), not one found by `sweep`. Safari draws the held page in
   * the tab itself (guard.js): taking the tab to blocked.html left it blank, stuck loading. A tab whose page came
   * before the extension has no guard.js: it's loaded again (once a minute at most), and the new one has. */
  function stop(tabId, url, report = true) {
    if (waitsForChannel(url)) {
      waitFor(tabId, url);
      return false;
    }
    const found = blockedBy(url);
    if (!found) return false;
    if (SAFARI) {
      const sent = api.tabs.sendMessage(tabId, { type: "hold", url, blocked: true, site: found.site, ...found.hold });
      Promise.resolve(sent).catch(() => {
        if (report || (reloaded.get(tabId) || 0) > Date.now() - 60000) return;
        reloaded.set(tabId, Date.now());
        api.tabs.reload(tabId).catch(() => {});
      });
    } else {
      api.tabs.update(tabId, { url: blockURL(url) }).catch(() => {});
    }
    if (report) tell(url);
    return true;
  }

  /** Every open tab showing a page that's held now. */
  async function sweep() {
    try {
      // Not reported: Safari's rules come back with each message, so a report here would bring Pebble up again
      // and again.
      for (const tab of await api.tabs.query({})) if (tab.url && tab.id != null) stop(tab.id, tab.url, false);
    } catch {}
  }

  /** The held sites as network rules, so a page never starts loading. Only for holds with no allow under that site
   * (an exception needs the page's path: the navigation listeners do those). */
  async function updateNetRules() {
    if (!api.declarativeNetRequest) return;
    if (SAFARI) {
      // Safari can't take a page to the extension's own: a redirect left the tab stuck, not loading, and the rule
      // outlived the hold. The navigation listeners stop pages there; any rule an older version added goes.
      try {
        const old = await api.declarativeNetRequest.getDynamicRules();
        if (old.length) await api.declarativeNetRequest.updateDynamicRules({ removeRuleIds: old.map((r) => r.id) });
      } catch {}
      return;
    }
    const now = Date.now();
    const escape = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const add = [];
    for (const hold of rules.holds || []) {
      // An allow list stops everything but a few pages: the navigation listeners do it.
      if (hold.only || (hold.until != null && hold.until <= now)) continue;
      for (const site of hold.block || []) {
        const p = pattern(site);
        if (!p) continue;
        // Its video pages wait for their channel (youtube.js).
        if (namesChannels(hold) && p.host === "youtube.com") continue;
        const excepted = (hold.allow || []).some((a) => {
          const q = pattern(a);
          return q && (q.host === p.host || q.host.endsWith("." + p.host) || p.host.endsWith("." + q.host));
        });
        if (excepted) continue;
        const tail = p.path === null ? "(:[0-9]+)?([/?#]|$)"
          : p.path === "/" ? "(:[0-9]+)?/?([?#]|$)"
          : "(:[0-9]+)?" + escape(p.path) + "([/?#]|$)";
        add.push({
          id: add.length + 1,
          priority: 1,
          action: { type: "redirect", redirect: { regexSubstitution: BLOCKED + "#\\0" } },
          condition: {
            regexFilter: "^https?://([^/?#]*\\.)?" + escape(p.host) + "\\.?" + tail,
            isUrlFilterCaseSensitive: false,
            resourceTypes: ["main_frame"],
          },
        });
      }
    }
    try {
      const old = await api.declarativeNetRequest.getDynamicRules();
      await api.declarativeNetRequest.updateDynamicRules({ removeRuleIds: old.map((r) => r.id), addRules: add.slice(0, 900) });
    } catch {}
  }

  // Each where the browser has it (Safari lacks some): a site that changes page without loading one (YouTube
  // opening a Short) comes as a history change, or as the tab's new address.
  const navigation = (event) => event?.addListener((d) => { if (d.frameId === 0) stop(d.tabId, d.url); });
  navigation(api.webNavigation?.onBeforeNavigate);
  navigation(api.webNavigation?.onHistoryStateUpdated);
  navigation(api.webNavigation?.onCommitted);
  api.tabs.onUpdated.addListener((tabId, change) => {
    if (change.url) {
      stop(tabId, change.url);
      sayFront();
    }
  });

  // MARK: The front tab
  // Which site the focused window's tab shows ("https://youtube.com/", never the page; "" for none), told to Aide
  // when it changes and with each beat: Aide counts time and free time by site, and Safari doesn't always answer
  // Aide Guard's own question (macOS's Automation prompt for it may never show).

  let front = null;

  function siteOf(url) {
    try {
      const u = new URL(url);
      return u.protocol === "http:" || u.protocol === "https:" ? u.protocol + "//" + u.hostname + "/" : "";
    } catch { return ""; }
  }

  async function sayFront() {
    let now;
    try {
      const [tab] = await api.tabs.query({ active: true, lastFocusedWindow: true });
      now = siteOf(tab && tab.url);
    } catch { return; }
    if (now === front) return;
    front = now;
    message("front");
  }

  api.tabs.onActivated?.addListener(() => sayFront());
  api.windows?.onFocusChanged?.addListener(() => sayFront());

  // The block page asks whether its page is still held, and to close its tab.
  api.runtime.onMessage.addListener((m, sender, reply) => {
    if (m && m.type === "check") {
      (loaded || Promise.resolve()).then(() => {
        const found = blockedBy(m.url);
        reply(found ? { blocked: true, site: found.site, ...found.hold } : { blocked: false });
      });
      return true;
    }
    // guard.js, as a page starts (Safari only: elsewhere the tab goes to blocked.html).
    if (m && m.type === "guard") {
      (loaded || Promise.resolve()).then(() => {
        const found = SAFARI && !waitsForChannel(m.url) ? blockedBy(m.url) : null;
        if (found && sender.tab) tell(m.url);
        reply(found ? { blocked: true, site: found.site, ...found.hold } : { blocked: false });
      });
      return true;
    }
    // youtube.js: the channel of the video a tab shows (null: none found, decide without it).
    if (m && m.type === "channel" && sender.tab && sender.tab.id != null) {
      (loaded || Promise.resolve()).then(() => {
        learn(m.url, m.channel || null);
        stop(sender.tab.id, m.url);
      });
      return false;
    }
    if (m && m.type === "close" && sender.tab && sender.tab.id != null) api.tabs.remove(sender.tab.id).catch(() => {});
    if (m && m.type === "refresh" && Date.now() - refreshed > 15000) { // a page in view: at most a beat each 15 s
      refreshed = Date.now();
      message("beat");
    }
    return false;
  });

  // Woken at least every half minute (Safari: every minute): Aide hears it's here, Safari gets the rules again.
  api.alarms.create("beat", { periodInMinutes: 0.5 });
  api.alarms.onAlarm.addListener((alarm) => {
    if (alarm.name !== "beat") return;
    message(port ? "beat" : "hello");
    if (!SAFARI) sweep(); // Safari's rules come back with the beat, and that sweeps
  });
  api.runtime.onStartup.addListener(() => message("hello"));
  api.runtime.onInstalled.addListener(() => message("hello"));

  loaded = load();
  loaded.then(() => {
    updateNetRules();
    message("hello");
    sayFront();
    sweep(); // started again in the middle of a hold: what's open is looked at at once
  });
})();
