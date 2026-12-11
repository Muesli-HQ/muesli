# Dictation model updates

Muesli-published dictation models (starting with **Cohere Transcribe 2** and **Cohere Transcribe 2 Nano** Metal 4 bundles on macOS 26+) can be updated without shipping a new app. Installed users see an **Update** pill on the sidebar's Models row and an inline **Update** button on the model card (with release notes and delta download size in the confirmation dialog). Nothing downloads until they confirm, and dictation keeps using the installed build until the atomic swap finishes.

## How it works

- **Slots.** Each managed dictation model (`BackendOption.model`) maps to a `DictationModelSlot` with a fixed runtime (e.g., `cohere-metal4`), cache folder, and bundled baseline release.
- **OS & app gating.** Each `DictationModelRelease` supports `minimum_app_version` and `minimum_macos_version`. Metal 4 releases require `minimum_macos_version: 26`, so macOS 15 users stay on MLX-8bit and are never offered an incompatible Metal 4 update.
- **0.8.7 → 0.8.7.1 MLX-to-Metal upgrade.** Existing macOS 26+ users with `mlx-8bit` auto-upgrade to Metal 4 on `prepare` (keeping offline MLX fallback until Metal loads cleanly). Subsequent weight updates arrive via the Sparkle-signed catalog.
- **Signed catalog.** `docs/models/dictation-models.json` is served by GitHub Pages at `https://muesli-hq.github.io/muesli/models/dictation-models.json` with a detached Ed25519 signature in `dictation-models.json.sig` made by the Sparkle update key. The app checks it at launch and when the Models page opens (at most every six hours). Unsigned, tampered, or malformed catalogs are ignored.
- **Atomic install.** Updates download into `<cache-folder>.pending-<rev>`, APFS-cloning unchanged files (such as `vocab.json` and `alignment.json`). After every size and SHA-256 verifies, `.muesli-dictation-release.json` is written, the folder swaps atomically into place, and the loaded engine is invalidated so the next dictation loads the new build.

## Publishing a new dictation model update

1. Upload the new bundle to `Muesli-HQ/<repo>` on Hugging Face and update `docs/models/dictation-models.json` with a higher `sequence`, pinned 40-char commit `revision`, and exact file `size` + lowercase `sha256` digests.
2. Sign the catalog with the Sparkle Ed25519 key:
   ```bash
   scripts/sign_dictation_model_catalog.sh
   ```
3. Commit `docs/models/dictation-models.json` and `docs/models/dictation-models.json.sig` in a PR.

## Testing locally

Dev and lane builds (not `com.muesli.app`) can read an unsigned local catalog:

```bash
MUESLI_DICTATION_MODEL_CATALOG_URL=file:///path/to/dictation-models.json \
MUESLI_DICTATION_MODEL_CATALOG_ALLOW_UNSIGNED=1 \
  /Applications/MuesliDevB.app/Contents/MacOS/MuesliDevB
```
