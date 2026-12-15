#!/bin/bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${PROJECT_ROOT}/local-e2e-tests/common.sh"
CONTEXT=kind-k1
NAMESPACE=dsx-identity-kata-e2e
POD=e2e-kata-client
AUDIENCE=spiffe://ds9.dsx.nvid.id/kata-e2e

client_exec() {
    timeout --kill-after=5s 30s kubectl --request-timeout=30s --context "${CONTEXT}" exec -n "${NAMESPACE}" "${POD}" -c identity-probe -- "$@"
}

diagnostics() {
    local result=$?
    if ((result != 0)); then
        kubectl --request-timeout=10s --context "${CONTEXT}" get pods -n "${NAMESPACE}" -o wide || true
        kubectl --request-timeout=10s --context "${CONTEXT}" logs -n "${NAMESPACE}" "${POD}" -c dsx-token-fetcher --tail=100 || true
        kubectl --request-timeout=10s --context "${CONTEXT}" logs -n "${NAMESPACE}" "${POD}" -c dsx-kata-guest-proxy --tail=100 || true
        kubectl --request-timeout=10s --context "${CONTEXT}" logs -n dsx-identity -l app.kubernetes.io/name=dsx-kata-uds-proxy --tail=100 --prefix || true
    fi
}
trap diagnostics EXIT

kubectl --context "${CONTEXT}" wait -n "${NAMESPACE}" --for=condition=Ready "pod/${POD}" --timeout=300s

pod=$(kubectl --request-timeout=10s --context "${CONTEXT}" get pod -n "${NAMESPACE}" "${POD}" -o json)
uid=$(jq -er '.metadata.uid' <<<"${pod}")
node=$(jq -er '.spec.nodeName' <<<"${pod}")
local_id="spiffe://sjc-1.nvidia.com/tenant/operator-1/service/dsx/bm/${node}/pod/${uid}"
subject="spiffe://operator-1.ds9.dsx.nvid.id/bm/${node}/pod/${uid}"

# Different boot IDs prove that Keys and the client execute in separate guests.
host_boot=$(timeout --kill-after=5s 30s docker exec "${node}" cat /proc/sys/kernel/random/boot_id)
client_boot=$(client_exec cat /proc/sys/kernel/random/boot_id)
keys_boot=$(timeout --kill-after=5s 30s kubectl --request-timeout=30s --context "${CONTEXT}" exec -n dsx-identity deployment/dsx-identity-keys \
    -c dsx-kata-guest-proxy -- cat /proc/sys/kernel/random/boot_id)
if [[ "${client_boot}" == "${host_boot}" || "${keys_boot}" == "${host_boot}" || "${client_boot}" == "${keys_boot}" ]]; then
    log_error "Keys and the client must run in separate guests with their own boot IDs"
    exit 1
fi
if [[ "$(client_exec id -u)" != 1000 ]]; then
    log_error "The Kata client must run as UID 1000"
    exit 1
fi

# Request a real SPIRE JWT-SVID through the guest socket as the application UID.
spire_result=0
spire_output=$(client_exec env \
    DSX_E2E_SPIFFE_ENDPOINT_SOCKET=unix:///var/run/secrets/spire.io/spire-agent.sock \
    DSX_E2E_SPIRE_JWT_AUDIENCE="${AUDIENCE}" \
    DSX_E2E_SPIRE_JWT_ID="${local_id}" \
    DSX_E2E_SPIRE_JWT_HINT=dsx-pod \
    /usr/local/bin/spire-svid-probe -test.run '^TestLiveFetchSPIREJWTSVID$' 2>&1) || spire_result=$?
if ((spire_result != 0)) || [[ "${spire_output}" != *SPIRE_JWT=* ]]; then
    sed '/^SPIRE_JWT=/d' <<<"${spire_output}" >&2
    log_error "The Kata client did not obtain its SPIRE JWT-SVID through the guest socket"
    exit 1
fi

# The application reads the token written by the injected production fetcher.
token=$(client_exec cat /run/secrets/nvidia.com/dsx/token)
encoded=$(cut -d. -f2 <<<"${token}")
padding=$(( (4 - ${#encoded} % 4) % 4 ))
payload=$(printf '%s%*s' "${encoded}" "${padding}" '' | tr ' _-' '=/+' | base64 -d)
jq -e --arg subject "${subject}" --arg audience "${AUDIENCE}" --arg node "${node}" --arg uid "${uid}" \
    --argjson now "$(date +%s)" '
    if .iss != "https://ds9.dsx.nvid.id" then error("unexpected issuer")
    elif .sub != $subject then error("subject does not identify the Kata client Pod")
    elif .aud != [$audience] then error("unexpected audience")
    elif ((.iat | type) != "number" or (.exp | type) != "number" or
          .iat > $now or .exp <= $now) then error("invalid token lifetime")
    elif ."dsx.nvidia.com/resource" != [
      {resource_type: "bm", resource_id: $node},
      {resource_type: "pod", resource_id: $uid}] then error("unexpected Pod or node resource claims")
    else true end
' <<<"${payload}" >/dev/null

jwks=$(client_exec curl -fsS --max-time 10 http://dsx-identity-keys.dsx-identity.svc.cluster.local:8080/.well-known/jwks.json)
client_exec env DSX_E2E_VERIFY_JWKS="${jwks}" \
    DSX_E2E_VERIFY_TOKENS="$(jq -cn --arg token "${token}" '[$token]')" \
    /usr/local/bin/identity-keys-probe -test.run '^TestLiveAggregateVerifiesTokens$'
log_success "Kata Keys and token-fetcher exchanged a signed identity for client Pod ${uid} on ${node}"
