#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
make_release.py — สร้าง latest.json สำหรับระบบอัปเดตของ FiveM Ping Helper

วิธีใช้ (ทุกครั้งที่ออกเวอร์ชันใหม่):
  1) แก้ APP_VERSION ใน fivem_ping_helper.py เช่น "2.1.0"
  2) python make_release.py --url https://raw.githubusercontent.com/<ผู้ใช้>/<repo>/main/fivem_ping_helper.py --notes "แก้บั๊ก DNS"
  3) อัปโหลด fivem_ping_helper.py และ latest.json ขึ้น repo (ไฟล์ทั้งสองต้องอัปพร้อมกัน)
ผู้ใช้ที่เปิดโปรแกรมจะได้รับอัปเดตเองอัตโนมัติ
"""
import argparse
import hashlib
import json
import re
import sys

ap = argparse.ArgumentParser()
ap.add_argument("--script", default="fivem_ping_helper.py")
ap.add_argument("--url", required=True, help="ลิงก์ HTTPS ตรงไปยังไฟล์สคริปต์ที่อัปโหลดแล้ว")
ap.add_argument("--notes", default="")
ap.add_argument("--out", default="latest.json")
a = ap.parse_args()

data = open(a.script, "rb").read()
src = data.decode("utf-8")
compile(src, a.script, "exec")  # ต้องไม่มี syntax error
m = re.search(r'^APP_VERSION\s*=\s*"([^"]+)"', src, re.M)
if not m:
    sys.exit("ไม่พบ APP_VERSION ในสคริปต์")
manifest = {"version": m.group(1), "url": a.url, "sha256": hashlib.sha256(data).hexdigest(), "notes": a.notes}
with open(a.out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, ensure_ascii=False, indent=2)
print(f"สร้าง {a.out} แล้ว: v{manifest['version']}  sha256={manifest['sha256'][:16]}…")
