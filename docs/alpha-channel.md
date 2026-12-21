# muesli alpha channel

Alpha is an opt-in update stream for insider builds. It replaces the existing
muesli app and uses the same library.

| Property | Stable | Alpha |
| --- | --- | --- |
| Installed bundle | Muesli.app | Muesli.app |
| Bundle identifier | com.muesli.app | com.muesli.app |
| Executable | Muesli | Muesli |
| Application Support folder | Muesli | Muesli |
| Defaults / keychain identity | Existing stable identity | Same identity |
| CloudKit container | iCloud.com.mueslihq.muesli | Same production container |
| Update feed | appcast.xml | appcast-alpha.xml |
| Example version | 0.8.8 | 0.8.9-alpha.1 |
| Build badge | None | ALPHA |

The first manual installation of the alpha DMG is the opt-in. Subsequent checks
use the feed embedded in that installed build, including when shared preferences
contain an old Sparkle feed override. There is no Settings channel switch yet.
Normal stable installations do not subscribe to alpha.

## Muesli Plus preview

On the Plus branch, set `MUESLI_PLUS_PREVIEW=1` during alpha preparation to
include the experimental sharing UI. It defaults to off. Check the backend
invitation and payment configuration before inviting testers.

## Prepare without publishing

Inspect configuration without building, signing, installing, or making requests:

```sh
./scripts/release-alpha.sh 0.8.9-alpha.1 --plan
```

Preparation requires the same Developer ID and production CloudKit/APNs
provisioning profile as stable, plus the existing notarization and Sparkle
signing credentials. It runs tests, builds with Xcode/App Intents, signs,
notarizes, and validates the artifact and candidate appcast:

```sh
MUESLI_PROVISIONING_PROFILE=/path/to/stable.provisionprofile \
  ./scripts/release-alpha.sh 0.8.9-alpha.1 --prepare
```

Artifacts are staged under `dist-release/alpha/<version>/`. Preparation never
replaces `/Applications/Muesli.app`, launches the staged app, or copies, modifies,
or deletes the user's library. The output DMG is `Muesli-<version>.dmg`.

## Publish when separately authorized

`--publish` performs preparation, creates an annotated tag and GitHub
prerelease, verifies the uploaded artifact, and writes the candidate to
`docs/appcast-alpha.xml`. It does not commit, push, or merge feed metadata.
It never marks the prerelease as latest or updates the stable feed, download
page, or Homebrew tap.

GitHub Pages serves `main:/docs`. Publish **only the alpha appcast change**
through a separate metadata-only PR to main, after the artifact is verified
and publicly downloadable. Do not merge the feature branch to publish the
feed. Until that PR is merged, installed alphas do not discover the new item.
Before another release, sync feed metadata from main. The publisher fetches
both feeds again after verifying the hosted DMG. A newer or equal alpha blocks
publication. If an earlier alpha landed during preparation, the candidate
preserves that entry. CI checks that a metadata PR prepends one release and
preserves existing items. For each new entry, including the first, CI checks
the download size and signature format and compares its version with the stable
feed and the latest public stable GitHub release. Publish one alpha at a time
through the metadata merge.

Each prerelease includes a versioned XML snapshot alongside its DMG. If the
script stops after publication, recover the pending metadata from a clean
checkout on the signing Mac, using the actual published version.

~~~sh
./scripts/release-alpha.sh 0.8.9-alpha.1 --recover-feed
~~~

Recovery downloads the public prerelease, verifies the DMG against the snapshot,
and checks the app identity, signing key, entitlements and notarization. It
inserts only that version's item into the latest feed from main. Review the
resulting change to the alpha appcast and submit it through the same metadata
PR process. Recovery never rebuilds, retags or edits a GitHub release.

The feed starts empty. Tags, assets, and feeds in this repository are public.

## Versioning and returning to stable

Use `0.8.9-alpha.10` for the tag, display version, and artifact filename, and
`0.8.9a10` for CFBundleVersion and the appcast comparison version. Sparkle
ignores the suffix after a hyphen, so using the tag as the comparison version
would suppress alpha-to-alpha updates. Do not use the preprod channel's numeric
build scheme for this shared app identity. Tests exercise Sparkle's own
comparator across stable → alpha.1 → alpha.2 → alpha.10 → stable.
The alpha base must be newer than both the stable feed and the latest public
stable GitHub release. Publication checks both before building and again before
making the draft public.
Apple prerelease build numbers run from 1 to 255. Advance the base version
instead of exceeding that range.

Promotion to stable requires a separate release. To leave alpha, install a
compatible stable build that supports the current library schema and is newer
than the installed alpha.

## Library safety and release validation

Using the same identity preserves the existing library location, defaults,
and keychain namespace. The installer reuses the existing library without making a
backup. Complete these checks before distribution.

- Back up the library. Use SQLite's backup API for a live database snapshot.
- Test a stable-to-alpha upgrade, then alpha-to-alpha Sparkle installation and
  relaunch against a synthetic library, checking meetings, recordings, settings,
  local models, sign-in, permissions, and CloudKit behavior.
- Confirm future schema changes remain compatible with the intended stable
  return build. Document recovery before shipping an incompatible change.
- Verify the signed DMG's stable app identity, complete LocalVQE runtime,
  CloudKit/APNs entitlements, notarization, and Sparkle signature.

`--prepare` validates the packaged identity, signed cloud entitlements and update
artifact, but cannot establish real installation/data-migration behavior by
itself. Do not launch a staged alpha against a maintainer's live library as a
substitute for those synthetic upgrade tests.
