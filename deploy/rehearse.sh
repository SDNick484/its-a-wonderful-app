#!/bin/sh
# CI: rehearse ha-deploy's release mode against this repo, with the real deployer, in a
# throwaway Alpine container of the deploy host's release.
#
#   sh scripts/gate.sh release        (needs Docker and the network; the CI `release` job runs it)
#
# That mounts a plain clone of HEAD at /src, read-only, in alpine:3.24. This script installs
# ha-deploy (pinned below), then:
#   0. builds the one-file installer and runs it (the plain install), puts a marker in the settings
#      and in the data, and runs the installer again (an upgrade by hand); /healthz reports the
#      commit under test (A), and the two root cron jobs run
#   1. adopts the running install into release mode at A: the build runs unprivileged, the service
#      restarts from /opt/wonderful/current, and the markers survive; then, as on the host, runs
#      the installer once, which moves the nightly refresh to current and touches nothing else
#   2. deploys a second commit (B) and sees /healthz report B
#   3. deploys a commit that cannot start (C) and sees the deployer put B back by itself
#   4. removes what the plain install left in /opt/wonderful and checks that a restart still serves
#      B, and that the cron jobs and the by-hand ops scripts still run; then runs the installer
#      again and checks it left the releases and the service alone
# Prints "ALL OK" last. It tests the commit that is checked out (HEAD), not uncommitted changes.
# What it cannot show: OpenRC as PID 1, the real network, and the real settings and data.
set -eu

# The ha-deploy commit this was written against. Bump it with the contract.
HA_DEPLOY_REPO=https://github.com/SDNick484/ha-deploy
HA_DEPLOY_SHA=0937d9738b5f4f50d03361e2a17309cc462715c3

ID=wonderful
SERVICE=wonderful
SVC_USER=wonderful
REPO=SDNick484/its-a-wonderful-app
DEST=/opt/wonderful
CONF=/etc/conf.d/wonderful
DATA=/var/lib/wonderful
HEALTH=http://127.0.0.1:8772/healthz
CHECKOUT=/srv/apps/its-a-wonderful-app
ORIGIN=/srv/origin/its-a-wonderful-app.git
WORK=/srv/origin/work
STATE=/var/lib/ha-deploy-status/$ID.json
APP_LOG=/var/log/wonderful.log
OPS_LOG=/var/log/ops.log
BACKUP_JOB=/etc/periodic/daily/wonderful-backup
REFRESH_JOB=/etc/periodic/daily/wonderful-refresh

step() { printf '\n==== %s\n' "$*"; }
dump() {
	# shellcheck disable=SC2012  # newest two by mtime; the deployer names these logs
	for f in $(ls -t /var/log/ha-deploy/$ID/*.log 2>/dev/null | head -n 2); do
		printf '\n---- %s\n' "$f"; tail -n 60 "$f"
	done
	for f in $APP_LOG $OPS_LOG; do
		[ -f "$f" ] && { printf '\n---- %s\n' "$f"; tail -n 30 "$f"; }
	done
	[ -f "$STATE" ] && { printf '\n---- %s\n' "$STATE"; cat "$STATE"; }
	return 0
}
fail() {
	printf '\nFAIL: %s\n' "$*" >&2
	echo "::error title=Release rehearsal failed::$*"
	dump
	exit 1
}
ok() { printf 'ok: %s\n' "$*"; }
as_deploy() { su -s /bin/sh deploy -c "cd / && $*"; }
git_deploy() { as_deploy "git -c user.name=Rehearsal -c user.email=rehearsal@example.com $*"; }
health() { curl -s -m 5 "$HEALTH" 2>/dev/null || true; }
health_commit() { health | python3 -c 'import json, sys; print(json.load(sys.stdin).get("commit") or "")' 2>/dev/null || true; }
wait_commit() {
	for _ in $(seq 100); do [ "$(health_commit)" = "$1" ] && return 0; sleep 0.2; done
	return 1
}
state() { python3 -c 'import json, sys; print(eval(sys.argv[2], {"s": json.load(open(sys.argv[1]))}))' "$STATE" "$1"; }
# The app runs on the system gunicorn and Python, with no venv, so the interpreter path is the
# same for the plain install and for every release. What tells them apart is where gunicorn runs:
# its --chdir argument, and the directory that resolved to when it started.
# The pid of gunicorn's master, from /proc: busybox ps cuts long command lines short. The
# supervisor's own command line also holds gunicorn's arguments, so match the interpreter.
server_pid() {
	for d in /proc/[0-9]*; do
		if tr '\0' ' ' <"$d/cmdline" 2>/dev/null | grep -q '^[^ ]*python[^ ]* .*gunicorn.* app:app'; then
			echo "${d#/proc/}"
			return 0
		fi
	done
	return 0
}
server_chdir() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	tr '\0' '\n' <"/proc/$pid/cmdline" | sed -n '/^--chdir$/{n;p;q;}'
}
# Read as the service user: without CAP_SYS_PTRACE, root may not read another user's /proc/<pid>/cwd.
server_cwd() {
	pid=$(server_pid)
	[ -n "$pid" ] || return 0
	su-exec $SVC_USER readlink "/proc/$pid/cwd" 2>/dev/null || true
}
runs_from() { [ "$(server_chdir)" = "$1" ] && [ "$(server_cwd)" = "$2" ]; }   # runs_from CHDIR CWD
where() { echo "--chdir '$(server_chdir)' in '$(server_cwd)'"; }
markers() {
	grep -q '^# rehearsal marker$' $CONF || fail "$1 lost the marker in $CONF"
	[ "$(cat $DATA/marker)" = marker ] || fail "$1 lost the marker in $DATA"
	[ "$(cat $DATA/posters/marker)" = marker ] || fail "$1 lost the marker in $DATA/posters"
}
# Both nightly jobs run as root, so they are not in the manifest: they are what the installer
# wrote, and nothing the deployer does may remove or change them.
cron_jobs() {
	cmp -s $BACKUP_JOB /src/ops/wonderful-backup || fail "$1 removed or changed $BACKUP_JOB"
	cmp -s $REFRESH_JOB "$2" || fail "$1 removed or changed $REFRESH_JOB"
	[ -x $BACKUP_JOB ] && [ -x $REFRESH_JOB ] || fail "$1 left a nightly job not executable"
}
# Run both once, as cron would, and check what they did. There is no TMDB token, no Matinee key, and
# no movie, so the refresh asks nobody anything: what it shows is that it finds the code and the data.
run_jobs() {
	: >$OPS_LOG
	rm -rf /var/backups/wonderful
	$BACKUP_JOB || fail "wonderful-backup failed $1"
	ls /var/backups/wonderful/*/wonderful.db.gz >/dev/null 2>&1 || fail "wonderful-backup wrote no copy $1"
	$REFRESH_JOB || fail "wonderful-refresh failed $1"
	grep -q 'wonderful-refresh: refreshed providers for 0 (0 failed)' $OPS_LOG || fail "wonderful-refresh did not log its summary $1"
	if grep -Eq 'not found|Traceback|No such file' $OPS_LOG; then fail "wonderful-refresh could not run $1"; fi
	[ "$(stat -c %U $DATA/wonderful.db)" = $SVC_USER ] || fail "the database belongs to $(stat -c %U $DATA/wonderful.db) $1"
	[ -n "$(health_commit)" ] || fail "the app stopped answering after the nightly jobs ran $1"
}
# What is in /opt/wonderful, as one line: "current releases " once the plain install's files are gone.
dest_holds() { find $DEST -mindepth 1 -maxdepth 1 | sed "s#^$DEST/##" | sort | tr '\n' ' '; }
# Everything about the releases that the installer must not change.
releases_print() {
	readlink $DEST/current
	find $DEST/releases -exec stat -c '%n %F %s %Y %a %U:%G' {} + | sort
}
# The installer on an adopted host: it may add settings and write the two nightly jobs, nothing else.
installer_leaves_release_alone() {   # installer_leaves_release_alone WHEN
	before=$(releases_print) pid=$(server_pid) held=$(dest_holds)
	sh /tmp/app/dist/setup-wonderful.sh >/tmp/setup.log 2>&1 || { cat /tmp/setup.log; fail "the installer failed $1"; }
	grep -q 'deployed by ha-deploy' /tmp/setup.log || { cat /tmp/setup.log; fail "the installer did not say the app is deployed by ha-deploy"; }
	[ "$(releases_print)" = "$before" ] || fail "the installer, $1, changed $DEST/releases or $DEST/current"
	[ "$(dest_holds)" = "$held" ] || fail "the installer, $1, unpacked into $DEST: $(dest_holds)"
	[ ! -e $DEST.new ] && [ ! -e $DEST.old ] || fail "the installer, $1, left $DEST.new or $DEST.old"
	cmp -s /etc/init.d/$SERVICE $DEST/current/deploy/wonderful.initd || fail "the installer, $1, replaced the init script"
	[ "$(server_pid)" = "$pid" ] || fail "the installer, $1, restarted the service"
	cron_jobs "the installer, $1," /tmp/refresh-job
	markers "the installer, $1,"
}

step "What the host already has: OpenRC, git, curl"
apk add --no-cache openrc git curl su-exec python3 >/dev/null
# OpenRC in a container: it needs to believe it has booted, and that the network (which the
# service `need`s) is provided by the host
printf 'rc_sys="docker"\nrc_provide="loopback net"\n' >>/etc/rc.conf
mkdir -p /run/openrc /etc/logrotate.d && touch /run/openrc/softlevel

step "ha-deploy at ${HA_DEPLOY_SHA%"${HA_DEPLOY_SHA#???????}"}"
mkdir -p /usr/local/src
git clone -q "$HA_DEPLOY_REPO" /usr/local/src/ha-deploy
git -C /usr/local/src/ha-deploy -c advice.detachedHead=false checkout -q "$HA_DEPLOY_SHA"
sh /usr/local/src/ha-deploy/install.sh >/tmp/ha-deploy-install.log 2>&1 || { cat /tmp/ha-deploy-install.log; fail "ha-deploy's install.sh failed"; }
ha-deploy manifest-check /src/deploy/app.toml || fail "deploy/app.toml is not a valid manifest"

step "The repo: A is the commit under test, B is a good change, C cannot start"
A=$(git -c safe.directory=/src -C /src rev-parse HEAD)
install -d -o deploy -g deploy /srv/origin /srv/apps
git -c safe.directory='*' clone -q --bare file:///src "$ORIGIN"
chown -R deploy:deploy "$ORIGIN"
git_deploy "clone -q $ORIGIN $WORK"
git_deploy "-C $WORK checkout -q -B main $A"
as_deploy "echo '# rehearsal: release B' >>$WORK/app.py"
git_deploy "-C $WORK commit -q -am B"
B=$(as_deploy "git -C $WORK rev-parse HEAD")
as_deploy "echo 'raise SystemExit(\"rehearsal: release C cannot start\")' >$WORK/app.py"
git_deploy "-C $WORK commit -q -am C"
C=$(as_deploy "git -C $WORK rev-parse HEAD")
git_deploy "-C $WORK push -q -f $ORIGIN $A:refs/heads/main"
git_deploy "clone -q -b main $ORIGIN $CHECKOUT"
# ha-deploy's root helper fetches the pinned repository from GitHub itself. Root's own git
# configuration, which deploy cannot write, serves that URL from the local bare repository.
git config --system "url.file://$ORIGIN.insteadOf" "https://github.com/$REPO.git"
git config --system --add safe.directory "$ORIGIN"
echo "A=$A B=$B C=$C"

step "0. the plain install (dist/setup-wonderful.sh), running, with a marker in the settings and in the data"
cp -R /src /tmp/app   # the installer is built into dist/, and /src is read-only
git -C /tmp/app remote set-url origin "https://github.com/$REPO.git"   # COMMIT names the repository
sh /tmp/app/installer/build.sh >/dev/null
sh /tmp/app/dist/setup-wonderful.sh >/tmp/setup-0.log 2>&1 || { cat /tmp/setup-0.log; fail "the installer failed"; }
echo '# rehearsal marker' >>$CONF
su-exec $SVC_USER sh -c "echo marker >$DATA/marker && echo marker >$DATA/posters/marker"
wait_commit "$A" || fail "the plain install does not report A on $HEALTH ('$(health)')"
[ "$(cat $DEST/COMMIT)" = "$(printf '%s\n%s' "$A" "$REPO")" ] || fail "$DEST/COMMIT is '$(cat $DEST/COMMIT)'"
sh /tmp/app/dist/setup-wonderful.sh >/tmp/setup-0b.log 2>&1 || { cat /tmp/setup-0b.log; fail "the installer failed over an existing install"; }
markers "the installer, over an existing install,"
wait_commit "$A" || fail "after an upgrade by hand health says '$(health)', expected A"
runs_from $DEST $DEST || fail "the plain install runs gunicorn with $(where)"
[ "$(stat -c '%U:%G %a' $DEST)" = "root:root 755" ] || fail "$DEST is $(stat -c '%U:%G %a' $DEST), expected root:root 755"
cmp -s /etc/init.d/$SERVICE /src/deploy/wonderful.initd || fail "/etc/init.d/$SERVICE is not deploy/wonderful.initd"
cp $REFRESH_JOB /tmp/refresh-job
cron_jobs "the installer" /tmp/refresh-job
run_jobs "after the plain install"
rc-service $SERVICE stop >/dev/null
from=$(cut -d' ' -f1 /proc/uptime)
rc-service $SERVICE start >/dev/null
wait_commit "$A" || fail "after a stop and a start health says '$(health)', expected A"
echo "cold start: $(awk -v from="$from" '{ printf "%.1f", $1 - from }' /proc/uptime) s until /healthz answered (health_timeout_s in deploy/app.toml)"
# A host that was installed before this change has the installer's older init script and refresh
# wrapper, which name /opt/wonderful itself: adoption has to replace the first, the installer the second.
# shellcheck disable=SC2016  # the init script's own variable, not this shell's
sed -i 's#${wonderful_dir}#/opt/wonderful#' /etc/init.d/$SERVICE
grep -q -- '--chdir /opt/wonderful --access' /etc/init.d/$SERVICE || fail "could not write the older init script"
printf '#!/bin/sh\n/opt/wonderful/ops/wonderful-refresh >> /var/log/ops.log 2>&1 || true\n' >$REFRESH_JOB
cp $REFRESH_JOB /tmp/refresh-job-old
ok "the installer's service runs from $DEST and reports A, an upgrade by hand keeps the markers, and the nightly jobs run"

step "1. adopt at A, over the running plain install"
cat >/etc/ha-deploy/projects.conf <<REG
$ID name="Wonderful" mode=release repo=$REPO src=$CHECKOUT dest=$DEST service=$SERVICE user=$SVC_USER health=$HEALTH checks="release"
REG
/opt/ha-deploy/bin/ha-deploy-root sync-doas
as_deploy "ha-deploy manifest-check $CHECKOUT/deploy/app.toml --project $ID" || fail "deploy/app.toml is outside the registry pins"
# no --sha: the plain install reports its own commit
as_deploy "ha-deploy adopt $ID" || fail "adopt failed"
wait_commit "$A" || fail "health says '$(health)' after adopt, expected A"
[ "$(health)" = "$(printf '{"commit":"%s","status":"ok"}' "$A")" ] || fail "/healthz says more than status and commit: $(health)"
[ "$(readlink -f $DEST/current)" = "$DEST/releases/$A" ] || fail "current points at $(readlink -f $DEST/current)"
runs_from $DEST/current "$DEST/releases/$A" || fail "after adopt gunicorn runs with $(where)"
[ "$(state 's["result"]')" = adopted ] || fail "state file result is $(state 's["result"]')"
[ "$(id -u deploy-build-$ID)" != 0 ] || fail "there is no unprivileged build user deploy-build-$ID"
markers adopt
cron_jobs adopt /tmp/refresh-job-old
cmp -s /etc/init.d/$SERVICE /src/deploy/wonderful.initd || fail "adopt did not install the release's init script"
installer_leaves_release_alone "right after adoption"
run_jobs "after the adoption"
ok "adopted: the service runs releases/A, health reports A, and the markers survive"

step "2. deploy B"
git_deploy "-C $WORK push -q $ORIGIN $B:refs/heads/main"
as_deploy "ha-deploy run $ID deploy" >/dev/null || fail "deploy of B failed"
wait_commit "$B" || fail "health says '$(health)', expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after B gunicorn runs with $(where)"
[ "$(state '(s["result"], s["running"], s["previous"])')" = "('deployed', '$B', '$A')" ] || fail "state file after B: $(state 's')"
loose=$(find $DEST/releases $DEST/current ! -type l \( ! -user root -o -perm -0020 -o -perm -0002 \) | head -n 5)
[ -z "$loose" ] || fail "not root-owned, or writable by others, in a release: $loose"
markers "the deploy of B"
cron_jobs "the deploy of B" /tmp/refresh-job
ok "deployed B: health reports B from releases/B"

step "3. deploy C, which cannot start: the deployer must put B back"
git_deploy "-C $WORK push -q $ORIGIN $C:refs/heads/main"
if as_deploy "ha-deploy run $ID deploy" >/dev/null; then fail "deploy of C reported success"; fi
wait_commit "$B" || fail "health says '$(health)' after the rollback, expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after the rollback gunicorn runs with $(where)"
[ "$(state '(s["result"], s["failed_step"])')" = "('rolled_back', 'verify')" ] || fail "state file after C: $(state 's')"
[ "$(state '"'"$C"'" in s["bad"]')" = True ] || fail "C is not on the state file's bad list"
grep -q 'release C cannot start' $APP_LOG || fail "$APP_LOG does not say why C did not start"
markers "the rollback"
cron_jobs "the rollback" /tmp/refresh-job
ok "C was rolled back: health reports B, C is marked bad, and the markers survive"

step "4. without what the plain install left in $DEST: a restart, the nightly jobs, the ops scripts, and the installer again"
find $DEST -mindepth 1 -maxdepth 1 ! -name releases ! -name current -exec rm -rf {} +
[ "$(dest_holds)" = "current releases " ] || fail "$DEST holds: $(dest_holds)"
rc-service $SERVICE restart >/dev/null
wait_commit "$B" || fail "after a restart health says '$(health)', expected B"
runs_from $DEST/current "$DEST/releases/$B" || fail "after a restart gunicorn runs with $(where)"
run_jobs "without the leftovers"
$DEST/current/ops/seed-movies --dry-run | grep -q '^would add 0, skipped [1-9]' || fail "seed-movies does not run from current"
$DEST/current/ops/prepare-theme --help | grep -q 'fireplace, sleigh, toystore, tree' || fail "prepare-theme does not run from current"
ok "the service, the nightly jobs, and the ops scripts need only $DEST/current"
installer_leaves_release_alone "on an adopted host"
wait_commit "$B" || fail "after the installer health says '$(health)', expected B"
run_jobs "after the installer ran on the adopted host"
ok "the installer left the releases, the init script, and the running service alone"

rc-service $SERVICE stop >/dev/null
printf '\nALL OK\n'
