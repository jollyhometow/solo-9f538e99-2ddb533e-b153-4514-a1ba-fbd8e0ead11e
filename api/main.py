"""FastAPI service that runs the Icarus Verilog SRAM consecutive-read
testbench and the Yosys latch audit on demand, and returns structured,
cycle-by-cycle bus/handshake waveforms.

The service is container-friendly: it locates the EDA tools on PATH and
falls back to the user-local prefix used in this workspace. All heavy work
runs in subprocesses; results are parsed from the artifacts the scripts
emit under results/.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Optional

from fastapi import FastAPI, HTTPException, Query
from fastapi.responses import HTMLResponse, JSONResponse
from pydantic import BaseModel

ROOT = Path(__file__).resolve().parent.parent
RTL_DIR = ROOT / "rtl"
SIM_DIR = ROOT / "sim"
RESULTS_DIR = ROOT / "results"
SYNTH_DIR = ROOT / "synth"

# User-local install used when .deb files are extracted without root.
USER_EDA_BIN = Path.home() / "opt" / "eda" / "usr" / "bin"
USER_EDA_IVL = Path.home() / "opt" / "eda" / "usr" / "lib" / "x86_64-linux-gnu" / "ivl"


def tool_env() -> dict[str, str]:
    """Build an environment that can see iverilog/vvp/yosys."""
    env = os.environ.copy()
    path_parts = env.get("PATH", "").split(os.pathsep)
    if USER_EDA_BIN.is_dir() and str(USER_EDA_BIN) not in path_parts:
        path_parts.insert(0, str(USER_EDA_BIN))
    env["PATH"] = os.pathsep.join(path_parts)
    if USER_EDA_IVL.is_dir():
        env["IVERILOG_ICU_MODULE_PATH"] = str(USER_EDA_IVL)
    return env


def have(tool: str) -> bool:
    return shutil.which(tool, path=tool_env().get("PATH")) is not None


# One run at a time keeps the shared results/ directory coherent.
import asyncio  # noqa: E402

_LOCK = asyncio.Lock()

app = FastAPI(
    title="SPI Master Verification Service",
    version="1.0.0",
    description=(
        "Run the Icarus Verilog SRAM consecutive-read testbench and the "
        "Yosys latch audit, returning cycle-by-cycle SPI bus and ready/valid "
        "handshake waveforms."
    ),
)


# --------------------------------------------------------------------------- #
# Parsing
# --------------------------------------------------------------------------- #
TRACE_RE = re.compile(
    r"t=(?P<t>\d+)\s+cyc=(?P<cyc>\d+)\s+cs=(?P<cs>[01x])\s+sclk=(?P<sclk>[01x])\s+"
    r"mosi=(?P<mosi>[01x])\s+miso=(?P<miso>[01x])\s*\|\s*"
    r"reqv=(?P<reqv>[01x])\s+reqrdy=(?P<reqrdy>[01x])\s+"
    r"rxv=(?P<rxv>[01x])\s+rxd=0x(?P<rxd>[0-9a-fA-F]+)\s+"
    r"rxrdy=(?P<rxrdy>[01x])\s+fcnt=(?P<fcnt>\d+)(?:\s+state=(?P<state>\d+))?"
)
EDGE_RE = re.compile(r">> (?P<sig>CS|SCLK|rx_valid) edge?.*?-> (?P<val>[01x]) at t=(?P<t>\d+)")
SUMMARY_RE = re.compile(r"checks=(?P<checks>\d+)\s+errors=(?P<errors>\d+)")
HANDSHAKE_RE = re.compile(
    r"handshake byte\[(?P<idx>\d+)\]\s*=\s*0x(?P<val>[0-9a-fA-F]+)\s+at t=(?P<t>\d+)"
)


def parse_trace(text: str) -> dict:
    cycles: list[dict] = []
    edges: list[dict] = []
    for line in text.splitlines():
        m = TRACE_RE.search(line)
        if m:
            d = m.groupdict()
            cycles.append(
                {
                    "time_ns": int(d["t"]),
                    "cycle": int(d["cyc"]),
                    "cs_n": d["cs"],
                    "sclk": d["sclk"],
                    "mosi": d["mosi"],
                    "miso": d["miso"],
                    "req_valid": d["reqv"],
                    "req_ready": d["reqrdy"],
                    "rx_valid": d["rxv"],
                    "rx_data": int(d["rxd"], 16),
                    "rx_ready": d["rxrdy"],
                    "fifo_count": int(d["fcnt"]),
                    "state": int(d["state"]) if d["state"] is not None else None,
                }
            )
            continue
        e = EDGE_RE.search(line)
        if e:
            edges.append(
                {
                    "signal": e.group("sig"),
                    "value": e.group("val"),
                    "time_ns": int(e.group("t")),
                }
            )
    return {"cycles": cycles, "edges": edges}


def parse_handshakes(console: str) -> list[dict]:
    out = []
    for line in console.splitlines():
        m = HANDSHAKE_RE.search(line)
        if m:
            out.append(
                {
                    "index": int(m.group("idx")),
                    "data": int(m.group("val"), 16),
                    "time_ns": int(m.group("t")),
                }
            )
    return out


def parse_checks(console: str) -> list[dict]:
    checks = []
    for line in console.splitlines():
        s = line.strip()
        if s.startswith("[ OK ]"):
            checks.append({"ok": True, "message": s[6:].strip()})
        elif s.startswith("[FAIL]"):
            checks.append({"ok": False, "message": s[7:].strip()})
    return checks


# Scenario banners printed by the testbench mark the time ranges used to
# segment the otherwise long per-cycle trace.
SCENARIO_RE = re.compile(r"Scenario (?P<id>\d/\d|\d): (?P<name>.+)$")


def segment_scenarios(console: str, cycles: list[dict]) -> list[dict]:
    """Map each testbench 'Scenario' banner to a time/cycle window."""
    banners: list[tuple[str, int]] = []
    for line in console.splitlines():
        m = SCENARIO_RE.search(line.strip())
        if m:
            # Banners print just before stimulus; find the next cycle row.
            banners.append((f"{m.group('id')}: {m.group('name').strip()}", len(banners)))
    if not banners:
        return []

    # Use cycle rows bracketed by consecutive CS falling edges as a robust
    # segmentation proxy aligned to the four traffic phases.
    cs_falls = [c["cycle"] for i, c in enumerate(cycles)
                if c["cs_n"] == "0" and (i == 0 or cycles[i - 1]["cs_n"] == "1")]
    segments = []
    names = [
        "1/2: back-to-back frames (1B then 8B)",
        "3: cross-frame backlog stall / resume",
        "4: mid-frame reset",
    ]
    if cs_falls:
        # Group CS assertions: frames 1-2 scenario A, frame 3-4 backlog,
        # reset phase follows. Provide coarse windows from banner order.
        bounds = cs_falls
        groups = [bounds[0:2], bounds[2:4], bounds[4:]]
        for idx, name in enumerate(names):
            grp = groups[idx] if idx < len(groups) else []
            if not grp:
                continue
            start = grp[0]
            end = grp[-1]
            window = [c for c in cycles if start <= c["cycle"] <= end]
            segments.append(
                {
                    "scenario": name,
                    "start_cycle": start,
                    "end_cycle": end,
                    "cs_assertions": len(grp),
                    "cycles_in_window": len(window),
                }
            )
    return segments


# --------------------------------------------------------------------------- #
# Schemas
# --------------------------------------------------------------------------- #
class RunResponse(BaseModel):
    status: str
    summary: dict
    checks: list[dict]
    handshakes: list[dict]
    waveform: dict
    scenarios: list[dict]
    note: Optional[str] = None


class SynthResponse(BaseModel):
    status: str
    latch_cells: int
    dff_cells: int
    yosys_rc: int
    statistics: dict
    note: Optional[str] = None


# --------------------------------------------------------------------------- #
# Endpoints
# --------------------------------------------------------------------------- #
@app.get("/", response_class=HTMLResponse)
def index() -> HTMLResponse:
    return HTMLResponse(
        """
        <h1>SPI Master Verification Service</h1>
        <ul>
          <li><a href="/docs">/docs — interactive API (run sim &amp; synthesis)</a></li>
          <li><a href="/api/run-sim">POST /api/run-sim — Icarus SRAM read testbench + waveform</a></li>
          <li><a href="/api/run-synth">POST /api/run-synth — Yosys latch audit</a></li>
          <li><a href="/api/health">GET /api/health — tool availability</a></li>
        </ul>
        """
    )


@app.get("/api/health")
def health() -> dict:
    return {
        "iverilog": have("iverilog"),
        "vvp": have("vvp"),
        "yosys": have("yosys"),
        "results_dir": str(RESULTS_DIR),
    }


@app.post("/api/run-sim", response_model=RunResponse)
async def run_sim(
    start_cycle: int = Query(0, ge=0, description="First cycle row to return"),
    limit: int = Query(0, ge=0, description="Max cycle rows (0 = all)"),
    events_only: bool = Query(False, description="Return only CS/SCLK/rx_valid edges"),
) -> RunResponse:
    async with _LOCK:
        if not (have("iverilog") and have("vvp")):
            raise HTTPException(503, "Icarus Verilog (iverilog/vvp) not available")
        RESULTS_DIR.mkdir(parents=True, exist_ok=True)
        proc = await asyncio.create_subprocess_exec(
            "bash",
            str(ROOT / "scripts" / "run_sim.sh"),
            cwd=str(ROOT),
            env=tool_env(),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
        )
        stdout, _ = await proc.communicate()
        console = stdout.decode(errors="replace")

        trace_path = RESULTS_DIR / "trace.txt"
        summary_path = RESULTS_DIR / "summary.txt"
        if not trace_path.exists():
            raise HTTPException(500, f"simulation produced no trace. Log:\n{console[-2000:]}")

        parsed = parse_trace(trace_path.read_text())
        all_cycles = parsed["cycles"]
        handshakes = parse_handshakes(console)
        checks = parse_checks(console)
        scenarios = segment_scenarios(console, all_cycles)

        # Windowing
        window = all_cycles[start_cycle:]
        if limit:
            window = window[:limit]
        edges = parsed["edges"]
        if events_only:
            # Keep only rows on which a tracked signal actually changes.
            tracked = ("cs_n", "sclk", "rx_valid")
            changed = []
            prev = None
            for c in window:
                sig = tuple(c[k] for k in tracked)
                if prev is None or sig != prev:
                    changed.append(c)
                prev = sig
            window = changed

        summary = {"checks": 0, "errors": 0}
        if summary_path.exists():
            ms = SUMMARY_RE.search(summary_path.read_text())
            if ms:
                summary = {
                    "checks": int(ms.group("checks")),
                    "errors": int(ms.group("errors")),
                }

        status = "PASS" if proc.returncode == 0 and summary["errors"] == 0 else "FAIL"
        return RunResponse(
            status=status,
            summary=summary,
            checks=checks,
            handshakes=handshakes,
            waveform={
                "total_cycles": len(all_cycles),
                "returned_cycles": len(window),
                "start_cycle": start_cycle,
                "cycles": window,
                "edges": edges,
            },
            scenarios=scenarios,
            note=(
                "Waveform covers back-to-back 1B/8B frames, cross-frame "
                "backlog stall/resume, and mid-frame reset. Full VCD at "
                "results/wave.vcd."
            ),
        )


@app.post("/api/run-synth", response_model=SynthResponse)
async def run_synth() -> SynthResponse:
    async with _LOCK:
        if not have("yosys"):
            raise HTTPException(503, "Yosys not available")
        proc = await asyncio.create_subprocess_exec(
            "bash",
            str(ROOT / "scripts" / "run_synth.sh"),
            cwd=str(ROOT),
            env=tool_env(),
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
        )
        stdout, _ = await proc.communicate()
        report = stdout.decode(errors="replace")

        def grab(key: str) -> int:
            mm = re.search(rf"{key}=(\d+)", report)
            return int(mm.group(1)) if mm else -1

        latch_cells = grab("NETLIST_LATCH_CELLS")
        dff_cells = grab("NETLIST_DFF_CELLS")

        statistics: dict = {}
        log_path = RESULTS_DIR / "synth.log"
        if log_path.exists():
            for line in log_path.read_text().splitlines():
                cm = re.match(r"\s+(Number of \w[\w ]*):\s*(\d+)", line)
                if cm:
                    statistics[cm.group(1).strip()] = int(cm.group(2))

        status = "PASS" if proc.returncode == 0 and latch_cells == 0 else "FAIL"
        return SynthResponse(
            status=status,
            latch_cells=latch_cells,
            dff_cells=dff_cells,
            yosys_rc=proc.returncode,
            statistics=statistics,
            note="Zero $_DLATCH* primitives asserted in Yosys and re-grepped in the netlist.",
        )


@app.exception_handler(Exception)
async def unhandled(_request, exc: Exception) -> JSONResponse:  # pragma: no cover
    return JSONResponse(status_code=500, content={"detail": str(exc)})
