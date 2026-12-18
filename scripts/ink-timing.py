"""Compare local InkPage diagnostic ZIPs without extracting or printing note content."""
import argparse
import json
import math
import re
import zipfile
from bisect import bisect_left
from collections import defaultdict


def percentile(values, q):
    return sorted(values)[math.ceil(len(values) * q) - 1]


def analyze(archive):
    with zipfile.ZipFile(archive) as data:
        lines = data.read("diagnostics.txt").decode("utf-8-sig").splitlines()
        saves = sorted(row["uptimeMS"] for row in json.loads(data.read("events.json"))
                       if row["action"] == "persist" and row["result"] == "ok")
    version = re.search(r"InkPage ([\d.]+) \((\d+)\)", lines[0])
    hz = re.search(r"maxHz=(\d+)", lines[1])
    if not version or not hz:
        raise ValueError("Unsupported diagnostic header")
    print(f"## InkPage {version[1]} Build {version[2]} · {hz[1]} Hz")
    rows = defaultdict(list)
    for line in lines:
        match = re.match(r"(\d+) (board|pdf) (\w+) points=", line)
        if not match:
            continue
        fields = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", line)}
        end = int(match[1])
        # Millisecond timestamps are truncated, allow one millisecond at both ends.
        index = bisect_left(saves, end - fields["duration_ms"] - 1)
        fields["save"] = index < len(saves) and saves[index] < end + 1
        rows[match[2], match[3]].append(fields)
    if not rows:
        raise ValueError("No timed gestures")
    print("\n|画布 / 工具|手势数|采样点最多|最大间隔 ms|连续超预算最多|绘制 P95 超预算|采样至绘制峰值 P95 ms|")
    print("|---|---:|---:|---:|---:|---:|---:|")
    for key, group in sorted(rows.items()):
        latency = [g["sample_to_draw_max_us"]/1000 for g in group if g.get("sample_to_draw_max_us", 0)]
        delay = f"{percentile(latency, .95):.2f}" if latency else "无记录"
        over = sum(g["draw_p95_us"] > g["budget_us"] for g in group)
        print(f"|{' / '.join(key)}|{len(group)}|{max(g['points'] for g in group)}|"
              f"{max(g['max_gap_ms'] for g in group)}|{max(g['worst_gap_streak'] for g in group)}|{over}|{delay}|")
    writing = [g for (_, tool), group in rows.items() if tool in ("fountainPen", "ballpoint", "pencil") for g in group]
    for label, group in (("所有书写", writing), ("至少 100 点", [g for g in writing if g["points"] >= 100]),
                         ("保存完成落在书写期间", [g for g in writing if g["save"]]),
                         ("书写期间未记录保存完成", [g for g in writing if not g["save"]])):
        if group:
            missed = [g for g in group if g["worst_gap_streak"] > 0]
            print(f"\n- {label}共 {len(group)} 笔，有 {len(missed)} 笔显示回调间隔超过目标帧周期的 1.5 倍。"
                  f"其中 {sum(g['max_draw_ms']*1000 >= g['budget_us'] for g in missed)} 笔记录的最大绘制毫秒整数值已超过帧预算。")
    print("\n时间重叠不能证明因果。显示回调不等同于物理刷新，采样至绘制不含屏幕呈现。不同机型和笔画长度需分开比较。\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archives", nargs="+")
    for path in parser.parse_args().archives:
        analyze(path)
