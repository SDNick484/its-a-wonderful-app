"""Checks on what ha-deploy's release mode reads from this repo (no Alpine, network or deployer needed).

deploy/app.toml is the manifest, deploy/build.sh the one list of what ships, and deploy/wonderful.initd the init
script. The real adopt, deploy and rollback run in deploy/rehearse.sh (the CI `release` job, `sh scripts/gate.sh
release`); these tests hold the offline rules of the manifest's contract (ha-deploy, docs/contract.md) and keep the
three files in step with the installer, which stays the way to install the app by hand.
"""
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

try:
    import tomllib
except ModuleNotFoundError:      # Python 3.10 (requirements-dev.txt)
    import tomli as tomllib

ROOT = Path(__file__).resolve().parent.parent
TEXT = (ROOT / "deploy" / "app.toml").read_text(encoding="utf-8")
MANIFEST = tomllib.loads(TEXT)
HEAD = (ROOT / "installer" / "setup-head.sh").read_text(encoding="utf-8")
CI = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
GATE = (ROOT / "scripts" / "gate.sh").read_text(encoding="utf-8")
REHEARSE = (ROOT / "deploy" / "rehearse.sh").read_text(encoding="utf-8")
# In the installer's payload but not in a release: reading matter, the init script (ha-deploy copies that one into
# the release from the commit itself) and COMMIT (ha-deploy writes its own).
INSTALLER_ONLY = {"README.md", ".env.example", "deploy/wonderful.initd", "COMMIT"}


def _files(top):
    return {p.relative_to(top).as_posix() for p in top.rglob("*") if p.is_file() and "__pycache__" not in p.parts}


def _release(tmp_path):
    out = tmp_path / "out"
    out.mkdir()
    subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, check=True,
                   env={"PATH": "/usr/bin:/bin", "HOME": str(tmp_path), "HADEPLOY_OUT": str(out), "HADEPLOY_SHA": "0" * 40})
    return out


def _tree(tmp_path):
    """A copy of what the installer build reads, so a test can give it a git history of its own."""
    tree = tmp_path / "tree"
    tree.mkdir()
    ignore = shutil.ignore_patterns("__pycache__")
    for name in ("installer", "deploy", "ops", "static"):
        shutil.copytree(ROOT / name, tree / name, ignore=ignore)
    (tree / "data").mkdir()
    for src in [*ROOT.glob("*.py"), ROOT / "README.md", ROOT / ".env.example", ROOT / "data/seed-movies.json", ROOT / "data/services.json"]:
        shutil.copy(src, tree / src.relative_to(ROOT))
    return tree


def _payload(tree, to):
    """Build the installer in `tree`; unpack its payload the way the installer does; the unpacked app folder."""
    r = subprocess.run(["sh", "installer/build.sh"], cwd=tree, check=True, capture_output=True, text=True)
    to.mkdir()
    subprocess.run(["sh", "-c", "sed -n '/^__PAYLOAD_BELOW__$/,$p' \"$1\" | tail -n +2 | base64 -d | tar -xzf - -C \"$2\"",
                    "sh", str(tree / "dist/setup-wonderful.sh"), str(to)], check=True)
    return to / "wonderful", r.stderr


def _git(tree, *args):
    env = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"}
    return subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.com", *args], cwd=tree,
                          check=True, capture_output=True, text=True, env=env).stdout.strip()


# --------------------------------------------------------------------------------------------- the manifest
def test_manifest_has_only_known_keys_of_the_right_type():
    known = {"schema": int, "service_user": str, "services": list, "init_scripts": dict, "apk_packages": list, "data_dirs": list,
             "snapshot_exclude": list, "build": list, "migrate": list, "cron": list, "health_timeout_s": int, "ignore_paths": list}
    assert set(MANIFEST) <= set(known), "an unknown key is an error to ha-deploy"
    assert {"schema", "service_user", "services", "init_scripts", "data_dirs", "build"} <= set(MANIFEST)
    for key, value in MANIFEST.items():
        assert type(value) is known[key], key
        if known[key] is list:
            assert all(isinstance(v, str) and v for v in value), key
    assert MANIFEST["schema"] == 1
    assert len(TEXT.encode()) <= 64 * 1024
    assert 5 <= MANIFEST["health_timeout_s"] <= 600


def test_manifest_names_the_service_its_user_and_its_init_script():
    assert MANIFEST["service_user"] == "wonderful" and MANIFEST["services"] == ["wonderful"]
    assert MANIFEST["init_scripts"] == {"wonderful": "deploy/wonderful.initd"}
    assert "\nSVC_USER=wonderful\n" in HEAD
    assert MANIFEST["build"] == ["sh", "deploy/build.sh"]
    for path in ("deploy/wonderful.initd", "deploy/build.sh"):
        assert (ROOT / path).is_file(), path


def test_manifest_snapshots_the_data_but_not_the_posters():
    assert MANIFEST["data_dirs"] == ["/var/lib/wonderful"] and "\nDATA_DIR=/var/lib/wonderful\n" in HEAD
    assert MANIFEST["snapshot_exclude"] == ["/var/lib/wonderful/posters"]


def test_manifest_needs_no_migrate_and_no_cron():
    # the app migrates its own schema when it starts (init_db at import), and both nightly jobs run as root
    assert "migrate" not in MANIFEST and "cron" not in MANIFEST
    assert re.search(r"^init_db\(\)$", (ROOT / "app.py").read_text(encoding="utf-8"), re.M)


def test_manifest_packages_are_the_ones_the_installer_installs():
    (apk,) = [line for line in HEAD.splitlines() if line.startswith("apk add ")]
    installed = [w for w in apk.split(">", 1)[0].split()[2:] if not w.startswith("--")]
    assert MANIFEST["apk_packages"] == installed
    assert all(re.fullmatch(r"[a-z0-9][a-z0-9+._-]{0,63}", p) for p in installed)


def test_manifest_ignores_only_paths_that_exist_and_that_no_release_ships(tmp_path):
    shipped = {p.name for p in _release(tmp_path).iterdir()}
    for path in MANIFEST["ignore_paths"]:
        assert os.path.normpath(path) == path and not path.startswith(("/", "..")), path
        assert (ROOT / path).exists(), path
        assert path.split("/")[0] not in shipped, path
        assert path not in ("deploy", "deploy/app.toml", "deploy/build.sh", "deploy/wonderful.initd"), path


def test_manifest_holds_nothing_host_specific():
    assert not re.search(r"\d+\.\d+\.\d+\.\d+|localhost|:\d{4}|TOKEN|SECRET|_KEY", TEXT)


# --------------------------------------------------------------------------------------------- the build
def test_release_ships_every_module_and_what_they_read(tmp_path):
    out = _release(tmp_path)
    assert {p.name for p in out.iterdir()} == {p.name for p in ROOT.glob("*.py")} | {"ops", "static", "data"}
    assert _files(out / "static") == _files(ROOT / "static") and _files(out / "ops") == _files(ROOT / "ops")
    assert _files(out / "data") == {"seed-movies.json", "services.json"}     # never a development database
    for script in (out / "ops").iterdir():
        assert script.name == "__pycache__" or os.access(script, os.X_OK), script.name


def test_release_and_installer_ship_the_same_files(tmp_path):
    # one list for both: installer/build.sh runs deploy/build.sh for its payload
    app, _ = _payload(_tree(tmp_path), tmp_path / "unpacked")
    assert _files(app) - INSTALLER_ONLY == _files(_release(tmp_path))
    assert INSTALLER_ONLY - {"COMMIT"} <= _files(app)


def test_a_new_module_reaches_both_install_paths(tmp_path):
    tree = _tree(tmp_path)
    (tree / "brandnew.py").write_text("")
    app, _ = _payload(tree, tmp_path / "unpacked")
    assert (app / "brandnew.py").is_file()
    out = tmp_path / "out"
    out.mkdir()
    subprocess.run(["sh", "deploy/build.sh"], cwd=tree, check=True, env={"PATH": "/usr/bin:/bin", "HADEPLOY_OUT": str(out)})
    assert (out / "brandnew.py").is_file()


def test_release_build_leaves_the_commit_file_to_the_deployer(tmp_path):
    out = _release(tmp_path)
    assert not (out / "COMMIT").exists() and not (out / ".ha-deploy").exists()
    assert not (out / "venv").exists()          # Alpine's own gunicorn and py3-* packages run it
    assert not [p for p in out.rglob("*") if p.is_symlink()]


def test_release_build_refuses_to_run_without_an_output_directory(tmp_path):
    r = subprocess.run(["sh", "deploy/build.sh"], cwd=ROOT, capture_output=True, text=True,
                       env={"PATH": "/usr/bin:/bin", "HOME": str(tmp_path)})
    assert r.returncode != 0 and "HADEPLOY_OUT" in r.stderr


# --------------------------------------------------------------------------------- COMMIT in the installer's payload
@pytest.mark.parametrize("origin, name", [("https://github.com/example/app.git", "example/app"),
                                          ("git@github.com:example/app", "example/app"),
                                          ("https://git.example.com/example/app", "")])
def test_installer_payload_names_its_commit(tmp_path, origin, name):
    tree = _tree(tmp_path)
    (tree / ".gitignore").write_text("dist/\n")
    _git(tree, "init", "-q")
    _git(tree, "add", "-A")
    _git(tree, "commit", "-q", "-m", "one")
    _git(tree, "remote", "add", "origin", origin)
    app, err = _payload(tree, tmp_path / "unpacked")
    assert (app / "COMMIT").read_text() == f"{_git(tree, 'rev-parse', 'HEAD')}\n{name}\n"
    assert "uncommitted" not in err
    (tree / "README.md").write_text("changed")
    _, err = _payload(tree, tmp_path / "again")
    assert "uncommitted changes" in err


def test_installer_payload_has_no_commit_outside_its_own_checkout(tmp_path):
    # an unpacked source archive, on its own and inside somebody else's checkout: neither names a commit
    tree = _tree(tmp_path)
    app, err = _payload(tree, tmp_path / "unpacked")
    assert not (app / "COMMIT").exists() and "no COMMIT" in err
    _git(tmp_path, "init", "-q")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "outer")
    app, err = _payload(tree, tmp_path / "again")
    assert not (app / "COMMIT").exists() and "no COMMIT" in err


# --------------------------------------------------------------------------------------------- both layouts
def test_init_script_runs_the_current_release_when_there_is_one(tmp_path):
    text = (ROOT / "deploy" / "wonderful.initd").read_text(encoding="utf-8")
    app = tmp_path / "wonderful"
    app.mkdir()
    script = text.replace("/opt/wonderful", str(app)) + '\necho "$command_args"\n'

    def chdir():
        out = subprocess.run(["sh", "-c", script], check=True, capture_output=True, text=True, env={"PATH": "/usr/bin:/bin"}).stdout
        return re.search(r"--chdir (\S+)", out).group(1)

    assert chdir() == str(app)
    (app / "releases").mkdir()
    (app / "current").symlink_to("releases")
    assert chdir() == f"{app}/current"


def test_nightly_refresh_runs_the_current_release_when_there_is_one(tmp_path):
    # the job in /etc/periodic outlives the files a plain install left in /opt/wonderful
    wrapper = re.search(r"cat > /etc/periodic/daily/wonderful-refresh <<'EOF'\n(.*?)\nEOF\n", HEAD, re.S).group(1)
    app, log = tmp_path / "wonderful", tmp_path / "ops.log"
    wrapper = wrapper.replace("/opt/wonderful", str(app)).replace("/var/log/ops.log", str(log))
    for where in (app, app / "releases" / "one"):
        (where / "ops").mkdir(parents=True)
        (where / "ops" / "wonderful-refresh").write_text('#!/bin/sh\necho "ran $0"\n')
        (where / "ops" / "wonderful-refresh").chmod(0o755)
    subprocess.run(["sh", "-c", wrapper], check=True)
    (app / "current").symlink_to("releases/one")
    subprocess.run(["sh", "-c", wrapper], check=True)
    assert log.read_text().splitlines() == [f"ran {app}/ops/wonderful-refresh", f"ran {app}/current/ops/wonderful-refresh"]


def test_backup_job_does_not_depend_on_the_app_directory():
    assert "/opt/wonderful" not in (ROOT / "ops" / "wonderful-backup").read_text(encoding="utf-8")


# --------------------------------------------------------------------------------------------- CI
def test_ci_has_the_release_job():
    job = CI.split("\n  release:\n", 1)[1].split("\n  test-alpine:", 1)[0]
    assert "name:" not in job.split("steps:", 1)[0], "the job's name is what the registry's checks= names: release"
    assert "timeout-minutes: 15" in job and "run: sh scripts/gate.sh release" in job
    step = GATE.split("step_release() {", 1)[1].split("\n}", 1)[0]
    assert ":/src:ro" in step and "alpine:3.24 sh /src/deploy/rehearse.sh" in step


def test_rehearsal_pins_the_deployer_and_ends_with_all_ok():
    assert re.search(r"^HA_DEPLOY_SHA=[0-9a-f]{40}$", REHEARSE, re.M)
    assert "ha-deploy manifest-check /src/deploy/app.toml" in REHEARSE
    assert REHEARSE.rstrip().endswith("printf '\\nALL OK\\n'")
