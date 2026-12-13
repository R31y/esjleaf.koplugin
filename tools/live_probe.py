#!/usr/bin/env python3
"""Private, interactive ESJ protocol experiments. No credentials are persisted.

Run in YOUR local terminal, not an agent log or a CI job:
  python tools/live_probe.py --output .work/live-probe.json
Secrets are read with getpass and are never accepted on command line/env/stdin.
The optional mutation experiment is limited to an explicitly selected test book.
"""
from __future__ import annotations
import argparse
import getpass
import html.parser
import http.cookiejar
import json
import re
import ssl
import os
import subprocess
import sys
import time
import tempfile
import urllib.parse
import urllib.request
import warnings
from pathlib import Path

ORIGIN = "https://www.esjzone.cc"
MAX_BYTES = 4 * 1024 * 1024
MUTATION_STARTED = False


class ProbeError(Exception):
    pass


class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urllib.parse.urlsplit(newurl)
        if f"{parsed.scheme}://{parsed.netloc}" != ORIGIN:
            raise ProbeError("CROSS_ORIGIN_REDIRECT")
        if req.get_method() != "GET":
            raise ProbeError("WRITE_REDIRECT_UNCERTAIN")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class Node:
    def __init__(self, tag="root", attrs=(), parent=None):
        self.tag, self.attrs, self.parent = tag, dict(attrs), parent
        self.children, self.text = [], []

    def all(self, tag=None, cls=None, ident=None):
        for child in self.children:
            if (not tag or child.tag == tag) and (not cls or cls in child.attrs.get("class", "").split()) and (not ident or child.attrs.get("id") == ident):
                yield child
            yield from child.all(tag, cls, ident)


class Tree(html.parser.HTMLParser):
    VOID = {"img", "input", "br", "hr", "meta", "link", "area", "source", "wbr", "embed"}

    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.root = self.current = Node()
        self.feed(source)

    def handle_starttag(self, tag, attrs):
        n = Node(tag, attrs, self.current)
        self.current.children.append(n)
        if tag not in self.VOID:
            self.current = n

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if self.current.tag == tag:
            self.current = self.current.parent

    def handle_endtag(self, tag):
        n = self.current
        while n.parent:
            if n.tag == tag:
                self.current = n.parent
                return
            n = n.parent

    def handle_data(self, data):
        self.current.text.append(data)


def internal_path(url, pattern):
    if not isinstance(url, str) or not url or len(url) > 2048 or re.search(r"[\x00-\x20\x7f\\]", url):
        raise ProbeError("INVALID_SOURCE_PATH")
    parsed = urllib.parse.urlsplit(url)
    if (parsed.scheme or parsed.netloc) and f"{parsed.scheme}://{parsed.netloc}" != ORIGIN:
        raise ProbeError("INVALID_SOURCE_ORIGIN")
    if parsed.query or parsed.fragment or not re.fullmatch(pattern, parsed.path, flags=re.ASCII):
        raise ProbeError("INVALID_SOURCE_PATH")
    return parsed.path


class Session:
    def __init__(self):
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            SameOriginRedirect(), urllib.request.HTTPCookieProcessor(self.jar),
            urllib.request.HTTPSHandler(context=ssl.create_default_context()))
        self.opener.addheaders = [("User-Agent", "KOReader ESJZone live protocol probe/0.1"), ("Accept-Encoding", "identity")]
        self.last = 0.0

    def request(self, path, data=None, token=None, referer=None):
        if not path.startswith("/") or path.startswith("//"):
            raise ProbeError("INVALID_REQUEST_PATH")
        time.sleep(max(0.0, 1.1 - (time.monotonic() - self.last)))
        self.last = time.monotonic()
        headers = {"Cache-Control": "no-cache"}
        if data is not None:
            headers.update({"Content-Type": "application/x-www-form-urlencoded", "X-Requested-With": "XMLHttpRequest"})
        if referer:
            headers["Referer"] = ORIGIN + referer
        if token:
            headers["Authorization"] = token
        request = urllib.request.Request(ORIGIN + path, headers=headers, data=urllib.parse.urlencode(data).encode() if data is not None else None)
        with self.opener.open(request, timeout=30) as response:
            raw = response.read(MAX_BYTES + 1)
            if len(raw) > MAX_BYTES:
                raise ProbeError("RESPONSE_LIMIT")
            source = raw.decode("utf-8", "replace")
            challenge_title = "<title>Just a moment" in source or "<title>Attention Required" in source
            if challenge_title and ("cf-chl-" in source or "challenge-form" in source):
                raise ProbeError("CHALLENGE_REQUIRED")
            if path != "/my/login" and re.search(r"location(?:\.href)?\s*=\s*['\"]/my/login", source):
                raise ProbeError("AUTH_REQUIRED")
            return source

    def login(self, email, password):
        self.request("/my/login")
        source = self.request("/my/login", {"plxf": "getAuthToken"}, referer="/my/login")
        tokens = re.findall(r"<JinJing>([^<]+)</JinJing>", source)
        if len(tokens) != 1 or not tokens[0].strip():
            raise ProbeError("TOKEN_MISSING")
        response = self.request("/inc/mem_login.php", {"email": email, "pwd": password, "remember_me": "on"}, token=tokens[0], referer="/my/login")
        data = json.loads(response)
        if str(data.get("status")) != "200":
            raise ProbeError("AUTH_REJECTED")
        profile = Tree(self.request("/my/profile.html")).root
        if not any(n.attrs.get("value", "").lower() == email.lower() for n in profile.all("input", ident="reg-email")):
            raise ProbeError("PROFILE_IDENTITY_NOT_CONFIRMED")
        if not any(n.attrs.get("href", "").endswith("/my/logout") for n in profile.all("a")):
            raise ProbeError("PROFILE_LOGOUT_MARKER_MISSING")

    def history(self):
        root = Tree(self.request("/my/view")).root
        tables = list(root.all(cls="table-responsive"))
        if not tables:
            raise ProbeError("HISTORY_PARSE_CHANGED")
        result = {}
        for row in tables[0].all("tr"):
            title_nodes = list(row.all(cls="product-title"))
            ep_nodes = list(row.all(cls="book-ep"))
            if not title_nodes or not ep_nodes:
                continue
            book = next((re.search(r"/detail/(\d+)\.html$", a.attrs.get("href", "")) for a in title_nodes[0].all("a") if re.search(r"/detail/(\d+)\.html$", a.attrs.get("href", ""))), None)
            chapter = next((a.attrs.get("href", "") for a in ep_nodes[0].all("a") if re.search(r"/forum/\d+/\d+\.html$", a.attrs.get("href", ""))), None)
            if book and chapter:
                result[book[1]] = internal_path(chapter, r"/forum/\d+/\d+\.html")
        if not result:
            raise ProbeError("NO_TESTABLE_HISTORY")
        return result


def run(args):
    global MUTATION_STARTED
    if not sys.stdin.isatty():
        raise ProbeError("LOCAL_INTERACTIVE_TERMINAL_REQUIRED")
    print("本機安全輸入：密碼與郵箱不會顯示或儲存；結果只記實驗狀態。")
    email = getpass.getpass("ESJ email (hidden): ").strip()
    password = getpass.getpass("ESJ password (hidden): ")
    session = Session()
    session.login(email, password)
    email = password = None
    initial = session.history()
    result = {"date": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "origin": ORIGIN,
              "client": "Python urllib; TLS certificate and hostname verified", "login": "PASS", "history_read": "PASS",
              "remote_precision_observed": "chapter_links_only", "E01": "NOT_RUN_BROWSER", "E02": "NOT_RUN", "E03": "NOT_RUN",
              "E04": "NOT_RUN", "E05": "NOT_RUN", "E06": "NOT_RUN", "E07": "NOT_RUN", "E08": "NOT_RUN", "E09": "NOT_RUN_BROWSER", "E10": "NOT_RUN",
              "Kindle": "NOT_RUN", "credentials_persisted": False}
    if args.read_only:
        return result
    print("請先在普通瀏覽器把專用測試作品讀至 A；本工具將測 B 和 C，最後在無並發變更時還原 A。")
    book_path = internal_path(input("Test book detail URL: ").strip(), r"/detail/\d+\.html")
    book_id = re.fullmatch(r"/detail/(\d+)\.html", book_path)[1]
    b = internal_path(input("Chapter B URL (same test book): ").strip(), r"/forum/\d+/\d+\.html")
    c = internal_path(input("Chapter C URL (same test book, distinct): ").strip(), r"/forum/\d+/\d+\.html")
    before = session.history()
    a = before.get(book_id)
    if not a or len({a, b, c}) != 3:
        raise ProbeError("TEST_REQUIRES_THREE_DISTINCT_CHAPTERS_AND_EXISTING_A")
    detail = Tree(session.request(book_path)).root
    catalogs = list(detail.all(ident="chapterList"))
    if not catalogs:
        raise ProbeError("CATALOG_PARSE_CHANGED")
    catalog_paths = set()
    for n in catalogs[0].all("a"):
        try:
            catalog_paths.add(internal_path(n.attrs.get("href", ""), r"/forum/\d+/\d+\.html"))
        except ProbeError:
            pass
    if not {a, b, c}.issubset(catalog_paths):
        raise ProbeError("TEST_CHAPTERS_NOT_IN_BOOK_CATALOG")
    if input("Type MUTATE to allow only this book's test visits and restore A: ").strip() != "MUTATE":
        result["mutation"] = "CANCELLED"
        return result
    MUTATION_STARTED = True
    result["E01"] = "SELF_REPORTED_BROWSER_A"
    session.request(b)
    after_b = session.history()
    b_written = after_b.get(book_id) == b
    result["E02"] = "PASS_GET_UPDATES_HISTORY" if b_written else "NO_GET_UPDATE_OBSERVED"
    anonymous = Session()
    anonymous_source = anonymous.request(c)
    anonymous_content = bool(list(Tree(anonymous_source).root.all(cls="forum-content")))
    after_anonymous = session.history()
    anon_unchanged = after_anonymous.get(book_id) == after_b.get(book_id)
    session.request(c)
    after_authenticated = session.history()
    result["E05"] = {"anonymous_content_available": anonymous_content,
                     "anonymous_visit_history_unchanged": anon_unchanged,
                     "authenticated_visit_updates_to_C": after_authenticated.get(book_id) == c}
    result["history_write"] = "visit_chapter" if b_written else "unknown"
    result["chapter_fetch_side_effect"] = "updates_history" if after_authenticated.get(book_id) == c else "unknown"
    result["anonymous_fetch"] = "yes" if anonymous_content and anon_unchanged else "unknown"
    print("請在另一普通瀏覽器會話刷新 /my/view，確認測試作品目前在 C。")
    result["E09"] = "SELF_REPORTED_BROWSER_C" if input("Confirmed C in browser? type YES: ").strip() == "YES" else "NOT_CONFIRMED"
    # A read-before-restore prevents overwriting an already observed change;
    # absence of CAS means a residual read/write race remains explicitly.
    current = session.history().get(book_id)
    if current == c and after_authenticated.get(book_id) == c:
        session.request(a)
        result["E10"] = "PASS_RESTORED_A" if session.history().get(book_id) == a else "RESTORE_UNCONFIRMED"
    else:
        result["E10"] = "SKIPPED_CONCURRENT_OR_UNCERTAIN_CHANGE"
    result["limitations"] = ["No paragraph API has been established", "Browser observations are self-reported", "No CAS: read/write race remains", "PC success is not Kindle validation"]
    return result


def main():
    warnings.filterwarnings("error", category=getpass.GetPassWarning)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=Path(".work/live-probe.json"))
    parser.add_argument("--read-only", action="store_true", help="Only login and read history; never visit chapters")
    parser.add_argument("--tls-runtime", type=Path, help="Anonymous TLS-only test with this fixed KOReader runtime; no interactive credentials")
    parser.add_argument("--transport-runtime", type=Path,
                        help="Anonymous HTTP/1.1 Keep-Alive + gzip test of the plugin transport with this fixed KOReader runtime")
    parser.add_argument("--test-origin", help=argparse.SUPPRESS)
    args = parser.parse_args()
    try:
        if args.transport_runtime:
            result = transport_probe(args)
        else:
            result = tls_probe(args) if args.tls_runtime else run(args)
    except (Exception, KeyboardInterrupt) as exc:
        # Never emit exception text, request URL, response, traceback or headers.
        result = {"status": "BLOCKED", "error_type": type(exc).__name__,
                  "code": str(exc) if isinstance(exc, ProbeError) else "REQUEST_OR_INPUT_FAILED",
                  "credentials_persisted": False}
        if MUTATION_STARTED:
            result["history_may_have_changed"] = True
            result["restore"] = "NOT_CONFIRMED; inspect the dedicated test book in browser; no blind restore"
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result.get("login") == "PASS" or result.get("tls") == "PASS" or result.get("transport") == "PASS" else 1


def tls_probe(args):
    """Two public requests through actual LuaSec: valid ESJ, wrong-host badssl."""
    runtime = args.tls_runtime.resolve()
    binary = runtime / "luajit"
    if not binary.is_file() or not (runtime / "reader.lua").is_file():
        raise ProbeError("KOREADER_RUNTIME_REQUIRED")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="esj-tls-", dir=args.output.parent.resolve()) as temp:
        script = Path(temp) / "probe.lua"
        script.write_text('''require("setupkoenv")
package.path=os.getenv("ESJ_SOURCE_DIR").."/?.lua;"..package.path
G_reader_settings=require("luasettings"):open(os.getenv("ESJ_TLS_TEMP").."/settings.lua")
local Http=require("esjzone.infra.http")
local http=Http.new{}
local positive,pe=http:request{path="/my/login",anonymous=true}
local negative,ne=http:_send{url="https://wrong.host.badssl.com/",method="GET",headers={Connection="close"}}
local verified=positive and positive.status==200 and not negative and ne and ne.code=="TLS_VERIFY_FAILED"
print("ESJ_TLS_RESULT="..require("esjzone.infra.codec").encode({
 tls=verified and "PASS" or "BLOCKED",origin="https://www.esjzone.cc",positive_status=positive and positive.status or nil,
 positive_error=pe and pe.code or nil,negative_error=ne and ne.code or nil,negative_response_received=negative~=nil,
 verify="peer",hostname="DNS_SAN_checked",protocol="TLS1.2",credentials_sent=false,device="PC KOReader Emulator stack; not Kindle"}))
''', encoding="utf-8")
        env = os.environ.copy()
        env.update({"SDL_VIDEODRIVER": "dummy", "ESJ_SOURCE_DIR": str(Path(__file__).resolve().parent.parent), "ESJ_TLS_TEMP": temp})
        completed = subprocess.run([str(binary), str(script)], cwd=runtime, env=env, timeout=90,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace")
        lines = [line[len("ESJ_TLS_RESULT="):] for line in completed.stdout.splitlines() if line.startswith("ESJ_TLS_RESULT=")]
        if len(lines) != 1:
            raise ProbeError("LUA_RUNTIME_TLS_PROBE_FAILED")
        result = json.loads(lines[0])
        result["date"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        return result


TRANSPORT_SCRIPT = '''require("setupkoenv")
package.path=os.getenv("ESJ_SOURCE_DIR").."/?.lua;"..package.path
G_reader_settings=require("luasettings"):open(os.getenv("ESJ_PROBE_TEMP").."/settings.lua")
local origin=os.getenv("ESJ_PROBE_ORIGIN")
local test_mode=origin~="https://www.esjzone.cc"
local Http=require("esjzone.infra.http")
local http=Http.new{origin=origin,test_mode=test_mode,keep_alive=true,allow_gzip=true,min_interval=test_mode and 0 or 1.05}
local requests={}
for i,path in ipairs({"/my/login","/my/login","/"}) do
    local res,e=http:_send{url=origin..path,method="GET",headers={["User-Agent"]=http.user_agent},lane="anon"}
    local body=res and res.body or ""
    requests[i]={status=res and res.status or nil,error=e and e.code or nil,reused=res and res.reused==true or false,
        -- The transport consumes Content-Encoding; fewer wire bytes than decoded bytes is the evidence.
        compressed=res~=nil and (res.wire_bytes or 0)>0 and (res.wire_bytes or 0)<(res.decoded_bytes or 0),
        wire_bytes=res and res.wire_bytes or 0,decoded_bytes=res and res.decoded_bytes or 0,
        complete_html=body:lower():find("</html>",1,true)~=nil}
end
http:closeConnections()
local ok=true
for i,r in ipairs(requests) do
    if r.status~=200 or not r.complete_html then ok=false end
    if i>1 and not r.reused then ok=false end
end
local gzip_seen=false
for _,r in ipairs(requests) do if r.compressed then gzip_seen=true end end
print("ESJ_TRANSPORT_RESULT="..require("esjzone.infra.codec").encode({
 transport=ok and "PASS" or "BLOCKED",keep_alive_reuse=ok,compression_negotiated=gzip_seen,
 requests=requests,credentials_sent=false,device="PC KOReader Emulator stack; not Kindle"}))
'''


def transport_probe(args):
    """Three anonymous public GETs through the plugin's own HTTP/1.1 pool with gzip allowed."""
    runtime = args.transport_runtime.resolve()
    binary = runtime / "luajit"
    if not binary.is_file() or not (runtime / "reader.lua").is_file():
        raise ProbeError("KOREADER_RUNTIME_REQUIRED")
    origin = ORIGIN
    if args.test_origin:
        if not re.fullmatch(r"http://127\.0\.0\.1:\d+", args.test_origin):
            raise ProbeError("TEST_ORIGIN_MUST_BE_LOOPBACK")
        origin = args.test_origin
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="esj-transport-", dir=args.output.parent.resolve()) as temp:
        script = Path(temp) / "probe.lua"
        script.write_text(TRANSPORT_SCRIPT, encoding="utf-8")
        env = os.environ.copy()
        env.update({"SDL_VIDEODRIVER": "dummy", "ESJ_SOURCE_DIR": str(Path(__file__).resolve().parent.parent),
                    "ESJ_PROBE_TEMP": temp, "ESJ_PROBE_ORIGIN": origin})
        completed = subprocess.run([str(binary), str(script)], cwd=runtime, env=env, timeout=120,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace")
        lines = [line[len("ESJ_TRANSPORT_RESULT="):] for line in completed.stdout.splitlines()
                 if line.startswith("ESJ_TRANSPORT_RESULT=")]
        if len(lines) != 1:
            raise ProbeError("LUA_RUNTIME_TRANSPORT_PROBE_FAILED")
        result = json.loads(lines[0])
        result["origin"] = "loopback-test" if args.test_origin else ORIGIN
        result["date"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        return result


if __name__ == "__main__":
    sys.exit(main())
