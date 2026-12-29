# LumaBridge

Brightness control for external displays on Apple silicon. LumaBridge runs in the background and uses macOS brightness, DDC/CI, or software dimming, in that order. It never writes other monitor settings.

## Install

Requires macOS 27.3 or later and Xcode 27.3 to build. Quit other brightness controllers first.

```sh
make install
make start
```

This installs `~/Applications/LumaBridge.app` and a per-user login agent. Use `make stop` before updating. `make uninstall` removes both and keeps your calibration.

## Use

- Brightness keys, **Option+Up/Down**, and the shared Display slider adjust the whole desk.
- Expand Display in Control Center to adjust one monitor. The next shared change resynchronizes the desk from the main display.
- Run `make calibrate` to match monitors by eye. Use arrows to navigate, `+`/`-` to adjust, Space to preview, `S` to save, or `Q` to cancel.

Run `./.build/LumaBridge status` to see active displays, or `./.build/LumaBridge --help` for all commands.

- `./.build/LumaBridge inline` explains the optional system-wide access needed for Control Center sliders.
- `./.build/LumaBridge access` requests Input Monitoring for keyboards that need it.

## Build

`make` builds locally. `make test` runs the tests. `make release` creates `.build/LumaBridge-macOS-arm64.zip`, signed ad hoc and not notarized.

Local builds also use ad-hoc signing unless you set `CODE_SIGN_IDENTITY`. To retain permissions across rebuilds, use the same signing identity each time. Unset it before packaging a release.

The HUD and display integration use private macOS APIs and can break after a system update. Hardware brightness also depends on the monitor, cable, and dock.
