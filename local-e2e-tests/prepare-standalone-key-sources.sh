#!/bin/bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="${SCRIPT_DIR}/secret-generators/identity-standalone/generated"
"${SCRIPT_DIR}/prepare-signing-keyset-source.sh" kind-k1 \
    "${SCRIPT_DIR}/k1/standalone-keys-values.yaml" "${OUTPUT_DIR}" dsx-identity-standalone

active_kid=$(jq -er '.active_kid' "${OUTPUT_DIR}/active-kid.json")
thumbprints=$(cd "${SCRIPT_DIR}/.." && go run ./cmd/generate-signing-keyset thumbprints <"${OUTPUT_DIR}/keyset.json")
active_index=$(jq -er --arg kid "${active_kid}" '.thumbprints | index($kid) | select(. != null)' <<<"${thumbprints}")
jq -er --argjson index "${active_index}" '.keys[$index]' "${OUTPUT_DIR}/keyset.json" | openssl pkey -pubout \
    | jq -Rs '{keys: [.]}' >"${OUTPUT_DIR}/local.json"
# A second public key has no private version in the mounted signing keyset.
openssl ecparam -name prime256v1 -genkey -noout | openssl pkey -pubout \
    | jq -Rs '{keys: [.]}' >"${OUTPUT_DIR}/peer.json"
