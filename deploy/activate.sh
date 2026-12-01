#!/bin/bash
# Root half of deploy-on-push: check what was staged, back up, swap it in, restart, and put the
# previous build back if the server does not answer. Says little on stdout (CI logs of a public
# repo are public); the detail goes to $LOG on this host.
set -euo pipefail
S="${SNAPZ_STAGING:-/var/lib/snapz-deploy/staging}"
LIVE="${SNAPZ_LIVE:-/opt/snapz}"
PREV="$LIVE.prev"
LOG="${SNAPZ_DEPLOY_LOG:-/var/log/snapz-deploy.log}"
HEALTH="${SNAPZ_HEALTH_URL:-http://127.0.0.1:8788/auth/info}"
UNIT="${SNAPZ_UNIT:-snapz}"
[ -r /etc/default/snapz-deploy ] && . /etc/default/snapz-deploy   # SNAPZ_DB, SNAPZ_BLOB_DIR, DEST for the backup; SNAPZ_CONFIG to migrate before the swap

exec 9>/run/snapz-deploy.lock
flock -n 9 || { echo "deploy: another one is running"; exit 75; }
exec 3>&1 >>"$LOG" 2>&1
say() { echo "$*" >&3; echo "$(date -u +%FT%TZ) $*"; }
trap 'say "deploy: FAILED at line $LINENO (detail in $LOG on the host)"' ERR

# Only what a build contains: bin/snapz, lib/*.jar, REVISION. No links, no devices, no extras.
[ -z "$(find "$S" -mindepth 1 ! -type f ! -type d -print -quit)" ]
[ -z "$(find "$S" -mindepth 1 -maxdepth 1 ! -name bin ! -name lib ! -name REVISION -print -quit)" ]
[ -z "$(find "$S/lib" -mindepth 1 ! -name '*.jar' -print -quit)" ]
[ -f "$S/bin/snapz" ] && ls "$S"/lib/snapz-*.jar >/dev/null
rev=$(head -c 64 "$S/REVISION" 2>/dev/null | tr -cd 'a-f0-9' | cut -c1-12); rev="${rev:-unknown}"
was=$(cut -c1-12 "$LIVE/REVISION" 2>/dev/null || echo unknown)
echo "$(date -u +%FT%TZ) staging $rev over $was"

up() { for _ in $(seq 1 90); do curl -s -m 2 -o /dev/null -f "$HEALTH" && return 0; sleep 1; done; return 1; }

if [ -n "${SNAPZ_BLOB_DIR:-}" ] && [ -x /usr/local/bin/snapz-backup ]; then
  SNAPZ_DB="${SNAPZ_DB:-snapz}" SNAPZ_BLOB_DIR="$SNAPZ_BLOB_DIR" DEST="$DEST" /usr/local/bin/snapz-backup | tail -1
fi

rm -rf "$LIVE.new"; cp -r "$S" "$LIVE.new"
chown -R root:root "$LIVE.new"; chmod -R u=rwX,go=rX "$LIVE.new"; chmod 755 "$LIVE.new/bin/snapz"

# Schema first, with the new build, while the old one is still serving: a migration that fails
# stops here with nothing swapped. (The server itself, under SNAPZ_DEPLOYMENT=production, applies
# none and will not start on a schema it does not match.)
if [ -n "${SNAPZ_CONFIG:-}" ]; then
  if ! (cd / && runuser -u "${SNAPZ_USER:-snapz}" -- env SNAPZ_CONFIG="$SNAPZ_CONFIG" JAVA_OPTS=-Xmx256m "$LIVE.new/bin/snapz" migrate) 2>&1 | grep -E "snapz migrate|ERROR|Exception" | tail -20 | tee /dev/stderr | grep -q "schema is at"; then
    rm -rf "$LIVE.new"
    say "deploy: $rev: migration failed, nothing changed (detail in $LOG on the host)"
    trap - ERR; exit 1
  fi
fi
rm -rf "$PREV"; mv "$LIVE" "$PREV"; mv "$LIVE.new" "$LIVE"
systemctl restart "$UNIT"
if up; then
  rm -rf "$S"
  say "deploy: $rev is live (was $was)"
else
  journalctl -u "$UNIT" --since "-3min" --no-pager | tail -60
  rm -rf "$LIVE.bad"; mv "$LIVE" "$LIVE.bad"; cp -a "$PREV" "$LIVE"
  systemctl restart "$UNIT"
  if up; then say "deploy: $rev did not come up; $was is back (detail in $LOG on the host)"
  else say "deploy: $rev did not come up and neither did $was: SERVER IS DOWN"; fi
  trap - ERR; exit 1
fi
