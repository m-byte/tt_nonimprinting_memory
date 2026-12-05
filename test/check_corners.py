"""Verify extracted timing and refresh-edge behavior in the submission build."""
import fnmatch
import json
import math
import os
import re
from pathlib import Path
import subprocess
import sys

run = Path(sys.argv[1]).resolve()
post, = run.glob("*-openroad-stapostpnr")
config = json.loads((post / "config.json").read_text())
models = ("tt_025C_3v30", "ss_125C_3v00", "ff_n40C_3v60",
          "tt_025C_1v80", "ff_n40C_1v98")
corners = {f"{rc}_{model}" for rc in ("min", "nom", "max") for model in models}
if set(config["STA_CORNERS"]) != corners:
    sys.exit("The hardening flow did not select the 15 required GF180 signoff corners")

metrics = json.loads((post / "state_out.json").read_text())["metrics"]
errors = []
for corner in sorted(corners):
    for key in ["timing__setup__ws", "timing__hold__ws",
                "design__max_cap_violation__count", "design__max_slew_violation__count",
                "design__max_fanout_violation__count"]:
        value = float(metrics[f"{key}__corner:{corner}"])
        failed = value != 0 if key.endswith("count") else value < 0
        if failed or not math.isfinite(value):
            errors.append(f"{corner} {key} = {value}")

# The strobe XOR has two possible leading edges. Check each separately,
# including the refresh-to-SPI crossing cut from normal synchronous STA.
state = json.loads((post / "state_in.json").read_text())
edge_check = Path(__file__).with_name("refresh_timing.tcl").resolve()
edge_reports = run / "refresh-edges"
edge_reports.mkdir(exist_ok=True)
for corner in sorted(corners):
    model, = [path for pattern, paths in config["LIB"].items()
              if fnmatch.fnmatchcase(corner, pattern) for path in paths]
    spef, = [path for pattern, path in state["spef"].items()
             if fnmatch.fnmatchcase(corner, pattern)]
    for old_phase in (0, 1):
        report = edge_reports / f"{corner}-from-{old_phase}.rpt"
        env = dict(os.environ, TOP=config["DESIGN_NAME"], NETLIST=state["nl"],
                   PARASITICS=spef, MODEL=model, OLD_PHASE=str(old_phase),
                   SOURCE_SLEW=str(config["CLOCK_TRANSITION_CONSTRAINT"]),
                   UNCERTAINTY=str(config["CLOCK_UNCERTAINTY_CONSTRAINT"]),
                   SCK_PERIOD=str(config["CLOCK_PERIOD"]))
        with report.open("w") as stream:
            subprocess.run(["sta", "-exit", str(edge_check)], stdout=stream,
                           stderr=subprocess.STDOUT, env=env, check=True)
        result = report.read_text()
        if result.count("slack (MET)") != 7 or re.search(r"^Error:", result, re.M):
            errors.append(f"Refresh edge check failed in {report}")
    for pin in (3, 4):
        report = edge_reports / f"{corner}-clear-{pin}.rpt"
        env = dict(os.environ, TOP=config["DESIGN_NAME"], NETLIST=state["nl"],
                   PARASITICS=spef, MODEL=model, PIN=str(pin))
        with report.open("w") as stream:
            subprocess.run(["sta", "-exit", str(edge_check.with_name("erase_timing.tcl"))],
                           stdout=stream, stderr=subprocess.STDOUT, env=env, check=True)
        result = report.read_text()
        arrivals = re.findall(r"^\s*([0-9.]+)\s+data arrival time", result, re.M)
        pulse_reports = result.split("Capture width ")[1:]
        if len(pulse_reports) != 2 or any(
                "required pulse width (low)" not in section or
                "slack (MET)" not in section or "(VIOLATED)" in section
                for section in pulse_reports):
            errors.append(f"10 ns CLEAR pulse check failed in {report}")
        if len(arrivals) != 3 or re.search(r"^Error:", result, re.M):
            errors.append(f"Erase timing check failed in {report}")
        else:
            print(f"{corner} CLEAR_{'A' if pin == 3 else 'B'} "
                  f"last data erased in {max(map(float, arrivals)):.5f} ns")
if errors:
    sys.exit("\n".join(errors))
