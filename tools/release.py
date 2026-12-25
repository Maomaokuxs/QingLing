#!/usr/bin/env python3
"""清聆发布脚本：打包、核对版本与签名、生成校验文件与 update.json。

默认 dry-run：只打包校验到 dist/，不发布。
--publish：用户点头后双平台发布（GitHub + Gitee Release 三件套，
并同步 Gitee 镜像 update.json/changelog.json）。发布前先读 docs/RELEASE.md。
"""
import argparse
import hashlib
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXPECTED_FINGERPRINT = (
    "18:86:10:EF:57:6C:94:0D:FD:76:14:1D:71:1C:6E:E1:"
    "46:44:F3:A3:95:B9:F0:4C:9A:D9:E6:30:50:D4:42:6E"
)


def run(cmd, **kw):
    print("+", " ".join(cmd))
    return subprocess.run(cmd, cwd=ROOT, check=True, text=True,
                          capture_output=True, **kw)


def version():
    text = (ROOT / "pubspec.yaml").read_text()
    m = re.search(r"^version:\s*(\d+)\.(\d+)\.(\d+)\s*$", text, re.M)
    if not m:
        sys.exit("pubspec.yaml 版本号不是 X.Y.Z 格式")
    major, minor, patch = (int(x) for x in m.groups())
    return f"{major}.{minor}.{patch}", major * 1000000 + minor * 10000 + patch * 100


def build_id():
    out = run(["git", "rev-parse", "--short", "HEAD"]).stdout.strip()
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="只打包校验（默认）")
    ap.add_argument("--publish", action="store_true", help="双平台发布")
    ap.add_argument("--skip-build", action="store_true", help="用已有 APK 校验")
    args = ap.parse_args()

    ver, code = version()
    bid = build_id()
    print(f"版本 {ver}  versionCode {code}  构建 {bid}")

    changelog = json.loads((ROOT / "changelog.json").read_text())
    entry = next((v for v in changelog["versions"] if v["version"] == ver), None)
    if entry is None:
        sys.exit(f"changelog.json 没有 {ver} 条目，先写日志并经用户审核")
    print(f"更新日志 {ver}：{len(entry['notes'])} 条（发布前须经用户审核）")

    if not args.skip_build:
        # 不捕获输出：Gradle daemon 会占住管道导致捕获模式挂住
        print("+ flutter build apk --release --target-platform android-arm64")
        subprocess.run(["flutter", "build", "apk", "--release",
                        "--target-platform", "android-arm64",
                        f"--dart-define=BUILD_ID={bid}"],
                       cwd=ROOT, check=True)
    apk = ROOT / "build/app/outputs/flutter-apk/app-release.apk"
    if not apk.exists():
        sys.exit(f"APK 不存在：{apk}")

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

    # 以下为正式发布：用户点头后才跑，见 docs/RELEASE.md
    tag = f"v{ver}"
    notes = "\n".join(f"- {n}" for n in entry["notes"])
    run(["git", "tag", tag])
    run(["git", "push", "origin", "main", tag])
    assets = [str(dist / name), str(dist / f"{name}.sha256"),
              str(dist / "update.json")]
    run(["gh", "release", "create", tag, *assets,
         "--title", f"QingLing {ver}", "--notes", notes])
    print("GitHub Release 已发布；Gitee 同步走 tools/gitee_sync.py")


if __name__ == "__main__":
    main()
