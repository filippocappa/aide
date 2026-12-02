// Safari only (background.js answers no elsewhere): a held page is drawn over in its own tab instead of the tab
// going to blocked.html, which Safari left blank and stuck loading. At the start of each page it asks whether the
// page is held; background.js also says so when a page changes without loading (YouTube) or the rules change. The
// page is stopped, its videos paused, and Pebble's page put in place of it; once it's free it loads again.
(() => {
  if (window.top !== window) return;
  const api = globalThis.browser ?? globalThis.chrome;
  const said = globalThis.AideHeld;

  let ours = null;      // the <html> we put in, while a held page is shown
  let shownFor = null;  // the address it's shown for
  const media = new Set();
  let css = null;

  /** Every video and sound on the page, paused and muted, and kept so even once they're off the page. */
  function hush() {
    try { document.querySelectorAll("video, audio").forEach((m) => media.add(m)); } catch {}
    for (const m of media) { try { m.pause(); m.muted = true; } catch {} }
  }

  async function sheet() {
    if (css !== null) return css;
    try { css = await (await fetch(api.runtime.getURL("blocked.css"))).text(); } catch { css = ""; }
    return css;
  }

  function el(tag, attrs = {}, text) {
    const node = document.createElementNS("http://www.w3.org/1999/xhtml", tag);
    for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v);
    if (text != null) node.textContent = text;
    return node;
  }

  function pebble() {
    const ns = "http://www.w3.org/2000/svg";
    const svg = document.createElementNS(ns, "svg");
    svg.setAttribute("class", "pebble");
    svg.setAttribute("viewBox", "0 0 256 256");
    svg.setAttribute("aria-hidden", "true");
    const path = document.createElementNS(ns, "path");
    path.setAttribute("fill-rule", "evenodd");
    path.setAttribute("transform", "translate(128 128) scale(1.2) translate(-128 -128)");
    path.setAttribute("d", "M116 62H140A68 68 0 0 1 140 198H116A68 68 0 0 1 116 62ZM91.0 128.0H109.0A4.0 4.0 0 0 1 109.0 136.0H91.0A4.0 4.0 0 0 1 91.0 128.0ZM147.0 128.0H165.0A4.0 4.0 0 0 1 165.0 136.0H147.0A4.0 4.0 0 0 1 147.0 128.0Z");
    svg.appendChild(path);
    return svg;
  }

  async function show(hold) {
    const url = location.href;
    if (ours && shownFor === url) return;
    shownFor = url;
    try { window.stop(); } catch {}
    hush();
    const words = said.words(hold);
    const html = el("html", { lang: "en" });
    const head = el("head");
    head.appendChild(el("meta", { charset: "utf-8" }));
    head.appendChild(el("title", {}, words.headline + " · Aide"));
    const body = el("body");
    const main = el("main");
    main.appendChild(pebble());
    main.appendChild(el("h1", { id: "headline" }, words.headline));
    main.appendChild(el("p", { class: "detail" }, words.detail));
    main.appendChild(el("p", { class: "hint" }, words.hint));
    const actions = el("div", { class: "actions" });
    const close = el("button", { type: "button" }, "Close tab");
    close.addEventListener("click", () => {
      try { api.runtime.sendMessage({ type: "close" }); } catch {}
      setTimeout(() => { try { window.close(); } catch {} }, 300);
    });
    actions.appendChild(close);
    main.appendChild(actions);
    main.appendChild(el("p", { class: "page" }, url));
    body.appendChild(main);
    html.appendChild(head);
    html.appendChild(body);
    if (document.documentElement) document.replaceChild(html, document.documentElement);
    else document.appendChild(html);
    ours = html;
    document.title = words.headline + " · Aide";
    // The style: a constructed sheet (a page's own rules can't refuse it), else a <style>.
    const text = await sheet();
    try {
      const s = new CSSStyleSheet();
      s.replaceSync(text);
      document.adoptedStyleSheets = [s];
    } catch {
      head.appendChild(el("style", {}, text));
    }
    offerHome(url, actions);
  }

  /** The site's home page, when only a part of it is held. */
  async function offerHome(url, actions) {
    let home;
    try { home = new URL("/", url).href; } catch { return; }
    if (home === url) return;
    const answer = await ask(home);
    if (!answer || answer.blocked || shownFor !== url) return;
    const link = el("a", { class: "quiet", href: home }, "Go to " + new URL(home).hostname.replace(/^www\./, ""));
    actions.appendChild(link);
  }

  async function ask(url) {
    try { return await api.runtime.sendMessage({ type: "guard", url }); } catch { return null; }
  }

  async function look() {
    const answer = await ask(location.href);
    if (!answer) return;
    if (answer.blocked) show(answer);
    else if (ours) location.reload(); // free again: the page comes back
  }

  // Kept in place: the site's own scripts go on running (YouTube), so its videos stay paused and our page stays.
  setInterval(() => {
    if (!ours) return;
    hush();
    if (document.documentElement !== ours) {
      try { document.replaceChild(ours, document.documentElement); } catch {}
    }
    if (shownFor !== location.href) { shownFor = null; ours = null; look(); }
  }, 500);

  api.runtime.onMessage.addListener((m) => {
    if (!m || m.type !== "hold") return;
    const here = location.href.split("#")[0];
    if (m.url && m.url.split("#")[0] !== here) return; // a page this tab is about to leave for
    if (m.blocked) show(m);
  });
  api.storage.onChanged.addListener((changes) => { if (changes.rules && ours) look(); });
  setInterval(() => { if (ours) look(); }, 15000);
  // While a page is in view Aide hears the extension is here: Safari's alarms alone lapsed for minutes (a page read
  // a while, the Mac just awake), and Aide took the extension for off ("Safari closes in a minute").
  function stillHere() {
    if (document.visibilityState !== "visible") return;
    try { Promise.resolve(api.runtime.sendMessage({ type: "refresh" })).catch(() => {}); } catch {}
  }
  setInterval(stillHere, 30000);
  document.addEventListener("visibilitychange", stillHere);
  look();
})();
