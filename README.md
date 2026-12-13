# NVIDIA Workload Identity

NVIDIA Workload Identity provides DPU-backed identities for bare-metal
hosts, [KubeVirt](https://kubevirt.io/user-guide/) VMs, Kubernetes Pods, and workloads in [Kata Containers](https://katacontainers.io/). Each
workload receives a unique identity that relying parties use to authenticate it.

Identities build from the DPU running in
[BlueField Zero Trust (Restricted) Mode](https://networking-docs.nvidia.com/doca/archive/3-6-1/bluefield-modes-of-operation#DPU-Mode-in-Zero-Trust)
to its paired bare-metal host, then from the host to its VMs and Pods, including Pods running in
Kata Containers.

DSX data halls run separate [SPIRE](https://spiffe.io/docs/latest/spire-about/) deployments. SPIRE attests nodes and workloads
and issues signed identity credentials called [SVIDs](https://spiffe.io/docs/latest/spiffe-about/spiffe-concepts/#spiffe-verifiable-identity-document-svid). NVIDIA Workload Identity
exchanges these local SPIRE JWT-SVIDs for DSX JWT-SVIDs and shares public
signing keys between data halls, so relying parties can authenticate workloads
across data halls.

## Documentation

- [Overview](docs/overview.md) describes DPU-backed identity, SVID delivery, and deployment.
- [Build artifacts](docs/build-artifacts.md) covers building container images and packaging Helm charts from source.
- [Architecture](docs/architecture.md) describes the identity hierarchy and identity delivery.
- [Identity contract](docs/identity-contract.md) defines DSX JWT-SVID subjects and the host and VM flows.
- [Observability](docs/observability.md) covers logs, metrics, and traces.

## Release candidates

1. Send all new changes to `master` through PRs.
2. When ready for QA, cut protected `release/X.Y.Z` from a tested `master` commit.
3. Cherry-pick merged fixes from `master` into the release branch through PRs.

Release-worthy merges create `vX.Y.Z-rc.N` after GitHub CI passes.
GitLab picks up the mirrored tag, publishes the images and charts to NGC,
and verifies them. The [RC workflow](.github/workflows/release-rc.yml) ends
after tagging and does not use NGC credentials. PRs only run validation.

[One-time setup](https://github.com/dsx-ai-factory/dsx-github-actions/blob/main/docs/release-candidate-publishing.md#prerequisites-and-scope):
configure the GitHub runner and RC tag permissions. GitLab needs mirror
pipelines, protected RC tags, registry credentials, and the protected variable
`GITLAB_PUBLISH_ARTIFACTS=true`.

### Promote an RC

1. Have QA validate an RC whose GitLab `verify-rc` job passed.
2. Open GitHub Actions > Promote RC on `master` and enter `X.Y.Z-rc.N`.
3. An authorized reviewer approves the `stable-release` deployment. GitHub creates
   `vX.Y.Z` at the RC commit and publishes its release notes, without accessing NGC.
4. The mirrored tag starts GitLab's `promote-release` job, which promotes and
   verifies the RC artifacts. Wait for this job to pass before using the stable artifacts.

Complete the [release setup](https://github.com/dsx-ai-factory/dsx-github-actions/blob/main/docs/gitlab-rc-promotion.md#github-tags-gitlab-promotes)
first. GitHub keeps the protected approval gate. GitLab needs protected stable
tags and a mirror user allowed to deploy to its `stable-release` environment.
The [promotion policy](.gitlab/rc-promotion.json) defines the artifact inventory
and accepted RC workflow.

Images keep their tested digests. Charts update release metadata and declared
image tags while preserving templates and vendored dependencies.
Missing verification records or conflicting stable artifacts stop promotion.
Retry the failed job for the same tag. Do not move the tag to another RC.

## CI

PRs run CI on `copy-pr-bot`'s `pull-request/<number>` branches. Pushes to `master`
and `release/**` also run `make validate`, the full [local E2E lifecycle](local-e2e-tests/README.md#workflow),
secret detection, and container scans. The bot must be installed for this repo,
and its [configuration](.github/copy-pr-bot.yaml) must be on `master` to take effect.
The shared build action scans both image platforms with Syft and Grype, uploads
SBOMs and reports, and fails on unsuppressed Critical vulnerabilities or scanner
errors. All image scans use the repository [Grype configuration](.github/grype.yaml).
These scans do not submit results to Pulse.

All product jobs use the event's commit and read-only repository permissions,
without release secrets. The RC workflow calls product CI once and waits on
`needs: dsx-component-ci`, without listing individual jobs. The [image inventory](.github/images.json) is shared by scanning
and publishing. See the [local E2E guide](local-e2e-tests/README.md#workflow) for runner
requirements.

### GitLab CI

Submit CI changes through GitHub, including changes to `.gitlab-ci.yml` and
`.gitlab/`. Do not merge changes directly into the GitLab pull mirror. Those
commits diverge from GitHub and can stop release tags from syncing and publishing.

The GitLab mirror runs SonarQube analysis against the existing
[project](https://sonar.nvidia.com/dashboard?id=NBUSW_DSX_DSX_nvidia-workload-identity).
Its analysis token comes from Vault. This job does not register releases in nSpect.
Pulse and SonarQube failures appear as warnings and do not block GitLab pipelines.

NGC publication is off by default. The artifact pipeline is loaded only when
`GITLAB_PUBLISH_ARTIFACTS=true` and the pipeline targets a protected
`vX.Y.Z-rc.N` tag. GitHub validation and E2E must pass before creating the tag.
GitLab builds and publishes the tagged source without repeating those tests.
Protected `vX.Y.Z` tags run artifact promotion instead of rebuilding. GitHub owns
release tags and notes. GitLab owns NGC publication and verification.

Enable mirror-triggered pipelines only after this configuration is merged.
To check the release runner tools without publishing, run a GitLab pipeline on
`master` with `RELEASE_PREFLIGHT=true`.
The pinned release image supplies Skopeo. Release preflight, RC verification and
stable promotion check support for `copy --all --preserve-digests` before using
release credentials.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development and DCO sign-off,
[GOVERNANCE.md](GOVERNANCE.md) for maintainers and review, and
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) for community standards. Report
security issues through [SECURITY.md](SECURITY.md).

## Licensing

NVIDIA Workload Identity uses the [Apache License 2.0](LICENSE). Third-party
code retains its upstream licenses and notices.
[THIRD-PARTY-NOTICES](THIRD-PARTY-NOTICES) contains dependency attribution and
license texts for Go, Rust, and the pinned submodules.

`make update-licenses` runs SkyWalking Eyes to add source headers and uses
`go-licenses` and `cargo licenses` to regenerate dependency notices.
SkyWalking Eyes checks Helm template headers but cannot add their comment syntax.
Add those headers when creating templates. `make validate` checks headers
and rejects stale notices through the required CI Validate job.

The repository pins these public submodules:

| Path | Source | License |
| --- | --- | --- |
| `third-party/doca-platform-foundation` | [NVIDIA/doca-platform](https://github.com/NVIDIA/doca-platform) | [Apache-2.0](third-party/doca-platform-foundation/LICENSE) |
| `third-party/ovn-kubernetes` | [ovn-org/ovn-kubernetes](https://github.com/ovn-org/ovn-kubernetes) | [Apache-2.0](third-party/ovn-kubernetes/LICENSE) |

## Local E2E

The [local E2E guide](local-e2e-tests/README.md) describes the Linux Kind setup, VM
bindings, identity checks, and install/test/clean workflow.

## Disclaimer

NOTICE AND DISCLAIMER: This software automatically retrieves, accesses or interacts with external materials.  Those retrieved materials are not distributed with this software and are governed solely by separate terms, conditions and licenses.  You are solely responsible for finding, reviewing and complying with all applicable terms, conditions, and licenses, and for verifying the security, integrity and suitability of any retrieved materials for your specific use case. This software is provided "AS IS", without warranty of any kind. The author makes no representations or warranties regarding any retrieved materials, and assumes no liability for any losses, damages, liabilities or legal consequences from your use or inability to use this software or any retrieved materials. Use this software and the retrieved materials at your own risk.
