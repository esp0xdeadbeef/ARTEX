# nix overlay

This directory is **only** on the `nix-overlay` branch. It is never part of
`main` — `.github/workflows/sync-upstream.yml` copies its content onto
upstream's tree to produce `main`.

    overlay/flake.nix        -> flake.nix
    overlay/flake.lock       -> flake.lock
    overlay/nix/             -> nix/
    overlay/workflows/*.yml  -> .github/workflows/<name>.yml
    overlay/scripts/*.sh     -> scripts/<name>.sh

The mapping is `overlay_paths` in `overlay/scripts/sync-upstream.sh`. A file
here that no mapping places in the tree makes the sync fail (loudly) instead of
being dropped. Upstream's `.github/workflows/*` files are never imported: only
the reviewed overlay copies land in `main` (GITHUB_TOKEN cannot push workflow
changes, and the fork strips `pull_request` triggers). See
`overlay/nix/README.md` → "This fork" for the workflow.
