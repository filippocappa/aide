// What a held page says, in Pebble's words: shared by blocked.html (blocked.js) and the page Safari draws in the tab
// itself (guard.js).
(() => {
  function time(ms) {
    const date = new Date(ms);
    const now = new Date();
    const clock = date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
    if (date.toDateString() === now.toDateString()) return clock;
    return date.toLocaleDateString([], { weekday: "short" }) + " " + clock;
  }

  function name(site) {
    return site.endsWith("/") ? site.slice(0, -1) + " home page" : site;
  }

  /** The headline, the hold's name and the hint for a held page. */
  function words(hold) {
    const site = name(hold.site || "This site");
    let headline = site + "'s asleep";
    if (hold.kind === "limit") headline = site + "'s used up for today";
    else if (hold.kind === "focus") headline = site + "'s asleep while you focus";
    else if (hold.kind === "ration") headline = site + "'s rationed";
    else if (hold.until != null) headline = site + "'s asleep till " + time(hold.until);
    const hint = hold.only ? "Only what's on " + (hold.title || "the list") + " is open now."
      : hold.kind === "focus" ? "It opens when the Focus ends."
      : hold.kind === "ration" ? "Pebble on your Mac can spend one of today's opens."
      : hold.strict ? "Strict: opening it early takes an emergency pass, from Pebble on your Mac."
      : "Pebble on your Mac can open it anyway.";
    return { headline, detail: hold.title || "", hint };
  }

  globalThis.AideHeld = { words, time, name };
})();
