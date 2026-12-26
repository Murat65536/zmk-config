#!/usr/bin/env bash
# Build the firmware locally in ZMK's official container (needs Docker).
#
#   ./build.sh            build both halves into firmware/
#   ./build.sh --update   also re-fetch ZMK and its modules first
#
# Sources and build files are cached in .zmk/, so only the first run is slow.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

IMAGE=zmkfirmware/zmk-build-arm:3.5

BOARD=nice_nano_v2
SHIELDS="cradio_left cradio_right"

case "${1:-}" in
    "") ;;
    --update) rm -f .zmk/west.yml.fetched ;;
    *) echo "usage: $0 [--update]" >&2; exit 2 ;;
esac

mkdir -p .zmk/config firmware

docker run --rm -i \
    --user "$(id -u):$(id -g)" \
    -e HOME=/ws/home -e BOARD="$BOARD" -e SHIELDS="$SHIELDS" \
    -v "$PWD/.zmk:/ws" \
    -v "$PWD/config:/ws/config:ro" \
    -v "$PWD:/repo:ro" \
    -v "$PWD/firmware:/firmware" \
    -w /ws "$IMAGE" bash -s <<'CONTAINER'
set -euo pipefail
mkdir -p "$HOME" logs

# Fetch sources on the first run, with --update, or when west.yml changes.
if ! cmp -s config/west.yml west.yml.fetched; then
    echo "Fetching ZMK sources..."
    [ -d .west ] || west init -l config >logs/fetch.log 2>&1
    # Skip chip vendor packages other than Nordic's (nice!nano).
    west config manifest.project-filter -- '-hal_.*,+hal_nordic'
    west update --fetch smart --narrow --fetch-opt=--depth=1 >>logs/fetch.log 2>&1 ||
        { tail -20 logs/fetch.log; exit 1; }
    cp config/west.yml west.yml.fetched
fi
west zephyr-export >/dev/null 2>&1

# Build the halves side by side, using about half the CPU threads in total.
jobs=$(( ($(nproc) + 3) / 4 ))
build() {
    local log="logs/$1.log" shield="$1" args=()
    # The left half talks to the computer, so it carries the KeyPeek support.
    if [ "$1" = cradio_left ]; then
        shield="cradio_left raw_hid_adapter" args=(-S studio-rpc-usb-uart)
    fi
    rm -f "/firmware/$1.uf2"
    if west build -p auto -s zmk/app -d "build/$1" -b "$BOARD" "${args[@]}" -o=-j"$jobs" -- \
        -DSHIELD="$shield" -DZMK_CONFIG=/ws/config -DZMK_EXTRA_MODULES=/repo >"$log" 2>&1
    then
        cp "build/$1/zephyr/zmk.uf2" "/firmware/$1.uf2"
        echo "built firmware/$1.uf2"
    else
        echo "FAILED $1 (full log: .zmk/$log)"
        grep -iE -A3 'error' "$log" | head -20 || tail -20 "$log"
        return 1
    fi
}

pids=() status=0
for shield in $SHIELDS; do build "$shield" & pids+=($!); done
for pid in "${pids[@]}"; do wait "$pid" || status=1; done
exit "$status"
CONTAINER
