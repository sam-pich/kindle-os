#!/bin/sh
# One-shot atomic deployment of Steps 5, 7, 8 to Kindle Paperwhite 6 over persistent port-22 SSH
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
DEPLOY_DIR="${REPO_ROOT}/kindle"
HOMESCREEN_SRC="${DEPLOY_DIR}/koreader/plugins/homescreen.koplugin"

echo "=== 1. PACKAGE DEPLOY PAYLOAD ==="
TMP_STAGE="/tmp/kindle-deploy-stage"
rm -rf "${TMP_STAGE}"
mkdir -p "${TMP_STAGE}/bin" "${TMP_STAGE}/patches" "${TMP_STAGE}/settings" \
         "${TMP_STAGE}/plugins/homescreen.koplugin" \
         "${TMP_STAGE}/plugins/booksearch.koplugin" \
         "${TMP_STAGE}/plugins/goodreadssync.koplugin"

cp -f "${DEPLOY_DIR}/koreader/defaults.persistent.lua" "${TMP_STAGE}/"
cp -f "${DEPLOY_DIR}/scripts/update_settings_and_migrate.lua" "${TMP_STAGE}/"
cp -f "${DEPLOY_DIR}/bin/lan_sync.sh" "${DEPLOY_DIR}/bin/extract_knowledge.lua" "${TMP_STAGE}/bin/"
cp -f "${DEPLOY_DIR}/koreader/patches/"*.lua "${TMP_STAGE}/patches/"
cp -f "${DEPLOY_DIR}/koreader/settings/"*.lua "${TMP_STAGE}/settings/"
cp -f "${HOMESCREEN_SRC}/"*.lua "${TMP_STAGE}/plugins/homescreen.koplugin/"
cp -f "${HOMESCREEN_SRC}/hubsync.lua" "${TMP_STAGE}/plugins/goodreadssync.koplugin/hubsync.lua"
cp -f "${DEPLOY_DIR}/koreader/plugins/booksearch.koplugin/"*.lua "${TMP_STAGE}/plugins/booksearch.koplugin/"

tar -czf /tmp/kindle-deploy.tar.gz -C "${TMP_STAGE}" .
rm -rf "${TMP_STAGE}"

echo "=== 2. PUSH TO KINDLE, STOP KOREADER CLEANLY, APPLY & MIGRATE ==="
ssh kindle 'lipc-set-prop com.lab126.powerd preventScreenSaver 1 2>/dev/null || true'
cat /tmp/kindle-deploy.tar.gz | ssh kindle 'set -e
# Stop running KOReader & its wrapper cleanly (port 22 OS dropbear stays 100% alive!)
for p in $(pgrep -f "[/]var/tmp/koreader\.sh" 2>/dev/null || true); do kill -TERM "$p" 2>/dev/null || true; done
if pgrep -f "[r]eader\.lua" >/dev/null 2>&1; then
    echo "Stopping running KOReader..."
    killall -TERM luajit 2>/dev/null || true
    sleep 2
    killall -KILL luajit 2>/dev/null || true
fi
for p in $(pgrep -f "[/]var/tmp/koreader\.sh" 2>/dev/null || true); do kill -KILL "$p" 2>/dev/null || true; done

# Extract all deployed scripts, patches, settings, and plugins into /mnt/us/koreader
mkdir -p /mnt/us/koreader/patches /mnt/us/koreader/bin /mnt/us/koreader/plugins/booksearch.koplugin
tar -xzf - -C /mnt/us/koreader/
chmod 755 /mnt/us/koreader/bin/lan_sync.sh /mnt/us/koreader/bin/extract_knowledge.lua /mnt/us/koreader/bin/ts_ondemand.sh

echo "=== 3. SYNTAX-CHECK ALL DEPLOYED LUA FILES WITH KINDLE LUAJIT ==="
cd /mnt/us/koreader
export LD_LIBRARY_PATH="/mnt/us/koreader/libs:${LD_LIBRARY_PATH}"
for f in \
    /mnt/us/koreader/defaults.persistent.lua \
    /mnt/us/koreader/patches/*.lua \
    /mnt/us/koreader/settings/gestures.lua \
    /mnt/us/koreader/settings/profiles.lua \
    /mnt/us/koreader/settings/opds.lua \
    /mnt/us/koreader/bin/extract_knowledge.lua \
    /mnt/us/koreader/plugins/homescreen.koplugin/*.lua \
    /mnt/us/koreader/plugins/goodreadssync.koplugin/hubsync.lua \
    /mnt/us/koreader/plugins/booksearch.koplugin/*.lua \
    /mnt/us/koreader/update_settings_and_migrate.lua
do
    F="$f" /mnt/us/koreader/luajit -e "assert(loadfile(os.getenv(\"F\")))" && echo "LUA OK: $f"
done

echo "=== 4. RUN LIBRARY MIGRATION & SETTINGS UPDATE ==="
/mnt/us/koreader/luajit /mnt/us/koreader/update_settings_and_migrate.lua
rm -f /mnt/us/koreader/update_settings_and_migrate.lua

echo "=== 5. UPDATE KUAL MENU DEFAULT TO --framework_stop ==="
if [ -f /mnt/us/extensions/koreader/menu.json ]; then
    sed -i "s/\"params\": \"--kual\"/\"params\": \"--kual --framework_stop\"/g" /mnt/us/extensions/koreader/menu.json
fi

echo "=== 6. RUN FULL HUB SYNC (CLOCK + HIGHLIGHTS + VOCAB + STATS + INBOX + BACKUP + DASHBOARD) ==="
/mnt/us/koreader/bin/lan_sync.sh all
echo "SYNC STATUS:"
cat /tmp/lan_sync_status.json
echo ""

echo "=== 7. RELAUNCH KOREADER WITH --framework_stop ==="
nohup /mnt/us/koreader/koreader.sh --framework_stop >/var/tmp/koreader-relaunch.log 2>&1 </dev/null &
sleep 5
ps aux | grep -E "reader\.lua|dropbear" | grep -v grep || true
echo "=== 8. RESTORE NORMAL SLEEP MANAGEMENT ==="
lipc-set-prop com.lab126.powerd preventScreenSaver 0 2>/dev/null || true
'
rm -f /tmp/kindle-deploy.tar.gz
echo "=== DEPLOY COMPLETE ==="
