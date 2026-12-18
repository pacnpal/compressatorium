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


@pytest.mark.parametrize("identity_sensitive", [False, True])
def test_off_by_default_the_move_is_refused_and_says_how_to_allow_it(
    tmp_path, monkeypatch, no_safe_move, identity_sensitive,
):
    _fallback(monkeypatch, False)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")

    with pytest.raises(path_utils.NoSafeMove) as raised:
        path_utils.place_without_clobbering(
            str(src), str(dst), identity_sensitive=identity_sensitive,
        )

    assert raised.value.errno == errno.ENOTSUP
    assert "COMPRESSATORIUM_CHECKED_RENAME_FALLBACK" in str(raised.value)
    assert src.read_bytes() == b"checked output"
    assert not dst.exists()
    assert _quarantine_folders(tmp_path) == []


@pytest.mark.parametrize("identity_sensitive", [False, True])
def test_on_the_file_is_renamed_into_place(
    tmp_path, monkeypatch, no_safe_move, identity_sensitive,
):
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")

    path_utils.place_without_clobbering(
        str(src), str(dst), identity_sensitive=identity_sensitive,
    )

    assert dst.read_bytes() == b"checked output"
    assert not src.exists()
    assert _quarantine_folders(tmp_path) == []


@pytest.mark.parametrize("identity_sensitive", [False, True])
def test_on_an_existing_file_is_never_replaced(
    tmp_path, monkeypatch, no_safe_move, identity_sensitive,
):
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")
    dst.write_bytes(b"someone else's file")

    with pytest.raises(FileExistsError):
        path_utils.place_without_clobbering(
            str(src), str(dst), identity_sensitive=identity_sensitive,
        )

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


def test_a_read_back_that_does_not_match_is_reported_as_placed(
    tmp_path, monkeypatch, no_safe_move,
):
    """The source's name is gone after the rename, so a short read back is
    answered as committed, never as a failure a caller would undo."""
    _fallback(monkeypatch, True)
    src, dst = tmp_path / "Game.chd", tmp_path / "out.chd"
    src.write_bytes(b"checked output")
    real_rename = os.rename

    def rename_then_truncate(a, b, **kwargs):
        real_rename(a, b, **kwargs)
        with open(dst, "wb"):
            pass

    monkeypatch.setattr(path_utils.os, "rename", rename_then_truncate)

    with pytest.raises(path_utils.PlacementCommitted) as raised:
        path_utils.place_without_clobbering(str(src), str(dst))

    assert "0 bytes" in str(raised.value)
    assert dst.exists()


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
