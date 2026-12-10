"""Comma host controller: keeps every Workspace's Drive and station in line with Comma.

For each active Workspace it ensures:
  * a Synchronicity org (its own key, so Drives are separated by the store, not
    only by Comma) bound as the Workspace Drive;
  * a station container with CPU, memory and process limits, a soft disk quota,
    code-server, and the Workspace Drive synced both ways at ~/Drive.
For a Workspace that is no longer active (for example a deleted account) it stops
the station at once, then deletes the station, its home volume and its Drive org
after STATION_PURGE_DAYS.
"""

import hashlib
import json
import os
import signal
import sys
import threading
import time
import traceback
import urllib.parse

from comma import Comma
from podman import Podman, PodmanError
from synch import ControlPlane

STATE = os.environ.get("CONTROLLER_STATE", "/state/state.json")
ENV = os.environ.get
API_URL = ENV("COMMA_API_URL", "http://localhost:8081").rstrip("/")
LOCAL = urllib.parse.urlparse(API_URL).hostname in ("localhost", "127.0.0.1", "::1")
CP_INTERNAL = "http://127.0.0.1:8090"  # what Comma and the data plane use (comma's network)
CP_STATIONS = ENV("SYNCH_STATION_URL") or CP_INTERNAL  # what stations use
DRIVE = ENV("COMMA_DRIVE", "1") == "1"
STATIONS = ENV("COMMA_STATIONS", "1") == "1"
BASE_DOMAIN = ENV("CP_BASE_DOMAIN", "sync.test")
LIMITS = {
    "cpus": float(ENV("STATION_CPUS", "2")),
    "memory": ENV("STATION_MEMORY", "4g"),
    "pids": int(ENV("STATION_PIDS", "512")),
    "disk": ENV("STATION_DISK", "20G"),
}
CODE_SERVER = ENV("STATION_CODE_SERVER", "1") == "1"
CODE_SERVER_PORT = int(ENV("STATION_CODE_SERVER_PORT", "8443"))
PROXY_DOMAIN = ENV("STATION_PROXY_DOMAIN", "")
PURGE_DAYS = float(ENV("STATION_PURGE_DAYS", "7"))
STATION_CONTEXT = ENV("STATION_CONTEXT", "/builder/station")
INTERVAL = int(ENV("CONTROLLER_INTERVAL", "30"))
TOKEN_TTL = 50 * 60


def log(msg):
    print(time.strftime("%Y-%m-%dT%H:%M:%S"), msg, flush=True)


def short(ws_id):
    return hashlib.sha256(ws_id.encode()).hexdigest()[:10]


def size_kb(text):
    units = {"k": 1, "m": 1024, "g": 1024 ** 2, "t": 1024 ** 3}
    t = text.strip().lower()
    if len(t) > 2 and t.endswith("b") and t[-2] in units:
        t = t[:-1]
    return int(float(t[:-1]) * units[t[-1]]) if t and t[-1] in units else int(t)


def mem_bytes(text):
    return size_kb(text) * 1024


class Controller:
    def __init__(self, stop_event=None):
        self.podman = Podman()
        self.comma = Comma(self.podman)
        self.cp = ControlPlane(self.podman, CP_INTERNAL)
        self.state = self.load()
        self.image = None
        self.stop_event = stop_event or threading.Event()

    # State: one JSON file, readable by this user only (it holds Drive keys).
    def load(self):
        try:
            with open(STATE) as f:
                data = json.load(f)
        except FileNotFoundError:
            return {"workspaces": {}}
        except json.JSONDecodeError as e:
            raise RuntimeError(f"corrupt state file {STATE}: {e}") from e
        if not isinstance(data, dict) or not isinstance(data.get("workspaces"), dict):
            raise RuntimeError(f"invalid state file {STATE}: missing workspaces object")
        return data

    def save(self):
        parent = os.path.dirname(STATE)
        if parent:
            os.makedirs(parent, exist_ok=True)
        tmp = STATE + ".tmp"
        old = os.umask(0o077)
        try:
            with open(tmp, "w") as f:
                json.dump(self.state, f, indent=1)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, STATE)
        finally:
            os.umask(old)

    # Drive bootstrap: the data plane token (shared with synch-dp) and Comma's default origin.
    def bootstrap_drive(self):
        if not self.cp.healthy():
            return False
        if not self.state.get("dp_token"):
            self.state["dp_token"] = self.cp.data_plane_token()
            self.save()
        path = os.path.join(os.path.dirname(STATE), "dp.token")
        if not os.path.exists(path) or os.path.getsize(path) == 0:
            tmp = path + ".tmp"
            old = os.umask(0o077)
            try:
                with open(tmp, "w") as f:
                    f.write(self.state["dp_token"])
                    f.flush()
                    os.fsync(f.fileno())
                os.chown(tmp, 10001, 10001)  # synch-dp runs as uid 10001
                os.replace(tmp, path)
            finally:
                os.umask(old)
        if not self.state.get("drive_default"):
            if self.comma.set_drive_default(CP_INTERNAL):
                self.state["drive_default"] = True
                self.save()
        if self.cp.csrf is None:
            self.cp.login()
        return True

    def ensure_drive(self, ws, rec):
        org = rec.setdefault("org", "w-" + short(ws["id"]))
        if not rec.get("org_ready"):
            self.cp.ensure_org(org)
            rec["org_ready"] = True
            self.save()
        if not rec.get("key"):
            rec["key"] = self.cp.member_key(org)
            self.save()
        if not rec.get("bound") and self.comma.bind_drive(ws["group"], org, "comma-drive", rec["key"]):
            rec["bound"] = True
            self.save()
            log(f"Drive bound: {ws['id']} -> org {org}")

    # Stations
    def station_image(self):
        """The station image tag, named by a hash of the build context (rebuilt when it changes)."""
        h = hashlib.sha256()
        h.update(f"WITH_CODE_SERVER={1 if CODE_SERVER else 0}\0".encode())
        for root, _, files in sorted(os.walk(STATION_CONTEXT)):
            for name in sorted(files):
                full = os.path.join(root, name)
                rel = os.path.relpath(full, STATION_CONTEXT)
                with open(full, "rb") as f:
                    h.update(rel.encode() + b"\0" + f.read() + b"\0")
        tag = f"localhost/comma-station:{h.hexdigest()[:12]}"
        if tag == self.image:
            return tag
        if not self.podman.image_exists(tag):
            log(f"Building {tag}")
            self.podman.build(STATION_CONTEXT, tag, {"BASE": "debian:12", "WITH_CODE_SERVER": "1" if CODE_SERVER else "0"})
        self.image = tag
        return tag

    def free_port(self):
        used = {r.get("csport") for r in self.state["workspaces"].values()}
        p = CODE_SERVER_PORT
        while p in used:
            p += 1
        return p

    def create_station(self, ws, rec, token):
        name = rec["station"]
        env = {"COMMA_ORIGIN": API_URL, "COMMA_STATION_TOKEN": token or ""}
        if DRIVE and rec.get("org"):
            env.update({"SYNCH_URL": CP_STATIONS, "SYNCH_DOMAIN": f"default.{rec['org']}.{BASE_DOMAIN}",
                        "SYNCH_ANCHOR": self.cp.anchor()})
        host_cfg = {
            "NanoCpus": int(LIMITS["cpus"] * 1e9),
            "Memory": mem_bytes(LIMITS["memory"]),
            "MemorySwap": mem_bytes(LIMITS["memory"]),  # no swap on top of the limit
            "PidsLimit": LIMITS["pids"],
            "Binds": [f"comma-station-{name}:/home/station"],
            "RestartPolicy": {"Name": "unless-stopped"},
            "NetworkMode": "host" if LOCAL else "bridge",
        }
        spec = {"Image": self.station_image(), "Hostname": name,
                "Labels": {"comma.station": "1", "comma.workspace": ws["id"], "comma.station.name": name}}
        if CODE_SERVER:
            port = rec.setdefault("csport", self.free_port())
            env.update({"CODE_SERVER_PORT": str(port), "CODE_SERVER_PASSWORD": os.urandom(18).hex()})
            domain = PROXY_DOMAIN or ("localhost" if LOCAL else "")
            if domain:
                pattern = f"{{{{port}}}}-{name}.{domain}" + (f":{port}" if domain == "localhost" else "")
                env["CODE_SERVER_PROXY_DOMAIN"] = pattern
            if LOCAL:
                env["CODE_SERVER_BIND"] = "127.0.0.1"
            else:
                spec["ExposedPorts"] = {f"{port}/tcp": {}}
                host_cfg["PortBindings"] = {f"{port}/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(port)}]}
        spec["Env"] = [f"{k}={v}" for k, v in env.items()]
        spec["HostConfig"] = host_cfg
        self.podman.remove(f"comma-station-{name}")
        self.podman.create(f"comma-station-{name}", spec)
        self.podman.start(f"comma-station-{name}")
        self.save()
        log(f"Started station {name} for {ws['id']}")

    def ensure_station(self, ws, rec):
        name = rec.setdefault("station", "u-" + short(ws["id"]))
        cname = f"comma-station-{name}"
        limit_kb = size_kb(LIMITS["disk"])
        if rec.get("quota_stopped"):
            # Started again only after the admin raises STATION_DISK above the usage (or disables it with 0).
            if limit_kb > 0 and limit_kb <= rec.get("quota_used_kb", 0):
                return
            rec.pop("quota_stopped")
            self.save()
            log(f"Quota raised: starting {cname} again")
        info = self.podman.inspect(cname)
        if info is None:
            token = None
            if not rec.get("enrolled"):
                token = self.comma.enrollment_token(ws)
                if not token:
                    log(f"No room for a station in {ws['id']}")
                    return
                rec["token_at"] = time.time()
            self.create_station(ws, rec, token)
            return
        if info["Config"]["Image"] != self.station_image() and rec.get("enrolled"):
            # A new station image: recreate the container, keeping the home volume.
            log(f"Updating {cname} to {self.station_image()}")
            self.create_station(ws, rec, None)
            return
        running = info["State"]["Running"]
        if not running:
            if not rec.get("enrolled") and time.time() - rec.get("token_at", 0) > TOKEN_TTL:
                log(f"Enrollment token expired while {cname} was stopped: recreating")
                self.podman.remove(cname)
                return
            self.podman.start(cname)
            return
        if not rec.get("enrolled"):
            code, _, _ = self.podman.exec(cname, ["test", "-f", "/home/station/.comma-station/.enrolled"])
            if code == 0:
                rec["enrolled"] = True
                self.save()
                log(f"Station {name} enrolled")
            elif time.time() - rec.get("token_at", 0) > TOKEN_TTL:
                # The token expired before enrollment finished: start over with a new one.
                log(f"Enrollment token expired for {cname}: recreating")
                self.podman.remove(cname)
                return
        if DRIVE and rec.get("org") and not rec.get("drive_device"):
            code, nk, _ = self.podman.exec(cname, ["cat", "/home/station/.synch/nk"])
            if code == 0 and nk.strip():
                self.cp.register_device(rec["org"], name, nk.strip())
                tcode, _, _ = self.podman.exec(cname, ["touch", "/home/station/.synch/registered"])
                if tcode == 0:
                    rec["drive_device"] = True
                    self.save()
                    log(f"Station {name} joined the Drive of {ws['id']}")
        self.check_quota(cname, rec)

    def check_quota(self, cname, rec):
        """Soft disk quota: a warning file at 90%, a stop above 100%."""
        limit = size_kb(LIMITS["disk"])
        if limit <= 0:
            return
        code, out, _ = self.podman.exec(cname, ["du", "-sxk", "/home/station"])
        if code != 0 or not out.split():
            return
        used = int(out.split()[0])
        warn = "/home/station/DISK_WARNING.txt"
        if used > limit:
            self.podman.remove(cname)  # only running containers are kept; the home volume stays
            rec["quota_stopped"] = True
            rec["quota_used_kb"] = used
            self.save()
            log(f"Stopped {cname}: home uses {used // 1024} MB, quota {LIMITS['disk']}")
        elif used * 10 > limit * 9:
            msg = (f"Disk almost full: {used // 1024} MB of {LIMITS['disk']}. Delete files or ask the admin "
                   "for more space. The station stops above the quota.\n")
            self.podman.exec(cname, ["sh", "-c", f"printf '%s' \"$MSG\" > {warn}"], env={"MSG": msg})
        else:
            self.podman.exec(cname, ["rm", "-f", warn])

    # Workspaces that are gone: stop now, purge after the grace period.
    def retire(self, ws_id, rec, drive_ready=False):
        name = rec.get("station")
        now = time.time()
        if not rec.get("inactive_since"):
            rec["inactive_since"] = now
            if name:
                self.podman.remove(f"comma-station-{name}")  # the home volume stays until the purge
            self.save()
            log(f"Workspace {ws_id} is not active: station stopped, purge in {PURGE_DAYS:g} days")
        if now - rec["inactive_since"] < PURGE_DAYS * 86400:
            return
        if rec.get("org") and DRIVE and not drive_ready:
            log(f"Deferring purge of {ws_id}: Drive control plane is not ready")
            return
        if name:
            self.podman.remove(f"comma-station-{name}")
            self.podman.remove_volume(f"comma-station-{name}")
        if rec.get("org"):
            if rec.get("group"):
                try:
                    self.comma.unbind_drive(rec["group"])
                except Exception as e:
                    log(f"Could not unbind Drive for {ws_id}: {e}")
            if DRIVE:
                try:
                    self.cp.delete_org(rec["org"])
                except Exception as e:
                    log(f"Could not delete Drive org {rec['org']}: {e}; will retry")
                    return
        self.state["workspaces"].pop(ws_id, None)
        self.save()
        log(f"Purged the station and Drive of {ws_id}")

    def tick(self):
        workspaces = self.comma.workspaces()
        drive_ready = DRIVE and self.bootstrap_drive()
        known = self.state["workspaces"]
        active = {w["id"]: w for w in workspaces if w["status"] == "active"}
        for ws in active.values():
            if self.stop_event.is_set():
                return
            rec = known.setdefault(ws["id"], {})
            rec["group"] = ws["group"]
            if rec.pop("inactive_since", None) is not None:
                rec.pop("quota_stopped", None)
                self.save()
            try:
                if drive_ready:
                    self.ensure_drive(ws, rec)
                if STATIONS and (not DRIVE or rec.get("bound")):
                    self.ensure_station(ws, rec)
            except Exception as e:
                log(f"Workspace {ws['id']}: {e}")
        for ws_id in [w for w in known if w not in active]:
            if self.stop_event.is_set():
                return
            try:
                self.retire(ws_id, known[ws_id], drive_ready=drive_ready)
            except Exception as e:
                log(f"Retiring {ws_id}: {e}")
        # Stations whose Workspace this controller does not know (for example a lost state file).
        for c in self.podman.containers("comma.workspace"):
            if self.stop_event.is_set():
                return
            ws_id = (c.get("Labels") or {}).get("comma.workspace")
            if ws_id and ws_id not in known:
                self.podman.remove(c["Names"][0].lstrip("/"))
                log(f"Removed {c['Names'][0]}: its Workspace {ws_id} is unknown (home volume kept)")
        self.prune_images()

    def prune_images(self):
        """Keeps only station images that a running container uses."""
        used = {c.get("ImageID") for c in self.podman.containers("comma.station") if c["State"] == "running"}
        for img in self.podman.images("localhost/comma-station"):
            if img["Id"] not in used and img["Id"].removeprefix("sha256:") not in used:
                self.podman.remove_image(img["Id"])
                if self.image in (img.get("RepoTags") or []):
                    self.image = None  # rebuilt when a station needs it again


def main():
    stop_event = threading.Event()

    def handle_signal(signum, _frame):
        sig_name = signal.Signals(signum).name
        log(f"Received {sig_name}, stopping")
        stop_event.set()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    ctl = Controller(stop_event=stop_event)
    log(f"Controller started (drive={DRIVE}, stations={STATIONS}, local={LOCAL})")
    if DRIVE and STATIONS and not LOCAL and not ENV("SYNCH_STATION_URL"):
        log("Warning: SYNCH_STATION_URL is unset in public mode; bridge-network stations cannot reach 127.0.0.1:8090")
    while not stop_event.is_set():
        try:
            ctl.tick()
        except (PodmanError, RuntimeError, OSError) as e:
            log(f"Tick failed: {e}")
        except Exception:
            traceback.print_exc(file=sys.stdout)
        stop_event.wait(INTERVAL)
    log("Controller stopped")


if __name__ == "__main__":
    main()
