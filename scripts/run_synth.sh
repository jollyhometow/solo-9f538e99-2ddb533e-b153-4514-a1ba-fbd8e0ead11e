#!/usr/bin/env bash
#==============================================================================
# run_synth.sh - synthesize spi_master with Yosys and audit for latches
#
# Two independent checks must agree that no latch was inferred:
#   1. Yosys `select -assert-max 0 t:$_DLATCH*` (hard gate, nonzero rc)
#   2. grep of the emitted gate-level netlist for DLATCH cells
#
# Prints a short machine-readable report and exits nonzero on any failure.
#==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
mkdir -p synth results

LOG=results/synth.log
NETLIST=synth/spi_master_gate.v
rm -f "$NETLIST"

# Allow a relocatable Yosys (user-local install) via PATH from the caller.
yosys -s synth/synth.ys -l "$LOG"
YOSYS_RC=$?

if [ "$YOSYS_RC" -ne 0 ]; then
    echo "SYNTH_RESULT=FAIL (yosys exit $YOSYS_RC)"
    exit "$YOSYS_RC"
fi

# Independent netlist-level audit. Generic cells are emitted with escaped
# names like  \$dffe  and a latch would appear as  \$_DLATCH* .
LATCH_GREP=$(grep -cE '\\\$_(DLATCH|dlatch)' "$NETLIST" || true)
DFF_GREP=$(grep -cE '\\\$(sdffe|sdff|dffe|dff)([^a-zA-Z_]|$)' "$NETLIST" || true)

echo "SYNTH_RESULT=PASS"
echo "NETLIST=$NETLIST"
echo "NETLIST_LATCH_CELLS=$LATCH_GREP"
echo "NETLIST_DFF_CELLS=$DFF_GREP"

if [ "$LATCH_GREP" -ne 0 ]; then
    echo "SYNTH_RESULT=FAIL (latch found in netlist)"
    exit 1
fi
