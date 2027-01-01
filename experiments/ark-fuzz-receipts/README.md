# Ark FFI subject receipts — offline scratch pilot

The user is the engineer who needs to tell whether a result applies to the
nested FFI harness, the wrapper tested by CI, or the runtime they ship. This
pilot exposes that distinction instead of letting a job title or successful
build stand in for a fixture verdict. It is not a runner and does not replace
any test. It contains no crypto, fixture bytes, or upstream code.

With Python 3.11+ and a local inert copy of the pinned source paths:

    PYTHONDONTWRITEBYTECODE=1 python3 experiments/ark-fuzz-receipts/audit.py --sources /path/to/source
    cd experiments/ark-fuzz-receipts
    PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v
    PYTHONDONTWRITEBYTECODE=1 python3 demo.py

Add --reports /path/to/report.json to display the caller's reported status in
the order of requested cases. demo.py shows the input shape. Use exact case
identifiers; config should name the toolchain, profile and feature tuple, and
fixture_set should name a precise suite revision. A build-only receipt stays
build-only. Nonidentical verdicts on the same case are flagged, not silently
resolved. Inputs are assumed to come from a trusted producer able to bind the
build and fixture run to the same artifact. This pilot does not authenticate
reports or verify artifacts; the source-map anchors are pin-specific, not a
parser or a source integrity check. Do not pass logs, secrets or case payloads.

Benchmarks compare a per-case scan and one-pass index under identical synthetic
report batches. They measure only in-memory report reduction (not JSON decoding,
compiler execution, installed size, fixture execution, or end-to-end latency).
