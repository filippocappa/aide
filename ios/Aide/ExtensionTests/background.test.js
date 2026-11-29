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
    { title: "Study", until: Date.now() + 3600e3, strict: false, kind: "lock", block: ["youtube.com"], allow: ["youtube.com/watch", "youtube.com/@mkbhd"] },
    { title: "Night", until: Date.now() + 7200e3, strict: true, kind: "lock", block: ["reddit.com/", "x.com/explore"], allow: [] },
    { title: "Old", until: Date.now() - 1, strict: false, kind: "lock", block: ["news.com"], allow: [] },
  ] } });
  await new Promise((r) => setTimeout(r, 20));
  assert((await check("https://www.youtube.com/shorts/abc")).blocked, "youtube shorts held");
  assert(!(await check("https://youtube.com/watch?v=1")).blocked, "watch allowed");
  assert(!(await check("https://youtube.com/@MKBHD/videos")).blocked, "channel allowed");
  assert((await check("https://music.youtube.com/")).blocked, "subdomain held");
  assert((await check("https://reddit.com/?x")).blocked, "reddit home held");
  assert(!(await check("https://reddit.com/r/swift")).blocked, "reddit sub open");
  assert((await check("https://x.com/explore/tabs")).blocked, "x explore held");
  assert(!(await check("https://x.com/exploremore")).blocked, "x exploremore open");
  assert(!(await check("https://news.com/")).blocked, "ended hold ignored");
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
  assert(!hit("https://youtube.com/shorts"), "no youtube rule (it has allows)");
})();
