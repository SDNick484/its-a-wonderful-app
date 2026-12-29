#!/bin/sh
# Copy everything the app needs to run into $HADEPLOY_OUT. This is the one list of what ships:
# ha-deploy's release mode runs it (deploy/app.toml names it as `build`), and installer/build.sh
# runs it for the installer's payload, so a new file cannot reach one install path and miss the other.
#
# ha-deploy runs it as an unprivileged build user, in a read-only export of the commit, with only
# PATH, HOME, HADEPLOY_OUT, and HADEPLOY_SHA set, and installs the result as
# /opt/wonderful/releases/<sha> with a COMMIT file (what /healthz reports). This script must not
# write COMMIT itself.
#
# There is no venv: the service runs Alpine's gunicorn and py3-* packages (apk_packages in
# deploy/app.toml), so a release is the app's own files and nothing else. The modules are a glob,
# so a new one ships by itself. ops/ goes whole: seed-movies and prepare-theme are run by hand from
# the release, and the installer's nightly wrapper runs wonderful-refresh from it. From data/ only
# the two tracked files go: a development tree keeps its database there.
set -eu
: "${HADEPLOY_OUT:?run by ha-deploy or installer/build.sh, or set HADEPLOY_OUT to an empty directory}"
cd "$(dirname "$0")/.."
cp -R ./*.py ops static "$HADEPLOY_OUT/"
mkdir "$HADEPLOY_OUT/data"
cp data/seed-movies.json data/services.json "$HADEPLOY_OUT/data/"
