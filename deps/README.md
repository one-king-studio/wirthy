# Vendored dependencies

Nothing is vendored yet. The Async Core lives in `src/async/` rather than here
because it is a *first-party* library we pin and may patch, not a third-party
drop.

When a third-party source arrives, it goes in `deps/<name>/`, is fetched by a
`scripts/fetch-<name>.sh` that pins a revision and verifies a checksum, and is
**not committed** (see `.gitignore`). The reference project's hard-won rule
applies: pin a fork you can patch, checksum it, and keep the fetch script as an
assertion that the tree carries the fixes — never a `sed` patch applied at build
time.
