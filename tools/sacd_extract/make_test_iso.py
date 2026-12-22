#!/usr/bin/env python3
"""Writes two small, deterministic SACD images: dsd.iso (plain DSD, 2ch and 5.1)
and dst.iso (DST 2ch, Shift_JIS texts, frames from a FATE sample).

sacd_extract gets no audio from the 5.1 area of dsd.iso, and neither does the
release binary: plain DSD frames do not say how many channels they have.

    python3 make_test_iso.py <out-dir>
"""
import hashlib
import itertools
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

SECTOR = 2048
MASTER_LSN = 510              # START_OF_MASTER_TOC
MASTER_SECTORS = 10           # MASTER_TOC_LEN: TOC, 8 x SACDText, SACD_Man
CHUNK = 2000                  # audio payload per packet (one packet per sector)
FRAME_RATE = 75
DSD_FRAME = 4704              # bytes per channel per DSD frame (588 * 64 / 8)
BYTES_PER_SEC_PER_CH = 352800  # 2822400 / 8
AUDIO_TYPE = 2                # DATA_TYPE_AUDIO
FRAME_FORMAT_DST = 0
FRAME_FORMAT_DSD = 3          # DSD_3_IN_16
SACD_SAMPLE_FREQ_CODE = 4     # 64 * 44.1 kHz
EXTRA_SETTINGS = {2: 0, 6: 4}  # speaker config codes checked by the reader
CHARSET = {2: "iso-8859-1", 3: "shift_jisx0213"}
ACCESS_LSN = 5                # SACD_ACC position in a DST area TOC
ZERO = bytes(SECTOR)
FIXTURE = Path(__file__).resolve().parents[2] / ".cache/fixtures/dff-dst.dff"

MASTER_TEXT_ORDER = [
    "album_title", "album_artist", "album_publisher", "album_copyright",
    "album_title_phonetic", "album_artist_phonetic", "album_publisher_phonetic",
    "album_copyright_phonetic", "disc_title", "disc_artist", "disc_publisher",
    "disc_copyright", "disc_title_phonetic", "disc_artist_phonetic",
    "disc_publisher_phonetic", "disc_copyright_phonetic",
]
DSD_ALBUM = {
    "album_title": "Café Test Album",
    "album_artist": "Ünïcode Artist",
    "album_publisher": "BlackBeard Tests",
    "disc_title": "Café Disc",
}
DST_ALBUM = {"album_title": "DST Test"}


@dataclass
class Track:
    title: str
    performer: str
    frames: list  # one bytes object per frame


@dataclass
class Area:
    channels: int
    dst: bool
    lang: str
    charset: int
    description: str
    tracks: list


def hms(frames):
    """Frame count to the 3-byte minutes/seconds/frames time code."""
    return bytes([frames // (60 * FRAME_RATE), frames // FRAME_RATE % 60, frames % FRAME_RATE])


def encode(text, charset):
    return text.encode(CHARSET[charset]) + b"\0"


def place_strings(sector, start, texts, charset):
    """Write NUL-terminated strings from `start`; return their offsets (0 for None)."""
    offsets, pos = [], start
    for text in texts:
        if text is None:
            offsets.append(0)
            continue
        data = encode(text, charset)
        sector[pos:pos + len(data)] = data
        offsets.append(pos)
        pos += len(data)
    return offsets


def make_tracks(frame_lists, title, performer):
    return [Track(title.format(n=n), performer.format(n=n), frames)
            for n, frames in enumerate(frame_lists, 1)]


def lcg_bytes(seed, count):
    """Deterministic audio filler: one byte per LCG step (bits 16..23)."""
    out = bytearray(count)
    x = seed
    for i in range(count):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        out[i] = (x >> 16) & 0xFF
    return out


def dsd_frame_lists(channels, seed, frame_counts):
    size = channels * DSD_FRAME
    data = lcg_bytes(seed, size * sum(frame_counts))
    frames = iter([bytes(data[i:i + size]) for i in range(0, len(data), size)])
    return [list(itertools.islice(frames, n)) for n in frame_counts]


def dst_frames():
    """DST frame payloads (DSTF chunks) of the FATE sample DSDIFF file."""
    def chunks(buf):
        p = 0
        while p + 12 <= len(buf):
            cid = buf[p:p + 4]
            size = struct.unpack_from(">Q", buf, p + 4)[0]
            yield cid, buf[p + 12:p + 12 + size]
            p += 12 + size + (size & 1)

    data = FIXTURE.read_bytes()
    form = next(body for cid, body in chunks(data) if cid == b"FRM8")
    dst = next(body for cid, body in chunks(form[4:]) if cid == b"DST ")
    return [body for cid, body in chunks(dst) if cid == b"DSTF"]


def audio_sector(payload, start_tc, frame_packets, dst):
    """One sector holding one packet; start_tc is set when the packet starts a frame."""
    start = start_tc is not None
    nf = int(start)
    body = bytes([(1 << 5) | (nf << 2) | int(dst)])  # 1 packet, nf frame starts, DST flag
    body += struct.pack(">H", (start << 15) | (AUDIO_TYPE << 11) | len(payload))
    if start:
        body += hms(start_tc)
        if dst:
            body += bytes([frame_packets << 2])  # sector_count, channel bits 0 = stereo
    return (body + payload).ljust(SECTOR, b"\0")


def track_sectors(frames, first_frame, dst):
    sectors = []
    for n, frame in enumerate(frames):
        parts = [frame[i:i + CHUNK] for i in range(0, len(frame), CHUNK)]
        for k, part in enumerate(parts):
            tc = first_frame + n if k == 0 else None
            sectors.append(audio_sector(part, tc, len(parts), dst))
    return sectors


def track_text_sector(tracks, charset):
    sector = bytearray(SECTOR)
    sector[0:8] = b"SACDTTxt"
    pos = (8 + 2 * len(tracks) + 3) & ~3
    for i, track in enumerate(tracks):
        struct.pack_into(">H", sector, 8 + 2 * i, pos)
        block = bytearray([2, 0, 0, 0])  # N_Items, then 3 bytes of header padding
        for text_type, text in ((1, track.title), (2, track.performer)):
            item = bytes([text_type, 0x20]) + encode(text, charset)
            block += item + bytes(-len(item) % 4)
        sector[pos:pos + len(block)] = block
        pos += len(block)
    return bytes(sector)


def toc_size(area):
    return 5 + (32 if area.dst else 0) + 1  # header, TRL1, TRL2, IGL x2, [ACC x32], TTxt


def area_toc_sectors(area, rows, track_end):
    """rows: per track (first_lsn, sector_count, first_frame, frame_count)."""
    size = toc_size(area)
    hdr = bytearray(SECTOR)
    hdr[0:8] = b"TWOCHTOC" if area.channels == 2 else b"MULCHTOC"
    hdr[8:10] = bytes([1, 20])
    struct.pack_into(">H", hdr, 10, size)
    struct.pack_into(">I", hdr, 16, BYTES_PER_SEC_PER_CH * area.channels)
    hdr[20] = SACD_SAMPLE_FREQ_CODE
    hdr[21] = FRAME_FORMAT_DST if area.dst else FRAME_FORMAT_DSD
    hdr[32] = area.channels
    hdr[33] = EXTRA_SETTINGS[area.channels]
    hdr[34] = area.channels
    hdr[64:67] = hms(sum(row[3] for row in rows))
    hdr[69] = len(rows)
    struct.pack_into(">II", hdr, 72, rows[0][0], track_end)
    hdr[80] = 1
    hdr[88:92] = area.lang.encode() + bytes([area.charset, 0])
    struct.pack_into(">H", hdr, 128, size - 1)  # Track_Text_Ptr: TTxt is the last sector
    struct.pack_into(">H", hdr, 132, ACCESS_LSN if area.dst else 0)
    struct.pack_into(">4H", hdr, 144, *place_strings(hdr, 152, [area.description, None, None, None],
                                                       area.charset))

    trl1 = bytearray(SECTOR)
    trl2 = bytearray(SECTOR)
    trl1[0:8] = b"SACDTRL1"
    trl2[0:8] = b"SACDTRL2"
    for i, (lsn, nsec, first, nframes) in enumerate(rows):
        struct.pack_into(">I", trl1, 8 + 4 * i, lsn)
        struct.pack_into(">I", trl1, 8 + 1020 + 4 * i, nsec)
        trl2[8 + 4 * i:11 + 4 * i] = hms(first)
        trl2[8 + 1020 + 4 * i:11 + 1020 + 4 * i] = hms(nframes)

    igl = b"SACD_IGL".ljust(2 * SECTOR, b"\0")
    sectors = [bytes(hdr), bytes(trl1), bytes(trl2), igl[:SECTOR], igl[SECTOR:]]
    if area.dst:
        sectors += [b"SACD_ACC".ljust(SECTOR, b"\0")] + [ZERO] * 31
    sectors.append(track_text_sector(area.tracks, area.charset))
    assert len(sectors) == size
    return sectors


def master_sectors(album, toc_starts, toc_sizes):
    toc = bytearray(SECTOR)
    toc[0:8] = b"SACDMTOC"
    toc[8:10] = bytes([1, 20])
    struct.pack_into(">HH", toc, 16, 1, 1)                 # album set size, sequence
    toc[24:40] = "BB-TEST-0001".ljust(16).encode()         # catalog number, space padded
    toc[40:44] = bytes([1, 0]) + struct.pack(">H", 20)     # album genre: general, POP_MUSIC
    struct.pack_into(">4I", toc, 64, *toc_starts)
    struct.pack_into(">2H", toc, 84, *toc_sizes)
    struct.pack_into(">HBB", toc, 120, 2024, 5, 6)         # disc date 2024-05-06
    toc[128] = 1                                           # one text channel
    toc[136:140] = b"en" + bytes([2, 0])                   # locale 0: en, ISO-8859-1

    text = bytearray(SECTOR)
    text[0:8] = b"SACDText"
    offsets = place_strings(text, 64, [album.get(k) for k in MASTER_TEXT_ORDER], 2)
    struct.pack_into(">16H", text, 16, *offsets)

    empty_text = bytearray(SECTOR)
    empty_text[0:8] = b"SACDText"
    man = bytearray(SECTOR)
    man[0:8] = b"SACD_Man"
    return [bytes(toc), bytes(text)] + [bytes(empty_text)] * 7 + [bytes(man)]


def build_image(album, areas):
    parts = []                      # (lsn, [sector bytes])
    toc_starts = [0, 0, 0, 0]
    toc_sizes = [0, 0]
    cursor = MASTER_LSN + MASTER_SECTORS
    for area in areas:
        size = toc_size(area)
        toc_lsn = cursor
        cursor += 2 * size
        audio, rows = [], []
        first_frame = 0
        for track in area.tracks:
            secs = track_sectors(track.frames, first_frame, area.dst)
            rows.append((cursor, len(secs), first_frame, len(track.frames)))
            parts.append((cursor, secs))
            cursor += len(secs)
            first_frame += len(track.frames)
        toc = area_toc_sectors(area, rows, cursor - 1)
        parts.append((toc_lsn, toc))
        parts.append((toc_lsn + size, toc))
        slot = 0 if area.channels == 2 else 2     # area_1 = 2ch, area_2 = multichannel
        toc_starts[slot], toc_starts[slot + 1] = toc_lsn, toc_lsn + size
        toc_sizes[slot // 2] = size
    parts.append((MASTER_LSN, master_sectors(album, toc_starts, toc_sizes)))

    disc = bytearray(cursor * SECTOR)
    for lsn, sectors in parts:
        blob = b"".join(sectors)
        disc[lsn * SECTOR:lsn * SECTOR + len(blob)] = blob
    return bytes(disc)


def dsd_image():
    return build_image(DSD_ALBUM, [
        Area(2, False, "en", 2, "Stereo area",
             make_tracks(dsd_frame_lists(2, 1, [75, 113]), "Track {n} - Façade", "Performer {n}")),
        Area(6, False, "en", 2, "Multichannel area",
             make_tracks(dsd_frame_lists(6, 2, [75, 113]), "Track {n} - Façade", "Performer {n}")),
    ])


def dst_image():
    frames = dst_frames()
    return build_image(DST_ALBUM, [
        Area(2, True, "ja", 3, "日本語エリア",
             make_tracks([frames, frames], "日本語テスト{n}", "演奏者{n}")),
    ])


def main(argv):
    if len(argv) != 2:
        print("usage: make_test_iso.py <out-dir>", file=sys.stderr)
        return 2
    out_dir = Path(argv[1])
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, data in (("dsd.iso", dsd_image()), ("dst.iso", dst_image())):
        (out_dir / name).write_bytes(data)
        print(f"{hashlib.sha256(data).hexdigest()}  {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
