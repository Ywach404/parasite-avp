# third_party

The bases land here, gitignored, from `Scripts/fetch-bases.sh`, which
holds the pinned commits. Run it after a fresh checkout.

| Directory | Upstream | Role |
|---|---|---|
| `parasite-eve-pc/` | `khasinski/parasite-eve-pc` | The base: the native SDL port this app wraps, with PsyZ as a submodule |

Every change made to a base is a patch under `../patches/`, applied by
`Scripts/apply-patches.sh` and listed in `../UPSTREAM.md` with its reason.
