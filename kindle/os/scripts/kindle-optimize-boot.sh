#!/bin/sh
# Dedicated Linux e-reader kernel & power tuning (runs at boot via koreader-autoboot.conf)

# Disable core dumps so no daemon can ever write 29 MB .core files to /mnt/us
echo "/dev/null" > /proc/sys/kernel/core_pattern 2>/dev/null || true
ulimit -c 0 2>/dev/null || true

# Switch MediaTek Cortex-A7 dual-core from ondemand -> schedutil (snappier burst + faster idle drop)
for cpu in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
    [ -w "$cpu" ] && echo "schedutil" > "$cpu" 2>/dev/null || true
done

# Batch eMMC writeback to cut flash wear and background wakeups
echo 1500 > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
echo 3000 > /proc/sys/vm/dirty_expire_centisecs 2>/dev/null || true
echo 10 > /proc/sys/vm/swappiness 2>/dev/null || true

# Clear any leftover scheduled phone-home RTC alarm
echo 0 > /sys/class/rtc/rtc0/wakealarm 2>/dev/null || true

# Purge Amazon telemetry scratch files
rm -f /var/tmp/fm-out-* /var/tmp/crash.before /mnt/us/cmd_*.core 2>/dev/null || true
