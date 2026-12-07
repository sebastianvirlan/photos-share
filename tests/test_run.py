import sys

import pytest

from photos_share import run


def test_runs_a_tool_by_its_command_name(monkeypatch, capsys):
    seen = {}
    monkeypatch.setattr("photos_share.dedupe.main", lambda: seen.setdefault("argv", list(sys.argv)))
    assert run.main(["photos-dedupe", "--help-me"]) == 0
    assert seen["argv"] == ["photos-dedupe", "--help-me"]


@pytest.mark.parametrize("argv", [[], ["photos-nothing"]])
def test_unknown_tool(argv, capsys):
    assert run.main(argv) == 2
    assert "photos-dedupe" in capsys.readouterr().err
