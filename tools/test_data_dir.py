#!/usr/bin/env python3
"""清聆统一存放结构真机脚本测试（K60 Ultra / corot）。

覆盖：目录结构、旧回收站迁移（音频+旧格式记录）、.nomedia 不增殖、
回收站不被 MediaStore 音频库索引、启动无崩溃。测完清理自造文件并
恢复记录原样。

2026-12-25 改版：**绝不卸载重装**（会清授权与设置，且卸载后旧
.nomedia 属主变旧 uid、MediaStore 查不见，正是 .nomedia 增殖的
来源）。改为模拟覆盖升级：先在旧位置构造旧回收站，再 install -r
覆盖装当前 APK（保留授权与数据），启动触发迁移。迁移已改为每次
启动实查旧目录、不拿完成标记当闸门，所以无需重置标记即可重复跑。

与真实升级的差异：旧回收站文件由 shell 构造（属主 shell），真实
升级时是应用自己写的（属主应用 uid）。2026-12-25 实测 shell 造的
目录应用 list 直接 Permission denied（errno 13），迁移每轮失败——
那是构造方式的差异、不是真实升级路径。故构造后 chmod 777 模拟
「应用可读写的旧目录」，其余流程（覆盖装、启动迁移）与真实升级
一致；logcat 里 [song_dedup] trash migration 日志可佐证。
"""
import argparse, atexit, hashlib, json, math, struct, subprocess, sys, tempfile, time, wave
from pathlib import Path

PKG = "com.qingling.app"
ROOT = "/sdcard/Download/清聆"
SUBS = ["回收站", "备份", "清单"]
LEGACY = f"/sdcard/Android/data/{PKG}/files/trash"
results = []

def check(name, ok, detail=""):
    results.append((name, ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""), flush=True)
    return ok

class Adb:
    def __init__(self, serial):
        self.serial = serial
    def run(self, *args, timeout=60):
        r = subprocess.run(["adb", "-s", self.serial, *args],
                           capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout + r.stderr).strip()
    def shell(self, cmd, timeout=60):
        return self.run("shell", cmd, timeout=timeout)
    def exists(self, path):
        rc, out = self.shell(f"test -e '{path}' && echo YES || echo NO")
        return "YES" in out
    def ls(self, path):
        _, out = self.shell(f"ls -a '{path}' 2>/dev/null")
        return [l.strip() for l in out.splitlines() if l.strip() not in ("", ".", "..")]
    def pull(self, remote, local):
        rc, out = self.run("pull", remote, str(local))
        return rc == 0 and Path(local).exists()
    def push(self, local, remote):
        rc, out = self.run("push", str(local), remote)
        return rc == 0

def find_device(want):
    r = subprocess.run(["adb", "devices"], capture_output=True, text=True)
    serials = [l.split()[0] for l in r.stdout.splitlines()[1:]
               if len(l.split()) >= 2 and l.split()[1] == "device"]
    for s in serials:
        if want and s != want:
            continue
        a = Adb(s)
        _, model = a.shell("getprop ro.product.device")
        if model.strip() == "corot":
            return a
    return None

def make_wav(path):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(8000)
        frames = b"".join(struct.pack("<h", int(8000 * math.sin(2 * math.pi * 440 * i / 8000)))
                           for i in range(8000))
        w.writeframes(frames)

def launch(adb):
    adb.shell(f"am force-stop {PKG}")
    time.sleep(1)
    adb.shell("logcat -c")
    adb.shell(f"am start -n {PKG}/.MainActivity")
    time.sleep(5)
    _, pid = adb.shell(f"pidof {PKG}")
    _, log = adb.shell("logcat -d -t 500")
    fatal = [l for l in log.splitlines() if "FATAL EXCEPTION" in l and PKG in l]
    mig = [l.strip() for l in log.splitlines() if "trash migration" in l]
    for l in mig:
        print(f"  logcat: {l[-160:]}", flush=True)
    return pid.strip().isdigit(), fatal

def nomedia_counts(adb):
    return {sub: sum(1 for n in adb.ls(f"{ROOT}/{sub}")
                     if n == ".nomedia" or n.startswith(".nomedia ("))
            for sub in SUBS}

def stayon(adb, on):
    """真机测试防锁屏：开始开、结束关（atexit 保证异常退出也关）。
    2026-12-25 K60 HyperOS 实测 svc power stayon 被静默忽略、
    settings put 报 WRITE_SECURE_SETTINGS 拒绝，故开后必须回读
    验证，如实打印是否生效，不假装防住。"""
    adb.shell("svc power stayon usb" if on else "svc power stayon false")
    _, v = adb.shell("settings get global stay_on_while_plugged_in")
    eff = v.strip() not in ("", "0", "null")
    print(f"防锁屏 stayon {'usb' if on else 'false'}: "
          f"stay_on_while_plugged_in={v.strip()} "
          f"{'生效' if (eff if on else not eff) else '未生效(HyperOS 拒绝)'}",
          flush=True)
    return eff


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--serial", default="")
    ap.add_argument("--no-install", action="store_true",
                    help="跳过 install -r（已装好当前 APK 时用）")
    args = ap.parse_args()
    adb = find_device(args.serial)
    if not adb:
        print("FAIL  未找到 corot 设备"); return 1
    print(f"设备: {adb.serial} (corot)")
    stayon(adb, True)
    atexit.register(stayon, adb, False)
    _, perm = adb.shell(
        f"dumpsys package {PKG} | grep READ_MEDIA_AUDIO: ")
    print(f"权限状态: {perm.strip()}")
    ts = time.strftime("%Y%m%d%H%M%S")
    name = f"__QLTEST_{ts}__.wav"
    tmp = Path(tempfile.mkdtemp(prefix="qltest_"))
    wav = tmp / name
    make_wav(wav)
    sha = hashlib.sha256(wav.read_bytes()).hexdigest()
    size = wav.stat().st_size

    # 测试前快照（绝不删已有文件；记录原样备份、测完恢复）
    before_ls = adb.ls(f"{ROOT}/回收站")
    before_log = tmp / "trash_log.before.json"
    had_log = adb.pull(f"{ROOT}/回收站/trash_log.json", before_log)
    before_nomedia = nomedia_counts(adb)
    print(f"测试前回收站: {before_ls}  已有记录: {had_log}  .nomedia 计数: {before_nomedia}")
    if adb.exists(f"{LEGACY}/{name}"):
        print("FAIL  旧位置已有同名测试文件，拒绝覆盖"); return 1

    planted_log = False
    try:
        # 1. 目录结构
        for sub in SUBS:
            check(f"目录 {sub} 存在", adb.exists(f"{ROOT}/{sub}"))
            check(f"{sub}/.nomedia 存在", adb.exists(f"{ROOT}/{sub}/.nomedia"))

        # 2. 构造旧回收站（shell 造，差异见文件头）+ 覆盖装 + 启动
        adb.shell(f"am force-stop {PKG}")
        time.sleep(1)
        adb.shell(f"mkdir -p '{LEGACY}'")
        old_log = [{"originalPath": f"/sdcard/Music/{name}",
                    "trashPath": f"{LEGACY}/{name}",
                    "size": size, "name": name,
                    "time": "2026-12-25T12:00:00.000",
                    "batchId": "qltest"}]
        (tmp / "trash_log.json").write_text(json.dumps(old_log), encoding="utf-8")
        check("推送旧回收站音频", adb.push(wav, f"{LEGACY}/{name}"))
        # 旧记录只在新位置无记录时构造：已有记录时覆盖它会丢真实
        # 记录，宁可跳过记录构造、只验音频迁移与记录合并结果存在。
        if not had_log:
            planted_log = adb.push(tmp / "trash_log.json",
                                   f"{LEGACY}/trash_log.json")
            check("推送旧格式 trash_log.json", planted_log)
        else:
            print("新位置已有 trash_log.json，跳过旧记录构造（防丢真实记录）")

        # shell 造的目录应用列不了（Permission denied），chmod 777
        # 模拟真实升级时应用自有旧目录的可读写状态
        adb.shell(f"chmod 777 '{LEGACY}' '{LEGACY}/{name}'")
        if planted_log:
            adb.shell(f"chmod 777 '{LEGACY}/trash_log.json'")
        if not args.no_install:
            apk = (Path(__file__).resolve().parent.parent
                   / "build/app/outputs/flutter-apk/app-release.apk")
            rc, out = adb.run("install", "-r", str(apk), timeout=180)
            check("install -r 覆盖装（保留授权/数据）", "Success" in out,
                  out[:120])
            _, perm = adb.shell(
                f"dumpsys package {PKG} | grep READ_MEDIA_AUDIO: ")
            print(f"覆盖装后权限状态: {perm.strip()}")

        alive, fatal = launch(adb)
        check("应用启动进程存活", alive)
        check("启动无 FATAL", not fatal, "; ".join(fatal[:2]))

        migrated = f"{ROOT}/回收站/{name}"
        ok = False
        for _ in range(15):
            if adb.exists(migrated):
                ok = True; break
            time.sleep(2)
        check("迁移后文件出现在 Download/清聆/回收站", ok)
        if ok:
            pulled = tmp / "migrated.wav"
            if adb.pull(migrated, pulled):
                check("迁移文件哈希一致",
                      hashlib.sha256(pulled.read_bytes()).hexdigest() == sha)
            else:
                check("迁移文件哈希一致", False, "pull 失败")
        check("旧位置音频已清", not adb.exists(f"{LEGACY}/{name}"))
        if planted_log:
            check("旧位置记录已清", not adb.exists(f"{LEGACY}/trash_log.json"))

        new_log = tmp / "trash_log.after.json"
        if adb.pull(f"{ROOT}/回收站/trash_log.json", new_log):
            data = json.loads(new_log.read_text(encoding="utf-8"))
            recs = data.get("records", []) if isinstance(data, dict) else []
            mine = [r for r in recs if r.get("name") == name]
            check("新记录 version:1",
                  isinstance(data, dict) and data.get("version") == 1)
            if planted_log:
                check("新记录 trashPath 为纯文件名",
                      bool(mine) and mine[0].get("trashPath") == name,
                      str(mine[0].get("trashPath")) if mine else "无此记录")
        else:
            check("新记录 version:1", False, "pull trash_log.json 失败")
            if planted_log:
                check("新记录 trashPath 为纯文件名", False)

        # 3. .nomedia 不增殖：再启动一次，计数不得增加
        alive, fatal = launch(adb)
        check("二次启动进程存活且无 FATAL", alive and not fatal)
        after_nomedia = nomedia_counts(adb)
        check(".nomedia 不增殖（两次启动计数不增）",
              all(after_nomedia[s] <= before_nomedia[s] for s in SUBS),
              f"前={before_nomedia} 后={after_nomedia}")

        # 4. MediaStore 音频库未索引回收站测试文件
        _, q = adb.shell(
            "content query --uri content://media/external/audio/media "
            f"--projection _id:_display_name --where \"_display_name LIKE '%QLTEST%'\"")
        check("MediaStore 音频库无回收站测试文件", "QLTEST" not in q, q[:120])
    finally:
        # 5. 清理：只删自造带标记文件，记录恢复原样
        adb.shell(f"am force-stop {PKG}")
        time.sleep(1)
        adb.shell(f"rm -f '{ROOT}/回收站/{name}' '{LEGACY}/{name}'")
        # 迁移被改名的自造变体一并清（只认带标记名）
        for n in adb.ls(f"{ROOT}/回收站"):
            if name in n:
                adb.shell(f"rm -f '{ROOT}/回收站/{n}'")
        if planted_log:
            adb.shell(f"rm -f '{LEGACY}/trash_log.json'")
        if had_log:
            adb.push(before_log, f"{ROOT}/回收站/trash_log.json")
        else:
            adb.shell(f"rm -f '{ROOT}/回收站/trash_log.json'")
        leftovers = [p for p in [f"{ROOT}/回收站/{name}", f"{LEGACY}/{name}"]
                     if adb.exists(p)]
        leftovers += [f"{ROOT}/回收站/{n}" for n in adb.ls(f"{ROOT}/回收站")
                      if name in n]
        if planted_log and adb.exists(f"{LEGACY}/trash_log.json"):
            leftovers.append(f"{LEGACY}/trash_log.json")
        log_now = adb.exists(f"{ROOT}/回收站/trash_log.json")
        check("清理恢复测试前状态", not leftovers and log_now == had_log,
              f"残留={leftovers} 记录文件存在={log_now}(原={had_log})")
        # 旧 trash 目录是脚本造的，空了就 rmdir 恢复原状（非空自动失败、不误删）
        adb.shell(f"rmdir '{LEGACY}' 2>/dev/null; true")
        alive, fatal = launch(adb)
        check("清理后应用启动正常（留在前台）", alive and not fatal)

    passed = sum(1 for _, ok in results if ok)
    print(f"\n汇总: {passed}/{len(results)} PASS")
    return 0 if passed == len(results) else 1

if __name__ == "__main__":
    sys.exit(main())
