#!/bin/sh
# Build dist/setup-wonderful.sh: the installer header + this app as a base64 tarball after __PAYLOAD_BELOW__.
set -eu
cd "$(dirname "$0")/.."
STAGE=$(mktemp -d /tmp/wonderful-stage.XXXXXX 2>/dev/null || mktemp -d -t wonderful-stage.XXXXXX 2>/dev/null || mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
mkdir -p dist "$STAGE/wonderful"
# What the app needs to run comes from deploy/build.sh, which also builds ha-deploy's releases: one list for both.
HADEPLOY_OUT="$STAGE/wonderful" sh deploy/build.sh
cp README.md .env.example "$STAGE/wonderful/"
mkdir "$STAGE/wonderful/deploy"
cp deploy/wonderful.initd "$STAGE/wonderful/deploy/"   # the installer installs it as /etc/init.d/wonderful

# COMMIT: what this build is, for /healthz. Line 1 is the full commit SHA and line 2 owner/name of a GitHub origin (else
# empty), the two lines ha-deploy writes into a release. Only when this folder is itself the top of a checkout: a source
# archive unpacked inside another repository must not name that repository's commit.
if PREFIX=$(git rev-parse --show-prefix 2>/dev/null) && [ -z "$PREFIX" ] && SHA=$(git rev-parse --verify -q 'HEAD^{commit}'); then
  REPO=$(git config --get remote.origin.url | sed -n 's#^.*github\.com[:/]\([A-Za-z0-9-]*/[A-Za-z0-9._-]*\)$#\1#p' | sed 's/\.git$//')
  printf '%s\n%s\n' "$SHA" "$REPO" > "$STAGE/wonderful/COMMIT"
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "warning: this tree has uncommitted changes, and /healthz will report the commit they are based on" >&2
  fi
else
  echo "warning: not a git checkout: no COMMIT in the payload, so /healthz will not report a commit" >&2
fi

# Clean cache directories portably (avoid find -exec + which BusyBox find can reject)
find "$STAGE" \( -name __pycache__ -o -name .pytest_cache \) -exec rm -rf {} \; 2>/dev/null || true

# GNU tar options (--owner/--group) that BusyBox tar does not support
TAR_EXTRA=""
if tar --owner=0 --group=0 --help >/dev/null 2>&1; then
  TAR_EXTRA="--owner=0 --group=0"
fi

OUT=dist/setup-wonderful.sh
{
  cat installer/setup-head.sh
  echo "__PAYLOAD_BELOW__"
  # shellcheck disable=SC2086  # TAR_EXTRA is empty or two flags: it must word-split
  ( cd "$STAGE" && tar $TAR_EXTRA -czf - wonderful ) | base64
} > "$OUT"
chmod +x "$OUT"
sh -n "$OUT"
echo "Built $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
