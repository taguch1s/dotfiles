#!/usr/bin/env python3
"""監督役の自動要約の試行と、作り直しの形の監督役を比べる数字を出す（Issue #88 作業 3）。

比べ方の決まり（どのセッションを基準にするか、訂正の数え方）は docs/compact-trial.md。
このスクリプトは数字と、訂正を数えるための「ユーザーの行」の一覧を出すだけで、良し悪しは書かない。

  python3 .bin/compact-trial-compare.py [--trial <transcript.jsonl>] [--baseline <transcript.jsonl> ...]
      [--baseline-days 7] [--any-model] [--weights k=v,...] [--projects <dir>]

- 試行のセッション: --trial、無ければ --projects の中で最初の人の発言が試行の印で始まる最新の transcript。
- 基準のセッション: --baseline、無ければ --projects の中で、試行でなく、試行の始まりより前の --baseline-days 日に
  始まり、本体のモデル（いちばん多い物）が試行と同じ transcript（--any-model でモデルを問わない）。
- 費用は claude-token-metrics と同じ読み方（requestId で重複を除く、本体・sidechain・subagents の全部）と、
  両方に同じ重み（claude-token-metrics の既定 < 設定ファイル < --weights）で出す。
"""

from __future__ import annotations

import argparse
import datetime as dt
import importlib.machinery
import importlib.util
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STARTUP_GAP = 120  # 秒
TRIAL_MARKER = "【自動要約の試行】"  # hc-supervisor の trial_marker と同じ
# 起動・作り直しの依頼（仕事の入力に数えない）。hc-supervisor の start_request・restart_request・limit_request。
STARTUP_PREFIXES = ("監督を開始してください", "システムプロンプトの監督役の", "【再起動の準備】", "【上限で作り直し】",
                    TRIAL_MARKER)
# ハーネスが入れる行（人の入力でも、ほかのセッションからの入力でもない）。
SYSTEM_PREFIXES = ("<task-notification>", "<command-name>", "<local-command", "[Request interrupted")
# 訂正の候補の目印（数えるのは人の判断。docs/compact-trial.md の「訂正の数え方」）。
CORRECTION_HINT = re.compile(
    r"違う|ちがう|chigau|tigau|消えた|kieta|何回も|nankaimo|言って(ます|る)|itte(masu|ru)|"
    r"そうじゃな|sou ?ja ?nai|間違|machiga|matiga|直して|naoshite|naosite|さっき|sakki|前に|mae ni|"
    r"忘れ|wasure|聞いて(ない|ません)|kiite(nai|masen)|\?$|？$",
    re.IGNORECASE,
)


def load_metrics():
    path = ROOT / ".local" / "bin" / "claude-token-metrics"
    loader = importlib.machinery.SourceFileLoader("claude_token_metrics", str(path))
    spec = importlib.util.spec_from_loader("claude_token_metrics", loader)
    module = importlib.util.module_from_spec(spec)
    sys.modules["claude_token_metrics"] = module
    loader.exec_module(module)
    return module


def default_projects() -> Path:
    cwd = str(Path.home() / ".local" / "share" / "hc-supervisor")
    return Path.home() / ".claude" / "projects" / re.sub(r"[^A-Za-z0-9]", "-", cwd)


def human_text(line: dict) -> str | None:
    """人の発言の行（ツール結果・meta・要約でない user 行）の本文。そうでなければ None。"""
    if line.get("type") != "user" or line.get("isSidechain") or line.get("isMeta") or line.get("isCompactSummary"):
        return None
    content = (line.get("message") or {}).get("content")
    if isinstance(content, list):
        if any(isinstance(block, dict) and block.get("type") == "tool_result" for block in content):
            return None
        return "\n".join(block.get("text", "") for block in content
                         if isinstance(block, dict) and block.get("type") == "text").strip()
    return content.strip() if isinstance(content, str) else None


def is_trial_first(first: str) -> bool:
    """最初の発言が試行の印で始まるか。テンプレートから起動したときは、テンプレートの本文（1 段落）が空行を
    挟んで前に付くので、2 段落目の頭も見る（claude-context-guard の starts_request と同じ）。"""
    body = re.sub(r"^<hc[^>]*>", "", first.strip()).strip()
    return body.startswith(TRIAL_MARKER) or body.partition("\n\n")[2].lstrip().startswith(TRIAL_MARKER)


def classify(text: str, first: bool) -> str:
    body = re.sub(r"^<hc[^>]*>", "", text).lstrip()
    if first or body.startswith(STARTUP_PREFIXES):
        return "startup"
    if text.startswith(SYSTEM_PREFIXES):
        return "system"
    if text.startswith("<hc"):
        return "hc"
    return "user"


def parse_time(value: str | None) -> dt.datetime | None:
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")) if value else None
    except ValueError:
        return None


def read(path: Path, ctm, weights: dict) -> dict:
    transcript, streams, _ = ctm.read_session(path)
    requests = [request for _, _, stream in streams for request in stream.requests]
    main_requests = streams[0][2].requests
    models: dict[str, int] = {}
    for request in main_requests:
        models[request["model"]] = models.get(request["model"], 0) + 1
    lines = {"startup": 0, "system": 0, "hc": 0, "user": 0}
    user_lines, compactions, pre, post, first = [], 0, 0, 0, None
    with path.open(encoding="utf-8", errors="replace") as handle:
        for raw in handle:
            try:
                line = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(line, dict):
                continue
            if line.get("type") == "system" and line.get("subtype") == "compact_boundary" and not line.get("isSidechain"):
                compactions += 1
                meta = line.get("compactMetadata") or {}
                pre += meta.get("preTokens") or 0
                post += meta.get("postTokens") or 0
                continue
            text = human_text(line)
            if text is None:
                continue
            kind = classify(text, first is None)
            if first is None:
                first = text
            lines[kind] += 1
            if kind == "user":
                user_lines.append((line.get("timestamp") or "", text))
    times = [t for t in (parse_time(value) for value in transcript.timestamps) if t]
    base = ctm.l0(requests, weights)
    # 起動のターン: 本体の要求の、最初に STARTUP_GAP 秒以上の間が空くまで（Issue #87 の「起動のターン」と同じ）。
    startup = len(main_requests)
    stamps = [parse_time(request.get("timestamp")) for request in main_requests]
    for index in range(1, len(stamps)):
        if stamps[index] and stamps[index - 1] and (stamps[index] - stamps[index - 1]).total_seconds() >= STARTUP_GAP:
            startup = index
            break
    return {
        "path": path, "session": transcript.session_id or path.stem, "first": first or "",
        "start": min(times) if times else None, "end": max(times) if times else None,
        "model": max(models, key=models.get) if models else "unknown",
        "requests": len(requests), "main_requests": len(main_requests),
        "max_context": max((request["context"] for request in main_requests), default=0),
        "tokens": base["tokens"], "cost": base["weighted_cost"], "lines": lines, "user_lines": user_lines,
        "startup_requests": startup, "work_requests": len(main_requests) - startup,
        "startup_cost": ctm.l0(main_requests[:startup], weights)["weighted_cost"],
        "compactions": compactions, "compact_pre": pre, "compact_post": post,
    }


def total(sessions: list[dict], ctm) -> dict:
    keys = ctm.TOKEN_KEYS
    result = {"sessions": len(sessions), "tokens": {key: sum(s["tokens"][key] for s in sessions) for key in keys}}
    for key in ("requests", "cost", "compactions", "compact_pre", "compact_post", "startup_requests", "work_requests",
                "startup_cost"):
        result[key] = sum(s[key] for s in sessions)
    result["lines"] = {kind: sum(s["lines"][kind] for s in sessions) for kind in ("startup", "system", "hc", "user")}
    result["hours"] = sum((s["end"] - s["start"]).total_seconds() / 3600 for s in sessions if s["start"] and s["end"])
    result["inputs"] = result["lines"]["hc"] + result["lines"]["user"]
    return result


def ratio(numerator: float, denominator: float) -> str:
    return f"{numerator / denominator:,.0f}" if denominator else "-"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="監督役の自動要約の試行と作り直しの形を比べる数字を出す")
    parser.add_argument("--trial", type=Path)
    parser.add_argument("--baseline", type=Path, nargs="+")
    parser.add_argument("--baseline-days", type=float, default=7)
    parser.add_argument("--any-model", action="store_true")
    parser.add_argument("--weights")
    parser.add_argument("--projects", type=Path, default=None)
    args = parser.parse_args(argv)
    ctm = load_metrics()
    weights, source = ctm.load_weights(args.weights)
    projects = args.projects or default_projects()

    if args.trial:
        trial = read(args.trial, ctm, weights)
    else:
        candidates = [read(path, ctm, weights) for path in sorted(projects.glob("*.jsonl"))]
        trials = [s for s in candidates if is_trial_first(s["first"])]
        if not trials:
            print(f"試行のセッションが見つかりません（{projects} に、最初の発言が {TRIAL_MARKER} で始まる transcript が無い）。",
                  file=sys.stderr)
            return 1
        trial = max(trials, key=lambda s: s["start"] or dt.datetime.min.replace(tzinfo=dt.timezone.utc))
    if args.baseline:
        baseline = [read(path, ctm, weights) for path in args.baseline]
        rule = "--baseline で指定"
    else:
        if trial["start"] is None:
            print("試行のセッションの始まりの時刻が読めません。--baseline で基準を指定してください。", file=sys.stderr)
            return 1
        since = trial["start"] - dt.timedelta(days=args.baseline_days)
        pool = candidates if not args.trial else [read(path, ctm, weights) for path in sorted(projects.glob("*.jsonl"))]
        baseline = [s for s in pool if s["path"] != trial["path"] and s["start"] and since <= s["start"] < trial["start"]
                    and not is_trial_first(s["first"]) and s["requests"]
                    and (args.any_model or s["model"] == trial["model"])]
        rule = (f"試行の始まりより前の {args.baseline_days:g} 日に始まった作り直しの形のセッション"
                + ("" if args.any_model else f"、モデル {trial['model']}"))
    baseline.sort(key=lambda s: s["start"] or dt.datetime.min.replace(tzinfo=dt.timezone.utc))

    print("重み（両方に同じ）: " + ", ".join(f"{k}={v:g}" for k, v in weights.items()) + f"（出所: {source}）")
    print(f"試行: {trial['session']} {trial['model']} {trial['start']}〜{trial['end']} {trial['path']}")
    print(f"基準: {len(baseline)} セッション（{rule}）")
    forms = [("trial", total([trial], ctm)), ("baseline", total(baseline, ctm))]

    print("\n== 生の数字 ==")
    head = ["form", "sessions", "hours", "requests", "startup_requests", "work_requests", "inputs", "user_lines",
            "hc_lines", "input", "cache_creation_5m", "cache_creation_1h", "cache_read", "output",
            "compactions", "compact_pre_tokens", "compact_post_tokens"]
    print("\t".join(head))
    for name, t in forms:
        print("\t".join(str(v) for v in [
            name, t["sessions"], f"{t['hours']:.1f}", t["requests"], t["startup_requests"], t["work_requests"],
            t["inputs"], t["lines"]["user"], t["lines"]["hc"], t["tokens"]["input"], t["tokens"]["cache_creation_5m"],
            t["tokens"]["cache_creation_1h"], t["tokens"]["cache_read"], t["tokens"]["output"],
            t["compactions"], t["compact_pre"], t["compact_post"]]))

    print("\n== セッションごと ==")
    print("form\tsession\tstart\tmodel\trequests\twork_requests\tinputs\tmax_context\tcompactions\tweighted_cost")
    for name, sessions in (("trial", [trial]), ("baseline", baseline)):
        for s in sessions:
            print(f"{name}\t{s['session'][:8]}\t{s['start']:%m-%d %H:%M}\t{s['model']}\t{s['requests']}\t"
                  f"{s['work_requests']}\t{s['lines']['hc'] + s['lines']['user']}\t{s['max_context']}\t"
                  f"{s['compactions']}\t{s['cost']:,.0f}")

    print("\n== 同じ重みでの費用 ==")
    print("form\tweighted_cost\tstartup_cost\tper_work_request\tcompact_estimate\tper_work_request_with_estimate"
          "\tper_input")
    for name, t in forms:
        # 自動要約の要求は transcript に usage が残らないので、別の列に見積もる（docs/compact-trial.md）。
        estimate = t["compact_pre"] * weights["cache_read"] + t["compact_post"] * weights["output"]
        print(f"{name}\t{t['cost']:,.0f}\t{t['startup_cost']:,.0f}\t{ratio(t['cost'], t['work_requests'])}\t"
              f"{estimate:,.0f}\t{ratio(t['cost'] + estimate, t['work_requests'])}\t{ratio(t['cost'], t['inputs'])}")

    print("\n== ユーザーの行（訂正の候補。* は目印に当たった行。件数は人が数える: docs/compact-trial.md） ==")
    for name, sessions in (("trial", [trial]), ("baseline", baseline)):
        hits = 0
        print(f"-- {name}")
        for s in sessions:
            for timestamp, text in s["user_lines"]:
                flat = " ".join(text.split())
                hit = bool(CORRECTION_HINT.search(flat))
                hits += hit
                print(f"{'*' if hit else ' '} {timestamp[:16]} {s['session'][:8]} 「{flat[:200]}」")
        lines = sum(s["lines"]["user"] for s in sessions)
        print(f"-- {name}: ユーザーの行 {lines}、目印に当たった行 {hits}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
