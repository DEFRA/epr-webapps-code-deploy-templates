# SBOMs for our container images

## Why

When a new vulnerability is announced, DEFRA's central security team asks every team whether they are affected. Today each tech lead answers in a shared spreadsheet, by hand. This work gives us one place to ask "which of our apps, at which versions, in which environments, contain package X?" and get an answer in seconds, with the owning team for each hit.

It mirrors the [CDP SBOM explorer](https://github.com/DEFRA/cdp-sbom-explorer-backend), whose `GET /search` API we copy, so the same queries work for our apps hosted on CDP and our apps hosted here.

## Constraints

- **No new infrastructure.** Everything is stored in the existing dev storage account `devrwdinfsa1401`. The search is a container each engineer runs locally (`sbom-search` in epr-platform).
- **Only the dev container registry matters.** Every image that runs anywhere was built into the dev ACR `devrwdinfac1401` and copied up with `az acr import`, keeping its tag and digest. So any image's SBOM can be made from the dev ACR.
- **Nothing in the DEFRA tenant (preprod, prod) needs access to anything in the defradev tenant.** Preprod and prod deploys run on SSV5 agents with their own service connections.
- **SBOM work must never fail or slow down a build or deploy.**

## How it fits together

```
 build and deploy pipelines (any tenant)         SBOM recorder (daily, dev agent)        engineers
 ───────────────────────────────────────         ────────────────────────────────        ─────────
 main build ─────────── tag run: latest  ──┐     1. find runs tagged sbom-record         sbom-search
 dev4 deploy (in build) tag run: dev4    ──┼──►  2. scan images with no SBOM yet  ──►   (local container)
 tst / preprod / prod   tag run: <env>   ──┘     3. write SbomTags, SbomServices         GET /search
                        (no Azure access)                    │                               ▲
                                                             ▼                               │
                                                    devrwdinfsa1401: sboms, SbomTags, SbomServices
```

Azure DevOps is the bridge between tenants: every pipeline can tag its own run, and a pipeline on the dev side can read those tags with `System.AccessToken`. Only the recorder touches Azure, so it's the only pipeline that needs permissions on the storage account and the dev ACR.

## Storage

All in `devrwdinfsa1401`, created and backfilled with what ran in each environment in December 2026. The search reads these names.

### Blob container `sboms`

- One blob per image version: `<repository>/<version>/sbom.json.gz`, CycloneDX JSON, gzipped.
- `<version>` is the image's **build tag**: `<branch>-<BuildNumber>`, such as `main-20261215.29`. Every build pushes this tag, it's unique, and it sorts.
- Blob metadata: `repo` (source repo), `gitSha`, `buildNumber`, `digest`, and `source` (`recorder`, or `build`, `deploy` or `backfill` for the first SBOMs).

### Table `SbomTags`: which version each tag points at

| PartitionKey | RowKey | version | deployedTag | digest | recordedAt |
|---|---|---|---|---|---|
| `latest`, `dev4`, `tst`, `preprod`, `prod` | ACR repository | build tag (blob path) | the tag deployed, such as `main-<sha>` | image digest | when the build or deploy happened |

One version per repository per tag, as in CDP. `latest` is the newest main build.

### Table `SbomServices`: who owns what

| PartitionKey | RowKey | repo | team |
|---|---|---|---|
| `service` | ACR repository | source repo | team id |

## Components

### 1. Pipelines note what they built or deployed: `templates/sbom-record.yaml`

A single step that adds two tags to its pipeline run: `sbom-record`, and
`sbom;tag=<tag>;repo=<ACR repository>;image=<image tag>;at=<unix time>[;team=<team>]`. It needs no service connection or network access, takes no time, and has `continueOnError`.

| Where | Tag | Image tag | When |
|---|---|---|---|
| `epr-build-pipeline.yaml`, after the image is pushed | `latest`, with `team` | `main-<BuildNumber>` | main builds only |
| `epr-build-pipeline.yaml`, after the dev4 deploy | `dev4` | `main-<BuildNumber>` | main builds only |
| `epr-deployment-pipeline.yaml`, `epr-funcs-deployment-pipeline.yaml`, after the deploy | `tst`, `preprod` or `prod` (from `envToDeploy`) | the deployed tag | those environments only |

New parameters:
- `epr-build-pipeline.yaml`: `teamId` (each app should set it) and `recordForSbomSearch` (default true).
- The deploy templates: `recordForSbomSearch` (default true).

App pipelines need no other change.

Not recorded: manual deploys to dev environments (`envToDeploy: development` doesn't say which one), `preprod2` and `dev15`. dev4 is updated by every main build.

### 2. SBOM recorder: `pipelines/sbom-recorder.yaml`

A scheduled pipeline, daily at 06:00 UTC, on SSV3 with the `AZD-RWD-DEV1-APP` connection:

1. `scripts/sbom-collect-records.sh` lists runs tagged `sbom-record` through the Azure DevOps REST API and keeps the records made in the last 3 days, oldest first. Runs can wait days for approval before they deploy, so it looks at runs queued up to 30 days earlier and goes by the record's own time.
2. `scripts/sbom-apply-records.sh` handles each record:
   - Look up the image's digest in the dev ACR, then the build tag on that digest (`show-metadata` by tag gives the digest; by digest, all its tags).
   - If that build tag has no stored SBOM, scan the image in the registry with Trivy (`--image-src remote`), take `repo` and `gitSha` from the image's labels, and upload it.
   - Write the `SbomTags` row and, for a record with a team, the `SbomServices` row.

Re-recording is harmless, so the 3-day window means a missed day or two catches up by itself. Run it by hand with a longer window if it's been off for longer. A record that fails (image not found, scan failed) is a warning. The run fails only if every record failed.

Main builds aren't scanned in the build: the recorder scans them the next morning like any other image. This keeps Trivy, Docker and Azure access out of every app's build, and gives one place to fix or change how SBOMs are made.

### 3. Search: `sbom-search` in epr-platform

A local container: `./run.sh` signs the engineer in to defradev and starts `GET http://localhost:8080/search`, with the same parameters and JSON as CDP's `/search`. It reads the tables on every request and caches parsed SBOMs. It reads storage with the account key, fetched with the engineer's own sign-in, so nothing is deployed and no secret is stored.

We first built this as an endpoint in the dev live-service function app. We dropped that: only engineers with access to dev could use it anyway, which a local tool gives them without a deployment, and it added a secret and an unrelated feature to a product app.

### 4. Backfill

To record what's running now, without waiting for deploys:

```sh
scripts/sbom-list-deployed.sh --subscription <environment subscription> > prod.txt   # signed in to that environment's tenant
scripts/sbom-apply-records.sh --tag prod --list prod.txt --auth-mode key            # signed in to defradev
```

`--dry-run` shows what would be scanned and written. `--auth-mode key` uses your own sign-in to fetch the storage key.

## Decisions and why

| Decision | Why |
|---|---|
| **Trivy**, pinned by digest | Compared with Syft on real images: the same NuGet packages, correct versions for the Functions host's assemblies, a quarter of the size and twice as fast. Needs no vulnerability database to make an SBOM. Runs as a container, so nothing to install on agents. |
| **CycloneDX** | What CDP stores and searches. |
| Pipelines tag their runs; a daily recorder does the rest | Keeps preprod and prod free of any defradev access, and builds and deploys free of any SBOM work. A day's delay is fine for vulnerability questions. |
| Run tags, not artifacts | One REST call returns every run's tags, so there's nothing to download, and a re-run job can tag again without a name clash. |
| SBOMs only for images that were built on main or deployed | Branch builds are numerous and mostly never deployed. |
| Build tag as the version | Unique, sortable, always present, and the same tag in every registry. |
| One version per repository per tag | Matches CDP. Known gap: two apps deployed from one repository with different tags record only the last. |
| `teamId` as a pipeline parameter | Declares ownership next to the code that builds it, so search results can be raised with the owning team. |
| `AZD-RWD-DEV1-APP`, login auth | The minimal service connection, not the broad `AZD-RWD-DEV1`. |

## What we know about the estate

- Build tags: `<branch>-<BuildNumber>`, `<branch>-<sha>`, and `main-latest`. Migration images use a `-database-migrations` suffix and aren't recorded.
- Prod mostly runs release-branch images (`v<x.y>-<name>-<BuildNumber>`), not main builds. Preprod and prod run nearly the same set.
- App deploy pipelines pass the repository and sometimes the image tag as runtime variables (`$(acr.repositoryName)`), which is why the record step takes them through `env`.
- Images built with `Docker@2` carry labels for the source repo and commit, which Trivy records.

## Before it runs

| What | Who |
|---|---|
| `AZD-RWD-DEV1-APP`'s identity has Storage Blob Data Contributor and **Storage Table Data Contributor** on `devrwdinfsa1401` (or on the `sboms` container and the two tables), and can pull from `devrwdinfac1401` | Service connection owners |
| Create the recorder pipeline from `pipelines/sbom-recorder.yaml` on main, in the same Azure DevOps project as the app pipelines, and permit it to use `AZD-RWD-DEV1-APP` | Us |
| Set `teamId` in each app's build pipeline | Each team |

## Testing

Done before this PR, against the real registry and storage:
- The record step's script, including refusing values with `;` or `=`.
- The collector, on a saved API response: keeps records in the window, drops malformed ones and duplicates, and sorts oldest first.
- The apply script, as a dry run against real records: resolves deployed `main-<sha>` and branch tags to build tags, finds owners, warns about images that aren't in the registry. The Trivy remote scan was also run on its own.

After merging:
1. Run the recorder by hand with **Dry run** ticked. This checks that it can read runs and the registry.
2. Run it for real after one main build and one tst deploy of an app on the new templates, then search for that app with `sbom-search`.

## Open questions

- Set `teamId` in every app's build pipeline: which team owns each repository?
- Retention: keep every SBOM, or prune versions no tag points at after a while?
