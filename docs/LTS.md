# climux LTS / Compatibility Matrix

## Supported targets (release artifacts)
- `x86_64-linux-musl` (CI build + tests on ubuntu)
- `aarch64-linux-musl` (cross-built release artifact)
- `x86_64-freebsd` (cross-built release artifact; runtime validation pending)
- `aarch64-freebsd` (cross-built release artifact; runtime validation pending)

## Compatibility policy
- Wire protocol tags/frames: backward-compatible within v1/v2 line; new tags are additive.
- MCP tool contract: existing 6 core tools remain stable (`list_panes`, `create_pane`, `send_input`, `read_pane_output`, `close_pane`, `wait_for_prompt`).
- Config keys: existing keys remain accepted; new keys are opt-in with safe defaults.
- CLI: existing command names/flags remain supported; new commands are additive.

## Security / operations
- Use `climux doctor --bundle` to export diagnostics.
- Use `climux config migrate --dry-run` before applying config normalization.
- MCP hardening: `--read-only`, `--allow-tool`, `--deny-tool`, `--require-approval`, `--token`.
- Unix socket peers are rejected on Linux when peer UID mismatches server UID.

## Release artifacts
- Release builds publish `climux-<target>.tar.gz`, `.sha256`, and `.sbom.txt`.
- Nightly soak workflow runs repeated `zig build test --summary all`.
