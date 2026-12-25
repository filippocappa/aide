// Extension/background.js started again by the browser in the middle of a hold that names channels: what it knew is
// kept, a video whose channel it never heard is asked about again, and decided without it in the end. Time runs 100
// times faster here. node ios/Aide/ExtensionTests/channels.test.js
const fs = require("fs");
const path = require("path");
const read = (f) => fs.readFileSync(path.join(__dirname, "../Extension", f), "utf8");
const src = read("background.js");
const realTimeout = setTimeout, realNow = Date.now, start = realNow();
Date.now = () => start + (realNow() - start) * 100;
global.setTimeout = (f, ms, ...a) => realTimeout(f, (ms || 0) / 100, ...a);
const wait = (ms) => new Promise((r) => realTimeout(r, ms));
const assert = (c, m) => { if (!c) { console.error("FAIL", m); process.exitCode = 1; } else console.log("ok", m); };

const hour = 3600e3;
const study = { title: "Study", until: start + 100 * hour, strict: false, kind: "lock", block: ["youtube.com"], allow: ["youtube.com/@mkbhd"] };
const drama = { title: "Drama", until: start + 100 * hour, strict: false, kind: "lock", block: ["youtube.com/@drama"], allow: [] };
const video = (v) => "https://www.youtube.com/watch?v=" + v;
const session = {}, local = {};
const store = (data) => ({
  get: async (keys) => Object.fromEntries([].concat(keys).filter((k) => k in data).map((k) => [k, structuredClone(data[k])])),
  set: async (more) => { Object.assign(data, structuredClone(more)); },
});

/** A worker, just started, over the browser's tabs ({id: {url, status, script}}; `script` answers "whose"). */
async function worker(tabs, { safari = false } = {}) {
  const listeners = {}, updates = [], reloads = [], holds = [], posted = [];
  const on = (name) => ({ addListener: (f) => ((listeners[name] ||= []).push(f)) });
  const say = (id, url, channel) => listeners.message[0]({ type: "channel", url, channel }, { tab: { id } }, () => {});
  const api = {
    runtime: {
      getManifest: () => ({ version: "1.4.0" }),
      getURL: (p) => (safari ? "safari-web-extension://abc/" : "chrome-extension://lpbf/") + p,
      sendNativeMessage: async (h, m) => { posted.push(m); return null; },
      onMessage: on("message"), onStartup: on("startup"), onInstalled: on("installed"),
    },
    extension: { isAllowedIncognitoAccess: async () => true },
    storage: { local: store(local), session: store(session), onChanged: on("changed") },
    tabs: {
      update: async (id, u) => { updates.push([id, u.url]); if (tabs[id]) tabs[id].url = u.url; },
      get: async (id) => { if (!tabs[id]) throw new Error("no tab"); return { id, ...tabs[id] }; },
      query: async () => Object.entries(tabs).map(([id, t]) => ({ id: +id, url: t.url })),
      reload: async (id) => { reloads.push(id); tabs[id].script = tabs[id].afterReload; listeners.before[0]({ frameId: 0, tabId: id, url: tabs[id].url }); },
      sendMessage: async (id, m) => {
        if (m.type === "hold") { holds.push(id); return; }
        const t = tabs[id];
        if (m.type !== "whose" || !t || !t.script) throw new Error("nobody there");
        t.script((channel) => say(id, t.url, channel));
        return { here: true };
      },
      onUpdated: on("updated"), remove: async () => {},
    },
    webNavigation: { onBeforeNavigate: on("before"), onHistoryStateUpdated: on("history"), onCommitted: on("committed") },
    alarms: { create: () => {}, onAlarm: on("alarm") },
    declarativeNetRequest: { getDynamicRules: async () => [], updateDynamicRules: async () => {} },
  };
  if (!safari) api.runtime.connectNative = () => ({
    onMessage: { addListener: () => {} }, onDisconnect: { addListener: () => {} }, postMessage: (m) => posted.push(m),
  });
  delete global.browser; delete global.chrome;
  global[safari ? "browser" : "chrome"] = api;
  new Function(src)();
  await wait(20);
  return { listeners, updates, reloads, holds, posted, say };
}

(async () => {
  local.rules = { holds: [study, drama] };

  // Heard once, kept for the next worker.
  let w = await worker({ 1: { url: video("a") } });
  w.say(1, video("a"), "youtube.com/@mkbhd");
  w.say(2, video("b"), "youtube.com/@drama");
  w.say(3, video("n"), null);
  await wait(10);
  assert(w.posted.some((m) => m.type === "hello" && m.profile && m.profile === local.profile), "says which profile it is");
  const mine = local.profile;
  w = await worker({ 1: { url: video("a") }, 2: { url: video("b") } });
  assert(local.profile === mine, "the same profile the next time");
  assert(w.updates.length === 1 && w.updates[0][0] === 2, "started again: a held channel's open video stops at once, an allowed one plays");
  assert(!session.channels.some(([k]) => k.endsWith("=n")), "a video with no channel found is looked at again next time");

  // Not known: youtube.js is asked again.
  w = await worker({ 4: { url: video("c"), status: "complete", script: (say) => say("youtube.com/@drama") },
                     5: { url: video("d"), status: "complete", script: (say) => say("youtube.com/@mkbhd") } });
  assert(w.updates.length === 0, "a video waits for its channel");
  await wait(150);
  assert(w.updates.length === 1 && w.updates[0][0] === 4, "asked again: the held channel's stops, the allowed one plays");
  assert(w.reloads.length === 0, "nothing loaded again");

  // No youtube.js there: loaded again once, then decided without the channel.
  const tabs = { 6: { url: video("e"), status: "complete", afterReload: (say) => say("youtube.com/@mkbhd") },
                 7: { url: video("f"), status: "complete" } };
  w = await worker(tabs);
  await wait(400);
  assert(w.reloads.filter((id) => id === 6).length === 1 && !w.updates.some((u) => u[0] === 6)
    && session.channels.some(([k]) => k.endsWith("=e")), "loaded again, its channel is heard and it plays");
  assert(w.reloads.filter((id) => id === 7).length === 1 && w.updates.some((u) => u[0] === 7), "still nobody there: decided without the channel, stopped");

  // youtube.js there but never saying.
  w = await worker({ 8: { url: video("g"), status: "complete", script: () => {} }, 9: { url: video("h"), status: "loading" } });
  await wait(200);
  assert(w.updates.length === 0, "still waiting");
  await wait(350);
  assert(w.updates.length === 2 && w.reloads.length === 0, "decided without it after 30 s");

  // Safari: the same, drawn over in the tab.
  w = await worker({ 10: { url: video("i"), status: "complete", script: (say) => say("youtube.com/@drama") } }, { safari: true });
  await wait(150);
  assert(w.holds.includes(10) && w.updates.length === 0, "Safari: asked again, held in its own tab");
  w.say(10, video("i"), null);
  await wait(10);
  assert(session.channels.some(([k, c]) => k.endsWith("=i") && c === "youtube.com/@drama"), "the page drawn over doesn't unsay the channel");
  assert(w.posted.length && w.posted.every((m) => !("profile" in m)), "Safari doesn't say a profile");

  // youtube.js says it again when asked.
  const heard = [];
  let ask;
  global.location = { href: video("j"), pathname: "/watch", origin: "https://www.youtube.com" };
  global.document = {
    querySelectorAll: () => [{ getAttribute: () => "/@Drama" }], querySelector: () => null, addEventListener: () => {},
  };
  global.setInterval = () => 0;
  delete global.browser;
  global.chrome = { runtime: { sendMessage: async (m) => { heard.push(m); }, onMessage: { addListener: (f) => (ask = f) } } };
  new Function(read("youtube.js"))();
  let answer;
  ask({ type: "whose" }, {}, (a) => (answer = a));
  assert(heard.length === 2 && heard.every((m) => m.channel === "youtube.com/@drama") && answer.here, "youtube.js says the channel again when asked");
  process.exit();
})();
