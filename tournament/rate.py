#!/usr/bin/env python3
"""Compute BayesElo ratings for a fastchess PGN.

The PGN is fed to BayesElo (maximum-likelihood Elo, `mm`, with `exactdist`
confidence intervals). BayesElo only produces relative ratings, so the scale
is anchored to engines that carry a `rating=NNNN` tag in engines.conf. The
anchor closest to the target engine is used, which keeps the translation
local to the part of the rating ladder we actually care about.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path


def fail(message: str) -> None:
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(1)


def parse_engine_ratings(path: Path) -> dict[str, int]:
    """Return {engine name: nominal rating} for lines carrying rating=."""
    ratings: dict[str, int] = {}
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        name = re.search(r"(?:^|\s)name=(\S+)", line)
        rating = re.search(r"(?:^|\s)rating=(-?\d+)", line)
        if name and rating:
            ratings[name.group(1)] = int(rating.group(1))
    return ratings


def run_bayeselo(bayeselo: Path, pgn: Path, out_dir: Path) -> Path:
    """Run BayesElo in out_dir so every file name it sees is space-free."""
    raw_name = "bayeselo-ratings.txt"
    raw_path = out_dir / raw_name
    log_path = out_dir / "bayeselo.log"
    if raw_path.exists():
        raw_path.unlink()

    pgn_arg = pgn.name if pgn.parent == out_dir else str(pgn)
    script = (
        f"readpgn {pgn_arg}\n"
        "elo\n"
        "mm\n"
        "exactdist\n"
        f"ratings >{raw_name}\n"
    )
    proc = subprocess.run(
        [str(bayeselo.resolve())],
        input=script,
        text=True,
        capture_output=True,
        cwd=out_dir,
    )
    log_path.write_text(
        proc.stdout + (f"\n[stderr]\n{proc.stderr}" if proc.stderr else "")
    )

    if not raw_path.exists() or raw_path.stat().st_size == 0:
        fail(f"BayesElo produced no ratings (see {log_path})")
    return raw_path


def read_ratings(raw_path: Path) -> dict[str, dict]:
    ratings: dict[str, dict] = {}
    for line in raw_path.read_text().splitlines():
        # Rank Name Rating Delta + - # Score Score% W L D W% Draw% OppR
        parts = line.split()
        if len(parts) != 15 or not parts[0].isdigit():
            continue
        (
            rank,
            name,
            elo,
            _delta,
            plus,
            minus,
            games,
            _score,
            _score_pct,
            wins,
            losses,
            draws,
            _win_pct,
            _draw_pct,
            _opp,
        ) = parts

        # `exactdist` prints "nan" for a player with a 0% or 100% score.
        plus_i = int(plus) if plus.lstrip("-").isdigit() else None
        minus_i = int(minus) if minus.lstrip("-").isdigit() else None
        games_i = int(games)
        wins_i, losses_i, draws_i = int(wins), int(losses), int(draws)
        ratings[name] = {
            "rank": int(rank),
            "rating": int(elo),
            "plus": plus_i,
            "minus": minus_i,
            "games": games_i,
            "wins": wins_i,
            "losses": losses_i,
            "draws": draws_i,
            "score_pct": (
                100.0 * (wins_i + draws_i / 2.0) / games_i if games_i else 0.0
            ),
            "draw_pct": 100.0 * draws_i / games_i if games_i else 0.0,
        }
    if not ratings:
        fail(f"could not parse any rows from {raw_path}")
    return ratings


def format_ci(row: dict) -> str:
    if row["minus"] is None or row["plus"] is None:
        return "n/a"
    return f"-{row['minus']}/+{row['plus']}"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pgn", required=True, type=Path)
    parser.add_argument("--engines", required=True, type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    parser.add_argument("--target", default="goldfish")
    parser.add_argument("--anchor", help="force a specific anchor engine")
    parser.add_argument("--bayeselo", required=True, type=Path)
    args = parser.parse_args()

    if not args.pgn.exists():
        fail(f"PGN not found: {args.pgn}")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    if not args.bayeselo.exists():
        fail(f"BayesElo binary not found: {args.bayeselo}")

    nominal = parse_engine_ratings(args.engines)
    raw_path = run_bayeselo(args.bayeselo, args.pgn.resolve(), args.out_dir.resolve())
    ratings = read_ratings(raw_path)

    if args.target not in ratings:
        fail(
            f"target engine '{args.target}' has no games "
            f"(rated engines: {', '.join(sorted(ratings))})"
        )

    anchors = {
        name: value
        for name, value in nominal.items()
        if name in ratings and (args.anchor is None or name == args.anchor)
    }
    if args.anchor and not anchors:
        fail(
            f"anchor '{args.anchor}' did not play or has no rating= in {args.engines}"
        )

    chosen_anchor = None
    offset = 0
    if anchors:
        target_raw = ratings[args.target]["rating"]
        chosen_anchor = min(
            anchors, key=lambda name: abs(ratings[name]["rating"] - target_raw)
        )
        offset = anchors[chosen_anchor] - ratings[chosen_anchor]["rating"]

    for row in ratings.values():
        row["elo"] = row["rating"] + offset

    ordered = sorted(ratings.items(), key=lambda item: item[1]["elo"], reverse=True)
    for rank, (_, row) in enumerate(ordered, start=1):
        row["final_rank"] = rank

    target = ratings[args.target]
    if target["minus"] is None or target["plus"] is None:
        ci_text = "95% CI unavailable (0% or 100% score)"
    else:
        ci_low = target["elo"] - target["minus"]
        ci_high = target["elo"] + target["plus"]
        ci_text = f"95% CI {ci_low} to {ci_high}"

    lines: list[str] = []
    lines.append("# BayesElo rating report")
    lines.append("")
    lines.append(f"- PGN: `{args.pgn}`")
    lines.append(f"- Games: {sum(row['games'] for row in ratings.values()) // 2}")
    lines.append(
        f"- BayesElo: maximum-likelihood Elo (`mm`) with 95% `exactdist` intervals"
    )
    if chosen_anchor:
        lines.append(
            f"- Anchor: `{chosen_anchor}` at {anchors[chosen_anchor]} Elo "
            f"(raw {ratings[chosen_anchor]['rating']}, offset {offset:+d})"
        )
    else:
        lines.append(
            "- Anchor: none (no rated engine played); ratings are relative only"
        )
    lines.append("")
    lines.append(
        f"## {args.target}: **{target['elo']} Elo** ({ci_text})"
    )
    lines.append("")
    lines.append(
        f"{target['games']} games, score {target['score_pct']:.1f}%, "
        f"{target['draw_pct']:.1f}% draws."
    )
    lines.append("")
    lines.append("| # | Engine | Elo | 95% CI | Games | Score | Draws |")
    lines.append("|---|--------|-----|--------|-------|-------|-------|")
    for name, row in ordered:
        marker = " **" if name == args.target else ""
        lines.append(
            f"| {row['final_rank']} | {name}{marker} | {row['elo']} | "
            f"{format_ci(row)} | {row['games']} | "
            f"{row['score_pct']:.1f}% | {row['draw_pct']:.1f}% |"
        )
    lines.append("")

    if anchors:
        lines.append("### Anchor calibration")
        lines.append("")
        lines.append("| Engine | Nominal | BayesElo raw | Difference |")
        lines.append("|--------|---------|--------------|------------|")
        for name, value in sorted(anchors.items(), key=lambda item: item[1]):
            diff = value - ratings[name]["rating"]
            suffix = " (used)" if name == chosen_anchor else ""
            lines.append(
                f"| {name}{suffix} | {value} | {ratings[name]['rating']} | {diff:+d} |"
            )
        lines.append("")
        lines.append("### Anchor sensitivity")
        lines.append("")
        lines.append(
            "The same BayesElo fit translated with each anchor. The spread is the "
            "systematic uncertainty of the absolute scale; the statistical interval "
            "above does not include it."
        )
        lines.append("")
        lines.append(f"| Anchor | Nominal | {args.target} Elo |")
        lines.append("|--------|---------|-------|")
        for name, value in sorted(anchors.items(), key=lambda item: item[1]):
            shift = value - ratings[name]["rating"]
            suffix = " (used)" if name == chosen_anchor else ""
            lines.append(
                f"| {name}{suffix} | {value} | {target['rating'] + shift} |"
            )
        lines.append("")

    report = "\n".join(lines) + "\n"
    (args.out_dir / "rating.md").write_text(report)

    csv_lines = [
        "rank,engine,elo,ci_plus,ci_minus,games,wins,losses,draws,score_pct,draw_pct"
    ]
    for name, row in ordered:
        plus = row["plus"] if row["plus"] is not None else "nan"
        minus = row["minus"] if row["minus"] is not None else "nan"
        csv_lines.append(
            f"{row['final_rank']},{name},{row['elo']},{plus},{minus},"
            f"{row['games']},{row['wins']},{row['losses']},{row['draws']},"
            f"{row['score_pct']:.2f},{row['draw_pct']:.2f}"
        )
    (args.out_dir / "ratings.csv").write_text("\n".join(csv_lines) + "\n")

    print(report)


if __name__ == "__main__":
    main()
