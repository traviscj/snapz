#!/bin/bash
# Forced command of the deploy key (see deploy/README-push-deploy.md): a tar of
# server/build/install/snapz arrives on stdin, is unpacked without privilege into a staging
# directory, and the root half (activate.sh) takes it from there. Nothing the client sends is run.
set -euo pipefail
umask 022
S="${SNAPZ_STAGING:-/var/lib/snapz-deploy/staging}"
MAX="${SNAPZ_DEPLOY_MAX_BYTES:-400000000}"
rm -rf "$S"; mkdir -p "$S"
# tar stops reading at the end-of-archive marker; the sender's padding after it has to be drained,
# or head dies of SIGPIPE writing it and (pipefail) the deploy stops here with exit 141.
head -c "$MAX" | { tar -x -C "$S" --no-same-owner --no-same-permissions; cat > /dev/null; }
exec sudo -n /usr/local/sbin/snapz-activate
