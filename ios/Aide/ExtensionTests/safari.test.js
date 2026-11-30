// Extension/background.js as Safari runs it: no native port, the held page drawn in the tab by guard.js (never a
// trip to blocked.html, which Safari left blank). node ios/Aide/ExtensionTests/safari.test.js
const fs = require("fs");
const src = fs.readFileSync(require("path").join(__dirname, "../Extension/background.js"), "utf8");
const listeners = {};
const on = (name) => ({ addListener: (f) => ((listeners[name] ||= []).push(f)) });
let updates = [], sent = [], reloads = [], told = [], dnrRemoved = 0;
const rules = { holds: [{ title: "Bedtime", until: Date.now() + 3600e3, strict: false, kind: "lock", block: ["youtube.com"], allow: [] }] };
global.browser = {
  runtime: {
    getManifest: () => ({ version: "1.2.0" }),
    getURL: (p) => "safari-web-extension://abc/" + p,
    sendNativeMessage: async (host, m) => { told.push(m); return { type: "rules", rules }; },
    onMessage: on("message"), onStartup: on("startup"), onInstalled: on("installed"),
  },
  extension: { isAllowedIncognitoAccess: async () => true },
  storage: { local: { get: async () => ({}), set: async () => {} }, onChanged: on("changed") },
  tabs: {
    update: async (id, u) => updates.push([id, u.url]),
    sendMessage: async (id, m) => { if (id === 99) throw new Error("no guard.js"); sent.push([id, m]); },
    reload: async (id) => reloads.push(id),
    query: async () => [{ id: 99, url: "https://www.youtube.com/" }],
    onUpdated: on("updated"), remove: async () => {},
  },
  webNavigation: { onBeforeNavigate: on("before"), onHistoryStateUpdated: on("history"), onCommitted: on("committed") },
  alarms: { create: () => {}, onAlarm: on("alarm") },
  declarativeNetRequest: { getDynamicRules: async () => [{ id: 1 }], updateDynamicRules: async (u) => { dnrRemoved += (u.removeRuleIds || []).length; } },
};
eval(src);
const ask = (type, url, tab) => new Promise((r) => listeners.message[0]({ type, url }, tab ? { tab: { id: tab } } : {}, r));
const assert = (c, m) => { if (!c) { console.error("FAIL", m); process.exitCode = 1; } else console.log("ok", m); };
(async () => {
  await new Promise((r) => setTimeout(r, 30));
  assert(dnrRemoved >= 1, "old network rules cleared, none added");
  assert(told.some((m) => m.type === "front" && m.front === "https://www.youtube.com/"), "the site in front told, not the page");
  assert(told.filter((m) => m.type === "front").length === 1, "said once while it stays the same");
  assert(reloads.includes(99), "a held tab from before the extension is loaded again, for guard.js");
  const g = await ask("guard", "https://www.youtube.com/watch?v=1", 5);
  assert(g.blocked && g.title === "Bedtime" && g.site === "youtube.com", "guard.js told the page is held");
  await new Promise((r) => setTimeout(r, 20));
  assert(told.some((m) => m.type === "tried" && /youtube/.test(m.url)), "Pebble told");
  assert(!(await ask("guard", "https://wikipedia.org/", 5)).blocked, "other pages load");
  listeners.history[0]({ frameId: 0, tabId: 6, url: "https://www.youtube.com/shorts/x" });
  await new Promise((r) => setTimeout(r, 20));
  assert(sent.some(([id, m]) => id === 6 && m.type === "hold" && m.blocked), "a page changed without loading is drawn over");
  assert(updates.length === 0, "never sent to blocked.html");
})();
