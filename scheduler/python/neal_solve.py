#!/usr/bin/env python3
"""neal helper for the annealing scheduler.

Usage: neal_solve.py INPUT.json OUTPUT.json

INPUT  {"num_vars": n, "linear": [[i, c], ...], "quadratic": [[i, j, c], ...],
        "offset": c, "params": {"num_reads": r, "num_sweeps": s, "seed": k}}
OUTPUT {"samples": [[0/1, ...], ...], "energies": [...], "sampling_ns": t,
        "sampler": "...", "version": "..."}

Energies include the offset. Samples are sorted by energy (best first).
Needs dwave-samplers (pulled in by `pip install dwave-neal`); no other deps.
"""
import json
import sys
import time

import dimod

try:
    from dwave.samplers import SimulatedAnnealingSampler
    import dwave.samplers as _pkg
except ImportError:  # older installs only have the neal shim
    from neal import SimulatedAnnealingSampler
    import neal as _pkg


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as f:
        prob = json.load(f)
    n = prob["num_vars"]
    q = {(i, i): 0.0 for i in range(n)}  # keep every variable in the sample
    for i, c in prob["linear"]:
        q[(i, i)] += c
    for i, j, c in prob["quadratic"]:
        q[(i, j)] = q.get((i, j), 0.0) + c
    params = prob.get("params", {})
    kwargs = {}
    if params.get("num_reads"):
        kwargs["num_reads"] = params["num_reads"]
    if params.get("num_sweeps"):
        kwargs["num_sweeps"] = params["num_sweeps"]
    if params.get("seed") is not None:
        kwargs["seed"] = params["seed"] % (2**32)

    sampler = SimulatedAnnealingSampler()
    t0 = time.perf_counter_ns()
    bqm = dimod.BinaryQuadraticModel.from_qubo(q, offset=prob.get("offset", 0.0))
    ss = sampler.sample(bqm, **kwargs)
    elapsed = time.perf_counter_ns() - t0

    rows = sorted(ss.data(["sample", "energy"]), key=lambda r: r.energy)
    out = {
        "samples": [[int(r.sample[i]) for i in range(n)] for r in rows],
        "energies": [float(r.energy) for r in rows],
        "sampling_ns": elapsed,
        "sampler": SimulatedAnnealingSampler.__module__,
        "version": getattr(_pkg, "__version__", "unknown"),
    }
    with open(argv[2], "w", encoding="utf-8") as f:
        json.dump(out, f)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
