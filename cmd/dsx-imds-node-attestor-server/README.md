# DSX IMDS NodeAttestor Server Plugin

`dsx-imds-node-attestor-server` is the server half of [SPIRE](https://spiffe.io/docs/latest/spire-about/)'s custom
`dsx_imds` NodeAttestor. It verifies the bare-metal host or VM DSX JWT-SVID
received from the agent plugin and returns a reattestable SPIRE agent ID.
By default, `/bm/<id>` and `/vm/<id>` subjects can attest a node, optionally
with a single `/role/<role>` suffix.

For example, `spiffe://tenant-2.ds9.dsx.nvid.id/vm/vm-7` produces
`spiffe://<trust-domain>/spire/agent/dsx_imds/tenant/tenant-2/vm/vm-7`.
The SPIRE registration must use that agent ID as its parent.

```mermaid
sequenceDiagram
    participant DI as DSX IMDS process
    participant DA as External DPU SPIRE agent<br/>runtime WorkloadAttestor
    participant NI as Paired DPU intercept and NICo IMDS
    participant EX as Shard-local NVIDIA Workload Identity Keys Pod
    participant AP as dsx_imds NodeAttestor agent plugin
    participant HA as Bare-metal host SPIRE agent
    participant SS as Local SPIRE server Pod
    participant SP as dsx_imds NodeAttestor server plugin
    participant JWKS as Reachable NVIDIA Workload Identity Keys aggregate JWKS endpoint
    DI->>DA: Request host SPIRE JWT-SVID by dsx-imds hint
    DA-->>DI: Local host SPIRE JWT-SVID
    DI->>EX: NVIDIA Workload Identity Keys local SPIRE JWT-SVID
    EX-->>DI: Host DSX JWT-SVID
    HA->>AP: Begin node attestation
    AP->>NI: GET link-local identity with Metadata: true
    NI->>DI: Pass through identity request
    DI-->>NI: Host DSX JWT-SVID
    NI-->>AP: Host DSX JWT-SVID
    AP-->>HA: Host DSX JWT-SVID attestation payload
    HA->>SS: Send attestation payload
    SS->>SP: Verify host DSX JWT-SVID
    SP->>JWKS: Load flat aggregate public keys
    SP->>SP: Verify signature, audience, issuer, and subject
    SP-->>SS: dsx_imds agent SPIFFE ID
```

SPIRE starts the binary through the plugin SDK. The plugin has no application
CLI flags. Configure it in the SPIRE server HCL:

```hcl
plugin_data {
  jwks_url = "https://identity-keys.shard.example.com/.well-known/jwks.json"
  issuer = "https://ds9.dsx.nvid.id"
  audience = "spiffe://k2.sjc-1.nvidia.com/spire/server"
  # Optional CEL expression, shown with its default.
  subject_match = "subject_path.matches('^/(bm|vm)/[^/]+(/role/[^/]+)?$')"
}
```

`jwks_url`, `issuer`, and `audience` are required. SPIRE supplies the trust domain through its core
configuration. `issuer` sets the expected `iss` claim because `jwks_url` does
not. The standard OIDC remote key set caches and refreshes keys.

`subject_match` receives the validated SPIFFE path as the string `subject_path`.
Only a `true` result permits attestation. A custom expression replaces the
default. Each matching subject can attest as the agent for its first resource,
so match only credentials intended to identify the whole node.

`Dockerfile.spire` embeds the plugin in the DSX SPIRE server image.
