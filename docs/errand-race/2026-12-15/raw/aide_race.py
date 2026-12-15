"""Run each task through Aide (a new side chat each), time it from send to the errand's end, log JSONL."""
import json, sys, time, urllib.request, pathlib, datetime
BASE = "http://127.0.0.1:8787"
TOKEN = next(l.split("=", 1)[1].strip().strip('"') for l in open(pathlib.Path.home() / "Developer/aide/.env") if l.startswith("AIDE_API_TOKEN="))
OUT = pathlib.Path.home() / "errand-race"; OUT.mkdir(exist_ok=True)
LOG = OUT / "aide.jsonl"

def call(method, path, body=None, timeout=600):
    req = urllib.request.Request(BASE + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b"{}")

def now(): return datetime.datetime.now().astimezone().isoformat(timespec="seconds")

def log(rec):
    with open(LOG, "a") as f: f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    print(json.dumps(rec, ensure_ascii=False)[:400], flush=True)

tasks = json.load(open(sys.argv[1]))
only = set(sys.argv[2:])
for t in tasks:
    if only and t["id"] not in only: continue
    conv = call("POST", "/v1/conversations", {})
    cid = conv["id"]
    t0 = time.time()
    log({"event": "sent", "task": t["id"], "conversation_id": cid, "at": now()})
    try:
        r = call("POST", "/v1/chat", {"text": t["text"], "conversation_id": cid})
    except Exception as e:
        log({"event": "chat_error", "task": t["id"], "error": repr(e), "secs": round(time.time() - t0, 1)}); continue
    log({"event": "chat_reply", "task": t["id"], "secs": round(time.time() - t0, 1), "reply": r.get("reply"),
         "attachments": [a.get("type") for a in r.get("attachments", [])]})
    # find the errand this chat started
    errand = None
    for _ in range(10):
        es = call("GET", "/v1/errands?limit=10")["errands"]
        errand = next((e for e in es if e.get("conversation_id") == cid), None)
        if errand: break
        time.sleep(2)
    if not errand:
        log({"event": "no_errand", "task": t["id"], "secs": round(time.time() - t0, 1)}); continue
    eid = errand["id"]; seen_status = None; deadline = t0 + 30 * 60
    while time.time() < deadline:
        e = call("GET", f"/v1/errands/{eid}")
        if e["status"] != seen_status:
            seen_status = e["status"]
            log({"event": "status", "task": t["id"], "errand": eid, "status": seen_status, "secs": round(time.time() - t0, 1),
                 "step": e.get("step"), "reason": e.get("reason"), "options": e.get("options")})
        if e["status"] in ("done", "failed", "cancelled", "needs_you", "waiting_confirm"):
            break
        time.sleep(3)
    e = call("GET", f"/v1/errands/{eid}")
    if e["status"] in ("needs_you", "waiting_confirm", "running", "queued"):
        call("POST", f"/v1/errands/{eid}/cancel")  # stop it so the next task isn't queued behind it
    log({"event": "end", "task": t["id"], "errand": eid, "status": e["status"], "secs": round(time.time() - t0, 1),
         "result": e.get("result"), "products": e.get("products"), "n_steps": len(e.get("steps") or []),
         "steps": e.get("steps"), "why": e.get("why"), "reason": e.get("reason")})
log({"event": "all_done", "at": now()})
