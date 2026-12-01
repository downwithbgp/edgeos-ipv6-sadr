# Canary authorization provenance (Phase VI-I, 2026-11-30)

This note separates the authorization basis from the technical result. It does not create or imply
approval that did not exist.

## First canary run

- **Basis:** the Phase VI-I maintainer instruction §7 (conditional single-rule canary authorization)
  plus the operator readiness confirmation in session.
- **Record:** `docs/phase-vi-i/canary-authorization-1.json`, created 2026-11-30T19:35:38Z (before the
  mutation), `not_after` 2026-11-30T19:45:38Z, consumed 2026-11-30T19:37:38Z.
- **Execution:** exact rule verified 19:37:38Z; device-local recovery verified absence 19:37:48Z.
- **Preserved procedural deficiency:** the independent operator session ended at 19:33Z, before the
  mutation. The in-session confirmation was present, but the independent session was not staffed at
  execution. The run is retained as technically passing and is **not** the qualifying run.

## Staffed second canary run

- **Basis:** the maintainer's explicit separate decision in this session — *"Re-run with a freshly
  staffed independent session"* — made after the first run's readiness deviation and **before** the
  second mutation. This was the authorization for the re-run, not a retroactive approval of the
  first run.
- **Record:** `docs/phase-vi-i/canary-authorization-2.json`, created 2026-11-30T19:50:00Z (before the
  mutation), `not_after` 2026-11-30T20:00:00Z, consumed 2026-11-30T19:50:20Z.
- **Execution:** exact rule verified 19:50:20Z; device-local recovery verified absence 19:50:31Z;
  the independent operator session was established before and after and remained logged in.
- **Formal artifact:** no separately signed authorization document exists beyond this implementation
  record. The approval evidence is the maintainer's explicit in-session decision. If a different
  formal artifact is required, it must be supplied by the maintainer; this note does not fabricate
  one.

## Consequence for Phase VII-A

The staffed run establishes the technical recovery behavior; it does not authorize an R2 execution.
The full R2 session requires the separate conditional authorization in the Phase VII-A maintainer
instruction and a fresh record with `not_before` at the actual operator execution initiation and
`not_after = not_before + 600 s`, bound to the final executable manifest and the exact R2 envelope.
