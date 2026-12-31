<p align="center"><img src="assets/icons/icon-128.png" alt="BlackBeard"></p>

# BlackBeard

The media manager for pirates: a small desktop app for your music and videos, on Windows, macOS and Linux.

- **Split Album**: cuts an album in one audio file into its tracks, using its CUE file.
- **Extract SACD**: gets the tracks out of an SACD image.
- **Convert Audio**: to MP3, AAC, ALAC, FLAC, WAV or WavPack.
- **Convert Video**: makes videos smaller at nearly the same quality, or changes their file type.
- **Rename Files**: renames many files at once, with a preview.

## Download

Get it from the [Releases](https://github.com/AlexLedezma04/BlackBeard/releases/latest) page. Everything it needs is included.

| System | Installer | No installer |
|---|---|---|
| Windows | `.msi` | `.exe` |
| macOS 11 or later, Intel and Apple silicon | `.pkg` | `.dmg` |
| Linux | `.tar.gz` | `.AppImage` |

For Windows and Linux, choose `x86_64` for most computers and `aarch64` for ARM ones.

On Linux, unpack the `.tar.gz` and run `./install.sh`. To remove BlackBeard, run `./uninstall.sh`.

## Build

With [Zig](https://ziglang.org/download/) 0.17:

```sh
tools/ffmpeg/build.sh linux-x86_64 # once, on Linux, with nasm, meson and ninja
zig build run
```

## License

[MIT](LICENSE). The programs that come with it have their own licenses, included in every download.
