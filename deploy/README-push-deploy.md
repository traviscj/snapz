# Deploy on push

`ci.yml` has a `deploy` job: on a push to `main`, after the tests pass, it builds
`server/build/install/snapz`, and pipes a tar of it over ssh to the server. It is skipped when the
push did not touch `server/` (an iOS- or scripts-only push restarts nothing). Workers that run
`scripts/` elsewhere are not deployed by this.

On the server the key is a forced command, so it cannot open a shell or name a command:

| piece | where | does |
|---|---|---|
| `deploy/receive.sh` | `/usr/local/bin/snapz-deploy-receive`, forced command of user `snapz-deploy` | unpacks stdin into a staging directory, unprivileged |
| `deploy/activate.sh` | `/usr/local/sbin/snapz-activate`, the one thing `snapz-deploy` may `sudo` | checks the staged tree is only `bin/snapz`, `lib/*.jar`, `REVISION` (no links); backs up; swaps it into `/opt/snapz` (old build to `/opt/snapz.prev`); restarts; waits for `/auth/info`; puts the old build back if it does not answer |

What CI prints is one line (`deploy: <rev> is live`); the detail is in `/var/log/snapz-deploy.log`
on the server, because the logs of a public repository are public. `/opt/snapz/REVISION` is the
commit that is running.

With `SNAPZ_CONFIG` set in `/etc/default/snapz-deploy`, migrations are applied by the new build
(`snapz migrate`) before the swap, while the old build is still serving: one that fails stops the
deploy with nothing changed. Run the service with `Environment=SNAPZ_DEPLOYMENT=production` and it
applies none itself and refuses to start on a schema it does not match. Without either, migrations
run when the server starts, as on a laptop. A rollback restores the previous build, not the schema:
a push whose migration the old build cannot live with needs the nightly/pre-deploy dump.

## Setting it up

Server (root):

    useradd --system --create-home --home-dir /var/lib/snapz-deploy --shell /bin/sh snapz-deploy
    install -m 755 deploy/receive.sh  /usr/local/bin/snapz-deploy-receive
    install -m 755 deploy/activate.sh /usr/local/sbin/snapz-activate
    echo 'snapz-deploy ALL=(root) NOPASSWD: /usr/local/sbin/snapz-activate ""' > /etc/sudoers.d/snapz-deploy
    # ~snapz-deploy/.ssh/authorized_keys:
    #   command="/usr/local/bin/snapz-deploy-receive",restrict ssh-ed25519 AAAA…
    # /etc/default/snapz-deploy (optional, for the pre-deploy backup): SNAPZ_DB, SNAPZ_BLOB_DIR, DEST

GitHub: repository variable `DEPLOY_ENABLED=true`; environment `production`, deployment branches
limited to `main`, with secrets `DEPLOY_TARGET` (`snapz-deploy@host`), `DEPLOY_SSH_KEY` (the
private key) and `DEPLOY_KNOWN_HOSTS` (the host's `ssh-keyscan` line).

To stop deploying: set `DEPLOY_ENABLED` to anything else, or remove the key on the server.
