"""bd-lane-wrapper.sh must work when only the `bd` function survives.

Some shells restore functions from a snapshot that carries `bd` but none of the
`_il_*` helpers the wrapper defines. A fresh non-interactive bash in that state
must still forward bare `bd` calls to the real binary: same arguments, stdout,
stderr and exit status. A failed query must never look like an empty queue.

Every test runs a fresh `bash --noprofile --norc` under `env -i` with an
isolated HOME and a stub `bd` first on PATH. No real bd, no live data.
"""

from __future__ import annotations

import os
import shlex
import subprocess
from pathlib import Path

import pytest

WRAPPER = Path(
    os.environ.get(
        "BD_LANE_WRAPPER",
        Path(__file__).resolve().parents[2] / "scripts" / "bd-lane-wrapper.sh",
    )
)

STUB = r"""#!/bin/sh
# Records one argument per line, then replays the configured outcome.
: > "$STUB_DIR/args"
for a in "$@"; do printf '%s\n' "$a" >> "$STUB_DIR/args"; done
[ -f "$STUB_DIR/stdout" ] && cat "$STUB_DIR/stdout"
[ -f "$STUB_DIR/stderr" ] && cat "$STUB_DIR/stderr" >&2
exit "$(cat "$STUB_DIR/rc" 2>/dev/null || echo 0)"
"""


def _bd_only_fragment(tmp: Path) -> Path:
    """Model the observed snapshot: `bd` is restored, `_il_bd_real` is not."""
    out = tmp / "bd-only.sh"
    script = f"source {shlex.quote(str(WRAPPER))} 2>/dev/null; declare -f bd"
    res = subprocess.run(
        ["env", "-i", f"HOME={tmp}", "PATH=/usr/bin:/bin", "bash", "--noprofile", "--norc", "-c", script],
        capture_output=True, text=True, check=True,
    )
    assert "_il_bd_real" not in res.stdout.split("bd ()", 1)[0]
    out.write_text(res.stdout)
    return out


@pytest.fixture()
def sandbox(tmp_path: Path):
    stub_dir = tmp_path / "stub"
    bin_dir = tmp_path / "bin"
    home = tmp_path / "home"
    for d in (stub_dir, bin_dir, home):
        d.mkdir()
    stub = bin_dir / "bd"
    stub.write_text(STUB)
    stub.chmod(0o755)
    return {"tmp": tmp_path, "stub": stub_dir, "bin": bin_dir, "home": home}


def _run(sandbox, body: str, *, fragment: Path | None, extra_env: dict | None = None):
    """Fresh bash, cleared environment, optional fragment-only function restore."""
    env = {
        "HOME": str(sandbox["home"]),
        "PATH": f"{sandbox['bin']}:/usr/bin:/bin",
        "STUB_DIR": str(sandbox["stub"]),
    }
    env.update(extra_env or {})
    if fragment is None:
        pre = f"source {shlex.quote(str(WRAPPER))}; "
    else:
        pre = f"source {shlex.quote(str(fragment))}; "
    cmd = ["env", "-i"] + [f"{k}={v}" for k, v in env.items()]
    cmd += ["bash", "--noprofile", "--norc", "-c", pre + body]
    return subprocess.run(cmd, capture_output=True, text=True, timeout=30)


def _args(sandbox) -> list[str]:
    return (sandbox["stub"] / "args").read_text().splitlines()


def _set(sandbox, *, stdout="", stderr="", rc=0):
    (sandbox["stub"] / "stdout").write_text(stdout)
    (sandbox["stub"] / "stderr").write_text(stderr)
    (sandbox["stub"] / "rc").write_text(str(rc))


QUERY = "bd list -l plan-backlog --status=open"
EXPECTED_ARGS = ["list", "-l", "plan-backlog", "--status=open"]


@pytest.fixture(params=["bd-only-snapshot", "sourced-wrapper"])
def fragment(request, sandbox):
    return _bd_only_fragment(sandbox["tmp"]) if request.param == "bd-only-snapshot" else None


def test_nonempty_list_forwards_args_and_output(sandbox, fragment):
    _set(sandbox, stdout='[{"id":"x-1"}]\n', rc=0)
    r = _run(sandbox, QUERY, fragment=fragment)
    assert (r.returncode, r.stdout, r.stderr) == (0, '[{"id":"x-1"}]\n', "")
    assert _args(sandbox) == EXPECTED_ARGS


def test_empty_list_is_a_clean_empty_success(sandbox, fragment):
    _set(sandbox, stdout="", rc=0)
    r = _run(sandbox, QUERY, fragment=fragment)
    assert (r.returncode, r.stdout, r.stderr) == (0, "", "")
    assert _args(sandbox) == EXPECTED_ARGS


def test_failed_query_is_not_an_empty_queue(sandbox, fragment):
    _set(sandbox, stdout="", stderr="bd: database unreachable\n", rc=37)
    r = _run(sandbox, QUERY, fragment=fragment)
    assert r.returncode == 37
    assert r.stdout == ""
    assert r.stderr == "bd: database unreachable\n"
    assert "command not found" not in r.stderr
    assert _args(sandbox) == EXPECTED_ARGS


def test_arguments_with_spaces_survive(sandbox, fragment):
    _set(sandbox, stdout="ok\n")
    r = _run(sandbox, "bd list --title-contains 'two words' -l 'a b'", fragment=fragment)
    assert r.returncode == 0
    assert _args(sandbox) == ["list", "--title-contains", "two words", "-l", "a b"]


def test_disabled_wrapper_forwards_unchanged(sandbox, fragment):
    _set(sandbox, stdout="d\n", rc=5)
    r = _run(sandbox, "bd create 'my title'", fragment=fragment, extra_env={"BD_LANE_DISABLE": "1"})
    assert (r.returncode, r.stdout) == (5, "d\n")
    assert _args(sandbox) == ["create", "my title"]


def test_no_arguments_forwards(sandbox, fragment):
    _set(sandbox, stdout="usage\n", rc=2)
    r = _run(sandbox, "bd", fragment=fragment)
    assert (r.returncode, r.stdout) == (2, "usage\n")
    assert _args(sandbox) == []


def test_create_without_helpers_forwards_untagged(sandbox):
    """With the snapshot's bd alone, create still reaches bd; no lane injection."""
    _set(sandbox, stdout="made\n", rc=0)
    r = _run(sandbox, "bd create 'a title' -p 2", fragment=_bd_only_fragment(sandbox["tmp"]))
    assert (r.returncode, r.stdout) == (0, "made\n")
    assert _args(sandbox) == ["create", "a title", "-p", "2"]


def test_create_with_explicit_labels_is_untouched(sandbox, fragment):
    _set(sandbox, stdout="made\n")
    r = _run(sandbox, "bd create 'a title' --labels=mine", fragment=fragment)
    assert r.returncode == 0
    assert _args(sandbox) == ["create", "a title", "--labels=mine"]


def test_create_no_lane_flag_is_stripped(sandbox, fragment):
    _set(sandbox, stdout="made\n")
    r = _run(sandbox, "bd create 'a title' --no-lane", fragment=fragment)
    assert r.returncode == 0
    assert _args(sandbox) == ["create", "a title"]


def test_create_still_gets_lane_when_wrapper_sourced(sandbox):
    """Normal sourced use: a sideband lane is applied to create."""
    sess = "sess1"
    lane_dir = sandbox["home"] / ".interband" / "interphase" / "lane"
    lane_dir.mkdir(parents=True)
    (lane_dir / f"{sess}.json").write_text('{"payload":{"lane":"mylane"}}')
    _set(sandbox, stdout="made\n")
    r = _run(sandbox, "bd create 'a title'", fragment=None, extra_env={"CLAUDE_SESSION_ID": sess})
    assert r.returncode == 0
    assert _args(sandbox) == ["create", "a title", "--labels=mylane"]


def test_create_without_helpers_still_strips_no_lane(sandbox):
    _set(sandbox, stdout="made\n")
    r = _run(sandbox, "bd create 'a title' --no-lane", fragment=_bd_only_fragment(sandbox["tmp"]))
    assert r.returncode == 0
    assert _args(sandbox) == ["create", "a title"]


@pytest.mark.parametrize("subcmd", ["create", "new"])
def test_preserves_no_lane_option_value_and_dry_run(sandbox, fragment, subcmd):
    """P1 regression: --description '--no-lane' --dry-run must not drop --no-lane or shift --dry-run."""
    r = _run(
        sandbox,
        f'bd {subcmd} "Sample task" --description "--no-lane" --dry-run',
        fragment=fragment,
    )
    assert (r.returncode, r.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "Sample task", "--description", "--no-lane", "--dry-run"]


@pytest.mark.parametrize("subcmd", ["create", "new"])
def test_preserves_short_desc_and_doubledash_no_lane(sandbox, fragment, subcmd):
    """Option values (-d '--no-lane') and positional args after -- must not be stripped."""
    r1 = _run(
        sandbox,
        f'bd {subcmd} "Sample task" -d "--no-lane" --dry-run',
        fragment=fragment,
    )
    assert (r1.returncode, r1.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "Sample task", "-d", "--no-lane", "--dry-run"]

    r2 = _run(
        sandbox,
        f'bd {subcmd} --dry-run -- "--no-lane"',
        fragment=fragment,
    )
    assert (r2.returncode, r2.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "--dry-run", "--", "--no-lane"]


@pytest.mark.parametrize("subcmd", ["create", "new"])
def test_strips_real_no_lane_after_boolean_flag(sandbox, fragment, subcmd):
    """A genuine --no-lane flag following a boolean flag (--dry-run) is still stripped."""
    r = _run(
        sandbox,
        f'bd {subcmd} "Sample task" --dry-run --no-lane',
        fragment=fragment,
    )
    assert (r.returncode, r.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "Sample task", "--dry-run"]


def test_partial_helper_restoration_no_missing_fn_diagnostic(sandbox):
    """P3 regression: missing _il_bd_classify_haiku while other helpers exist must not emit command not found."""
    r = _run(
        sandbox,
        'unset -f _il_bd_classify_haiku; bd create "Partial helper task" --dry-run',
        fragment=None,
    )
    assert r.returncode == 0, f"stderr={r.stderr}"
    assert "command not found" not in r.stderr
    assert _args(sandbox) == ["create", "Partial helper task", "--dry-run"]


@pytest.mark.parametrize("subcmd", ["create", "new"])
@pytest.mark.parametrize("cluster", ["-qd", "-vd", "-qvd", "-hd"])
def test_preserves_clustered_short_flag_no_lane_and_dry_run(sandbox, fragment, subcmd, cluster):
    """R2 P1 regression: clustered short flags ending in value flag (-qd, -vd) must preserve '--no-lane' value and '--dry-run'."""
    r = _run(
        sandbox,
        f'bd {subcmd} "Sample task" {cluster} "--no-lane" --dry-run',
        fragment=fragment,
    )
    assert (r.returncode, r.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "Sample task", cluster, "--no-lane", "--dry-run"]


@pytest.mark.parametrize("subcmd", ["create", "new"])
def test_clustered_boolean_and_attached_short_flags_strip_real_no_lane(sandbox, fragment, subcmd):
    """Pure boolean clusters (-qv) and attached-value clusters (-qdfoo) must still strip a genuine following --no-lane."""
    r1 = _run(sandbox, f'bd {subcmd} "Sample task" -qv --no-lane --dry-run', fragment=fragment)
    assert (r1.returncode, r1.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "Sample task", "-qv", "--dry-run"]

    r2 = _run(sandbox, f'bd {subcmd} "Sample task" -qdfoo --no-lane --dry-run', fragment=fragment)
    assert (r2.returncode, r2.stderr) == (0, "")
    assert _args(sandbox) == [subcmd, "Sample task", "-qdfoo", "--dry-run"]


def test_transitive_helper_unset_no_missing_fn_diagnostic(sandbox):
    """R2 P3 regression: unsetting transitive _il_lane_tmux_session_name must fall back cleanly without command not found."""
    r = _run(
        sandbox,
        'unset -f _il_lane_tmux_session_name; bd create "Transitive helper task" --dry-run',
        fragment=None,
    )
    assert r.returncode == 0, f"stderr={r.stderr}"
    assert "command not found" not in r.stderr
    assert _args(sandbox) == ["create", "Transitive helper task", "--dry-run"]


def test_sourced_attached_l_flag_skips_lane_and_doubledash_keeps_labels_flag(sandbox):
    """R2 P3 regression: attached -lmanual skips auto-lane; injected --labels precedes --."""
    sideband_dir = sandbox["home"] / ".interband" / "interphase" / "lane"
    sideband_dir.mkdir(parents=True)
    (sideband_dir / "sess-r3.json").write_text('{"payload":{"lane":"ux"}}\n')
    _set(sandbox, stdout="made\n")
    env = {"CLAUDE_SESSION_ID": "sess-r3"}

    r1 = _run(sandbox, 'bd create "Manual" -lmanual --dry-run', fragment=None, extra_env=env)
    assert (r1.returncode, r1.stderr) == (0, "")
    assert _args(sandbox) == ["create", "Manual", "-lmanual", "--dry-run"]

    r2 = _run(sandbox, 'bd create --dry-run -- "Title after dd"', fragment=None, extra_env=env)
    assert r2.returncode == 0, f"stderr={r2.stderr}"
    assert "command not found" not in r2.stderr
    assert _args(sandbox) == ["create", "--dry-run", "--labels=ux", "--", "Title after dd"]
