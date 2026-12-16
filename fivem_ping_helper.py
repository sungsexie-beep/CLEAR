#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
FiveM Ping Helper (UI v2 — dark card style)
Created by Sung Bxnyayaa
-----------------
เครื่องมือสำหรับผู้เล่น FiveM:
  1) ปรับแต่ง (การ์ด + สวิตช์ → กด Apply) : DNS, Nagle, Power plan, Game Mode, บริการ Windows,
                                             priority ของ FiveM, ล้างแคช FiveM อย่างปลอดภัย
  2) มอนิเตอร์ปิง : ping / jitter / packet loss / traceroute + กราฟสด
  3) จัดการโปรเซส  : ปิดโปรแกรมที่กิน RAM
ทุกการเปลี่ยนแปลงถูกสำรองไว้ และกด "Restore" ได้

ต้องการ: Windows + Python 3.8+  (ไม่ต้องติดตั้งไลบรารีเพิ่ม)
บางฟังก์ชัน (DNS / registry) ต้องรันแบบ Administrator
"""

import getpass
import hashlib
import json
import os
import platform
import queue
import re
import shutil
import statistics
import subprocess
import sys
import threading
import time
import tkinter as tk
import urllib.request
from collections import deque
from urllib.parse import urlparse
import tkinter.font as tkfont
from tkinter import messagebox, ttk

CREDIT = "Created by Sung Bxnyayaa"
APP_VERSION = "2.0.0"
# ใส่ลิงก์ latest.json ของคุณ (HTTPS) เช่น GitHub raw:
#   https://raw.githubusercontent.com/<ผู้ใช้>/<repo>/main/latest.json
# ปล่อยว่าง = ปิดระบบอัปเดต  (สร้าง latest.json ด้วย make_release.py)
UPDATE_MANIFEST_URL = ""
IS_WINDOWS = platform.system() == "Windows"
APP_DIR = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "FiveMPingHelper")
BACKUP_FILE = os.path.join(APP_DIR, "backup.json")
CREATE_NO_WINDOW = 0x08000000 if IS_WINDOWS else 0


# ----------------------------------------------------------------------------
# ฟังก์ชันช่วยเหลือ
# ----------------------------------------------------------------------------
def run_cmd(args, timeout=30):
    """รันคำสั่งแล้วคืน (returncode, output) โดยไม่เปิดหน้าต่างดำ"""
    try:
        p = subprocess.run(
            args,
            capture_output=True,
            text=True,
            timeout=timeout,
            creationflags=CREATE_NO_WINDOW,
            errors="replace",
        )
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as e:  # noqa: BLE001
        return -1, str(e)


def powershell(script, timeout=30):
    return run_cmd(["powershell", "-NoProfile", "-NonInteractive", "-Command", script], timeout)


def is_admin():
    if not IS_WINDOWS:
        return os.geteuid() == 0 if hasattr(os, "geteuid") else False
    try:
        import ctypes
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    except Exception:  # noqa: BLE001
        return False


def relaunch_as_admin():
    import ctypes
    params = " ".join(f'"{a}"' for a in sys.argv)
    ctypes.windll.shell32.ShellExecuteW(None, "runas", sys.executable, params, None, 1)


_TIME_RE = re.compile(r"(?:time|เวลา)\s*([=<])\s*(\d+(?:\.\d+)?)\s*ms", re.IGNORECASE)
_FALLBACK_RE = re.compile(r"([=<])\s*(\d+(?:\.\d+)?)\s*ms")


def parse_ping_ms(output):
    """ดึงค่า ms จากผลลัพธ์ ping 1 ครั้ง; คืน None ถ้าไม่ตอบกลับ"""
    m = _TIME_RE.search(output) or _FALLBACK_RE.search(output)
    if not m:
        return None
    val = float(m.group(2))
    if m.group(1) == "<":  # "time<1ms"
        val = max(val - 0.5, 0.5)
    return val


def ping_once(host, timeout_ms=1000):
    if IS_WINDOWS:
        args = ["ping", "-n", "1", "-w", str(timeout_ms), host]
    else:
        args = ["ping", "-c", "1", "-W", str(max(1, timeout_ms // 1000)), host]
    code, out = run_cmd(args, timeout=timeout_ms / 1000 + 3)
    if code != 0 and "ttl" not in out.lower():
        return None
    # ตัดกรณี "Destination host unreachable" ที่บาง locale ยังขึ้น TTL
    if "unreachable" in out.lower() and "time" not in out.lower():
        return None
    return parse_ping_ms(out)


def calc_stats(samples):
    """samples: list ของ ms หรือ None (None = แพ็กเก็ตหาย)"""
    total = len(samples)
    ok = [s for s in samples if s is not None]
    if total == 0:
        return {}
    res = {
        "sent": total,
        "lost": total - len(ok),
        "loss_pct": (total - len(ok)) * 100.0 / total,
    }
    if ok:
        diffs = [abs(ok[i] - ok[i - 1]) for i in range(1, len(ok))]
        res.update(
            min=min(ok),
            max=max(ok),
            avg=statistics.fmean(ok),
            jitter=statistics.fmean(diffs) if diffs else 0.0,
        )
    return res


# ----------------------------------------------------------------------------
# ระบบสำรอง/ย้อนการตั้งค่า
# ----------------------------------------------------------------------------
def load_backup():
    try:
        with open(BACKUP_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:  # noqa: BLE001
        return {}


def save_backup(data):
    os.makedirs(APP_DIR, exist_ok=True)
    with open(BACKUP_FILE, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)


# ----------------------------------------------------------------------------
# ตัวปรับแต่งระบบ (ทุกฟังก์ชันคืนข้อความสรุปผล)
# ----------------------------------------------------------------------------
TCP_IFACES_KEY = r"SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces"


def opt_flush_dns():
    code, out = run_cmd(["ipconfig", "/flushdns"])
    return "ล้าง DNS cache สำเร็จ" if code == 0 else f"ล้าง DNS ไม่สำเร็จ: {out.strip()}"


def list_adapters():
    code, out = powershell(
        "Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | "
        "Select-Object -ExpandProperty Name"
    )
    names = [l.strip() for l in out.splitlines() if l.strip()] if code == 0 else []
    return names


def opt_set_dns(adapter, primary="1.1.1.1", secondary="8.8.8.8"):
    if not adapter:
        return "ไม่พบอะแดปเตอร์เครือข่ายที่ใช้งานอยู่"
    bk = load_backup()
    if "dns" not in bk:
        # จำไว้ว่าเดิมเป็น DHCP หรือค่าที่ตั้งเอง
        code, out = powershell(
            f"(Get-DnsClientServerAddress -InterfaceAlias '{adapter}' -AddressFamily IPv4)"
            ".ServerAddresses -join ','"
        )
        bk["dns"] = {"adapter": adapter, "old": out.strip() if code == 0 else ""}
        save_backup(bk)
    c1, o1 = run_cmd(["netsh", "interface", "ip", "set", "dns", f"name={adapter}", "static", primary])
    c2, o2 = run_cmd(["netsh", "interface", "ip", "add", "dns", f"name={adapter}", secondary, "index=2"])
    if c1 == 0:
        return f"ตั้ง DNS เป็น {primary} / {secondary} บน '{adapter}' แล้ว"
    return f"ตั้ง DNS ไม่สำเร็จ (ต้องรันแบบ Administrator?): {o1.strip()}"


def opt_tcp_nodelay():
    """ตั้ง TcpAckFrequency=1 และ TCPNoDelay=1 ในอินเทอร์เฟซที่มี IP"""
    if not IS_WINDOWS:
        return "ฟังก์ชันนี้ใช้ได้เฉพาะ Windows"
    import winreg

    bk = load_backup()
    saved = bk.setdefault("tcp", {})
    changed = 0
    try:
        root = winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, TCP_IFACES_KEY)
    except OSError as e:
        return f"เปิด registry ไม่ได้: {e}"
    i = 0
    while True:
        try:
            guid = winreg.EnumKey(root, i)
        except OSError:
            break
        i += 1
        try:
            with winreg.OpenKey(root, guid, 0, winreg.KEY_READ | winreg.KEY_SET_VALUE) as k:
                has_ip = False
                for name in ("DhcpIPAddress", "IPAddress"):
                    try:
                        v, _ = winreg.QueryValueEx(k, name)
                        if v and v not in ("0.0.0.0", [""], [], ""):
                            has_ip = True
                    except OSError:
                        pass
                if not has_ip:
                    continue
                if guid not in saved:
                    old = {}
                    for name in ("TcpAckFrequency", "TCPNoDelay"):
                        try:
                            old[name] = winreg.QueryValueEx(k, name)[0]
                        except OSError:
                            old[name] = None  # ไม่เคยมีค่านี้
                    saved[guid] = old
                winreg.SetValueEx(k, "TcpAckFrequency", 0, winreg.REG_DWORD, 1)
                winreg.SetValueEx(k, "TCPNoDelay", 0, winreg.REG_DWORD, 1)
                changed += 1
        except PermissionError:
            return "ไม่มีสิทธิ์แก้ registry — กรุณารันโปรแกรมแบบ Administrator"
        except OSError:
            continue
    save_backup(bk)
    if changed:
        return f"ปิด Nagle (TcpAckFrequency/TCPNoDelay) แล้ว {changed} อินเทอร์เฟซ — แนะนำให้รีสตาร์ทเครื่อง"
    return "ไม่พบอินเทอร์เฟซที่มี IP ให้แก้ไข"


def opt_fivem_priority():
    code, out = powershell(
        "$p = Get-Process | Where-Object { $_.Name -like 'FiveM*' -or $_.Name -like 'GTAProcess*' };"
        "if(-not $p){ 'NONE' } else { $p | ForEach-Object { $_.PriorityClass = 'High'; $_.Name } }"
    )
    if "NONE" in out:
        return "ไม่พบโปรเซส FiveM ที่กำลังรัน — เปิดเกมก่อนแล้วกดอีกครั้ง"
    if code != 0:
        return f"ตั้ง priority ไม่สำเร็จ: {out.strip()}"
    names = sorted(set(l.strip() for l in out.splitlines() if l.strip()))
    return "ตั้ง priority = High ให้: " + ", ".join(names) + " (มีผลจนกว่าจะปิดเกม)"


def fivem_data_dir():
    return os.path.join(os.environ.get("LOCALAPPDATA", ""), "FiveM", "FiveM.app", "data")


def fivem_running():
    """True ถ้ามีโปรเซส FiveM / GTA กำลังรันอยู่"""
    _, out = powershell(
        "Get-Process | Where-Object { $_.Name -like 'FiveM*' -or $_.Name -like 'GTAProcess*' } | "
        "Select-Object -ExpandProperty Name"
    )
    return bool(out.strip())


def _path_size(p):
    if os.path.isfile(p):
        try:
            return os.path.getsize(p)
        except OSError:
            return 0
    total = 0
    for root, _, files in os.walk(p):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


def _is_safe_target(p):
    """อนุญาตลบเฉพาะในโฟลเดอร์ data ของ FiveM และห้ามแตะ 'game' (ไฟล์หลักของ GTA V ขนาดหลาย GB)"""
    base = os.path.realpath(fivem_data_dir())
    real = os.path.realpath(p)
    if not base or not real.startswith(base + os.sep):
        return False
    parts = [x.lower() for x in os.path.relpath(real, base).split(os.sep)]
    return "game" not in parts


def _clear_targets(targets):
    freed, found = 0, False
    for p in targets:
        if not os.path.exists(p) or not _is_safe_target(p):
            continue
        found = True
        freed += _path_size(p)
        if os.path.isdir(p):
            shutil.rmtree(p, ignore_errors=True)
        else:
            try:
                os.remove(p)
            except OSError:
                pass
    return found, freed


def opt_clear_client_cache():
    """ล้างแคชฝั่งไคลเอนต์: browser / subprocess / nui-storage (ไม่แตะ cache/game)"""
    if fivem_running():
        return "กรุณาปิด FiveM ก่อนล้างแคช"
    d = fivem_data_dir()
    found, freed = _clear_targets([
        os.path.join(d, "cache", "browser"),
        os.path.join(d, "cache", "subprocess"),
        os.path.join(d, "nui-storage"),
    ])
    if not found:
        return "ไม่พบแคชไคลเอนต์ให้ล้าง (สะอาดอยู่แล้ว หรือยังไม่เคยเปิดเกม)"
    return f"ล้างแคชไคลเอนต์แล้ว (~{freed / 1024 / 1024:.0f} MB)"


def opt_clear_server_cache():
    """ล้างแคชของเซิร์ฟเวอร์: server-cache (ยกเว้น game) + server-cache-priv"""
    if fivem_running():
        return "กรุณาปิด FiveM ก่อนล้างแคช"
    d = fivem_data_dir()
    targets = [os.path.join(d, "server-cache-priv")]
    sc = os.path.join(d, "server-cache")
    if os.path.isdir(sc):
        targets += [os.path.join(sc, n) for n in os.listdir(sc) if n.lower() != "game"]
    found, freed = _clear_targets(targets)
    if not found:
        return "ไม่พบแคชเซิร์ฟเวอร์ให้ล้าง"
    return f"ล้างแคชเซิร์ฟเวอร์แล้ว (~{freed / 1024 / 1024:.0f} MB) — เข้าเซิร์ฟครั้งแรกหลังล้างจะโหลดนานขึ้น"


def opt_clear_fivem_cache():
    """ล้างทั้งสองแบบ (เก็บชื่อเดิมไว้เผื่อโค้ดอื่นเรียกใช้)"""
    return opt_clear_client_cache() + " | " + opt_clear_server_cache()



def opt_revert(only=None):
    msgs = []
    bk = load_backup()
    if not bk:
        return "ไม่มีข้อมูลสำรองให้ย้อนการตั้งค่า"
    if "tcp" in bk and IS_WINDOWS and only in (None, "tcp"):
        import winreg

        n = 0
        for guid, old in bk["tcp"].items():
            try:
                with winreg.OpenKey(
                    winreg.HKEY_LOCAL_MACHINE, f"{TCP_IFACES_KEY}\\{guid}", 0,
                    winreg.KEY_SET_VALUE,
                ) as k:
                    for name, val in old.items():
                        if val is None:
                            try:
                                winreg.DeleteValue(k, name)
                            except OSError:
                                pass
                        else:
                            winreg.SetValueEx(k, name, 0, winreg.REG_DWORD, int(val))
                    n += 1
            except OSError:
                pass
        msgs.append(f"ย้อนค่า TCP ({n} อินเทอร์เฟซ)")
        bk.pop("tcp", None)
    if "dns" in bk and only in (None, "dns"):
        adapter = bk["dns"]["adapter"]
        c, _ = run_cmd(["netsh", "interface", "ip", "set", "dns", f"name={adapter}", "dhcp"])
        msgs.append("ย้อน DNS เป็นอัตโนมัติ (DHCP)" if c == 0 else "ย้อน DNS ไม่สำเร็จ")
        bk.pop("dns", None)
    save_backup(bk)
    return " / ".join(msgs) if msgs else "ไม่มีอะไรให้ย้อน"


def opt_revert_all():
    parts = [r for r in (opt_revert(), winperf_revert_all()) if r and not r.startswith("ไม่มี")]
    return " / ".join(parts) if parts else "ไม่มีอะไรให้ย้อน"


def opt_revert_tcp():
    return opt_revert("tcp")


def opt_revert_dns(adapter=None):
    bk = load_backup()
    target = bk.get("dns", {}).get("adapter") or adapter
    if not target:
        return "ไม่ทราบอะแดปเตอร์ที่ต้องย้อน DNS"
    c, o = run_cmd(["netsh", "interface", "ip", "set", "dns", f"name={target}", "dhcp"])
    if c != 0:
        return f"ย้อน DNS ไม่สำเร็จ (ต้องรันแบบ Administrator?): {o.strip()}"
    bk.pop("dns", None)
    save_backup(bk)
    return f"ย้อน DNS ของ '{target}' เป็นอัตโนมัติ (DHCP) แล้ว"


def opt_fivem_priority_normal():
    code, out = powershell(
        "$p = Get-Process | Where-Object { $_.Name -like 'FiveM*' -or $_.Name -like 'GTAProcess*' };"
        "if(-not $p){ 'NONE' } else { $p | ForEach-Object { $_.PriorityClass = 'Normal'; $_.Name } }"
    )
    if "NONE" in out:
        return "ไม่พบโปรเซส FiveM ที่กำลังรัน"
    if code != 0:
        return f"ตั้ง priority ไม่สำเร็จ: {out.strip()}"
    return "ตั้ง priority ของ FiveM กลับเป็น Normal แล้ว"


# ----------------------------------------------------------------------------
# อ่านสถานะปัจจุบัน (ใช้กับแดชบอร์ด realtime — อ่านอย่างเดียว ไม่แก้ค่าใด ๆ)
# ----------------------------------------------------------------------------
def get_tcp_status():
    """คืน 'on' / 'partial' / 'off' หรือ None ถ้าอ่านไม่ได้"""
    if not IS_WINDOWS:
        return None
    import winreg

    try:
        root = winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, TCP_IFACES_KEY)
    except OSError:
        return None
    states = []
    i = 0
    while True:
        try:
            guid = winreg.EnumKey(root, i)
        except OSError:
            break
        i += 1
        try:
            with winreg.OpenKey(root, guid) as k:
                has_ip = False
                for name in ("DhcpIPAddress", "IPAddress"):
                    try:
                        v, _ = winreg.QueryValueEx(k, name)
                    except OSError:
                        continue
                    vals = v if isinstance(v, list) else [v]
                    if any(x and x != "0.0.0.0" for x in vals):
                        has_ip = True
                if not has_ip:
                    continue
                ok = True
                for name in ("TcpAckFrequency", "TCPNoDelay"):
                    try:
                        ok = ok and winreg.QueryValueEx(k, name)[0] == 1
                    except OSError:
                        ok = False
                states.append(ok)
        except OSError:
            continue
    if not states:
        return None
    if all(states):
        return "on"
    return "partial" if any(states) else "off"


def gather_status(adapter):
    """เก็บสถานะทั้งหมดในครั้งเดียว (เรียกจากเธรดพื้นหลัง)"""
    if not IS_WINDOWS:
        return {"unsupported": True}
    safe = (adapter or "").replace("'", "''")
    if safe:
        dns_cmd = (
            f"$d = @(Get-DnsClientServerAddress -InterfaceAlias '{safe}' -AddressFamily IPv4 "
            "-ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddresses });"
        )
    else:
        dns_cmd = "$d = @();"
    script = (
        "$p = @(Get-Process | Where-Object { $_.Name -like 'FiveM*' -or $_.Name -like 'GTAProcess*' } | "
        "ForEach-Object { [pscustomobject]@{Name=$_.Name;Id=$_.Id;Priority=[string]$_.PriorityClass;"
        "MemMB=[int]($_.WorkingSet64/1MB)} });"
        + dns_cmd
        + "ConvertTo-Json -Compress -Depth 4 -InputObject ([pscustomobject]@{procs=$p;dns=$d})"
    )
    st = {"tcp": get_tcp_status(), "procs": [], "dns": []}
    code, out = powershell(script, timeout=20)
    if code == 0:
        try:
            data = json.loads(out.strip())
            procs = data.get("procs") or []
            dns = data.get("dns") or []
            st["procs"] = [procs] if isinstance(procs, dict) else procs
            st["dns"] = [dns] if isinstance(dns, str) else dns
        except (ValueError, AttributeError):
            st["error"] = "อ่านสถานะจาก PowerShell ไม่ได้"
    else:
        st["error"] = out.strip()[:200]
    return st


# ----------------------------------------------------------------------------
# เพิ่มประสิทธิภาพ Windows สำหรับเล่นเกม
# ทุกรายการสำรองค่าเดิมไว้ใน backup.json และย้อนกลับได้ — ไม่แตะ Windows Update/Defender/Firewall
# ----------------------------------------------------------------------------
POWER_HIGH_GUID = "8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c"
POWER_ULTIMATE_GUID = "e9a42b02-d5df-448d-aa00-03f14749eb61"
GUID_RE = re.compile(r"([0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})")
MM_PROFILE = r"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"
SVC_KEY = r"SYSTEM\CurrentControlSet\Services"

# แต่ละรายการ: (hive, path, ชื่อค่า, ชนิด, ค่าที่ตั้ง)
WIN_TWEAKS = [
    {
        "id": "gamemode",
        "title": "เปิด Game Mode",
        "desc": "ให้ Windows ให้ความสำคัญกับเกม และกันการอัปเดตไดรเวอร์แทรกระหว่างเล่น",
        "reg": [
            ("HKCU", r"Software\Microsoft\GameBar", "AutoGameModeEnabled", "dword", 1),
            ("HKCU", r"Software\Microsoft\GameBar", "AllowAutoGameMode", "dword", 1),
        ],
    },
    {
        "id": "gamedvr",
        "title": "ปิด Game DVR / อัดคลิปเบื้องหลัง",
        "desc": "หยุด Xbox Game Bar แอบอัดภาพเกม ช่วยลาก FPS ตก",
        "reg": [
            ("HKCU", r"System\GameConfigStore", "GameDVR_Enabled", "dword", 0),
            ("HKCU", r"Software\Microsoft\Windows\CurrentVersion\GameDVR", "AppCaptureEnabled", "dword", 0),
        ],
    },
    {
        "id": "transparency",
        "title": "ปิดเอฟเฟกต์โปร่งใสของ Windows",
        "desc": "ลดภาระ GPU/RAM เล็กน้อย",
        "reg": [
            ("HKCU", r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", "dword", 0),
        ],
    },
    {
        "id": "mmcss",
        "title": "ปรับ Multimedia scheduler สำหรับเกม",
        "desc": "ลดการ throttle เครือข่าย และให้ CPU/GPU กับเกมมากขึ้น (ต้อง Admin, มีผลหลังรีสตาร์ท)",
        "reg": [
            ("HKLM", MM_PROFILE, "NetworkThrottlingIndex", "dword", 0xFFFFFFFF),
            ("HKLM", MM_PROFILE, "SystemResponsiveness", "dword", 0),
            ("HKLM", MM_PROFILE + r"\Tasks\Games", "GPU Priority", "dword", 8),
            ("HKLM", MM_PROFILE + r"\Tasks\Games", "Priority", "dword", 6),
            ("HKLM", MM_PROFILE + r"\Tasks\Games", "Scheduling Category", "sz", "High"),
            ("HKLM", MM_PROFILE + r"\Tasks\Games", "SFIO Priority", "sz", "High"),
        ],
    },
]

# (ชื่อบริการ, ชื่อที่แสดง, คำอธิบาย, เลือกไว้ตั้งต้น)
WIN_SERVICES = [
    ("DiagTrack", "Connected User Experiences and Telemetry", "ส่งข้อมูลวินิจฉัยให้ Microsoft", True),
    ("dmwappushservice", "WAP Push Message Routing", "ส่วนเสริมของ telemetry", True),
    ("MapsBroker", "Downloaded Maps Manager", "ดาวน์โหลดแผนที่ออฟไลน์ (ส่วนใหญ่ไม่ได้ใช้)", True),
    ("Fax", "Fax", "บริการแฟกซ์ (แทบไม่มีใครใช้)", True),
    ("WerSvc", "Windows Error Reporting", "ส่งรายงานข้อผิดพลาดให้ Microsoft", True),
    ("SysMain", "SysMain (Superfetch)", "ปิดได้ถ้าใช้ SSD — ถ้าใช้ HDD ไม่แนะนำให้ปิด", False),
    ("WSearch", "Windows Search", "ปิดแล้วการค้นหาไฟล์ใน Start จะช้าลง", False),
    ("XblAuthManager", "Xbox Live Auth Manager", "ใช้เฉพาะ Xbox app / Game Pass", False),
    ("XblGameSave", "Xbox Live Game Save", "ใช้เฉพาะ Xbox app / Game Pass", False),
    ("XboxNetApiSvc", "Xbox Live Networking Service", "ใช้เฉพาะ Xbox app / Game Pass", False),
]

SVC_TEXT = {
    "auto": "อัตโนมัติ",
    "delayed-auto": "อัตโนมัติ (หน่วง)",
    "demand": "แมนนวล",
    "disabled": "ปิดอยู่ ✔",
    None: "ไม่พบบริการ",
}


# ---- registry helpers ----
def _reg_open(hive, path, write=False):
    import winreg

    root = winreg.HKEY_CURRENT_USER if hive == "HKCU" else winreg.HKEY_LOCAL_MACHINE
    access = winreg.KEY_READ | winreg.KEY_WOW64_64KEY  # กัน Python 32-bit โดน redirect
    if write:
        access |= winreg.KEY_SET_VALUE
        return winreg.CreateKeyEx(root, path, 0, access)
    return winreg.OpenKey(root, path, 0, access)


def _reg_read(hive, path, name):
    """คืน (value, type) หรือ None"""
    import winreg

    try:
        with _reg_open(hive, path) as k:
            return winreg.QueryValueEx(k, name)
    except OSError:
        return None


def tweak_status(t):
    states = []
    for hive, path, name, kind, want in t["reg"]:
        cur = _reg_read(hive, path, name)
        states.append(cur is not None and cur[0] == want)
    if all(states):
        return "on"
    return "partial" if any(states) else "off"


def tweak_apply(t):
    import winreg

    bk = load_backup()
    regbk = bk.setdefault("winperf", {}).setdefault("reg", {})
    if t["id"] not in regbk:  # เก็บค่าเดิมครั้งแรกครั้งเดียว ไม่ทับด้วยค่าที่แก้แล้ว
        saved = []
        for hive, path, name, kind, want in t["reg"]:
            cur = _reg_read(hive, path, name)
            saved.append({
                "hive": hive, "path": path, "name": name,
                "old": None if cur is None else cur[0],
                "type": None if cur is None else cur[1],
            })
        regbk[t["id"]] = saved
        save_backup(bk)
    try:
        for hive, path, name, kind, want in t["reg"]:
            with _reg_open(hive, path, write=True) as k:
                winreg.SetValueEx(k, name, 0, winreg.REG_DWORD if kind == "dword" else winreg.REG_SZ, want)
    except PermissionError:
        return f"'{t['title']}': ไม่มีสิทธิ์ — กรุณารันโปรแกรมแบบ Administrator"
    except OSError as e:
        return f"'{t['title']}': ผิดพลาด {e}"
    return f"เปิด '{t['title']}' แล้ว"


def tweak_revert(t):
    import winreg

    bk = load_backup()
    saved = bk.get("winperf", {}).get("reg", {}).get(t["id"])
    if saved is None:
        return f"'{t['title']}': เปิดอยู่แต่เดิม (ไม่ได้ตั้งโดยโปรแกรมนี้) จึงไม่มีอะไรให้ย้อน"
    try:
        for s in saved:
            with _reg_open(s["hive"], s["path"], write=True) as k:
                if s["old"] is None:
                    try:
                        winreg.DeleteValue(k, s["name"])
                    except OSError:
                        pass
                else:
                    winreg.SetValueEx(k, s["name"], 0, s["type"], s["old"])
    except PermissionError:
        return f"'{t['title']}': ไม่มีสิทธิ์ — กรุณารันโปรแกรมแบบ Administrator"
    except OSError as e:
        return f"'{t['title']}': ผิดพลาด {e}"
    bk["winperf"]["reg"].pop(t["id"], None)
    save_backup(bk)
    return f"ย้อน '{t['title']}' แล้ว"


# ---- services ----
def svc_get_start(name):
    """คืน 'auto' / 'delayed-auto' / 'demand' / 'disabled' หรือ None (ไม่พบ / เป็นบริการระดับ boot)"""
    if not IS_WINDOWS:
        return None
    import winreg

    try:
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, f"{SVC_KEY}\\{name}") as k:
            start = winreg.QueryValueEx(k, "Start")[0]
            try:
                delayed = winreg.QueryValueEx(k, "DelayedAutostart")[0] == 1
            except OSError:
                delayed = False
    except OSError:
        return None
    if start == 2:
        return "delayed-auto" if delayed else "auto"
    if start == 3:
        return "demand"
    if start == 4:
        return "disabled"
    return None


def svc_disable(names):
    bk = load_backup()
    store = bk.setdefault("winperf", {}).setdefault("svc", {})
    done, skipped, failed = [], [], []
    for n in names:
        cur = svc_get_start(n)
        if cur is None or cur == "disabled":
            skipped.append(n)
            continue
        added = n not in store
        store.setdefault(n, cur)  # จำค่าเดิมครั้งแรกเท่านั้น
        c, _ = run_cmd(["sc", "config", n, "start=", "disabled"])
        if c != 0:
            failed.append(n)
            if added:
                store.pop(n, None)
            continue
        run_cmd(["sc", "stop", n])
        done.append(n)
    save_backup(bk)
    msg = []
    if done:
        msg.append("ปิดบริการแล้ว: " + ", ".join(done))
    if skipped:
        msg.append("ข้าม (ไม่พบ/ปิดอยู่แล้ว): " + ", ".join(skipped))
    if failed:
        msg.append("ไม่สำเร็จ (ต้องรันแบบ Administrator?): " + ", ".join(failed))
    return " | ".join(msg) if msg else "ไม่ได้เลือกบริการ"


def svc_restore(names=None):
    """คืนค่าบริการที่เคยปิดไว้ (names=None คือทั้งหมด)"""
    bk = load_backup()
    store = bk.get("winperf", {}).get("svc", {})
    items = list(store.items()) if names is None else [(n, store[n]) for n in names if n in store]
    if not items:
        return "ไม่มีบริการที่เคยปิดไว้ให้คืนค่า"
    restored, failed = [], []
    for n, orig in items:
        c, _ = run_cmd(["sc", "config", n, "start=", orig])
        if c == 0:
            if orig in ("auto", "delayed-auto"):
                run_cmd(["sc", "start", n])
            store.pop(n, None)
            restored.append(n)
        else:
            failed.append(n)
    save_backup(bk)
    msg = []
    if restored:
        msg.append("คืนค่าบริการแล้ว: " + ", ".join(restored))
    if failed:
        msg.append("ไม่สำเร็จ (ต้องรันแบบ Administrator?): " + ", ".join(failed))
    return " | ".join(msg)


# ---- power plan ----
def power_active_guid():
    _, out = run_cmd(["powercfg", "/getactivescheme"])
    m = GUID_RE.search(out)
    return m.group(1).lower() if m else None


def power_status():
    g = power_active_guid()
    if g is None:
        return None
    extra = load_backup().get("winperf", {}).get("power_new")
    return "on" if g in (POWER_HIGH_GUID, POWER_ULTIMATE_GUID, extra) else "off"


def power_apply():
    old = power_active_guid()
    bk = load_backup()
    wp = bk.setdefault("winperf", {})
    if old and "power_old" not in wp and old not in (POWER_HIGH_GUID, POWER_ULTIMATE_GUID):
        wp["power_old"] = old
    c, o = run_cmd(["powercfg", "/setactive", "SCHEME_MIN"])
    if c != 0:  # บางเครื่อง (Modern Standby) ไม่มีแผนนี้ ให้ทำสำเนาขึ้นมาใช้
        c2, o2 = run_cmd(["powercfg", "-duplicatescheme", POWER_HIGH_GUID])
        m = GUID_RE.search(o2)
        if c2 == 0 and m:
            new = m.group(1).lower()
            c, o = run_cmd(["powercfg", "/setactive", new])
            if c == 0:
                wp["power_new"] = new
    save_backup(bk)
    if c == 0:
        return "เปลี่ยน Power plan เป็น High performance แล้ว"
    return f"เปลี่ยน Power plan ไม่สำเร็จ: {o.strip()}"


def power_revert():
    bk = load_backup()
    wp = bk.get("winperf", {})
    old = wp.get("power_old")
    if not old:
        return "Power plan: เป็น High performance อยู่แต่เดิม จึงไม่มีอะไรให้ย้อน"
    c, o = run_cmd(["powercfg", "/setactive", old])
    if c != 0:
        return f"ย้อน Power plan ไม่สำเร็จ: {o.strip()}"
    wp.pop("power_old", None)
    new = wp.pop("power_new", None)
    save_backup(bk)
    if new:
        run_cmd(["powercfg", "/delete", new])
    return "ย้อน Power plan เป็นแผนเดิมแล้ว"


# ---- โปรเซส / ไฟล์ชั่วคราว / จุดคืนค่า ----
PROTECTED_PROCS = {
    "system", "idle", "registry", "smss", "csrss", "wininit", "winlogon", "services", "lsass", "lsaiso",
    "svchost", "dwm", "explorer", "fontdrvhost", "sihost", "taskhostw", "ctfmon", "audiodg", "msmpeng",
    "nissrv", "securityhealthservice", "securityhealthsystray", "runtimebroker", "startmenuexperiencehost",
    "shellexperiencehost", "textinputhost", "searchhost", "searchindexer", "wmiprvse", "conhost", "cmd",
    "powershell", "pwsh", "python", "pythonw", "fivempinghelper", "memcompression", "spoolsv", "dllhost",
    "wudfhost", "taskmgr", "applicationframehost", "systemsettings", "lockapp", "smartscreen", "unsecapp",
}
PROTECTED_PREFIX = ("fivem", "gta", "rockstar", "socialclub", "nvidia", "nvcontainer", "amd", "radeon",
                    "realtek", "wlan", "intel", "igfx")


def is_protected(name):
    n = (name or "").lower()
    if n.endswith(".exe"):
        n = n[:-4]
    return n in PROTECTED_PROCS or n.startswith(PROTECTED_PREFIX)


def list_heavy_processes(limit=30):
    script = (
        "Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 80 | "
        "ForEach-Object { [pscustomobject]@{Name=$_.Name;Id=$_.Id;MemMB=[int]($_.WorkingSet64/1MB);"
        "Cpu=[math]::Round([double]$_.CPU,1)} } | ConvertTo-Json -Compress"
    )
    code, out = powershell(script, timeout=25)
    if code != 0 or not out.strip():
        return []
    try:
        data = json.loads(out.strip())
    except ValueError:
        return []
    if isinstance(data, dict):
        data = [data]
    me = os.getpid()
    rows = [p for p in data if p.get("Id") != me and not is_protected(p.get("Name"))]
    return rows[:limit]


def kill_processes(items):
    """items: list ของ (pid, name)"""
    ok = 0
    for pid, name in items:
        if is_protected(name):
            continue
        c, _ = run_cmd(["taskkill", "/PID", str(pid), "/F"])
        ok += 1 if c == 0 else 0
    return f"ปิดโปรเซสแล้ว {ok}/{len(items)} รายการ"


def clean_temp():
    dirs = [os.environ.get("TEMP"), os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "Temp")]
    freed = files = 0
    for d in {x for x in dirs if x and os.path.isdir(x)}:
        for root, subdirs, fnames in os.walk(d, topdown=False):
            for f in fnames:
                p = os.path.join(root, f)
                try:
                    sz = os.path.getsize(p)
                    os.remove(p)
                    freed += sz
                    files += 1
                except OSError:
                    pass  # ไฟล์ที่กำลังใช้งานอยู่ — ข้าม
            for sd in subdirs:
                try:
                    os.rmdir(os.path.join(root, sd))
                except OSError:
                    pass
    return f"ล้างไฟล์ชั่วคราวแล้ว {files} ไฟล์ (~{freed / 1024 / 1024:.0f} MB) — ไฟล์ที่ถูกใช้งานอยู่ถูกข้าม"


def create_restore_point():
    code, out = powershell(
        'Checkpoint-Computer -Description "FiveM Ping Helper" -RestorePointType MODIFY_SETTINGS -ErrorAction Stop',
        timeout=120,
    )
    if code == 0:
        extra = f" ({out.strip()[:120]})" if out.strip() else ""
        return "สร้างจุดคืนค่าระบบแล้ว" + extra
    return "สร้างจุดคืนค่าระบบไม่สำเร็จ (ต้องเปิด System Protection และรันแบบ Admin): " + out.strip()[:150]


def gather_perf_status():
    if not IS_WINDOWS:
        return {"unsupported": True}
    return {
        "power": power_status(),
        "tweaks": {t["id"]: tweak_status(t) for t in WIN_TWEAKS},
        "svc": {s[0]: svc_get_start(s[0]) for s in WIN_SERVICES},
    }


def winperf_revert_all():
    wp = load_backup().get("winperf")
    if not wp:
        return "ไม่มีอะไรให้ย้อน"
    msgs = []
    for t in WIN_TWEAKS:
        if t["id"] in wp.get("reg", {}):
            msgs.append(tweak_revert(t))
    if wp.get("svc"):
        msgs.append(svc_restore())
    if wp.get("power_old"):
        msgs.append(power_revert())
    return " / ".join(msgs) if msgs else "ไม่มีอะไรให้ย้อน"


# ----------------------------------------------------------------------------
# ตัวช่วยสำหรับ UI: สถานะกลุ่มบริการ / สเปคเครื่อง / ตั้งค่าโปรแกรม
# ----------------------------------------------------------------------------
SETTINGS_FILE = os.path.join(APP_DIR, "settings.json")


def load_settings():
    try:
        with open(SETTINGS_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:  # noqa: BLE001
        return {}


def save_settings(data):
    try:
        os.makedirs(APP_DIR, exist_ok=True)
        with open(SETTINGS_FILE, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
    except OSError:
        pass


def svc_group_state(svc_map, names):
    """svc_map: {ชื่อ: auto/demand/disabled/None}. คืน on/off/partial หรือ na (ไม่มีบริการนี้ในเครื่อง)"""
    cur = [svc_map.get(n) for n in names if svc_map.get(n) is not None]
    if not cur:
        return "na"
    dis = [c == "disabled" for c in cur]
    if all(dis):
        return "on"
    return "partial" if any(dis) else "off"


def gather_all(adapter):
    """สถานะทั้งหมดของแอปในครั้งเดียว (เรียกจากเธรดพื้นหลัง)"""
    st = gather_status(adapter)
    st.update(gather_perf_status())
    return st


def get_pc_specs():
    """คืน dict: cpu, gpu, ram, os (ข้อความสั้น ๆ)"""
    specs = {"cpu": "-", "gpu": "-", "ram": "-", "os": "-"}
    if IS_WINDOWS:
        script = (
            "$cpu=(Get-CimInstance Win32_Processor | Select-Object -First 1).Name;"
            "$gpus=@(Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name });"
            "$ram=[math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory/1GB);"
            "$os=(Get-CimInstance Win32_OperatingSystem).Caption;"
            "ConvertTo-Json -Compress -InputObject ([pscustomobject]@{cpu=$cpu;gpus=$gpus;ram=$ram;os=$os})"
        )
        code, out = powershell(script, timeout=30)
        if code == 0:
            try:
                d = json.loads(out.strip())
                gpus = d.get("gpus") or []
                gpus = [gpus] if isinstance(gpus, str) else gpus
                real = [g for g in gpus if re.search(r"nvidia|geforce|rtx|gtx|radeon|amd|arc", g or "", re.I)]
                specs["cpu"] = (d.get("cpu") or "-").strip()
                specs["gpu"] = (real or gpus or ["-"])[0].strip()
                specs["ram"] = f"{d.get('ram')} GB"
                specs["os"] = (d.get("os") or "-").replace("Microsoft ", "").strip()
            except (ValueError, AttributeError):
                pass
        return specs
    # ไม่ใช่ Windows (ใช้ตอนพัฒนา/ทดสอบ)
    try:
        with open("/proc/cpuinfo", encoding="utf-8") as f:
            for line in f:
                if line.lower().startswith("model name"):
                    specs["cpu"] = line.split(":", 1)[1].strip()
                    break
        with open("/proc/meminfo", encoding="utf-8") as f:
            kb = int(f.readline().split()[1])
            specs["ram"] = f"{round(kb / 1024 / 1024)} GB"
    except (OSError, ValueError, IndexError):
        pass
    specs["os"] = platform.platform()[:40]
    return specs


# ----------------------------------------------------------------------------
# ระบบอัปเดตอัตโนมัติ (ไลบรารีมาตรฐานล้วน)
# ขั้นตอน: อ่าน latest.json → เทียบเวอร์ชัน → ดาวน์โหลด (HTTPS เท่านั้น) → ตรวจ SHA-256
#          → ตรวจว่าเป็นโค้ด Python ที่คอมไพล์ได้ + เวอร์ชันตรงกับ manifest → สำรองไฟล์เดิม (.bak)
#          → แทนที่ไฟล์ → เปิดโปรแกรมใหม่
# ----------------------------------------------------------------------------
UPDATE_ALLOWED_HOSTS = ("raw.githubusercontent.com", "github.com")
_VER_IN_SRC = re.compile(r'^APP_VERSION\s*=\s*"([^"]+)"', re.MULTILINE)


def parse_version(v):
    nums = re.findall(r"\d+", str(v))
    return tuple(int(x) for x in nums[:4]) or (0,)


def _http_get(url, timeout=10, limit=5_000_000):
    if urlparse(url).scheme != "https":
        raise ValueError("อนุญาตเฉพาะลิงก์ HTTPS")
    req = urllib.request.Request(url, headers={"User-Agent": f"FiveMPingHelper/{APP_VERSION}"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        data = r.read(limit + 1)
    if len(data) > limit:
        raise ValueError("ไฟล์ใหญ่เกินกำหนด")
    return data


def check_update():
    """คืน (info, error): info เป็น dict ถ้ามีเวอร์ชันใหม่, None ถ้าเป็นล่าสุดแล้ว"""
    if not UPDATE_MANIFEST_URL:
        return None, "ยังไม่ได้ตั้งค่า UPDATE_MANIFEST_URL ในโค้ด"
    try:
        m = json.loads(_http_get(UPDATE_MANIFEST_URL).decode("utf-8"))
        ver, url, sha = str(m["version"]), str(m["url"]), str(m["sha256"]).strip().lower()
        notes = str(m.get("notes", ""))
    except Exception as e:  # noqa: BLE001
        return None, f"ตรวจอัปเดตไม่สำเร็จ: {e}"
    if len(sha) != 64 or any(c not in "0123456789abcdef" for c in sha):
        return None, "latest.json ไม่ถูกต้อง (sha256)"
    host = (urlparse(url).hostname or "").lower()
    if urlparse(url).scheme != "https" or host not in UPDATE_ALLOWED_HOSTS + ((urlparse(UPDATE_MANIFEST_URL).hostname or "").lower(),):
        return None, f"ไม่อนุญาตให้ดาวน์โหลดจากโฮสต์นี้: {host}"
    if parse_version(ver) <= parse_version(APP_VERSION):
        return None, None
    return {"version": ver, "url": url, "sha256": sha, "notes": notes}, None


def can_self_update():
    return not getattr(sys, "frozen", False)


def install_update(info):
    """คืน (สำเร็จ?, ข้อความ)"""
    if not can_self_update():
        return False, "โปรแกรมนี้เป็นไฟล์ .exe — อัปเดตอัตโนมัติไม่รองรับ กรุณาดาวน์โหลดเวอร์ชันใหม่เอง"
    path = os.path.abspath(__file__)
    tmp = path + ".new"
    try:
        data = _http_get(info["url"], timeout=30)
        if hashlib.sha256(data).hexdigest() != info["sha256"]:
            return False, "ไฟล์ที่ดาวน์โหลดไม่ตรงกับ sha256 — ยกเลิกการอัปเดต"
        src = data.decode("utf-8")
        compile(src, "update", "exec")  # ต้องเป็นโค้ด Python ที่ถูกต้อง
        m = _VER_IN_SRC.search(src)
        if not m or m.group(1) != info["version"]:
            return False, "เวอร์ชันในไฟล์ไม่ตรงกับ latest.json — ยกเลิกการอัปเดต"
        with open(tmp, "wb") as f:
            f.write(data)
        shutil.copy2(path, path + ".bak")
        os.replace(tmp, path)
    except PermissionError:
        return False, "ไม่มีสิทธิ์เขียนทับไฟล์โปรแกรม (ลองย้ายไปโฟลเดอร์ที่เขียนได้ หรือรันแบบ Admin)"
    except Exception as e:  # noqa: BLE001
        return False, f"อัปเดตไม่สำเร็จ: {e}"
    finally:
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except OSError:
            pass
    return True, f"อัปเดตเป็น v{info['version']} แล้ว (สำรองเวอร์ชันเดิมไว้ที่ {os.path.basename(path)}.bak)"


# ----------------------------------------------------------------------------
# GUI — ธีมมืดสไตล์แผงควบคุม: การ์ด + สวิตช์ + ปุ่ม Apply / Restore
# ----------------------------------------------------------------------------
BG = "#0a0a0b"
SIDE = "#08080a"
PANEL = "#111113"
CARD = "#0e0e10"
BORDER = "#3a3a40"
BORDER_HI = "#e4e4e8"
BORDER_PEND = "#a9a9b3"
TEXT = "#f4f4f5"
MUTED = "#8d8d96"
GOOD = "#4ade80"
WARN = "#fbbf24"
BAD = "#f87171"
BLUE = "#60a5fa"
FONT = "Segoe UI"

CATS = [("all", "ทั้งหมด"), ("network", "Network"), ("system", "System"),
        ("services", "Services"), ("fivem", "FiveM")]


def fnt(size, bold=False, italic=False):
    style = " ".join(s for s, on in (("bold", bold), ("italic", italic)) if on) or "normal"
    return (FONT, size, style)


def rrect(c, x1, y1, x2, y2, r=14, **kw):
    """สี่เหลี่ยมมุมมน"""
    r = max(1, min(r, (x2 - x1) / 2, (y2 - y1) / 2))
    pts = [x1 + r, y1, x2 - r, y1, x2, y1, x2, y1 + r, x2, y2 - r, x2, y2,
           x2 - r, y2, x1 + r, y2, x1, y2, x1, y2 - r, x1, y1 + r, x1, y1]
    return c.create_polygon(pts, smooth=True, **kw)


def fit_text(text, font_obj, maxw):
    text = text or ""
    if font_obj.measure(text) <= maxw:
        return text
    while text and font_obj.measure(text + "…") > maxw:
        text = text[:-1]
    return text + "…"


# ---------------------------- ไอคอนแถบข้าง (วาดเอง ไม่พึ่งฟอนต์) ----------------------------
def icon_grid(c, cx, cy, col, tag):
    for dx in (-9, 2):
        for dy in (-9, 2):
            rrect(c, cx + dx, cy + dy, cx + dx + 7, cy + dy + 7, 2, fill="", outline=col, width=2, tags=(tag,))


def icon_wave(c, cx, cy, col, tag):
    c.create_line(cx - 11, cy + 2, cx - 6, cy + 2, cx - 3, cy - 8, cx + 1, cy + 9, cx + 5, cy - 2,
                  cx + 11, cy - 2, fill=col, width=2, tags=(tag,))


def icon_list(c, cx, cy, col, tag):
    for dy in (-7, 0, 7):
        c.create_oval(cx - 11, cy + dy - 1.5, cx - 8, cy + dy + 1.5, fill=col, outline="", tags=(tag,))
        c.create_line(cx - 4, cy + dy, cx + 11, cy + dy, fill=col, width=2, tags=(tag,))


def icon_log(c, cx, cy, col, tag):
    for dy, ln in ((-7, 12), (0, 20), (7, 8)):
        c.create_line(cx - 10, cy + dy, cx - 10 + ln, cy + dy, fill=col, width=2, tags=(tag,))


NAV = [("tweaks", icon_grid), ("monitor", icon_wave), ("procs", icon_list), ("log", icon_log)]


# ---------------------------- วิดเจ็ตพื้นฐาน ----------------------------
class RoundButton(tk.Canvas):
    def __init__(self, parent, text, command, width=120, height=40, primary=False, bg=BG, size=10):
        super().__init__(parent, width=width, height=height, bg=bg, highlightthickness=0, bd=0)
        self._bw, self._bh, self._txt, self._cmd = width, height, text, command
        self._primary, self._enabled, self._hover, self._size = primary, True, False, size
        self.bind("<Enter>", lambda e: self._set_hover(True))
        self.bind("<Leave>", lambda e: self._set_hover(False))
        self.bind("<Button-1>", self._click)
        self._draw()

    def _set_hover(self, v):
        self._hover = bool(v and self._enabled)
        self.config(cursor="hand2" if self._hover else "")
        self._draw()

    def _click(self, _e):
        if self._enabled and self._cmd:
            self._cmd()

    def set_text(self, t):
        self._txt = t
        self._draw()

    def set_enabled(self, v):
        self._enabled = bool(v)
        self._hover = False
        self._draw()

    def _draw(self):
        self.delete("all")
        if self._primary:
            fill = "#ffffff" if self._hover else "#e6e6ea"
            outline, fg = fill, "#0a0a0b"
        else:
            fill = "#1c1c20" if self._hover else CARD
            outline = BORDER_HI if self._hover else BORDER
            fg = TEXT
        if not self._enabled:
            fill = "#2a2a2e" if self._primary else CARD
            outline, fg = "#2a2a2e", "#6b6b73"
        rrect(self, 2, 2, self._bw - 2, self._bh - 2, 14, fill=fill, outline=outline, width=2)
        self.create_text(self._bw / 2, self._bh / 2, text=self._txt, fill=fg, font=fnt(self._size, True))


class PillBar(tk.Canvas):
    """แถบหมวดหมู่ทรงแคปซูล"""

    def __init__(self, parent, tabs, on_select):
        super().__init__(parent, height=52, bg=BG, highlightthickness=0, bd=0)
        self._tabs, self._cb, self._cur = tabs, on_select, tabs[0][0]
        self._font = tkfont.Font(font=fnt(10, True))
        self.bind("<Configure>", lambda e: self.draw())
        self.draw()

    def _pick(self, key):
        self._cur = key
        self.draw()
        self._cb(key)

    def draw(self):
        self.delete("all")
        x = 4
        for key, label in self._tabs:
            w = self._font.measure(label) + 52
            active = key == self._cur
            tag = "tab_" + key
            rrect(self, x, 6, x + w, 46, 16, fill="#17171a" if active else BG,
                  outline=BORDER_HI if active else BORDER, width=2, tags=(tag,))
            self.create_line(x + 16, 19, x + 16, 33, fill=TEXT if active else BORDER, width=3, tags=(tag,))
            self.create_text(x + 30, 26, text=label, anchor="w", fill=TEXT if active else MUTED,
                             font=self._font, tags=(tag,))
            self.tag_bind(tag, "<Button-1>", lambda e, k=key: self._pick(k))
            self.tag_bind(tag, "<Enter>", lambda e: self.config(cursor="hand2"))
            self.tag_bind(tag, "<Leave>", lambda e: self.config(cursor=""))
            x += w + 12


class CardList(tk.Frame):
    """รายการการ์ดเลื่อนได้ แต่ละใบมีชื่อ / คำอธิบาย / สวิตช์"""
    CARD_H = 82
    GAP = 12

    def __init__(self, parent, on_toggle):
        super().__init__(parent, bg=BG)
        self.on_toggle = on_toggle
        self.canvas = tk.Canvas(self, bg=BG, highlightthickness=0, bd=0, yscrollincrement=24)
        self.sb = ttk.Scrollbar(self, orient="vertical", command=self.canvas.yview,
                                style="Dark.Vertical.TScrollbar")
        self.canvas.configure(yscrollcommand=self.sb.set)
        self.sb.pack(side="right", fill="y", padx=(6, 0))
        self.canvas.pack(side="left", fill="both", expand=True)
        self.rows = []
        self._width = 0
        self._f_title = tkfont.Font(font=fnt(11, True))
        self._f_tag = tkfont.Font(font=fnt(7, True))
        self.canvas.bind("<Configure>", self._on_conf)

    def _on_conf(self, e):
        if abs(e.width - self._width) > 2:
            self._width = e.width
            self.render(self.rows)

    def scroll(self, delta):
        self.canvas.yview_scroll(int(-delta / 120), "units")

    def _toggle(self, c, x, y, on, avail, tag):
        if not avail:
            track, knob, outline = "#1c1c20", "#3a3a40", "#2a2a2e"
        elif on:
            track, knob, outline = "#f1f1f4", "#0a0a0b", "#f1f1f4"
        else:
            track, knob, outline = "#26262b", "#f1f1f4", "#4a4a52"
        rrect(c, x, y, x + 50, y + 26, 13, fill=track, outline=outline, width=1, tags=(tag,))
        kx = x + 27 if on else x + 3
        c.create_oval(kx, y + 3, kx + 20, y + 23, fill=knob, outline="", tags=(tag,))

    def render(self, rows):
        self.rows = rows
        c = self.canvas
        top = c.yview()[0]
        c.delete("all")
        w = max(c.winfo_width(), 420)
        y = 4
        H = self.CARD_H
        for r in rows:
            tag = "it_" + r["id"]
            info = r["kind"] == "info"
            avail = r.get("avail", True)
            if info:
                outline, dash = "#2c2c31", (5, 4)
            else:
                outline = BORDER_PEND if r.get("pending") else BORDER
                dash = None
            kw = dict(fill=CARD, outline=outline, width=2, tags=(tag,))
            if dash:
                kw["dash"] = dash
            box = rrect(c, 4, y, w - 6, y + H, 16, **kw)
            bar_col = "#55555c" if info else (TEXT if avail else "#3a3a40")
            c.create_line(20, y + 24, 20, y + H - 24, fill=bar_col, width=3, tags=(tag,))
            title_col = TEXT if avail else "#6b6b73"
            c.create_text(36, y + 14, text=r["title"], anchor="nw", fill=title_col, font=self._f_title, tags=(tag,))
            tx = 36 + self._f_title.measure(r["title"]) + 10
            for t in r.get("tags", []):
                tw = self._f_tag.measure(t) + 14
                rrect(c, tx, y + 17, tx + tw, y + 33, 8, fill="", outline="#4a4a52", width=1, tags=(tag,))
                c.create_text(tx + tw / 2, y + 25, text=t, fill=MUTED, font=self._f_tag, tags=(tag,))
                tx += tw + 6
            right = w - 6 - 24
            if not info:
                tgl_x = right - 50
                self._toggle(c, tgl_x, y + (H - 26) / 2, r["on"], avail, tag)
                chip_x = tgl_x - 16
            else:
                chip_x = right
            if r.get("chip"):
                c.create_text(chip_x, y + H / 2, text=r["chip"], anchor="e", fill=r.get("chip_color", MUTED),
                              font=fnt(9, True), tags=(tag,))
            desc_w = max(200, chip_x - 36 - 130)
            c.create_text(36, y + 42, text=r["desc"], anchor="nw", fill=MUTED, font=fnt(9),
                          width=desc_w, tags=(tag,))
            if not info and avail:
                c.tag_bind(tag, "<Button-1>", lambda e, i=r["id"]: self.on_toggle(i))
                c.tag_bind(tag, "<Enter>", lambda e, b=box: (c.itemconfigure(b, outline=BORDER_HI),
                                                             c.config(cursor="hand2")))
                c.tag_bind(tag, "<Leave>", lambda e, b=box, o=outline: (c.itemconfigure(b, outline=o),
                                                                        c.config(cursor="")))
            y += H + self.GAP
        c.configure(scrollregion=(0, 0, w, y))
        c.yview_moveto(top)


# ---------------------------- รายการปรับแต่งทั้งหมด ----------------------------
def _set_auto_prio(app, val):
    app.settings["auto_prio"] = val
    save_settings(app.settings)
    return "เปิดการตั้ง priority อัตโนมัติ" if val else "ปิดการตั้ง priority อัตโนมัติ"


def _set_setting(app, key, val, msg):
    app.settings[key] = val
    save_settings(app.settings)
    return msg


def _get_prio(st, app):
    procs = st.get("procs") or []
    if not procs:
        return "off"
    high = [p.get("Priority") in ("High", "RealTime") for p in procs]
    return "on" if all(high) else ("partial" if any(high) else "off")


def _get_dns(st, app):
    if not app.cur_adapter:
        return None
    return "on" if "1.1.1.1" in (st.get("dns") or []) else "off"


def _reg_item(t, title, admin):
    return dict(
        id=t["id"], cat="system", title=title, desc=t["desc"], kind="state", rec=True, admin=admin,
        get=lambda st, app, t=t: (st.get("tweaks") or {}).get(t["id"]),
        on=lambda app, t=t: tweak_apply(t), off=lambda app, t=t: tweak_revert(t),
    )


def _svc_item(iid, title, desc, names, rec):
    def get(st, app):
        g = svc_group_state(st.get("svc") or {}, names)
        return None if g == "na" else g
    return dict(id=iid, cat="services", title=title, desc=desc, kind="state", rec=rec, admin=True,
                needs_state=True, get=get,
                on=lambda app: svc_disable(names), off=lambda app: svc_restore(names))


def build_items():
    tw = {t["id"]: t for t in WIN_TWEAKS}
    items = [
        # ---- Network ----
        dict(id="flushdns", cat="network", title="Flush DNS Cache", kind="action", rec=True,
             desc="ล้างแคช DNS แก้ปัญหาเข้าโดเมน/เซิร์ฟเวอร์ช้าหรือค้าง",
             on=lambda app: opt_flush_dns()),
        dict(id="dns", cat="network", title="Fast DNS (1.1.1.1 / 8.8.8.8)", kind="state", rec=True, admin=True,
             needs_state=True, desc="ตั้ง DNS เป็น Cloudflare + Google บนอะแดปเตอร์ที่เลือก ย้อนกลับเป็นอัตโนมัติได้",
             get=_get_dns,
             on=lambda app: opt_set_dns(app.cur_adapter), off=lambda app: opt_revert_dns(app.cur_adapter)),
        dict(id="tcp", cat="network", title="Disable Nagle (TCP NoDelay)", kind="state", rec=True, admin=True,
             desc="ลดหน่วงของแพ็กเก็ตเล็ก (TcpAckFrequency / TCPNoDelay) — แนะนำให้รีสตาร์ทเครื่องหลังเปิด",
             get=lambda st, app: st.get("tcp"),
             on=lambda app: opt_tcp_nodelay(), off=lambda app: opt_revert_tcp()),
        # ---- System ----
        dict(id="restorepoint", cat="system", title="Create Restore Point", kind="action", rec=True, admin=True,
             desc="สร้างจุดคืนค่าระบบก่อนปรับแต่ง (Windows จำกัด 1 จุดต่อ 24 ชม. โดยปกติ)",
             on=lambda app: create_restore_point()),
        dict(id="power", cat="system", title="High Performance Power Plan", kind="state", rec=True,
             desc="ให้ CPU ทำงานเต็มที่ ไม่ลดความเร็ว (โน้ตบุ๊กจะกินแบตมากขึ้น)",
             get=lambda st, app: st.get("power"),
             on=lambda app: power_apply(), off=lambda app: power_revert()),
        _reg_item(tw["gamemode"], "Enable Game Mode", False),
        _reg_item(tw["gamedvr"], "Disable Game DVR", False),
        _reg_item(tw["transparency"], "Disable Transparency Effects", False),
        _reg_item(tw["mmcss"], "Game Scheduler Tweaks (MMCSS)", True),
        dict(id="cleantemp", cat="system", title="Clean Temp Files", kind="action", rec=True,
             desc="ล้างไฟล์ชั่วคราวของผู้ใช้และ Windows (ไฟล์ที่กำลังใช้งานจะถูกข้าม)",
             on=lambda app: clean_temp()),
        dict(id="autoupdate", cat="system", title="Auto Update", kind="setting", rec=True,
             desc="ตรวจและอัปเดตโปรแกรมให้อัตโนมัติทุกครั้งที่เปิด (ตรวจ SHA-256 ก่อนติดตั้ง และสำรองไฟล์เดิมไว้)",
             get=lambda st, app: "off" if app.settings.get("auto_update") is False else "on",
             on=lambda app: _set_setting(app, "auto_update", True, "เปิดอัปเดตอัตโนมัติ"),
             off=lambda app: _set_setting(app, "auto_update", False, "ปิดอัปเดตอัตโนมัติ")),
        dict(id="checkupdate", cat="system", title="Check for Updates Now", kind="action", rec=False,
             desc=f"ตรวจหาเวอร์ชันใหม่ทันที (ตอนนี้ v{APP_VERSION}) ถ้ามีจะติดตั้งแล้วเปิดโปรแกรมใหม่",
             on=lambda app: app.update_now()),
        # ---- Services ----
        _svc_item("svc_safe", "Disable Telemetry Services",
                  "ปิด Telemetry / Error Reporting / Maps / Fax — ย้อนกลับได้",
                  ["DiagTrack", "dmwappushservice", "MapsBroker", "Fax", "WerSvc"], True),
        _svc_item("svc_xbox", "Disable Xbox Services",
                  "ใช้เฉพาะ Xbox app / Game Pass — ถ้าไม่ได้ใช้ปิดได้",
                  ["XblAuthManager", "XblGameSave", "XboxNetApiSvc"], False),
        _svc_item("svc_sysmain", "Disable SysMain (Superfetch)",
                  "ปิดเฉพาะเมื่อใช้ SSD — ถ้าใช้ HDD ไม่แนะนำ", ["SysMain"], False),
        _svc_item("svc_wsearch", "Disable Windows Search",
                  "ปิดแล้วการค้นหาไฟล์ใน Start จะช้าลง", ["WSearch"], False),
        # ---- FiveM ----
        dict(id="prio", cat="fivem", title="FiveM Priority = High", kind="state", rec=True,
             desc="ให้ CPU ความสำคัญกับเกม (มีผลจนกว่าจะปิดเกม — ต้องเปิดเกมก่อน)",
             get=_get_prio,
             chip=lambda st: "รอเปิดเกม" if not (st.get("procs") or []) else None,
             on=lambda app: opt_fivem_priority(), off=lambda app: opt_fivem_priority_normal()),
        dict(id="autoprio", cat="fivem", title="Auto Priority", kind="setting", rec=True,
             desc="ตั้ง priority = High ให้อัตโนมัติทุกครั้งที่เปิดเกม (ขณะโปรแกรมนี้เปิดอยู่)",
             get=lambda st, app: "on" if app.settings.get("auto_prio") else "off",
             on=lambda app: _set_auto_prio(app, True), off=lambda app: _set_auto_prio(app, False)),
        dict(id="clear_client", cat="fivem", title="Clear Client Cache", kind="action", rec=False,
             desc="ล้าง cache/browser, cache/subprocess, nui-storage — ไม่แตะไฟล์หลัก GTA V (ต้องปิดเกมก่อน)",
             on=lambda app: opt_clear_client_cache()),
        dict(id="clear_server", cat="fivem", title="Clear Server Cache", kind="action", rec=False,
             desc="ล้างไฟล์ที่ดาวน์โหลดจากเซิร์ฟเวอร์ (ยกเว้น game) — เข้าเซิร์ฟครั้งแรกจะโหลดนานขึ้น",
             on=lambda app: opt_clear_server_cache()),
        # ---- คำแนะนำ (อ่านอย่างเดียว) ----
        dict(id="tip1", cat="fivem", kind="info", title="วัดก่อนปรับ: cl_drawperf true",
             desc="กด F8 ในเกมแล้วพิมพ์ cl_drawperf true เพื่อดู FPS / CPU / GPU / ปิง พร้อมกัน (ปิดด้วย cl_drawperf false)"),
        dict(id="tip2", cat="fivem", kind="info", title="หน่วยความจำไม่พอ: str_maxVehicleTextureRes",
             desc="ค่าเริ่มต้น 1024 — ลดลงเพื่อลดการใช้หน่วยความจำ แลกกับความคมของพื้นผิวรถ (ตั้งผ่านคอนโซล F8)"),
        dict(id="tip3", cat="fivem", kind="info", title="คง nui_useInProcessGpu = false",
             desc="ค่าเริ่มต้นคือ false — ถ้าเปิดอาจเข้ากันได้ดีขึ้นแต่ UI ในเกม (NUI) จะช้าลง"),
        dict(id="tip4", cat="fivem", kind="info", title="ลื่นแค่บางเซิร์ฟ? เทียบกับเซิร์ฟทดสอบ",
             desc="ถ้าเซิร์ฟอื่นลื่นปกติ ต้นเหตุมักอยู่ที่สคริปต์/รีซอร์สของเซิร์ฟนั้น ไม่ใช่เครื่องคุณ"),
    ]
    for it in items:
        tags = []
        if it.get("admin"):
            tags.append("ADMIN")
        if it["kind"] != "info" and not it.get("rec", True):
            tags.append("OPTIONAL")
        it["tags"] = tags
    return items


# ---------------------------- หน้าต่างหลัก ----------------------------
class App(tk.Tk):
    HISTORY = 90
    PAGES = {
        "tweaks": "ยินดีต้อนรับกลับมา, {user}",
        "monitor": "Live Network Monitor",
        "procs": "Process Manager",
        "log": "Activity Log",
    }
    HINT = "กด Apply เพื่อใช้และบันทึกสวิตช์  |  Restore คืนค่าเริ่มต้นทั้งระบบ"

    def __init__(self):
        super().__init__()
        self.title(f"FiveM Ping Helper v{APP_VERSION} — by Sung Bxnyayaa")
        self.geometry("1240x780")
        self.minsize(1040, 700)
        self.configure(bg=BG)

        try:
            self.user = getpass.getuser()
        except Exception:  # noqa: BLE001
            self.user = "Player"
        self.q = queue.Queue()
        self.running = False
        self.samples = deque(maxlen=300)
        self.graph_data = deque(maxlen=self.HISTORY)
        self.cur_adapter = ""
        self.auto_refresh = True
        self.refresh_evt = threading.Event()
        self._prio_done = set()
        self.settings = load_settings()
        self.busy = False
        self._force_sync = False
        self.have_status = False
        self._last_err = None
        self._last_sig = None
        self.items = build_items()
        self.by_id = {it["id"]: it for it in self.items}
        self.actual = {it["id"]: None for it in self.items}
        self.desired = {it["id"]: False for it in self.items}
        self.cat = "all"
        self.page = "tweaks"
        self.specs = {}
        self.last_status = {}
        self.update_info = None
        self.pill = self._base_pill()
        self._last_stats = None

        self.host_var = tk.StringVar(value="1.1.1.1")
        self.interval_var = tk.StringVar(value="1")
        self.adapter_var = tk.StringVar()
        self.verdict = tk.StringVar(value="กด ▶ เริ่มวัดปิง เพื่อเริ่มตรวจสอบ")
        self.hint = tk.StringVar(value=self.HINT)
        self.stat_text = {k: "-" for k in ("now", "avg", "min", "max", "jitter", "loss")}

        self._setup_style()
        self._build_layout()
        self.bind_all("<MouseWheel>", self._on_wheel)
        self.after(100, self._poll_queue)
        self._refresh_list(force=True)

        if IS_WINDOWS:
            threading.Thread(target=lambda: self.q.put(("adapters", list_adapters())), daemon=True).start()
            self.refresh_procs()
        threading.Thread(target=lambda: self.q.put(("specs", get_pc_specs())), daemon=True).start()
        if UPDATE_MANIFEST_URL and self.settings.get("auto_update") is not False:
            threading.Thread(target=lambda: self.q.put(("update_info", check_update())), daemon=True).start()
        threading.Thread(target=self._status_loop, daemon=True).start()

    # ---------------- สไตล์ ----------------
    def _setup_style(self):
        st = ttk.Style(self)
        try:
            st.theme_use("clam")
        except tk.TclError:
            pass
        try:
            st.layout("Dark.Vertical.TScrollbar", [("Vertical.Scrollbar.trough", {
                "sticky": "ns", "children": [("Vertical.Scrollbar.thumb", {"expand": "1", "sticky": "nswe"})]})])
        except tk.TclError:
            pass
        st.configure("Dark.Vertical.TScrollbar", background="#33333a", troughcolor=BG, bordercolor=BG,
                     lightcolor="#33333a", darkcolor="#33333a", gripcount=0)
        st.map("Dark.Vertical.TScrollbar", background=[("active", "#4a4a52")])
        st.configure("Dark.Treeview", background=PANEL, fieldbackground=PANEL, foreground=TEXT,
                     rowheight=28, borderwidth=0, font=fnt(10))
        st.configure("Dark.Treeview.Heading", background="#1a1a1d", foreground=TEXT, relief="flat",
                     font=fnt(9, True))
        st.map("Dark.Treeview", background=[("selected", "#34343a")], foreground=[("selected", TEXT)])
        st.configure("Dark.TCombobox", fieldbackground=PANEL, background=PANEL, foreground=TEXT,
                     arrowcolor=TEXT, bordercolor=BORDER, lightcolor=PANEL, darkcolor=PANEL,
                     selectbackground=PANEL, selectforeground=TEXT)
        self.option_add("*TCombobox*Listbox.background", PANEL)
        self.option_add("*TCombobox*Listbox.foreground", TEXT)
        self.option_add("*TCombobox*Listbox.selectBackground", "#34343a")

    # ---------------- โครงหน้าต่าง ----------------
    def _build_layout(self):
        self.columnconfigure(1, weight=1)
        self.rowconfigure(0, weight=1)

        self.side = tk.Canvas(self, width=64, bg=SIDE, highlightthickness=0, bd=0)
        self.side.grid(row=0, column=0, rowspan=2, sticky="ns")
        self.side.bind("<Configure>", lambda e: self._draw_side())

        self.main = tk.Frame(self, bg=BG)
        self.main.grid(row=0, column=1, sticky="nsew", padx=(18, 10), pady=(12, 0))
        self.right = tk.Frame(self, bg=BG)
        self.right.grid(row=0, column=2, sticky="n", padx=(0, 14), pady=(14, 0))

        bottom = tk.Frame(self, bg=PANEL, highlightthickness=1, highlightbackground="#1e1e22")
        bottom.grid(row=1, column=1, columnspan=2, sticky="ew")
        tk.Label(bottom, textvariable=self.hint, bg=PANEL, fg=MUTED, font=fnt(9), anchor="w").pack(
            side="left", padx=22, pady=18)
        self.btn_apply = RoundButton(bottom, "Apply", self.apply_pending, width=150, height=42,
                                     primary=True, bg=PANEL)
        self.btn_apply.pack(side="right", padx=(8, 18), pady=10)
        self.btn_restore = RoundButton(bottom, "Restore", self.restore_all, width=130, height=42, bg=PANEL)
        self.btn_restore.pack(side="right", pady=10)

        self.header = tk.Canvas(self.main, height=64, bg=BG, highlightthickness=0, bd=0)
        self.header.pack(fill="x")
        self.header.bind("<Configure>", lambda e: self._draw_header())
        self.container = tk.Frame(self.main, bg=BG)
        self.container.pack(fill="both", expand=True)

        self.pages = {
            "tweaks": self._build_tweaks_page(self.container),
            "monitor": self._build_monitor_page(self.container),
            "procs": self._build_procs_page(self.container),
            "log": self._build_log_page(self.container),
        }
        self.pages["tweaks"].pack(fill="both", expand=True)

        self._build_right_panel()
        self._draw_side()
        self._draw_header()

    # ---- แถบข้าง / หัวเรื่อง ----
    def _draw_side(self):
        c = self.side
        c.delete("all")
        h = max(c.winfo_height(), 700)
        y = 34
        for page, icon in NAV:
            tag = "nav_" + page
            active = page == self.page
            rrect(c, 10, y, 54, y + 44, 14, fill="#1b1b1f" if active else SIDE,
                  outline=BORDER if active else SIDE, width=2, tags=(tag,))
            icon(c, 32, y + 22, TEXT if active else MUTED, tag)
            c.tag_bind(tag, "<Button-1>", lambda e, p=page: self.show_page(p))
            c.tag_bind(tag, "<Enter>", lambda e: c.config(cursor="hand2"))
            c.tag_bind(tag, "<Leave>", lambda e: c.config(cursor=""))
            y += 60
        c.create_oval(14, h - 58, 50, h - 22, outline=BORDER, width=2)
        c.create_text(32, h - 40, text="S", fill=TEXT, font=fnt(12, True))

    def _base_pill(self):
        if self.update_info:
            return ("limited", f"UPDATE v{self.update_info['version']}", "คลิกเพื่ออัปเดตเดี๋ยวนี้")
        if not IS_WINDOWS:
            return ("limited", "PREVIEW MODE", "ใช้งานเต็มรูปแบบบน Windows")
        if is_admin():
            return ("ready", "SYSTEM READY", "เลือกการตั้งค่าแล้วกด Apply")
        return ("limited", "LIMITED MODE", "คลิกเพื่อรันแบบ Administrator")

    def _draw_header(self):
        c = self.header
        c.delete("all")
        w = max(c.winfo_width(), 520)
        c.create_text(4, 32, text=self.PAGES[self.page].format(user=self.user), anchor="w",
                      fill=TEXT, font=fnt(15, True))
        kind, t1, t2 = self.pill
        color = {"ready": GOOD, "limited": WARN, "busy": BLUE}[kind]
        x1 = w - 290
        rrect(c, x1, 8, w - 4, 56, 16, fill=CARD, outline=BORDER, width=2, tags=("pill",))
        c.create_oval(x1 + 16, 27, x1 + 26, 37, fill=color, outline="", tags=("pill",))
        c.create_text(x1 + 40, 24, text=t1, anchor="w", fill=TEXT, font=fnt(9, True), tags=("pill",))
        c.create_text(x1 + 40, 41, text=t2, anchor="w", fill=MUTED, font=fnt(8), tags=("pill",))
        c.tag_bind("pill", "<Button-1>", lambda e: self._pill_click())

    def _pill_click(self):
        if self.update_info and not self.busy:
            self._install_update_async(self.update_info)
            return
        if self.pill[0] == "limited" and IS_WINDOWS and not is_admin():
            self.admin_restart()

    def _set_pill(self, pill):
        self.pill = pill
        self._draw_header()

    def show_page(self, page):
        if page == self.page:
            return
        self.pages[self.page].pack_forget()
        self.page = page
        self.pages[page].pack(fill="both", expand=True)
        self._draw_side()
        self._draw_header()
        if page == "procs":
            self.refresh_procs()

    def _on_wheel(self, e):
        if self.page != "tweaks":
            return
        w = self.winfo_containing(e.x_root, e.y_root)
        while w is not None:
            if w is self.cards:
                self.cards.scroll(e.delta)
                return
            w = getattr(w, "master", None)

    # ---------------- หน้า: ปรับแต่ง ----------------
    def _build_tweaks_page(self, parent):
        p = tk.Frame(parent, bg=BG)
        self.pills = PillBar(p, CATS, self._select_cat)
        self.pills.pack(fill="x")
        bar = tk.Frame(p, bg=BG)
        bar.pack(fill="x", pady=(2, 10))
        tk.Label(bar, text="NETWORK ADAPTER", bg=BG, fg=MUTED, font=fnt(8, True)).pack(side="left", padx=(4, 0))
        self.adapter_cb = ttk.Combobox(bar, textvariable=self.adapter_var, state="readonly", width=32,
                                       style="Dark.TCombobox")
        self.adapter_cb.pack(side="left", padx=10)
        self.adapter_cb.bind("<<ComboboxSelected>>", lambda e: self._set_adapter(self.adapter_var.get()))
        self.clickall = tk.Canvas(bar, width=150, height=36, bg=BG, highlightthickness=0, bd=0)
        self.clickall.pack(side="right", padx=(0, 18))
        self.clickall.bind("<Button-1>", lambda e: self.click_all())
        self.cards = CardList(p, self.on_toggle)
        self.cards.pack(fill="both", expand=True)
        return p

    def _draw_clickall(self):
        c = self.clickall
        c.delete("all")
        vis = self._visible_rec()
        on = bool(vis) and all(self.desired[i["id"]] for i in vis)
        rrect(c, 8, 8, 28, 28, 6, fill="#f1f1f4" if on else CARD, outline=BORDER_HI if on else BORDER, width=2)
        if on:
            c.create_line(13, 18, 17, 22, 24, 13, fill="#0a0a0b", width=2)
        c.create_text(38, 18, text="CLICK ALL", anchor="w", fill=TEXT if on else MUTED, font=fnt(9, True))
        c.config(cursor="hand2")

    def _select_cat(self, key):
        self.cat = key
        self._refresh_list(force=True)

    def _visible(self):
        return [it for it in self.items if self.cat == "all" or it["cat"] == self.cat]

    def _visible_rec(self):
        return [it for it in self._visible() if it["kind"] != "info" and it.get("rec") and self._avail(it)]

    def _avail(self, it):
        if it["kind"] == "info":
            return True
        if not IS_WINDOWS:
            return False
        if it.get("needs_state") and self.have_status and self.actual.get(it["id"]) is None:
            return False
        return True

    def _is_pending(self, it):
        if it["kind"] == "info" or not self._avail(it):
            return False
        want = self.desired[it["id"]]
        if it["kind"] == "action":
            return want
        return want != (self.actual.get(it["id"]) == "on")

    def _pending(self):
        todo = []
        for it in self.items:
            if self._is_pending(it):
                todo.append((it, "on" if self.desired[it["id"]] else "off"))
        return todo

    def _row(self, it):
        if it["kind"] == "info":
            return dict(id=it["id"], kind="info", title=it["title"], desc=it["desc"], tags=[])
        avail = self._avail(it)
        pend = self._is_pending(it)
        st = self.actual.get(it["id"])
        chip, color = "", MUTED
        if not IS_WINDOWS:
            chip = "WINDOWS ONLY"
        elif not self.have_status:
            chip = "กำลังตรวจสอบ…"
        elif not avail:
            chip = "ไม่พบในเครื่อง"
        elif pend:
            chip, color = "• รอ Apply", WARN
        elif it["kind"] == "action":
            chip = "RUN ONCE"
        elif st == "on":
            chip, color = "ACTIVE", GOOD
        elif st == "partial":
            chip, color = "PARTIAL", WARN
        else:
            hint = it.get("chip") and it["chip"](self.last_status)
            chip = hint or "OFF"
        return dict(id=it["id"], kind=it["kind"], title=it["title"], desc=it["desc"], tags=it["tags"],
                    on=self.desired[it["id"]], avail=avail, pending=pend, chip=chip, chip_color=color)

    def _refresh_list(self, force=False):
        rows = [self._row(it) for it in self._visible()]
        sig = repr(rows)
        if force or sig != self._last_sig:
            self._last_sig = sig
            self.cards.render(rows)
        self._draw_clickall()
        self._update_apply_btn()

    def _update_apply_btn(self):
        n = len(self._pending())
        self.btn_apply.set_text(f"Apply ({n})" if n else "Apply")
        self.btn_apply.set_enabled(n > 0 and not self.busy)
        self.btn_restore.set_enabled(not self.busy)

    def on_toggle(self, item_id):
        it = self.by_id[item_id]
        if it["kind"] == "info" or self.busy or not self._avail(it):
            return
        self.desired[item_id] = not self.desired[item_id]
        self._refresh_list()

    def click_all(self):
        if self.busy:
            return
        vis = self._visible_rec()
        if not vis:
            return
        if all(self.desired[i["id"]] for i in vis):
            for it in vis:  # ยกเลิกที่เลือก = กลับไปเท่าสถานะจริง
                self.desired[it["id"]] = False if it["kind"] == "action" else (self.actual.get(it["id"]) == "on")
        else:
            for it in vis:
                self.desired[it["id"]] = True
        self._refresh_list()

    # ---------------- Apply / Restore ----------------
    def apply_pending(self):
        todo = self._pending()
        if not todo or self.busy:
            return
        if IS_WINDOWS and not is_admin() and any(it.get("admin") for it, _ in todo):
            if messagebox.askyesno("ต้องใช้สิทธิ์ Administrator",
                                   "บางรายการที่เลือกต้องใช้สิทธิ์ Administrator\n\nรีสตาร์ทโปรแกรมแบบ Administrator ตอนนี้เลย?"):
                self.admin_restart()
                return
        self.busy = True
        self._set_pill(("busy", "APPLYING…", "กำลังใช้การตั้งค่า"))
        self._update_apply_btn()

        def work():
            for it, mode in todo:
                try:
                    msg = it["on" if mode == "on" else "off"](self)
                except Exception as e:  # noqa: BLE001
                    msg = f"เกิดข้อผิดพลาด: {e}"
                self.q.put(("log", f"{it['title']} → {msg}"))
            self.q.put(("done", None))

        threading.Thread(target=work, daemon=True).start()

    def restore_all(self):
        if self.busy:
            return
        if not messagebox.askyesno("Restore", "คืนค่าทุกอย่างที่โปรแกรมนี้เคยเปลี่ยนไว้ (TCP / DNS / Windows / บริการ / Power plan)?"):
            return
        self.busy = True
        self._set_pill(("busy", "RESTORING…", "กำลังคืนค่าเริ่มต้น"))
        self._update_apply_btn()

        def work():
            try:
                msg = opt_revert_all()
            except Exception as e:  # noqa: BLE001
                msg = f"เกิดข้อผิดพลาด: {e}"
            self.settings["auto_prio"] = False
            save_settings(self.settings)
            self.q.put(("log", "Restore → " + msg))
            self.q.put(("done", None))

        threading.Thread(target=work, daemon=True).start()

    def update_now(self):
        """เรียกจากการ์ด 'Check for Updates Now' (อยู่ในเธรดเบื้องหลัง)"""
        info, err = check_update()
        if err:
            return err
        if not info:
            return f"เป็นเวอร์ชันล่าสุดแล้ว (v{APP_VERSION})"
        ok, msg = install_update(info)
        if ok:
            self.q.put(("restart", None))
        return msg

    def _install_update_async(self, info):
        self.busy = True
        self._set_pill(("busy", "UPDATING…", f"กำลังติดตั้ง v{info['version']}"))
        self._update_apply_btn()

        def work():
            ok, msg = install_update(info)
            self.q.put(("log", "Update → " + msg))
            self.q.put(("restart", None) if ok else ("done", None))

        threading.Thread(target=work, daemon=True).start()

    def restart_app(self):
        try:
            subprocess.Popen([sys.executable, os.path.abspath(sys.argv[0])] + sys.argv[1:])
        except OSError as e:
            self._log(f"เปิดโปรแกรมใหม่ไม่สำเร็จ ({e}) — กรุณาเปิดเอง")
            return
        self.destroy()

    def admin_restart(self):
        if messagebox.askyesno("ยืนยัน", "ปิดโปรแกรมนี้แล้วเปิดใหม่แบบ Administrator?"):
            relaunch_as_admin()
            self.destroy()

    # ---------------- สถานะระบบ ----------------
    def _set_adapter(self, name):
        self.cur_adapter = name
        self.refresh_evt.set()

    def _status_loop(self):
        while True:
            try:
                self.q.put(("status", gather_all(self.cur_adapter)))
            except Exception as e:  # noqa: BLE001
                self.q.put(("status", {"error": str(e)}))
            self.refresh_evt.wait(4 if self.auto_refresh else None)
            self.refresh_evt.clear()

    def _compute(self, it, st):
        if it["kind"] == "action":
            return "off"
        try:
            return it["get"](st, self)
        except Exception:  # noqa: BLE001
            return None

    def _apply_status(self, st):
        if self.busy:
            return
        self.last_status = st
        self.have_status = True
        if not st.get("unsupported"):
            for it in self.items:
                if it["kind"] == "info":
                    continue
                iid = it["id"]
                pend = self._is_pending(it)
                new = self._compute(it, st)
                self.actual[iid] = new
                if it["kind"] == "action":
                    continue
                if self._force_sync or not pend:
                    self.desired[iid] = new == "on"
            if self._force_sync:
                for it in self.items:
                    if it["kind"] == "action":
                        self.desired[it["id"]] = False
                self._force_sync = False
            procs = st.get("procs") or []
            if procs and self.settings.get("auto_prio"):
                high = [p.get("Priority") in ("High", "RealTime") for p in procs]
                pids = {p.get("Id") for p in procs}
                if not all(high) and not pids <= self._prio_done:
                    self._prio_done |= pids

                    def work():
                        self.q.put(("log", "Auto Priority → " + opt_fivem_priority()))
                        self.refresh_evt.set()

                    threading.Thread(target=work, daemon=True).start()
            err = st.get("error")
            if err and err != self._last_err:
                self._log("[สถานะ] " + err)
            self._last_err = err
        self._refresh_list()

    # ---------------- ล็อก ----------------
    def _build_log_page(self, parent):
        p = tk.Frame(parent, bg=BG)
        self.log_text = tk.Text(p, bg=PANEL, fg="#cfd8dc", font=("Consolas", 10), relief="flat", bd=0,
                                highlightthickness=1, highlightbackground=BORDER, padx=12, pady=10, wrap="word")
        self.log_text.pack(fill="both", expand=True, pady=(0, 10))
        return p

    def _log(self, text):
        self.log_text.insert("end", time.strftime("[%H:%M:%S] ") + text + "\n")
        self.log_text.see("end")
        self.hint.set(text[:110])

    # ---------------- หน้า: มอนิเตอร์ปิง ----------------
    def _build_monitor_page(self, parent):
        p = tk.Frame(parent, bg=BG)
        row = tk.Frame(p, bg=BG)
        row.pack(fill="x", pady=(0, 10))
        tk.Label(row, text="SERVER IP / DOMAIN", bg=BG, fg=MUTED, font=fnt(8, True)).pack(side="left", padx=(4, 8))
        tk.Entry(row, textvariable=self.host_var, bg=PANEL, fg=TEXT, insertbackground=TEXT, relief="flat",
                 font=fnt(11), width=24, highlightthickness=2, highlightbackground=BORDER,
                 highlightcolor=BORDER_HI).pack(side="left", ipady=6)
        tk.Label(row, text="ทุก (วินาที)", bg=BG, fg=MUTED, font=fnt(9)).pack(side="left", padx=(14, 6))
        tk.Spinbox(row, from_=0.5, to=10, increment=0.5, textvariable=self.interval_var, width=4, bg=PANEL,
                   fg=TEXT, insertbackground=TEXT, relief="flat", font=fnt(11), buttonbackground=PANEL,
                   highlightthickness=2, highlightbackground=BORDER).pack(side="left", ipady=5)
        self.btn_start = RoundButton(row, "▶  เริ่มวัดปิง", self.toggle_ping, width=150, height=40, primary=True)
        self.btn_start.pack(side="left", padx=(16, 8))
        RoundButton(row, "ล้างสถิติ", self.reset_stats, width=100, height=40).pack(side="left")

        tk.Label(p, text="ใส่ IP ของเซิร์ฟเวอร์ FiveM ที่เล่น (ถ้าเซิร์ฟบล็อก ICMP ให้ลอง 1.1.1.1 เพื่อดูคุณภาพเน็ตของคุณเอง)",
                 bg=BG, fg=MUTED, font=fnt(9), anchor="w").pack(fill="x", padx=4, pady=(0, 8))

        self.stats_cv = tk.Canvas(p, height=86, bg=BG, highlightthickness=0, bd=0)
        self.stats_cv.pack(fill="x", pady=(0, 8))
        self.stats_cv.bind("<Configure>", lambda e: self._draw_stats())

        tk.Label(p, textvariable=self.verdict, bg=BG, fg=TEXT, font=fnt(10, True), anchor="w",
                 justify="left", wraplength=760).pack(fill="x", padx=4, pady=(0, 8))

        self.mon_graph = tk.Canvas(p, height=250, bg=BG, highlightthickness=0, bd=0)
        self.mon_graph.pack(fill="x")
        self.mon_graph.bind("<Configure>", lambda e: self._draw_monitor_graph())

        bt = tk.Frame(p, bg=BG)
        bt.pack(fill="x", pady=10)
        self.btn_trace = RoundButton(bt, "Traceroute (หา hop ที่ช้า)", self.run_traceroute, width=240, height=40)
        self.btn_trace.pack(side="left")
        self.trace_log = tk.Text(p, height=8, bg=PANEL, fg="#cfd8dc", font=("Consolas", 9), relief="flat",
                                 highlightthickness=1, highlightbackground=BORDER, padx=10, pady=8)
        self.trace_log.pack(fill="both", expand=True, pady=(0, 10))
        return p

    def _draw_stats(self):
        c = self.stats_cv
        c.delete("all")
        w = max(c.winfo_width(), 600)
        labels = [("now", "ล่าสุด"), ("avg", "เฉลี่ย"), ("min", "ต่ำสุด"), ("max", "สูงสุด"),
                  ("jitter", "Jitter"), ("loss", "Packet loss")]
        gap = 10
        cw = (w - gap * (len(labels) - 1) - 4) / len(labels)
        for i, (k, lab) in enumerate(labels):
            x = 2 + i * (cw + gap)
            rrect(c, x, 2, x + cw, 82, 14, fill=CARD, outline=BORDER, width=2)
            c.create_text(x + 16, 24, text=lab, anchor="w", fill=MUTED, font=fnt(9, True))
            c.create_text(x + 16, 56, text=self.stat_text[k], anchor="w", fill=TEXT, font=fnt(16, True))

    def _draw_monitor_graph(self):
        c = self.mon_graph
        c.delete("all")
        w, h = max(c.winfo_width(), 400), max(c.winfo_height(), 120)
        rrect(c, 2, 2, w - 2, h - 2, 16, fill=CARD, outline=BORDER, width=2)
        self._draw_graph(c, 20, 22, w - 24, h - 24, axis=True, tag="graph")

    def _draw_graph(self, c, x0, y0, x1, y1, axis, tag):
        c.delete(tag)
        vals = [v for v in self.graph_data if v is not None]
        top = max(100.0, (max(vals) * 1.2) if vals else 100.0)
        gx0 = x0
        if axis:
            gx0 = x0 + 40
            for frac in (0, 0.25, 0.5, 0.75, 1):
                y = y1 - (y1 - y0) * frac
                c.create_line(gx0 - 6, y, x1, y, fill="#202024", tags=(tag,))
                c.create_text(gx0 - 12, y, text=f"{top * frac:.0f}", anchor="e", fill=MUTED,
                              font=("Consolas", 8), tags=(tag,))
        if len(self.graph_data) < 2:
            return
        step = (x1 - gx0) / (self.HISTORY - 1)
        prev = None
        for i, v in enumerate(self.graph_data):
            x = gx0 + i * step
            if v is None:
                c.create_line(x, y0, x, y1, fill="#7f1d1d", tags=(tag,))  # เส้นแดง = แพ็กเก็ตหาย
                prev = None
                continue
            y = y1 - (y1 - y0) * (min(v, top) / top)
            color = GOOD if v < 60 else (WARN if v < 120 else BAD)
            if prev:
                c.create_line(prev[0], prev[1], x, y, fill=color, width=2, tags=(tag,))
            prev = (x, y)

    def toggle_ping(self):
        if self.running:
            self.running = False
            self._sync_ping_buttons()
            return
        host = self.host_var.get().strip()
        if not host:
            messagebox.showwarning("ผิดพลาด", "กรุณาใส่ IP หรือโดเมน")
            return
        try:
            interval = max(0.3, float(self.interval_var.get()))
        except ValueError:
            interval = 1.0
        self.running = True
        self._sync_ping_buttons()
        threading.Thread(target=self._ping_loop, args=(host, interval), daemon=True).start()

    def _ping_loop(self, host, interval):
        while self.running:
            t0 = time.time()
            self.q.put(("ping", ping_once(host)))
            time.sleep(max(0, interval - (time.time() - t0)))

    def _sync_ping_buttons(self):
        self.btn_start.set_text("■  หยุด" if self.running else "▶  เริ่มวัดปิง")
        self.btn_card_ping.set_text("■  หยุด" if self.running else "▶  เริ่มวัดปิง")

    def reset_stats(self):
        self.samples.clear()
        self.graph_data.clear()
        for k in self.stat_text:
            self.stat_text[k] = "-"
        self.verdict.set("ล้างสถิติแล้ว")
        self._redraw_ping()

    def run_traceroute(self):
        host = self.host_var.get().strip()
        if not host:
            return
        self.btn_trace.set_enabled(False)
        self.trace_log.insert("end", f"--- traceroute {host} (อาจใช้เวลา 1-2 นาที) ---\n")

        def work():
            if IS_WINDOWS:
                args = ["tracert", "-d", "-h", "20", "-w", "1500", host]
            else:
                args = ["traceroute", "-n", "-m", "20", host]
            _, out = run_cmd(args, timeout=180)
            self.q.put(("trace", out))

        threading.Thread(target=work, daemon=True).start()

    @staticmethod
    def _verdict_text(s):
        if "avg" not in s:
            return "⚠ ไม่มีการตอบกลับเลย (เซิร์ฟเวอร์อาจบล็อก ICMP หรือเน็ตหลุด)"
        avg, jit, loss = s["avg"], s["jitter"], s["loss_pct"]
        tips = []
        if loss >= 2:
            tips.append("Packet loss สูง → ลองใช้สาย LAN / เช็คสัญญาณ / โทรหา ISP")
        if jit >= 15:
            tips.append("Jitter สูง → มีโปรแกรมแย่งแบนด์วิดท์ หรือ Wi-Fi ไม่นิ่ง")
        if avg >= 120:
            tips.append("ปิงสูง → เซิร์ฟเวอร์อาจไกล ลองเปรียบเทียบกับเซิร์ฟในเอเชีย + ดู traceroute")
        if tips:
            return "⚠ " + " | ".join(tips)
        return "✔ คุณภาพดีมาก" if avg < 50 else "✔ ใช้งานได้ปกติ"

    def _update_stats(self):
        s = calc_stats(list(self.samples))
        if not s:
            return
        last = self.samples[-1]
        self.stat_text["now"] = "หาย" if last is None else f"{last:.0f} ms"
        self.stat_text["loss"] = f"{s['loss_pct']:.1f}%"
        if "avg" in s:
            self.stat_text["avg"] = f"{s['avg']:.0f} ms"
            self.stat_text["min"] = f"{s['min']:.0f} ms"
            self.stat_text["max"] = f"{s['max']:.0f} ms"
            self.stat_text["jitter"] = f"{s['jitter']:.1f} ms"
        self.verdict.set(self._verdict_text(s))
        self._last_stats = s

    def _redraw_ping(self):
        self._draw_stats()
        self._draw_monitor_graph()
        self._draw_ping_card()

    # ---------------- หน้า: โปรเซส ----------------
    def _build_procs_page(self, parent):
        p = tk.Frame(parent, bg=BG)
        tk.Label(p, text="โปรแกรมที่กิน RAM — ปิดเพื่อเพิ่มทรัพยากรให้เกม (โปรเซสระบบ/ไดรเวอร์/FiveM ถูกซ่อนไว้กันปิดพลาด)",
                 bg=BG, fg=MUTED, font=fnt(9), anchor="w").pack(fill="x", padx=4, pady=(0, 8))
        cols = ("name", "pid", "mem", "cpu")
        self.proc_tree = ttk.Treeview(p, columns=cols, show="headings", selectmode="extended",
                                      style="Dark.Treeview")
        for c, title, w in (("name", "ชื่อโปรเซส", 260), ("pid", "PID", 80), ("mem", "RAM (MB)", 100),
                            ("cpu", "CPU สะสม (วินาที)", 150)):
            self.proc_tree.heading(c, text=title)
            self.proc_tree.column(c, width=w, anchor="w" if c == "name" else "e")
        self.proc_tree.pack(fill="both", expand=True)
        bt = tk.Frame(p, bg=BG)
        bt.pack(fill="x", pady=10)
        RoundButton(bt, "รีเฟรชรายการ", self.refresh_procs, width=140, height=40).pack(side="left")
        RoundButton(bt, "ปิดโปรเซสที่เลือก", self.kill_selected, width=170, height=40,
                    primary=True).pack(side="left", padx=10)
        return p

    def refresh_procs(self):
        if IS_WINDOWS:
            threading.Thread(target=lambda: self.q.put(("procs", list_heavy_processes())), daemon=True).start()

    def kill_selected(self):
        items = [(int(self.proc_tree.set(i, "pid")), self.proc_tree.set(i, "name"))
                 for i in self.proc_tree.selection()]
        if not items:
            messagebox.showinfo("แจ้งเตือน", "ยังไม่ได้เลือกโปรเซส")
            return
        if not messagebox.askyesno("ยืนยัน", f"ปิด {len(items)} โปรเซส?\nงานที่ยังไม่บันทึกในโปรแกรมนั้นจะหายไป"):
            return

        def work():
            self.q.put(("log", kill_processes(items)))
            self.q.put(("procs", list_heavy_processes()))

        threading.Thread(target=work, daemon=True).start()

    # ---------------- แผงด้านขวา ----------------
    def _build_right_panel(self):
        self.banner = tk.Canvas(self.right, width=320, height=176, bg=BG, highlightthickness=0, bd=0)
        self.banner.pack(pady=(0, 12))
        self.specs_cv = tk.Canvas(self.right, width=320, height=222, bg=BG, highlightthickness=0, bd=0)
        self.specs_cv.pack(pady=(0, 12))
        self.ping_cv = tk.Canvas(self.right, width=320, height=206, bg=BG, highlightthickness=0, bd=0)
        self.ping_cv.pack()
        self._draw_banner()
        self._draw_specs()
        rrect(self.ping_cv, 2, 2, 318, 204, 18, fill=CARD, outline=BORDER, width=2)
        self.btn_card_ping = RoundButton(self.ping_cv, "▶  เริ่มวัดปิง", self.toggle_ping, width=284, height=36,
                                         primary=True, bg=CARD)
        self.ping_cv.create_window(18, 160, anchor="nw", window=self.btn_card_ping)
        self._draw_ping_card()

    def _draw_banner(self):
        c = self.banner
        c.delete("all")
        W, H = 320, 176
        rrect(c, 2, 2, W - 2, H - 2, 18, fill="#0c0c0e", outline=BORDER, width=2)
        for gx in range(20, W - 10, 28):
            c.create_line(gx, 14, gx, H - 14, fill="#17171a")
        for gy in range(20, H - 10, 28):
            c.create_line(14, gy, W - 14, gy, fill="#17171a")
        cx, cy = 252, 56
        for r in (44, 32, 20):
            c.create_oval(cx - r, cy - r, cx + r, cy + r, outline="#3a3a40")
        c.create_line(cx - 44, cy, cx + 44, cy, fill="#3a3a40")
        c.create_line(cx, cy - 44, cx, cy + 44, fill="#3a3a40")
        c.create_oval(cx - 16, cy - 44, cx + 16, cy + 44, outline="#3a3a40")
        nodes = [(cx - 30, cy - 24), (cx + 34, cy - 14), (cx + 8, cy + 32), (cx - 36, cy + 16)]
        for a, b in zip(nodes, nodes[1:] + nodes[:1]):
            c.create_line(a[0], a[1], b[0], b[1], fill="#8d8d96")
        for nx, ny in nodes:
            c.create_oval(nx - 3, ny - 3, nx + 3, ny + 3, fill=TEXT, outline="")
        c.create_text(22, 96, text="FIVEM", anchor="w", fill=TEXT, font=(FONT, 34, "bold italic"))
        c.create_text(24, 130, text="PING HELPER", anchor="w", fill="#b8b8c0", font=fnt(15, True))
        c.create_text(24, 154, text="วัดปิง • ปรับแต่ง • ย้อนกลับได้", anchor="w", fill=MUTED, font=fnt(9))
        c.create_text(W - 18, 154, text=f"v{APP_VERSION}", anchor="e", fill=MUTED, font=fnt(9, True))

    def _draw_specs(self):
        c = self.specs_cv
        c.delete("all")
        rrect(c, 2, 2, 318, 220, 18, fill=CARD, outline=BORDER, width=2)
        c.create_text(22, 24, text="PC SPECS", anchor="w", fill=TEXT, font=fnt(9, True))
        f = tkfont.Font(font=fnt(10, True))
        y = 44
        for key, label in (("cpu", "CPU"), ("gpu", "GPU"), ("ram", "RAM"), ("os", "OS")):
            rrect(c, 20, y + 2, 52, y + 34, 8, fill="#17171a", outline=BORDER, width=1)
            c.create_text(36, y + 18, text=label, fill=MUTED, font=fnt(7, True))
            c.create_text(64, y + 7, text=label, anchor="w", fill=MUTED, font=fnt(8))
            c.create_text(64, y + 25, text=fit_text(self.specs.get(key, "…"), f, 236), anchor="w",
                          fill=TEXT, font=f)
            y += 42

    def _draw_ping_card(self):
        c = self.ping_cv
        c.delete("dyn")
        s = getattr(self, "_last_stats", None)
        last = self.samples[-1] if self.samples else None
        if not self.samples:
            big, color = "-- ms", MUTED
        elif last is None:
            big, color = "หาย", BAD
        else:
            big, color = f"{last:.0f} ms", GOOD if last < 60 else (WARN if last < 120 else BAD)
        c.create_text(22, 24, text="LIVE PING", anchor="w", fill=TEXT, font=fnt(9, True), tags=("dyn",))
        c.create_text(298, 24, text=self.host_var.get()[:24], anchor="e", fill=MUTED, font=fnt(8), tags=("dyn",))
        c.create_text(22, 56, text=big, anchor="w", fill=color, font=fnt(24, True), tags=("dyn",))
        if s and "avg" in s:
            sub = f"เฉลี่ย {s['avg']:.0f} | Jitter {s['jitter']:.1f} | Loss {s['loss_pct']:.1f}%"
        else:
            sub = "ยังไม่มีข้อมูล"
        c.create_text(22, 88, text=sub, anchor="w", fill=MUTED, font=fnt(9), tags=("dyn",))
        self._draw_graph(c, 22, 104, 298, 148, axis=False, tag="dyn")

    # ---------------- คิวข้อความจากเธรด ----------------
    def _poll_queue(self):
        try:
            while True:
                kind, data = self.q.get_nowait()
                if kind == "ping":
                    self.samples.append(data)
                    self.graph_data.append(data)
                    self._update_stats()
                    self._redraw_ping()
                elif kind == "trace":
                    self.trace_log.insert("end", data.strip() + "\n")
                    self.trace_log.see("end")
                    self.btn_trace.set_enabled(True)
                elif kind == "adapters":
                    self.adapter_cb["values"] = data
                    if data:
                        self.adapter_var.set(data[0])
                        self._set_adapter(data[0])
                elif kind == "status":
                    self._apply_status(data)
                elif kind == "specs":
                    self.specs = data
                    self._draw_specs()
                elif kind == "procs":
                    self.proc_tree.delete(*self.proc_tree.get_children())
                    for p in data:
                        self.proc_tree.insert("", "end", values=(p.get("Name"), p.get("Id"), p.get("MemMB"), p.get("Cpu")))
                elif kind == "log":
                    self._log(data)
                elif kind == "update_info":
                    info, err = data
                    if err:
                        self._log(err)
                    elif info:
                        self.update_info = info
                        self._log(f"พบเวอร์ชันใหม่ v{info['version']} (ตอนนี้ v{APP_VERSION})" + (f" — {info['notes']}" if info["notes"] else ""))
                        if can_self_update() and not self.busy:
                            self._install_update_async(info)
                        else:
                            self._set_pill(self._base_pill())
                elif kind == "restart":
                    self.restart_app()
                    return
                elif kind == "done":
                    self.busy = False
                    self._force_sync = True
                    for it in self.items:
                        if it["kind"] == "action":
                            self.desired[it["id"]] = False
                    self._set_pill(self._base_pill())
                    self.refresh_evt.set()
                    self._refresh_list(force=True)
        except queue.Empty:
            pass
        self.after(100, self._poll_queue)


def main():
    App().mainloop()


if __name__ == "__main__":
    main()
