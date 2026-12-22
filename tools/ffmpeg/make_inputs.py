"""Writes the generated audio inputs of smoke.sh and the tests into a folder.
The output is the same bytes on every run.

    python3 make_inputs.py <folder>
"""
import math
import struct
import sys
import wave

DSD_RATE = 2822400        # DSD64: 1-bit samples per second and channel
DSD_SILENCE = 0x69        # 01101001 repeated: DSD silence


def sine(path, rate, bits, seconds, channels=2, freq=440.0):
    width = bits // 8
    peak = 2 ** (bits - 1) // 2
    data = bytearray()
    for i in range(rate * seconds):
        sample = int(peak * math.sin(2 * math.pi * freq * i / rate)).to_bytes(width, "little", signed=True)
        data += sample * channels
    with wave.open(path, "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(width)
        w.setframerate(rate)
        w.writeframes(bytes(data))


def aiff(path, rate=44100, seconds=1, freq=440.0):
    # AIFF: big-endian chunks; the rate is an 80-bit extended float.
    peak = 2 ** 15 // 2
    frames = rate * seconds
    data = b"".join(struct.pack(">hh", s, s) for s in (int(peak * math.sin(2 * math.pi * freq * i / rate)) for i in range(frames)))
    exponent = rate.bit_length() - 1
    comm = struct.pack(">hIh", 2, frames, 16) + struct.pack(">HQ", exponent + 16383, rate << (63 - exponent))
    ssnd = struct.pack(">II", 0, 0) + data
    body = b"AIFF" + b"COMM" + struct.pack(">I", len(comm)) + comm + b"SSND" + struct.pack(">I", len(ssnd)) + ssnd
    with open(path, "wb") as f:
        f.write(b"FORM" + struct.pack(">I", len(body)) + body)


def dsf(path):
    # DSF: little-endian chunks; the data is in 4096-byte blocks per channel,
    # block by block (left block, right block, ...), LSB first.
    block = 4096
    bytes_per_channel = DSD_RATE // 8
    blocks = -(-bytes_per_channel // block)
    data = bytes([DSD_SILENCE]) * (2 * blocks * block)
    fmt = struct.pack("<IIIIIIQII", 1, 0, 2, 2, DSD_RATE, 1, DSD_RATE, block, 0)
    total = 28 + 52 + 12 + len(data)
    with open(path, "wb") as f:
        f.write(struct.pack("<4sQQQ", b"DSD ", 28, total, 0))
        f.write(struct.pack("<4sQ", b"fmt ", 52) + fmt)
        f.write(struct.pack("<4sQ", b"data", 12 + len(data)) + data)


def chunk(tag, body):
    # DSDIFF: big-endian chunks with 64-bit sizes, padded to an even length.
    pad = b"\x00" if len(body) % 2 else b""
    return tag + struct.pack(">Q", len(body)) + body + pad


def dff(path):
    # DSDIFF: FRM8 "DSD " form, byte-interleaved channels, MSB first.
    prop = b"SND " + chunk(b"FS  ", struct.pack(">I", DSD_RATE)) \
        + chunk(b"CHNL", struct.pack(">H", 2) + b"SLFT" + b"SRGT") \
        + chunk(b"CMPR", b"DSD " + bytes([14]) + b"not compressed" + b"\x00")
    body = b"DSD " + chunk(b"FVER", struct.pack(">I", 0x01050000)) \
        + chunk(b"PROP", prop) \
        + chunk(b"DSD ", bytes([DSD_SILENCE]) * (2 * DSD_RATE // 8))
    with open(path, "wb") as f:
        f.write(b"FRM8" + struct.pack(">Q", len(body)) + body)


out = sys.argv[1]
sine(out + "/tone.wav", 44100, 16, 2)
sine(out + "/hires.wav", 96000, 24, 1)
sine(out + "/mono.wav", 48000, 16, 1, channels=1)
sine(out + "/surround51.wav", 48000, 16, 1, channels=6)
sine(out + "/surround71.wav", 48000, 16, 1, channels=8)
aiff(out + "/tone-be.aiff")
dsf(out + "/dsd.dsf")
dff(out + "/dsd.dff")
