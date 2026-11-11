#!/usr/bin/env bash
#
# Run a fastchess tournament and rate the engines with BayesElo.
#
#   ./tournament/run.sh                 # round-robin between every engine
#   ./tournament/run.sh sf-2000        # gauntlet: sf-2000 vs everyone else
#   ./tournament/run.sh --quick         # short estimate
#   ./tournament/run.sh --help
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$SCRIPT_DIR")"
BIN_DIR="$SCRIPT_DIR/bin"
FASTCHESS="$BIN_DIR/fastchess"
BAYESELO="$BIN_DIR/bayeselo"

ROUNDS=30
GAMES=1
TC="10+0.1"
CONCURRENCY=""
OPENINGS="$SCRIPT_DIR/openings.epd"
ENGINES_FILE="$SCRIPT_DIR/engines.conf"
SEED=""
TARGET="goldfish"
TARGET_SET=0
ANCHOR=""
DO_BUILD=1
DO_RATE=1
GAUNTLET_PLAYER=""
LIST_ONLY=0

usage() {
  cat <<EOF
Usage: tournament/run.sh [options] [gauntlet-player]

Runs a fastchess tournament and rates the result with BayesElo.

Without a positional argument the tournament is a round-robin. With an engine
name (as listed in engines.conf) it is a gauntlet: that engine plays every
other engine, and all other pairings are skipped.

Ctrl+C (or SIGTERM) stops fastchess and still runs the BayesElo step on the
games that finished, so an interrupted run produces a partial report. A
second Ctrl+C aborts without rating.

Options:
  -r, --rounds N        rounds per pairing              (default: $ROUNDS)
  -g, --games N         games per round                 (default: $GAMES)
  -t, --tc TC           fastchess time control          (default: $TC)
  -c, --concurrency N   concurrent games                (default: cores/2)
  -o, --openings FILE   EPD opening book                (default: tournament/openings.epd)
  -e, --engines FILE    engine list                     (default: tournament/engines.conf)
      --seed N          fastchess opening-book seed
      --target NAME     engine to highlight in the report (default: goldfish;
                        the gauntlet player in gauntlet mode)
      --anchor NAME     anchor rating scale to this engine (default: nearest rated engine)
      --quick           short run (2 rounds, 5+0.05)
      --long            long run (100 rounds, 30+0.3)
      --no-build        do not run 'cargo build --release'
      --no-rate         skip the BayesElo step
      --list            list configured engines and exit
  -h, --help            show this help

Engine lines accept rating=NNNN (BayesElo anchor) and restart=on|off
(default on).

Results are written to tournament/results/<timestamp>-<mode>/:
  games.pgn, fastchess.log, bayeselo.log, bayeselo-ratings.txt,
  rating.md, ratings.csv, run.txt, engines.conf
EOF
}

die() { echo "error: $*" >&2; exit 1; }

while (($#)); do
  case "$1" in
    -r|--rounds)
      (($# >= 2)) || die "$1 requires a value"
      ROUNDS="$2"; shift 2 ;;
    -g|--games)
      (($# >= 2)) || die "$1 requires a value"
      GAMES="$2"; shift 2 ;;
    -t|--tc)
      (($# >= 2)) || die "$1 requires a value"
      TC="$2"; shift 2 ;;
    -c|--concurrency)
      (($# >= 2)) || die "$1 requires a value"
      CONCURRENCY="$2"; shift 2 ;;
    -o|--openings)
      (($# >= 2)) || die "$1 requires a value"
      OPENINGS="$2"; shift 2 ;;
    -e|--engines)
      (($# >= 2)) || die "$1 requires a value"
      ENGINES_FILE="$2"; shift 2 ;;
    --seed)
      (($# >= 2)) || die "$1 requires a value"
      SEED="$2"; shift 2 ;;
    --target)
      (($# >= 2)) || die "$1 requires a value"
      TARGET="$2"; TARGET_SET=1; shift 2 ;;
    --anchor)
      (($# >= 2)) || die "$1 requires a value"
      ANCHOR="$2"; shift 2 ;;
    --quick) ROUNDS=2; TC="5+0.05"; shift ;;
    --long) ROUNDS=100; TC="30+0.3"; shift ;;
    --no-build) DO_BUILD=0; shift ;;
    --no-rate) DO_RATE=0; shift ;;
    --list) LIST_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option '$1' (try --help)" ;;
    *)
      [[ -z "$GAUNTLET_PLAYER" ]] || die "only one gauntlet player may be given"
      GAUNTLET_PLAYER="$1"; shift ;;
  esac
done

[[ "$ROUNDS" =~ ^[0-9]+$ ]] || die "--rounds must be an integer"
[[ "$GAMES" =~ ^[0-9]+$ ]] || die "--games must be an integer"
((ROUNDS > 0)) || die "--rounds must be > 0"
((GAMES > 0)) || die "--games must be > 0"
[[ -f "$OPENINGS" ]] || die "opening book not found: $OPENINGS"
OPENINGS="$(cd "$(dirname "$OPENINGS")" && pwd)/$(basename "$OPENINGS")"
[[ -f "$ENGINES_FILE" ]] || die "engine list not found: $ENGINES_FILE"

# ---------------------------------------------------------------- engines ---
NAMES=()
SPECS=()
RATINGS=()
RESTARTS=()

while IFS= read -r raw || [[ -n "$raw" ]]; do
  line="${raw#"${raw%%[![:space:]]*}"}"
  [[ -z "$line" || "$line" == \#* ]] && continue

  name="$(awk '{for (i=1;i<=NF;i++) if ($i ~ /^name=/) {sub(/^name=/,"",$i); print $i; exit}}' <<<"$line")"
  [[ -n "$name" ]] || die "engine line has no name=: $line"
  for existing in "${NAMES[@]:-}"; do
    [[ "$existing" != "$name" ]] || die "duplicate engine name '$name'"
  done

  rating="$(awk '{for (i=1;i<=NF;i++) if ($i ~ /^rating=/) {sub(/^rating=/,"",$i); print $i; exit}}' <<<"$line")"
  [[ -z "$rating" || "$rating" =~ ^[0-9]+$ ]] || die "invalid rating= for '$name'"

  restart="$(awk '{for (i=1;i<=NF;i++) if ($i ~ /^restart=/) {sub(/^restart=/,"",$i); print $i; exit}}' <<<"$line")"
  [[ -z "$restart" ]] && restart="on"
  [[ "$restart" == "on" || "$restart" == "off" ]] \
    || die "invalid restart= for '$name' (expected on or off)"

  spec="$(sed -E 's/[[:space:]]*rating=[^[:space:]]+//g; s/[[:space:]]*restart=[^[:space:]]+//g' <<<"$line")"
  spec="${spec%"${spec##*[![:space:]]}"}"

  NAMES+=("$name")
  SPECS+=("$spec")
  RATINGS+=("$rating")
  RESTARTS+=("$restart")
done < "$ENGINES_FILE"

((${#NAMES[@]} >= 2)) || die "need at least two engines in $ENGINES_FILE"

if ((LIST_ONLY)); then
  printf '%-12s %-8s %-8s %s\n' "NAME" "RATING" "RESTART" "SPEC"
  for i in "${!NAMES[@]}"; do
    printf '%-12s %-8s %-8s %s\n' \
      "${NAMES[$i]}" "${RATINGS[$i]:--}" "${RESTARTS[$i]}" "${SPECS[$i]}"
  done
  exit 0
fi

# ------------------------------------------------------------------ build ---
if ((DO_BUILD)); then
  command -v cargo >/dev/null 2>&1 || die "cargo not found"
  echo "==> Building GoldFish (release)"
  (cd "$ROOT" && cargo build --release --quiet)
fi

[[ -x "$ROOT/target/release/goldfish" ]] \
  || die "target/release/goldfish is missing (run without --no-build)"

for i in "${!NAMES[@]}"; do
  cmd="$(awk '{for (i=1;i<=NF;i++) if ($i ~ /^cmd=/) {sub(/^cmd=/,"",$i); print $i; exit}}' <<<"${SPECS[$i]}")"
  [[ -n "$cmd" ]] || die "engine '${NAMES[$i]}' has no cmd="
  if [[ "$cmd" = /* ]]; then
    path="$cmd"
  else
    path="$ROOT/$cmd"
  fi
  [[ -x "$path" ]] || die "engine '${NAMES[$i]}' is not executable: $path"
done

[[ -x "$FASTCHESS" ]] || die "fastchess missing; place it in tournament/bin/"
if ((DO_RATE)); then
  [[ -x "$BAYESELO" ]] || die "bayeselo missing; place it in tournament/bin/"
fi
command -v python3 >/dev/null 2>&1 || die "python3 is required"

if [[ -z "$CONCURRENCY" ]]; then
  cores=$(lscpu -b -p=Core,Socket | grep -v '^#' | sort -u | wc -l)
  CONCURRENCY=$((cores / 2))
  ((CONCURRENCY < 1)) && CONCURRENCY=1
fi
[[ "$CONCURRENCY" =~ ^[0-9]+$ ]] || die "--concurrency must be an integer"
((CONCURRENCY > 0)) || die "--concurrency must be > 0"

# --------------------------------------------------------------- schedule ---
TOURNAMENT="roundrobin"
SEEDS=1

if [[ -n "$GAUNTLET_PLAYER" ]]; then
  idx=-1
  for i in "${!NAMES[@]}"; do
    if [[ "${NAMES[$i]}" == "$GAUNTLET_PLAYER" ]]; then
      idx="$i"
      break
    fi
  done
  ((idx >= 0)) || die "unknown player '$GAUNTLET_PLAYER' (configured: ${NAMES[*]})"

  new_names=("${NAMES[$idx]}")
  new_specs=("${SPECS[$idx]}")
  new_ratings=("${RATINGS[$idx]}")
  new_restarts=("${RESTARTS[$idx]}")
  for i in "${!NAMES[@]}"; do
    ((i == idx)) && continue
    new_names+=("${NAMES[$i]}")
    new_specs+=("${SPECS[$i]}")
    new_ratings+=("${RATINGS[$i]}")
    new_restarts+=("${RESTARTS[$i]}")
  done
  NAMES=("${new_names[@]}")
  SPECS=("${new_specs[@]}")
  RATINGS=("${new_ratings[@]}")
  RESTARTS=("${new_restarts[@]}")
  TOURNAMENT="gauntlet"
  ((TARGET_SET)) || TARGET="$GAUNTLET_PLAYER"
fi

n=${#NAMES[@]}
if [[ "$TOURNAMENT" == "roundrobin" ]]; then
  pairings=$((n * (n - 1) / 2))
else
  pairings=$((n - 1))
fi
total_games=$((pairings * ROUNDS * GAMES))

# ---------------------------------------------------------------- results ---
stamp="$(date +%Y%m%d-%H%M%S)"
suffix="$TOURNAMENT"
[[ -n "$GAUNTLET_PLAYER" ]] && suffix="$suffix-${GAUNTLET_PLAYER}"
suffix="${suffix//[^A-Za-z0-9_.-]/_}"
OUT_DIR="$SCRIPT_DIR/results/${stamp}-${suffix}"
mkdir -p "$OUT_DIR"
cp "$ENGINES_FILE" "$OUT_DIR/engines.conf"

{
  echo "date: $(date -Is)"
  echo "tournament: $TOURNAMENT"
  [[ -n "$GAUNTLET_PLAYER" ]] && echo "gauntlet_player: $GAUNTLET_PLAYER"
  echo "engines: ${NAMES[*]}"
  echo "rounds: $ROUNDS"
  echo "games_per_round: $GAMES"
  echo "time_control: $TC"
  echo "concurrency: $CONCURRENCY"
  echo "target: $TARGET"
  echo "openings: $OPENINGS"
  echo "seed: ${SEED:-random}"
  echo "expected_games: $total_games"
  echo "restart:"
  for i in "${!NAMES[@]}"; do
    echo "  ${NAMES[$i]}: ${RESTARTS[$i]}"
  done
  echo "host: $(uname -srm)"
  if [[ -f "$BIN_DIR/VERSIONS" ]]; then
    echo "tools:"
    sed 's/^/  /' "$BIN_DIR/VERSIONS"
  fi
} > "$OUT_DIR/run.txt"

echo
echo "=================================================================="
echo " Tournament : $TOURNAMENT"
echo " Engines    : ${NAMES[*]}"
echo " Rounds     : $ROUNDS x $GAMES games per pairing ($total_games games)"
echo " Time       : $TC"
echo " Concurrency: $CONCURRENCY"
echo " Target     : $TARGET"
echo " Output     : $OUT_DIR"
echo "=================================================================="
echo
if [[ "$TOURNAMENT" == "gauntlet" ]]; then
  echo "note: gauntlet ratings are relative to matches against $GAUNTLET_PLAYER;"
  echo "      use the round-robin default for the best absolute calibration."
  echo
fi

ARGS=(
  -tournament "$TOURNAMENT"
  -seeds "$SEEDS"
  -rounds "$ROUNDS"
  -games "$GAMES"
  -each "tc=$TC" "timemargin=20"
  -openings "file=$OPENINGS" format=epd order=random
  -concurrency "$CONCURRENCY"
  -draw movenumber=40 movecount=8 score=20
  -resign movecount=4 score=900
  -recover
  -event "GoldFish BayesElo Tournament"
  -ratinginterval 10
  -pgnout "file=$OUT_DIR/games.pgn"
)
[[ -n "$SEED" ]] && ARGS+=(-srand "$SEED")
for i in "${!SPECS[@]}"; do
  spec="${SPECS[$i]}"
  cmd="$(awk '{for (j=1;j<=NF;j++) if ($j ~ /^cmd=/) {sub(/^cmd=/,"",$j); print $j; exit}}' <<<"$spec")"
  if [[ "$cmd" = /* ]]; then
    path="$cmd"
  else
    path="$ROOT/$cmd"
  fi
  # fastchess is started from the results directory, so make cmd= absolute.
  spec_abs="$(sed -E "s#(^|[[:space:]])cmd=[^[:space:]]+#\1cmd=$path#" <<<"$spec")"
  read -r -a spec_words <<<"$spec_abs"
  ARGS+=(-engine "${spec_words[@]}" "restart=${RESTARTS[$i]}")
done

printf '%q ' "$FASTCHESS" "${ARGS[@]}" > "$OUT_DIR/command.txt"
printf '\n' >> "$OUT_DIR/command.txt"

# Stockfish with UCI_LimitStrength often plays a move that is not the first
# move of the PV it just reported. fastchess logs a warning for every such
# move, which floods the log without indicating a problem. Drop those lines
# for sf-* engines and report how many were removed. The filter reads and
# writes one line at a time so the console stays live.
PV_WARNINGS="$OUT_DIR/.pv-warnings"

# Ctrl+C must not throw away the games that already finished. The handler
# below stops fastchess and lets the BayesElo step run exactly as it does
# after a clean finish, so the games played so far are still rated.
#
# fastchess and the log filter run as background jobs so that `wait` can be
# interrupted by a signal: bash defers traps until a foreground pipeline
# finishes, which would leave the handler unable to stop anything. Bash
# starts background jobs with SIGINT ignored, so a SIGINT from the terminal
# would not reach fastchess; the handler sends SIGTERM instead, whose default
# action terminates it. The filter and tee ignore every stop signal so they
# survive long enough to drain the pipe and close the log.
FIFO="$OUT_DIR/.fastchess.fifo"
rm -f "$FIFO"
mkfifo "$FIFO"

INTERRUPTED=0
INTERRUPT_SIGNAL=""
FASTCHESS_PID=""

begin_shutdown() {
  local sig="$1"

  if ((INTERRUPTED)); then
    # Second signal: give up on the graceful path.
    kill -KILL "$FASTCHESS_PID" 2>/dev/null || true
    echo
    echo "==> SIG$sig again: aborting without rating"
    exit 130
  fi

  INTERRUPTED=1
  INTERRUPT_SIGNAL="$sig"
  echo
  echo "==> SIG$sig: stopping fastchess; finished games will still be rated"
  if [[ -n "$FASTCHESS_PID" ]] && kill -0 "$FASTCHESS_PID" 2>/dev/null; then
    kill -TERM "$FASTCHESS_PID" 2>/dev/null || true
  fi
}

trap 'begin_shutdown INT' INT
trap 'begin_shutdown TERM' TERM
trap 'begin_shutdown HUP' HUP

( cd "$OUT_DIR" && exec "$FASTCHESS" "${ARGS[@]}" ) >"$FIFO" 2>&1 &
FASTCHESS_PID=$!
if ((INTERRUPTED)); then
  kill -TERM "$FASTCHESS_PID" 2>/dev/null || true
fi

(
  trap '' INT TERM HUP
  exec python3 -u -c '
import sys

count_path = sys.argv[1]
skipped = 0
needle = "Bestmove does not match beginning of last PV"
out = sys.stdout
while True:
    line = sys.stdin.readline()
    if not line:
        break
    if needle in line and " from sf-" in line:
        skipped += 1
        i = 0
        while i < 3:
          line = sys.stdin.readline()
          i+=1
        continue
    out.write(line)
    out.flush()
with open(count_path, "w") as f:
    f.write(str(skipped))
' "$PV_WARNINGS"
) <"$FIFO" | (
  trap '' INT TERM HUP
  exec tee "$OUT_DIR/fastchess.log"
) &
FILTER_PID=$!

set +e
while :; do
  wait "$FASTCHESS_PID"
  status=$?
  kill -0 "$FASTCHESS_PID" 2>/dev/null || break
done
FASTCHESS_PID=""
wait "$FILTER_PID"
set -e
rm -f "$FIFO"

pv_warnings="$(cat "$PV_WARNINGS" 2>/dev/null || true)"
[[ "$pv_warnings" =~ ^[0-9]+$ ]] || pv_warnings=0
rm -f "$PV_WARNINGS"

if ((INTERRUPTED)); then
  echo "==> fastchess stopped by SIG$INTERRUPT_SIGNAL"
elif ((status != 0)); then
  die "fastchess exited with status $status (log: $OUT_DIR/fastchess.log)"
fi

if ((pv_warnings > 0)); then
  echo "==> Suppressed $pv_warnings Stockfish 'bestmove not in PV' warning(s)"
fi

games_played="$(grep -c '^\[Event ' "$OUT_DIR/games.pgn" 2>/dev/null || true)"
[[ -n "$games_played" ]] || games_played=0
echo
echo "==> $games_played games written to $OUT_DIR/games.pgn"

if ((INTERRUPTED)); then
  echo "==> Interrupted after $games_played of $total_games expected games (SIG$INTERRUPT_SIGNAL)"
  {
    echo "interrupted: yes"
    echo "interrupt_signal: SIG$INTERRUPT_SIGNAL"
    echo "games_played: $games_played"
  } >> "$OUT_DIR/run.txt"
fi

if ((DO_RATE)); then
  if ((games_played == 0)); then
    if ((INTERRUPTED)); then
      echo "==> No games finished before the interrupt; nothing to rate"
      echo
      echo "Artifacts: $OUT_DIR"
      exit 130
    fi
    die "no games were played; nothing to rate"
  fi
  echo "==> BayesElo"
  RATE_ARGS=(
    --pgn "$OUT_DIR/games.pgn"
    --engines "$OUT_DIR/engines.conf"
    --out-dir "$OUT_DIR"
    --target "$TARGET"
    --bayeselo "$BAYESELO"
  )
  [[ -n "$ANCHOR" ]] && RATE_ARGS+=(--anchor "$ANCHOR")
  python3 "$SCRIPT_DIR/rate.py" "${RATE_ARGS[@]}"
fi

echo
if ((INTERRUPTED)); then
  echo "Done (partial run, SIG$INTERRUPT_SIGNAL). Artifacts: $OUT_DIR"
  exit 130
fi
echo "Done. Artifacts: $OUT_DIR"
