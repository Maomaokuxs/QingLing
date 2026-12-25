#!/usr/bin/env python3
"""Gitee 镜像同步：镜像仓库只放 update.json/changelog.json 与 Release 附件。

用法：
  python3 tools/gitee_sync.py --init     建镜像仓（不存在才建）并推初始两文件
  python3 tools/gitee_sync.py --sync     把仓库根 changelog.json 与 dist/update.json 推到镜像
token 读 ~/.config/rulesearch/gitee-token，不进仓库、不打印。
"""
import argparse
import base64
import json
import pathlib
import sys
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
OWNER = "Maomaokuxs"
REPO = "QingLing"
API = "https://gitee.com/api/v5"


def token():
    p = pathlib.Path.home() / ".config/rulesearch/gitee-token"
    return p.read_text().strip()


def call(method, path, data=None):
    url = f"{API}{path}"
    body = None
    headers = {"Content-Type": "application/json"}
    payload = dict(data or {})
    payload["access_token"] = token()
    if method == "GET":
        url += "?" + "&".join(f"{k}={v}" for k, v in payload.items())
    else:
        body = json.dumps(payload).encode()
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def ensure_repo():
    status, resp = call("GET", f"/repos/{OWNER}/{REPO}")
    if status != 200:
        status, resp = call("POST", "/user/repos", {
            "name": REPO,
            "description": "清聆更新镜像：只放更新文件与安装包，源码在 GitHub",
            "private": False,
            "auto_init": True,
        })
        if status not in (200, 201):
            sys.exit(f"建镜像仓失败 HTTP {status}：{resp.get('message', resp)}")
        print(f"镜像仓库已创建 {OWNER}/{REPO}")
    else:
        print(f"镜像仓库已存在 {OWNER}/{REPO}")
    # Gitee 新仓默认 master 且可能私有：建 main 分支、设默认、公开，
    # 否则 raw/main 地址读不到。
    call("POST", f"/repos/{OWNER}/{REPO}/branches",
         {"branch_name": "main", "refs": "master"})
    call("PATCH", f"/repos/{OWNER}/{REPO}",
         {"name": REPO, "default_branch": "main", "private": False})


def put_file(path, content_bytes, message):
    status, resp = call("GET", f"/repos/{OWNER}/{REPO}/contents/{path}")
    data = {
        "content": base64.b64encode(content_bytes).decode(),
        "message": message,
        "branch": "main",
    }
    if status == 200 and isinstance(resp, dict) and resp.get("sha"):
        data["sha"] = resp["sha"]
        status, resp = call("PUT", f"/repos/{OWNER}/{REPO}/contents/{path}", data)
    else:
        status, resp = call("POST", f"/repos/{OWNER}/{REPO}/contents/{path}", data)
    if status not in (200, 201):
        sys.exit(f"推送 {path} 失败 HTTP {status}：{resp.get('message', resp)}")
    print(f"已同步 {path}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--init", action="store_true")
    ap.add_argument("--sync", action="store_true")
    args = ap.parse_args()
    ensure_repo()
    if args.init:
        # 初始指向当前线上 v0.2.1；该版无校验文件，sha256 留空，
        # 应用据此拒绝自动安装、提示手动下载，与 GitHub 侧行为一致。
        update = {"version": "0.2.1", "build": "", "sha256": "",
                  "apkSizeBytes": -1}
        put_file("update.json",
                 (json.dumps(update, ensure_ascii=False, indent=2) + "\n").encode(),
                 "新增：镜像更新元数据，指向当前线上版本")
        put_file("changelog.json", (ROOT / "changelog.json").read_bytes(),
                 "新增：更新日志镜像")
    elif args.sync:
        put_file("changelog.json", (ROOT / "changelog.json").read_bytes(),
                 "更新：同步更新日志")
        put_file("update.json", (ROOT / "dist/update.json").read_bytes(),
                 "更新：同步更新元数据")
    else:
        print("未指定 --init/--sync，只核对了镜像仓库")


if __name__ == "__main__":
    main()
