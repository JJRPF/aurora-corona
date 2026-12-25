#!/bin/bash
# host-sampler.sh OUT.csv: once a second, read-only: system/heatpipe power (W), fans, SoC die temp, AC, battery, CPU freq of the 3 policies and of the core QEMU runs on,
# GPU engine ns (fdinfo drm-engine-*) of QEMU and of every other process, load; every 10 s the guest's top CPU users (ssh, port 2223).
# Sources on this kernel (7.3 Aurora): hwmon macsmc_hwmon (power, fans, temps), cpufreq policy0/4/7, power_supply, /proc/PID/fdinfo (aurora driver). There is NO GPU frequency/devfreq/debugfs readable (debugfs: permission denied).
H=/sys/class/hwmon/hwmon7; out=$1; ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
lab() { for f in $H/temp*_label; do [ "$(cat $f)" = "$1" ] && { echo $(( $(cat ${f%_label}_input) / 1000 )); return; }; done; }
echo "t,sys_W,heatpipe_W,fan1,fan2,soc_C,ac,batt,mhz_p0,mhz_p4,mhz_p7,qemu_cpu,qemu_mhz,qemu_gpu_ns,other_gpu_ns,load1,pwprofile" > $out
n=0
while sleep 1; do
  q=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -1)
  gq=0; go=0
  for p in /proc/[0-9]*; do
    id=${p#/proc/}; for f in $p/fdinfo/*; do :; done
    s=$(cat $p/fdinfo/* 2>/dev/null | awk '/^drm-driver:\taurora/{a=1} /^drm-engine-/{if(a){gsub(/ ns/,"",$2); t+=$2}} /^drm-client-id/{a=0} END{printf "%d", t}')
    [ "${s:-0}" != 0 ] && { if [ "$id" = "$q" ]; then gq=$((gq+s)); else go=$((go+s)); fi; }
  done 2>/dev/null
  cpu=; mhz=; [ -n "$q" ] && { cpu=$(awk '{print $39}' /proc/$q/stat 2>/dev/null); mhz=$(( $(cat /sys/devices/system/cpu/cpu$cpu/cpufreq/scaling_cur_freq 2>/dev/null || echo 0) / 1000 )); }
  echo "$(date +%s),$(( $(cat $H/power1_input) / 1000000 )),$(( $(cat $H/power4_input) / 1000000 )),$(cat $H/fan1_input),$(cat $H/fan2_input),$(lab 'SoC Die Temperature'),$(cat /sys/class/power_supply/macsmc-ac/online),$(cat /sys/class/power_supply/macsmc-battery/status),$(( $(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_cur_freq) / 1000 )),$(( $(cat /sys/devices/system/cpu/cpufreq/policy4/scaling_cur_freq) / 1000 )),$(( $(cat /sys/devices/system/cpu/cpufreq/policy7/scaling_cur_freq) / 1000 )),$cpu,$mhz,$gq,$go,$(cut -d' ' -f1 /proc/loadavg),$(powerprofilesctl get 2>/dev/null)" >> $out
  n=$((n+1)); if [ $((n % 10)) = 0 ]; then echo "$(date +%s) $(cd $ROOT && CORONA_SSH_PORT=2223 timeout 8 scripts/guest.sh ssh 'ps -Aro pcpu,comm | head -4 | tr -s " " | tr "\n" ";"' 2>/dev/null)" >> ${out%.csv}-guest.txt; fi
done
