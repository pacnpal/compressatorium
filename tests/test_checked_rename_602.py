"""The opt-in checked rename fallback for filesystems with neither an atomic
no-replace rename nor hard links (#602: rclone and sshfs mounts).

rclone's FUSE layer answers ``renameat2(RENAME_NOREPLACE)`` with EINVAL and
``link()`` with EPERM. Both are simulated here, on a local folder.
"""
from __future__ import annotations

import errno
import os

import pytest
from utils import path_utils


@pytest.fixture
def no_safe_move(monkeypatch):
    """A filesystem like an rclone mount: no no-replace rename, no hard links."""
    monkeypatch.setattr(path_utils, "_rename_noreplace", lambda *_a: False)
    monkeypatch.setattr(path_utils, "_rename_noreplace_at", lambda *_a: False)

    def no_link(*_a, **_k):
        raise OSError(errno.EPERM, "Operation not permitted")

    monkeypatch.setattr(path_utils.os, "link", no_link)


def _fallback(monkeypatch, on: bool) -> None:
    monkeypatch.setattr(path_utils.settings, "checked_rename_fallback", on, raising=False)


def _quarantine_folders(folder) -> list[str]:
    return [n for n in os.listdir(folder) if n.startswith(".compressatorium-q-")]


def test_off_by_default_the_move_is_refused_and_says_how_to_allow_it(
    tmp_path, monkeypatch, no_safe_move,
):
    _fallback(monkeypatch, False)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")

    with pytest.raises(path_utils.NoSafeMove) as raised:
        path_utils.place_without_clobbering(str(src), str(dst))

    assert raised.value.errno == errno.ENOTSUP
    assert "COMPRESSATORIUM_CHECKED_RENAME_FALLBACK" in str(raised.value)
    assert src.read_bytes() == b"checked output"
    assert not dst.exists()
    assert _quarantine_folders(tmp_path) == []


def test_on_the_file_is_renamed_into_place(tmp_path, monkeypatch, no_safe_move):
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")

    path_utils.place_without_clobbering(str(src), str(dst))

    assert dst.read_bytes() == b"checked output"
    assert not src.exists()


def test_on_a_users_file_is_still_never_moved_by_name(tmp_path, monkeypatch, no_safe_move):
    """An identity-sensitive move (an Inbox's originals, the Image rename, a
    RomM swap parking its Source) must stay bound to the file its caller
    checked, which a rename by name can't promise, so it is still refused."""
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.iso", tmp_path / "parked.iso"
    src.write_bytes(b"the user's file")

    with pytest.raises(path_utils.NoSafeMove):
        path_utils.place_without_clobbering(str(src), str(dst), identity_sensitive=True)

    assert src.read_bytes() == b"the user's file"
    assert not dst.exists()
    assert _quarantine_folders(tmp_path) == []


def test_on_an_existing_file_is_never_replaced(tmp_path, monkeypatch, no_safe_move):
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")
    dst.write_bytes(b"someone else's file")

    with pytest.raises(FileExistsError):
        path_utils.place_without_clobbering(str(src), str(dst))

    assert dst.read_bytes() == b"someone else's file"
    assert src.read_bytes() == b"checked output"


def test_on_through_folder_descriptors_as_a_staging_slot_places(
    tmp_path, monkeypatch, no_safe_move,
):
    _fallback(monkeypatch, True)
    slot, folder = tmp_path / "slot", tmp_path / "library"
    slot.mkdir()
    folder.mkdir()
    (slot / "Game.chd").write_bytes(b"checked output")
    slot_fd = os.open(slot, os.O_RDONLY | os.O_DIRECTORY)
    folder_fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
    try:
        path_utils.place_without_clobbering(
            "Game.chd", "Game.chd", src_dir_fd=slot_fd, dst_dir_fd=folder_fd,
        )
    finally:
        os.close(slot_fd)
        os.close(folder_fd)

    assert (folder / "Game.chd").read_bytes() == b"checked output"
    assert not (slot / "Game.chd").exists()


def test_on_a_folder_entry_is_renamed_too(tmp_path, monkeypatch, no_safe_move):
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game", tmp_path / "Placed"
    src.mkdir()
    (src / "track01.bin").write_bytes(b"data")

    path_utils.place_without_clobbering(str(src), str(dst))

    assert (dst / "track01.bin").read_bytes() == b"data"
    assert not src.exists()


@pytest.mark.parametrize("break_read_back", ["fails", "differs"])
def test_a_read_back_that_does_not_match_is_logged_never_raised(
    tmp_path, monkeypatch, caplog, no_safe_move, break_read_back,
):
    """Once the rename has happened, the move is done: a read back that fails
    or differs is logged, and the caller is told the file was placed, never
    that nothing moved (CodeRabbit and Codex review on #603)."""
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")
    real_rename, real_stat = os.rename, os.stat
    renamed = {"done": False}

    def rename(a, b, **kwargs):
        real_rename(a, b, **kwargs)
        renamed["done"] = True
        if break_read_back == "differs":
            dst.write_bytes(b"")

    def stat(path, *a, **k):
        if break_read_back == "fails" and renamed["done"] and str(path) == str(dst):
            raise OSError(errno.EIO, "Input/output error")
        return real_stat(path, *a, **k)

    monkeypatch.setattr(path_utils.os, "rename", rename)
    monkeypatch.setattr(path_utils.os, "stat", stat)

    path_utils.place_without_clobbering(str(src), str(dst))

    assert not src.exists()
    assert any(r.levelname == "ERROR" for r in caplog.records)


def test_on_hard_links_are_still_used_where_they_work(tmp_path, monkeypatch):
    """The fallback is only for a filesystem with neither safe move: where a
    hard link works it is still the move, never the checked rename."""
    _fallback(monkeypatch, True)
    monkeypatch.setattr(path_utils, "_rename_noreplace", lambda *_a: False)

    def no_rename(*_a, **_k):
        raise AssertionError("renamed instead of linking")

    monkeypatch.setattr(path_utils.os, "rename", no_rename)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")

    path_utils.place_without_clobbering(str(src), str(dst))

    assert dst.read_bytes() == b"checked output"
    assert not src.exists()
