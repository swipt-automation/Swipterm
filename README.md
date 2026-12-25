<p align="center">
  <img src="assets/readme/icon.svg" alt="" width="160">
</p>

<h1 align="center">Swipterm</h1>

<p align="center">A container environment and Ghostty-based terminal for iOS.</p>

## Features

- **Any distribution, any Linux kernel**: Boots unmodified ARM64 Linux kernels from built-in distros, container images or your own rootfs.
- **macOS containers**: Runs macOS programs natively on jailbroken devices, including Homebrew and Xcode.
- **Fast out of the box**: Powered by a custom ARM64 emulator in [SwiptermKit](https://github.com/swipt-automation/SwiptermKit) that stays fast even without JIT.
- **Optional automatic JIT**: Automatically enables native ARM64 JIT via Swipt on sideloaded builds.
- **Native Ghostty terminal**: Built on `libghostty` with native iOS host integration.
- **Host access**: Mounts host directories and attaches USB devices over USB/IP.

## Installation

> Swipterm and LocalDevVPN were removed from the App Store at the same time.
> I'll try to get Swipterm reinstated, but the odds are slim.
> If you can help, please [contact me](https://sekai.icu/about/).

### ~~App Store~~

~~Download Swipterm on the [App Store](https://apps.apple.com/us/app/swipterm/id6838384156).~~

### ~~TestFlight~~

~~Join the [Swipterm public beta](https://testflight.apple.com/join/Sqgw9nc5) on TestFlight.~~

### Sideload

AltStore source:

```text
https://packages.swipt.io/altstore.json
```

Or download [Swipterm.ipa](https://github.com/swipt-automation/Swipterm/releases/latest/download/Swipterm.ipa).

### TrollStore

TrollApps source:

```text
https://packages.swipt.io/trollapps.json
```

### Jailbreak

APT repository (rootless and roothide):

```text
https://packages.swipt.io/
```

### Nightly builds

Nightly builds are available from the [Nightly release](https://github.com/swipt-automation/Swipterm/releases/tag/nightly).

AltStore source:

```text
https://packages.swipt.io/nightly/altstore.json
```

TrollApps source:

```text
https://packages.swipt.io/nightly/trollapps.json
```

APT repository:

```text
https://packages.swipt.io/nightly/
```

## Benchmarks

iPhone 15 Pro, with GCC on Linux and Clang on macOS.

| Benchmark                           | Swipterm (macOS) | Swipterm (with JIT) | Swipterm | iSH-arm64      | iSH     |
|-------------------------------------|------------------|---------------------|----------|----------------|---------|
| Lua 5.4.9 (`make -j6`)              | **2.36s**        | 11.71s              | 31.89s   | 39.95s         | 110.44s |
| Git 2.52.0 (`tar -xf` + `git add`)  | 6.01s            | **2.23s**           | 7.58s    | 20.95s         | 55.29s  |
| Ninja 1.12.1 (CMake Release, `-j6`) | **5.85s**        | 32.99s              | 111.06s  | Failed (CMake) | —       |

## License

```text
Copyright (C) 2026 by nekohasekai <i@sekai.icu>

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program. If not, see <http://www.gnu.org/licenses/>.

In addition, no derivative work may use the name or imply association
with this application without prior consent.
```
