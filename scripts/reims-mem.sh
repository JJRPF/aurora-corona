#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# One line of host memory numbers: label, time, MemAvailable, Shmem, Unevictable (kB) and, if
# readable, the dma-buf total in bytes. The dma-buf total needs root (debugfs): the sole sudo use,
# `sudo -n cat /sys/kernel/debug/dma_buf/bufinfo`, read-only.
label=${1:-sample}
m() { awk -v k="$1:" '$1==k{print $2}' /proc/meminfo; }
dma=$(sudo -n cat /sys/kernel/debug/dma_buf/bufinfo 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && NF>=6 {s+=$1} END{print s+0}')
echo "$label $(date +%H:%M:%S) avail_kB=$(m MemAvailable) shmem_kB=$(m Shmem) unevictable_kB=$(m Unevictable) dmabuf_B=$dma"
