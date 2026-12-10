"""A small client for the Docker-compatible API of the rootless Podman socket."""

import http.client
import io
import json
import os
import socket
import struct
import tarfile
import urllib.parse

API = "/v1.41"


class _UnixConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=600):
        super().__init__("localhost", timeout=timeout)
        self._path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._path)


class PodmanError(RuntimeError):
    def __init__(self, status, body):
        super().__init__(f"podman API {status}: {body[:300]}")
        self.status = status


class Podman:
    def __init__(self, socket_path=None):
        self.path = socket_path or os.environ.get("PODMAN_SOCKET", "/run/podman/podman.sock")

    def request(self, method, path, body=None, query=None, raw=None, headers=None):
        url = API + path
        if query:
            url += "?" + urllib.parse.urlencode(query)
        conn = _UnixConnection(self.path)
        hdrs = dict(headers or {})
        data = raw
        if body is not None:
            data = json.dumps(body).encode()
            hdrs["Content-Type"] = "application/json"
        try:
            conn.request(method, url, body=data, headers=hdrs)
            resp = conn.getresponse()
            out = resp.read()
        finally:
            conn.close()
        if resp.status >= 400:
            raise PodmanError(resp.status, out.decode(errors="replace"))
        return resp.status, out

    def json(self, method, path, body=None, query=None):
        _, out = self.request(method, path, body=body, query=query)
        return json.loads(out) if out else None

    # Containers
    def inspect(self, name):
        try:
            return self.json("GET", f"/containers/{name}/json")
        except PodmanError as e:
            if e.status == 404:
                return None
            raise

    def containers(self, label):
        return self.json("GET", "/containers/json",
                         query={"all": "true", "filters": json.dumps({"label": [label]})})

    def images(self, reference):
        return self.json("GET", "/images/json",
                         query={"filters": json.dumps({"reference": [reference]})})

    def remove_image(self, image_id):
        try:
            self.request("DELETE", f"/images/{image_id}")
        except PodmanError as e:
            if e.status not in (404, 409):  # 409: still in use
                raise

    def create(self, name, spec):
        return self.json("POST", "/containers/create", body=spec, query={"name": name})["Id"]

    def start(self, name):
        self.request("POST", f"/containers/{name}/start")

    def stop(self, name, timeout=20):
        try:
            self.request("POST", f"/containers/{name}/stop", query={"t": timeout})
        except PodmanError as e:
            if e.status not in (304, 404):
                raise

    def remove(self, name):
        try:
            self.request("DELETE", f"/containers/{name}", query={"force": "true", "v": "false"})
        except PodmanError as e:
            if e.status != 404:
                raise

    def remove_volume(self, name):
        try:
            self.request("DELETE", f"/volumes/{name}", query={"force": "true"})
        except PodmanError as e:
            if e.status != 404:
                raise

    def exec(self, name, cmd, user=None, env=None):
        """Runs cmd in a running container and returns (exit code, stdout, stderr)."""
        spec = {"Cmd": cmd, "AttachStdout": True, "AttachStderr": True}
        if user:
            spec["User"] = user
        if env:
            spec["Env"] = [f"{k}={v}" for k, v in env.items()]
        exec_id = self.json("POST", f"/containers/{name}/exec", body=spec)["Id"]
        _, raw = self.request("POST", f"/exec/{exec_id}/start", body={"Detach": False, "Tty": False})
        stdout, stderr = io.BytesIO(), io.BytesIO()
        i = 0
        # Multiplexed stream: 8-byte header (stream, 0, 0, 0, size) per frame.
        while i + 8 <= len(raw):
            stream, size = raw[i], struct.unpack(">I", raw[i + 4:i + 8])[0]
            (stderr if stream == 2 else stdout).write(raw[i + 8:i + 8 + size])
            i += 8 + size
        code = self.json("GET", f"/exec/{exec_id}/json").get("ExitCode", -1)
        return code, stdout.getvalue().decode(errors="replace"), stderr.getvalue().decode(errors="replace")

    # Images
    def image_exists(self, tag):
        try:
            self.request("GET", f"/images/{tag}/json")
            return True
        except PodmanError as e:
            if e.status == 404:
                return False
            raise

    def build(self, context_dir, tag, buildargs):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as tar:
            tar.add(context_dir, arcname=".")
        _, out = self.request("POST", "/build", raw=buf.getvalue(),
                              query={"t": tag, "buildargs": json.dumps(buildargs), "rm": "true"},
                              headers={"Content-Type": "application/x-tar"})
        for line in out.decode(errors="replace").splitlines():
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            err = msg.get("error") or (msg.get("errorDetail") or {}).get("message")
            if err:
                raise RuntimeError(f"image build failed: {err}")
