"""chdman command building."""
import pytest

from services.chdman import chdman_service


def test_createraw_passes_a_unit_size() -> None:
    """#326: chdman refuses createraw without --unitsize."""
    cmd = chdman_service._build_command("createraw", "/d/disk.img", "/d/disk.chd")
    assert cmd[cmd.index("-us") + 1] == "512"


def test_createraw_unit_size_survives_compression() -> None:
    cmd = chdman_service._build_command(
        "createraw", "/d/disk.img", "/d/disk.chd", compression="zstd",
    )
    assert "-us" in cmd and ["-c", "zstd"] == cmd[cmd.index("createraw") + 1:][:2]


def test_other_modes_have_no_unit_size() -> None:
    assert "-us" not in chdman_service._build_command("createhd", "/d/a.img", "/d/a.chd")


@pytest.mark.parametrize("compression", [None, ""])
def test_createdvd_default_omits_flac_and_matches_compatibility_picker(compression) -> None:
    from services import compat_presets

    cmd = chdman_service._build_command(
        "createdvd", "/d/disk.iso", "/d/disk.chd", compression=compression,
    )
    assert cmd[cmd.index("-hs") + 1] == "2048"
    assert cmd.count("-c") == 1
    selected = cmd[cmd.index("-c") + 1]
    assert selected == "lzma,zlib,huff"
    assert selected.split(",") == compat_presets.served_presets()["implicit_codecs"]["createdvd"]


@pytest.mark.parametrize("compression", ["none", "zlib", "lzma,zlib,huff,flac"])
def test_createdvd_preserves_explicit_codec_selection(compression) -> None:
    cmd = chdman_service._build_command(
        "createdvd", "/d/disk.iso", "/d/disk.chd", compression=compression,
    )
    assert cmd.count("-c") == 1
    assert cmd[cmd.index("-c") + 1] == compression
    assert cmd[cmd.index("-hs") + 1] == "2048"


@pytest.mark.parametrize("mode", ["createcd", "createhd", "createraw", "createld", "copy", "extractdvd"])
def test_other_modes_keep_native_default_compression(mode) -> None:
    assert "-c" not in chdman_service._build_command(mode, "/d/source", "/d/target")
