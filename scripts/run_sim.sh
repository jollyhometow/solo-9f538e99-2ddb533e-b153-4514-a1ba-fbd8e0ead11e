#!/usr/bin/env bash
#==============================================================================
# run_sim.sh - compile and run the Icarus Verilog SRAM consecutive-read
# testbench for spi_master, producing per-cycle bus/handshake traces.
#
# Outputs (under results/):
#   sim.vvp     compiled simulation
#   wave.vcd    full signal dump
#   trace.txt   cycle-by-cycle CS/SCLK/MOSI/MISO + req/rx handshake trace
#   summary.txt checks=<n> errors=<n>
#
# Exits nonzero on any check error or compile failure.
#==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
mkdir -p results

# Icarus support files live in a versioned multiarch dir when installed by
# extracting .deb files into a user prefix; discover it instead of hardcoding.
IVLIB=""
for cand in \
    "$HOME/opt/eda/usr/lib/x86_64-linux-gnu/ivl" \
    "/usr/lib/x86_64-linux-gnu/ivl" \
    "/usr/lib/iverilog"; do
    if [ -x "$cand/ivlpp" ] || [ -d "$cand" ]; then IVLIB="$cand"; break; fi
done

BUILD_ARGS=()
RUN_ARGS=()
if [ -n "$IVLIB" ]; then
    BUILD_ARGS=(-B"$IVLIB/")
    RUN_ARGS=(-M"$IVLIB")
fi

iverilog "${BUILD_ARGS[@]}" -g2012 -Wall \
    -o results/sim.vvp rtl/spi_master.v sim/tb_spi_master.v

# Run inside results/ so the plusarg-named artifacts land there directly.
cd results
set +e
vvp "${RUN_ARGS[@]}" sim.vvp \
    +VCD +VCD_FILE=wave.vcd \
    +TRACE_FILE=trace.txt \
    +SUMMARY_FILE=summary.txt 2>&1 | tee console.txt
RUN_RC=${PIPESTATUS[0]}
set -e
cd "$ROOT"

echo "----------------------------------------"
cat results/summary.txt
if [ "$RUN_RC" -ne 0 ] || grep -q "errors=[1-9]" results/summary.txt; then
    echo "SIM_RESULT=FAIL"
    exit 1
fi
echo "SIM_RESULT=PASS"
