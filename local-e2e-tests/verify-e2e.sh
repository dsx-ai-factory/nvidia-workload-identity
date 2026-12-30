#!/bin/bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# Verify cross-shard NVIDIA Workload Identity Keys, Event Bus, and OpenBao behavior.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
K1_CONTEXT="kind-k1"
K2_CONTEXT="kind-k2"
K1_TRUST_DOMAIN="sjc-1.nvidia.com"
K2_TRUST_DOMAIN="k2.sjc-1.nvidia.com"
GATEWAY_HOST="gateway.sjc-1.nvidia.com"
OPENBAO_URL="http://${GATEWAY_HOST}:8200"
NATS_SERVER="nats://${GATEWAY_HOST}:4222"
AUDIENCE="spiffe://ds9.dsx.nvid.id/openbao"
ISSUER="https://ds9.dsx.nvid.id"
SIGNING_SECRET="dsx-identity-keys-signing-keyset"
ACTIVE_KID_SECRET="dsx-identity-keys-active-kid"
IDENTITY_NAMESPACE="dsx-identity"
OPERATOR_TENANT="operator-1"
K1_POD="e2e-nginx"
K2_POD="e2e-nginx"
K2_SPIRE_POD="e2e-spire-client"
K2_SPIRE_NAMESPACE="dsx-identity-spire-e2e"
FIXTURE_NAMESPACE="dsx-identity-e2e"
IDENTITY_PROBE_CONTAINER="identity-probe"
IDENTITY_KEYS_NODE_PORT=30080
GATEWAY_ADDRESS=""
E2E_PROBE_IMAGE=""
K1_IDENTITY_KEYS_URL=""
K2_IDENTITY_KEYS_URL=""
K1_ORIGINAL_KEYSET=""
K1_ORIGINAL_KID=""
K2_ORIGINAL_KEYSET=""
K2_ORIGINAL_KID=""

source "${PROJECT_ROOT}/local-e2e-tests/common.sh"

external_curl() {
    docker run --rm --network kind \
        --add-host "${GATEWAY_HOST}:${GATEWAY_ADDRESS}" \
        --entrypoint curl "${E2E_PROBE_IMAGE}" "$@"
}

external_probe() {
    local probe=$1 test_pattern=$2
    shift 2
    local docker_env=() environment
    for environment in "$@"; do
        docker_env+=(--env "${environment}")
    done
    docker run --rm --network kind \
        --add-host "${GATEWAY_HOST}:${GATEWAY_ADDRESS}" \
        "${docker_env[@]}" \
        --entrypoint "/usr/local/bin/${probe}" "${E2E_PROBE_IMAGE}" \
        -test.v -test.run "${test_pattern}"
}

initialize_external_test_process() {
    local k1_node_address k2_node_address
    # Start token lifetime checks after both client containers can read their files.
    kubectl wait --for=condition=Ready "pod/${K1_POD}" \
        --namespace "${FIXTURE_NAMESPACE}" --context "${K1_CONTEXT}" --timeout=300s >/dev/null
    kubectl wait --for=condition=Ready "pod/${K2_POD}" \
        --namespace "${FIXTURE_NAMESPACE}" --context "${K2_CONTEXT}" --timeout=300s >/dev/null
    GATEWAY_ADDRESS=$(get_gateway_address \
        "${K1_CONTEXT}" envoy-gateway-system k1-gateway)
    E2E_PROBE_IMAGE=$(kubectl get pod "${K2_SPIRE_POD}" \
        --namespace "${K2_SPIRE_NAMESPACE}" --context "${K2_CONTEXT}" \
        -o jsonpath='{.spec.containers[?(@.name=="identity-probe")].image}')
    docker image inspect "${E2E_PROBE_IMAGE}" >/dev/null
    k1_node_address=$(docker inspect k1-control-plane \
        --format '{{(index .NetworkSettings.Networks "kind").IPAddress}}')
    k2_node_address=$(docker inspect k2-control-plane \
        --format '{{(index .NetworkSettings.Networks "kind").IPAddress}}')
    K1_IDENTITY_KEYS_URL="http://${k1_node_address}:${IDENTITY_KEYS_NODE_PORT}"
    K2_IDENTITY_KEYS_URL="http://${k2_node_address}:${IDENTITY_KEYS_NODE_PORT}"
}

assert_nats_kv() {
    local expected="$1" output deadline=$((SECONDS + 60))
    while ((SECONDS < deadline)); do
        if output=$(external_probe key-distribution-probe '^TestLiveNATSKV$' \
            "DSX_E2E_NATS_URL=${NATS_SERVER}" \
            "DSX_E2E_NATS_EXPECTED_KIDS=${expected}" 2>&1); then
            printf '%s\n' "${output}"
            return 0
        fi
    done
    printf '%s\n' "${output}" >&2
    return 1
}

assert_no_token_fetcher_injection() {
    local context="$1" pod="$2" namespace="$3"
    kubectl get pod "${pod}" --namespace "${namespace}" --context "${context}" -o json | jq -e '
        [.spec.initContainers[]?.name] | index("dsx-token-fetcher") | not
    ' >/dev/null
}

read_pod_token() {
    local context="$1"
    local pod="$2"
    local container="$3"
    local token="" deadline=$((SECONDS + 180))
    while ((SECONDS < deadline)); do
        token=$(kubectl exec "${pod}" -c "${container}" --namespace "${FIXTURE_NAMESPACE}" \
            --context "${context}" -- cat /run/secrets/nvidia.com/dsx/token 2>/dev/null) && {
            printf '%s' "${token}"
            return 0
        }
    done
    return 1
}

assert_application_token_mount() {
    local context="$1"
    local pod="$2"
    local allow_probe_socket="${3:-false}"
    local container
    while IFS= read -r container; do
        if [[ "${allow_probe_socket}" == "true" && "${container}" == "${IDENTITY_PROBE_CONTAINER}" ]]; then
            continue
        fi
        if kubectl exec "${pod}" -c "${container}" --namespace "${FIXTURE_NAMESPACE}" \
            --context "${context}" -- test -e /var/run/secrets/spire.io/spire-agent.sock \
            2>/dev/null; then
            log_error "${context} application container ${container} received the Workload API socket"
            return 1
        fi
    done < <(kubectl get pod "${pod}" --namespace "${FIXTURE_NAMESPACE}" \
        --context "${context}" -o json | jq -r '.spec.containers[].name')
    if kubectl exec "${pod}" -c nginx --namespace "${FIXTURE_NAMESPACE}" \
        --context "${context}" -- touch /run/secrets/nvidia.com/dsx/application-write-test 2>/dev/null; then
        log_error "${context} application token mount is writable"
        return 1
    fi
}

jwt_json_part() {
    local token="$1"
    local part="$2"
    local encoded padding
    encoded=$(cut -d. -f"${part}" <<<"${token}")
    padding=$(( (4 - ${#encoded} % 4) % 4 ))
    encoded="${encoded}$(printf '%*s' "${padding}" '' | tr ' ' '=')"
    tr '_-' '/+' <<<"${encoded}" | base64 -d
}

assert_token_contract() {
    local name="$1"
    local token="$2"
    local subject="$3"
    local audience="${4:-${AUDIENCE}}"
    local header payload now
    header=$(jwt_json_part "${token}" 1)
    payload=$(jwt_json_part "${token}" 2)
    now=$(date +%s)
    jq -e --arg issuer "${ISSUER}" --arg audience "${audience}" --arg subject "${subject}" --argjson now "${now}" '
        .iss == $issuer and
        .aud == [$audience] and
        .sub == $subject and
        (.exp > .iat and .exp > $now and (.exp - .iat) <= 300)
    ' <<<"${payload}" >/dev/null
    jq -e '.alg == "ES256" and (.kid | type == "string" and length > 0)' <<<"${header}" >/dev/null
    log_success "${name} token has the canonical issuer, audience, subject, and ES256 header"
}

assert_token_claims() {
    local name="$1"
    local token="$2"
    local claims="$3"
    jq -e --argjson claims "${claims}" '
        with_entries(select(.key | startswith("dsx.nvidia.com/"))) == $claims
    ' <<<"$(jwt_json_part "${token}" 2)" >/dev/null || {
        log_error "${name} token subject claims do not match ${claims}"
        return 1
    }
    log_success "${name} token carries the subject claims"
}

token_kid() {
    jwt_json_part "$1" 1 | jq -er '.kid'
}

pod_subject() {
    local context="$1"
    local pod="$2"
    local namespace="${3:-${FIXTURE_NAMESPACE}}"
    local tenant="${4:-}"
    local node uid role service
    [[ -n "${tenant}" ]] || tenant="${OPERATOR_TENANT}"
    node=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.spec.nodeName}')
    uid=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.metadata.uid}')
    role=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.metadata.labels.spiffe\.nvidia\.com/role}')
    service=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.metadata.labels.spiffe\.nvidia\.com/service}')
    printf 'spiffe://%s.ds9.%s.nvid.id/bm/%s/pod/%s' "${tenant}" "${service}" "${node}" "${uid}"
    [[ -z "${role}" ]] || printf '/role/%s' "${role}"
}

# Print the DSX claims pod_subject's subject carries.
pod_claims() {
    local context="$1"
    local pod="$2"
    local namespace="${3:-${FIXTURE_NAMESPACE}}"
    local pod_json
    pod_json=$(kubectl get pod "${pod}" --namespace "${namespace}" --context "${context}" -o json)
    jq -c --arg tenant "${OPERATOR_TENANT}" '{
        "dsx.nvidia.com/tenant": $tenant,
        "dsx.nvidia.com/region": "ds9",
        "dsx.nvidia.com/service": .metadata.labels["spiffe.nvidia.com/service"],
        "dsx.nvidia.com/partition": "nvid.id",
        "dsx.nvidia.com/resource": ([
            {resource_type: "bm", resource_id: .spec.nodeName},
            {resource_type: "pod", resource_id: .metadata.uid}
        ] + (.metadata.labels["spiffe.nvidia.com/role"] as $role |
            if $role then [{resource_type: "role", resource_id: $role}] else [] end))
    }
    ' <<<"${pod_json}"
}

internal_pod_subject() {
    local context="$1"
    local trust_domain="$2"
    local pod="$3"
    local namespace="${4:-${FIXTURE_NAMESPACE}}"
    local tenant="${5:-}"
    local node uid role service
    [[ -n "${tenant}" ]] || tenant="${OPERATOR_TENANT}"
    node=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.spec.nodeName}')
    uid=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.metadata.uid}')
    role=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.metadata.labels.spiffe\.nvidia\.com/role}')
    service=$(kubectl get pod "${pod}" --namespace "${namespace}" \
        --context "${context}" -o jsonpath='{.metadata.labels.spiffe\.nvidia\.com/service}')
    printf 'spiffe://%s/tenant/%s/service/%s/bm/%s/pod/%s' \
        "${trust_domain}" "${tenant}" "${service}" "${node}" "${uid}"
    [[ -z "${role}" ]] || printf '/role/%s' "${role}"
}

fetch_spire_jwt_svid() {
    local context="$1"
    local pod="$2"
    local expected_id="$3"
    local audience="$4"
    local hint="$5"
    local namespace="${6:-${FIXTURE_NAMESPACE}}"
    local output token deadline=$((SECONDS + 180))
    while ((SECONDS < deadline)); do
        output=$(kubectl exec "${pod}" -c "${IDENTITY_PROBE_CONTAINER}" --namespace "${namespace}" \
            --context "${context}" -- env \
            DSX_E2E_SPIFFE_ENDPOINT_SOCKET=unix:///var/run/secrets/spire.io/spire-agent.sock \
            DSX_E2E_SPIRE_JWT_AUDIENCE="${audience}" \
            DSX_E2E_SPIRE_JWT_ID="${expected_id}" \
            DSX_E2E_SPIRE_JWT_HINT="${hint}" \
            /usr/local/bin/spire-svid-probe -test.v -test.run '^TestLiveFetchSPIREJWTSVID$' \
            2>/dev/null) || continue
        token=$(awk -F= '/^SPIRE_JWT=/{sub(/^SPIRE_JWT=/, ""); print; exit}' <<<"${output}")
        if [[ "${token}" == *.*.* ]]; then
            printf '%s' "${token}"
            return 0
        fi
    done
    log_error "SPIRE Workload API did not return a JWT-SVID for ${expected_id}"
    return 1
}

exchange_spire_svid() {
    local identity_keys_url="$1"
    local token="$2"
    external_curl -fsS --max-time 10 -X POST \
        -H 'Content-Type: application/x-www-form-urlencoded' \
        --data-urlencode 'grant_type=urn:ietf:params:oauth:grant-type:token-exchange' \
        --data-urlencode "subject_token=${token}" \
        --data-urlencode 'subject_token_type=urn:ietf:params:oauth:token-type:jwt' \
        "${identity_keys_url}/v1/exchange" | jq -er '.access_token'
}

assert_exchange_rejects() {
    local name="$1"
    local identity_keys_url="$2"
    local token="$3"
    local expected_status="${4:-401}" expected_error="${5:-invalid_grant}"
    local output status body
    output=$(external_curl -sS --max-time 10 -w $'\n%{http_code}' -X POST \
        -H 'Content-Type: application/x-www-form-urlencoded' \
        --data-urlencode 'grant_type=urn:ietf:params:oauth:grant-type:token-exchange' \
        --data-urlencode "subject_token=${token}" \
        --data-urlencode 'subject_token_type=urn:ietf:params:oauth:token-type:jwt' \
        "${identity_keys_url}/v1/exchange") || return 1
    status=${output##*$'\n'}
    body=${output%$'\n'*}
    if [[ "${status}" != "${expected_status}" ]] || \
        ! jq -e --arg error "${expected_error}" '.error == $error' <<<"${body}" >/dev/null; then
        log_error "${name} returned HTTP ${status}, expected ${expected_status} ${expected_error}"
        return 1
    fi
    log_success "${name} was rejected"
}

assert_relying_party_subject_validation() {
    local valid_token="$1"
    external_probe identity-keys-probe '^TestLiveRelyingPartyRejectsMalformedSubject$' \
        "DSX_E2E_RELYING_PARTY_URL=${OPENBAO_URL}/v1/auth/jwt/cel/login" \
        "DSX_E2E_SIGNING_KEYSET=${K1_ORIGINAL_KEYSET}" \
        "DSX_E2E_ACTIVE_KID=${K1_ORIGINAL_KID}" \
        "DSX_E2E_VALID_TOKEN=${valid_token}"
    log_success "OpenBao rejected a signed token outside the DSX subject grammar"
}

verify_tokens_with_jwks() {
    local jwks="$1"
    shift
    local tokens='[]' token
    for token in "$@"; do
        tokens=$(jq -cn --argjson tokens "${tokens}" --arg token "${token}" '$tokens + [$token]')
    done
    external_probe identity-keys-probe '^TestLiveAggregateVerifiesTokens$' \
        "DSX_E2E_VERIFY_JWKS=${jwks}" \
        "DSX_E2E_VERIFY_TOKENS=${tokens}"
}

assert_full_aggregates() {
    local required="$1"
    shift
    local k1_jwks k2_jwks deadline=$((SECONDS + 60))
    if ! jq -e 'length == (unique | length)' \
        <<<"${required}" >/dev/null; then
        log_error "Required aggregate contains a duplicate kid"
        return 1
    fi
    while ((SECONDS < deadline)); do
        k1_jwks=$(external_curl -fsS --max-time 5 \
            "${K1_IDENTITY_KEYS_URL}/.well-known/jwks.json" 2>/dev/null) || continue
        k2_jwks=$(external_curl -fsS --max-time 5 \
            "${K2_IDENTITY_KEYS_URL}/.well-known/jwks.json" 2>/dev/null) || continue
        if jq -en --argjson k1 "${k1_jwks}" --argjson k2 "${k2_jwks}" \
            --argjson required "${required}" '
              def valid:
                (.keys | type == "array") and
                (.keys | all(has("d") | not)) and
                ((.keys | map(.kid) | length) == (.keys | map(.kid) | unique | length));
              ($k1 | valid) and
              ($k2 | valid) and
              (($k1.keys | sort_by(.kid)) == ($k2.keys | sort_by(.kid))) and
              ($required | all(. as $kid | $k1.keys | any(.kid == $kid)))
            ' >/dev/null; then
            verify_tokens_with_jwks "${k1_jwks}" "$@"
            verify_tokens_with_jwks "${k2_jwks}" "$@"
            log_success "Both NVIDIA Workload Identity Keys instances serve the complete aggregate and verify every required shard token"
            return 0
        fi
    done
    log_error "NVIDIA Workload Identity Keys aggregates did not converge with every required key"
    return 1
}

verify_standalone_keys() {
    local namespace=dsx-identity-standalone
    local svid="$1" subject="$2" node_address url jwks discovery token kid expected_kid
    node_address=$(docker inspect k1-control-plane --format '{{(index .NetworkSettings.Networks "kind").IPAddress}}')
    url="http://${node_address}:30081"
    expected_kid=$(kubectl --context "${K1_CONTEXT}" -n "${namespace}" get secret "${ACTIVE_KID_SECRET}" \
        -o json | jq -er '.data["active-kid.json"]' | base64 -d | jq -er '.active_kid')

    token=$(exchange_spire_svid "${url}" "${svid}")
    assert_token_contract "standalone NVIDIA Workload Identity Keys" "${token}" "${subject}"
    kid=$(token_kid "${token}")
    if [[ "${kid}" != "${expected_kid}" ]]; then
        log_error "Standalone token did not use its active signing key"
        return 1
    fi
    jwks=$(external_curl -fsS --max-time 10 "${url}/.well-known/jwks.json")
    jq -e --arg kid "${kid}" '
        .keys | length == 2 and
        all(.alg == "ES256" and (has("d") | not)) and
        ([.[].kid] | unique | length == 2) and any(.kid == $kid)
    ' <<<"${jwks}" >/dev/null
    verify_tokens_with_jwks "${jwks}" "${token}"
    discovery=$(external_curl -fsS --max-time 10 "${url}/.well-known/openid-configuration")
    jq -e --arg issuer "${ISSUER}" --arg jwks "http://dsx-identity-keys.${namespace}.svc.cluster.local:8080/.well-known/jwks.json" '
        .issuer == $issuer and .jwks_uri == $jwks and .id_token_signing_alg_values_supported == ["ES256"]
    ' <<<"${discovery}" >/dev/null
    log_success "Standalone exchange, JWKS, and discovery checks passed"
}

main() {
    local script_started=${SECONDS} setup_started=${SECONDS} stage_started
    local k1_token k2_token k1_subject k2_subject k2_spire_subject k1_spire_id k2_spire_id
    local k1_spire_svid k2_spire_svid generic_svid generic_token duplicate_svid
    local generic_path="Cluster/Cluster-1/namespace/team-a/workload/api"
    local local_k1_token local_k2_token expected

    validate_context_exists "${K1_CONTEXT}"
    validate_context_exists "${K2_CONTEXT}"
    cd "${PROJECT_ROOT}"
    initialize_external_test_process

    K1_ORIGINAL_KEYSET=$(kubectl get secret "${SIGNING_SECRET}" -n "${IDENTITY_NAMESPACE}" \
        --context "${K1_CONTEXT}" -o json | jq -er '.data["keyset.json"]' | base64 -d)
    K1_ORIGINAL_KID=$(kubectl get secret "${ACTIVE_KID_SECRET}" -n "${IDENTITY_NAMESPACE}" \
        --context "${K1_CONTEXT}" -o json | jq -er '.data["active-kid.json"]' | base64 -d | jq -er '.active_kid')
    K2_ORIGINAL_KEYSET=$(kubectl get secret "${SIGNING_SECRET}" -n "${IDENTITY_NAMESPACE}" \
        --context "${K2_CONTEXT}" -o json | jq -er '.data["keyset.json"]' | base64 -d)
    K2_ORIGINAL_KID=$(kubectl get secret "${ACTIVE_KID_SECRET}" -n "${IDENTITY_NAMESPACE}" \
        --context "${K2_CONTEXT}" -o json | jq -er '.data["active-kid.json"]' | base64 -d | jq -er '.active_kid')
    if [[ "${K1_ORIGINAL_KID}" == "${K2_ORIGINAL_KID}" ]]; then
        log_error "k1 and k2 signing keysets reuse kid ${K1_ORIGINAL_KID}"
        return 1
    fi
    log_timing "setup" "${setup_started}"

    stage_started=${SECONDS}
    k1_token=$(read_pod_token "${K1_CONTEXT}" "${K1_POD}" "${IDENTITY_PROBE_CONTAINER}")
    k2_token=$(read_pod_token "${K2_CONTEXT}" "${K2_POD}" "${IDENTITY_PROBE_CONTAINER}")
    assert_application_token_mount "${K1_CONTEXT}" "${K1_POD}" true
    assert_application_token_mount "${K2_CONTEXT}" "${K2_POD}"
    k1_subject=$(pod_subject "${K1_CONTEXT}" "${K1_POD}")
    k2_subject=$(pod_subject "${K2_CONTEXT}" "${K2_POD}")
    assert_token_contract k1 "${k1_token}" "${k1_subject}"
    assert_token_contract k2 "${k2_token}" "${k2_subject}"
    assert_token_claims k1 "${k1_token}" "$(pod_claims "${K1_CONTEXT}" "${K1_POD}")"
    assert_token_claims k2 "${k2_token}" "$(pod_claims "${K2_CONTEXT}" "${K2_POD}")"
    [[ "$(token_kid "${k1_token}")" == "${K1_ORIGINAL_KID}" ]] || {
        log_error "k1 Pod did not use the k1 NVIDIA Workload Identity Keys signing key"
        return 1
    }
    [[ "$(token_kid "${k2_token}")" == "${K2_ORIGINAL_KID}" ]] || {
        log_error "k2 Pod did not use the k2 NVIDIA Workload Identity Keys signing key"
        return 1
    }
    log_timing "Pod token delivery" "${stage_started}"

    assert_no_token_fetcher_injection "${K2_CONTEXT}" "${K2_SPIRE_POD}" "${K2_SPIRE_NAMESPACE}"
    k1_spire_id=$(internal_pod_subject "${K1_CONTEXT}" "${K1_TRUST_DOMAIN}" "${K1_POD}")
    k2_spire_id=$(internal_pod_subject \
        "${K2_CONTEXT}" "${K2_TRUST_DOMAIN}" "${K2_SPIRE_POD}" "${K2_SPIRE_NAMESPACE}")
    k2_spire_subject=$(pod_subject "${K2_CONTEXT}" "${K2_SPIRE_POD}" "${K2_SPIRE_NAMESPACE}")
    k1_spire_svid=$(fetch_spire_jwt_svid "${K1_CONTEXT}" "${K1_POD}" "${k1_spire_id}" "${AUDIENCE}" dsx-pod)
    stage_started=${SECONDS}
    verify_standalone_keys "${k1_spire_svid}" "${k1_subject}"
    log_timing "standalone exchange and public keys" "${stage_started}"

    stage_started=${SECONDS}
    k2_spire_svid=$(fetch_spire_jwt_svid \
        "${K2_CONTEXT}" "${K2_SPIRE_POD}" "${k2_spire_id}" "${AUDIENCE}" dsx-pod \
        "${K2_SPIRE_NAMESPACE}")
    local_k1_token=$(exchange_spire_svid "${K1_IDENTITY_KEYS_URL}" "${k1_spire_svid}")
    local_k2_token=$(exchange_spire_svid "${K2_IDENTITY_KEYS_URL}" "${k2_spire_svid}")
    assert_token_contract "k1 SPIRE JWT-SVID through k1 NVIDIA Workload Identity Keys" "${local_k1_token}" "${k1_subject}"
    assert_token_contract "k2 SPIRE JWT-SVID through k2 NVIDIA Workload Identity Keys" "${local_k2_token}" "${k2_spire_subject}"
    assert_token_claims "k1 SPIRE JWT-SVID through k1 NVIDIA Workload Identity Keys" "${local_k1_token}" \
        "$(pod_claims "${K1_CONTEXT}" "${K1_POD}")"
    assert_token_claims "k2 SPIRE JWT-SVID through k2 NVIDIA Workload Identity Keys" "${local_k2_token}" \
        "$(pod_claims "${K2_CONTEXT}" "${K2_SPIRE_POD}" "${K2_SPIRE_NAMESPACE}")"
    [[ "$(token_kid "${local_k1_token}")" == "${K1_ORIGINAL_KID}" ]] || return 1
    [[ "$(token_kid "${local_k2_token}")" == "${K2_ORIGINAL_KID}" ]] || return 1
    assert_exchange_rejects "k2 SPIRE JWT-SVID at k1 NVIDIA Workload Identity Keys" \
        "${K1_IDENTITY_KEYS_URL}" "${k2_spire_svid}"
    assert_exchange_rejects "k1 SPIRE JWT-SVID at k2 NVIDIA Workload Identity Keys" \
        "${K2_IDENTITY_KEYS_URL}" "${k1_spire_svid}"
    generic_svid=$(fetch_spire_jwt_svid \
        "${K2_CONTEXT}" "${K2_SPIRE_POD}" \
        "spiffe://${K2_TRUST_DOMAIN}/tenant/${OPERATOR_TENANT}/service/identity-probe/${generic_path}" \
        "${AUDIENCE}" generic-path "${K2_SPIRE_NAMESPACE}")
    generic_token=$(exchange_spire_svid "${K2_IDENTITY_KEYS_URL}" "${generic_svid}")
    assert_token_contract "generic path exchange" "${generic_token}" \
        "spiffe://${OPERATOR_TENANT}.ds9.identity-probe.nvid.id/${generic_path}"
    duplicate_svid=$(fetch_spire_jwt_svid \
        "${K2_CONTEXT}" "${K2_SPIRE_POD}" \
        "spiffe://${K2_TRUST_DOMAIN}/tenant/${OPERATOR_TENANT}/service/identity-probe/cluster/cluster-1/namespace/team-a/namespace/team-b" \
        "${AUDIENCE}" duplicate-path-key "${K2_SPIRE_NAMESPACE}")
    assert_exchange_rejects "duplicate path key" \
        "${K2_IDENTITY_KEYS_URL}" "${duplicate_svid}" 400 invalid_request
    log_timing "local exchange and shard rejection" "${stage_started}"

    stage_started=${SECONDS}
    expected=$(jq -cn --arg k1 "${K1_ORIGINAL_KID}" --arg k2 "${K2_ORIGINAL_KID}" '[$k1, $k2]')
    assert_nats_kv "${expected}"
    assert_full_aggregates "${expected}" "${k1_token}" "${k2_token}" \
        "${local_k1_token}" "${local_k2_token}" "${generic_token}"
    log_timing "NATS KV connectivity, entries, and aggregate JWKS" "${stage_started}"

    stage_started=${SECONDS}
    assert_relying_party_subject_validation "${k1_token}"
    log_timing "OpenBao subject grammar" "${stage_started}"
    log_timing "cross-shard verification total" "${script_started}"
    log_success "Cross-shard acceptance checks passed"
}

trap 'exit 130' INT
trap 'exit 143' TERM
main "$@"
