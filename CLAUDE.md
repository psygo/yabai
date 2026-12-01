# CLAUDE.md

Fork of [asmvik/yabai](https://github.com/asmvik/yabai), maintained by Philippe (psygo) with Claude.
The main job is keeping yabai working on new macOS releases (currently macOS 27 Golden Gate on
Apple Silicon, SIP disabled), plus small features.

## Git: Claude owns commits and pushes

- Commit and push to `master` on `origin` (psygo/yabai) yourself, without asking, once a change
  builds. No feature branches, no PRs.
- One logical change per commit. Follow upstream's style: short subject, issue references such as
  `#2842` when there is one. Add user-visible changes to `CHANGELOG.md` under `[Unreleased]`.
- `upstream` is asmvik/yabai: never push there (it takes no PRs anyway). Check
  `git fetch upstream && git log master..upstream/master` now and then for fixes worth taking.
- Generated files stay out of git: `bin/`, `src/osax/payload_bin.c`, `src/osax/loader_bin.c`.

## Build and install

- `make`: debug build into `./bin`. `make install`: release build into `./bin`; it installs nothing.
- `make install-local` (`scripts/install-local.sh`): the real install on Philippe's Mac. It builds,
  signs with the `yabai-cert` identity, installs `/usr/local/bin/yabai`, pins the sudoers rule for
  `--load-sa`, writes the Accessibility grant into the TCC database, reinstalls the Dock payload,
  restarts the service, and switches to the next space and back as a test. It needs Philippe's sudo
  password, so ask him to run it after changes that affect the installed binary.
- No test suite covers the scripting addition; verify on the machine:
  - yabai's own log: `/tmp/yabai_$USER.err.log`
  - the Dock payload: `/usr/bin/log show --last 5m --style compact --predicate 'process == "Dock" AND eventMessage CONTAINS "[yabai-sa]"'`
    (use `/usr/bin/log`: in zsh, `log` is a builtin)
  - space switching: `yabai -m space --focus next`
  - event tracing: `debug_output` logs timestamped events to `/tmp/yabai_$USER.out.log`; Philippe's
    yabairc keeps it on. `grep focus_follows_mouse` shows when and why focus follows mouse was
    paused for 2s or more; menu open/close lines name the app and the open-menu count.

## Code map

- `src/manifest.m` compiles the daemon as one unity build; files are `#include`d, not linked.
- `src/sa.m`: client side of the scripting addition (install, inject, handshake, opcodes).
- `src/osax/payload.m`: code injected into Dock.app. `src/osax/arm64_payload.m`: per-macOS Dock
  offsets and byte patterns. `src/osax/common.h`: `OSAX_VERSION`, opcodes, capability bits.
- `space --focus` uses the payload. It falls back to synthesized gestures only when the message
  cannot be delivered, and the payload never reports failure, so a payload that loaded but found
  nothing makes space switching silently do nothing (that was the Golden Gate bug).

## When a macOS update breaks space switching

1. `python3 scripts/check-sa-signatures.py` replays the payload's signature scan against this Mac's
   Dock using the values in `arm64_payload.m` (`--os 27.2 --dock <path>` for other builds).
   - "matches exist outside the scan window": only the offset moved; lower it.
   - no match at all: the pattern changed; disassemble around the old hit (`otool -arch arm64e -tV`)
     and write a new one. Every function pattern must match exactly once and land on a prologue.
2. Check every selector the payload calls still exists: `strings -a -arch arm64e <Dock> | grep -x '<selector>'`.
3. Bump `OSAX_VERSION` in `common.h` whenever the payload changes: other people's `--load-sa`
   reinstalls only when the version string differs.
4. Rebuild, have Philippe run `make install-local`, confirm in the Dock log that every target is found.

Things that have bitten before:

- Since 27.0.1 the Dock is a fat binary with two arm64e slices. `arm64e.x1` (CPUs with
  FEAT_PAuth_LR) opens functions with `pacibsppc` instead of `pacibsp`, so function patterns
  wildcard their first instruction.
- 27.2 removed `-[Spaces currentSpaceForDisplayUUID:]`, `DPDesktopPictureManager` and the
  setFrontWindow function; `sa.m` stops requiring the last two on 27.2+.
- On 27, `move_space` is the Dock's Swift handler for WindowManager.app's space-moved reports
  (Swift calling convention, `self` in x20), not the Tahoe function.
- Any NULL `CFRelease` or nil Dock object handed to a Dock function crashes Dock.app. Guard both.
- `make` only rebuilds the payload when its sources change; `install-local` runs `make clean` anyway.
- "cannot focus space because mission-control is active" with Mission Control closed means yabai's
  Mission Control state is stuck; it also pauses focus follows mouse. `SLSSpaceGetType` returns 3
  for any space id that does not exist, so a type 3 space proves nothing.
- `yabai -m config focus_follows_mouse` printing `disabled` when yabairc sets it means the menu
  count is stuck: an app reported a menu opening (MENU_OPENED turns focus follows mouse off) and
  never its close. Seen on 2026-12-01, cause not yet confirmed. `menu_count_check` in
  `event_loop.c` now drops the count when no window at the popup-menu level (101) is on screen,
  but only after it has seen one there during the run; its log lines say which app and when.
- On 27.2 nothing announces Mission Control: no AX Exposé notifications (Dock or WindowManager.app)
  and no space events. yabai treats space and swipe events as hints and polls for WindowManager's
  `ExposeShieldWindow` (owner WindowManager, layer 19). `open -a "Mission Control"` toggles it for
  testing, with a delay.

Research for 27 lives in upstream issues #2802 (AhsanFazal, LCS-Dev-Ergos), #2832 and #2844.

## Philippe's machine

- M2 Max (loads the plain `arm64e` Dock slice), macOS 27.2.1 (26B131), SIP disabled, boot-arg
  `-arm64e_preview_abi`. Was on Homebrew yabai 7.1.25 before this fork.
- yabai reads `~/.config/yabai/yabairc` (it takes precedence over `~/.yabairc`); skhd (Homebrew)
  reads `~/.config/skhd/skhdrc`, where the Ctrl+arrow space bindings live.
- Builds are signed with a self-signed `yabai-cert` in the login keychain, so the Accessibility
  grant (pinned to that certificate) survives rebuilds.
