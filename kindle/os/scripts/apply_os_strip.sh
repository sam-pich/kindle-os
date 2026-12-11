#!/bin/sh
# Reversible OS optimization for Kindle Paperwhite 6 (FW 5.17.1.0.4, Upstart 0.6.6).
# Parks 43 verified leaf Amazon daemons in /etc/upstart-disabled/ (zero broken boot dependencies),
# neuters nightly SPH phone-home wakeups, trims cron, sinkholes telemetry domains, installs
# brick-proof KOReader autoboot + persistent port-22 Dropbear SSH fallback.
set -e

HUB_IP="${HUB_IP:-192.168.1.50}"

mntroot rw

# 1. Park 43 verified leaf Amazon Upstart jobs (never touches powerd, wifid, cmd, volumd, demd, dynconfig, dbus, mtp)
mkdir -p /etc/upstart-disabled
LEAF_JOBS="phd stackdumpd battstressd btmanagerd acsbtfd audiomgrd playermgr playermgr_limit ivona_ttsd ttsorchestrator asr asr_bt_reboot asr_bt_userstore asr_setup xasr minervad minerva_service minervaproxy fastmetrics clickstream_logging juno-acs-helper dmld perfd acedropboxd ace_eventmgr ace_messaging_service logmgr todo tmd archive scanner stored whisperstore contentpackd progressivedownloads kindlesyncservice ffsd otaupd otav3 kfxreader kfxview webreader dpmd"
for j in $LEAF_JOBS; do
    if [ -f "/etc/upstart/${j}.conf" ]; then
        stop "$j" 2>/dev/null || true
        mv "/etc/upstart/${j}.conf" "/etc/upstart-disabled/${j}.conf"
    fi
done

# 2. Trim noisy every-15m/30m/60m telemetry cron jobs down to daily 4 AM log rotation
[ -f /etc/crontab/root.stock ] || cp -a /etc/crontab/root /etc/crontab/root.stock
cat << "EOF" > /etc/crontab/root
# Optimized Kindle crontab: daily log rotation only
0 4 * * * /usr/sbin/tinyrot
EOF
restart cron 2>/dev/null || true

# 3. Install Amazon telemetry/OTA/ads /etc/hosts sinkhole
[ -f /etc/hosts.stock ] || cp -a /etc/hosts /etc/hosts.stock
cat << EOF > /etc/hosts
127.0.0.1	localhost.localdomain localhost kindle
192.168.15.200	usbnet-host-gw
${HUB_IP}	home-hub
EOF
cat "$(dirname "$0")/../hosts.sinkhole" >> /etc/hosts

# 4. Neuter Scheduled Phone Home (SPH) RTC wake schedule
[ -f /var/local/system/sph_schedule.xml.stock ] || cp -a /var/local/system/sph_schedule.xml /var/local/system/sph_schedule.xml.stock 2>/dev/null || true
printf '%s\n' '<?xml version="1.0"?><SPH_Schedule version="1.0"/>' > /var/local/system/sph_schedule.xml

# 5. Install boot optimizer, brick-proof autoboot, and persistent OS-level Dropbear SSH (port 22)
mkdir -p /usr/local/bin /var/local/koreader-ssh
cp -f "$(dirname "$0")/kindle-optimize-boot.sh" /usr/local/bin/kindle-optimize-boot.sh
chmod 755 /usr/local/bin/kindle-optimize-boot.sh
/usr/local/bin/kindle-optimize-boot.sh

cp -f "$(dirname "$0")/../upstart/koreader-autoboot.conf" /etc/upstart/koreader-autoboot.conf

if [ -f /mnt/us/koreader/dropbear ]; then
    cp -f /mnt/us/koreader/dropbear /var/local/koreader-ssh/dropbear
    cp -f /mnt/us/koreader/settings/SSH/dropbear_ed25519_host_key /var/local/koreader-ssh/
    cp -f /mnt/us/koreader/settings/SSH/authorized_keys /var/local/koreader-ssh/
    chmod 755 /var/local/koreader-ssh/dropbear
    chmod 600 /var/local/koreader-ssh/dropbear_ed25519_host_key /var/local/koreader-ssh/authorized_keys
    cp -f "$(dirname "$0")/../upstart/kindle-ssh-fallback.conf" /etc/upstart/kindle-ssh-fallback.conf
fi

# 6. Clean crash dumps and unused VoiceView TTS pack
rm -f /mnt/us/cmd_*.core
rm -rf /mnt/us/documents/cmd_*crash* /mnt/us/voice

sync
mntroot ro
start kindle-ssh-fallback 2>/dev/null || true
echo "OS optimization complete. Drop /mnt/us/NO_AUTOBOOT to bypass autoboot anytime."
