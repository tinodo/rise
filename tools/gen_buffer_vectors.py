#!/usr/bin/env python3
import importlib.util
import json
from functools import lru_cache
from pathlib import Path


BUILD_ROOT = Path(__file__).resolve().parents[1]
RISE_ROOT = BUILD_ROOT.parent
MODEL_PATH = RISE_ROOT / "RISE-K-BUFFER-MODEL-v2.0.py"
OUTPUT_PATH = (
    BUILD_ROOT
    / "tests"
    / "Rise.Core.Tests"
    / "GoldenVectors"
    / "buffer.json"
)

spec = importlib.util.spec_from_file_location("rise_buffer_reference", MODEL_PATH)
if spec is None or spec.loader is None:
    raise RuntimeError(f"Cannot load reference model at {MODEL_PATH}")
reference = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reference)

NEEDED_VMS = (1, 10, 100, 500, 1_000, 2_000, 5_000, 10_000)
FAULT_FREE_ATTEMPTS = (0, 50, 100, 300, 638, 1_000, 5_000)
TARGETS = (0.999, 0.9999)
POLICIES = (
    ("d023", "adaptive", None),
    ("calculated", "calculated", None),
    ("legacy-adaptive-10-percent", "adaptive", 1_000),
    ("fixed-10-percent", "fixed", 1_000),
)
DEFAULT_FLOOR_BASIS_POINTS = 200
DEFAULT_PROBE_WEIGHT = 0.25


@lru_cache(maxsize=None)
def calculated_buffer(needed_vms, effective_attempts, effective_failures, target):
    a, b = reference.posterior_parameters(
        effective_attempts,
        failures=effective_failures,
        q0=reference.DEFAULT_Q0,
        strength=reference.DEFAULT_STRENGTH,
        strength_cap=reference.DEFAULT_STRENGTH_CAP,
    )
    return reference.beta_binomial_buffer(needed_vms, a, b, target)


@lru_cache(maxsize=None)
def posterior(needed_vms, effective_attempts, effective_failures, target):
    del needed_vms, target
    return reference.posterior_parameters(
        effective_attempts,
        failures=effective_failures,
        q0=reference.DEFAULT_Q0,
        strength=reference.DEFAULT_STRENGTH,
        strength_cap=reference.DEFAULT_STRENGTH_CAP,
    )


def add_vector(
    vectors,
    case_id,
    needed_vms,
    target,
    policy_name,
    mode,
    start_basis_points,
    first_attempts=0,
    first_failures=0,
    probe_attempts=0,
    probe_failures=0,
    probe_weight=DEFAULT_PROBE_WEIGHT,
    sensitivity_mode=False,
):
    effective_attempts = first_attempts + probe_weight * probe_attempts
    effective_failures = first_failures + probe_weight * probe_failures
    a, b = posterior(
        needed_vms,
        effective_attempts,
        effective_failures,
        target,
    )
    calculated_k = calculated_buffer(
        needed_vms,
        effective_attempts,
        effective_failures,
        target,
    )

    if start_basis_points is None:
        start_k = calculated_buffer(needed_vms, 0, 0, target)
        floor_k = (needed_vms * DEFAULT_FLOOR_BASIS_POINTS + 9_999) // 10_000
        selected_k = (
            calculated_k
            if mode == "calculated"
            else max(floor_k, calculated_k)
        )
    else:
        selected_k = reference.policy_buffer(
            mode,
            needed_vms,
            calculated_k,
            start_basis_points,
            DEFAULT_FLOOR_BASIS_POINTS,
        )
        start_k = (needed_vms * start_basis_points + 9_999) // 10_000
        floor_k = (needed_vms * DEFAULT_FLOOR_BASIS_POINTS + 9_999) // 10_000

    success_probability = 1 - reference.beta_binomial_shortfall(
        selected_k,
        needed_vms + selected_k,
        a,
        b,
    )
    vectors.append(
        {
            "id": case_id,
            "input": {
                "mode": (
                    "fixedPercentage"
                    if mode == "fixed"
                    else mode
                ),
                "neededVms": needed_vms,
                "firstAttempts": first_attempts,
                "firstFailures": first_failures,
                "probeAttempts": probe_attempts,
                "probeFailures": probe_failures,
                "probeWeight": probe_weight,
                "sensitivityMode": sensitivity_mode,
                "startBasisPoints": start_basis_points,
                "floorBasisPoints": DEFAULT_FLOOR_BASIS_POINTS,
                "targetProbability": target,
                "priorFailureProbability": reference.DEFAULT_Q0,
                "priorStrength": reference.DEFAULT_STRENGTH,
                "strengthCap": reference.DEFAULT_STRENGTH_CAP,
            },
            "expected": {
                "k": selected_k,
                "calculatedK": calculated_k,
                "startK": start_k,
                "floorK": floor_k,
                "probability": success_probability,
                "distanceToTarget": success_probability - target,
                "policy": policy_name,
            },
        }
    )


def main():
    vectors = []
    for needed_vms in NEEDED_VMS:
        for attempts in FAULT_FREE_ATTEMPTS:
            for target in TARGETS:
                for policy_name, mode, start_basis_points in POLICIES:
                    add_vector(
                        vectors,
                        (
                            f"{policy_name}-n{needed_vms}-obs{attempts}"
                            f"-t{int(target * 10_000)}"
                        ),
                        needed_vms,
                        target,
                        policy_name,
                        mode,
                        start_basis_points,
                        first_attempts=attempts,
                    )

    failure_cases = (
        (10, 10, 1),
        (100, 300, 3),
        (1_000, 300, 3),
        (1_000, 1_000, 10),
        (5_000, 3_000, 30),
        (10_000, 5_000, 50),
    )
    for needed_vms, attempts, failures in failure_cases:
        for target in TARGETS:
            add_vector(
                vectors,
                (
                    f"d023-n{needed_vms}-obs{attempts}-fail{failures}"
                    f"-t{int(target * 10_000)}"
                ),
                needed_vms,
                target,
                "d023",
                "adaptive",
                None,
                first_attempts=attempts,
                first_failures=failures,
            )

    add_vector(
        vectors,
        "d023-weighted-probe-0-5",
        1_000,
        0.9999,
        "d023",
        "adaptive",
        None,
        probe_attempts=600,
        probe_weight=0.5,
    )
    add_vector(
        vectors,
        "sensitivity-probe-1-0",
        1_000,
        0.9999,
        "d023",
        "adaptive",
        None,
        probe_attempts=300,
        probe_weight=1.0,
        sensitivity_mode=True,
    )

    if len(vectors) < 300:
        raise RuntimeError(f"Expected at least 300 vectors, generated {len(vectors)}")

    payload = {
        "model": {
            "reference": "RISE-K-BUFFER-MODEL-v2.0.py",
            "count": len(vectors),
            "notes": [
                "D-023 adaptive values have no implicit start cap.",
                "Calculated-mode vectors expose the pure target calculation.",
                "The separately named 10-percent vectors preserve the old VB-08 cap.",
                "The fixed-percentage vectors are policy mode, not adaptive parity.",
                "The sensitivity-probe-1-0 vector requires explicit sensitivity mode.",
            ],
        },
        "vectors": vectors,
    }
    OUTPUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT_PATH.write_text(
        json.dumps(payload, ensure_ascii=False, indent=2, allow_nan=False) + "\n",
        encoding="utf-8",
    )
    print(f"Wrote {len(vectors)} vectors to {OUTPUT_PATH}")


if __name__ == "__main__":
    main()
