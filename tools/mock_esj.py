#!/usr/bin/env python3
"""Deterministic loopback-only ESJ contract server. All content is synthetic."""
import argparse
import html
import json
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit


class State:
    def __init__(self):
        self.lock = threading.RLock()
        self.reset()

    def reset(self):
        self.sessions = {}
        self.history = {"1": "1"}
        self.favorites = set(str(x) for x in range(1, 7))
        self.mode = "visit"
        self.fault = None
        self.requests = 0
        self.clock = 1000
        self.serial = 0


STATE = State()


def page(body):
    return '<!doctype html><html><head><meta charset="utf-8"></head><body>' + body + '</body></html>'


def row(book, chapter="1"):
    return (f'<tr><td><div class="product-title"><a href="/detail/{book}.html">合成作品 {book}</a></div>'
            f'<div class="book-ep"><a href="/forum/{book}/{chapter}.html">章節 {chapter}</a></div></td></tr>')


def chapter_content(chapter):
    return ('<div class="forum-content"><p>合成章節 ' + chapter + '。</p>'
            + ''.join('<p>第 %d 段。這是離線斷點驗證用的原創短文。</p>' % i for i in range(1, 41))
            + '<p><ruby>書<rt>しょ</rt></ruby></p><pre> A A\n  B</pre></div>')


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass  # No headers, credentials, or private page bodies in logs.

    def send(self, body="", status=200, kind="text/html; charset=utf-8", headers=()):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def js(self, data, status=200, headers=()):
        self.send(json.dumps(data, ensure_ascii=False), status, "application/json", headers)

    def session(self):
        cookies = dict(part.strip().split("=", 1) for part in self.headers.get("Cookie", "").split(";") if "=" in part)
        return STATE.sessions.get(cookies.get("sid"))

    def require_auth(self):
        session = self.session()
        if not session or not session["authenticated"] or session.get("expired"):
            self.send(page('<script>location.href="/my/login";</script>'))
            return None
        return session

    def do_GET(self):
        path = urlsplit(self.path).path
        with STATE.lock:
            STATE.requests += 1
            fault = STATE.fault
            if fault and path not in ("/__state", "/__health"):
                STATE.fault = None
        if fault == "slow":
            time.sleep(8)
        if fault == "rate":
            return self.send("rate limited", 429, headers=(("Retry-After", "1"),))
        if fault == "server":
            return self.send("unavailable", 503)
        if fault == "challenge":
            return self.send(page('<title>Just a moment...</title><div id="challenge-form">Verify you are human</div>'), 403)
        if path == "/__health":
            return self.js({"status": "ok", "synthetic": True})
        if path == "/__state":
            return self.js({"history": STATE.history, "favorites": sorted(STATE.favorites), "mode": STATE.mode,
                            "requests": STATE.requests, "clock": STATE.clock})
        if path == "/my/login":
            session = self.session()
            headers = ()
            if not session:
                STATE.serial += 1
                sid = "mock-session-%d" % STATE.serial
                session = {"authenticated": False, "context": path, "token": None}
                STATE.sessions[sid] = session
                headers = (("Set-Cookie", "sid=%s; Path=/; HttpOnly; SameSite=Lax" % sid),
                           ("Set-Cookie", "preference=synthetic; Path=/; SameSite=Lax"))
            session["context"] = path
            return self.send(page('<form><input name="email"><input type="password" name="pwd"></form>'), headers=headers)
        if path == "/my/logout":
            session = self.session()
            if session:
                session["authenticated"] = False
            return self.send(page("已登出"), headers=(("Set-Cookie", "sid=; Max-Age=0; Path=/"),))
        if path == "/my/profile.html":
            if self.require_auth():
                return self.send(page('<a href="/my/logout">登出</a><span class="user-name">Mock Reader</span>'
                                      '<input id="reg-email" value="fake@example.invalid">'))
            return
        if path == "/my/view":
            if self.require_auth():
                body = ''.join(row(book, chapter) for book, chapter in sorted(STATE.history.items()))
                return self.send(page('<div class="table-responsive"><table>' + (body or '<tr><td>尚無觀看記錄</td></tr>') + '</table></div>'))
            return
        if path.startswith("/my/favorite"):
            if not self.require_auth():
                return
            match = re.search(r"/(\d+)/?$", path)
            number = int(match.group(1)) if match else 1
            books = sorted(STATE.favorites)[(number - 1) * 2:number * 2]
            body = ''.join(row(book) for book in books) or '<tr><td>尚無收藏</td></tr>'
            nav = f'<a rel="next" href="/my/favorite/{number + 1}">下一頁</a>' if number < 3 else ''
            return self.send(page('<div class="table-responsive"><table>' + body + '</table></div>' + nav))
        match = re.fullmatch(r"/detail/(\d+)\.html", path)
        if match:
            book = match.group(1)
            session = self.session()
            if session:
                session["context"] = path
            favorite = '取消收藏' if book in STATE.favorites else '加入收藏'
            return self.send(page(f'<h2>合成作品 {book}</h2><div class="book-detail"><ul><li>作者：Mock Author</li></ul></div>'
                                  f'<div class="description">合成小說簡介。</div><button id="add_favorite">{favorite}</button>'
                                  '<div id="chapterList"><h3>第一卷</h3>'
                                  + ''.join(f'<a href="/forum/{book}/{chapter}.html">章節 {chapter}</a>' for chapter in range(1, 6)) + '</div>'))
        match = re.fullmatch(r"/forum/(\d+)/(\d+)\.html", path)
        if match:
            book, chapter = match.groups()
            session = self.session()
            headers = ()
            if not session:
                STATE.serial += 1
                sid = "mock-session-%d" % STATE.serial
                session = {"authenticated": False, "context": path, "token": None}
                STATE.sessions[sid] = session
                headers = (("Set-Cookie", "sid=%s; Path=/; HttpOnly; SameSite=Lax" % sid),)
            if session:
                session["context"] = path
                if session["authenticated"] and STATE.mode == "visit":
                    STATE.history[book] = chapter
            if chapter == "4":
                body = '<div class="forum-content"><div id="oops">密碼章節</div><input id="pw" name="pw"><button class="btn-send-pw">送出</button></div>'
            elif chapter == "5":
                body = '<div class="forum-content"><p><img data-src="https://images.example.invalid/synthetic.png"></p></div>'
            else:
                body = chapter_content(chapter)
            return self.send(page(f'<h2>章節 {chapter}</h2>' + body), headers=headers)
        if path == "/" or path.startswith("/list-") or path.startswith("/tags"):
            sections = ("熱門推薦", "上週最熱門", "最新更新（翻譯小說）", "最新上架") if path == "/" else ("搜尋結果",)
            body = ''.join('<h3 class="widget-title">' + title + '</h3><section>' + ''.join(
                f'<div class="card"><h5 class="card-title"><a href="/detail/{book}.html">合成作品 {book}</a></h5></div>' for book in range(1, 4)) + '</section>' for title in sections)
            return self.send(page(body))
        return self.send(page("找不到"), 404)

    def do_POST(self):
        path = urlsplit(self.path).path
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length > 65536:
                return self.js({"status": 413}, 413)
            body = self.rfile.read(length).decode("utf-8")
        except (ValueError, UnicodeError):
            return self.js({"status": 400}, 400)
        form = parse_qs(body)
        if path == "/__reset":
            STATE.reset()
            return self.js({"status": "ok"})
        if path == "/__control":
            data = json.loads(body or "{}")
            if "mode" in data:
                STATE.mode = data["mode"]
            if "fault" in data:
                STATE.fault = data["fault"]
            if "history" in data:
                STATE.history.update({str(k): str(v) for k, v in data["history"].items()})
            if data.get("expire"):
                for session in STATE.sessions.values():
                    session["expired"] = True
            return self.js({"status": "ok"})
        session = self.session()
        if not session:
            return self.js({"status": 401})
        if form.get("plxf") == ["getAuthToken"]:
            # Token is invalid if its intended target is no longer the page context.
            session["context"] = path
            session["token"] = "synthetic-token:" + path
            return self.send("<JinJing>" + session["token"] + "</JinJing>")
        token = self.headers.get("Authorization", "")
        if token != session.get("token") or token != "synthetic-token:" + session.get("context", ""):
            return self.js({"status": 409, "message": "context mismatch"})
        session["token"] = None
        if path == "/inc/mem_login.php":
            if form.get("email") == ["fake@example.invalid"] and form.get("pwd") == ["mock-password"]:
                session["authenticated"] = True
                session["expired"] = False
                return self.js({"status": 200, "msg": "成功"})
            return self.js({"status": 206, "msg": "帳號或密碼錯誤"})
        if path == "/inc/forum_pw.php":
            if not re.fullmatch(r"/forum/\d+/4\.html", session["context"]):
                return self.js({"status": 409})
            if form.get("pw") == ["open-sesame"]:
                return self.js({"status": 200, "html": chapter_content("4")})
            return self.js({"status": 206, "html": "", "msg": "密碼錯誤"})
        if not session["authenticated"]:
            return self.js({"status": 401})
        if path == "/inc/mem_favorite.php":
            match = re.fullmatch(r"/detail/(\d+)\.html", session["context"])
            if not match:
                return self.js({"status": 409})
            book = match.group(1)
            if book in STATE.favorites:
                STATE.favorites.remove(book)
            else:
                STATE.favorites.add(book)
            return self.js({"status": 200, "type": 1 if book in STATE.favorites else 0})
        return self.js({"status": 404}, 404)


def serve(host="127.0.0.1", port=8765):
    if host not in ("127.0.0.1", "::1", "localhost"):
        raise ValueError("mock must bind loopback")
    return ThreadingHTTPServer((host, port), Handler)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    server = serve(port=args.port)
    print("Synthetic mock ESJ listening on http://127.0.0.1:%d" % server.server_address[1], flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
