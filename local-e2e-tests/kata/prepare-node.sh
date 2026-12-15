#!/bin/bash

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../common.sh"

docker exec k1-control-plane bash -euo pipefail -c '
    test -c /dev/kvm && test -w /dev/kvm && test -c /dev/vhost-vsock || {
        echo "Kata requires writable /dev/kvm and /dev/vhost-vsock in the Kind seed node" >&2
        exit 1
    }
    # Kata uses system D-Bus to create scopes in the Kind node.
    if ! command -v dbus-daemon >/dev/null; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends dbus
    fi
    systemctl start dbus
    # QEMU backs guest RAM with the node private shared memory mount.
    mount -o remount,size=2G /dev/shm
'
