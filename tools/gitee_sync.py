#!/usr/bin/env python3
"""Gitee 镜像同步：镜像仓库只放 update.json/changelog.json 与 Release 附件。

用法：
  python3 tools/gitee_sync.py --init     建镜像仓（不存在才建）并补缺失的初始文件
  python3 tools/gitee_sync.py --sync     把仓库根 changelog.json 与 dist/update.json 推到镜像

安全与防误操作：
- token 读 ~/.config/rulesearch/gitee-token，只进请求体，
  绝不进 URL（GET 不带 token：镜像仓是公开仓，读文件无需
  鉴权），也不打印；异常信息里若混入 token 会打码。
- --init 只补缺失文件：远端已有 update.json 时绝不覆盖，
  防止把线上版本降级回初始占位版本。
- --sync 先校验本地版本链（pubspec == dist/update.json ==
  changelog 有该版本条目、sha256 与 dist 包实测一致），
  且不低于远端现有版本，才推送。
"""
import argparse
import base64
import hashlib
import json
import pathlib
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
OWNER = "Maomaokuxs"
REPO = "QingLing"
API = "https://gitee.com/api/v5"


def token():
    p = pathlib.Path.home() / ".config/rulesearch/gitee-token"
    if not p.exists():
        sys.exit(f"token 文件不存在：{p}")
    return p.read_text().strip()


def redact(text):
    """把文本里可能混入的 token 打码后再输出。"""
    try:
        t = token()
    except SystemExit:
        return text
    return text.replace(t, "***") if t else text


def call(method, path, data=None):
    url = f"{API}{path}"
    body = None
    headers = {"Content-Type": "application/json"}
    if method == "GET":
        # 镜像仓公开，读操作不带 token：token 进 URL 会落进
        # 代理/服务端日志与异常信息，是不必要的泄露面。
        if data:
            url += "?" + urllib.parse.urlencode(data)
    else:
        payload = dict(data or {})
        payload["access_token"] = token()
        body = json.dumps(payload).encode()
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")
    except Exception as e:
        sys.exit(redact(f"请求 Gitee 失败 {method} {path}：{e}"))


def parse_version(text):
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", (text or "").strip())
    return tuple(int(x) for x in m.groups()) if m else None


def local_version():
    text = (ROOT / "pubspec.yaml").read_text()
    m = re.search(r"^version:\s*(\d+\.\d+\.\d+)\s*$", text, re.M)
    if not m:
        sys.exit("pubspec.yaml 版本号不是 X.Y.Z 格式")
    return m.group(1)


def remote_file(path):
    """读远端文件内容（bytes），不存在返回 None。"""
    status, resp = call("GET", f"/repos/{OWNER}/{REPO}/contents/{path}",
                        {"ref": "main"})
    if status != 200 or not isinstance(resp, dict) or not resp.get("content"):
        return None
    return base64.b64decode(resp["content"])


def remote_update_version():
    raw = remote_file("update.json")
    if raw is None:
        return None
    try:
        return json.loads(raw).get("version")
    except Exception:
        return None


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
            sys.exit(redact(f"建镜像仓失败 HTTP {status}：{resp.get('message', resp)}"))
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
    status, resp = call("GET", f"/repos/{OWNER}/{REPO}/contents/{path}",
                        {"ref": "main"})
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
        sys.exit(redact(f"推送 {path} 失败 HTTP {status}：{resp.get('message', resp)}"))
    print(f"已同步 {path}")


def do_init():
    ensure_repo()
    # 只补缺失：远端已有 update.json 说明镜像已在线上服务，
    # --init 绝不覆盖（旧实现会把线上版本降级回 0.2.1 占位）。
    existing = remote_update_version()
    if existing is not None:
        print(f"远端 update.json 已存在（版本 {existing}），--init 不覆盖")
    else:
        # 初始指向当前线上 v0.2.1；该版无校验文件，sha256 留空，
        # 应用据此拒绝自动安装、提示手动下载，与 GitHub 侧行为一致。
        update = {"version": "0.2.1", "build": "", "sha256": "",
                  "apkSizeBytes": -1}
        put_file("update.json",
                 (json.dumps(update, ensure_ascii=False, indent=2) + "\n").encode(),
                 "新增：镜像更新元数据，指向当前线上版本")
    if remote_file("changelog.json") is not None:
        print("远端 changelog.json 已存在，--init 不覆盖")
    else:
        put_file("changelog.json", (ROOT / "changelog.json").read_bytes(),
                 "新增：更新日志镜像")


def check_sync_versions():
    """推送前校验本地版本链与远端版本，返回本地版本号。"""
    ver = local_version()
    dist_update_path = ROOT / "dist/update.json"
    if not dist_update_path.exists():
        sys.exit("dist/update.json 不存在，先跑 tools/release.py 打包校验")
    update = json.loads(dist_update_path.read_text())
    if update.get("version") != ver:
        sys.exit(f"dist/update.json 版本 {update.get('version')} 与 "
                 f"pubspec {ver} 对不上，先重新打包")
    changelog = json.loads((ROOT / "changelog.json").read_text())
    if not any(v["version"] == ver for v in changelog["versions"]):
        sys.exit(f"changelog.json 没有 {ver} 条目，先写日志并经用户审核")
    sha = update.get("sha256") or ""
    if not re.fullmatch(r"[0-9a-fA-F]{64}", sha):
        sys.exit("dist/update.json 的 sha256 缺失或格式不对，拒绝同步")
    apk = ROOT / "dist" / f"QingLing-{ver}-arm64.apk"
    if not apk.exists():
        sys.exit(f"dist 包不存在：{apk}，先跑 tools/release.py")
    actual = hashlib.sha256(apk.read_bytes()).hexdigest()
    if actual.lower() != sha.lower():
        sys.exit("dist 包实测 sha256 与 update.json 对不上，拒绝同步")
    remote_ver = remote_update_version()
    if remote_ver is not None:
        local_t, remote_t = parse_version(ver), parse_version(remote_ver)
        if local_t is None or remote_t is None:
            sys.exit(f"版本号无法解析：本地 {ver} 远端 {remote_ver}，拒绝同步")
        if local_t < remote_t:
            sys.exit(f"本地版本 {ver} 低于远端 {remote_ver}，"
                     "拒绝把镜像降级")
    print(f"版本校验通过：本地 {ver}，远端 {remote_ver or '无'}")
    return ver


def do_sync():
    ensure_repo()
    check_sync_versions()
    put_file("changelog.json", (ROOT / "changelog.json").read_bytes(),
             "更新：同步更新日志")
    put_file("update.json", (ROOT / "dist/update.json").read_bytes(),
             "更新：同步更新元数据")


def main():
    ap = argparse.ArgumentParser()
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--init", action="store_true")
    mode.add_argument("--sync", action="store_true")
    args = ap.parse_args()
    if args.init:
        do_init()
    elif args.sync:
        do_sync()
    else:
        # 无参数只读核对，不建仓不改远端。
        status, _ = call("GET", f"/repos/{OWNER}/{REPO}")
        print(f"镜像仓库 {OWNER}/{REPO}：{'已存在' if status == 200 else '不存在'}"
              "（未指定 --init/--sync，未做任何修改）")


if __name__ == "__main__":
    main()
