#!/usr/bin/env bash
# Updating the Plesk extension updates LOOK and rewrites every domain's service.
#
# Plesk runs the extension's post-install hook on install AND on upgrade, but as psaadm, not
# root (measured on Plesk Obsidian: euid 983). The hook ran setup.sh, which could not write
# /opt/look, sudoers or the units, and its errors were hidden — so updating the extension left
# the old LOOK binary in place and every service written by 1.1.x kept running as root.
# This test plays the upgrade: services written by 1.1.0 (no User=), the old binary running,
# then the hook's root step. Run in a throwaway container (it creates users, writes /etc, /opt):
#   docker run --rm -v "$PWD:/w" -w /w almalinux:8 bash cpp/tests/plesk_upgrade_test.sh
set -u
if [ ! -f /.dockerenv ] && [ "${LOOK_PLESK_SANDBOX:-}" != 1 ]; then
    echo "refusing to run outside a container (set LOOK_PLESK_SANDBOX=1 to override)"; exit 2
fi
[ "$(id -u)" = 0 ] || { echo "must run as root inside the container"; exit 2; }

HERE="$(cd "$(dirname "$0")" && pwd)"
PL="$HERE/../../platforms/plesk"
fails=0
ok()  { echo "  OK   $1"; }
bad() { echo "  FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

MOD=/usr/local/psa/admin/htdocs/modules/look-lang
LOG=/tmp/plesk-systemctl.log
SYS=/etc/systemd/system

reset_sandbox() {
    pkill -x lk-fcgi 2>/dev/null; sleep 0.2
    rm -rf "$MOD" /opt/look /var/www/vhosts "$SYS"/look-* /etc/sudoers.d/look-lang; : > "$LOG"
    mkdir -p "$MOD/bin" /opt/look "$SYS" /etc/sudoers.d
    cp -r "$PL/htdocs/." "$MOD/"; chmod 644 "$MOD"/scripts/*.sh   # Plesk unpacks without exec bits
    # systemctl / ss / sudo stand-ins (systemd does not run in this container)
    printf '#!/bin/bash\necho "systemctl $*" >> %s\nexit 0\n' "$LOG" > /usr/bin/systemctl
    printf '#!/bin/bash\nexec "$@"\n' > /usr/local/bin/sudo
    printf '#!/bin/bash\necho "LISTEN 0 128 127.0.0.1:9150 0.0.0.0:*"\necho "LISTEN 0 128 127.0.0.1:9151 0.0.0.0:*"\n' > /usr/local/bin/ss
    chmod 755 /usr/bin/systemctl /usr/local/bin/sudo /usr/local/bin/ss
    # The new release's LOOK, bundled in the extension
    printf '#!/bin/bash\necho "LOOK 1.0.99 (abcdef0, linux/amd64)"\n' > "$MOD/bin/lk"
    cp "$MOD/bin/lk" "$MOD/bin/lk-fcgi"
}

old_unit() { # <domain> <docroot> <port> — what extension 1.1.0 wrote: no User=
    local svc="look-$(echo "$1" | tr . -)"
    cat > "$SYS/$svc.service" <<EOF
[Unit]
Description=LOOK FastCGI - $1
After=network.target mariadb.service mysqld.service

[Service]
Type=simple
WorkingDirectory=$2
ExecStart=/opt/look/lk-fcgi --mode http --port $3 --workers 2
Restart=on-failure
RestartSec=3
StandardOutput=journal
StandardError=journal
Environment=LOOK_FILE_ROOT=$2

[Install]
WantedBy=multi-user.target
EOF
}

# The hook's root step: 1.0.33+ sbin/look-setup with the registered domains (post-install.php
# passes them); before that the hook ran htdocs/scripts/setup.sh (here even as root, its best case).
hook() {
    if [ -f "$PL/sbin/look-setup" ]; then bash "$PL/sbin/look-setup" "$@" 2>&1
    else bash "$MOD/scripts/setup.sh" 2>&1; fi
}

getent group psacln >/dev/null || groupadd psacln
id site.com_a1 >/dev/null 2>&1 || useradd -M -s /sbin/nologin -g psacln -u 10051 site.com_a1

echo "== upgrade from 1.1.0 with services running =="
reset_sandbox
A=/var/www/vhosts/site.com/app.site.com; B=/var/www/vhosts/rootsite.com/httpdocs
mkdir -p "$A" "$B"; chown site.com_a1:psacln "$A"
printf 'route("GET", "/", fn() => "a")\n' > "$A/index.lk"; chown site.com_a1:psacln "$A/index.lk"
old_unit app.site.com "$A" 9150
old_unit rootsite.com "$B" 9151
old_unit orphan.com /var/www/vhosts/orphan.com/httpdocs 9152
# the old LOOK is running: a real executable (cp onto it fails with "Text file busy")
cp /bin/sleep /opt/look/lk-fcgi; cp /bin/sleep /opt/look/lk
(exec -a lk-fcgi /opt/look/lk-fcgi 300) & OLD=$!
sleep 0.3
out="$(hook app.site.com "$A/index.lk" 2 http 9150 "" "" rootsite.com "$B/index.lk" 2 http 9151 "" "")"; rc=$?
kill "$OLD" 2>/dev/null
echo "$out" | sed 's/^/       | /'
check "the running LOOK binary is replaced"            '/opt/look/lk-fcgi --version 2>/dev/null | grep -q "LOOK 1.0.99"'
check "the registered domain now runs as its user"     'grep -qx "User=site.com_a1" "$SYS/look-app-site-com.service"'
check "its chosen script is started"                   'grep -q -- "--script $A/index.lk" "$SYS/look-app-site-com.service"'
# The update closes existing sites too: the rewritten service listens only on 127.0.0.1 (1.4.2).
check "it now listens on 127.0.0.1 only"               'grep -q -- "--mode http --bind 127.0.0.1 " "$SYS/look-app-site-com.service"'
check "a domain that cannot leave root is stopped"     'grep -q "stop look-rootsite-com" "$LOG" && grep -q "disable look-rootsite-com" "$LOG"'
check "an unregistered root service is stopped"        'grep -q "stop look-orphan-com" "$LOG"'
check "both are named in the output"                   '[[ "$out" == *rootsite.com*STOPPED* ]] && [[ "$out" == *look-orphan-com*STOPPED* ]]'
check "the hook reports failure (exit $rc)"            '[ "$rc" != 0 ]'
check "no sudoers rule is left (the panel uses look-ctl)" '[ ! -e /etc/sudoers.d/look-lang ]'

echo "== a clean upgrade succeeds =="
reset_sandbox
mkdir -p "$A"; chown site.com_a1:psacln "$A"
old_unit app.site.com "$A" 9150
out="$(hook app.site.com "$A/index.lk" 2 http 9150 "" "")"; rc=$?
check "exit 0 when every service could be rewritten" '[ "$rc" = 0 ]'
check "the service runs as the domain's user"       'grep -qx "User=site.com_a1" "$SYS/look-app-site-com.service"'

echo "== installed again with no record: the sites are recognised from their units =="
REC=/usr/local/psa/var/modules/look-lang/domains.json
id psaadm >/dev/null 2>&1 || useradd -r -M -s /sbin/nologin psaadm
getent group psaadm >/dev/null || groupadd psaadm
reset_sandbox
rm -rf /usr/local/psa/var/modules/look-lang
mkdir -p "$A" /var/www/vhosts/site.com/stopped.site.com /var/www/vhosts/site.com/gone.site.com
C=/var/www/vhosts/site.com/stopped.site.com
printf 'route("GET", "/", fn() => "a")\n' > "$A/index.lk"; cp "$A/index.lk" "$C/index.lk"
printf 'X=1\n' > "$A/.look.env"
chown -R site.com_a1:psacln /var/www/vhosts/site.com
mkdir -p /opt/look/releases/1.0.1-1111111
printf '#!/bin/bash\necho "LOOK 1.0.1 (1111111, linux/amd64)"\n' > /opt/look/releases/1.0.1-1111111/lk-fcgi
cp /opt/look/releases/1.0.1-1111111/lk-fcgi /opt/look/releases/1.0.1-1111111/lk; chmod 755 /opt/look/releases/1.0.1-1111111/*
O=/opt/look/releases/1.0.1-1111111
new_unit() { # <domain> <ExecStart> [<extra line>] — a unit as the current extension writes it
    printf '[Unit]\nDescription=LOOK FastCGI - %s\n\n[Service]\nUser=site.com_a1\nExecStart=%s\n%s\n' "$1" "$2" "${3:-}" > "$SYS/look-$(echo "$1" | tr . -).service"
}
new_unit app.site.com "/bin/bash /opt/look/look-env /var/www/vhosts/site.com/.look/look-app-site-com.secret /bin/bash /opt/look/look-env $A/.look.env $O/lk-fcgi --mode http --bind 127.0.0.1 --port 9150 --workers 3 --script $A/index.lk" "MemoryMax=512M"
new_unit stopped.site.com "$O/lk-fcgi --port 9151 --workers 2 --script $C/index.lk"
new_unit gone.site.com "$O/lk-fcgi --port 9152 --workers 2 --script /var/www/vhosts/site.com/gone.site.com/index.lk"
mkdir -p /opt/look/conf/status
printf '{"held": false, "behind": false}\n' > /opt/look/conf/status/look-gone-site-com.json
# systemctl: stopped.site.com was stopped in the panel (disabled)
printf '#!/bin/bash\necho "systemctl $*" >> %s\n[ "$1" = is-enabled ] && [[ "$*" == *look-stopped-site-com* ]] && exit 1\nexit 0\n' "$LOG" > /usr/bin/systemctl
out="$(hook)"; rc=$?
echo "$out" | sed 's/^/       | /'
check "exit 0 (exit $rc)"                                   '[ "$rc" = 0 ]'
check "the record is written, owned by the panel user"       '[ "$(stat -c %U:%G:%a "$REC")" = psaadm:psaadm:644 ]'
check "with the site's settings"                             'grep -q "\"domain\": \"app.site.com\", \"script\": \"$A/index.lk\", \"env\": \"$A/.look.env\", \"workers\": 3, \"mode\": \"http\", \"port\": 9150, \"memory\": \"512M\"" "$REC"'
check "the site is moved to the new LOOK"                    'grep -q "releases/1.0.99-abcdef0/lk-fcgi" "$SYS/look-app-site-com.service"'
check "its env file and memory limit are kept"               'grep -q "look-env $A/.look.env " "$SYS/look-app-site-com.service" && grep -qx "MemoryMax=512M" "$SYS/look-app-site-com.service"'
check "a stopped site is registered but not started"         'grep -q stopped.site.com "$REC" && ! grep -Eq "(restart|start|enable) look-stopped-site-com" "$LOG"'
check "and is updated to the new LOOK"                       'grep -q "releases/1.0.99-abcdef0/lk-fcgi" "$SYS/look-stopped-site-com.service" && grep -q "\"held\": false" /opt/look/conf/status/look-stopped-site-com.json'
check "a unit that cannot be recognised is not registered"   '! grep -q gone.site.com "$REC"'
check "it is left alone and named in the output"             '[[ "$out" == *"look-gone-site-com (gone.site.com) is NOT managed"* ]] && ! grep -q "stop look-gone" "$LOG" && [ ! -e /var/www/vhosts/site.com/gone.site.com/index.lk ]'
check "and listed for the panel"                             'grep -q "^look-gone-site-com|gone.site.com|1.0.1-1111111|" /opt/look/conf/unmanaged'
check "its old status no longer says up to date"             'grep -q "\"held\": true" /opt/look/conf/status/look-gone-site-com.json'
check "the release it runs is not deleted"                   '[ -x "$O/lk-fcgi" ]'

echo "== with a record, units are not read =="
: > "$LOG"; printf '[{"domain": "app.site.com"}]\n' > "$REC"; before="$(cat "$REC")"
out="$(hook app.site.com "$A/index.lk" 3 http 9150 "" "")"; rc=$?
check "the record is left as it is" '[ "$(cat "$REC")" = "$before" ]'
check "a unit the panel does not list is named"  '[[ "$out" == *"look-stopped-site-com (stopped.site.com) is NOT managed"* ]]'

echo "== a blank mode field (pre-mode-selection CLI call) upgrades as fcgi, not the new http default =="
reset_sandbox
rm -rf /usr/local/psa/var/modules/look-lang
mkdir -p "$A"; chown site.com_a1:psacln "$A"
printf 'route("GET", "/", fn() => "a")\n' > "$A/index.lk"
old_unit app.site.com "$A" 9150   # fcgi-era unit: no --mode http in ExecStart
# post-install.php reads a pre-mode-selection domains.json record (no "mode" key) through
# '(string)($d["mode"] ?? "fcgi")' and passes that as this CLI field — an empty field here plays
# the same "undefined mode" case at the shell layer (enable.sh's own fallback, defense in depth).
# (look-setup only rewrites domains.json itself when called with no CLI args at all — the
# "recognise from units" scanning path — so there is no record here to check separately.)
out="$(hook app.site.com "$A/index.lk" 2 "" 9150 "" "")"; rc=$?
check "exit 0 (exit $rc)" '[ "$rc" = 0 ]'
check "the rewritten unit still runs FastCGI, not --mode http" '! grep -q -- "--mode http" "$SYS/look-app-site-com.service"'
NEEDLE_PHP="(\$d['mode'] ?? 'fcgi')"
NEEDLE_SH='MODE="${4:-fcgi}"'
check "post-install.php still defaults a missing mode field to fcgi, not the new http default" \
    'grep -qF "$NEEDLE_PHP" "$PL/plib/scripts/post-install.php"'
check "enable.sh's own CLI default (unreachable via the panel, but defense in depth) is still fcgi" \
    'grep -qF "$NEEDLE_SH" "$PL/htdocs/scripts/enable.sh"'

echo "== an upgrade with a record leaves a stopped site stopped =="
reset_sandbox
S=/var/www/vhosts/site.com/stopped.site.com; R=/var/www/vhosts/site.com/oldroot.site.com
mkdir -p "$A" "$S" "$R"
for d in "$A" "$S" "$R"; do printf 'route("GET", "/", fn() => "a")\n' > "$d/index.lk"; done
chown -R site.com_a1:psacln /var/www/vhosts/site.com
new_unit stopped.site.com "$O/lk-fcgi --port 9151 --workers 2 --script $S/index.lk"
old_unit app.site.com "$A" 9150
old_unit oldroot.site.com "$R" 9153   # a root unit from an old extension, stopped
CONF=/var/www/vhosts/system/stopped.site.com/conf; mkdir -p "$CONF"
printf 'DENY-ONLY\n' > "$CONF/vhost.conf"; printf 'DENY-ONLY\n' > "$CONF/vhost_ssl.conf"
# systemctl: stopped.site.com and oldroot.site.com were stopped in the panel (disabled)
printf '#!/bin/bash\necho "systemctl $*" >> %s\n[ "$1" = is-enabled ] && [[ "$*" == *look-stopped-site-com* || "$*" == *look-oldroot-site-com* ]] && exit 1\nexit 0\n' "$LOG" > /usr/bin/systemctl
: > "$LOG"
out="$(hook app.site.com "$A/index.lk" 2 http 9150 "" "" stopped.site.com "$S/index.lk" 2 http 9151 "" "" oldroot.site.com "$R/index.lk" 2 http 9153 "" "")"; rc=$?
echo "$out" | sed 's/^/       | /'
check "exit 0 (exit $rc)"                                   '[ "$rc" = 0 ]'
check "the running site is restarted"                        'grep -q "restart look-app-site-com" "$LOG"'
check "the stopped site is not started or enabled"           '! grep -Eq "systemctl (restart|start|enable) look-stopped-site-com" "$LOG"'
check "but its service is updated to the new LOOK"           'grep -q "releases/1.0.99-abcdef0/lk-fcgi" "$SYS/look-stopped-site-com.service"'
check "its web server rules are left as Stop wrote them"     '[ "$(cat "$CONF/vhost.conf")$(cat "$CONF/vhost_ssl.conf")" = DENY-ONLYDENY-ONLY ]'
check "the output says it was not started"                   '[[ "$out" == *"stopped.site.com: OK:look-stopped-site-com:stopped"* ]]'
check "a stopped old root unit no longer runs as root"       'grep -qx "User=site.com_a1" "$SYS/look-oldroot-site-com.service" && ! grep -Eq "systemctl (restart|start|enable) look-oldroot-site-com" "$LOG"'
# Start in the panel = enable.sh, without the keep-stopped marker
: > "$LOG"; bash "$MOD/scripts/enable.sh" stopped.site.com "$S/index.lk" 2 http 9151 "" auto >/dev/null 2>&1; sleep 1
check "Start starts the service"                             'grep -q "restart look-stopped-site-com" "$LOG"'
check "and puts the proxy rule back"                         'grep -q "ProxyPass / http://127.0.0.1:9151/" "$CONF/vhost.conf" && grep -q "ProxyPass / http://127.0.0.1:9151/" "$CONF/vhost_ssl.conf"'
check "the panel starts a site through that same script"     'grep -q "\$action === .start. || \$action === .restart." "$PL/htdocs/index.php" && ! grep -q "start)" "$PL/sbin/look-ctl"'

echo "== failures are not silent =="
reset_sandbox
rm -f "$MOD"/bin/*
out="$(hook)"; rc=$?
check "no LOOK binary at all: non-zero exit with a message" '[ "$rc" != 0 ] && [[ "$out" == *ERROR* ]]'

echo "== the hook runs the root step through Plesk's root channel =="
PI="$PL/plib/scripts/post-install.php"
check "post-install.php calls pm_ApiCli::callSbin('look-setup')" 'grep -q "callSbin('"'"'look-setup'"'"'" "$PI"'
check "post-install.php exits non-zero when setup fails"         'grep -q "exit(1)" "$PI"'
check "the package ships sbin/look-setup"                        'grep -q "sbin" "$PL/build.sh" && [ -f "$PL/sbin/look-setup" ]'

echo
if [ "$fails" = 0 ]; then echo "PASS: updating the extension updates LOOK and every service"; exit 0; fi
echo "FAIL: $fails check(s)"; exit 1
