# Build NVIDIA Workload Identity artifacts

## Check out the source

Use Git, Docker with Buildx, and [mise](https://mise.jdx.dev/) for the
[pinned Helm CLI](../mise.toml). Set `RELEASE_TAG` to the
[release tag](https://github.com/dsx-ai-factory/nvidia-workload-identity/releases),
including its `v` prefix. Set `IMAGE_REPO` to a registry and repository prefix
reachable from your clusters.

```bash
RELEASE_TAG='<release-tag>'
VERSION="${RELEASE_TAG#v}"
IMAGE_REPO=registry.example.com/workload-identity

git clone --branch "$RELEASE_TAG" --recurse-submodules \
  https://github.com/dsx-ai-factory/nvidia-workload-identity.git
cd nvidia-workload-identity
docker login "${IMAGE_REPO%%/*}"
```

## Build and push container images

Use a [multi-platform builder](https://docs.docker.com/build/building/multi-platform/)
or change `--platform` to match the nodes that will run the images.

Run this command for each image built by the root [`Dockerfile`](../Dockerfile).
Set `IMAGE` to `dsx-identity-keys`, `dsx-token-fetcher`, `metadata-service`,
`dsx-imds-network-setup`, `dsx-identity-keys-proxy-csi`, or `dsx-identity-controller`.

```bash
IMAGE=dsx-identity-keys
docker buildx build --platform linux/amd64,linux/arm64 \
  --target "$IMAGE" --build-arg "BINARY=$IMAGE" \
  --tag "$IMAGE_REPO/$IMAGE:$VERSION" --push .
```

Build the SPIRE server and agent images with [`Dockerfile.spire`](../Dockerfile.spire).

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  --file Dockerfile.spire --target dsx-spire-server \
  --tag "$IMAGE_REPO/dsx-spire-server:$VERSION" --push .
docker buildx build --platform linux/amd64,linux/arm64 \
  --file Dockerfile.spire --target dsx-spire-agent \
  --tag "$IMAGE_REPO/dsx-spire-agent:$VERSION" --push .
```

For Kata Containers, build `dsx-kata-uds-proxy`.

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  --file kata-uds-proxy/Dockerfile \
  --tag "$IMAGE_REPO/dsx-kata-uds-proxy:$VERSION" --push .
```

## Package Helm charts

Obtain the matching `spire-crds` chart from the upstream SPIRE repository below.
See the [chart prerequisites](../charts/dsx-identity/README.md#prerequisites) for
other deployment dependencies.

```bash
mise exec helm -- helm repo add spiffe https://spiffe.github.io/helm-charts-hardened/
mise exec helm -- helm dependency build charts/dsx-identity
mise exec helm -- helm package --version "$VERSION" --app-version "$VERSION" \
  charts/dsx-identity charts/dsx-imds charts/dsx-token-fetcher \
  charts/dsx-token-fetcher-example
```

## Use the artifacts

Follow the [Helm install instructions](../charts/dsx-identity/README.md#install)
with `./dsx-identity-$VERSION.tgz` as the chart argument. Set `global.imageTag`
and the image values for the components you enable.

| Image | Shard values |
| --- | --- |
| `dsx-identity-keys` | `identityKeys.image.repository` |
| `dsx-token-fetcher` | `podTokenFetcher.image.repository` and `podTokenFetcher.image.tag` |
| `metadata-service` | `vmSupport.metadataService.image.repository` for VMs. `dpuService.imds.image.repository` and `dpuService.imds.image.tag` for DPUs. |
| `dsx-imds-network-setup` | `vmSupport.imdsNetworkSetup.image.repository` |
| `dsx-identity-keys-proxy-csi` | `vmSupport.identityKeysProxyCsi.image.repository` |
| `dsx-identity-controller` | `identityController.image.repository` |
| `dsx-spire-server` | `spire.spire-server.image.registry`, `spire.spire-server.image.repository`, and `spire.spire-server.image.tag`. Put the registry hostname in `registry` and the remaining image path in `repository`. |
| `dsx-kata-uds-proxy` | `kataSupport.image.repository` |

Use `dsx-spire-agent` for [host provisioning](../charts/dsx-identity/README.md#configuration).
Set `imagePullSecrets` if the image registry requires authentication.

For DPF, publish the enabled child charts to a
[Helm repository](https://helm.sh/docs/topics/chart_repository/) reachable by DPF.
Set `dpuService.imds.helmChart.repoURL` for `dsx-imds` and
`dpuService.tokenFetcher.helmChart.repoURL` for `dsx-token-fetcher`.

Obtain BlueField firmware and boot artifacts through the
[DPF deployment documentation](https://networking-docs.nvidia.com/dpf/).
