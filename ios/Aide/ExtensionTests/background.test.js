// Extension/background.js against stubbed browser APIs: the matching, the redirects, the network rules.
// node ios/Aide/ExtensionTests/background.test.js
const fs = require("fs");
const src = fs.readFileSync(require("path").join(__dirname, "../Extension/background.js"), "utf8");
const listeners = {};
const on = (name) => ({ addListener: (f) => ((listeners[name] ||= []).push(f)) });
let portListener, updates = [], posted = [], dnr = [];
global.chrome = {
  runtime: {
    getManifest: () => ({ version: "1.0" }),
    getURL: (p) => "chrome-extension://lpbf/" + p,
    connectNative: () => ({
      onMessage: { addListener: (f) => (portListener = f) },
      onDisconnect: { addListener: () => {} },
      postMessage: (m) => posted.push(m),
    }),
    onMessage: on("message"), onStartup: on("startup"), onInstalled: on("installed"),
  },
  extension: { isAllowedIncognitoAccess: async () => true },
  storage: { local: { get: async () => ({}), set: async () => {} }, onChanged: on("changed") },
  tabs: { update: async (id, u) => updates.push([id, u.url]), query: async () => [], onUpdated: on("updated"), remove: async () => {} },
  webNavigation: { onBeforeNavigate: on("before"), onHistoryStateUpdated: on("history"), onCommitted: on("committed") },
  alarms: { create: () => {}, onAlarm: on("alarm") },
  declarativeNetRequest: { getDynamicRules: async () => [], updateDynamicRules: async (u) => { dnr = u.addRules; } },
};
eval(src);
const check = (url) => new Promise((r) => listeners.message[0]({ type: "check", url }, {}, r));
const assert = (c, m) => { if (!c) { console.error("FAIL", m); process.exitCode = 1; } else console.log("ok", m); };
(async () => {
  await new Promise((r) => setTimeout(r, 20));
  assert(posted.some((m) => m.type === "hello" && m.incognito === true), "hello with incognito");
  portListener({ type: "rules", rules: { holds: [
    { title: "Study", until: Date.now() + 3600e3, strict: false, kind: "lock", block: ["youtube.com"], allow: ["youtube.com/watch", "youtube.com/feed"] },
    { title: "Night", until: Date.now() + 7200e3, strict: true, kind: "lock", block: ["reddit.com/", "x.com/explore"], allow: [] },
    { title: "Old", until: Date.now() - 1, strict: false, kind: "lock", block: ["news.com"], allow: [] },
  ] } });
  await new Promise((r) => setTimeout(r, 20));
  assert((await check("https://www.youtube.com/shorts/abc")).blocked, "youtube shorts held");
  assert(!(await check("https://youtube.com/watch?v=1")).blocked, "watch allowed");
  assert((await check("https://music.youtube.com/")).blocked, "subdomain held");
  assert((await check("https://reddit.com/?x")).blocked, "reddit home held");
  assert(!(await check("https://reddit.com/r/swift")).blocked, "reddit sub open");
  assert((await check("https://x.com/explore/tabs")).blocked, "x explore held");
  assert(!(await check("https://x.com/exploremore")).blocked, "x exploremore open");
  assert(!(await check("https://news.com/")).blocked, "ended hold ignored");
  assert((await check("https://www.youtube.com./shorts/abc")).blocked, "a dot at the host's end is the same site");
  assert(!(await check("https://youtube.com./watch?v=1")).blocked, "and so for what's allowed");
  const r = await check("https://reddit.com/");
  assert(r.title === "Night" && r.site === "reddit.com/" && r.strict, "reply carries the hold");
  listeners.before[0]({ frameId: 0, tabId: 7, url: "https://youtube.com/shorts/1" });
  listeners.history[0]({ frameId: 0, tabId: 8, url: "https://youtube.com/watch?v=2" });
  listeners.before[0]({ frameId: 1, tabId: 9, url: "https://youtube.com/shorts/1" });
  await new Promise((r) => setTimeout(r, 20));
  assert(updates.length === 1 && updates[0][0] === 7 && updates[0][1] === "chrome-extension://lpbf/blocked.html#https://youtube.com/shorts/1", "redirect only the held top frame");
  assert(posted.some((m) => m.type === "tried" && m.url === "https://youtube.com/shorts/1"), "tried told to Aide");
  // DNR: youtube has allows (left to the listeners); reddit home and x explore as rules.
  const res = dnr.map((d) => new RegExp(d.condition.regexFilter, "i"));
  const hit = (u) => res.some((re) => re.test(u));
  assert(dnr.length === 2, "two network rules");
  assert(hit("https://www.reddit.com/") && hit("https://reddit.com/?a=1") && !hit("https://reddit.com/r/x"), "reddit home rule");
  assert(hit("https://x.com/explore") && hit("https://x.com/explore/a") && !hit("https://x.com/explorer"), "x explore rule");
  assert(hit("https://www.reddit.com./") && hit("https://x.com.:443/explore") && !hit("https://x.com.evil.org/explore"), "a dot at the host's end in the rules");
  assert(!hit("https://youtube.com/shorts"), "no youtube rule (it has allows)");

  // Channels: a hold naming one waits for youtube.js to say whose video it is.
  updates = [];
  portListener({ type: "rules", rules: { holds: [
    { title: "Study", until: Date.now() + 3600e3, strict: false, kind: "lock", block: ["youtube.com"], allow: ["youtube.com/@mkbhd"] },
    { title: "Drama", until: Date.now() + 3600e3, strict: false, kind: "lock", block: ["youtube.com/@drama"], allow: [] },
  ] } });
  await new Promise((r) => setTimeout(r, 20));
  assert(!(await check("https://youtube.com/@MKBHD/videos")).blocked, "allowed channel's page open");
  assert(dnr.length === 0, "no network rule for a site whose channels count");
  listeners.before[0]({ frameId: 0, tabId: 10, url: "https://www.youtube.com/watch?v=a1" });
  listeners.before[0]({ frameId: 0, tabId: 11, url: "https://www.youtube.com/feed/subscriptions" });
  await new Promise((r) => setTimeout(r, 20));
  assert(updates.length === 1 && updates[0][0] === 11, "a video waits for its channel; the feed is stopped");
  const say = (tab, url, channel) => listeners.message[0]({ type: "channel", url, channel }, { tab: { id: tab } }, () => {});
  say(10, "https://www.youtube.com/watch?v=a1", "youtube.com/@mkbhd");
  say(12, "https://www.youtube.com/watch?v=b2", "youtube.com/@other");
  say(13, "https://www.youtube.com/shorts/c3", null);
  await new Promise((r) => setTimeout(r, 20));
  assert(!updates.some((u) => u[0] === 10), "allowed channel's video plays");
  assert(updates.some((u) => u[0] === 12) && updates.some((u) => u[0] === 13), "other channel's and unknown videos stopped");
  assert((await check("https://www.youtube.com/watch?v=b2")).blocked, "remembered channel keeps the block page");
  assert(!(await check("https://www.youtube.com/watch?v=a1")).blocked, "remembered allowed channel stays open");
  // Only Drama holds: its channel's videos stop, others play.
  portListener({ type: "rules", rules: { holds: [
    { title: "Drama", until: Date.now() + 3600e3, strict: false, kind: "lock", block: ["youtube.com/@drama"], allow: [] },
  ] } });
  await new Promise((r) => setTimeout(r, 20));
  updates = [];
  say(14, "https://www.youtube.com/watch?v=d4", "youtube.com/@drama");
  say(15, "https://www.youtube.com/watch?v=e5", "youtube.com/@mkbhd");
  await new Promise((r) => setTimeout(r, 20));
  assert(updates.length === 1 && updates[0][0] === 14, "a held channel's video stops, another plays");

  // An allow list: everything stops but what's on it.
  portListener({ type: "rules", rules: { holds: [
    { title: "Deep work", until: Date.now() + 3600e3, strict: false, kind: "lock", only: true, block: [],
      allow: ["docs.google.com", "github.com/filippocappa", "youtube.com/@mitocw"] },
  ] } });
  await new Promise((r) => setTimeout(r, 20));
  assert((await check("https://news.ycombinator.com/")).blocked, "only: anything else held");
  assert(!(await check("https://docs.google.com/document/d/1")).blocked, "only: listed site open");
  assert(!(await check("https://github.com/filippocappa/aide")).blocked, "only: listed part open");
  assert((await check("https://github.com/trending")).blocked, "only: rest of the site held");
  assert((await check("https://github.com/trending")).site === "github.com", "only: names the page's site");
  say(16, "https://www.youtube.com/watch?v=f6", "youtube.com/@mitocw");
  assert(!(await check("https://www.youtube.com/watch?v=f6")).blocked, "only: listed channel's video open");
  assert(dnr.length === 0, "only: no network rules");
})();
