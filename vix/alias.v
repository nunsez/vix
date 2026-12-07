// The alias makes the import path `vix` resolve to the module at the repository
// root. V resolves an import by directory name, so without it `import vix` from
// `test/`, `middleware/` or `adapter/fast/` only worked when the checkout was
// itself named `vix` — not in a worktree, and not from an extracted release
// tarball. This directory holds no code.
@[alias: '@VMODROOT']
module vix
