#!/usr/bin/env python3
"""手動のトピックのセッションの試行で、形 A（handoff で作り直す）と形 B（自動要約で続ける）を比べる数字を出す（Issue #95）。

目標の記録（claude-topic-goal が書く <状態>/topic/goals/*.json）から、目標ごとに transcript を集め、
.bin/compact-trial-compare.py と同じ読み方（claude-token-metrics の requestId で重複を除く、本体・sidechain・
subagents の全部、同じ重み）で数える。良し悪しは書かない。比べ方は docs/topic-sessions.md の「比べ方」。

  python3 .bin/topic-trial-compare.py [--state <dir>] [--weights k=v,...] [--include-active]

- 対象: 終わった目標（届いた・届かない・作り直しの上限・ユーザーが外した）。--include-active で進行中も入れる。
- 形ごとに: 目標の数、届いた数、作り直しの回数、自動要約の回数、トークンの種類ごとの合計、費用、目標あたりの費用、
  止まった回数（ユーザーが打った行の数。止まったセッションにユーザーが答えた回数）。
- 最後に、訂正を数えるための「ユーザーの行」の一覧（形・目標ごと）を出す。
"""

from __future__ import annotations

import argparse
import importlib.machinery
import importlib.util
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODES = {"A": "形 A（handoff で作り直す）", "B": "形 B（自動要約で続ける）"}


def load_compare():
    path = ROOT / ".bin" / "compact-trial-compare.py"
    loader = importlib.machinery.SourceFileLoader("compact_trial_compare", str(path))
    spec = importlib.util.spec_from_loader("compact_trial_compare", loader)
    module = importlib.util.module_from_spec(spec)
    sys.modules["compact_trial_compare"] = module
    loader.exec_module(module)
    return module


def default_state() -> Path:
    return Path.home() / ".local" / "state" / "hc-claude" / "topic"


def load_records(state: Path, include_active: bool) -> list[dict]:
    records = []
    for path in sorted((state / "goals").glob("*.json")):
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(record, dict) or record.get("mode") not in MODES:
            continue
        if record.get("status") == "active" and not include_active:
            continue
        records.append(record)
    return records


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="トピックのセッションの形 A と形 B を比べる数字を出す")
    parser.add_argument("--state", type=Path, default=None)
    parser.add_argument("--weights")
    parser.add_argument("--include-active", action="store_true")
    args = parser.parse_args(argv)
    compare = load_compare()
    ctm = compare.load_metrics()
    weights, source = ctm.load_weights(args.weights)
    records = load_records(args.state or default_state(), args.include_active)
    if not records:
        print("比べる目標の記録がありません（終わった目標が無い。進行中も見るなら --include-active）。", file=sys.stderr)
        return 1

    print(f"重み: {source}")
    goals = {mode: [] for mode in MODES}
    for record in records:
        sessions = [compare.read(Path(p), ctm, weights) for p in record.get("transcripts", []) if Path(p).is_file()]
        goals[record["mode"]].append((record, sessions))

    print("\n## 形ごと（生の数字）")
    keys = ctm.TOKEN_KEYS
    print("| 形 | 目標 | 届いた | 届かない | 上限で止まった | 作り直し | 自動要約 | セッション | 要求 | "
          + " | ".join(keys) + " | 費用 | 目標あたりの費用 | 止まった回数 |")
    print("|" + " --- |" * (13 + len(keys)))
    for mode, items in goals.items():
        sessions = [s for _, ss in items for s in ss]
        result = compare.total(sessions, ctm) if sessions else None
        statuses = [r.get("status") for r, _ in items]
        tokens = " | ".join(f"{result['tokens'][k]:,}" if result else "0" for k in keys)
        cost = result["cost"] if result else 0
        print(f"| {MODES[mode]} | {len(items)} | {statuses.count('reached')} | {statuses.count('failed')} | "
              f"{statuses.count('capped')} | {sum(r.get('rollovers', 0) for r, _ in items)} | "
              f"{result['compactions'] if result else 0} | {len(sessions)} | {result['requests'] if result else 0} | "
              f"{tokens} | {cost:,.0f} | {compare.ratio(cost, len(items))} | "
              f"{result['lines']['user'] if result else 0} |")

    print("\n## 目標ごと")
    print("| 形 | 目標 | 状態 | 作り直し | セッション | 費用 | 止まった回数 |")
    print("| --- | --- | --- | --- | --- | --- | --- |")
    for mode, items in goals.items():
        for record, sessions in items:
            cost = sum(s["cost"] for s in sessions)
            users = sum(s["lines"]["user"] for s in sessions)
            print(f"| {mode} | {record.get('goal', '')[:60]} | {record.get('status')} | {record.get('rollovers', 0)} | "
                  f"{len(sessions)} | {cost:,.0f} | {users} |")

    print("\n## ユーザーの行（訂正を数えるための一覧。`*` はよくある言い方に当たった行で、手がかりにすぎない）")
    for mode, items in goals.items():
        for record, sessions in items:
            for session in sessions:
                for stamp, text in session["user_lines"]:
                    mark = "*" if compare.CORRECTION_HINT.search(text) else " "
                    one = text.replace("\n", " ")[:200]
                    print(f"{mark} {mode} {record.get('id')} {session['session']} {stamp} {one}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
