#!/usr/bin/env python3
"""清聆发布脚本：打包、核对版本与签名、生成校验文件与 update.json。

默认 dry-run：只打包校验到 dist/，不发布。
--publish：用户点头后双平台发布（GitHub Release 三件套，
并串联 tools/gitee_sync.py --sync 同步镜像 update.json/
changelog.json；镜像同步失败以非零退出明确报错，不假装
双平台都发好了）。发布前先读 docs/RELEASE.md。

发布闸（--publish 时强制，任一不过直接退出、不打 tag）：
工作区干净、当前分支 main、HEAD 与远端 origin/main 一致、
目标 tag 本地与远端都不存在。--skip-build 时校验已有 APK
内嵌 BUILD_ID 与当前 HEAD 一致，防拿旧包冒充新版发布。
重构建走构建锁 ~/.local/bin/build-guard.sh 排队。
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXPECTED_FINGERPRINT = (
    "18:86:10:EF:57:6C:94:0D:FD:76:14:1D:71:1C:6E:E1:"
    "46:44:F3:A3:95:B9:F0:4C:9A:D9:E6:30:50:D4:42:6E"
)


def run(cmd, **kw):
    print("+", " ".join(cmd))
    return subprocess.run(cmd, cwd=ROOT, check=True, text=True,
                          capture_output=True, **kw)


def run_maybe(cmd):
    """跑命令，失败返回 None（不抛），供发布闸逐项检查。"""
    print("+", " ".join(cmd))
    r = subprocess.run(cmd, cwd=ROOT, text=True, capture_output=True)
    return r if r.returncode == 0 else None


def version():
    text = (ROOT / "pubspec.yaml").read_text()
    m = re.search(r"^version:\s*(\d+)\.(\d+)\.(\d+)\s*$", text, re.M)
    if not m:
        sys.exit("pubspec.yaml 版本号不是 X.Y.Z 格式")
    major, minor, patch = (int(x) for x in m.groups())
    return f"{major}.{minor}.{patch}", major * 1000000 + minor * 10000 + patch * 100


def head_short():
    return run(["git", "rev-parse", "--short", "HEAD"]).stdout.strip()


def build_id():
    out = head_short()
    dirty = run(["git", "status", "--porcelain"]).stdout.strip()
    return out + ("-dirty" if dirty else "")


def find_tool(name):
    for base in [pathlib.Path.home() / "Android/Sdk/build-tools",
                 pathlib.Path("/opt/android-sdk/build-tools")]:
        if base.exists():
            hits = sorted(base.glob(f"*/{name}"))
            if hits:
                return str(hits[-1])
    return name


def find_flutter():
    cand = pathlib.Path.home() / "sdk/flutter-3.50.4/flutter/bin/flutter"
    return str(cand) if cand.exists() else "flutter"


def check_publish_gate(ver):
    """发布闸：干净 / main / 与远端一致 / tag 不存在。"""
    dirty = run(["git", "status", "--porcelain"]).stdout.strip()
    if dirty:
        sys.exit("发布闸：工作区不干净，先提交或清理后再发布\n" + dirty)
    branch = run(["git", "rev-parse", "--abbrev-ref", "HEAD"]).stdout.strip()
    if branch != "main":
        sys.exit(f"发布闸：当前分支是 {branch}，发布只能在 main 上")
    if run_maybe(["git", "fetch", "origin", "main"]) is None:
        sys.exit("发布闸：git fetch origin main 失败，无法核对远端，停止发布")
    head = run(["git", "rev-parse", "HEAD"]).stdout.strip()
    remote = run(["git", "rev-parse", "origin/main"]).stdout.strip()
    if head != remote:
        sys.exit(f"发布闸：HEAD({head[:9]}) 与 origin/main({remote[:9]}) "
                 "不一致，先推送/拉取对齐再发布")
    tag = f"v{ver}"
    if run(["git", "tag", "-l", tag]).stdout.strip():
        sys.exit(f"发布闸：本地 tag {tag} 已存在（同版本重发走热修复流程，"
                 "不要直接覆盖发布）")
    ls = run_maybe(["git", "ls-remote", "--tags", "origin", tag])
    if ls is None:
        sys.exit("发布闸：查询远端 tag 失败，停止发布")
    if ls.stdout.strip():
        sys.exit(f"发布闸：远端 tag {tag} 已存在，停止发布")
    print("发布闸通过：工作区干净、main、与 origin/main 一致、tag 未占用")


def verify_apk_build_id(apk, bid):
    """校验 APK 内嵌 BUILD_ID（编进 libapp.so）与期望一致。"""
    with zipfile.ZipFile(apk) as z:
        names = [n for n in z.namelist() if n.endswith("libapp.so")]
        found = any(bid.encode() in z.read(n) for n in names)
    if not found:
        sys.exit(f"APK 内嵌构建号与 {bid} 对不上：这是旧包或别的提交的包，"
                 "重新构建后再发布（--skip-build 只许用当前 HEAD 的包）")
    print(f"包内构建号 {bid} 核对一致")


def build_apk(bid):
    # 不捕获输出：Gradle daemon 会占住管道导致捕获模式挂住。
    # 重构建过构建锁排队；锁不存在直接失败，不裸跑
    # （确需绕过显式 QINGLING_SKIP_BUILD_GUARD=1）。
    cmd = [find_flutter(), "build", "apk", "--release",
           "--target-platform", "android-arm64",
           f"--dart-define=BUILD_ID={bid}"]
    guard = pathlib.Path.home() / ".local/bin/build-guard.sh"
    if os.environ.get("QINGLING_SKIP_BUILD_GUARD") != "1":
        if not guard.exists():
            sys.exit(f"找不到构建锁 {guard}，拒绝裸跑重构建；"
                     "确需绕过设 QINGLING_SKIP_BUILD_GUARD=1")
        cmd = [str(guard), "qingling-release", "--"] + cmd
    print("+", " ".join(cmd))
    subprocess.run(cmd, cwd=ROOT, check=True)


def main():
    ap = argparse.ArgumentParser()
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true",
                      help="只打包校验（默认）")
    mode.add_argument("--publish", action="store_true", help="双平台发布")
    ap.add_argument("--skip-build", action="store_true", help="用已有 APK 校验")
    args = ap.parse_args()

    ver, code = version()
    if args.publish:
        check_publish_gate(ver)
    bid = build_id()
    print(f"版本 {ver}  versionCode {code}  构建 {bid}")

    changelog = json.loads((ROOT / "changelog.json").read_text())
    entry = next((v for v in changelog["versions"] if v["version"] == ver), None)
    if entry is None:
        sys.exit(f"changelog.json 没有 {ver} 条目，先写日志并经用户审核")
    print(f"更新日志 {ver}：{len(entry['notes'])} 条（发布前须经用户审核）")

    if not args.skip_build:
        build_apk(bid)
    apk = ROOT / "build/app/outputs/flutter-apk/app-release.apk"
    if not apk.exists():
        sys.exit(f"APK 不存在：{apk}")
    if args.skip_build:
        # 跳过构建也要证明这包就是当前 HEAD 构建的，
        # 否则可能把旧包/脏包当新版发出去。
        verify_apk_build_id(apk, bid)

    aapt = find_tool("aapt2")
    badging = run([aapt, "dump", "badging", str(apk)]).stdout
    m = re.search(r"versionCode='(\d+)' versionName='([^']+)'", badging)
    if not m or int(m.group(1)) != code or m.group(2) != ver:
        sys.exit(f"包内版本对不上：{m.groups() if m else '解析失败'}，期望 {code}/{ver}")
    print("包内版本号与 versionCode 核对一致")

    apksigner = find_tool("apksigner")
    certs = run([apksigner, "verify", "--print-certs", str(apk)]).stdout
    m = re.search(r"SHA-256 digest:\s*([0-9a-fA-F:]+)", certs)
    fp = (m.group(1).upper() if m else "")
    if ":" not in fp and len(fp) == 64:
        fp = ":".join(fp[i:i + 2] for i in range(0, 64, 2))
    if fp != EXPECTED_FINGERPRINT:
        sys.exit(f"签名指纹对不上：{fp}")
    print("正式签名指纹核对一致")

    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    name = f"QingLing-{ver}-arm64.apk"
    data = apk.read_bytes()
    sha = hashlib.sha256(data).hexdigest()
    (dist / name).write_bytes(data)
    (dist / f"{name}.sha256").write_text(f"{sha}  {name}\n")
    update = {"version": ver, "build": bid, "sha256": sha,
              "apkSizeBytes": len(data)}
    (dist / "update.json").write_text(
        json.dumps(update, ensure_ascii=False, indent=2) + "\n")
    print(f"资产 dist/{name}（{len(data)} 字节）")
    print(f"校验 dist/{name}.sha256  {sha}")
    print("元数据 dist/update.json")

    if not args.publish:
        print("dry-run 完成：未打 tag、未发布、未同步镜像")
        return

    # 以下为正式发布：用户点头后才跑，见 docs/RELEASE.md。
    # 发布闸已在开头查过（干净/main/远端/tag）。
    tag = f"v{ver}"
    notes = "\n".join(f"- {n}" for n in entry["notes"])
    run(["git", "tag", tag])
    run(["git", "push", "origin", "main", tag])
    assets = [str(dist / name), str(dist / f"{name}.sha256"),
              str(dist / "update.json")]
    run(["gh", "release", "create", tag, *assets,
         "--title", f"QingLing {ver}", "--notes", notes])
    print("GitHub Release 已发布，开始同步 Gitee 镜像…")
    # 串联镜像同步：失败必须明确报错（GitHub 已发、镜像没跟上
    # 是半发布状态），以非零退出让调用方看见，不假装全发好。
    r = subprocess.run(
        [sys.executable, str(ROOT / "tools/gitee_sync.py"), "--sync"],
        cwd=ROOT, text=True)
    if r.returncode != 0:
        sys.exit("Gitee 镜像同步失败：GitHub Release 已发布，"
                 "镜像 update.json/changelog.json 未更新，"
                 "修复后单独重跑 python3 tools/gitee_sync.py --sync")
    print("双平台发布完成：GitHub Release + Gitee 镜像已同步")


if __name__ == "__main__":
    main()
