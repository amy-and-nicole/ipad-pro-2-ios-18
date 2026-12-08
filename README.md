# iPadOS 18.7.12 on iPad Pro (2nd gen)

A port of iPadOS 18 to the iPad Pro 2nd generation (A10X, `iPad7,1`–`iPad7,4`). Apple never shipped iPadOS 18 for this hardware; this repo brings it up by adapting the iPad 7's iPadOS 18 firmware to the A10X iPads with donor parts from the Apple TV 4K (1st generation) tvOS 18 firmware.

![iPad Pro 10.5" with iOS 18 home screen](.photos/PXL_20261208_234920728.jpg) ![iPad Pro 10.5" with iOS 18 "about" page](.photos/PXL_20261208_233932698.jpg)

## Supported devices

| Model     | Board | Name                      |
|-----------|-------|---------------------------|
| iPad7,1   | J120  | iPad Pro 12.9" (2nd gen) Wi‑Fi    |
| iPad7,2   | J121  | iPad Pro 12.9" (2nd gen) Cellular |
| iPad7,3   | J207  | iPad Pro 10.5" Wi‑Fi              |
| iPad7,4   | J208  | iPad Pro 10.5" Cellular           |

## What you need

- iPad Pro 2 on **iPadOS 17.7.11** (build `21H461`), set up and activated, **no passcode**.
- Mac on **macOS 12 (Monterey) or newer**, Intel or Apple Silicon.
- A Lightning cable.
- About 10–15 GB of free disk space on the Mac for firmware downloads.

The script downloads what it needs on first run (iPadOS 17.7.11 and 18.7.12 IPSWs, SSHRD tools, palera1n, gaster). Everything is cached in `deps` between runs.

## Usage

Clone the repo or download as zip, double-click `run.tool`¹, and follow the prompts. The script will download dependencies, boot an SSH ramdisk, non-destructively retrieve info and stage the files before prompting to start the restore process. It can optionally remove the iPadOS 17 system volume to save space.

After installing, reopen `run.tool` to tether-boot the device; keep the folder in a safe place for future usage.

¹ If blocked by a Gatekeeper prompt, `cd` to the folder and type `./run.tool` instead, or run `xattr -cr <the folder>` and try again.

## What works / what doesn't

Works:

- Boot into iPadOS 18.7.12.
- Display, touch.
- Audio.
- Touch ID.
- Wi‑Fi, Bluetooth.
- Cellular (on Cellular models), provided the iPad was activated on 17 first.

Doesn't work:

- **Activation**: The iPhone must be activated under iPadOS 17, and "Erase All Content and Settings" will render it unusable. Also, enabling "Find My iPhone" under iPadOS 18 may not consistently Activation Lock the device if it's later restored to iPadOS 17.

## Repo layout

```
run/
  run.tool                    # the whole install/boot script
  artifacts/
    kernelcache.im4p          # iPad 7's kernelcache + A10X kexts from tvOS kernelcache
    camfix.dylib              # built from src/camfix, fixes rear camera and video mode
    ds.g9g                    # pre-compiled Metal shaders for A10X, from tvOS root
    tools/                    # iBootpatch2, aeadec, p2tool, pongoterm, openra1n
  src/
    aea/                      # aeadec source + build.sh
    camfix/                   # camfix.dylib source + build.sh
    p2tool/                   # p2tool source + build.sh
  deps/                       # downloaded firmware + tools (created at runtime)
  boot_<ECID>/                # per-device boot files (created on first install)
```

## Credits

- [asdfugil (Nick Chan)](https://github.com/asdfugil): original iPad 6 iPadOS 18 install guide and tooling (`openra1n`, `iBootpatch2`, etc.)
- [verygenericname (Nathan)](https://github.com/verygenericname): [`SSHRD_Script`](https://github.com/verygenericname/SSHRD_Script)
- [palera1n Team](https://palera.in), [checkra1n Team](https://checkra.in): palera1n, pongoOS, pongoterm, KPF, etc.
- [turdus merula Team](https://sep.lol): `sep_racer`
- [crystall1nedev (Aeva Isabella Luna)](https://github.com/crystall1nedev): [SSV fork of iBootpatch2](https://github.com/crystall1nedev/ipad6-ipados18/tree/ssv-patch)
