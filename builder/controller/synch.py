"""The local Synchronicity control plane: its CLI (run in its container) and its API."""

import http.cookiejar
import json
import os
import re
import urllib.error
import urllib.request

CONTAINER = os.environ.get("SYNCH_CP_CONTAINER", "comma-synch-cp-1")
DP_ID = "comma-dp"
ADMIN = "admin@comma.local"
_CLI = ('CP_SESSION_SECRET="$(cat /etc/synch-controlplane/session.secret)" '
        'exec sh /opt/synch-controlplane/entrypoint.sh run "$@"')


class SynchError(RuntimeError):
    pass


class ControlPlane:
    def __init__(self, podman, base_url):
        self.podman = podman
        self.base = base_url.rstrip("/")
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))
        self.csrf = None

    # CLI
    def cli(self, *args):
        code, out, err = self.podman.exec(CONTAINER, ["sh", "-c", _CLI, "cp", *args])
        if code != 0:
            raise SynchError(f"controlplane {args[0]} failed: {(err or out).strip()[-300:]}")
        return out + err

    def healthy(self):
        try:
            with urllib.request.urlopen(self.base + "/healthz", timeout=5) as r:
                return r.status == 200
        except OSError:
            return False

    def anchor(self):
        code, out, _ = self.podman.exec(CONTAINER, ["cat", "/etc/synch-controlplane/anchor.key"])
        if code != 0 or "DNSKEY" not in out:
            raise SynchError("zone anchor is not ready")
        return out.strip()

    def data_plane_token(self):
        """Registers the data plane and mints its token (once; the caller stores it)."""
        try:
            self.cli("dataplane", "register", DP_ID)
        except SynchError as e:
            if "exist" not in str(e).lower():
                raise
        out = self.cli("dataplane-key", "mint", "dp", "--dp", DP_ID)
        m = re.search(r"synchdp_[A-Za-z0-9_-]+", out)
        if not m:
            raise SynchError("no data-plane token in the mint output")
        return m.group(0)

    def assign(self, org):
        self.cli("dataplane", "assign", org, "default", DP_ID)

    # API session: a one-time sign-in link for the seeded admin.
    def login(self):
        out = self.cli("seed-admin", ADMIN)
        m = re.search(r"https?://\S+/auth/magic/redeem\?token=[A-Za-z0-9_-]+", out)
        if not m:
            raise SynchError("no sign-in link from seed-admin")
        path = m.group(0).split("/auth/", 1)[1]
        with self.opener.open(self.base + "/auth/" + path, timeout=15) as r:
            r.read()
        self.csrf = self.get("/api/me")["csrf"]

    def call(self, method, path, body=None, token=None):
        req = urllib.request.Request(self.base + path, method=method)
        if body is not None:
            req.data = json.dumps(body).encode()
            req.add_header("content-type", "application/json")
        if token:
            req.add_header("authorization", f"Bearer {token}")
        elif self.csrf and method != "GET":
            req.add_header("x-csrf", self.csrf)
        try:
            with self.opener.open(req, timeout=30) as r:
                raw = r.read()
                try:
                    return r.status, json.loads(raw)
                except ValueError:
                    return r.status, raw.decode(errors="replace")
        except urllib.error.HTTPError as e:
            raw = e.read()
            try:
                return e.code, json.loads(raw)
            except ValueError:
                return e.code, raw.decode(errors="replace")

    def get(self, path):
        status, body = self.call("GET", path)
        if status != 200:
            raise SynchError(f"GET {path}: {status} {body}")
        return body

    def ok(self, method, path, body=None, allow=(200, 201)):
        status, out = self.call(method, path, body)
        if status == 401 or status == 403:
            self.login()
            status, out = self.call(method, path, body)
        if status not in allow:
            raise SynchError(f"{method} {path}: {status} {out}")
        return out

    # Workspace Drive: one org, network "default", hosting and browse on.
    def ensure_org(self, slug):
        self.ok("POST", "/api/orgs", {"slug": slug, "name": slug}, allow=(200, 201, 409))
        self.ok("POST", f"/api/orgs/{slug}/networks", {"name": "default"}, allow=(200, 201, 409))
        self.ok("PUT", f"/api/orgs/{slug}/networks/default/cloud-hosting/enabled", {"enabled": True})
        self.ok("PUT", f"/api/orgs/{slug}/networks/default/browse/enabled", {"enabled": True})
        self.assign(slug)

    def delete_org(self, slug):
        self.ok("DELETE", f"/api/orgs/{slug}", {"confirm": slug}, allow=(200, 204, 404))

    def member_key(self, slug):
        out = self.ok("POST", f"/api/orgs/{slug}/api-keys", {"name": "comma-drive", "role": "member"})
        return out["token"]

    def register_device(self, slug, label, nk):
        self.ok("POST", f"/api/orgs/{slug}/networks/default/devices",
                {"label": label, "nk": nk}, allow=(200, 201, 409))
