# NVIDIA Workload Identity

NVIDIA Workload Identity provides DPU-backed identities for bare-metal
hosts, [KubeVirt](https://kubevirt.io/user-guide/) VMs, Kubernetes Pods, and workloads in [Kata Containers](https://katacontainers.io/). Each
workload receives a unique identity containing its tenant, service, and resource
identity.

A workload presents a signed identity credential to a relying party, which
verifies the credential to authenticate the caller. For example, a secrets
manager can authenticate a VM's tenant identity before applying its rules for
access to a requested secret.

Identities build from the operator-owned DPU, which runs in
[BlueField Zero Trust (Restricted) Mode](https://networking-docs.nvidia.com/doca/archive/3-6-1/bluefield-modes-of-operation#DPU-Mode-in-Zero-Trust).
The DPU establishes the identity of its paired bare-metal host.
The attested host provides identities to KubeVirt VMs and Kubernetes Pods. Pods running in Kata
Containers obtain their identities through a proxy that carries the host's [SPIRE](https://spiffe.io/docs/latest/spire-about/)
Workload API across the guest VM boundary.

DSX data halls run independent SPIRE deployments, each attesting local nodes and
workloads and issuing signed identity credentials called [SVIDs](https://spiffe.io/docs/latest/spiffe-about/spiffe-concepts/#spiffe-verifiable-identity-document-svid). NVIDIA Workload
Identity Keys exchanges local SPIRE JWT-SVIDs for DSX JWT-SVIDs and distributes
public signing keys through the [DSX Event Bus](https://docs.nvidia.com/dsx-exchange/architecture#dsx-event-bus), so relying parties can
authenticate workloads across data halls.

Kubernetes and DPUService Pods receive DSX JWT-SVIDs through an injected
token-fetcher sidecar. KubeVirt VMs and paired bare-metal hosts obtain DSX
JWT-SVIDs through DSX IMDS. See the
[user guide](../examples/README.md) for requests and verification examples.

See [Architecture](architecture.md) for identity delivery and the
[Identity contract](identity-contract.md) for subject formats and ownership.

## Deployment

Install the [NVIDIA Workload Identity Helm chart](../charts/dsx-identity/README.md)
once per identity shard. The chart README covers prerequisites, configuration,
and optional [DPF](https://github.com/NVIDIA/doca-platform) integration, including the [DSX IMDS](../charts/dsx-imds/README.md)
and [DPU token-fetcher admission](../charts/dsx-token-fetcher/README.md) child charts.

See [Build artifacts](build-artifacts.md) for source builds.

## Components

- [NVIDIA Workload Identity Controller](../cmd/dsx-identity-controller/README.md)
- [DSX IMDS Network Setup](../cmd/dsx-imds-network-setup/README.md)
- [`dsx_imds` NodeAttestor agent plugin](../cmd/dsx-imds-node-attestor-agent/README.md)
- [`dsx_imds` NodeAttestor server plugin](../cmd/dsx-imds-node-attestor-server/README.md)
- [`dpu_hw` NodeAttestor server plugin](https://github.com/NVIDIA/doca-platform/tree/545320feb894f20577fa0abf6885c6aafc4fb2eb/cmd/dpu-hw-server)
- [DSX Token Fetcher](../cmd/dsx-token-fetcher/README.md)
- [NVIDIA Workload Identity Keys Proxy CSI Driver](../cmd/dsx-identity-keys-proxy-csi/README.md)
- [Generate Signing Keyset](../cmd/generate-signing-keyset/README.md)
- [DSX IMDS](../cmd/metadata-service/README.md)
- [NVIDIA Workload Identity Keys](../cmd/dsx-identity-keys/README.md)
- [Kata UDS Proxy](../kata-uds-proxy/README.md)

### SPIRE upgrades

Before upgrading SPIRE, check its
[upgrade requirements](https://github.com/spiffe/spire/blob/main/doc/upgrading.md)
for supported version skew, upgrade order, and configuration changes.
