# Project instructions

ramusLite: a SQLite VFS in Zig (C ABI) with instant in-process forks of a
database. See `HANDOFF.md` for the current state.

## Zig
- Run `zig version` before writing Zig code (the project targets 0.17.1).
- Verify std and build-system APIs against the installed library
  (`/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std`); never invent APIs.
- No external dependencies: Zig std only.

## Workflow
- Work proceeds in agreed steps; commit at the end of each step.
- `LIMITATIONS.md` is the register of known limitations (ids `L<n>`, never
  deleted, closed with a pointer to the fix). Update it at the end of every
  step and whenever a limitation is found.
- `HANDOFF.md` is the compact current-state snapshot for a fresh session
  (under ~150 lines): update it at the end of every step; record a next task
  only if it was agreed.
- Do not optimize before benchmark numbers exist. If a design decision turns
  out to be bad, show the numbers and propose an alternative; do not change it
  silently.
