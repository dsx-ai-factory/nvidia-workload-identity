# Build NVIDIA Workload Identity artifacts

Build the container images and Helm charts from the
[GitHub release](https://github.com/dsx-ai-factory/nvidia-workload-identity/releases)
selected for your deployment. Use the same version for the image tags and chart
packages.

## Check out the source

Use Git, Docker with Buildx, and [mise](https://mise.jdx.dev/) to run the
[pinned Helm CLI](../mise.toml). The build downloads base images and language
dependencies from the sources in the Dockerfiles and dependency manifests. Use
a registry that the management cluster and any DPU clusters can reach.

Replace `<release-tag>` with the GitHub tag for your deployment, including its
`v` prefix. Replace `registry.example.com/workload-identity` with your image
registry and repository prefix.

```bash
RELEASE_TAG='<release-tag>'
VERSION="${RELEASE_TAG#v}"
IMAGE_REPO=registry.example.com/workload-identity

git clone --branch "$RELEASE_TAG" --recurse-submodules \
  https://github.com/dsx-ai-factory/nvidia-workload-identity.git
cd nvidia-workload-identity
docker login "${IMAGE_REPO%%/*}"
```

The pinned DPF submodule supplies the `dpu-hw-server` source for the SPIRE server
image. If the source is already checked out, run `git submodule update --init --recursive`.

## Build and push container images

Use the Linux architectures of the nodes that will run the images. The commands
below build for `linux/amd64` and `linux/arm64`, the platforms built by [CI](../.github/workflows/ci.yml).
Select a [Buildx builder](https://docs.docker.com/build/building/multi-platform/)
that supports both platforms or specify the single platform you need.

| Image | Dockerfile | Build inputs |
| --- | --- | --- |
| `dsx-identity-keys` | [`Dockerfile`](../Dockerfile) | Target and `BINARY` both match the image name |
| `dsx-token-fetcher` | [`Dockerfile`](../Dockerfile) | Target and `BINARY` both match the image name |
| `metadata-service` | [`Dockerfile`](../Dockerfile) | Target and `BINARY` both match the image name |
| `dsx-imds-network-setup` | [`Dockerfile`](../Dockerfile) | Target and `BINARY` both match the image name |
| `dsx-identity-keys-proxy-csi` | [`Dockerfile`](../Dockerfile) | Target and `BINARY` both match the image name |
| `dsx-identity-controller` | [`Dockerfile`](../Dockerfile) | Target and `BINARY` both match the image name |
| `dsx-spire-server` | [`Dockerfile.spire`](../Dockerfile.spire) | Target `dsx-spire-server` |
| `dsx-spire-agent` | [`Dockerfile.spire`](../Dockerfile.spire) | Target `dsx-spire-agent` |
| `dsx-kata-uds-proxy` | [`kata-uds-proxy/Dockerfile`](../kata-uds-proxy/Dockerfile) | Default target |

Run this command from the repository root for each image that uses `Dockerfile`,
setting `IMAGE` to its name in the table.

```bash
IMAGE=dsx-identity-keys
docker buildx build --platform linux/amd64,linux/arm64 \
  --target "$IMAGE" --build-arg "BINARY=$IMAGE" \
  --tag "$IMAGE_REPO/$IMAGE:$VERSION" --push .
```

Build the SPIRE images with `Dockerfile.spire`. The server image includes the
`dsx_imds` and `dpu_hw` server plugins. The agent image includes the `dsx_imds`
agent plugin for hosts that use DSX IMDS attestation.

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  --file Dockerfile.spire --target dsx-spire-server \
  --tag "$IMAGE_REPO/dsx-spire-server:$VERSION" --push .
docker buildx build --platform linux/amd64,linux/arm64 \
  --file Dockerfile.spire --target dsx-spire-agent \
  --tag "$IMAGE_REPO/dsx-spire-agent:$VERSION" --push .
```

For Kata Containers, build the proxy image from the repository root.

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  --file kata-uds-proxy/Dockerfile \
  --tag "$IMAGE_REPO/dsx-kata-uds-proxy:$VERSION" --push .
```

## Package Helm charts

Download the locked SPIRE dependency and package the four charts. Helm writes
one `.tgz` file per chart to the current directory. Obtain the matching
`spire-crds` chart from the same upstream Helm repository. See the
[chart prerequisites](../charts/dsx-identity/README.md#prerequisites) for the
other components required by each deployment option.

```bash
mise exec helm -- helm repo add spiffe https://spiffe.github.io/helm-charts-hardened/
mise exec helm -- helm dependency build charts/dsx-identity
mise exec helm -- helm package --version "$VERSION" --app-version "$VERSION" \
  charts/dsx-identity charts/dsx-imds charts/dsx-token-fetcher \
  charts/dsx-token-fetcher-example
```

| Chart | Use |
| --- | --- |
| [`dsx-identity`](../charts/dsx-identity/README.md) | Installs an identity shard |
| [`dsx-imds`](../charts/dsx-imds/README.md) | Deploys the metadata service in a DPU cluster |
| [`dsx-token-fetcher`](../charts/dsx-token-fetcher/README.md) | Installs token-fetcher admission in a DPU cluster |
| [`dsx-token-fetcher-example`](../charts/dsx-token-fetcher-example/README.md) | Runs an example token consumer |

## Use the artifacts

Follow the [Helm install instructions](../charts/dsx-identity/README.md#install)
with `./dsx-identity-$VERSION.tgz` as the chart argument. In your shard values
file, set `global.imageTag` to the built image tag and set the image repositories
for the components you enable. The paths below are relative to the root of the
shard values file.

| Image | Shard values |
| --- | --- |
| `dsx-identity-keys` | `identityKeys.image.repository` |
| `dsx-token-fetcher` | `podTokenFetcher.image.repository` and `podTokenFetcher.image.tag`. DPF also receives these values for DPU token-fetcher admission. |
| `metadata-service` | `vmSupport.metadataService.image.repository` for VMs. For DPUs, set `dpuService.imds.image.repository` and `dpuService.imds.image.tag`. |
| `dsx-imds-network-setup` | `vmSupport.imdsNetworkSetup.image.repository` |
| `dsx-identity-keys-proxy-csi` | `vmSupport.identityKeysProxyCsi.image.repository` |
| `dsx-identity-controller` | `identityController.image.repository` |
| `dsx-spire-server` | `spire.spire-server.image.registry`, `spire.spire-server.image.repository`, and `spire.spire-server.image.tag`. Put the registry hostname in `registry` and the remaining image path in `repository`. |
| `dsx-kata-uds-proxy` | `kataSupport.image.repository` |

Provision `dsx-spire-agent` through your host provisioning workflow. See the
[host agent configuration](../charts/dsx-identity/README.md#configuration).
If your registry requires authentication, configure the corresponding pull
credentials in each cluster. See the chart's [`imagePullSecrets` settings](../charts/dsx-identity/README.md#configuration).

For DPF, publish the `dsx-imds` and `dsx-token-fetcher` packages that you use
to a [Helm repository](https://helm.sh/docs/topics/chart_repository/) reachable
by DPF. Set `dpuService.imds.helmChart.repoURL`
and `dpuService.tokenFetcher.helmChart.repoURL` for the enabled services. Each
service uses the parent chart version unless you set its `helmChart.version`.

Obtain BlueField firmware and boot artifacts through the
[DPF deployment documentation](https://networking-docs.nvidia.com/dpf/).
NVIDIA Workload Identity supplies the images and charts listed above.
