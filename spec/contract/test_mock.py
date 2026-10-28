import http.cookiejar
import importlib.util
import json
import threading
import unittest
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("mock_esj", ROOT / "tools/mock_esj.py")
MOCK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOCK)


class MockContracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = MOCK.serve(port=0)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.origin = "http://127.0.0.1:%d" % cls.server.server_address[1]

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=3)

    def setUp(self):
        MOCK.STATE.reset()
        self.jar = http.cookiejar.CookieJar()
        self.client = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def request(self, path, form=None, token=None, client=None):
        request = urllib.request.Request(self.origin + path, data=urllib.parse.urlencode(form).encode() if form is not None else None)
        if token:
            request.add_header("Authorization", token)
        with (client or self.client).open(request, timeout=3) as response:
            return response.read().decode()

    def token(self, path):
        return self.request(path, {"plxf": "getAuthToken"}).split("<JinJing>")[1].split("</JinJing>")[0]

    def login(self):
        self.request("/my/login")
        token = self.token("/my/login")
        reply = json.loads(self.request("/inc/mem_login.php", {"email": "fake@example.invalid", "pwd": "mock-password"}, token))
        self.assertEqual(reply["status"], 200)

    def test_three_step_login_and_multiple_cookie(self):
        self.login()
        self.assertEqual(len(self.jar), 2)
        self.assertIn("reg-email", self.request("/my/profile.html"))

    def test_business_failure_is_http200(self):
        self.request("/my/login")
        reply = self.request("/inc/mem_login.php", {"email": "wrong", "pwd": "wrong"}, self.token("/my/login"))
        self.assertEqual(json.loads(reply)["status"], 206)
        self.assertIn("/my/login", self.request("/my/view"))

    def test_authenticated_chapter_get_has_history_side_effect(self):
        self.login()
        self.request("/forum/1/2.html")
        self.assertEqual(MOCK.STATE.history["1"], "2")
        self.assertIn('/forum/1/2.html', self.request("/my/view"))
        anonymous = urllib.request.build_opener()
        self.request("/forum/1/3.html", client=anonymous)
        self.assertEqual(MOCK.STATE.history["1"], "2")

    def test_page_context_interleaving_invalidates_token(self):
        self.login()
        self.request("/detail/1.html")
        token = self.token("/detail/1.html")
        self.request("/detail/2.html")
        result = json.loads(self.request("/inc/mem_favorite.php", {}, token))
        self.assertEqual(result["status"], 409)
        self.assertIn("1", MOCK.STATE.favorites)

    def test_favorites_have_three_pages(self):
        self.login()
        self.assertIn('rel="next"', self.request("/my/favorite/1"))
        self.assertIn('/detail/3.html', self.request("/my/favorite/2"))
        self.assertNotIn('rel="next"', self.request("/my/favorite/3"))

    def test_password_business_status_and_content(self):
        self.login()
        self.request("/forum/1/4.html")
        result = json.loads(self.request("/inc/forum_pw.php", {"pw": "wrong"}, self.token("/forum/1/4.html")))
        self.assertEqual(result["status"], 206)
        result = json.loads(self.request("/inc/forum_pw.php", {"pw": "open-sesame"}, self.token("/forum/1/4.html")))
        self.assertEqual(result["status"], 200)
        self.assertIn("forum-content", result["html"])

    def test_expired_cookie_returns_login_script(self):
        self.login()
        for session in MOCK.STATE.sessions.values():
            session["expired"] = True
        self.assertIn("location.href", self.request("/my/view"))

    def test_anonymous_password_unlock_does_not_change_history(self):
        self.request("/forum/1/4.html")
        token = self.token("/forum/1/4.html")
        reply = self.request("/inc/forum_pw.php", {"pw": "open-sesame"}, token)
        self.assertEqual(json.loads(reply)["status"], 200)
        self.assertEqual(MOCK.STATE.history, {"1": "1"})

    def test_only_loopback_binding(self):
        with self.assertRaises(ValueError):
            MOCK.serve("0.0.0.0", 0)


if __name__ == "__main__":
    unittest.main()
