#!/usr/bin/env python3
"""Builds a Win32 .res file (icon group, application manifest, version info) for the launcher.

Mono's mcs can embed a .res with -win32res but cannot generate one, so this writes the
format directly. Usage: make_res.py <app.ico> <app.manifest> <version> <out.res>
"""
import struct
import sys

RT_ICON, RT_GROUP_ICON, RT_VERSION, RT_MANIFEST = 3, 14, 16, 24
LANG_EN_US = 0x0409


def pad4(b: bytes) -> bytes:
    return b + b"\0" * ((4 - len(b) % 4) % 4)


def res_entry(rtype: int, rid: int, data: bytes, flags: int = 0x1030, lang: int = LANG_EN_US) -> bytes:
    # Header: DataSize, HeaderSize, TYPE (ordinal), NAME (ordinal), DataVersion, MemoryFlags, LanguageId, Version, Characteristics
    names = struct.pack("<HHHH", 0xFFFF, rtype, 0xFFFF, rid)
    tail = struct.pack("<IHHII", 0, flags, lang, 0, 0)
    header_size = 8 + len(names) + len(tail)
    header = struct.pack("<II", len(data), header_size) + names + tail
    return pad4(header + data)


def read_ico(path: str):
    raw = open(path, "rb").read()
    _, kind, count = struct.unpack_from("<HHH", raw, 0)
    assert kind == 1, "not an .ico file"
    images = []
    for i in range(count):
        w, h, colors, _, planes, bpp, size, offset = struct.unpack_from("<BBBBHHII", raw, 6 + 16 * i)
        images.append((w, h, colors, planes, bpp, raw[offset:offset + size]))
    return images


def utf16z(s: str) -> bytes:
    return (s + "\0").encode("utf-16-le")


def ver_block(key: str, value: bytes = b"", value_len: int = 0, is_text: bool = False, children=()) -> bytes:
    """One VS_VERSIONINFO-style node: wLength, wValueLength, wType, szKey, padding, Value, padding, Children."""
    body = utf16z(key)
    head_len = 6 + len(body)
    blob = struct.pack("<HHH", 0, value_len, 1 if is_text else 0) + body
    blob = pad4(blob) if value else blob
    blob += value
    for child in children:
        blob = pad4(blob) + child
    return struct.pack("<H", len(blob)) + blob[2:]


def version_info(version: str) -> bytes:
    parts = [int(x) for x in (version.split(".") + ["0", "0", "0", "0"])[:4]]
    ms = (parts[0] << 16) | parts[1]
    ls = (parts[2] << 16) | parts[3]
    fixed = struct.pack("<13I", 0xFEEF04BD, 0x00010000, ms, ls, ms, ls, 0x3F, 0, 0x00040004, 1, 0, 0, 0)
    strings = {
        "CompanyName": "Xbox One HDD Tool contributors",
        "FileDescription": "Xbox One HDD Tool",
        "FileVersion": version,
        "InternalName": "XboxHddTool",
        "LegalCopyright": "Open source. Based on community scripts by Juvenal, Ludvik Jerabek, XFiX and A1DR1K.",
        "OriginalFilename": "XboxHddTool.exe",
        "ProductName": "Xbox One HDD Tool",
        "ProductVersion": version,
        "Comments": "Upgrade, build and repair Xbox One internal hard drives. Not affiliated with Microsoft.",
    }
    string_nodes = [ver_block(k, utf16z(v), len(v) + 1, True) for k, v in strings.items()]
    table = ver_block("040904B0", is_text=True, children=string_nodes)
    sfi = ver_block("StringFileInfo", is_text=True, children=[table])
    var = ver_block("Translation", struct.pack("<HH", 0x0409, 0x04B0), 4, False)
    vfi = ver_block("VarFileInfo", is_text=True, children=[var])
    return ver_block("VS_VERSION_INFO", fixed, len(fixed), False, children=[sfi, vfi])


def main():
    ico, manifest, version, out = sys.argv[1:5]
    data = res_entry(0, 0, b"", flags=0, lang=0)  # mandatory empty first entry
    images = read_ico(ico)
    group = struct.pack("<HHH", 0, 1, len(images))
    for n, (w, h, colors, planes, bpp, img) in enumerate(images, start=1):
        data += res_entry(RT_ICON, n, img)
        group += struct.pack("<BBBBHHIH", w, h, colors, 0, planes, bpp, len(img), n)
    data += res_entry(RT_GROUP_ICON, 1, group)
    data += res_entry(RT_MANIFEST, 1, open(manifest, "rb").read(), flags=0x0030)
    data += res_entry(RT_VERSION, 1, version_info(version), flags=0x0030)
    open(out, "wb").write(data)


if __name__ == "__main__":
    main()
