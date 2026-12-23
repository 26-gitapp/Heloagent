#!/usr/bin/env python3
"""Helo Desktop API: token-authenticated REST control of this desktop.

Stdlib only. Listens on $PORT (6080): /v1/* is the API, everything else is
proxied to websockify/noVNC on 127.0.0.1:6081 (incl. WebSocket upgrade).
Auth: Authorization: Bearer $API_TOKEN. If API_TOKEN is unset the API is
disabled (503) and only noVNC is served. X-API-Token: $API_TOKEN is accepted
as an alternative header (same token, same constant-time check). The token
is never accepted from a query string/URL. Optional API_TOKEN_EXPIRES (unix ts).
If a hosting proxy strips both headers, POST /v1/auth/session {"token":
"..."} once (body only) to get a signed, stateless session cookie that the
other endpoints also accept — see verify_session_cookie()/make_session_cookie().
No Tailscale; rides the Altare HTTPS domain. Secrets/typed text/clipboard/
screenshots are never logged; op log keeps time/type/result/code only.
Op log entries also expire after 1h (on top of the 200-entry cap). Browser
credential/cookie stores (Chromium "Cookies"/"Login Data"/"Web Data" etc.)
are never readable, downloadable, or copyable via /v1/files, even though
they live under HOME. Any /v1/exec command containing "sudo" additionally
requires confirm:true (admin-privileged commands need separate owner
confirmation).
"""
import base64, collections, hashlib, hmac, json, os, platform, re, shutil
import socket, subprocess, sys, threading, time, urllib.request, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse, parse_qs, quote

HOME = Path(os.environ.get("HOME", "/home/desktop")).resolve()
PORT = int(os.environ.get("PORT", "6080"))
VNC_UPSTREAM = ("127.0.0.1", 6081)
CDP_PROFILE_DIR = HOME / ".config/google-chrome-cdp"

def cdp_base():
    # Chrome silently picks a different port than --remote-debugging-port
    # asked for if that port was already taken when it bound (e.g. a
    # previous Chrome instance's socket not yet released after a
    # restart) -- it never errors or logs this, it just writes the real
    # port to DevToolsActivePort inside its profile dir. Read that file
    # each time instead of hardcoding 9222, so CDP calls always target
    # whatever port Chrome actually ended up on.
    try:
        port = Path(CDP_PROFILE_DIR / "DevToolsActivePort").read_text().splitlines()[0].strip()
        if port:
            return f"http://127.0.0.1:{port}"
    except Exception:
        pass
    return "http://127.0.0.1:9222"

MAX_BODY = 10 * 1024 * 1024
START = time.time()
OP_LOG = collections.deque(maxlen=200)
IDEMPOTENCY = {}
RATE = collections.defaultdict(list)
LOCK = threading.Lock()
APPS = {
    "chrome": [str(HOME / ".local/bin/google-chrome")],
    "google-chrome": [str(HOME / ".local/bin/google-chrome")],
    "v2rayn": [str(HOME / ".local/bin/v2rayn")],
    "files": ["pcmanfm", str(HOME)],
    "pcmanfm": ["pcmanfm", str(HOME)],
    "terminal": ["xterm"],
    "xterm": ["xterm"],
}

def run(cmd, timeout=15, cwd=None, input_text=None):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout,
                           cwd=cwd, input=input_text,
                           env={**os.environ, "DISPLAY": ":99"})
        return p.returncode, p.stdout[-200000:], p.stderr[-200000:]
    except subprocess.TimeoutExpired as e:
        return 124, (e.stdout or b"").decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or ""), "timeout"
    except Exception as e:
        return 127, "", str(e)

def guard_path(raw):
    p = Path(raw or ".")
    if not p.is_absolute():
        p = HOME / p
    p = p.resolve()
    if p != HOME and HOME not in p.parents:
        raise ValueError("path outside home")
    return p

# Never extract stored browser credentials/cookies/tokens (Chromium profile
# stores), even though they live inside HOME and would otherwise pass
# guard_path. Blocks read/download/copy of these; listing a directory still
# shows the filename (no content exposure) for transparency.
SENSITIVE_FILENAMES = {
    "cookies", "login data", "login data for account", "web data",
    "network persistent state", "cookies-journal",
}
def is_sensitive_path(p):
    name = p.name.lower()
    if name in SENSITIVE_FILENAMES:
        return True
    parts = [s.lower() for s in p.parts]
    if "google-chrome" in parts or "chromium" in parts or "mozilla" in parts:
        if name.endswith((".sqlite", ".sqlite3", ".sqlite-wal", ".sqlite-shm")) and (
            "cookie" in name or "login" in name or "key" in name
        ):
            return True
    return False

def deny_if_sensitive(p):
    if is_sensitive_path(p):
        raise ApiError(403, "refusing to read/copy browser credential or cookie store")

# ---------- Chrome DevTools Protocol (minimal websocket client) ----------
def cdp_tabs():
    with urllib.request.urlopen(cdp_base() + "/json/list", timeout=5) as r:
        return [t for t in json.load(r) if t.get("type") == "page"]

def ws_call(ws_url, method, params=None):
    u = urlparse(ws_url)
    sock = socket.create_connection((u.hostname, u.port), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    sock.sendall((f"GET {u.path} HTTP/1.1\r\nHost: {u.hostname}:{u.port}\r\n"
                  "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                  f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise IOError("CDP handshake failed")
        buf += chunk
    payload = json.dumps({"id": 1, "method": method, "params": params or {}}).encode()
    mask = os.urandom(4)
    header = bytearray([0x81])
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126); header += n.to_bytes(2, "big")
    else:
        header.append(0x80 | 127); header += n.to_bytes(8, "big")
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + mask + masked)
    data = buf.split(b"\r\n\r\n", 1)[1]
    def need(k):
        nonlocal data
        while len(data) < k:
            chunk = sock.recv(65536)
            if not chunk:
                raise IOError("CDP closed")
            data += chunk
    while True:
        need(2)
        fin, opcode = data[0] & 0x80, data[0] & 0x0F
        ln = data[1] & 0x7F; off = 2
        if ln == 126:
            need(4); ln = int.from_bytes(data[2:4], "big"); off = 4
        elif ln == 127:
            need(10); ln = int.from_bytes(data[2:10], "big"); off = 10
        need(off + ln)
        frame, data = data[off:off + ln], data[off + ln:]
        if opcode == 1 and fin:
            msg = json.loads(frame)
            if msg.get("id") == 1:
                sock.close()
                if "error" in msg:
                    raise IOError(str(msg["error"])[:500])
                return msg.get("result", {})

def cdp_eval(tab, expr):
    r = ws_call(tab["webSocketDebuggerUrl"], "Runtime.evaluate",
                {"expression": expr, "returnByValue": True, "awaitPromise": True})
    if "exceptionDetails" in r:
        raise IOError(str(r["exceptionDetails"])[:500])
    return r.get("result", {}).get("value")

def pick_tab(tab_id=None):
    tabs = cdp_tabs()
    if not tabs:
        raise IOError("no browser tabs (Chrome not running?)")
    if tab_id:
        for t in tabs:
            if t["id"] == tab_id:
                return t
        raise IOError("tab not found")
    return tabs[0]

# ---------- OpenAPI ----------
def openapi():
    paths = {}
    def op(summary, method="get", body=None):
        o = {"summary": summary, "responses": {"200": {"description": "ok"}}}
        if body:
            o["requestBody"] = {"required": True, "content": {
                "application/json": {"schema": {"type": "object", "properties": body}}}}
        return {method: o}
    S = {"type": "string"}; I = {"type": "integer"}; B = {"type": "boolean"}
    paths["/v1/health"] = op("Health check (no auth)")
    paths["/v1/openapi.json"] = op("This OpenAPI 3.1 document")
    paths["/v1/auth/check"] = op("Verify your token works; returns a masked preview/fingerprint only")
    paths["/v1/auth/session"] = op(
        "Exchange the real token (JSON body, once) for a signed session cookie — "
        "use when a proxy strips Authorization/X-API-Token headers",
        "post", {"token": S})
    paths["/v1/status"] = op("Device status: OS, disk, memory, network, uptime")
    paths["/v1/screen/screenshot"] = op("Screenshot PNG (base64), on request only")
    paths["/v1/screen/ocr"] = op("OCR of current screen", "post", {})
    paths["/v1/windows"] = op("List windows")
    paths["/v1/windows/focus"] = op("Focus window by id or title", "post", {"id": S, "title": S})
    paths["/v1/input"] = op("click/move/scroll/key/type", "post",
        {"action": S, "x": I, "y": I, "button": I, "text": S, "keys": S, "amount": I})
    paths["/v1/clipboard"] = {**op("Get clipboard"), **op("Set clipboard", "post", {"text": S})}
    paths["/v1/apps"] = op("List launchable apps")
    paths["/v1/apps/launch"] = op(
        "Launch app: chrome|files|terminal (+v2rayn on the Docker image)",
        "post", {"app": S})
    paths["/v1/apps/close"] = op("Close app by name or pid (confirm)", "post", {"app": S, "pid": I, "confirm": B})
    paths["/v1/processes"] = op("List processes")
    paths["/v1/processes/kill"] = op("Kill process (confirm)", "post", {"pid": I, "confirm": B})
    paths["/v1/browser/tabs"] = op("List browser tabs")
    paths["/v1/browser"] = op("goto/back/forward/reload/new_tab/close_tab/activate", "post",
        {"action": S, "url": S, "tab_id": S})
    paths["/v1/browser/text"] = op("Page title/url/text")
    paths["/v1/browser/accessibility"] = op("Accessibility tree (CDP)")
    paths["/v1/browser/click"] = op("Click by text or CSS selector", "post", {"text": S, "selector": S, "tab_id": S})
    paths["/v1/browser/fill"] = op("Fill input by CSS selector", "post", {"selector": S, "text": S, "tab_id": S})
    paths["/v1/files"] = op("List directory (?path=)")
    paths["/v1/files/search"] = op("Search files (?q=&path=)")
    paths["/v1/files/read"] = op("Read text file (?path=)")
    paths["/v1/files/download"] = op("Download file base64 (?path=)")
    paths["/v1/files/write"] = op("Write text file (confirm to overwrite)", "post", {"path": S, "content": S, "confirm": B})
    paths["/v1/files/create"] = op("Create file/dir", "post", {"path": S, "type": S})
    paths["/v1/files/upload"] = op("Upload base64 (confirm to overwrite)", "post", {"path": S, "content_base64": S, "confirm": B})
    paths["/v1/files/copy"] = op("Copy", "post", {"src": S, "dst": S, "confirm": B})
    paths["/v1/files/move"] = op("Move/rename", "post", {"src": S, "dst": S, "confirm": B})
    paths["/v1/files/delete"] = op("Delete (confirm)", "post", {"path": S, "confirm": B})
    paths["/v1/exec"] = op("Run command (cmd containing 'sudo' needs confirm:true)",
                           "post", {"cmd": S, "cwd": S, "timeout": I, "confirm": B})
    paths["/v1/settings"] = {**op("Device settings"), **op("Change display resolution (confirm)", "post",
        {"display_resolution": S, "confirm": B})}
    paths["/v1/system/restart-desktop"] = op("Restart desktop pieces (confirm)", "post", {"confirm": B})
    paths["/v1/logs"] = op("Operational log (time/type/result/code only)")
    paths["/v1/audio/status"] = op("Chrome CDP audio-capture reachability + media elements per tab")
    paths["/v1/audio/record"] = op(
        "Record audio from <audio>/<video> elements on one tab via Chrome CDP, returns mp3 base64",
        "post", {"seconds": I, "tab_id": S})
    return {"openapi": "3.1.0",
            "info": {"title": "Helo Desktop API", "version": "1.0.0"},
            "servers": [{"url": "/"}],
            "components": {"securitySchemes": {
                "bearer": {"type": "http", "scheme": "bearer"},
                "apiTokenHeader": {"type": "apiKey", "in": "header", "name": "X-API-Token",
                                   "description": "Alternative to Authorization: Bearer, same token"}}},
            "security": [{"bearer": []}, {"apiTokenHeader": []}], "paths": paths}

# ---------- API logic ----------
class ApiError(Exception):
    def __init__(self, code, msg):
        self.code, self.msg = code, msg

def api_token():
    # Centralized, stripped read of API_TOKEN so "is the API enabled" and
    # "does this token match" can never disagree over invisible whitespace
    # pasted into a hosting panel's Variables box.
    return os.environ.get("API_TOKEN", "").strip()

# ---------- Session cookie (fallback when a proxy strips auth headers) ----
# Some hosting edges strip Authorization and custom X- headers before
# traffic reaches this process, which silently breaks header-based auth
# with no way to fix it from here. POST /v1/auth/session sends the real
# token once in a JSON body (bodies pass through proxies untouched; that is
# the one channel every REST API depends on working) and gets back a
# signed, time-limited cookie. The cookie is just HMAC(API_TOKEN, payload)
# — stateless, no server-side session store, and it stops working the
# moment API_TOKEN is rotated. The real token is still never put in a URL
# or logged anywhere (the body that carries it once is never logged either
# — OP_LOG only ever records method/path/result/code).
SESSION_COOKIE = "helo_session"
SESSION_TTL_S = 12 * 3600

def _b64u(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")

def _b64u_decode(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))

def make_session_cookie(secret):
    payload = _b64u(json.dumps({"exp": int(time.time()) + SESSION_TTL_S}).encode())
    sig = hmac.new(secret.encode(), payload.encode(), hashlib.sha256).hexdigest()
    return f"{payload}.{sig}"

def verify_session_cookie(value, secret):
    try:
        payload, sig = value.split(".", 1)
        expected = hmac.new(secret.encode(), payload.encode(), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(sig, expected):
            return False
        data = json.loads(_b64u_decode(payload))
        return float(data.get("exp", 0)) > time.time()
    except Exception:
        return False

def need_confirm(body):
    if body.get("confirm") is not True:
        raise ApiError(409, "confirmation required: resend with confirm:true")

def handle(method, path, query, body):
    q = {k: v[0] for k, v in query.items()}
    if path == "/v1/openapi.json":
        return openapi()
    if path == "/v1/auth/check":
        # Reaching this at all already proves your bearer token matched
        # (route() 401s before handle() is called otherwise). Returns a
        # masked preview + one-way fingerprint of the *server's* token so
        # you can compare against what you intended to set, without this
        # response — or any log — ever containing the real secret.
        tok = api_token()
        preview = f"{tok[:2]}…{tok[-2:]}" if len(tok) > 6 else "*" * len(tok)
        return {"authenticated": True, "token_length": len(tok), "token_preview": preview,
                "token_fingerprint_sha256_8": hashlib.sha256(tok.encode()).hexdigest()[:8]}
    if path == "/v1/status":
        du = shutil.disk_usage(HOME)
        mem = {}
        for line in Path("/proc/meminfo").read_text().splitlines()[:3]:
            k, v = line.split(":"); mem[k] = v.strip()
        _, ips, _ = run(["hostname", "-I"])
        return {"up": True, "os": platform.platform(), "uptime_s": int(time.time() - START),
                "disk": {"total": du.total, "free": du.free}, "memory": mem,
                "network": {"addresses": ips.split()}, "display": "1280x800",
                "api_enabled": bool(api_token())}
    if path == "/v1/audio/status":
        # No system audio server at all anymore (see /v1/audio/record):
        # every Unix-socket audio daemon we tried (PipeWire, then plain
        # PulseAudio) hit the same wall on this host -- the connection
        # was accepted then killed right at the peer-credential/auth step
        # ("Connection terminated"), which looks like the sandbox
        # restricting SO_PEERCRED/SCM_CREDENTIALS on local sockets, not a
        # config problem we can fix from inside the container. So capture
        # goes through Chrome's own DevTools Protocol instead; this
        # reports whether that path is reachable and what it can see.
        try:
            tabs = cdp_tabs()
            media_counts = []
            for t in tabs[:10]:
                try:
                    n = cdp_eval(t, "document.querySelectorAll('audio,video').length")
                    media_counts.append({"tab_id": t["id"], "title": t.get("title"), "media_elements": n})
                except Exception:
                    pass
            return {"capture_method": "chrome_cdp_mediarecorder", "chrome_reachable": True,
                    "tabs": media_counts}
        except Exception as e:
            return {"capture_method": "chrome_cdp_mediarecorder", "chrome_reachable": False,
                    "error": str(e)[:200]}
    if path == "/v1/audio/record":
        seconds = max(1, min(int(body.get("seconds", 10)), 120))
        # Captures audio from <audio>/<video> elements on one browser tab
        # via standard Web APIs (captureStream + MediaRecorder) run through
        # CDP -- no system audio server, no Unix socket, nothing the
        # sandbox's peer-credential restriction (see /v1/audio/status) can
        # break. Trade-off: this only hears tab media elements, not
        # arbitrary system/desktop output a PulseAudio null sink would
        # have mixed in; that's the cost of avoiding the sandbox wall.
        tab = pick_tab(body.get("tab_id"))
        start_js = r"""
        (() => {
          try {
            window.__heloRec = {chunks: [], done: false, b64: null, error: null};
            const els = [...document.querySelectorAll('audio,video')];
            const ctx = new (window.AudioContext || window.webkitAudioContext)();
            const dest = ctx.createMediaStreamDestination();
            let any = false;
            for (const el of els) {
              try {
                const stream = el.captureStream ? el.captureStream() : el.mozCaptureStream();
                const tracks = stream.getAudioTracks();
                if (tracks.length) {
                  ctx.createMediaStreamSource(new MediaStream(tracks)).connect(dest);
                  any = true;
                }
              } catch (e) {}
            }
            const rec = new MediaRecorder(dest.stream, {mimeType: 'audio/webm;codecs=opus'});
            rec.ondataavailable = (e) => { if (e.data.size) window.__heloRec.chunks.push(e.data); };
            rec.onstop = async () => {
              try {
                const blob = new Blob(window.__heloRec.chunks, {type: 'audio/webm'});
                const buf = await blob.arrayBuffer();
                const bytes = new Uint8Array(buf);
                let bin = '';
                for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
                window.__heloRec.b64 = btoa(bin);
              } catch (e) { window.__heloRec.error = String(e); }
              window.__heloRec.done = true;
            };
            window.__heloRecStop = () => { try { rec.stop(); } catch (e) {} };
            rec.start();
            return {ok: true, hadMediaElements: any};
          } catch (e) {
            window.__heloRec = {done: true, error: String(e), b64: null};
            return {ok: false, error: String(e)};
          }
        })()
        """
        started = cdp_eval(tab, start_js)
        if not started or not started.get("ok"):
            raise ApiError(500, f"audio capture failed to start: {(started or {}).get('error', 'unknown')}")
        time.sleep(seconds)
        cdp_eval(tab, "window.__heloRecStop && window.__heloRecStop(); true")
        status = {}
        for _ in range(40):
            status = cdp_eval(tab, "({done: !!(window.__heloRec&&window.__heloRec.done), "
                                    "error: window.__heloRec&&window.__heloRec.error})") or {}
            if status.get("done"):
                break
            time.sleep(0.25)
        if status.get("error"):
            raise ApiError(500, f"audio capture failed: {status['error']}")
        b64_webm = cdp_eval(tab, "window.__heloRec && window.__heloRec.b64")
        if not b64_webm:
            raise ApiError(500, "audio capture failed (no audio/video elements producing output on this tab?)")
        webm = f"/tmp/helo-audio-{uuid.uuid4().hex}.webm"
        mp3 = webm[:-5] + ".mp3"
        try:
            Path(webm).write_bytes(base64.b64decode(b64_webm))
            rc, _, err = run(["ffmpeg", "-y", "-v", "error", "-i", webm,
                              "-codec:a", "libmp3lame", "-q:a", "4", mp3], timeout=60)
            out = mp3 if rc == 0 and Path(mp3).exists() else webm
            fmt = "mp3" if out == mp3 else "webm-opus"
            return {"format": fmt, "seconds": seconds,
                    "audio_base64": base64.b64encode(Path(out).read_bytes()).decode()}
        finally:
            for f in (webm, mp3):
                try: Path(f).unlink()
                except Exception: pass
    if path == "/v1/logs":
        return {"log": list(OP_LOG)}
    if path == "/v1/screen/screenshot":
        f = "/tmp/helo-shot.png"
        rc, _, err = run(["scrot", "-o", f])
        if rc != 0:
            raise ApiError(500, f"screenshot failed: {err[:200]}")
        return {"format": "png", "image_base64": base64.b64encode(Path(f).read_bytes()).decode()}
    if path == "/v1/screen/ocr":
        f = "/tmp/helo-shot.png"
        run(["scrot", "-o", f])
        rc, out, err = run(["tesseract", f, "stdout"], timeout=60)
        if rc != 0:
            raise ApiError(500, f"ocr failed: {err[:200]}")
        return {"text": out[:50000]}
    if path == "/v1/windows":
        rc, out, _ = run(["wmctrl", "-lG"])
        wins = []
        for line in out.splitlines():
            parts = line.split(None, 7)
            if len(parts) >= 8:
                wins.append({"id": parts[0], "desktop": parts[1], "x": parts[2], "y": parts[3],
                             "w": parts[4], "h": parts[5], "title": parts[7]})
        return {"windows": wins}
    if path == "/v1/windows/focus":
        target = body.get("id") or body.get("title") or ""
        flag = "-i" if body.get("id") else ""
        rc, _, err = run(["wmctrl"] + ([flag] if flag else []) + ["-a", target])
        if rc != 0:
            raise ApiError(404, f"window not found: {err[:200]}")
        return {"focused": target}
    if path == "/v1/input":
        a = body.get("action")
        if a == "click":
            cmd = ["xdotool", "mousemove", str(int(body["x"])), str(int(body["y"])),
                   "click", str(int(body.get("button", 1)))]
        elif a == "move":
            cmd = ["xdotool", "mousemove", str(int(body["x"])), str(int(body["y"]))]
        elif a == "scroll":
            btn = "4" if int(body.get("amount", 3)) >= 0 else "5"
            cmd = ["xdotool", "click", "--repeat", str(abs(int(body.get("amount", 3)))), btn]
        elif a == "key":
            cmd = ["xdotool", "key", "--", str(body["keys"])]
        elif a == "type":
            cmd = ["xdotool", "type", "--delay", "10", "--", str(body["text"])]
        else:
            raise ApiError(400, "action must be click|move|scroll|key|type")
        rc, _, err = run(cmd)
        if rc != 0:
            raise ApiError(500, err[:200])
        return {"done": a}
    if path == "/v1/clipboard":
        if method == "GET":
            rc, out, _ = run(["xclip", "-selection", "clipboard", "-o"])
            return {"text": out if rc == 0 else ""}
        p = subprocess.run(["xclip", "-selection", "clipboard", "-i"],
                           input=str(body.get("text", "")), text=True,
                           env={**os.environ, "DISPLAY": ":99"})
        return {"done": True}
    if path == "/v1/apps":
        return {"apps": sorted(set(APPS))}
    if path == "/v1/apps/launch":
        app = str(body.get("app", "")).lower()
        if app not in APPS:
            raise ApiError(400, f"unknown app; allowed: {sorted(set(APPS))}")
        exe = APPS[app][0]
        if not (Path(exe).is_absolute() and Path(exe).exists()) and shutil.which(exe) is None:
            raise ApiError(404, f"'{app}' is not installed on this deployment")
        subprocess.Popen(APPS[app], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         env={**os.environ, "DISPLAY": ":99"}, start_new_session=True)
        return {"launched": app}
    if path == "/v1/apps/close":
        need_confirm(body)
        if body.get("pid"):
            os.kill(int(body["pid"]), 15); return {"closed_pid": int(body["pid"])}
        app = str(body.get("app", "")).lower()
        pattern = {"chrome": "google-chrome", "google-chrome": "google-chrome",
                   "v2rayn": "v2rayN", "files": "pcmanfm", "pcmanfm": "pcmanfm",
                   "terminal": "xterm", "xterm": "xterm"}.get(app)
        if not pattern:
            raise ApiError(400, "unknown app")
        run(["pkill", "-f", pattern])
        return {"closed": app}
    if path == "/v1/processes":
        procs = []
        for d in Path("/proc").iterdir():
            if d.name.isdigit():
                try:
                    cmd = (d / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace").strip()
                    procs.append({"pid": int(d.name), "cmd": cmd[:300]})
                except Exception:
                    pass
        return {"processes": sorted(procs, key=lambda x: x["pid"])}
    if path == "/v1/processes/kill":
        need_confirm(body)
        pid = int(body["pid"])
        if pid in (1, os.getpid()):
            raise ApiError(403, "refusing to kill pid 1 or the API itself")
        os.kill(pid, 15)
        return {"killed": pid}
    if path == "/v1/browser/tabs":
        return {"tabs": [{"id": t["id"], "title": t.get("title"), "url": t.get("url")} for t in cdp_tabs()]}
    if path == "/v1/browser":
        a = body.get("action")
        if a == "new_tab":
            url = body.get("url", "about:blank")
            req = urllib.request.Request(cdp_base() + "/json/new?" + quote(url, safe=":/?&=#%"), method="PUT")
            with urllib.request.urlopen(req, timeout=5) as r:
                t = json.load(r)
            return {"tab": {"id": t["id"], "url": t.get("url")}}
        tab = pick_tab(body.get("tab_id"))
        if a == "goto":
            ws_call(tab["webSocketDebuggerUrl"], "Page.navigate", {"url": body["url"]})
        elif a == "back":
            cdp_eval(tab, "history.back()")
        elif a == "forward":
            cdp_eval(tab, "history.forward()")
        elif a == "reload":
            ws_call(tab["webSocketDebuggerUrl"], "Page.reload")
        elif a == "close_tab":
            urllib.request.urlopen(cdp_base() + "/json/close/" + tab["id"], timeout=5).read()
        elif a == "activate":
            urllib.request.urlopen(cdp_base() + "/json/activate/" + tab["id"], timeout=5).read()
        else:
            raise ApiError(400, "action must be goto|back|forward|reload|new_tab|close_tab|activate")
        time.sleep(0.5)
        tabs = cdp_tabs()
        cur = next((t for t in tabs if t["id"] == tab["id"]), tabs[0] if tabs else {})
        return {"done": a, "tab": {"id": cur.get("id"), "title": cur.get("title"), "url": cur.get("url")}}
    if path == "/v1/browser/text":
        tab = pick_tab(q.get("tab_id"))
        text = cdp_eval(tab, "document.body ? document.body.innerText.slice(0,50000) : ''")
        return {"title": tab.get("title"), "url": tab.get("url"), "text": text}
    if path == "/v1/browser/accessibility":
        tab = pick_tab(q.get("tab_id"))
        ws_call(tab["webSocketDebuggerUrl"], "Accessibility.enable")
        r = ws_call(tab["webSocketDebuggerUrl"], "Accessibility.getFullAXTree")
        nodes = [{"role": n.get("role", {}).get("value"), "name": n.get("name", {}).get("value"),
                  "ignored": n.get("ignored")} for n in r.get("nodes", [])[:2000]]
        return {"nodes": nodes}
    if path == "/v1/browser/click":
        tab = pick_tab(body.get("tab_id"))
        if body.get("selector"):
            expr = f"(()=>{{const e=document.querySelector({json.dumps(body['selector'])});if(!e)return false;e.scrollIntoView();e.click();return true}})()"
        else:
            expr = ("(()=>{const t=%s;const els=[...document.querySelectorAll('a,button,[role=button],input')];"
                    "const e=els.find(e=>(e.innerText||e.value||'').trim().includes(t));"
                    "if(!e)return false;e.scrollIntoView();e.click();return true})()" % json.dumps(body.get("text", "")))
        if not cdp_eval(tab, expr):
            raise ApiError(404, "element not found")
        return {"clicked": True}
    if path == "/v1/browser/fill":
        tab = pick_tab(body.get("tab_id"))
        expr = ("(()=>{const e=document.querySelector(%s);if(!e)return false;e.focus();"
                "e.value=%s;e.dispatchEvent(new Event('input',{bubbles:true}));"
                "e.dispatchEvent(new Event('change',{bubbles:true}));return true})()"
                % (json.dumps(body["selector"]), json.dumps(body.get("text", ""))))
        if not cdp_eval(tab, expr):
            raise ApiError(404, "element not found")
        return {"filled": True}
    if path.startswith("/v1/files"):
        return files(method, path, q, body)
    if path == "/v1/exec":
        cmd = body.get("cmd")
        if not cmd:
            raise ApiError(400, "cmd required")
        cmd_str = " ".join(str(c) for c in cmd) if isinstance(cmd, list) else str(cmd)
        if re.search(r"(^|\s)sudo(\s|$)", cmd_str):
            need_confirm(body)  # admin-privileged command: owner must confirm separately
        timeout = min(int(body.get("timeout", 30)), 120)
        cwd = str(guard_path(body.get("cwd", ".")))
        if isinstance(cmd, list):
            rc, out, err = run([str(c) for c in cmd], timeout=timeout, cwd=cwd)
        else:
            try:
                p = subprocess.run(str(cmd), shell=True, capture_output=True, text=True,
                                   timeout=timeout, cwd=cwd,
                                   env={**os.environ, "DISPLAY": ":99"})
                rc, out, err = p.returncode, p.stdout[-200000:], p.stderr[-200000:]
            except subprocess.TimeoutExpired:
                rc, out, err = 124, "", "timeout"
        return {"exit_code": rc, "stdout": out, "stderr": err, "cwd": cwd}
    if path == "/v1/settings":
        if method == "GET":
            _, out, _ = run(["xrandr"])
            cur = next((l.strip() for l in out.splitlines() if "*" in l), "")
            return {"display": cur, "sound": "per-tab capture via Chrome CDP, POST /v1/audio/record (no system audio server)",
                    "camera": "unsupported/disabled", "microphone": "unsupported/disabled",
                    "network": "managed by Altare"}
        need_confirm(body)
        res = str(body.get("display_resolution", ""))
        if not re.fullmatch(r"\d{3,4}x\d{3,4}", res):
            raise ApiError(400, "display_resolution like 1280x800")
        rc, _, err = run(["xrandr", "-s", res])
        if rc != 0:
            raise ApiError(500, err[:200])
        return {"display_resolution": res}
    if path == "/v1/system/restart-desktop":
        need_confirm(body)
        for name in ("openbox", "pcmanfm", "tint2"):
            run(["pkill", "-x", name])
        return {"restarting": "desktop pieces (supervisor restarts them)"}
    raise ApiError(404, "unknown endpoint")

def files(method, path, q, body):
    if path == "/v1/files":
        p = guard_path(q.get("path", "."))
        items = [{"name": c.name, "path": str(c), "dir": c.is_dir(),
                  "size": c.stat().st_size if c.is_file() else None}
                 for c in sorted(p.iterdir(), key=lambda x: x.name)]
        return {"path": str(p), "items": items}
    if path == "/v1/files/search":
        base = guard_path(q.get("path", "."))
        needle = q.get("q", "").lower()
        hits = [str(p) for p in base.rglob("*")
                if needle in p.name.lower() and not is_sensitive_path(p)][:500]
        return {"results": hits}
    if path == "/v1/files/read":
        p = guard_path(q["path"])
        deny_if_sensitive(p)
        return {"path": str(p), "content": p.read_text(errors="replace")[:500000]}
    if path == "/v1/files/download":
        p = guard_path(q["path"])
        deny_if_sensitive(p)
        return {"path": str(p), "content_base64": base64.b64encode(p.read_bytes()).decode()}
    if path == "/v1/files/write":
        p = guard_path(body["path"])
        if p.exists():
            need_confirm(body)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(str(body.get("content", "")))
        return {"path": str(p), "bytes": p.stat().st_size}
    if path == "/v1/files/upload":
        p = guard_path(body["path"])
        if p.exists():
            need_confirm(body)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(base64.b64decode(body["content_base64"]))
        return {"path": str(p), "bytes": p.stat().st_size}
    if path == "/v1/files/create":
        p = guard_path(body["path"])
        if body.get("type") == "dir":
            p.mkdir(parents=True, exist_ok=True)
        else:
            p.parent.mkdir(parents=True, exist_ok=True); p.touch(exist_ok=True)
        return {"path": str(p)}
    if path in ("/v1/files/copy", "/v1/files/move"):
        src, dst = guard_path(body["src"]), guard_path(body["dst"])
        if path.endswith("copy"):
            deny_if_sensitive(src)
        if dst.exists():
            need_confirm(body)
        if path.endswith("copy"):
            shutil.copytree(src, dst, dirs_exist_ok=True) if src.is_dir() else shutil.copy2(src, dst)
        else:
            shutil.move(str(src), str(dst))
        return {"src": str(src), "dst": str(dst)}
    if path == "/v1/files/delete":
        need_confirm(body)
        p = guard_path(body["path"])
        if p == HOME:
            raise ApiError(403, "refusing to delete home")
        shutil.rmtree(p) if p.is_dir() else p.unlink()
        return {"deleted": str(p)}
    raise ApiError(404, "unknown files endpoint")

# ---------- HTTP server + noVNC proxy ----------
class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def send_json(self, code, obj, set_cookie=None):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if set_cookie:
            self.send_header("Set-Cookie", set_cookie)
        self.end_headers()
        self.wfile.write(data)
    def auth_ok(self):
        token = api_token()
        if not token:
            return False
        exp = os.environ.get("API_TOKEN_EXPIRES", "")
        if exp and time.time() > float(exp):
            return False
        # Two accepted header forms, same constant-time compare_digest check
        # after strip() on both sides. Prefer Authorization: Bearer; fall
        # back to X-API-Token for clients that can't set an Authorization
        # header. Neither is ever logged, and the token is never accepted
        # from a query string/URL.
        auth = self.headers.get("Authorization", "").strip()
        if auth.startswith("Bearer "):
            return hmac.compare_digest(auth[7:].strip(), token)
        alt = self.headers.get("X-API-Token", "").strip()
        if alt:
            if hmac.compare_digest(alt, token):
                return True
        # Fallback: a session cookie from POST /v1/auth/session, for hosts
        # whose proxy strips both headers above.
        cookie_header = self.headers.get("Cookie", "")
        for part in cookie_header.split(";"):
            part = part.strip()
            if part.startswith(SESSION_COOKIE + "="):
                if verify_session_cookie(part[len(SESSION_COOKIE) + 1:], token):
                    return True
        return False
    def rate_ok(self):
        now = time.time()
        with LOCK:
            hits = [t for t in RATE[self.client_address[0]] if now - t < 60]
            hits.append(now); RATE[self.client_address[0]] = hits
            return len(hits) <= 240
    def do_GET(self): self.route()
    def do_POST(self): self.route()
    def route(self):
        parsed = urlparse(self.path)
        if not parsed.path.startswith("/v1/"):
            return self.proxy()
        req_id = uuid.uuid4().hex[:16]
        started = time.time()
        code = 200
        try:
            if not self.rate_ok():
                raise ApiError(429, "rate limit")
            if parsed.path == "/v1/health":
                # Diagnostic only: header NAMES this process actually
                # received (never values — the token's value is never
                # echoed anywhere). Lets you confirm whether a hosting
                # edge/proxy strips Authorization or X-API-Token before
                # traffic ever reaches this script.
                seen = sorted(self.headers.keys())
                return self.send_json(200, {"request_id": req_id, "ok": True,
                    "result": {"status": "up", "api_enabled": bool(api_token()),
                               "received_header_names": seen}})
            if not api_token():
                raise ApiError(503, "API disabled: set API_TOKEN env var")
            if parsed.path == "/v1/auth/session" and self.command == "POST":
                # Bootstraps a session without needing Authorization/
                # X-API-Token to already work: the real token travels once,
                # in the JSON body (never logged — OP_LOG never records
                # bodies — and never in the URL).
                length = int(self.headers.get("Content-Length") or 0)
                if length > MAX_BODY:
                    raise ApiError(413, "body too large")
                raw = self.rfile.read(length) if length else b""
                body = json.loads(raw) if raw else {}
                supplied = str(body.get("token", "")).strip()
                if not supplied or not hmac.compare_digest(supplied, api_token()):
                    raise ApiError(401, "unauthorized")
                cookie = (f"{SESSION_COOKIE}={make_session_cookie(api_token())}; "
                          f"HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age={SESSION_TTL_S}")
                self.send_json(200, {"request_id": req_id, "ok": True,
                    "result": {"authenticated": True, "expires_in_s": SESSION_TTL_S}},
                    set_cookie=cookie)
                return
            if not self.auth_ok():
                raise ApiError(401, "unauthorized")
            length = int(self.headers.get("Content-Length") or 0)
            if length > MAX_BODY:
                raise ApiError(413, "body too large")
            raw = self.rfile.read(length) if length else b""
            body = json.loads(raw) if raw else {}
            idem = self.headers.get("Idempotency-Key")
            if idem and self.command == "POST":
                with LOCK:
                    if idem in IDEMPOTENCY:
                        c, payload = IDEMPOTENCY[idem]
                        return self.send_json(c, payload)
            if parsed.path == "/v1/openapi.json":
                return self.send_json(200, openapi())
            result = handle(self.command, parsed.path, parse_qs(parsed.query), body)
            payload = {"request_id": req_id, "ok": True, "result": result}
            if idem and self.command == "POST":
                with LOCK:
                    IDEMPOTENCY[idem] = (200, payload)
                    if len(IDEMPOTENCY) > 500:
                        IDEMPOTENCY.pop(next(iter(IDEMPOTENCY)))
            self.send_json(200, payload)
        except ApiError as e:
            code = e.code
            self.send_json(code, {"request_id": req_id, "ok": False,
                                  "error": {"code": code, "message": e.msg}})
        except Exception as e:
            code = 500
            self.send_json(500, {"request_id": req_id, "ok": False,
                                 "error": {"code": 500, "message": str(e)[:300]}})
        finally:
            OP_LOG.append({"time": int(started), "type": f"{self.command} {parsed.path}",
                           "result": "ok" if code == 200 else "error", "code": code})
            # Time-based retention on top of the maxlen cap: drop anything
            # older than 1 hour so op history does not linger (op log holds
            # no secrets/content, only time/type/result/code, by design).
            cutoff = time.time() - 3600
            while OP_LOG and OP_LOG[0]["time"] < cutoff:
                OP_LOG.popleft()
    def proxy(self):
        try:
            upstream = socket.create_connection(VNC_UPSTREAM, timeout=10)
        except Exception:
            return self.send_json(502, {"ok": False, "error": {"code": 502, "message": "noVNC upstream down"}})
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        head = f"{self.command} {self.path} HTTP/1.1\r\n"
        for k, v in self.headers.items():
            if k.lower() not in ("host", "connection", "content-length"):
                head += f"{k}: {v}\r\n"
        head += f"Host: {VNC_UPSTREAM[0]}:{VNC_UPSTREAM[1]}\r\nContent-Length: {len(body)}\r\n\r\n"
        upstream.sendall(head.encode() + body)
        # No idle timeout: a 120s timeout here dropped idle noVNC sessions.
        # TCP keepalive instead, so dead peers are still detected.
        for sock in (self.connection, upstream):
            sock.settimeout(None)
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 60)
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 15)
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 4)
            except Exception:
                pass
        def pump(src, dst):
            try:
                while True:
                    data = src.recv(65536)
                    if not data:
                        break
                    dst.sendall(data)
            except Exception:
                pass
            try:
                dst.shutdown(socket.SHUT_WR)
            except Exception:
                pass
        t = threading.Thread(target=pump, args=(self.connection, upstream), daemon=True)
        t.start()
        pump(upstream, self.connection)
        t.join(timeout=2)
        upstream.close()
        self.close_connection = True

if __name__ == "__main__":
    _tok = api_token()
    if _tok:
        # Never print the real token (it must stay secret — see the privacy
        # requirements this project was built against). Enough to catch a
        # copy-paste mistake (truncated/extra char/whitespace) without ever
        # revealing the secret: length, first/last 2 chars, and a one-way
        # fingerprint (sha256, truncated) you can compare across deploys
        # without ever comparing the real value anywhere.
        _preview = f"{_tok[:2]}…{_tok[-2:]}" if len(_tok) > 6 else "*" * len(_tok)
        _fp = hashlib.sha256(_tok.encode()).hexdigest()[:8]
        print(f"[api] API_TOKEN set: {len(_tok)} chars, preview={_preview}, "
              f"fingerprint={_fp} (never the full token)", flush=True)
    else:
        print("[api] API_TOKEN not set: API disabled (503 on /v1/*), only noVNC served", flush=True)
    print(f"[api] listening 0.0.0.0:{PORT} api_enabled={bool(_tok)}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
