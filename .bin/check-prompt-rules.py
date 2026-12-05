#!/usr/bin/env python3
"""監督役・ワーカーのプロンプトが、決まりの台帳（docs/prompt-rules.md）と一緒に変わったかを検査する。

台帳の「プロンプトの指紋」に、プロンプトごとの sha256 を書いておく。プロンプトの今の内容と
合わなければ失敗する。--update は、台帳の行を直した後に指紋だけを書き直す。
"""
import argparse
import hashlib
import re
import sys
from pathlib import Path

PROMPTS = (
    ".config/herdr-core/claude/supervisor-prompt.md",
    ".config/herdr-core/claude/worker-prompt.md",
)
LEDGER = "docs/prompt-rules.md"
LINE = re.compile(r"^(?P<name>[\w.-]+\.md) sha256=(?P<hash>\S+)$", re.M)


def digests(root: Path) -> dict:
    return {Path(p).name: hashlib.sha256((root / p).read_bytes()).hexdigest() for p in PROMPTS}


def recorded(text: str) -> dict:
    return {m["name"]: m["hash"] for m in LINE.finditer(text)}


def check(root: Path) -> list:
    """合わないプロンプトの名前を返す。"""
    rec = recorded((root / LEDGER).read_text(encoding="utf-8"))
    return [name for name, h in digests(root).items() if rec.get(name) != h]


def update(root: Path) -> None:
    path = root / LEDGER
    text = path.read_text(encoding="utf-8")
    now = digests(root)
    missing = [n for n in now if n not in recorded(text)]
    if missing:
        raise SystemExit(f"NG    {LEDGER} に指紋の行がありません: {', '.join(missing)}")
    text = LINE.sub(lambda m: f"{m['name']} sha256={now.get(m['name'], m['hash'])}", text)
    path.write_text(text, encoding="utf-8")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--update", action="store_true")
    args = ap.parse_args(argv)
    root = Path(args.root)
    if args.update:
        update(root)
        print(f"OK    {LEDGER} の指紋を書き直しました")
        return 0
    bad = check(root)
    if bad:
        print(
            f"NG    プロンプトが変わったのに {LEDGER} が直されていません: {', '.join(bad)}\n"
            f"      先に {LEDGER} の台帳の行を足すか外し（外し方・足し方は同じ文書の「外す手順」）、\n"
            f"      その後で次の 1 行で指紋を書き直してください:\n"
            f"      python3 .bin/check-prompt-rules.py --update",
            file=sys.stderr,
        )
        return 1
    print("OK    プロンプトと決まりの台帳")
    return 0


if __name__ == "__main__":
    sys.exit(main())
