(() => {
  "use strict";
  const root = document.documentElement;
  root.classList.add("js");

  // The video demo: the link, "Reading it now.", the card with its bar, the short summary, then the brief.
  const chat = document.getElementById("chat");
  const items = [...chat.querySelectorAll("[data-at]")];
  const bar = document.getElementById("bar");
  const step = document.getElementById("step");
  const progress = document.getElementById("vprogress");
  const brief = document.getElementById("vbrief");
  const card = document.getElementById("vcard");
  const replay = document.getElementById("replay");
  const still = matchMedia("(prefers-reduced-motion: reduce)").matches;

  // The server's own steps and how far each is (videos.py's PROGRESS), on a faster clock.
  const steps = [
    [1200, 0.10, "Reading the video"],
    [2200, 0.30, "Writing the summary"],
    [3600, 0.50, "Writing the full brief"],
    [6000, 0.80, "Picking frames"],
  ];
  const ready = 8600;
  let timers = [];

  const later = (ms, fn) => timers.push(setTimeout(fn, ms));
  const bottom = () => { chat.scrollTop = chat.scrollHeight; };

  function reset() {
    timers.forEach(clearTimeout);
    timers = [];
    items.forEach((el) => el.classList.remove("in"));
    bar.style.width = "0";
    step.textContent = steps[0][2];
    progress.hidden = false;
    brief.hidden = true;
  }

  function finish() {
    progress.hidden = true;
    brief.hidden = false;
    // The card moves under the summary: its message carries it from then on, as in the app.
    chat.appendChild(card);
  }

  function play() {
    reset();
    if (still) {
      items.forEach((el) => el.classList.add("in"));
      finish();
      return;
    }
    items.forEach((el) => later(Number(el.dataset.at), () => { el.classList.add("in"); bottom(); }));
    steps.forEach(([at, value, label]) => later(at, () => { bar.style.width = value * 100 + "%"; step.textContent = label; }));
    later(ready - 900, () => { bar.style.width = "100%"; });
    later(ready, () => { finish(); requestAnimationFrame(bottom); });
  }

  // The first play when the phone comes into view, once.
  const original = card.nextElementSibling;
  replay.addEventListener("click", () => {
    chat.insertBefore(card, original);
    play();
  });
  if ("IntersectionObserver" in window) {
    const seen = new IntersectionObserver((entries) => {
      if (entries.some((e) => e.isIntersecting)) { seen.disconnect(); play(); }
    }, { threshold: 0.35 });
    seen.observe(chat);
  } else {
    play();
  }

  // Copy the setup prompt.
  const copy = document.getElementById("copy");
  copy.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(document.getElementById("prompt-text").textContent);
      copy.textContent = "Copied";
    } catch {
      copy.textContent = "Select and copy";
    }
    setTimeout(() => { copy.textContent = "Copy"; }, 1800);
  });
})();
