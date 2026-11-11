# Rating GoldFish

A reproducible way to estimate GoldFish's playing strength: [fastchess] runs
the games, the PGN is rated with [BayesElo], and the result is reported with
95% confidence intervals.

Everything the tournament needs — fastchess, Stockfish, BayesElo, the CCRL rated engines (2 + 1), the PGNs and reports — lives under
`tournament/bin/` and `tournament/results/`, both of which are git-ignored.
Only the scripts, the engine list and the opening book are committed.

[fastchess]: https://github.com/Disservin/fastchess
[BayesElo]: https://github.com/MichaelB7/bayeselo

## Prerequisites

The tool and engine binaries live in `tournament/bin/`, which is git-ignored.
It must contain `fastchess`, `bayeselo`, `stockfish`, and every real engine
named in `engines.conf`. GoldFish itself is built with
`cargo build --release` by `run.sh` unless `--no-build` is passed.

## Run a tournament

```sh
# Round-robin: every engine plays every other engine (the default).
./tournament/run.sh

# Gauntlet: the named engine plays everyone, all other pairings are skipped.
./tournament/run.sh goldfish
./tournament/run.sh sf-2000

# Short smoke test, not a rating.
./tournament/run.sh --quick

# Longer, more trustworthy run.
./tournament/run.sh --long
```

Ctrl+C stops the tournament and still runs BayesElo on the games that have
already finished, so an interrupted run leaves a (partial) `rating.md` in its
results directory. A second Ctrl+C aborts without rating.

Without a positional argument the tournament is a **round-robin**. With an
engine name from `engines.conf` it is a **gauntlet**: that engine is moved to
the front of the fastchess engine list and plays all the others. Use
`--list` to see the configured names.

Use the round-robin mode for a rating. In a gauntlet the opponents do not play
each other, so the rating scale rests on the gauntlet player alone; that is
fine for a match-style result but gives a much weaker absolute calibration.

Useful options:

| Option | Meaning |
|--------|---------|
| `-r, --rounds N` | rounds per pairing (default 30, complete opening list) |
| `-g, --games N` | games per round (default 1, colours swapped) |
| `-t, --tc TC` | time control (default `10+0.1`) |
| `-c, --concurrency N` | concurrent games (default: cores / 2) |
| `--target NAME` | engine highlighted in the report (default `goldfish`, or the gauntlet player) |
| `--anchor NAME` | force a particular anchor instead of the nearest rated one |
| `--quick` / `--long` | presets for a smoke test / a serious run |
| `--no-rate` | play the games but skip BayesElo |
| `--seed N` | opening-book seed for a reproducible schedule |

## What gets measured

The default field is GoldFish, fourteen real engines and
eight Stockfish instances using `UCI_LimitStrength` at `UCI_Elo` 1400–2600
(plus full-strength Stockfish). The real engines are at full strength and carry
published CCRL ratings, so they provide a second, independent ladder to check
Stockfish's `UCI_Elo` against. The anchors use the CCRL Blitz 2+1 list, which
is the closest published list to the tournament's 10+0.1 time control. At
10+0.1 these are still approximate anchors rather than exact expectations:

| Name | Engine | CCRL list | Rating |
|------|--------|-----------|--------|
| `shallowblue` | Shallow Blue 2.0.0 | Blitz 2+1 | 1578 |
| `stash11` | Stash 11.0.1 | Blitz 2+1 | 1687 |
| `deepov` | Deepov 0.4.1 | Blitz 2+1 | 1791 |
| `stash12` | Stash 12.0 | Blitz 2+1 | 1883 |
| `stash13` | Stash 13.0.1 | Blitz 2+1 | 1967 |
| `vice` | Vice 1.1 (rating is for 1.0) | Blitz 2+1 | 1977 |
| `stash14` | Stash 14.0 | Blitz 2+1 | 2058 |
| `stash15` | Stash 15.3 | Blitz 2+1 | 2173 |
| `sungorus` | Sungorus 1.4 | Blitz 2+1 | 2241 |
| `stash17` | Stash 17.0 | Blitz 2+1 | 2297 |
| `stash19` | Stash 19.0 | Blitz 2+1 | 2473 |
| `stash20` | Stash 20.0.1 | Blitz 2+1 | 2511 |
| `stash21` | Stash 21.0 | Blitz 2+1 | 2713 |
| `stash37` | Stash 37.0 | Blitz 2+1 | 3417 |

The BayesElo anchor note in `rating.md` records which engine was used for the
scale.

Every engine plays single-threaded with the same EPD opening book
(`openings.epd`, 30 positions after 5–9 moves) and colour-swapped games; hash
is set to 64 MB where the engine supports it. Engines are restarted between
games by default (`restart=on` in `engines.conf`).
Draws and resignations are adjudicated by fastchess. With the default 30
rounds × 1 game per pairing, the full field is 253 pairings (7,590 games);
use `--quick` for a smoke test or trim `engines.conf` for a shorter run.

To add another real engine (for example one with a published CCRL rating),
append a line to `engines.conf`:

```ini
name=toga cmd=/path/to/toga option.Hash=64
```

`rating=NNNN` is optional metadata for BayesElo anchoring and is never passed
to fastchess:

```ini
name=crafty cmd=/path/to/crafty rating=2100 option.Hash=64
```

`restart=on|off` controls whether fastchess restarts that engine between
games. It defaults to `on`, and is passed through to fastchess as the engine's
`restart` option:

```ini
name=crafty cmd=/path/to/crafty rating=2100 restart=on option.Hash=64
name=toga   cmd=/path/to/toga             restart=off option.Hash=64
```

## How the Elo is calculated

1. fastchess writes `games.pgn`.
2. `rate.py` runs BayesElo over it:
   `readpgn` → `elo` → `mm` (maximum likelihood) → `exactdist` (95% intervals).
3. BayesElo ratings are relative. `rate.py` picks the rated engine closest to
   the target's raw rating and shifts the whole table so that anchor equals its
   nominal rating. Using the nearest anchor keeps the translation local instead
   of letting a distant, badly calibrated anchor distort the result.
4. The report is written to `rating.md` (plus `ratings.csv` and the raw
   `bayeselo-ratings.txt`).

## Output

Each run creates `tournament/results/<timestamp>-<mode>/`:

```
games.pgn               all games
fastchess.log           tournament log (Stockfish bestmove/PV warnings filtered)
bayeselo.log            BayesElo console output
bayeselo-ratings.txt    raw BayesElo table
rating.md               final report
ratings.csv             machine-readable ratings
run.txt                 settings, host, expected games
engines.conf            engine list actually used
command.txt             exact fastchess command
config.json             fastchess resume file
```

## Interpreting the number

- **The rating is only valid for this time control, opening book and
  hardware.** It is not a CCRL rating; do not compare it directly with one.
  Short time controls compress ratings and make engine time management matter
  more.
- **The confidence interval is statistical only.** The anchor's nominal rating
  is itself approximate, and Stockfish's `UCI_Elo` labels are not perfectly
  linear at fast time controls. Anchor uncertainty is usually larger than the
  quoted interval. The field includes real engines with published CCRL ratings
  precisely so the anchor-sensitivity table can show how much the two ladders
  disagree; prefer round-robin runs (so the anchors also play each other) for
  the best absolute scale.
- **More games matter.** Early runs with a handful of games per pairing produce
  intervals hundreds of Elo wide. Use `--long` for a number worth quoting.
- **Do not tune on the rating run.** If you change the engine while looking at
  the rating, the rating stops being a held-out measurement.

The fastchess console also prints its own (normalised) Elo estimate. It is
useful for a quick sanity check, but the reported result comes from BayesElo.

## Manual BayesElo

The intermediate PGN is standard, so the rating can be recomputed by hand:

```sh
cd tournament/results/<timestamp>-<mode>
printf 'readpgn games.pgn\nelo\nmm\nexactdist\nratings\n' | ../../bin/bayeselo
```
