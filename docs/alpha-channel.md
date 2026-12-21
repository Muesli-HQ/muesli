# muesli alpha channel

Alpha is an opt-in update stream for insider builds. It replaces the existing
muesli app; it is not the old side-by-side MuesliCanary distribution.

| Property | Stable | Alpha |
| --- | --- | --- |
| Installed bundle | Muesli.app | Muesli.app |
| Bundle identifier | com.muesli.app | com.muesli.app |
| Executable | Muesli | Muesli |
| Application Support folder | Muesli | Muesli |
| Defaults / keychain identity | Existing stable identity | Same identity |
| CloudKit container | iCloud.com.mueslihq.muesli | Same production container |
| Update feed | appcast.xml | appcast-alpha.xml |
| Example version | 0.8.7 | 0.8.7-alpha.1 |
| Build badge | None | ALPHA |

The first manual installation of the alpha DMG is the opt-in. Subsequent checks
use the feed embedded in that installed build, including when shared preferences
contain an old Sparkle feed override. There is no Settings channel switch yet.
Normal stable installations do not subscribe to alpha.

## Prepare without publishing

Inspect configuration without building, signing, installing, or making requests:

```sh
./scripts/release-alpha.sh 0.8.7-alpha.1 --plan
```

Preparation requires the same Developer ID and production CloudKit/APNs
provisioning profile as stable, plus the existing notarization and Sparkle
signing credentials. It runs tests, builds with Xcode/App Intents, signs,
notarizes, and validates the artifact and candidate appcast:

```sh
MUESLI_PROVISIONING_PROFILE=/path/to/stable.provisionprofile \
  ./scripts/release-alpha.sh 0.8.7-alpha.1 --prepare
```

Set `MUESLI_PLUS_PREVIEW=1` to explicitly include the experimental Plus UI in
an alpha. Alpha is a general insider channel; it does not enable every
experimental feature automatically. Backend invitation/payment policy is
independent and must be ready before inviting users.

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
Before another release, sync feed metadata from main; stale history is rejected.

The initially empty feed contains no downloadable release. Adding it to this
feature branch does not publish it. GitHub tags, assets, and feeds in this
repository are public; restricted service access belongs in the backend.

## Versioning and returning to stable

Use `0.8.7-alpha.10` for the tag, display version, and artifact filename, and
`0.8.7a10` for CFBundleVersion and the appcast comparison version. Sparkle
ignores the suffix after a hyphen, so using the tag as the comparison version
would suppress alpha-to-alpha updates. Do not use the preprod channel's numeric
build scheme for this shared app identity. Tests exercise Sparkle's own
comparator across stable → alpha.1 → alpha.2 → alpha.10 → stable.
The alpha base must be newer than the currently published stable version.
Apple prerelease build numbers run from 1 to 255; advance the base version
instead of exceeding that range.

Promoting a feature to stable is a separate release decision, not an automatic
timer. Alpha installations remain on alpha until the user deliberately installs
a compatible stable build. Automated return to stable is not implemented here.
Never solve returning to stable by silently downgrading.

## Library safety and release validation

Using the same identity preserves the existing library location, defaults,
and keychain namespace; it is not a guarantee that experimental code cannot
damage data. There is no alpha-specific database migration or automatic library
backup in this change. Before distribution:

- Back up the library; use SQLite's backup API for a live database snapshot.
- Test a stable-to-alpha upgrade, then alpha-to-alpha Sparkle installation and
  relaunch against a synthetic library, checking meetings, recordings, settings,
  local models, sign-in, permissions, and CloudKit behavior.
- Confirm future schema changes remain compatible with the intended stable
  return build; document recovery before shipping an incompatible change.
- Verify the signed DMG's stable app identity, complete LocalVQE runtime,
  CloudKit/APNs entitlements, notarization, and Sparkle signature.

`--prepare` validates the packaged identity, signed cloud entitlements and update
artifact, but cannot establish real installation/data-migration behavior by
itself. Do not launch a staged alpha against a maintainer's live library as a
substitute for those synthetic upgrade tests.
