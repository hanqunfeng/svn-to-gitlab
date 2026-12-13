#!/usr/bin/env python3
"""极简 GitLab API mock，仅供测试。

用法: python3 tests/mock-gitlab.py <PORT> <EXPECTED_TOKEN>
     端口写 0 表示由系统分配，启动后第一行输出 "PORT=<port>"。
"""
import json
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

GROUP_ID = 42
GROUP_PATH = "android/migration"
TOKEN = ""
PROJECTS = {}  # path -> dict
BRANCHES = {}  # (path, branch) -> sha


def project_json(path, name):
    return {
        "id": 1000 + len(PROJECTS),
        "name": name,
        "path": name,
        "path_with_namespace": f"{GROUP_PATH}/{name}",
        "http_url_to_repo": f"http://127.0.0.1:{PORT}/{GROUP_PATH}/{name}.git",
        "ssh_url_to_repo": f"git@127.0.0.1:{GROUP_PATH}/{name}.git",
        "web_url": f"http://127.0.0.1:{PORT}/{GROUP_PATH}/{name}",
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _token(self):
        return self.headers.get("PRIVATE-TOKEN", "")

    def do_GET(self):
        if self._token() != TOKEN:
            self._send(401, {"message": "401 Unauthorized"})
            return
        path = unquote(self.path[len("/api/v4"):]) if self.path.startswith("/api/v4") else self.path
        m = re.match(r"^/groups/(.+)$", path)
        if m:
            if m.group(1) == GROUP_PATH:
                self._send(200, {"id": GROUP_ID, "path": GROUP_PATH})
            else:
                self._send(404, {"message": "404 Group Not Found"})
            return
        m = re.match(r"^/projects/(.+)/repository/branches/([^/]+)$", path)
        if m:
            key = (m.group(1).removesuffix(".git"), m.group(2))
            sha = BRANCHES.get(key)
            if sha:
                self._send(200, {"name": m.group(2), "commit": {"id": sha}})
            else:
                self._send(404, {"message": "404 Branch Not Found"})
            return
        m = re.match(r"^/projects/(.+)$", path)
        if m:
            key = m.group(1).removesuffix(".git")
            if key in PROJECTS:
                self._send(200, PROJECTS[key])
            else:
                self._send(404, {"message": "404 Project Not Found"})
            return
        self._send(404, {"message": "404 Not Found"})

    def do_POST(self):
        if self._token() != TOKEN:
            self._send(401, {"message": "401 Unauthorized"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            body = json.loads(raw)
        except json.JSONDecodeError:
            self._send(400, {"message": "bad json"})
            return
        if self.path.split("?")[0] != "/api/v4/projects":
            self._send(404, {"message": "404 Not Found"})
            return
        for key in ("name", "path", "namespace_id"):
            if key not in body:
                self._send(400, {"message": f"missing {key}"})
                return
        name = body["name"]
        project = project_json(f"{GROUP_PATH}/{name}", name)
        project["namespace_id"] = body["namespace_id"]
        project["visibility"] = body.get("visibility")
        project["_debug_token"] = self._token()
        PROJECTS[f"{GROUP_PATH}/{name}"] = project
        self._send(201, project)

    def do_PUT(self):
        # 测试用：设置某分支的 sha
        if self._token() != TOKEN:
            self._send(401, {"message": "401 Unauthorized"})
            return
        path = unquote(self.path[len("/api/v4"):])
        m = re.match(r"^/projects/(.+)/branches/([^/]+)$", path)
        if not m:
            self._send(404, {"message": "404 Not Found"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        BRANCHES[(m.group(1).removesuffix(".git"), m.group(2))] = body.get("sha", "")
        self._send(200, {"name": m.group(2), "commit": {"id": body.get("sha", "")}})


def main():
    global PORT, TOKEN
    if len(sys.argv) < 3:
        print("用法: mock-gitlab.py <PORT> <TOKEN>", file=sys.stderr)
        return 2
    PORT = int(sys.argv[1])
    TOKEN = sys.argv[2]
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    PORT = server.server_address[1]
    print(f"PORT={PORT}", flush=True)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        thread.join()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
