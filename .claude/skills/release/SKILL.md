---
name: release
description: Build release drafts and submit store releases for the Firezone Clients (Apple, Android, GUI, headless) and the Gateway in this repository. Use this whenever the user asks to build, cut, rebuild or refresh release builds or drafts, to include newly merged changes in the next release, or to send the Apple or Android apps for store review.
---

# Firezone releases

Releases are built by dispatching GitHub Actions workflows on `main`. Dispatch with the REST API:

```bash
gh api -X POST repos/firezone/firezone/actions/workflows/<file>/dispatches -f ref=main [-f 'inputs[<name>]=<value>']
```

The authoritative process is `docs/MAINTAINERS.md`. Read it
if anything below seems out of date.

## Versions

The version each component is released as comes from the `next_*_version`
variables in `scripts/bump-versions.sh`. Drafts are named
`<component>-<version>`, e.g. `gateway-1.6.6`, `gui-client-1.5.22`,
`headless-client-1.5.17`, `apple-client-1.5.25`, `android-client-1.5.19`.
Do not bump versions by hand: publishing a release opens the bump PRs.

## Building release drafts

Dispatch each component's own workflow. Building "all clients and gateways"
means all five:

| Component       | Workflow               | Inputs                    |
| --------------- | ---------------------- | ------------------------- |
| Gateway         | `_gateway.yml`         | `inputs[flavour]=release` |
| Headless Client | `_headless-client.yml` | `inputs[flavour]=release` |
| GUI Client      | `_gui-client.yml`      | none                      |
| Android         | `_kotlin.yml`          | none                      |
| Apple           | `_swift.yml`           | none                      |

Each run builds the tip of `main`, updates the component's existing draft
release to point at that commit, and uploads its assets. Android also uploads
to Firebase App Distribution and Google Play internal testing; Apple uploads to
TestFlight.

- **Do not dispatch `cd.yml` (Continuous Delivery) to make drafts.** CD builds
  images, not release drafts, and it does not build the GUI Client.
- **To include newly merged changes, just dispatch again.** Before doing so,
  cancel runs of the same workflows that are still in progress, so an older
  build cannot upload over the newer one.
- `_kotlin.yml` and `_swift.yml` take `force_rebuild` (default `false`). While a
  release is locked for store review they skip the rebuild. Only set it when the
  user asks to replace a build that is under review.
- Before dispatching, check that the change the user wants included is on
  `main` (`git log origin/main --grep=...`) and report the commit you built.

After a run's draft job finishes, list the drafts
(`gh api repos/firezone/firezone/releases --jq '.[]|select(.draft)'`): there
should be exactly one per component, with `target_commitish` at the commit you
built. If there are duplicates, keep the one at that commit and ask the user to
delete the rest. Claude Code sessions cannot create, edit or delete releases
(the API returns 403), so give them the release ids and a command.

## Publishing GitHub releases (GUI, headless, Gateway)

Only a maintainer publishes, from the GitHub UI: they check the draft's assets
come from a recent build and publish it. That triggers
`publish-release.yml`, which opens the version bump PRs in `firezone/firezone`
and `firezone/website`. Do not publish on the user's behalf.

## Submitting for store review (Apple, Android)

Once the `_swift.yml` or `_kotlin.yml` build has succeeded, dispatch:

| Store     | Workflow                     | Inputs                                                  |
| --------- | ---------------------------- | ------------------------------------------------------- |
| App Store | `submit-apple-release.yml`   | `inputs[platform]=iOS`, then a second run with `macOS`  |
| Play      | `submit-android-release.yml` | `inputs[track]=production` or `Intune (closed testing)` |

Each run pauses after its `prepare` job for a human approval: the
`app-store-review` environment for Apple, `google-play` for Android. Tell the
user to review and approve it; you cannot. Apple submits with manual release.
Android still needs publishing under Managed Publishing in the Play Console.
If the track was not specified, use `production` and say so.

## Reporting

Link every run you start (`html_url` from
`repos/firezone/firezone/actions/runs?event=workflow_dispatch&branch=main`) and
name the commit it built.
