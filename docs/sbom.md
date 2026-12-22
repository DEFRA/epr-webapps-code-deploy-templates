# SBOMs for our container images

## Why

When a new vulnerability is announced, DEFRA's central security team asks every team whether they are affected. Today each tech lead answers in a shared spreadsheet, by hand. This work gives us one place to ask "which of our apps, at which versions, in which environments, contain package X?" and get an answer in seconds, with the owning team for each hit.

It mirrors the [CDP SBOM explorer](https://github.com/DEFRA/cdp-sbom-explorer-backend), whose `GET /search` API we copy, so the same queries work for our apps hosted on CDP and our apps hosted here.

## Constraints

- **No new infrastructure.** Everything is stored in the existing dev storage account `devrwdinfsa1401`. The search is a container each engineer runs locally, using the storage key their Azure login can fetch (`sbom-search` in epr-platform).
- **Only the dev container registry matters.** Every image that runs anywhere was built into the dev ACR `devrwdinfac1401` and copied up with `az acr import`, keeping its tag and digest. So an image's SBOM can always be made from the dev ACR.
- **Nothing in the DEFRA tenant (preprod, prod) needs access to anything in the defradev tenant.** Preprod and prod deploys run on SSV5 agents with their own service connections, which have no permissions in defradev.
- **SBOM work must never fail a build or deploy.**

## How it fits together

```
 main build (dev)                deploy (any environment)            daily, on a dev agent
 ────────────────                ────────────────────────            ─────────────────────
 build image                     deploy image                        SBOM recorder pipeline
 Trivy → SBOM → blob   ───┐      publish sbom-deployment artifact    ├─ find deploy runs since last time
 SbomTags "latest" row    │      tag the run "sbom-deployment"       ├─ read their artifacts
 SbomServices team row    │      (no Azure access needed)            ├─ make any missing SBOMs from dev ACR
                          ▼                │                         └─ write SbomTags rows
                   devrwdinfsa1401  ◄──────┼─────────────────────────────┘
                   (blob + tables)         └── Azure DevOps carries the record between tenants
                          │
                          ▼
        sbom-search (local container, storage key): GET /search
```

Azure DevOps is the bridge: it isn't tied to either tenant, every deploy pipeline can publish an artifact, and a dev-side pipeline can read them with `System.AccessToken`.

## Storage (already created and backfilled)

All in `devrwdinfsa1401`. Keep these names: the search endpoint reads them.

### Blob container `sboms`

- One blob per image version: `<repository>/<version>/sbom.json.gz`, CycloneDX JSON, gzipped.
- `<version>` is the image's **build tag**: `<branch>-<BuildNumber>`, e.g. `main-20261215.29`. Every build pushes this tag, it's unique, and it sorts.
- Blob metadata: `repo` (source repo), `gitSha`, `buildNumber`, `digest`, and `source` (`build`, `deploy` or `backfill`).

### Table `SbomTags`: which version each tag points at

| PartitionKey | RowKey | version | deployedTag | digest |
|---|---|---|---|---|
| `latest`, `dev4`, `tst`, `preprod`, `prod` | repository | build tag (blob path) | the tag actually deployed, if different | image digest |

One version per repository per tag, as in CDP. `latest` is the newest main build.

### Table `SbomServices`: who owns what

| PartitionKey | RowKey | repo | team |
|---|---|---|---|
| `service` | repository | source repo | team id |

## Components

### 1. Build: SBOM for every main build

In `templates/docker.yaml`, after the image is pushed, on `main` builds only (other branches get an SBOM if and when they're deployed, from the recorder):

- `docker save` the image, scan it with Trivy into CycloneDX, gzip, upload.
- Upsert `SbomTags` `latest` and, if the pipeline sets `teamId`, `SbomServices`. Warn if `teamId` is missing.
- Runs on the build's own SSV3 agent with the `AZD-RWD-DEV1-APP` service connection and `--auth-mode login`.
- `continueOnError: true`.

New pipeline parameters on `epr-build-pipeline.yaml`: `teamId` (each app sets it), `generateSbom` (default true).

### 2. Deploys: publish a record, touch nothing

In every deploy template (`epr-deployment-pipeline.yaml`, `epr-funcs-deployment-pipeline.yaml`, and the dev4 deploy in `epr-build-pipeline.yaml`), after a successful deploy:

- Write `sbom-deployment.json`: `{ "environment", "repository", "imageTag", "digest"?, "deployedAt" }`. The digest is optional: include it if the deploy's own connection can read it from that environment's ACR cheaply.
- Publish it as a pipeline artifact named `sbom-deployment` and tag the run `sbom-deployment`.
- No Azure service connection, so it works unchanged on SSV5 with any environment's connection.
- `continueOnError: true`.

### 3. SBOM recorder: daily, on the dev side

A new scheduled pipeline in this repo, once a day, on SSV3 with `AZD-RWD-DEV1-APP`:

1. List runs tagged `sbom-deployment` that finished since the last successful recorder run (keep a watermark row in `SbomTags`, e.g. PartitionKey `_recorder`, or use the previous run's start time).
2. Download each run's `sbom-deployment` artifact. Process oldest first so the newest deploy per repository per environment wins.
3. Resolve the deployed tag to a stored SBOM:
   - Look up the digest in the dev ACR (`az acr manifest show-metadata` by tag gives the digest; by digest gives all its tags).
   - Pick a build tag on that digest (matching `-[0-9]{8}\.[0-9]+$`) whose blob exists.
   - If none exists, scan the image remotely with Trivy (`--image-src remote`, using `az acr login --expose-token`), take `repo` and `gitSha` from the image labels, and upload with `source=deploy`.
4. Upsert the `SbomTags` row.
5. Warn and carry on per record; fail the run only if nothing could be processed.

Idempotent: re-running over the same window changes nothing.

The logic for steps 3 and 4 already exists in `templates/sbom-record-tag.yaml` and `scripts/sbom-backfill.sh` on the `feature/sbom-generation` branch.

### 4. Search: local container

`sbom-search` in the epr-platform repo: `./run.sh` starts `GET http://localhost:8080/search`, with the same parameters and JSON as CDP's `/search`. It reads the tables on every request and caches parsed SBOMs. `run.sh` fetches the storage account key with the engineer's `az login`, so there's nothing to deploy and no secret to store.

We first built this as an endpoint in the dev live-service function app. We dropped that because only engineers with access to dev could use it anyway, which a local tool gives them without a deployment. It also added a secret and an unrelated feature to a product app.

### 5. Backfill and reconcile scripts

`scripts/sbom-backfill.sh` (SBOMs for `main-latest` or for a list of deployed tags) and `scripts/sbom-list-deployed.sh` (what's running in an environment, from the web and function apps' container settings). Run by a person with their own login. Useful to rebuild the tables or to check the recorder hasn't drifted.

## Decisions and why

| Decision | Why |
|---|---|
| **Trivy**, pinned by digest | Compared with Syft on real images: same NuGet package results, correct versions for the Functions host's assemblies, a quarter of the size and twice as fast. Needs no vulnerability database to make an SBOM. Runs as a container, so nothing to install on agents. |
| **CycloneDX** | What CDP stores and searches. |
| SBOMs at build time for `main` only | Main is what reaches dev4 and most environments. Branch builds are numerous and mostly never deployed. |
| Recorder pulls daily instead of deploys pushing | Keeps preprod and prod free of any defradev access. A day's delay is fine for vulnerability questions. |
| Build tag as the version | Unique, sortable, always present, and the same tag in every registry. |
| One version per repository per tag | Matches CDP. Known gap: an app deployed twice from one repository with different tags (e.g. two function apps from one image repository) records only the last. |
| `teamId` as a pipeline parameter | Declares ownership next to the code that builds it, so search results can be raised with the owning team. |
| `AZD-RWD-DEV1-APP`, login auth | The minimal service connection, not the broad `AZD-RWD-DEV1`. |

## What we know about the estate

- Build tags: `<branch>-<BuildNumber>`, `<branch>-<sha>`, and `main-latest`. Migration images use a `-database-migrations` suffix.
- Prod mostly runs release-branch images (`v<x.y>-<name>-<BuildNumber>`), not main builds. Preprod and prod run nearly the same set.
- `az acr manifest show-metadata` by tag returns only the digest, so finding all tags on an image takes a second call by digest.
- Images built with `Docker@2` carry labels for the source repo and commit, which Trivy records. That's how a deploy-time scan learns its `repo` and `gitSha`.

## Permissions needed

| Who | Needs |
|---|---|
| `AZD-RWD-DEV1-APP` service connection | Storage Blob Data Contributor and Storage Table Data Contributor on `devrwdinfsa1401` (or on the container and two tables); pull from `devrwdinfac1401`. Authorised for every app's build pipeline and the recorder pipeline. |
| Recorder pipeline's build service | Read builds and artifacts of the deploy pipelines. |
| Engineers using the search | List keys on `devrwdinfsa1401`. |

## Testing plan

Before building components 1–3, one throwaway manual pipeline on a branch, with every check reporting pass or fail separately:

- **SSV3 + `AZD-RWD-DEV1-APP`:** write, read and delete a test blob in `sboms`; upsert and delete a test row in `SbomTags`; read a digest from the dev ACR; get an ACR token and run a Trivy remote scan of one image.
- **SSV5, no service connection:** publish a test `sbom-deployment` artifact and tag the run.
- **SSV3 with `System.AccessToken`:** find that run by tag and download the artifact through the REST API, to prove the recorder can see deploy runs.

Then, per component: run a main build of one app with the feature-branch templates; deploy it to tst; run the recorder by hand; check with `sbom-search`.

The read-only `service-connection-check` pipeline in epr-platform already checks what `-APP` connections can do, so these checks could be added there.

## Open questions

- Are all deploy pipelines in the same Azure DevOps project as the recorder would be? If not, the build service needs read access across projects.
- Set `teamId` in every app's build pipeline: which team owns each repository?
- Retention: keep every main build's SBOM, or prune versions no tag points at after a while?
