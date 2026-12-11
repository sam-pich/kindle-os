#!/bin/sh
# One-command full restoration of stock Kindle OS Upstart jobs, crontab, hosts, and boot path.
set -e
mntroot rw
rm -f /etc/upstart/koreader-autoboot.conf /etc/upstart/kindle-ssh-fallback.conf
if [ -d /etc/upstart-disabled ]; then
    mv -f /etc/upstart-disabled/*.conf /etc/upstart/ 2>/dev/null || true
fi
[ -f /etc/crontab/root.stock ] && cp -a /etc/crontab/root.stock /etc/crontab/root
[ -f /etc/hosts.stock ] && cp -a /etc/hosts.stock /etc/hosts
[ -f /var/local/system/sph_schedule.xml.stock ] && cp -a /var/local/system/sph_schedule.xml.stock /var/local/system/sph_schedule.xml
sync
mntroot ro
echo "Restored stock Kindle OS configs. Reboot to apply."
