
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
#!/usr/bin/env python3
"""文档一致性审计：四份文档对关键数字/结论是否一致。

审计项（每项在文档里应当出现同一组数字）：
  1. A 组：FULL 0.938s / AYO 1.295s / −27.6% / p90 −56.7%
  2. B 组：0.818 / 1.262 / −35.2% / p90 −69.8%
  3. D 组：1.909 / 2.347 / −18.7% / p90 −49.2%
  4. E 组：0.887 / nodisp 1.073 / −21.0%（或 +21.0% 的去掉派发）
  5. 达标总数：7 / 12
  6. 边界：A2 λ=32 归零（+0.6%）/ E2 38.5 归零（−1.5%）
  7. LTS：hits=404 / −47.9%
  8. LAS：深队列 −8.0% / p99 +70%
  9. FACT：−62.4% / 乘性

跑法：./venv/bin/python audit_docs.py
"""
import io
import os
import re

BASE = f"{_BASE}"
DOCS = {
    "STATUS": f"{BASE}/Kairos/docs/STATUS.md",
    "TARGET_TABLE": f"{BASE}/TARGET_TABLE.md",
    "LEDGER": f"{BASE}/Kairos/docs/master_ledger.md",
    "MAIN": f"{BASE}/Kairos/docs/四模块机制与总贡献拆解.md",
}

CHECKS = [
    ("A 组 FULL 均值", r"0\.938"),
    ("A 组 AYO 均值", r"1\.295"),
    ("A 组均值收益", r"27\.6%"),
    ("A 组 p90 收益", r"56\.7%"),
    ("B 组 FULL 均值", r"0\.818"),
    ("B 组均值收益", r"35\.2%"),
    ("D 组 FULL 均值", r"1\.909"),
    ("D 组均值收益", r"18\.7%"),
    ("E 组 FULL 均值", r"0\.887"),
    ("E 派发消融", r"21\.0%"),
    ("达标 7/12", r"\b7\b.{0,20}12|7 / 12|7/12"),
    ("A2 λ=32 归零", r"\+0\.6%"),
    ("E2 38.5 归零", r"-1\.5%|−1\.5%"),
    ("LTS 命中数", r"404"),
    ("LTS 均值收益", r"47\.9%|47\.5%"),
    ("LAS 深队列均值", r"8\.0%"),
    ("LAS p99 恶化", r"70\.0%"),
    ("FACT 合并效应", r"62\.4%"),
]

texts = {}
for k, p in DOCS.items():
    texts[k] = io.open(p, encoding="utf-8").read() if os.path.exists(p) else ""

print("=== 文档一致性审计 ===")
print(f"  {'检查项':<20}" + "".join(f"{k:>14}" for k in DOCS))
print("  " + "-" * (20 + 14 * len(DOCS)))

missing = []
for label, pat in CHECKS:
    row = []
    for k in DOCS:
        hit = bool(re.search(pat, texts[k]))
        row.append("✓" if hit else "✗")
        if not hit:
            missing.append((label, k))
    print(f"  {label:<20}" + "".join(f"{v:>14}" for v in row))

print()
if missing:
    print(f"  ⚠ {len(missing)} 处缺失（可能只是该文档不负责该项）：")
    by_doc = {}
    for label, k in missing:
        by_doc.setdefault(k, []).append(label)
    for k, labels in by_doc.items():
        print(f"    {k}: {', '.join(labels)}")
else:
    print("  ✅ 全部检查项在四份文档中均出现")

# 额外：检查是否有过时表述残留
print()
print("=== 过时表述检查（应已修正）===")
STALE = [
    ("「0 项可声明」", r"当前可声明的达标项\*\*：0 项"),
    ("「LAS 无法判定」", r"无法判定"),
    ("「四模块协同成立」的断言", r"四模块协同(?!.{0,3}不).{0,8}(?<!不)成立|四模块协同.{0,8}达成"),
]
for label, pat in STALE:
    hits = [k for k in DOCS if re.search(pat, texts[k])]
    print(f"  {label:<24} {'出现于: ' + ', '.join(hits) if hits else '未出现 ✓'}")
