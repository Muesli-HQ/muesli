# CI runner routing

GitHub-hosted runners are the default for every workflow, including maintainer
PRs, pushes to `main`, merges, reviews, automation and ordinary manual runs.
Only `ci.yml` can opt into Blacksmith, in `Muesli-HQ/muesli`, when the original
triggering actor (`github.actor`) is `pHequals7`:

| Run | Runner provider |
| --- | --- |
| PR with `ci:blacksmith`, triggered by `pHequals7` | Blacksmith |
| PR without `ci:blacksmith` | GitHub |
| Community/bot-triggered update, even with `ci:blacksmith` | GitHub |
| Push or merge into `main`, regardless of PR label | GitHub |
| `merge_group` with `BLACKSMITH_MERGE_QUEUE_ENABLED=true`, M5 MQ disabled, triggered by `pHequals7` | Blacksmith |
| Ordinary manual CI run | GitHub |
| Explicit manual Blacksmith cache warm-up on `main` by `pHequals7` | Blacksmith |
| All other workflows and fork-repository runs | GitHub |

## Native checks and single-VM hosted PR pipeline

On the default hosted path, one `macos-26` job (`test (native)`) prepares the
Swift debug test build and Metal library once in a shared scratch path, runs
`core`, `dictation-transcription`, and `meetings` in separate processes using
that build, reuses the same debug SwiftPM graph for `./scripts/test_packaged_cli.sh`
(with `MUESLI_SWIFTPM_BUILD_SYSTEM=native`), and runs `AIElementsSwift` tests
plus generated-icon verification. Each shard checks its reported methods against
SwiftPM discovery and logs its top 10 slowest test cases.

This caps peak hosted `macos-26` VM demand at **1 VM per ordinary PR** (down
from 4) and eliminates duplicate dependency compilation across separate runners.

## Hosted release compilation and Merge Queue

Hosted `build_release` runs automatically on:
- `push` to `main` (clean build + updates the main release cache),
- `merge_group` batches (GitHub Merge Queue pre-merge validation, whenever the
  batch includes native, packaging, CI-config, or unclassified changes;
  `merge_group` diffs `base_sha..head_sha` and fails closed to full CI if the
  diff cannot be computed),
- `workflow_dispatch` (including Blacksmith cache warm-up), and
- ready-for-review PRs explicitly opted in with the `ci:release-check` label.

Docs-only and metadata-only `merge_group` batches skip `build_release` and
`test (native)` while still running `classifier-tests`, `update-flow` (when
`full_ci` applies), and `ci-gate`. Ordinary hosted PRs skip `build_release` to
avoid adding 35+ minutes of cold release compilation to every PR iteration;
`ci-gate` still fails closed when `build_release` or `test (native)` is
required. Self-hosted `self-host` M5 PRs continue to run release compilation on
every ready PR via `pr-macos.yml`, and `merge_group` batches also run release
compilation plus all native checks on the private M5 via `merge-queue-macos.yml`
when both `M5_CI_ENABLED=true` and `M5_MERGE_QUEUE_ENABLED=true` are set. When
both GitHub-hosted `macos-26` and the private M5 are unavailable, a maintainer
can temporarily set the repository variable `BLACKSMITH_MERGE_QUEUE_ENABLED=true`
(default `false`) to route `pHequals7`-triggered `merge_group` batches on
`refs/heads/gh-readonly-queue/main/*` to Blacksmith; M5 still takes precedence
when both M5 variables are `true`, pushes to `main` stay on GitHub, and the
variable should be reset to `false` once normal runners return.

## Accelerate a selected PR

Add the repository label `ci:blacksmith`, either in the PR sidebar or with:

```bash
gh pr edit 698 --repo Muesli-HQ/muesli --add-label ci:blacksmith
```

Adding the label starts a fresh `pull_request` CI run. It keeps the same PR
merge-ref checkout, test requirements and `ci-gate` check as normal CI, and
cancels the superseded run through the existing per-PR concurrency group.
Subsequent updates triggered by `pHequals7` stay on Blacksmith while labelled.
This is an explicit selection of the PR, including a community or bot PR the
maintainer chooses to accelerate; there is no hardcoded exception for #698.
Community activity does not independently opt into paid compute.

Remove the label to start replacement GitHub CI and cancel the paid run:

```bash
gh pr edit 698 --repo Muesli-HQ/muesli --remove-label ci:blacksmith
```

A rerun uses the original event/actor/label snapshot, not the current labels or
`github.triggering_actor`. Change the label to request a fresh provider choice;
remove and re-add it to reselect Blacksmith after a contributor-triggered update.
Unrelated label events allocate no runners and use a separate concurrency group.
Their skipped gate is named `ignored-label-event`, so they neither cancel real
CI nor replace its required `ci-gate` status with a skipped success.

Runner selection is evaluated before jobs start. There is no routing job that
must first wait for a GitHub runner. `scripts/test_ci_runner_routing.py` exercises
the actual expressions, label events, cancellation groups, warm-up boundaries,
and default routing across the other workflows.

## Manually warm Blacksmith's main cache

After this workflow change is merged, open **Actions → CI → Run workflow**, select
**main**, and enable **Warm Blacksmith release cache on main**. CLI equivalent:

```bash
gh workflow run ci.yml --repo Muesli-HQ/muesli --ref main \
  -f warm_blacksmith_cache=true
```

This paid operation runs the release build, lightweight policy checks and cache
maintenance. It skips the test shards, AIElements tests, packaged CLI smoke test
and update-flow check. The final check is `blacksmith-cache-warm`, not `ci-gate`;
a cache warm-up must not substitute for complete CI. Its concurrency group is
separate from ordinary `main` CI, so warming and post-merge checks do not cancel
one another.

Only `pHequals7` can request this mode in the upstream repository on `main` with
release caching enabled. Invalid requests fail validation before native jobs or
cache credentials are used. Ordinary manual runs remain on GitHub and do not
write release snapshots. Warm-up always compiles cleanly, then saves the exact
main-commit snapshot or verifies it already exists. Lookup/save failure fails
warm-up explicitly. Matching PRs can then restore that main snapshot from
Blacksmith. A cache miss still compiles normally.

## Checkout, cache isolation and retention

Keep `actions/checkout` and its existing inputs. Paid cached Git checkout/sticky
disks are not enabled. Blacksmith redirects normal Actions cache operations to
its separate backend; the providers do not share snapshots. Only compatible
fingerprints can be reused, and compilation always runs after restoring.
Expect colder caches when Blacksmith is used infrequently.

GitHub main pushes and authorized Blacksmith main warm-ups each retain their
provider's newest three main release snapshots. PRs never write these snapshots
or receive cache-maintenance credentials. Cleanup requires a successful main
build and a saved or verified exact-commit replacement; an exact-hit retry can
finish interrupted cleanup without overwriting a snapshot.

Blacksmith maintenance uses the repository secret `BLACKSMITH_CACHE_TOKEN`, an
organization service token with cache-management access. It is supplied only to
the trusted-main maintenance job. CLI 0.5.3 is checksum-pinned and auto-updates
are disabled. Authentication/inventory failures fail closed.

Retention reads all pages, checks the populated replacement before every exact
key/version/scope/variant deletion, and verifies removal. Other namespaces,
PR/feature scopes and LocalVQE caches are untouched. Older overlapping jobs
cannot delete newer snapshots. Each provider serializes maintenance independently;
cleanup failure fails the final check without preventing unrelated tests.

The separate `ci-build-cache-experiment.yml` remains opt-in but defaults to
GitHub. The historical Blacksmith benchmark below was run before the switch to
label-based opt-in; it verifies same-branch reuse, not production main-to-PR
reuse. The new manual main warm-up needs a live run after merge before claiming
that complete path has been verified.

Verified on Blacksmith macOS 26 in
[benchmark run 40880908083](https://github.com/Muesli-HQ/muesli/actions/runs/40880908083):

| Scenario | Build | Restore | Measured pipeline |
| --- | ---: | ---: | ---: |
| Cold | 359.0 s | — | 367.6 s |
| Warm, unchanged source | 282.3 s | 9.5 s | 292.3 s |
| Warm, edited source | 277.8 s | 11.7 s | 291.5 s |

Both warm jobs restored the same exact 1.97 GB cache. The edited binary marker
was verified. Reuse reduced the measured pipeline by about 20%, but SwiftPM
still recompiled substantial portions of the build. This is one measured run,
not a general performance guarantee. The temporary experiment cache was removed
after verification using exact key/version/scope/variant deletion, preserving
other entries. Production retention selection is covered by synthetic fixtures;
there were no main release snapshots on Blacksmith yet when this was tested.

References: [GitHub contexts](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts),
[Blacksmith Actions cache](https://docs.blacksmith.sh/blacksmith-caching/dependencies-actions).

Workflow expressions are policy, not a provider-side billing boundary against
edited YAML. Review workflow changes before authorizing contributor runs.
Organization-managed security checks and external reviews are configured
separately and are not accelerated by the PR label.

### Private Mac test runner

A maintainer can add `self-host` to their own same-repository PR to run the
core, dictation-transcription and meetings shards, release compilation, AI Elements
tests/icon validation, and packaged CLI smoke checks on the private M5 Pro.
One runner accepts one job at a time. Checks use persistent, runner-specific
test-debug, CLI-debug, release, AI Elements and LocalVQE caches. Each invocation still builds
and executes its checks. Linux checks and external reviews use ordinary routing. Pushes and merges use GitHub. Blacksmith takes precedence if both
labels are present. Remove self-host to start replacement hosted CI.

Deployment: install the PR tests workflow in Muesli-HQ/muesli-private-ci on
main. Create a public-repo environment named m5-dispatch restricted to the
main branch; store M5_DISPATCH_TOKEN there (a fine-grained token restricted
to the private repository, Actions read/write). Never put this credential
in public repository secrets or a PR job. Log in to the macOS desktop as
`githubci` so the runner's LaunchAgent starts and the native UI tests have
access to AppKit's pasteboard service. The desktop can stay locked.
The LaunchAgent uses `caffeinate -i` to keep the Mac available for jobs.
The private workflow runs the core and dictation/transcription shards under
`caffeinate -du` to wake the display and hold it awake until each shard exits.
Between those steps the display can sleep normally.
Only after configuration, enable the repository variable M5_CI_ENABLED=true.
To also route `pHequals7`-triggered Merge Queue (`merge_group`) batches on
`refs/heads/gh-readonly-queue/main/*` to the private M5 (always running release
compilation plus all test shards, AI Elements, and CLI smoke checks via
`merge-queue-macos.yml`), install `merge-queue-macos.yml` in
`Muesli-HQ/muesli-private-ci` on `main` and then set
`M5_MERGE_QUEUE_ENABLED=true`. Pushes to `main` remain on GitHub-hosted runners
so hosted release caches stay warm. Setting `M5_MERGE_QUEUE_ENABLED=false`
applies to **new** `merge_group` runs; any batch that already evaluated
`self_host=true` stays on the M5 path until cancelled/removed and re-enqueued
so the new run re-evaluates the variable. Enqueueing a reviewed contributor or
fork PR into `main`'s Merge Queue while `M5_MERGE_QUEUE_ENABLED=true` also
authorizes running that merge batch on the private M5 runner — review fork PR
code before enqueueing, or set `M5_MERGE_QUEUE_ENABLED=false` beforehand.
An offline runner can queue work; removal of the label replaces the public
check, and already-running private tests can be cancelled in private Actions.
The gate requires success for the current attempt and merge SHA. Use the
ordinary hosted run if a self-hosted test fails; investigate the discrepancy.

The PR check is named **macOS build and tests (M5)**. The dispatcher reads
the merge SHA from its verification step and runs the private `pr-macos.yml`
workflow. It publishes **M5 runner result** on the tested merge commit with
a link to the public run attempt. The waiting job checks that link and the
status author so a previous attempt cannot satisfy the current gate. The
dispatcher also recognizes the previous M5 job names for open PRs.

The private workflow prepares the Swift test products and Metal library once
in the M5's persistent debug scratch directory. Core, dictation/transcription,
and meetings each run the shared shard script with `--reuse-build`, including
its test coverage audit. A preparation failure skips all three shards. A test
failure still allows the remaining shards to run. Draft PRs skip release
compilation in both routes.
Cache roots live under the runner account's Library/Caches directory and remain
on the Mac. Architecture/toolchain changes select a new root. LocalVQE uses a
build-script fingerprint and validates the complete runtime before reuse.

The private all-macOS job has a 75-minute execution limit. Its dispatcher
allows 90 minutes for queueing and completion, and the public check polls
for up to 100 minutes. These are failure bounds, not intentional delays.
LocalVQE retains the current fingerprint plus two older entries under an
exclusive kernel cache lock that releases when its process exits.

### Xcode Cloud CI and Merge Queue

A maintainer can add `ci:xcode-cloud` to their own same-repository PR (when
`XCODE_CLOUD_CI_ENABLED=true`) to run Muesli's native CI suite on Apple's
Xcode Cloud macOS compute (included free compute hours with the Apple Developer
Program) instead of waiting for GitHub-hosted `macos-26` runners.

#### Precedence & eligibility

- **Pull requests:** `ci:blacksmith` (explicit paid override) > `self-host`
  (when `M5_CI_ENABLED=true`) > `ci:xcode-cloud` (when
  `XCODE_CLOUD_CI_ENABLED=true`) > GitHub-hosted `macos-26`. PR routing requires
  `pHequals7` as the PR author, actor, and triggering actor (and a same-repo PR
  targeting `main`); another maintainer's labelled PR uses hosted CI.
- **Merge Queue (`merge_group`):** private M5 (`M5_CI_ENABLED=true` and
  `M5_MERGE_QUEUE_ENABLED=true`) > Xcode Cloud (`XCODE_CLOUD_CI_ENABLED=true`
  and `XCODE_CLOUD_MERGE_QUEUE_ENABLED=true`) > Blacksmith
  (`BLACKSMITH_MERGE_QUEUE_ENABLED=true`) > GitHub-hosted `macos-26`. Merge
  Queue routing requires `pHequals7` as both actor and triggering actor.
- **Pushes to `main`:** remain on GitHub-hosted runners so hosted release
  caches stay warm.

#### Architecture

- `native/MuesliXcodeCloud/MuesliXcodeCloud.xcodeproj` is a committed minimal
  macOS **Framework** wrapper (`productType: FRAMEWORK`, `CODE_SIGNING_ALLOWED=NO`)
  generated from `native/MuesliXcodeCloud/project.yml` with `projectFormat: xcode14_0`
  (`objectVersion = 56`). Using a framework product avoids requiring a Mac App
  Store app record for Muesli.
- `native/MuesliXcodeCloud/ci_scripts/ci_post_clone.sh` logs toolchain metadata
  and installs `cmake` via Homebrew when missing (needed for LocalVQE).
- `native/MuesliXcodeCloud/ci_scripts/ci_pre_xcodebuild.sh` delegates build
  actions to `scripts/run_ci_xcode_cloud.sh`, which runs:
  - `scripts/run_ci_test_shard.sh --prepare-only core`
  - `core`, `dictation-transcription`, and `meetings` shards (`--reuse-build`)
  - `scripts/test_packaged_cli.sh` (`MUESLI_SWIFTPM_BUILD_SYSTEM=native`)
  - `swift test --package-path native/AIElementsSwift` and icon diff check
  - `swift build ... -c release --product MuesliNativeApp --force-resolved-versions`
    when `$CI_BRANCH` is `ci/xcode-cloud/mq-*`, `ci/xcode-cloud/pr-release-*`, or `main`.
- `.github/workflows/xcode-cloud-dispatch.yml` runs strictly from
  `refs/heads/main` inside the `main`-restricted `xcode-cloud-dispatch`
  environment and executes `scripts/xcode_cloud_dispatch.py`. It never checks
  out or executes PR code.
- After validating the waiting job (`macOS build and tests (Xcode Cloud)`),
  actor, repository, label/toggle eligibility, and merge commit ownership/freshness,
  the dispatcher pushes an ephemeral branch
  `ci/xcode-cloud/<mode>-<run_id>-<attempt>-<merge_sha>` pointing at the exact
  merge SHA (so `scripts/run_ci_xcode_cloud.sh` verifies `HEAD` against the
  requested commit independently of Apple's optional `sourceCommit` field),
  waits for App Store Connect to sync that `scmGitReference`, triggers
  `POST /v1/ciBuildRuns` (checking existing runs before retrying transient POST
  errors), polls until completion (refreshing ES256 JWTs before expiry), posts
  **Xcode Cloud runner result** on the merge commit with the attempt URL, and
  always deletes the ephemeral branch in a `finally` block (including on
  reattachment when the ref still matches `merge_sha`).
- Apple's public App Store Connect API (`v1/ciBuildRuns`) does not expose a
  cancel endpoint. If a public PR run is superseded/cancelled, the dispatcher
  stops polling and deletes the ephemeral branch; cancel any obsolete
  in-progress cloud build manually in Xcode or App Store Connect if needed.
- If a dispatcher crashes or branch deletion logs a warning, list and clean up
  abandoned ephemeral branches after confirming no matching CI run is active:
  ```bash
  git ls-remote --heads origin 'ci/xcode-cloud/*'
  git push origin --delete ci/xcode-cloud/<abandoned-branch>
  ```
- `scripts/test_xcode_cloud_dispatch.py` and `scripts/test_run_ci_xcode_cloud.sh`
  verify JWT signing/refresh, eligibility/precedence, stale-ref rejection,
  idempotency, cleanup, and producer/gate status matching offline.

#### Security boundary

- Credentials live only in the `main`-restricted `xcode-cloud-dispatch` GitHub
  environment: `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_PRIVATE_KEY`,
  `XCODE_CLOUD_WORKFLOW_ID`, and optional `XCODE_CLOUD_REPOSITORY_ID`. Never
  store App Store Connect `.p8` keys in repository secrets or PR jobs.
- Enqueueing a reviewed contributor or fork PR into `main`'s Merge Queue while
  `XCODE_CLOUD_MERGE_QUEUE_ENABLED=true` authorizes running that merge batch on
  Xcode Cloud — review fork PR code before enqueueing, or set
  `XCODE_CLOUD_MERGE_QUEUE_ENABLED=false` beforehand.
- Setting `XCODE_CLOUD_MERGE_QUEUE_ENABLED=false` applies to **new**
  `merge_group` runs; in-flight batches must be cancelled/removed and
  re-enqueued to re-evaluate the variable.

#### One-time App Store Connect and `asc` CLI setup

1. Create an App Store Connect API key (with Xcode Cloud access) at
   `https://appstoreconnect.apple.com/access/integrations/api`, download
   `AuthKey_<KEY_ID>.p8`, and log in locally without pasting the key into chat:
   ```bash
   asc auth login --name muesli-ci --key-id KEY_ID --issuer-id ISSUER_ID --private-key /path/to/AuthKey_KEY_ID.p8
   ```
2. Complete the one-time GitHub ↔ Xcode Cloud onboarding in Xcode: open
   `native/MuesliXcodeCloud/MuesliXcodeCloud.xcodeproj`, open **Report Navigator → Cloud → Get Started**,
   select the `MuesliXcodeCloudRunner` framework product, and grant the Xcode
   Cloud GitHub App access to `Muesli-HQ/muesli`. Xcode creates
   `native/MuesliXcodeCloud/MuesliXcodeCloud.xcodeproj/xcshareddata/xcodecloud/manifest.json`
   (`productType: XCODE_CLOUD_PRODUCT`); commit that file so Xcode and Xcode
   Cloud recognize the product (never commit `xcuserdata/`).
3. Discover the product, repository, macOS, and Xcode IDs with `asc`
   (verified IDs for Muesli's toolchain: `macOsVersion`
   `c538a952-ac84-4277-bea4-b9dab48bb96c` for `macOS Tahoe 26.5.1` (`25F80`) and
   `xcodeVersion` `42533094-17d3-46b2-ada5-1f94ceb94b61` for `Xcode 26.6` (`17F113`)):
   ```bash
   asc xcode-cloud products list --product-type FRAMEWORK
   asc xcode-cloud products primary-repositories --id PRODUCT_ID
   asc xcode-cloud macos-versions list
   asc xcode-cloud xcode-versions list
   ```
4. Create a manual-trigger workflow (`workflow.json`) with **no automatic start
   conditions** using `asc xcode-cloud workflows create --file ./workflow.json`:
   ```json
   {
     "data": {
       "type": "ciWorkflows",
       "attributes": {
         "name": "Muesli CI",
         "description": "Dispatched by GitHub Actions for ci:xcode-cloud PRs and Merge Queue",
         "branchStartCondition": null,
         "tagStartCondition": null,
         "pullRequestStartCondition": null,
         "scheduledStartCondition": null,
         "manualBranchStartCondition": {
           "source": {
             "isAllMatch": true,
             "patterns": []
           }
         },
         "actions": [
           {
             "name": "Run Muesli CI",
             "actionType": "BUILD",
             "platform": "MACOS",
             "scheme": "MuesliXcodeCloudRunner",
             "destination": "ANY_MAC",
             "isRequiredToPass": true
           }
         ],
         "isEnabled": true,
         "isLockedForEditing": false,
         "clean": true,
         "containerFilePath": "native/MuesliXcodeCloud/MuesliXcodeCloud.xcodeproj"
       },
       "relationships": {
         "product": { "data": { "type": "ciProducts", "id": "PRODUCT_ID" } },
         "repository": { "data": { "type": "scmRepositories", "id": "REPOSITORY_ID" } },
         "macOsVersion": { "data": { "type": "ciMacOsVersions", "id": "MACOS_VERSION_ID" } },
         "xcodeVersion": { "data": { "type": "ciXcodeVersions", "id": "XCODE_VERSION_ID" } }
       }
     }
   }
   ```
5. Create the `ci:xcode-cloud` label and a `main`-restricted GitHub environment
   named `xcode-cloud-dispatch`, upload `ASC_KEY_ID`, `ASC_ISSUER_ID`,
   `ASC_PRIVATE_KEY`, `XCODE_CLOUD_WORKFLOW_ID`, and optionally
   `XCODE_CLOUD_REPOSITORY_ID`, then enable `XCODE_CLOUD_CI_ENABLED=true` (and
   `XCODE_CLOUD_MERGE_QUEUE_ENABLED=true` when routing Merge Queue batches).
