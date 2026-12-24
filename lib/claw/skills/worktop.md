---
name: worktop
description: Project graphics, text, highlights, and overlays onto the physical wall/worktop projector and inspect it via the camera.
trigger: user asks to draw, project, highlight, clear, calibrate, or display something on the worktop, wall, or projector, or inspect the camera
user-invocable: true
---

# Skill: worktop — Styx Projector (`worktopfs`) & Camera (`camfs`)

The projector and camera are registered in `/mnt/registry/index` (discoverable via `resource projector` and `resource camera`).

## Discovery & Mounting

```sh
# Inspect registry (or mount tcp!192.168.0.201!6675 /mnt/registry if not mounted)
cat /mnt/registry/index

# Mount projector (e.g. tcp!192.168.0.25!6668) and camera (e.g. tcp!192.168.0.25!6666)
mkdir -p /n/worktop /n/camera
mount -A tcp!192.168.0.25!6668 /n/worktop
mount -A tcp!192.168.0.25!6666 /n/camera
```

## Projector Files (`/n/worktop`)

- `info` (read): canvas size (e.g. `1360 768`), `bg`, active 3x3 `homography`, and all active objects.
- `ctl` (write): retained-mode plain-text scene commands (newline-separated; re-writing an existing `id=` updates in place).

### `ctl` Commands

- `clear` — clear all objects
- `del <id>` — remove one object
- `bg #000000` — set background (keep `#000000` black for projectors)
- `circle id=<id> x=<n> y=<n> r=<n> [color=#RRGGBB] [fill=#RRGGBB|none] [width=4] [pulse=0|1] [norm=0|1|1000]`
- `arrow id=<id> x1=<n> y1=<n> x2=<n> y2=<n> [color=#RRGGBB] [width=5] [pulse=0|1] [norm=0|1|1000]`
- `line id=<id> x1=<n> y1=<n> x2=<n> y2=<n> [color=#RRGGBB] [width=4] [pulse=0|1] [norm=0|1|1000]`
- `rect id=<id> x=<n> y=<n> w=<n> h=<n> [color=#RRGGBB] [fill=#RRGGBB|none] [width=4] [pulse=0|1] [norm=0|1|1000]`
- `text id=<id> x=<n> y=<n> str="..." [color=#RRGGBB] [bg=#000000|none] [font=/fonts/vera/verabd/verabd.20.font] [pulse=0|1] [norm=0|1|1000]`
- `calibrate show` / `calibrate clear` — show or hide corner registration targets

### Visual Guidelines

- Use bright colors on `#000000` black: `#00ff88`, `#ffdd00`, `#00e5ff`, `#ff44aa`, `#ffffff`, `#ff3333`.
- Use `width=4` to `width=6` so lines read cleanly under room light.
- Always quote Inferno `sh` strings containing `=` or `#` in single quotes `'...'`, e.g.:
  `echo 'circle id=c1 x=680 y=384 r=120 color=#00ff88 width=5 pulse=1' > /n/worktop/ctl`
- Full reference is also at `/lib/agent/worktop.md`.
