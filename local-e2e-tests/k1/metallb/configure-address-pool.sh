#!/bin/bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
CONTEXT=kind-k1

source "${PROJECT_ROOT}/local-e2e-tests/common.sh"

main() {
    local manifest subnet_prefix output deadline remaining

    validate_context_exists "${CONTEXT}"
    subnet_prefix=$(docker network inspect kind \
        -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' | \
        tr ' ' '\n' | awk -F. '!/:/ {print $1 "." $2; exit}')
    [[ -n "${subnet_prefix}" ]] || {
        log_error "Docker network kind has no IPv4 subnet"
        return 1
    }

    kubectl wait --for=condition=Established --context "${CONTEXT}" --timeout=120s \
        crd/ipaddresspools.metallb.io crd/l2advertisements.metallb.io >/dev/null
    manifest=$(<"${SCRIPT_DIR}/address-pool.yaml.tmpl")
    manifest=${manifest//SUBNET_PREFIX/${subnet_prefix}}
    # Endpoint publication can precede connectivity from the API server to the
    # webhook. Retry admission transport errors while the service comes up.
    deadline=$((SECONDS + 120))
    while true; do
        remaining=$((deadline - SECONDS))
        ((remaining > 0)) || break
        if output=$(timeout --kill-after=1s "${remaining}s" \
            kubectl apply -f - --context "${CONTEXT}" <<<"${manifest}" 2>&1); then
            log_success "MetalLB address pool is ready"
            return 0
        fi
        printf '%s\n' "${output}" >&2
        case "${output}" in
            *'failed to call webhook: Post "https://metallb-webhook-service.metallb-system.svc:'*) ;;
            *) return 1 ;;
        esac
        if ((SECONDS < deadline)); then
            sleep 1
        fi
    done
    log_error "Timed out applying the MetalLB address pool"
    return 1
}

trap 'log_error "Script interrupted"; exit 1' INT TERM
main
