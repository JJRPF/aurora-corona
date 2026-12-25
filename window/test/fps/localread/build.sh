#!/bin/bash
# builds the local read benchmark; needs glslc and the Vulkan 1.4 headers (VULKAN_HEADERS = a directory that holds vulkan/vulkan.h)
cd "$(dirname "$0")"; H=${VULKAN_HEADERS:-$HOME/dev/gpubench/main/rt/third_party}
for s in quad.vert none.frag loop.frag lr.frag; do glslc --target-env=vulkan1.3 $s -o $s.spv || exit 1; done
gcc -O1 -std=gnu11 -I"$H" bench.c -o bench -lvulkan
