"""The browser Aide's errands use (docs/API.md, "Browser errands"): Chromium through Playwright on this machine.

Each site gets its own persistent profile (data/browser/<site>/), so the user logs in once and its cookies stay.
Pages are sized like a phone, so the app's live view fits the screen. Each owner (an errand, "errand:3", or a login
the user opened from Settings, "site:amazon.it") has its own pages, one per site, and a current one.

The model reads a page as a list (`read`): its text, and a [ref] for each thing that can be clicked, typed in or
chosen. Password and card fields never show their value. The live view is the page's screencast; the user's taps and
typing go straight to the page (never to the model, never logged or stored).
"""

import asyncio
import base64
import ipaddress
import logging
import re
import shutil
import socket
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Awaitable, Callable
from urllib.parse import urlparse

log = logging.getLogger(__name__)

VIEWPORT = {"width": 412, "height": 915}  # a large phone, in CSS pixels
WHOLE_HEIGHT = 9000  # CSS pixels of a page taken whole for a Confirm (a long questionnaire is ~5000)
WHOLE_WIDTH = 1240  # and its width at most, for a page wider than the phone
SCALE = 2  # device pixels per CSS pixel: sharp enough in the app's live view
LOOK_IMAGE = {"width": 1100, "height": 1560}  # the window for a picture opened by its address (look_at_page)
LOAD_TIMEOUT = 30_000  # ms for a page to load
ACTION_TIMEOUT = 8_000  # ms for a click or a fill
SETTLE = 0.8  # seconds after an action for the page to react
READ_LIMIT = 6000  # characters of a page listing
IDLE = 15 * 60  # seconds a site's browser stays open with no page in use
# Two-part public suffixes, so www.amazon.co.uk is amazon.co.uk (one profile per site).
_SECOND_LEVEL = {"co.uk", "org.uk", "ac.uk", "com.au", "co.jp", "com.br", "co.in", "com.mx", "co.nz", "com.tr"}
_SITE = re.compile(r"^[a-z0-9.-]+\.[a-z]{2,}$")
_DIAL_CODE = re.compile(r"^(\+|00)?\d{1,4}$")  # what a dialling code looks like typed: +39, 39, 0039

# The browser is what it is (#76): Google Chrome when it's installed (else Playwright's Chrome for Testing), on Linux,
# under Xvfb when there's a DISPLAY (headless is what bot checks catch first), in Italian, on the GPU. Only the window
# is phone-sized, for the app's live view. Pretending to be an Android phone gave it away: a Linux platform, an arm
# CPU with a desktop form factor, PDF plugins, and service workers saying HeadlessChrome.
_CHROME = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome") if sys.platform == "darwin" \
    else Path("/opt/google/chrome/chrome")
# What Chrome sends as its User-Agent (reduced: only the major version), for a login handed over as cookies (Esse3) and
# for headless runs, which would otherwise say HeadlessChrome. Headed, the browser's own is left alone.
_UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)" if sys.platform == "darwin" else "Mozilla/5.0 (X11; Linux x86_64)") \
    + " AppleWebKit/537.36 (KHTML, like Gecko) Chrome/{v} Safari/537.36"
SCREEN = {"width": 1920, "height": 1080}  # Xvfb's screen (deploy/aide-xvfb.service), bigger than the window
_ARGS = ["--disable-blink-features=AutomationControlled", "--lang=it-IT", "--accept-lang=it-IT"]
# The GPU (cappa's NVIDIA through Vulkan) instead of SwiftShader, a software renderer only bots and VMs report.
_GPU_ARGS = ["--ignore-gpu-blocklist", "--enable-gpu-rasterization", "--use-angle=vulkan", "--enable-features=Vulkan"]


_ON_TOP_JS = """e => {
  e.scrollIntoView({block: 'center', inline: 'center'});
  const r = e.getBoundingClientRect(), x = r.x + r.width / 2, y = r.y + r.height / 2;
  const t = document.elementFromPoint(x, y);
  if (!t) return null;
  const w = t.getBoundingClientRect();
  // The element, something in it, its label, a box just around it (a styled field's wrapper), or a see-through link
  // laid over it that opens what it's for (Trenitalia's search box opens its booking panel). Never a banner or a
  // dialog's button.
  const over = t.closest('a[href],button,[role=button]');
  const covers = over && !over.closest('dialog,[role=dialog],[role=alertdialog],[aria-modal=true],[id*=onetrust],[class*=cookie],[id*=cookie]') &&
    (o => o.left <= r.left + 1 && o.top <= r.top + 1 && o.right >= r.right - 1 && o.bottom >= r.bottom - 1)(over.getBoundingClientRect());
  return t === e || e.contains(t) || t.control === e || covers ||
    (t.contains(e) && w.width * w.height <= 4 * r.width * r.height + 1) ? {x, y} : null;
}"""


PRIVATE = "That address is on a private network, so the browser doesn't open it."


class BrowserError(Exception):
    """Something the model should read and act on (no such ref, a page that didn't load)."""


def site_of(url: str) -> str:
    """The registrable domain of a URL: https://www.amazon.it/s?k=x is amazon.it."""
    host = (urlparse(url if "//" in url else "https://" + url).hostname or "").lower().rstrip(".")
    parts = host.split(".")
    if len(parts) >= 3 and ".".join(parts[-2:]) in _SECOND_LEVEL:
        return ".".join(parts[-3:])
    site = ".".join(parts[-2:])
    if not _SITE.match(site):
        raise ValueError(f"not a web address: {url!r}")
    return site


def check_site(site: str) -> str:
    if not _SITE.match(site) or ".." in site:
        raise ValueError(f"not a site: {site!r}")
    return site


def full_url(url: str) -> str:
    url = url.strip()
    if not re.match(r"^https?://", url):
        url = "https://" + url
    site_of(url)  # raises for something that isn't a web address
    return url


async def inside(url: str) -> bool:
    """Whether the address is this machine, its network or the tailnet, by where its name leads (127.0.0.1.nip.io,
    cappa.….ts.net): the pages there trust whoever reaches them, and page text could send the model to one."""
    u = urlparse(url)
    if u.scheme not in ("http", "https") or not u.hostname:
        return False
    try:
        found = await asyncio.get_running_loop().getaddrinfo(u.hostname, u.port or 443, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError):
        return False  # no such name: the page won't load either
    return any(not ipaddress.ip_address(a[4][0].split("%")[0]).is_global for a in found)


# Reading a whole page for fetch_page (Browser.read_whole): the text as it shows, its folded parts opened, and the
# pages behind its Next or Load more button.
WHOLE_PAGES = 10  # Next pressed at most this many times
WHOLE_FOLDS = 40  # folded parts opened at most
WHOLE_TABS = 8  # tabs read at most
WHOLE_LINKS = 150  # links listed under the page's text at most
_SKIP_FOLD = ('nav,header,footer,[role=navigation],[role=menu],[role=menubar],[role=dialog],[aria-modal=true],'
              '[aria-roledescription=carousel],.swiper,.slick-slider,.carousel,.embla')
_SKIP_NEXT = _SKIP_FOLD.split(',', 4)[4]  # pagination often sits in a nav or footer: only menus, dialogs, carousels

# Marks each closed folded part (an accordion's button, a <details>) outside menus and carousels, and opens every
# <details>. Returns how many buttons were marked (data-aide-fold = their number).
_FOLDS_JS = r"""
(args) => {
  document.querySelectorAll('details:not([open])').forEach(d => { if (!d.closest(args.skip)) d.open = true; });
  let n = 0;
  for (const b of document.querySelectorAll('[aria-expanded="false"]')) {
    if (n >= args.max) break;
    if (b.closest(args.skip)) continue;
    const pop = b.getAttribute('aria-haspopup');
    if (pop && pop !== 'false') continue;  // a menu or a list to pick from, not a folded part
    const r = b.getBoundingClientRect();
    if (!r.width || !r.height) continue;
    b.dataset.aideFold = String(n++);
  }
  return n;
}
"""

# Opens one marked part and returns its label and what it shows (the region it controls, else its parent's text
# without the label).
_FOLD_JS = r"""
async (i) => {
  const b = document.querySelector(`[data-aide-fold="${i}"]`);
  if (!b) return null;
  const label = (b.innerText || b.getAttribute('aria-label') || '').trim();
  if (b.getAttribute('aria-expanded') === 'false') b.click();
  await new Promise(r => setTimeout(r, 120));
  const id = b.getAttribute('aria-controls');
  const region = id && document.getElementById(id);
  let text = region ? region.innerText : (b.parentElement ? b.parentElement.innerText : '');
  text = (text || '').trim();
  if (label && text.startsWith(label)) text = text.slice(label.length).trim();
  return {label, text};
}
"""

# Finds the page's Next or Load more control and clicks it. Returns its label, or null when there's none.
_NEXT_JS = r"""
(skip) => {
  const WORDS = /^(next|next page|load more|show more|see more|more results|view more|successiv[oa]|pagina successiva|avanti|carica altr[io]|mostra altr[io]|vedi altr[io]|›|»|>|→)$/i;
  const usable = e => {
    if (e.disabled || e.getAttribute('aria-disabled') === 'true' || e.closest(skip)) return false;
    if (e.matches('form button[type=submit], form input[type=submit]')) return false;
    if (/slide|carousel|photo|image/i.test(e.getAttribute('aria-label') || '')) return false;
    const r = e.getBoundingClientRect(), s = getComputedStyle(e);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none';
  };
  const all = [...document.querySelectorAll('a[href],button,[role=button]')].filter(usable);
  const label = e => (e.getAttribute('aria-label') || e.innerText || e.title || '').replace(/\s+/g, ' ').trim();
  const pick = all.find(e => e.matches('a[rel~=next]')) || all.find(e => WORDS.test(label(e)));
  if (!pick) return null;
  pick.click();
  return label(pick) || 'next';
}
"""


# The i-th tab on the page (outside menus and carousels): {label, selected}, clicked when it wasn't selected; null
# when there's no i-th tab.
_TAB_JS = r"""
(args) => {
  const tabs = [...document.querySelectorAll('[role=tab]')].filter(t => {
    const r = t.getBoundingClientRect();
    for (let e = t; e && e !== document.body; e = e.parentElement)  // a cookie banner's tabs aren't the page's
      if (/cookie|consent|iubenda|onetrust|didomi|usercentrics|cookiebot/i.test(`${e.id} ${e.className}`)) return false;
    return !t.closest(args.skip) && r.width > 0 && r.height > 0 && !t.disabled && t.getAttribute('aria-disabled') !== 'true';
  });
  const t = tabs[args.i];
  if (!t) return null;
  const label = (t.innerText || t.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim();
  const selected = t.getAttribute('aria-selected') === 'true';
  if (!selected) t.click();
  return {label, selected};
}
"""


# A cookie banner's button that refuses (or keeps only the needed cookies), clicked; its label, or null. Only in
# something that talks about cookies or consent, and only a visible button.
_REFUSE_COOKIES_JS = r"""
() => {
  const NO = /^(reject|reject all|reject all cookies|decline|decline all|deny|deny all|refuse|refuse all|only necessary|necessary only|use necessary cookies only|only essential|essential only|continue without accepting|rifiuta|rifiuta tutto|rifiuta tutti|rifiuta tutti i cookie|rifiuta i cookie|solo necessari|solo i necessari|accetta solo i necessari|accetta solo necessari|continua senza accettare|nega|nega tutto)$/i;
  const ABOUT = /cookie|consent|privacy|gdpr|iubenda|onetrust|didomi|cmp|usercentrics|cookiebot|tracking/i;
  const label = e => (e.innerText || e.getAttribute('aria-label') || e.value || '').replace(/\s+/g, ' ').trim();
  for (const b of document.querySelectorAll('button,[role=button],a[role=button],input[type=button]')) {
    const r = b.getBoundingClientRect();
    if (!r.width || !r.height || !NO.test(label(b))) continue;
    let about = false;
    for (let e = b; e && e !== document.body && !about; e = e.parentElement)
      about = ABOUT.test(`${e.id} ${e.className} ${e.getAttribute('aria-label') || ''}`) ||
              (e.matches('dialog,[role=dialog],[role=alertdialog],[aria-modal=true]') && ABOUT.test(e.innerText));
    if (!about && !/consent|cookie/i.test(location.hostname)) continue;  // a consent page of its own (Google's)
    b.click();
    return label(b);
  }
  return null;
}
"""


def _new_part(before: list[str], after: list[str]) -> list[str]:
    """What a page shows after Next that it didn't before: `after` without the lines it starts and ends with in
    common with `before` (the site's header, menus and footer)."""
    start = 0
    while start < min(len(before), len(after)) and before[start] == after[start]:
        start += 1
    end = 0
    while end < min(len(before), len(after)) - start and before[-1 - end] == after[-1 - end]:
        end += 1
    return after[start:len(after) - end]


def _worth(new: list[str]) -> bool:
    """Whether what a press added is content, not a ticking countdown or a counter ("44", "02:13")."""
    return any(len(line) >= 4 and not line.replace(":", "").replace(".", "").isdigit() for line in new)


# Every link on the page: [its text, its address], for the list under fetch_page's text.
_LINKS_JS = r"""
() => [...document.querySelectorAll('a[href]')].map(a =>
  [(a.innerText || a.getAttribute('aria-label') || a.title || '').replace(/\s+/g, ' ').trim(), a.href])
"""


def _link_list(found: list[list[str]], at: str, limit: int = WHOLE_LINKS) -> list[str]:
    """The page's links as "text: address" lines, each address once (no #part), the page itself left out; the
    site's own links first, then the others, at most `limit`. Without them the model guesses addresses."""
    site = (urlparse(at).hostname or "").removeprefix("www.")
    here = at.split("#")[0].rstrip("/")
    labels: dict[str, str] = {}
    for label, href in found:
        href = href.split("#")[0]
        if href.startswith(("http://", "https://")) and len(href) <= 300 and href.rstrip("/") != here:
            labels[href] = labels.get(href) or label[:80]  # an icon's link may be repeated with its text
    def own(href: str) -> bool:
        host = (urlparse(href).hostname or "").removeprefix("www.")
        return host == site or host.endswith("." + site)
    ordered = sorted(labels, key=lambda h: not own(h))  # stable: page order within each
    return [f"{labels[h]}: {h}" if labels[h] else h for h in ordered[:limit]]


def _lines(text: str) -> list[str]:
    return [" ".join(line.split()) for line in text.splitlines() if line.strip()]


# Lists the page for the model: text in reading order, and a [ref] line for each visible thing that can be clicked,
# typed in or chosen. Refs are kept on the elements (data-aide-ref), so they stay the same while the page does.
_READ_JS = r"""
(args) => {
  const everything = args.everything, LIMIT = args.limit, vh = window.innerHeight;
  const INTERACTIVE = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],' +
    '[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[role=combobox],[role=switch],' +
    '[contenteditable=""],[contenteditable=true],[onclick]';
  const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'TEMPLATE', 'HEAD']);
  let next = Number(document.documentElement.dataset.aideNext || 1);
  const lines = [];
  let chars = 0, more = false, text = '';
  const seen = new WeakMap();
  const shown = (el) => {
    if (!el) return false;
    if (seen.has(el)) return seen.get(el);
    const r = el.getBoundingClientRect(), s = getComputedStyle(el);
    let ok = r.width >= 1 && r.height >= 1 && s.visibility !== 'hidden' && s.display !== 'none' && s.opacity !== '0';
    if (ok && !everything && (r.bottom < -vh * 0.25 || r.top > vh * 1.75)) { ok = false; if (r.top > vh) more = true; }
    seen.set(el, ok);
    return ok;
  };
  const clean = (t) => (t || '').replace(/\s+/g, ' ').trim();
  const push = (line) => {
    if (chars > LIMIT) { more = true; return; }
    lines.push(line); chars += line.length + 1;
  };
  const flush = () => { if (text) { push(text); text = ''; } };
  // A button that only says "+" or "Add" (one per dish or product): the first name in its card, so it isn't a guess.
  const GENERIC = /^(\+|add|aggiungi|increase quantity|aumenta( la)? quantit[aà]|add to (cart|basket|bag)|aggiungi al carrello|select|seleziona|scegli|choose|buy|acquista|book|prenota|details|dettagli)$/i;
  const PRICED = /\d\s?[.,]\s?\d{2}\s?(€|EUR)|[€$£]\s?\d/;
  const cardOf = (el, said) => {
    let card = el;
    for (let i = 0; i < 6 && card.parentElement && card.parentElement !== document.body; i++) {
      const up = card.parentElement;
      if ([...up.querySelectorAll('button,[role=button],a[href]')].some(o => o !== el &&
          clean(o.getAttribute('aria-label') || o.innerText).toLowerCase() === said.toLowerCase())) break;
      card = up;
    }
    if (card === el) return '';
    // Its first words that aren't on a control (a neighbour's "Acquista ora" isn't its name).
    const texts = document.createTreeWalker(card, NodeFilter.SHOW_TEXT);
    let name = '';
    for (let n = texts.nextNode(); n && !name; n = texts.nextNode()) {
      const t = clean(n.textContent);
      if (t.length >= 3 && !n.parentElement.closest('button,[role=button],a[href],select,label,option') &&
          !PRICED.test(t) && !/^-?\d+\s?%/.test(t) && !GENERIC.test(t) && shown(n.parentElement)) name = t;
    }
    return name ? name.slice(0, 60) : '';
  };
  const sensitive = (el) => el.type === 'password' ||
    /cc-|card|cvv|cvc|csc|iban|expir/i.test([el.autocomplete, el.name, el.id].join(' '));
  const label = (el) => {
    const byLabel = el.labels && el.labels.length ? el.labels[0].innerText : '';
    const img = el.querySelector && el.querySelector('img[alt]');
    return clean(el.getAttribute('aria-label') || byLabel || (el.tagName === 'INPUT' ? '' : el.innerText) ||
      el.getAttribute('placeholder') || el.getAttribute('title') || (img && img.alt) || el.getAttribute('alt') ||
      (['submit', 'button'].includes(el.type) ? el.value : '') || el.name || '').slice(0, 120);
  };
  const emit = (el) => {
    flush();
    let ref = el.dataset.aideRef;
    if (!ref) { ref = String(next++); el.dataset.aideRef = ref; }
    const tag = el.tagName.toLowerCase();
    let kind = el.getAttribute('role') ||
      {a: 'link', button: 'button', select: 'select', textarea: 'textbox', summary: 'button'}[tag] || tag;
    if (tag === 'input') {
      kind = ['submit', 'button', 'image', 'reset'].includes(el.type) ? 'button'
        : ['checkbox', 'radio'].includes(el.type) ? el.type : 'input:' + (el.type || 'text');
    }
    const said = label(el);
    let line = `[${ref}] ${kind} "${said}"`;
    if (GENERIC.test(said) || (!said && kind === 'button')) {
      const card = cardOf(el, said);
      if (card) { line += ` (for "${card}")`; el.dataset.aideFor = card; }
    }
    if (tag === 'input' || tag === 'textarea') {
      if (sensitive(el)) line += el.value ? ' (filled, hidden)' : ' (for the user)';
      else if (!['submit', 'button', 'image', 'reset', 'checkbox', 'radio', 'hidden'].includes(el.type))
        line += el.value ? ` value="${clean(el.value).slice(0, 80)}"` : ' (empty)';  // an empty box isn't prefilled
    }
    if (tag === 'select') {
      const opts = [...el.options].slice(0, 15).map(o => clean(o.text)).join(' | ');
      line += ` value="${clean(el.selectedOptions[0] ? el.selectedOptions[0].text : '')}" options: ${opts}`;
    }
    if (tag === 'a' && el.href && /^https?:/.test(el.href)) {  // where it goes, so links can be given to the user
      const u = new URL(el.href);
      let path = (u.host === location.host ? '' : u.host) + u.pathname;
      if (path.length > 80) path = '…' + path.slice(-60);
      if (path !== '/') line += ` → ${path}`;
    }
    if (el.checked || el.getAttribute('aria-checked') === 'true') line += ' checked';
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') line += ' disabled';
    if (document.activeElement === el) line += ' (focused)';
    push(line);
  };
  const walk = (node) => {
    if (chars > LIMIT) { more = true; return; }
    if (node.nodeType === 3) {
      const t = clean(node.textContent);
      if (t && shown(node.parentElement)) {
        text = text ? text + ' ' + t : t;
        if (text.length > 240) flush();
      }
      return;
    }
    if (node.nodeType !== 1 || SKIP.has(node.tagName.toUpperCase())) return;
    if (covered && dialogs.includes(node)) return;
    if (node.tagName === 'IFRAME') {
      if (shown(node)) { flush(); push(`[frame: ${(node.title || node.src || '').slice(0, 80)}]`); }
      return;
    }
    if (node.matches(INTERACTIVE)) { if (shown(node)) emit(node); return; }
    if (/^H[1-3]$/.test(node.tagName)) flush();
    if (node.shadowRoot) for (const c of node.shadowRoot.childNodes) walk(c);
    for (const c of node.childNodes) walk(c);
    if (/^(H[1-6]|P|LI|TR|DIV|SECTION|ARTICLE|HEADER|FOOTER|NAV|FORM|UL|OL|TABLE)$/.test(node.tagName)) flush();
  };
  // An open dialog (an address picker, a cookie banner, a size to choose) first: it's what's on top, and a long page
  // would otherwise push it past the limit.
  const DIALOG = 'dialog[open],[role=dialog],[role=alertdialog],[aria-modal=true]';
  const dialogs = [...document.querySelectorAll(DIALOG)].filter(d => {
    const r = d.getBoundingClientRect();
    return r.width >= 120 && r.height >= 60 && shown(d) && !(d.parentElement && d.parentElement.closest(DIALOG));
  });
  let covered = false;
  if (dialogs.length) {
    push('A dialog is open over the page:');
    for (const d of dialogs) walk(d);
    flush();
    push('Under it:');
    covered = true;
  }
  walk(document.body || document.documentElement);
  flush();
  document.documentElement.dataset.aideNext = String(next);
  const screens = Math.max(1, Math.ceil(document.documentElement.scrollHeight / vh));
  const at = Math.min(screens, Math.round(window.scrollY / vh) + 1);
  return {title: document.title, url: location.href, lines, more, at, screens};
}
"""

_FIND_JS = r"""
(needle) => {
  needle = needle.toLowerCase();
  const INTERACTIVE = 'a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=option],[onclick]';
  let next = Number(document.documentElement.dataset.aideNext || 1);
  const out = [];
  const all = [...document.querySelectorAll('body *')].filter(el => {
    const t = (el.innerText || el.value || el.getAttribute('aria-label') || '').toLowerCase();
    return t.includes(needle) && ![...el.children].some(c => (c.innerText || '').toLowerCase().includes(needle));
  });
  for (const el of all.slice(0, 12)) {
    const target = el.closest(INTERACTIVE) || el;
    let ref = target.dataset.aideRef;
    if (!ref) { ref = String(next++); target.dataset.aideRef = ref; }
    const r = el.getBoundingClientRect();
    const where = r.top < 0 ? 'above' : r.top > innerHeight ? 'below' : 'on screen';
    out.push(`[${ref}] ${target.tagName.toLowerCase()} "${(target.innerText || target.value || '').replace(/\s+/g, ' ').trim().slice(0, 140)}" (${where})`);
  }
  document.documentElement.dataset.aideNext = String(next);
  return out;
}
"""

_INSPECT_JS = r"""
(el) => {
  const sensitive = el.type === 'password' ||
    /cc-|card|cvv|cvc|csc|iban|expir/i.test([el.autocomplete, el.name, el.id].join(' '));
  const clean = s => (s || '').replace(/\s+/g, ' ').trim();
  const typed = el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && /^(text|email|tel|search|number|password)$/.test(el.type));
  const parts = [el.getAttribute('aria-label'), el.innerText, el.type === 'password' ? '' : el.value,
                 el.getAttribute('title'), el.getAttribute('alt')];
  const text = clean(parts.filter(Boolean).join(' '));
  // Each label on its own, for the commit guard: joined they're too long to be a button's. Not what was typed.
  const texts = parts.map((p, i) => i === 2 && typed ? '' : clean(p).slice(0, 200)).filter(Boolean);
  // The button Enter in this field would press: the form's submit button.
  const form = el.form || (el.closest && el.closest('form'));
  const submit = form && el.tagName !== 'BUTTON' &&
    form.querySelector('button[type=submit],input[type=submit],button:not([type])');
  const submits = submit ? (submit.innerText || submit.value || submit.getAttribute('aria-label') || '') : '';
  // What the page's code calls it: ids, names, classes, test ids, where its form goes (place-order, buyNow…).
  const hintsOf = (e, f) => !e ? '' : [e.id, e.getAttribute('name'), typeof e.className === 'string' ? e.className : '',
    e.getAttribute('data-testid'), e.getAttribute('data-test'), e.getAttribute('data-action'), e.getAttribute('formaction'),
    e.tagName === 'A' ? e.getAttribute('href') : '', f && f.getAttribute('action')].filter(Boolean).join(' ').slice(0, 400);
  const inForm = !!form;
  // Which record a button acts on: its form's hidden fields that name one (Esse3's APP_ID=…, AD_ID=…), and a link's
  // query. For the commit guard only, never shown to the model.
  const ids = [...(form ? form.querySelectorAll('input[type=hidden]') : [])]
    .filter(i => /_ID$|^id$/i.test(i.name || '')).map(i => `${i.name}=${i.value}`)
    .concat(el.tagName === 'A' && el.search ? [el.search.slice(1)] : []).join('&').slice(0, 400);
  return {tag: el.tagName.toLowerCase(), type: el.type || '', role: el.getAttribute('role') || '',
          text: text.slice(0, 200), texts, sensitive,
          submits: submits.replace(/\s+/g, ' ').trim().slice(0, 120), hints: hintsOf(el, el.form),
          submit_hints: hintsOf(submit, form), in_form: inForm, ids};
}
"""

# Each link's picture, for the product cards: [{path, src, alt}] (path as the page listing writes it), plus pictures
# with a long alt text and no link (a checkout's items). The picture is the first one in the link's card: the link,
# or an ancestor up to 6 levels that holds no picture linked somewhere else (that would be the whole list).
def sharp_image(url: str | None) -> str | None:
    """A shop's picture at a size worth showing big: the CDNs that take the size in the link (Nike's t_PDP_144_v1,
    Amazon's ._AC_SX296_., a width parameter) asked for ~1200 px; any other link as it is."""
    if not url:
        return url
    if "static.nike.com/a/images/" in url:
        return re.sub(r"/a/images/t_[^/]+/", "/a/images/t_PDP_1280_v1/", url, count=1)
    if "media-amazon.com/images/I/" in url:
        return re.sub(r"(/images/I/[^./]+)\.[^/]*_\.(jpe?g|png|webp)$", r"\1._AC_SL1200_.\2", url)
    def wider(m: re.Match) -> str:
        return m.group(1) + ("1200" if int(m.group(2)) < 600 else m.group(2))
    return re.sub(r"([?&](?:w|wid|width|imwidth)=)(\d+)", wider, url)


_IMAGES_JS = r"""
() => {
  // The largest picture the img offers: its srcset's widest candidate, else what it shows.
  const largest = img => {
    let best = null, most = 0;
    for (const part of (img.srcset || '').split(/,\s+(?=\S)/)) {
      const [u, d] = part.trim().split(/\s+/);
      const n = parseFloat(d) * (/x$/.test(d || '') ? 1000 : 1) || 1;
      if (u && n > most) { most = n; best = new URL(u, location.href).href; }
    }
    return best || img.currentSrc || img.src || '';
  };
  const src = img => {
    const s = largest(img);
    if (!/^https?:/.test(s)) return null;
    const r = img.getBoundingClientRect();
    return (img.naturalWidth || r.width) >= 60 && (img.naturalHeight || r.height) >= 60 ? s : null;
  };
  const pathOf = a => {
    try { const u = new URL(a.href); return (u.host === location.host ? '' : u.host) + u.pathname; } catch (e) { return null; }
  };
  const same = (a, b) => a.replace(/\/ref=.*$/, '') === b.replace(/\/ref=.*$/, '');
  const out = [], seen = new Set();
  for (const a of document.querySelectorAll('a[href]')) {
    const path = pathOf(a);
    if (!path || path === '/' || seen.has(path)) continue;
    let el = a;
    for (let i = 0; i < 6 && el && el !== document.body; i++, el = el.parentElement) {
      const imgs = [...el.querySelectorAll('img')].filter(src);
      if (imgs.some(img => { const l = img.closest('a[href]'); const p = l && pathOf(l); return p && !same(p, path); })) break;
      if (imgs.length) {
        seen.add(path);
        out.push({path, src: src(imgs[0]), alt: (imgs[0].alt || '').slice(0, 200)});
        break;
      }
    }
  }
  for (const img of document.querySelectorAll('img[alt]')) {
    if (!img.closest('a[href]') && img.alt.trim().length >= 3 && src(img)) {  // short ones: a dish (named_picture)
      out.push({path: null, src: src(img), alt: img.alt.trim().slice(0, 200)});
    }
  }
  // A link that is one picture and a short label (a kind of food's circle: "Sushi"), by its label: such links often
  // share one path and differ only in the query, so the loop above keeps just the first.
  for (const a of document.querySelectorAll('a[href], button, [role=button]')) {
    const imgs = [...a.querySelectorAll('img')].filter(src);
    const label = (a.innerText || '').trim();
    if (imgs.length === 1 && label.length >= 3 && label.length <= 30 && !label.includes('\n')) {
      out.push({path: null, src: src(imgs[0]), alt: label});
    }
  }
  return out.slice(0, 400);
}
"""

# A product page's picture: its og:image, else the largest picture near the top.
_MAIN_IMAGE_JS = r"""
() => {
  const meta = document.querySelector('meta[property="og:image"],meta[name="og:image"],meta[name="twitter:image"]');
  if (meta && /^https?:/.test(meta.content || '')) return meta.content;
  let best = null, area = 0;
  for (const img of document.images) {
    const r = img.getBoundingClientRect(), s = img.currentSrc || img.src || '';
    if (!/^https?:/.test(s) || r.width < 100 || r.top > innerHeight * 1.5) continue;
    if (r.width * r.height > area) { area = r.width * r.height; best = s; }
  }
  return best;
}
"""

# A shoe's (or a garment's) size grid on a product page: [{size: "EU 44.5", in_stock}], in the page's order; [] when
# the page has no grid (fewer than 4 sizes). A size is out when it, its input or a parent up to 3 levels is disabled,
# marked sold out / unavailable by class, aria or its own words, or struck through (Nike greys and strikes them).
_SIZES_JS = r"""
() => {
  const clean = s => (s || '').replace(/\s+/g, ' ').trim();
  const SIZE = /^(?:(?:EU|EUR|IT)\s*)?(\d{2})((?:[.,]5)|\s?½|\s1\/2|\s?⅓|\s?⅔|\s1\/3|\s2\/3)?(?![\d.,])\s*(.{0,24})$/i;
  const GONE = /sold.?out|out.?of.?stock|esaurit|non disponibil|unavailable|not.?available|\boos\b|disabled|avvisami|notify/i;
  const gone = (el) => {
    for (let e = el, i = 0; e && e !== document.body && i < 4; e = e.parentElement, i++) {
      if (e.disabled || e.getAttribute('aria-disabled') === 'true') return true;
      const cls = typeof e.className === 'string' ? e.className : (e.getAttribute('class') || '');
      if (GONE.test(cls) || GONE.test(e.getAttribute('aria-label') || '') || GONE.test(e.getAttribute('title') || '')) return true;
      if (e.dataset && /false|0|out|sold/i.test(e.dataset.available || e.dataset.inStock || e.dataset.instock || '')) return true;
      const st = getComputedStyle(e);
      if ((st.textDecorationLine || '').includes('line-through')) return true;
      if (i === 0) for (const c of e.querySelectorAll('*')) {
        if ((getComputedStyle(c).textDecorationLine || '').includes('line-through')) return true;
      }
    }
    return false;
  };
  const found = new Map();
  for (const el of document.querySelectorAll('input[type=radio],button,[role=radio],[role=option],option,label,li')) {
    if (el.tagName === 'LI' && el.querySelector('input,button,[role=radio],[role=option],label')) continue;
    const said = el.tagName === 'INPUT'
      ? (el.labels && el.labels[0] ? el.labels[0].innerText : el.value) : (el.innerText || el.getAttribute('aria-label') || el.value);
    const m = clean(said).match(SIZE);
    if (!m) continue;
    const n = +m[1];
    if (n < 30 || n > 52) continue;
    const frac = (m[2] || '').replace(/\s/g, '').replace(',', '.').replace('½', '.5').replace('1/2', '.5')
      .replace('⅓', ' 1/3').replace('⅔', ' 2/3');
    if (m[3] && !GONE.test(m[3]) && !/^[-–(·|]?\s*(\(?\d+[^)]*\)?)?$/.test(m[3])) continue;
    const size = 'EU ' + n + frac;
    let out = gone(el) || (m[3] && GONE.test(m[3]));
    if (el.tagName === 'LABEL' && el.control) out = out || gone(el.control);
    if (el.tagName === 'INPUT' && el.labels && el.labels[0]) out = out || gone(el.labels[0]);
    found.set(size, found.has(size) ? found.get(size) && !out : !out);
  }
  if (found.size < 4) return [];
  return [...found].map(([size, in_stock]) => ({size, in_stock}));
}
"""

# Is this element a dialling-code field ("Prefisso" +34, a country-code <select>)? The scene's test, for one element.
_IS_DIAL_JS = r"""
e => {
  const label = (e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].innerText) || e.placeholder || '');
  const hint = [e.autocomplete, e.name, e.id, label].join(' ').toLowerCase();
  if (/prefisso|prefix|country.?code|calling.?code|dial(l?ing)?.?code|codice (del )?paese|indicativo|tel-country-code/.test(hint)) return true;
  if (e.tagName === 'SELECT') return [...e.options].filter(o => /\+\d{1,4}\b/.test(o.text)).length > 5;
  return /^\+\d{1,4}$/.test((e.value || '').trim());
}
"""

# The country with this dialling code in the list a code field opened ("🇮🇹 Italy (+39)"): marked data-aide-pick
# (the row itself when it's an option, a list item or a button, else the smallest box saying it). Only listbox options
# when `strict`. True when found.
_DIAL_PICK_JS = r"""
([code, strict]) => {
  const re = new RegExp('\\+' + code.replace(/\D/g, '') + '(?!\\d)');
  const visible = el => { const r = el.getBoundingClientRect(), s = getComputedStyle(el);
    return r.width >= 2 && r.height >= 2 && s.visibility !== 'hidden' && s.display !== 'none'; };
  const says = el => { const t = (el.innerText || '').trim(); return t.length < 80 && re.test(t) && (t.match(/\+\d/g) || []).length === 1; };
  const rows = [...document.querySelectorAll(strict ? '[role=option]' : '[role=option],li,button,a,label,div,span')]
    .filter(el => visible(el) && !el.closest('input,select,textarea') && says(el));
  if (!rows.length) return false;
  const area = el => { const r = el.getBoundingClientRect(); return r.width * r.height; };
  const row = rows.filter(el => el.matches('[role=option],li,button,a,label')).sort((a, b) => area(a) - area(b))[0] ||
    rows.sort((a, b) => area(a) - area(b))[0];
  row.dataset.aidePick = '1';
  return true;
}
"""


# What the focused element wants, so the app can show the right native field (AutoFill for passwords and codes).
_FOCUS_JS = r"""
() => {
  const el = document.activeElement;
  if (!el || !(el.matches('input,textarea') || el.isContentEditable)) return {field: null};
  const hint = [el.autocomplete, el.name, el.id, el.getAttribute('inputmode')].join(' ').toLowerCase();
  let field = 'text';
  if (el.type === 'password') field = 'password';
  else if (/one-time-code|otp|2fa|mfa|verification|codice|code/.test(hint)) field = 'code';
  else if (el.type === 'email' || /email|username|user|login|account/.test(hint)) field = 'username';
  else if (el.type === 'tel') field = 'phone';
  else if (el.type === 'number' || /numeric/.test(hint)) field = 'number';
  const label = (el.getAttribute('aria-label') || (el.labels && el.labels[0] && el.labels[0].innerText) ||
                 el.placeholder || '').replace(/\s+/g, ' ').trim().slice(0, 60);
  return {field, label};
}
"""

# What kind of page this is and the few real things on it, for the app's animated view of an errand (it never draws
# the site itself) and its own login screen: {kind, site, title, url, icon, query, items, product, cart, form,
# captcha}. kind: captcha, login, code, checkout, confirmation, cart, product, results or page. Refs are the page
# listing's (data-aide-ref), so the model's and the app's are the same. Password values are never read.
# A code's boxes from this one on (one-character inputs in its form or box, in page order), marked data-aide-box.
_MARK_BOXES_JS = r"""(e, n) => {
  document.querySelectorAll('[data-aide-box]').forEach(b => b.removeAttribute('data-aide-box'));
  const stem = el => ((el.name || el.id || el.getAttribute('aria-label') || '').match(/^(.*?)[-_\[]?\d\]?$/) || [])[1] || null;
  const boxy = b => b.maxLength === 1 || b.getBoundingClientRect().width <= 72 || (stem(e) && stem(b) === stem(e));
  if (!boxy(e)) return false;
  const root = e.closest('form') || e.parentElement.parentElement || document.body;
  const all = [...root.querySelectorAll('input')].filter(b => b.offsetParent !== null && boxy(b));
  const mine = all.slice(all.indexOf(e), all.indexOf(e) + n);
  if (mine.length < n) return false;
  mine.forEach(b => b.setAttribute('data-aide-box', ''));
  return true;
}"""

_SCENE_JS = r"""
() => {
  let next = Number(document.documentElement.dataset.aideNext || 1);
  const refOf = el => { let r = el.dataset.aideRef; if (!r) { r = String(next++); el.dataset.aideRef = r; } return r; };
  const clean = t => (t || '').replace(/\s+/g, ' ').trim();
  const vh = innerHeight;
  const visible = el => {
    if (!el) return false;
    const r = el.getBoundingClientRect(), s = getComputedStyle(el);
    return r.width >= 2 && r.height >= 2 && s.visibility !== 'hidden' && s.display !== 'none' && s.opacity !== '0';
  };
  const abs = u => { try { return u ? new URL(u, location.href).href : null; } catch (e) { return null; } };
  const PRICE = /(?:(?:[€$£]|EUR|USD|GBP)\s?\d{1,3}(?:[.\s]?\d{3})*(?:\s?[.,]\s?\d{2})?|\d{1,3}(?:[.\s]?\d{3})*(?:\s?[.,]\s?\d{2})?\s?(?:€|EUR\b|USD\b|GBP\b))/;
  const priceIn = t => { const m = clean(t).match(PRICE); return m ? m[0].replace(/\s?([.,])\s?(\d{2})\b/, '$1$2').trim() : null; };
  const imgSrc = img => {
    const s = img && (img.currentSrc || img.src) || '';
    if (!/^https?:/.test(s)) return null;
    const r = img.getBoundingClientRect();
    return (img.naturalWidth || r.width) >= 60 && (img.naturalHeight || r.height) >= 60 ? s : null;
  };
  const labelOf = el => clean(el.getAttribute('aria-label') || (el.labels && el.labels[0] && el.labels[0].innerText) ||
    el.placeholder || el.getAttribute('title') || '').slice(0, 60);
  const textOf = el => clean(el.innerText || el.value || el.getAttribute('aria-label') || '').slice(0, 120);
  const body = clean(document.body ? document.body.innerText.slice(0, 30000) : '');
  const lower = body.toLowerCase();
  const path = decodeURIComponent(location.pathname).toLowerCase();
  const params = new URLSearchParams(location.search);
  const meta = n => { const m = document.querySelector(`meta[property="${n}"],meta[name="${n}"]`); return m ? clean(m.content) : null; };
  const buttons = () => [...document.querySelectorAll('button,input[type=submit],input[type=button],a[role=button],[role=button]')].filter(visible);

  // The fields on the page, by what they want. A dialling code ("Prefisso" +34) is its own: often a box that opens a
  // country list, so the app shows it as a code and the server picks the country.
  const DIAL = /prefisso|prefix|country.?code|calling.?code|dial(l?ing)?.?code|codice (del )?paese|indicativo|tel-country-code/;
  const dialOf = el => { const m = (el.tagName === 'SELECT' ? clean(el.selectedOptions[0] && el.selectedOptions[0].text) : el.value || '').match(/\+\d{1,4}\b/); return m ? m[0] : null; };
  const boxStem = el => ((el.name || el.id || el.getAttribute('aria-label') || '').match(/^(.*?)[-_\[]?\d\]?$/) || [])[1] || null;
  const kindOf = el => {
    const hint = [el.autocomplete, el.name, el.id, el.getAttribute('inputmode'), el.placeholder, labelOf(el)].join(' ').toLowerCase();
    if (el.tagName === 'SELECT') return DIAL.test(hint) || [...el.options].filter(o => /\+\d{1,4}\b/.test(o.text)).length > 5 ? 'dial' : null;
    if (['checkbox', 'radio', 'submit', 'button', 'image', 'reset', 'file', 'range', 'color', 'hidden'].includes(el.type)) return null;
    if (el.type === 'password') return 'password';
    if (DIAL.test(hint) || /^\+\d{1,4}$/.test((el.value || '').trim())) return 'dial';
    if (el.type === 'search' || /search|cerca|field-keywords|query|\bq\b/.test(hint)) return 'search';
    if (el.type !== 'email' && /one-time-code|otp|2fa|mfa|verif|codice|\bcode\b|\bpin\b/.test(hint)) return 'code';
    if (el.type === 'email' || /email|e-mail|username|user|login|account|claim/.test(hint)) return 'username';
    if (el.type === 'tel' || /\btel\b|phone|cellulare|telefono|mobile/.test(hint)) return 'phone';
    return 'text';
  };
  const inputs = [...document.querySelectorAll('input,textarea,select')].filter(visible).map(el => ({el, kind: kindOf(el)})).filter(f => f.kind);
  // A code in boxes, a digit each (an SMS code): one field, the first box (put types the code across them all).
  // Boxes: one character long, or narrow, or named in a row (Glovo's code-0 … code-3).
  const candidates = inputs.filter(f => f.el.tagName === 'INPUT' && ['code', 'text', 'phone'].includes(f.kind));
  let boxes = candidates.filter(f => f.el.maxLength === 1 || f.el.getBoundingClientRect().width <= 72);
  if (boxes.length < 4) {
    const stems = {};
    candidates.forEach(f => { const s = boxStem(f.el); if (s) (stems[s] = stems[s] || []).push(f); });
    boxes = Object.values(stems).sort((x, y) => y.length - x.length)[0] || [];
  }
  if (boxes.length >= 4 && boxes.length <= 8) {
    boxes[0].kind = 'code';
    boxes[0].label = 'Code';
    boxes.slice(1).forEach(f => { f.kind = 'box'; });
  }
  const search = inputs.find(f => f.kind === 'search');
  const query = clean((search && search.el.value) || params.get('k') || params.get('q') || params.get('query') ||
    params.get('search') || params.get('keywords') || '').slice(0, 80) || null;
  const pathOf = a => { try { const u = new URL(a.href); return u.host + u.pathname.replace(/\/ref=.*$/, ''); } catch (e) { return null; } };
  const iconEl = document.querySelector('link[rel~="apple-touch-icon"],link[rel~="icon"],link[rel="shortcut icon"]');
  const out = {kind: 'page', site: location.hostname.replace(/^www\./, ''), title: clean(document.title).slice(0, 100),
               url: location.href, icon: abs(iconEl ? iconEl.getAttribute('href') : '/favicon.ico'), query,
               items: [], rows: [], product: null, cart: null, form: null, captcha: null, signin: null};

  // A CAPTCHA: a challenge frame, or a picture of characters to type.
  const challenge = /captcha|robot|human|umano|verifica|verify|security check|controllo di sicurezza|caratteri/i.test(body.slice(0, 4000));
  const frame = [...document.querySelectorAll('iframe')].find(f => visible(f) && !f.closest('.grecaptcha-badge') &&
    /recaptcha|hcaptcha|turnstile|challenges\.cloudflare|arkose|funcaptcha|captcha/i.test((f.src || '') + ' ' + (f.title || '')) &&
    f.getBoundingClientRect().width >= 120);
  const picture = [...document.images].find(img => visible(img) && /captcha/i.test([img.src, img.alt, img.id, img.className].join(' ')));
  if (picture || (frame && challenge)) {
    const holder = picture ? (picture.closest('form') || document.body) : document.body;
    const input = picture && [...holder.querySelectorAll('input')].find(i => visible(i) && ['text', 'search', ''].includes(i.type || ''));
    const submit = picture && [...holder.querySelectorAll('button,input[type=submit]')].find(visible);
    const kind = picture ? 'text' : /bframe|challenge/i.test(frame.src) ? 'grid'
      : /recaptcha|turnstile|hcaptcha/i.test(frame.src) ? 'checkbox' : 'other';
    out.kind = 'captcha';
    out.captcha = {kind, ref: refOf(picture || frame), input_ref: input ? refOf(input) : null,
                   submit_ref: submit ? refOf(submit) : null};
  }

  // A login or a code: the fields, the button that sends them, the choices and "stay logged in".
  // A second step: the page says a code (or a link) was sent, though its field doesn't say "code".
  const SENT = /abbiamo inviato|ti (è stato|abbiamo) (inviato|mandato)|we('ve| have| just)? sent|check your (phone|messages|email|inbox)|controlla (il (tuo )?telefono|i messaggi|la (tua )?(email|casella))|inserisci il codice|enter the (code|\d.digit)|codice di verifica|verification code|codice (a|di) \d cifre|\d.digit code/;
  const sent = !search && SENT.test(lower.slice(0, 3000));
  const pw = inputs.find(f => f.kind === 'password');
  if (sent && !inputs.some(f => f.kind === 'code')) {
    const typed = inputs.find(f => f.kind === 'text');
    if (typed) typed.kind = 'code';
  }
  const code = inputs.find(f => f.kind === 'code');
  const user = inputs.find(f => f.kind === 'username' || f.kind === 'phone');
  const loginish = /sign.?in|log.?in|signin|accedi|accesso|anmelden|connexion|iniciar|\/ap\/|auth|account/.test(path + ' ' + out.title.toLowerCase());
  const codeish = code && (sent || code.el.autocomplete === 'one-time-code' || (code.el.maxLength > 0 && code.el.maxLength <= 8) ||
    /codice|code|otp|verifica|verification|sms/.test(lower.slice(0, 3000)));
  if (out.kind === 'page' && sent && !pw && !code && !user && !inputs.length) {
    // Nothing to type here: a link to tap, or the site's app to approve in. Still the user's turn, on the real page.
    out.kind = 'code';
    out.form = {fields: [], submit: null, choices: [], remember: null, remembered: null, error: null, sent: true};
  }
  if (out.kind === 'page' && (pw || codeish || (user && loginish && !search))) {
    const first = (pw || (codeish && code) || user).el;
    const root = first.form || first.closest('form,[role=dialog],main') || document.body;
    const fields = inputs.filter(f => root.contains(f.el) && ['username', 'password', 'code', 'phone', 'dial', 'text'].includes(f.kind))
      .slice(0, 4).map(f => ({ref: refOf(f.el), kind: f.kind, label: f.label || labelOf(f.el) || null, filled: !!f.el.value,
                              ...(f.kind === 'dial' ? {value: dialOf(f.el)} : {})}));
    const GO = /continu|accedi|sign.?in|log.?in|avanti|next|verific|verify|invia|submit|conferma|confirm|ok\b|entra/i;
    const submit = [...root.querySelectorAll('button[type=submit],input[type=submit]')].find(visible) ||
      [...root.querySelectorAll('button,[role=button],input[type=button],a')].filter(visible).find(b => GO.test(textOf(b)));
    const choices = [...root.querySelectorAll('input[type=radio]')].filter(r => visible(r) || (r.labels && r.labels[0] && visible(r.labels[0])))
      .slice(0, 6).map(r => ({ref: refOf(r), text: clean((r.labels && r.labels[0] && r.labels[0].innerText) || r.value).slice(0, 80)}));
    const remember = [...root.querySelectorAll('input[type=checkbox]')].find(c =>
      /resta|ricorda|remember|keep me|stay|mantieni/i.test(clean((c.labels && c.labels[0] && c.labels[0].innerText) || c.name || c.id)));
    const alert = [...document.querySelectorAll('[role=alert],[aria-live=assertive],[class*=error],[class*=alert],[id*=error]')]
      .find(a => visible(a) && clean(a.innerText).length > 3 && clean(a.innerText).length < 300);
    out.kind = pw || !codeish ? 'login' : 'code';
    const said = submit && (textOf(submit) || (submit.parentElement && textOf(submit.parentElement)));
    out.form = {fields, submit: submit ? {ref: refOf(submit), text: said || null} : null, choices,
                remember: remember ? refOf(remember) : null, remembered: remember ? remember.checked : null,
                error: alert ? clean(alert.innerText).slice(0, 200) : null};
  }

  // A login's ways in, with nothing to type yet (Glovo after the code: "Continua con la password", Facebook…): its
  // buttons as choices, each pressed for the user.
  if (out.kind === 'page' && loginish && !inputs.some(f => !['box', 'search'].includes(f.kind))) {
    const holder = document.querySelector('[role=dialog]') || document.querySelector('main') || document.body;
    const WAY = /continu|password|accedi|log.?in|sign.?in|facebook|google|apple|e-?mail|telefono|phone|sms|codice|code|account/i;
    const ways = [...holder.querySelectorAll('button,[role=button],a')].filter(visible)
      .map(b => ({el: b, text: textOf(b)})).filter(b => b.text && b.text.length <= 60 && WAY.test(b.text));
    if (ways.length) {
      out.kind = 'login';
      out.form = {fields: [], submit: null, choices: ways.slice(0, 6).map(b => ({ref: refOf(b.el), text: b.text})),
                  remember: null, remembered: null, error: null};
    }
  }

  // Result tiles: each product link's card (the biggest box around it with no other link's picture), with its
  // picture, name and price.
  const tiles = [], seen = new Set(), pictures = new Set(), names = new Set();
  const AD = /^(annuncio sponsorizzato|sponsorizzato|sponsored|ad|pubblicità)\s*[–:-]?\s*/i;
  const CTA = /^(scopri|discover|shop now|acquista ora|vedi tutt|see all|mostra|show more)/i;
  for (const a of document.querySelectorAll('a[href]')) {
    if (tiles.length >= 24) break;
    const p = pathOf(a);
    if (!p || p === location.host + location.pathname || seen.has(p) || !visible(a) || a.closest('header,nav,footer,[role=navigation],[role=banner],#nav-belt,#nav-main')) continue;
    seen.add(p);
    let card = null;
    for (let i = 0, el = a; i < 8 && el && el !== document.body; i++, el = el.parentElement) {
      const imgs = [...el.querySelectorAll('img')].filter(imgSrc);
      if (imgs.some(img => { const l = img.closest('a[href]'); return l && pathOf(l) !== p; })) break;
      if (imgs.length) card = el;
    }
    if (!card) continue;
    const img = [...card.querySelectorAll('img')].find(imgSrc);
    const named = [...card.querySelectorAll('h2,h3,h4'), ...card.querySelectorAll('[class*=title],[class*=Title],[class*=name],[class*=Name]'),
                   ...card.querySelectorAll('a')].map(textOf).map(t => t.replace(AD, '')).filter(t => t.length >= 6 && !PRICE.test(t) && !CTA.test(t));
    const title = (named[0] || clean(img.alt).replace(AD, '')).slice(0, 120);
    const image = imgSrc(img), key = title.toLowerCase().slice(0, 30);
    if (title.length < 6 || CTA.test(title) || pictures.has(image) || names.has(key)) continue;
    pictures.add(image); names.add(key);
    tiles.push({title, price: priceIn(card.textContent), image, ref: refOf(a)});
  }

  // Things with their own "+" / "Add" button and no link (a menu's dishes): the button's card, with its picture,
  // name and price. Pressing the button adds it.
  const ADD = /^(\+|add|aggiungi|increase quantity|aumenta( la)? quantit[aà]|add to (cart|basket|bag)|aggiungi al carrello)$/i;
  const said = b => clean(b.getAttribute('aria-label') || b.innerText || b.value || '');
  for (const b of buttons()) {
    if (tiles.length >= 24) break;
    if (!ADD.test(said(b)) || b.closest('a[href],header,nav,footer')) continue;
    let card = b;
    for (let i = 0; i < 6 && card.parentElement && card.parentElement !== document.body; i++) {
      const up = card.parentElement;
      if ([...up.querySelectorAll('button,[role=button]')].some(o => o !== b && ADD.test(said(o)))) break;
      card = up;
    }
    const img = [...card.querySelectorAll('img')].find(imgSrc);
    const price = priceIn(card.textContent);
    if (card === b || (!img && !price)) continue;
    const title = ((card.innerText || '').split('\n').map(clean)
      .find(t => t.length >= 3 && !ADD.test(t) && !PRICE.test(t) && !/^-?\d+\s?%/.test(t)) || '').replace(AD, '').slice(0, 120);
    const image = img ? imgSrc(img) : null, key = title.toLowerCase().slice(0, 30);
    if (title.length < 3 || names.has(key) || (image && pictures.has(image))) continue;
    if (image) pictures.add(image);
    names.add(key);
    tiles.push({title, price, image, ref: refOf(b)});
  }

  // Rows with a start and an end time and no pictures (trains, buses, flights, slots): each row is the biggest box
  // around two to six times that has no other row's times; its line, how long, how many changes and the price.
  const TIME = /(?<![\d:.,])([01]?\d|2[0-3])[:.]([0-5]\d)(?![\d:.,])(?!\s?(€|EUR|%))/g;  // text runs together: no \b
  // An element's text with a space between its pieces, hidden ones too (textContent runs "2713" into "05:20").
  const spaced = el => {
    const w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let t = '', n;
    while ((n = w.nextNode())) t += n.nodeValue + ' ';
    return t;
  };
  const timesIn = t => [...t.matchAll(TIME)].map(m => `${m[1].padStart(2, '0')}:${m[2]}`);
  const rows = [], held = [];
  const SPOTS = 'li,tr,article,a[href],button,[role=button],[role=listitem],[role=option],[role=row],div,section';
  for (const el of document.querySelectorAll(SPOTS)) {
    if (rows.length >= 12) break;
    const raw = el.textContent || '';  // fast first: most of the page has no two times
    if (raw.length > 1500 || (raw.match(/\d[:.][0-5]\d/g) || []).length < 2 || timesIn(spaced(el)).length < 2) continue;
    // The smallest box with two times (none of its children has two), grown while its parent has no more.
    if ([...el.querySelectorAll(SPOTS)].some(c => timesIn(spaced(c)).length >= 2)) continue;
    if (!visible(el) || el.closest('header,nav,footer')) continue;
    const times = timesIn(el.innerText || '');
    if (times.length < 2 || times.length > 6) continue;
    let row = el;
    while (row.parentElement && row.parentElement !== document.body &&
           timesIn(row.parentElement.innerText || '').length === times.length) row = row.parentElement;
    if (held.some(h => h.contains(row) || row.contains(h))) continue;
    held.push(row);
    const lines = (row.innerText || '').split('\n').map(clean).filter(Boolean);
    const span = clean(spaced(row)).match(/\b(\d{1,2}\s?h(?:\s?\d{1,2}\s?(?:min|m)\b)?|\d{1,3}\s?min)\b/i);
    const changes = clean(spaced(row)).match(/\b(diretto|direct|nonstop|senza cambi|\d+\s?(?:cambi[oi]?|changes?|scali?|stops?))\b/i);
    const names = lines.filter(t => /[a-z]{3}/i.test(t) && !/\d/.test(t) && t.length <= 40 &&
      !/dettagli|details|selezion|select|acquista|buy|book|prenota|cambi|change|scal|stop|diretto|direct/i.test(t));
    // The train, the bus or the flight ("Regionale Veloce 2747", "Frecciarossa 9512", "Italo 8971"), from the row's
    // text (screen-reader text too), else its first name.
    const SERVICE = /\b(Frecciarossa|Frecciargento|Frecciabianca|Intercity(?: Notte)?|Eurocity|Euronight|Regionale Veloce|Regionale|Italo|Railjet|TGV|ICE|Flixbus|FlixTrain|Bus)\b[\s;:]*(\d{2,5})?/i;
    let svc = null;
    const own = timesIn(spaced(row));  // hidden ones too (a change's times in its folded details)
    for (let box = row, up = 0; box && up < 4 && !svc; box = box.parentElement, up++) {
      if (timesIn(spaced(box)).some(t => !own.includes(t))) break;  // another row's times: too far
      svc = spaced(box).match(SERVICE);
    }
    const name = svc ? clean(svc[1] + (svc[2] ? ' ' + svc[2] : '')) : names[0];
    const places = [...new Set(names)].filter(t => !svc || !t.includes(svc[1])).slice(0, 2);
    const go = row.matches('a[href],button,[role=button],[role=option]') ? row
      : row.querySelector('a[href],button,[role=button],input[type=radio]') || row;
    rows.push({times: [times[0], times[1]], title: name || null, places,
               detail: [span && span[0], changes && changes[0]].filter(Boolean).join(' · ') || null,
               price: priceIn(spaced(row)), ref: refOf(go)});
  }

  // A product: JSON-LD first, then the page's own tags, then its heading, price and biggest picture.
  const ld = [];
  const take = o => {
    if (!o || typeof o !== 'object') return;
    if (Array.isArray(o)) return o.forEach(take);
    const t = o['@type'];
    if (t === 'Product' || (Array.isArray(t) && t.includes('Product'))) ld.push(o);
    if (o['@graph']) take(o['@graph']);
  };
  for (const sc of document.querySelectorAll('script[type="application/ld+json"]')) { try { take(JSON.parse(sc.textContent)); } catch (e) {} }
  // The product's name: a heading the tab's title starts with (an h1 can be a hidden "summary" one), else the h1.
  const docTitle = out.title.toLowerCase();
  const headings = [...document.querySelectorAll('h1,[id*=productTitle],[id*=product-title],[class*=product-title],[class*=productTitle],[itemprop=name]')]
    .filter(h => visible(h) && clean(h.innerText).length >= 4);
  const h1 = headings.find(h => docTitle.includes(clean(h.innerText).toLowerCase().slice(0, 16))) || headings[0];
  const cartButton = buttons().find(b => /aggiungi al carrello|add to (cart|basket|bag)|in den einkaufswagen|ajouter au panier|añadir a la cesta/i.test(textOf(b)));
  const productPath = /\/dp\/|\/gp\/product|\/gp\/aw\/d\/|\/products?\/|\/p\/|\/item\/|\/prodotto/.test(path);
  if (ld.length || meta('og:type') === 'product' || (productPath && h1) || (cartButton && h1 && !query && tiles.length < 6)) {
    const p = ld[0] || {};
    const offer = Array.isArray(p.offers) ? p.offers[0] : (p.offers || {});
    const image = typeof p.image === 'string' ? p.image : Array.isArray(p.image) ? (typeof p.image[0] === 'string' ? p.image[0] : p.image[0] && p.image[0].url) : p.image && p.image.url;
    let best = null, area = 0;
    for (const img of document.images) {
      const r = img.getBoundingClientRect();
      if (!imgSrc(img) || r.width < 100 || r.top + scrollY > vh * 1.5) continue;
      if (r.width * r.height > area) { area = r.width * r.height; best = imgSrc(img); }
    }
    const priced = [...document.querySelectorAll('[itemprop=price],[class*=price],[id*=price]')].filter(visible).map(e => priceIn(e.textContent)).find(Boolean);
    const amount = offer.price || offer.lowPrice || meta('product:price:amount');
    const currency = offer.priceCurrency || meta('product:price:currency');
    const rating = (p.aggregateRating && p.aggregateRating.ratingValue) || ((lower.match(/(\d[.,]\d)\s*(?:su|out of|von|sur|de)\s*5/) || [])[1]);
    out.product = {title: clean(p.name || (h1 && h1.innerText) || meta('og:title') || out.title).slice(0, 140),
                   price: amount ? `${amount}${currency ? ' ' + currency : ''}` : priced || null,
                   image: abs(image) || meta('og:image') || best,
                   rating: rating ? Number(String(rating).replace(',', '.')) || null : null};
  }

  // The cart: how many and the total.
  const badge = document.querySelector('#nav-cart-count,[id*=cart-count],[class*=cart-count],[class*=cartCount],[data-cart-count]');
  const count = badge ? parseInt(clean(badge.innerText || badge.getAttribute('data-cart-count')), 10) : NaN;
  const total = !/cart|basket|carrello|checkout|order-summary|riepilogo|\/buy|spc|cassa|aw\/c\b/.test(path) ? null : (body.match(new RegExp('(?:subtotale|totale ordine|totale|subtotal|order total|total)[^€$£\\d]{0,40}(' + PRICE.source + ')', 'i')) || [])[1];
  if (!isNaN(count) || total) out.cart = {count: isNaN(count) ? null : count, total: total || null};

  // A form to fill in on the page itself (from and to, dates), not the site's search box or a login.
  const bookingForm = inputs.filter(f => f.kind === 'text' &&
    !f.el.closest('header,nav,footer,[role=banner],[role=navigation]')).length >= 2;
  if (out.kind === 'page') {
    if (/ordine (effettuato|confermato|ricevuto)|grazie per (il tuo |l')?ordine|order (placed|confirmed)|thank(s| you) for your order/.test(lower)) out.kind = 'confirmation';
    else if (/checkout|order-summary|riepilogo|\/buy\/|\/spc\b|gp\/buy|\/cassa|\/pagamento|\/payment/.test(path)) out.kind = 'checkout';
    else if (/\/cart\b|\/basket\b|\/carrello|\/bag\b|gp\/aw\/c\b|gp\/cart/.test(path)) out.kind = 'cart';
    else if (out.product && (ld.length || productPath || meta('og:type') === 'product')) out.kind = 'product';
    else if (rows.length >= 3 && tiles.filter(t => t.image).length < 3) out.kind = 'rows';
    // A list of things: search results, a shop's or a restaurant's menu, a list of restaurants. Not a home page
    // with a booking form to fill in (Trenitalia's from, to and date): its promo banners with a price aren't results.
    else if (tiles.length >= 3 && (query || /search|\/s\b|cerca|ricerca/.test(path) ||
             (!out.product && !bookingForm && tiles.filter(t => t.image || t.price).length >= 3))) out.kind = 'results';
    else if (out.product) out.kind = 'product';
  }
  // The way to the login, on a page that isn't one ("Accedi ›" on a shop's home).
  if (!out.form && !out.captcha) {
    const way = [...document.querySelectorAll('a[href],button,[role=button]')].filter(visible).find(el => {
      const t = textOf(el);
      return t.length <= 40 && /\b(accedi|log ?in|sign ?in|anmelden|se connecter|iniciar sesi[oó]n)\b/i.test(t);
    });
    if (way) out.signin = refOf(way);
  }
  if (out.kind === 'results') out.items = tiles.filter(t => t.price).concat(tiles.filter(t => !t.price)).slice(0, 6);
  out.rows = out.kind === 'rows' ? rows.slice(0, 8) : [];
  if (out.kind !== 'product') out.product = out.kind === 'checkout' || out.kind === 'cart' ? null : out.product;
  document.documentElement.dataset.aideNext = String(next);
  return out;
}
"""


class Browser:
    def __init__(self, root: Path, headed: bool = False, dial: str = "+39", idle: float = IDLE):
        self.root = root
        self.idle = idle  # seconds a site's browser stays open with no page in use (prune)
        self.headed = headed  # under Xvfb (a DISPLAY): harder for sites to tell from a person's browser
        self.dial = dial  # the user's dialling code, suggested for a login's code field
        self._pw = None
        self._ua: str | None = None
        self._contexts: dict[str, object] = {}  # site -> BrowserContext
        self._used: dict[str, float] = {}  # site -> monotonic time its pages were last used
        self._pages: dict[tuple[str, str], object] = {}  # (owner, site) -> Page
        self._current: dict[str, str] = {}  # owner -> site of its current page
        self._acts: dict[str, dict] = {}  # owner -> what the model did last, for the live view
        self._notes: dict[str, str] = {}  # owner -> the model's line for its next action
        self._seq = 0
        self._lock = asyncio.Lock()

    @staticmethod
    def available() -> bool:
        """Playwright is installed and has its Chromium."""
        try:
            from playwright._impl._driver import compute_driver_executable  # noqa: F401
            from playwright.sync_api import sync_playwright  # noqa: F401
        except ImportError:
            return False
        cache = Path.home() / ".cache" / "ms-playwright"
        return _CHROME.exists() or any(cache.glob("chromium-*/chrome-linux*/chrome")) or any(cache.glob("chromium-*/chrome-mac*"))

    # -- sites and pages -----------------------------------------------------

    async def _context(self, site: str):
        async with self._lock:
            if site in self._contexts:
                return self._contexts[site]
            if self._pw is None:
                from playwright.async_api import async_playwright
                self._pw = await async_playwright().start()
            if self._ua is None:
                self._ua = _UA.format(v=await self._version())
            profile = self.root / check_site(site)
            profile.mkdir(parents=True, exist_ok=True)
            look = {"screen": SCREEN, "args": _ARGS + _GPU_ARGS} if self.headed else \
                {"screen": VIEWPORT, "args": _ARGS, "user_agent": self._ua}
            context = await self._pw.chromium.launch_persistent_context(
                str(profile), channel="chrome" if _CHROME.exists() else "chromium", headless=not self.headed,
                viewport=VIEWPORT, device_scale_factor=SCALE, locale="it-IT", timezone_id="Europe/Rome",
                ignore_default_args=["--enable-automation"], **look)
            context.set_default_timeout(ACTION_TIMEOUT)
            context.set_default_navigation_timeout(LOAD_TIMEOUT)
            context.on("page", lambda page: self._opened(site, page))
            context.on("close", lambda _: self._closed(site, context))
            self._contexts[site] = context
            return context

    def _closed(self, site: str, context) -> None:
        """Its browser went away (Chrome quits with its last page): the next page launches it again. Kept, every
        page after an errand's retry failed with TargetClosedError (2026-12-15, 2026-12-21)."""
        if self._contexts.get(site) is context:
            self._contexts.pop(site, None)

    async def _version(self) -> str:
        """The browser's major version as Chrome's User-Agent gives it (157.0.0.0)."""
        try:
            binary = str(_CHROME) if _CHROME.exists() else self._pw.chromium.executable_path
            proc = await asyncio.create_subprocess_exec(binary, "--version",
                                                        stdout=asyncio.subprocess.PIPE,
                                                        stderr=asyncio.subprocess.DEVNULL)
            out, _ = await asyncio.wait_for(proc.communicate(), 10)
            if m := re.search(r"(\d+)\.\d+\.\d+\.\d+", out.decode()):
                return f"{m.group(1)}.0.0.0"
        except Exception:
            log.warning("couldn't read Chromium's version", exc_info=True)
        return "141.0.0.0"

    def _opened(self, site: str, page) -> None:
        """A page a click opened (target=_blank): it becomes its opener's owner's current page."""
        async def adopt():
            opener = await page.opener()
            for (owner, s), p in list(self._pages.items()):
                if s == site and p is opener:
                    self._pages[(owner, site)] = page
                    return
        asyncio.get_running_loop().create_task(adopt())

    def page(self, owner: str):
        """The owner's current page, or None."""
        site = self._current.get(owner)
        page = self._pages.get((owner, site)) if site else None
        if page is None or page.is_closed():
            return None
        self._used[site] = time.monotonic()
        return page

    def _page(self, owner: str):
        page = self.page(owner)
        if page is None:
            raise BrowserError("No page is open: open_page first.")
        return page

    def where(self, owner: str) -> dict | None:
        page = self.page(owner)
        if page is None:
            return None
        return {"url": page.url, "site": self._current[owner]}

    def last_action(self, owner: str) -> dict | None:
        """What the model did last on the owner's page, for the live view to show:
        {seq, kind (open, click, type, choose, press, scroll, back), x, y (the element's middle, 0–1 across the
        visible page, or None), label, note (the model's line, or None)}. Also read, find and look (a screenshot).
        Typing into a password field has no label."""
        return self._acts.get(owner)

    def narrate(self, owner: str, note: str | None) -> None:
        """The model's own line for what it does next ("Checking the reviews"), shown with that action."""
        if note and note.strip():
            self._notes[owner] = " ".join(note.split())[:90]

    def _did(self, owner: str, kind: str, label: str | None = None, box: dict | None = None) -> None:
        self._seq += 1
        x = y = None
        if box:
            x = round(min(1.0, max(0.0, (box["x"] + box["width"] / 2) / VIEWPORT["width"])), 3)
            y = round(min(1.0, max(0.0, (box["y"] + box["height"] / 2) / VIEWPORT["height"])), 3)
        self._acts[owner] = {"seq": self._seq, "kind": kind, "x": x, "y": y,
                             "label": (" ".join(label.split())[:60] or None) if label else None,
                             "note": self._notes.pop(owner, None)}

    async def _where_is(self, locator) -> tuple[dict | None, str | None]:
        """The element's box on screen (scrolled into view) and what it says (None for a password field)."""
        try:
            await locator.scroll_into_view_if_needed(timeout=3000)
            box = await locator.bounding_box(timeout=1000)
            label = await locator.evaluate(
                "e => e.type === 'password' ? null : [(e.innerText || e.value || e.getAttribute('aria-label')"
                " || e.getAttribute('placeholder') || e.title || e.alt || '').trim(), e.dataset.aideFor]"
                ".filter(Boolean).join(' · ')", timeout=1000)
            return box, label
        except Exception:
            return None, None

    async def open(self, owner: str, url: str) -> str:
        url = full_url(url)
        if await inside(url):
            raise BrowserError(PRIVATE)
        site = site_of(url)
        self._did(owner, "open", urlparse(url).netloc.removeprefix("www.") + urlparse(url).path[:40].rstrip("/"))
        page = self._pages.get((owner, site))
        if page is None or page.is_closed():
            for attempt in (1, 2):
                context = await self._context(site)
                blank = [p for p in context.pages if p.url == "about:blank" and p not in self._pages.values()]
                try:
                    page = blank[0] if blank else await context.new_page()
                    break
                except Exception as e:  # a browser that closed without saying so: launched again, once
                    if attempt == 2 or "closed" not in str(e):
                        raise
                    log.warning("the browser for %s had closed: launching it again", site)
                    self._closed(site, context)
            self._pages[(owner, site)] = page
        self._current[owner] = site
        self._used[site] = time.monotonic()
        try:
            await page.goto(url, wait_until="domcontentloaded")
        except Exception as e:
            raise BrowserError(f"The page didn't load: {str(e).splitlines()[0][:200]}") from None
        await self._settle(page)
        return await self._heading(page)

    async def close(self, owner: str) -> None:
        for key in [k for k in self._pages if k[0] == owner]:
            page = self._pages.pop(key)
            try:
                await page.close()
            except Exception:
                pass
        self._current.pop(owner, None)
        self._acts.pop(owner, None)
        self._notes.pop(owner, None)

    async def prune(self) -> None:
        """Close the browsers of sites with no page in use for `idle` seconds."""
        now = time.monotonic()
        for site, context in list(self._contexts.items()):
            busy = any(s == site and not p.is_closed() for (_, s), p in self._pages.items())
            if not busy and now - self._used.get(site, 0) >= self.idle:
                self._contexts.pop(site, None)
                try:
                    await context.close()
                except Exception:
                    pass

    def sites(self) -> list[dict]:
        """The sites with a profile (the user may be logged in there), most recently used first."""
        if not self.root.exists():
            return []
        out = []
        for d in self.root.iterdir():
            if d.is_dir() and _SITE.match(d.name):
                used = max((f.stat().st_mtime for f in d.glob("Default/*") if f.is_file()), default=d.stat().st_mtime)
                out.append({"site": d.name, "used_at": datetime.fromtimestamp(used, timezone.utc).isoformat(),
                            "open": d.name in self._contexts})
        return sorted(out, key=lambda s: s["used_at"], reverse=True)

    async def user_agent(self) -> str:
        """The User-Agent every profile sends (the installed Chrome's own): a login handed over as cookies must have
        been made with it (Esse3 checks)."""
        async with self._lock:
            if self._ua is None:
                if self._pw is None:
                    from playwright.async_api import async_playwright
                    self._pw = await async_playwright().start()
                self._ua = _UA.format(v=await self._version())
            return self._ua

    async def add_cookies(self, site: str, cookies: list[dict]) -> None:
        """Cookies into a site's profile, before an errand opens its pages (an Esse3 errand: the login the server
        made itself, `UnitoSession.handoff`). `forget(site)` deletes them again."""
        context = await self._context(check_site(site))
        if cookies:
            await context.add_cookies(cookies)

    async def forget(self, site: str) -> bool:
        """Log out of a site for good: close it and delete its profile (cookies, saved logins)."""
        check_site(site)
        for key in [k for k in self._pages if k[1] == site]:
            self._pages.pop(key, None)
        for owner in [o for o, s in self._current.items() if s == site]:
            self._current.pop(owner)
        if context := self._contexts.pop(site, None):
            try:
                await context.close()
            except Exception:
                pass
        profile = self.root / site
        if profile.exists():
            shutil.rmtree(profile)
            return True
        return False

    async def stop(self) -> None:
        for context in list(self._contexts.values()):
            try:
                await context.close()
            except Exception:
                pass
        self._contexts.clear()
        if self._pw is not None:
            await self._pw.stop()
            self._pw = None

    # -- what the model does -------------------------------------------------

    async def _settle(self, page) -> None:
        try:
            await page.wait_for_load_state("domcontentloaded", timeout=LOAD_TIMEOUT)
        except Exception:
            pass
        await asyncio.sleep(SETTLE)
        if await inside(page.url):  # a redirect or a link led there: nothing of it is read
            try:
                await page.goto("about:blank")
            except Exception:
                pass
            raise BrowserError(PRIVATE)

    async def _heading(self, page) -> str:
        try:
            title = await page.title()
        except Exception:
            title = ""
        return f"{title or '(no title)'} — {page.url}"

    async def read(self, owner: str, everything: bool = False) -> str:
        page = self._page(owner)
        self._did(owner, "read")
        try:
            got = await page.evaluate(_READ_JS, {"everything": everything, "limit": READ_LIMIT})
        except Exception as e:
            raise BrowserError(f"Couldn't read the page (it may still be loading): {str(e)[:160]}") from None
        head = f"Page: {got['title'] or '(no title)'} — {got['url']}\nScreen {got['at']} of {got['screens']}"
        tail = "\n(more below: scroll down, or find_on_page)" if got["more"] else ""
        return head + "\n" + "\n".join(got["lines"]) + tail

    async def find(self, owner: str, text: str) -> str:
        self._did(owner, "find", text)
        found = await self._page(owner).evaluate(_FIND_JS, text)
        return "\n".join(found) if found else f"Nothing on this page says {text!r}."

    def _ref(self, page, ref: str):
        if not re.fullmatch(r"\d{1,6}", str(ref)):
            raise BrowserError(f"{ref!r} isn't a ref: use the number in brackets from read_page")
        return page.locator(f'[data-aide-ref="{ref}"]').first

    async def inspect(self, owner: str, ref: str) -> dict:
        """What the element is: {tag, type, text, sensitive}. BrowserError when the page has no such ref now."""
        locator = self._ref(self._page(owner), ref)
        if await locator.count() == 0:
            raise BrowserError(f"There's no [{ref}] on the page now: read_page again.")
        return await locator.evaluate(_INSPECT_JS)

    async def focused(self, owner: str) -> dict:
        """inspect() for the focused element (what Enter would act on)."""
        return await self._page(owner).evaluate(f"() => ({_INSPECT_JS})(document.activeElement || document.body)")

    async def click(self, owner: str, ref: str) -> str:
        page = self._page(owner)
        locator = self._ref(page, ref)
        if await locator.count() == 0:
            raise BrowserError(f"There's no [{ref}] on the page now: read_page again.")
        box, label = await self._where_is(locator)
        self._did(owner, "click", label, box)
        try:
            await self._tap(locator)
        except Exception as e:
            raise BrowserError(f"Couldn't click [{ref}]: {self._why(e)}") from None
        await self._settle(page)
        return "Clicked. Now: " + await self._heading(self._page(owner))

    @staticmethod
    def _why(e: Exception) -> str:
        """Playwright's error in a line, naming what covers the element when something does (a banner, a bar)."""
        text = str(e)
        if m := re.findall(r"(<[^/>][^>]{0,119}>)[^<\n]*(?:</\w+>)?(?: from <[^>]{1,80}>…</\w+> subtree)? intercepts pointer events", text):
            return f"something is over it: {m[-1]}. Close or scroll past it first (read_page)."
        return text.splitlines()[0][:200]

    @staticmethod
    async def _tap(locator) -> None:
        try:
            await locator.scroll_into_view_if_needed(timeout=3000)
            await locator.click(timeout=4000)
        except Exception:
            # Playwright's retries scroll it under a sticky bar (Trenitalia's): in the middle of the screen, and a tap
            # on that spot when it's the element that's there (not a banner over it).
            spot = await locator.evaluate(_ON_TOP_JS)
            if not spot:
                raise
            await locator.page.mouse.click(spot["x"], spot["y"])

    async def fill(self, owner: str, ref: str, text: str, submit: bool = False) -> str:
        page = self._page(owner)
        locator = self._ref(page, ref)
        if await locator.count() == 0:
            raise BrowserError(f"There's no [{ref}] on the page now: read_page again.")
        box, label = await self._where_is(locator)
        self._did(owner, "type", None if label is None else text, box)  # never what goes in a password field
        try:
            if _DIAL_CODE.match(text.strip()) and await locator.evaluate(_IS_DIAL_JS):
                await self._dial(page, locator, text)
                return f"Set the dialling code to {text.strip()}."
            if await locator.evaluate("e => e.readOnly === true"):
                # A field that opens its own search when tapped (stations, places, dates): type in that one.
                await self._tap(locator)
                await page.wait_for_timeout(700)
                locator = page.locator("input:focus:not([readonly]), textarea:focus, [contenteditable=true]:focus")
                if await locator.count() == 0:
                    raise BrowserError(f"[{ref}] can't be typed in: tapping it opened something else. read_page to "
                                       "see what.")
            # The last letter as a real keystroke: autocompletes that wait for one (stations, places) open their list.
            await locator.fill(text[:-1])
            await locator.press_sequentially(text[-1:])
            if submit:
                await locator.press("Enter")
        except BrowserError:
            raise
        except Exception as e:
            raise BrowserError(f"Couldn't type in [{ref}]: {self._why(e)}") from None
        if submit:
            await self._settle(page)
            return "Typed and pressed Enter. Now: " + await self._heading(self._page(owner))
        return "Typed."

    async def choose(self, owner: str, ref: str, option: str, check=None) -> str:
        """`check(info)` (inspect's) sees what a made-up dropdown is about to click and raises to stop it."""
        locator = self._ref(self._page(owner), ref)
        box, _ = await self._where_is(locator)
        self._did(owner, "choose", option, box)
        try:
            await locator.select_option(label=option)
        except Exception as first:
            if "not a <select>" in str(first):  # a made-up dropdown (a combobox of divs): open it, click the option
                return await self._choose_listed(owner, locator, ref, option, check)
            try:
                await locator.select_option(value=option)
            except Exception as e:
                raise BrowserError(f"Couldn't choose {option!r} in [{ref}]: {str(e).splitlines()[0][:160]}") from None
        await asyncio.sleep(SETTLE)
        return f"Chose {option}."

    async def _choose_listed(self, owner: str, locator, ref: str, option: str, check=None) -> str:
        """`choose` on a dropdown that isn't a <select> (#77: a schedule's Stage filter): click it open, then the
        option by its role, else by its text; when there's none, its options are in the error."""
        page = self._page(owner)
        try:
            await locator.click(timeout=4000)
        except Exception as e:
            raise BrowserError(f"Couldn't open [{ref}]: {self._why(e)}") from None
        await asyncio.sleep(0.4)
        for found in (page.get_by_role("option", name=option),
                      page.locator("[role=listbox] *, ul li, [class*=option]").filter(has_text=option)):
            pick = found.first
            try:
                if await found.count() and await pick.is_visible():
                    if check is not None:  # the option, and the button or link around it: the click reaches both
                        for info in await pick.evaluate(
                                f"e => [e, e.closest('button, a[href], [role=button]')].filter(Boolean)"
                                f".map(x => ({_INSPECT_JS})(x))"):
                            try:
                                check(info)
                            except ValueError:
                                await page.keyboard.press("Escape")
                                raise
                    await pick.click(timeout=3000)
                    await self._settle(page)
                    return f"Chose {option}."
            except ValueError:
                raise
            except Exception:
                continue
        listed = await page.evaluate("() => [...document.querySelectorAll('[role=option]')].filter(o => "
                                     "o.getClientRects().length).map(o => o.innerText.trim()).filter(Boolean)"
                                     ".slice(0, 30)")
        await page.keyboard.press("Escape")
        raise BrowserError(f"[{ref}] has no option {option!r}" +
                           (f"; its options: {', '.join(listed)}" if listed else "") + ".")

    async def thumbnail(self, owner: str) -> str | None:
        """What the page shows now as a small JPEG (base64, 412 px wide), for the app while Aide browses in chat; None
        when there's no page or it won't draw."""
        page = self.page(owner)
        if page is None:
            return None
        try:
            shot = await page.screenshot(type="jpeg", quality=45, scale="css", timeout=3000)
        except Exception:
            return None
        return base64.b64encode(shot).decode()

    async def refuse_cookies(self, owner: str) -> str | None:
        """Presses a cookie banner's Reject (or "only necessary") button, in the page or its frames, so the banner
        doesn't sit over the page taking clicks; what it pressed, or None. For chat's read-only pages (#77)."""
        page = self._page(owner)
        for frame in page.frames:
            try:
                pressed = await frame.evaluate(_REFUSE_COOKIES_JS)
            except Exception:
                continue
            if pressed:
                await asyncio.sleep(0.4)
                await self._settle(page)  # a consent page (Google's) goes on to the page asked for
                return pressed
        return None

    async def press(self, owner: str, key: str) -> str:
        page = self._page(owner)
        self._did(owner, "press", key)
        await page.keyboard.press(key)
        await self._settle(page)
        return f"Pressed {key}. Now: " + await self._heading(self._page(owner))

    async def scroll(self, owner: str, direction: str) -> str:
        page = self._page(owner)
        self._did(owner, "scroll", direction)
        await page.evaluate("d => window.scrollBy(0, d * window.innerHeight * 0.8)", 1 if direction == "down" else -1)
        await asyncio.sleep(0.4)
        return f"Scrolled {direction}."

    async def back(self, owner: str) -> str:
        page = self._page(owner)
        self._did(owner, "back")
        try:
            await page.go_back(wait_until="domcontentloaded")
        except Exception as e:
            raise BrowserError(f"Couldn't go back: {str(e).splitlines()[0][:160]}") from None
        await self._settle(page)
        return "Went back. Now: " + await self._heading(page)

    async def images(self, owner: str) -> list[dict]:
        """The page's pictures by link: [{path, src, alt}] (path as read() writes it; None for an unlinked one)."""
        try:
            return await self._page(owner).evaluate(_IMAGES_JS)
        except BrowserError:
            raise
        except Exception:
            return []

    async def main_image(self, owner: str, url: str) -> str | None:
        """Opens a product page and returns its picture's URL, or None."""
        await self.open(owner, url)
        try:
            return await self._page(owner).evaluate(_MAIN_IMAGE_JS)
        except Exception:
            return None

    async def product(self, owner: str, url: str) -> dict:
        """Opens a product page: {image, sizes} (sizes as _SIZES_JS gives them; [] when the page shows no grid)."""
        await self.open(owner, url)
        page = self._page(owner)
        await self._settle(page)
        out = {"image": None, "sizes": []}
        try:
            out["image"] = await page.evaluate(_MAIN_IMAGE_JS)
        except Exception:
            pass
        try:
            out["sizes"] = await page.evaluate(_SIZES_JS) or []
        except Exception:
            pass
        return out

    async def screenshot(self, owner: str, sharp: bool = False, whole: bool = False) -> bytes:
        """The visible part of the page as a JPEG: CSS pixels for the model, device pixels with `sharp`. `whole`: the
        page from the top down (at most WHOLE_HEIGHT), for a Confirm the user scrolls through to check every answer."""
        if not sharp:
            self._did(owner, "look")
        page = self._page(owner)
        if whole:
            try:
                # as wide as the page too: a questionnaire's table runs past the phone's width (its comment boxes)
                width, height = await page.evaluate(
                    "() => [document.documentElement.scrollWidth, document.documentElement.scrollHeight]")
                return await page.screenshot(type="jpeg", quality=70, scale="device", full_page=True,
                                             clip={"x": 0, "y": 0, "width": min(max(int(width), VIEWPORT["width"]),
                                                                                WHOLE_WIDTH),
                                                   "height": min(int(height), WHOLE_HEIGHT)})
            except Exception:
                log.warning("no whole-page screenshot for %s: the visible part instead", owner, exc_info=True)
        return await page.screenshot(type="jpeg", quality=70 if sharp else 60, scale="device" if sharp else "css")

    async def screenshots(self, owner: str, pieces: int = 1) -> list[bytes]:
        """For the model to read (look_at_page): the visible part of the page (pieces=1), or the page from the top in
        up to `pieces` screens, scrolled one screen at a time so late parts load, then back where it was. JPEGs in
        device pixels (824 wide), sharp enough for small print. A page that is only a picture (a scanned menu opened
        by its address) fits the phone's window too small to read: it's taken alone in a window LOOK_IMAGE big."""
        page = self._page(owner)
        self._did(owner, "look")
        shot = lambda: page.screenshot(type="jpeg", quality=70, scale="device")  # noqa: E731
        if await page.evaluate("() => (document.contentType || '').startsWith('image/')"):
            await page.set_viewport_size(LOOK_IMAGE)
            try:
                await asyncio.sleep(0.3)
                return [await page.screenshot(type="jpeg", quality=80, scale="css")]
            finally:
                await page.set_viewport_size(VIEWPORT)
        if pieces <= 1:
            return [await shot()]
        was = await page.evaluate("() => window.scrollY")
        await page.evaluate("() => window.scrollTo(0, 0)")
        await asyncio.sleep(0.3)
        shots = []
        for _ in range(pieces):
            shots.append(await shot())
            moved = await page.evaluate("() => { const y = window.scrollY; window.scrollBy(0, window.innerHeight);"
                                        " return window.scrollY !== y; }")
            if not moved:
                break
            await asyncio.sleep(0.5)
        await page.evaluate("y => window.scrollTo(0, y)", was)
        return shots

    async def read_whole(self, owner: str, url: str, pages: int = WHOLE_PAGES) -> str:
        """The whole page as it shows (fetch_page): scrolled to the end so late parts load, each folded part opened
        one at a time (an accordion may keep only one open), then Next or Load more pressed until nothing new
        comes, keeping only what each press adds. Opens the page as `owner`; the caller closes it."""
        await self.open(owner, url)
        # A cookie wall is all a page shows until it's answered (Google Flights gave only its consent page), and its
        # tabs ("Consenso", "Dettagli") would be read as the page's (#77).
        await self.refuse_cookies(owner)
        page = self._page(owner)

        async def to_the_end() -> None:
            for _ in range(4):
                height = await page.evaluate("() => document.body ? document.body.scrollHeight : 0")
                await page.evaluate("() => window.scrollTo(0, document.body.scrollHeight)")
                await asyncio.sleep(0.6)
                if await page.evaluate("() => document.body ? document.body.scrollHeight : 0") <= height:
                    break
            await page.evaluate("() => window.scrollTo(0, 0)")

        links: list[list[str]] = []

        async def text_now() -> list[str]:
            await to_the_end()
            try:
                links.extend(await page.evaluate(_LINKS_JS))
            except Exception:
                pass
            folded: list[dict] = []
            n = await page.evaluate(_FOLDS_JS, {"skip": _SKIP_FOLD, "max": WHOLE_FOLDS})
            for i in range(n):
                try:
                    got = await page.evaluate(_FOLD_JS, i)
                except Exception:
                    continue
                if got and got["text"]:
                    folded.append(got)
            lines = _lines(await page.evaluate("() => document.body ? document.body.innerText : ''"))
            shown = "\n".join(lines)
            for part in folded:  # what was folded again by the time the page was read goes under its label
                body = _lines(part["text"])
                if not body or "\n".join(body) in shown:
                    continue
                label = " ".join(part["label"].split())
                at = lines.index(label) + 1 if label in lines else len(lines)
                lines[at:at] = body
            return lines

        seen: set[str] = set()

        async def paged(lines: list[str], out: list[str]) -> list[str]:
            """Presses Next until nothing new comes, adding what each press shows; returns the last page's lines."""
            seen.add("\n".join(lines))
            for n in range(pages):
                try:
                    pressed = await page.evaluate(_NEXT_JS, _SKIP_NEXT)
                except Exception:
                    break  # the click navigated away mid-call: read what came
                if pressed is None:
                    break
                await self._settle(page)
                await asyncio.sleep(0.6)
                now = await text_now()
                new = _new_part(lines, now)
                if not _worth(new) or "\n".join(now) in seen:
                    break  # nothing new, or only a countdown that ticked (a carousel's Next)
                seen.add("\n".join(now))
                out.append(f"--- after pressing “{pressed}” ({n + 2}) ---")
                out += new
                lines = now
            else:
                out.append(f"--- stopped after {pages} pages; there may be more ---")
            return lines

        lines = await text_now()
        out = list(lines)
        lines = await paged(lines, out)
        # Tabs (a programme's days, a product's details): each one not showing, read and paged the same way. The one
        # showing at first gets its label too, or its text reads as no day in particular (#77: a programme's day 1 was
        # taken for day 2).
        shown, read_tabs = None, False
        for i in range(WHOLE_TABS):
            try:
                tab = await page.evaluate(_TAB_JS, {"i": i, "skip": _SKIP_NEXT})
            except Exception:
                break
            if tab is None:
                break
            if tab["selected"]:
                shown = shown or tab["label"]
                continue
            await self._settle(page)
            now = await text_now()
            new = _new_part(lines, now)
            if not _worth(new) or "\n".join(now) in seen:
                continue
            out.append(f"--- tab “{tab['label']}” ---")
            out += new
            lines = await paged(now, out)
            read_tabs = True
        if read_tabs and shown:
            out.insert(0, f"--- tab “{shown}” (showing when the page opened) ---")
        if listed := _link_list(links, page.url):
            out += ["", "--- links on the page ---", *listed]
        return f"{await page.title() or '(no title)'} — {page.url}\n\n" + "\n".join(out)

    async def offer(self, owner: str) -> dict:
        """What the page says about its product's offer, for a price watch (pricewatch.OFFER_JS)."""
        from .pricewatch import OFFER_JS
        page = self._page(owner)
        await self._settle(page)
        return await page.evaluate(OFFER_JS)

    async def text(self, owner: str) -> str:
        """All the page's text, for checking a total before a confirmed click."""
        return await self._page(owner).evaluate("() => document.body ? document.body.innerText : ''")

    # -- the user's live view ------------------------------------------------

    async def scene(self, owner: str) -> dict | None:
        """What kind of page the owner's is and what's on it (_SCENE_JS), or None with no page."""
        page = self.page(owner)
        if page is None:
            return None
        try:
            scene = await page.evaluate(_SCENE_JS)
        except Exception:
            return None  # mid-navigation: next time
        for field in (scene.get("form") or {}).get("fields") or []:
            if field["kind"] == "dial":
                field["suggested"] = self.dial
        return scene

    async def crop(self, owner: str, ref: str) -> tuple[bytes, dict] | None:
        """A JPEG of one element (a CAPTCHA) and its box on the visible page (0–1), or None."""
        locator = self._ref(self._page(owner), ref)
        try:
            await locator.scroll_into_view_if_needed(timeout=2000)
            box = await locator.bounding_box(timeout=1000)
            shot = await locator.screenshot(type="jpeg", quality=80, timeout=3000)
        except Exception:
            return None
        if not box:
            return None
        w, h = VIEWPORT["width"], VIEWPORT["height"]
        return shot, {"x": round(box["x"] / w, 4), "y": round(box["y"] / h, 4),
                      "width": round(box["width"] / w, 4), "height": round(box["height"] / h, 4)}

    async def put(self, owner: str, ref: str, text: str) -> None:
        """The user's text into a field (from the app's own login screen). Never recorded or logged."""
        page = self._page(owner)
        locator = self._ref(page, ref)
        if _DIAL_CODE.match(text.strip()) and await locator.evaluate(_IS_DIAL_JS):
            await self._dial(page, locator, text)
        elif len(text) > 1 and await locator.evaluate(_MARK_BOXES_JS, len(text)):
            # A code in boxes, a digit each: each digit typed into its box, as a keyboard would.
            boxes = page.locator("[data-aide-box]")
            for i, digit in enumerate(text):
                await boxes.nth(i).click(timeout=ACTION_TIMEOUT)
                await page.keyboard.press(digit)
        else:
            await locator.fill(text, timeout=ACTION_TIMEOUT)

    async def _dial(self, page, locator, code: str) -> None:
        """A dialling code into its field: chosen in a <select>, typed where it takes typing, or picked from the country
        list the field opens, searched by the code (Glovo's list is in English: "Italia" finds nothing, "+39" does)."""
        code = "+" + re.sub(r"\D", "", code).removeprefix("00")
        if await locator.evaluate("e => e.tagName") == "SELECT":
            value = await locator.evaluate(
                r"(e, c) => { const o = [...e.options].find(o => o.value === c || o.value === c.slice(1) || "
                r"(o.text.match(/\+\d{1,4}/) || [])[0] === c); return o ? o.value : null; }", code)
            if value is None:
                raise BrowserError(f"{code} isn't in the list.")
            await locator.select_option(value=value)
            return
        if await locator.evaluate("e => !e.readOnly && !e.disabled"):
            await locator.fill(code)
            if await page.evaluate(_DIAL_PICK_JS, [code, True]):  # it opened a list as it was typed in
                await self._tap(page.locator("[data-aide-pick]").first)
        else:
            await self._tap(locator)
            await page.wait_for_timeout(700)
            search = page.locator("input:focus:not([readonly]), input[type=search]:visible").first
            if await search.count():
                await search.fill(code)
                await page.wait_for_timeout(600)
            if not await page.evaluate(_DIAL_PICK_JS, [code, False]):
                raise BrowserError(f"{code} isn't in the list the code field opened.")
            await self._tap(page.locator("[data-aide-pick]").first)
        await page.evaluate("() => document.querySelectorAll('[data-aide-pick]').forEach(e => delete e.dataset.aidePick)")
        await asyncio.sleep(SETTLE)

    async def press_ref(self, owner: str, ref: str, tick: str | None = None) -> None:
        """The user's press on a button or choice (`tick`: a "stay logged in" box to tick first)."""
        page = self._page(owner)
        if tick:
            try:
                await self._ref(page, tick).check(timeout=2000)
            except Exception:
                pass
        await self._ref(page, ref).click(timeout=ACTION_TIMEOUT)
        await self._settle(page)

    async def screencast(self, owner: str, on_frame: Callable[[str, int, int], None]) -> Callable[[], Awaitable]:
        """Start sending the owner's page as JPEG frames (base64, width, height) as it changes. Returns `stop`."""
        page = self._page(owner)
        cdp = await page.context.new_cdp_session(page)

        async def ack(session_id: int) -> None:
            try:
                await cdp.send("Page.screencastFrameAck", {"sessionId": session_id})
            except Exception:
                pass

        def frame(params: dict) -> None:
            # Every page has the same viewport. Chromium's metadata usually says it in CSS pixels, but the first frame
            # sometimes comes in device pixels (824 for 412), so it isn't trusted.
            on_frame(params["data"], VIEWPORT["width"] * SCALE, VIEWPORT["height"] * SCALE)
            asyncio.get_running_loop().create_task(ack(params["sessionId"]))

        cdp.on("Page.screencastFrame", frame)
        await cdp.send("Page.startScreencast", {"format": "jpeg", "quality": 60,
                                                "maxWidth": VIEWPORT["width"] * SCALE,
                                                "maxHeight": VIEWPORT["height"] * SCALE})
        # The screencast only sends when something changes: the page as it is now comes first.
        shot = await page.screenshot(type="jpeg", quality=60)
        on_frame(base64.b64encode(shot).decode(), VIEWPORT["width"] * SCALE, VIEWPORT["height"] * SCALE)

        async def stop() -> None:
            try:
                await cdp.send("Page.stopScreencast")
                await cdp.detach()
            except Exception:
                pass
        return stop

    async def tap(self, owner: str, x: float, y: float) -> None:
        """A tap at (x, y), each 0–1 across the visible page: a click, since the browser is a desktop one (#76)."""
        page = self._page(owner)
        await page.mouse.click(max(0.0, min(1.0, x)) * VIEWPORT["width"], max(0.0, min(1.0, y)) * VIEWPORT["height"])

    async def wheel(self, owner: str, x: float, y: float, dy: float) -> None:
        """Scroll at (x, y) by dy screen heights (positive: down)."""
        page = self._page(owner)
        await page.mouse.move(x * VIEWPORT["width"], y * VIEWPORT["height"])
        await page.mouse.wheel(0, dy * VIEWPORT["height"])

    async def type_text(self, owner: str, text: str) -> None:
        await self._page(owner).keyboard.type(text, delay=15)

    async def key(self, owner: str, name: str) -> None:
        await self._page(owner).keyboard.press(name)

    async def focus(self, owner: str) -> dict:
        try:
            return await self._page(owner).evaluate(_FOCUS_JS)
        except Exception:
            return {"field": None}
