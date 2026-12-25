#!/usr/bin/env bash
# Hearth display kiosk installer.
#
# Turns a Raspberry Pi (or any Debian-family Linux box with a desktop) into a
# wall screen for a Hearth display: on power-up it logs in, opens the display
# full-screen, and keeps it there. Run it as the user the screen logs in as,
# not root; it asks for sudo for the system settings.
#
#   curl -fsSL https://get.keepcmd.com/kiosk.sh | bash -s -- http://<display-address>:8090
#   curl -fsSL https://get.keepcmd.com/kiosk.sh | bash -s -- http://<display-address>:8090 --no-helper
#
# get.keepcmd.com/kiosk.sh is this script: scripts/release/release.sh
# publishes it with each Keep Cmd release, next to install.sh (HK-1).
#
# The display helper is the default setup (D-617): `keepcmd display helper`
# (D-593, D-594, docs/20261223-display-helper-design.md) turns the monitor
# on and off over HDMI-CEC, takes a camera snapshot when the Keep's rules
# allow, and runs the browser itself (D-611..D-615,
# docs/20261223-helper-runs-the-kiosk.md): `keepcmd display helper kiosk`,
# started from the desktop's autostart, opens the browser at login, restarts
# a page that lost the display, and leaves a browser that ended (Alt+F4, a
# crash) closed until it's asked for (`keepcmd display helper kiosk` here,
# or `keepcmd display restart` from the Keep, D-650), and lets the screen's
# owner restart it from the Hearth app or with `keepcmd display restart
# <screen>`. The installer installs v4l-utils and ffmpeg, installs keepcmd
# with Keep Cmd's own installer (get.keepcmd.com/install.sh, which checks the
# download against the signed release feed and has keepcmd check it again,
# as keepcmd checks its own updates), opens the screen (it shows the
# screen's pairing code), pairs the helper with the Keep (it shows a second
# code, to claim with `keepcmd display claim <code> --helper-for <screen>`),
# and runs it as a user service, keepcmd-display-helper, that updates itself.
# A rerun updates keepcmd and restarts the service, so the new version runs
# at once. --helper, from older instructions, is accepted and changes nothing.
#
# --no-helper installs no Keep Cmd binaries, only Chromium (from the OS's
# packages) and a bash launcher, ~/.local/bin/hearth-kiosk, so it has nothing
# of the release to pin. So does a 32-bit system, which keepcmd doesn't run on.
#
# Rerunning this on a box set up before with the bash launcher hands the
# browser over: it stops the old launcher, moves Chromium's profile (the
# screen's pairing) to the helper's own folder, and starts the new one, no
# reboot needed; the screen stays paired.
#
# The display address is shown in the Hearth app (Hosts → the computer running
# the display). Run it again to change the address; --uninstall removes it.
#
# What it does (each step is safe to repeat):
#   - installs Chromium if it's missing
#   - starts the screen's browser when you log in, full-screen, waiting for the
#     display to answer (Alt+F4 closes it and leaves you at the desktop; with
#     the helper it stays closed until asked for): the helper's `kiosk`, or with --no-helper
#     the bash launcher ~/.local/bin/hearth-kiosk
#   - with the helper: v4l-utils, ffmpeg, keepcmd, the video group (the
#     camera and HDMI-CEC), the helper's pairing and its user service
#   - Raspberry Pi OS: logs in to the desktop automatically and turns off screen
#     blanking (raspi-config)
#   - turns off Wi-Fi power saving, which makes a Pi screen stutter
#
# The screen pairs itself the first time it opens: it shows a code to enter in
# the Hearth app. Its pairing lives in Chromium's profile, so it survives
# reboots; the only change to that profile is the handover's one move.
#
# The steps are wrapped in main(), called on the last line, so a download cut
# short can't run half a script.

set -euo pipefail

main() {
  local url="" autologin=1 uninstall=0 helper=1 keep="" arg
  while [ $# -gt 0 ]; do
    arg="$1"
    shift
    case "$arg" in
      --no-autologin) autologin=0 ;;
      --uninstall) uninstall=1 ;;
      --helper) ;; # the default since D-617; kept for older instructions
      --no-helper) helper=0 ;;
      --keep)
        [ $# -gt 0 ] || die "--keep needs the Keep's address (host:port)"
        keep="$1"
        shift
        ;;
      -h|--help) usage; exit 0 ;;
      -*) die "unknown option: $arg (see --help)" ;;
      *) [ -z "$url" ] || die "one display address, please (got '$url' and '$arg')"; url="$arg" ;;
    esac
  done

  preflight
  if [ "$uninstall" = 1 ]; then
    do_uninstall
    return
  fi
  [ -n "$url" ] || { usage >&2; exit 2; }
  url="$(normalize_url "$url")"
  if [ -n "$keep" ]; then
    [[ "$keep" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || die "'$keep' doesn't look like a Keep address (expected e.g. 192.168.1.20:8120)"
  fi
  if [ "$helper" = 1 ] && ! helper_preflight; then
    helper=0
  fi
  if [ "$helper" = 0 ] && [ -n "$keep" ]; then
    warn "--keep is for the display helper; ignored without it"
  fi
  if [ "$helper" = 0 ] && [ -f "$HELPER_UNIT" ]; then
    warn "this box has the display helper from before, and it stays; to set up only a browser, run this with --uninstall first"
  fi

  say "Setting up this computer as a Hearth screen for $url"
  sudo -v || die "sudo is needed for the system settings"

  ensure_browser
  local kiosk_by_helper=0
  if [ "$helper" = 1 ]; then
    # keepcmd first: the helper runs the browser when it can (D-611).
    install_helper_tools
    if helper_runs_kiosk; then
      kiosk_by_helper=1
    else
      warn "this keepcmd can't run the browser yet; the bash launcher runs it until the next keepcmd release and a rerun of this"
    fi
  fi
  if [ "$kiosk_by_helper" = 1 ]; then
    handover_kiosk "$url"
  else
    write_launcher "$url"
    write_autostart
  fi
  migrate_old_kiosk_script
  if have raspi-config; then
    configure_raspi "$autologin"
  else
    note "Not Raspberry Pi OS: turn on automatic desktop login and turn off screen blanking in your desktop's settings, so the screen comes back by itself after a power cut."
  fi
  wifi_power_save_off
  check_reachable "$url"

  # The helper's service is restarted before the browser's supervisor
  # starts, so a rerun runs the keepcmd just installed (the service would
  # otherwise keep the old one running). A helper not yet paired pairs
  # after the browser opens instead: the screen shows its own code, and
  # the helper's code is claimed onto that screen.
  local service=0 opened=0
  if [ "$helper" = 1 ] && helper_paired; then
    note "The display helper is already paired (to pair it again: $HELPER_BIN display helper pair $url)."
    run_helper_service
    service=1
  fi
  if [ "$kiosk_by_helper" = 1 ] && start_kiosk; then
    opened=1
  fi
  if [ "$helper" = 1 ] && [ "$service" = 0 ]; then
    if [ "$kiosk_by_helper" = 1 ] && [ "$opened" = 0 ]; then
      note "The display helper pairs once the screen is up: after the restart, log in on the screen (autologin does it) and run this again."
    elif pair_helper "$url" "$keep"; then
      run_helper_service
      service=1
    else
      warn "the display helper isn't paired; run this again when the Keep is reachable (the screen itself is set up)"
    fi
  fi
  finish "$opened"
}

usage() {
  cat <<'EOF'
Usage: kiosk-install.sh <display-address> [--no-autologin] [--keep <host:port> | --no-helper]
       kiosk-install.sh --uninstall

  <display-address>  the address the Hearth app shows for the display,
                     e.g. http://192.168.1.20:8090
  --no-autologin     leave the login settings alone
  --no-helper        only a browser: skip the display helper, which is
                     otherwise set up (screen power over HDMI-CEC, camera
                     snapshots, and the browser itself: reopened after a
                     crash, restarted when stuck, restartable from the
                     app). The helper installs keepcmd, v4l-utils and
                     ffmpeg, and pairs with the Keep. Rerun this on a box
                     set up before to hand the browser over; the screen
                     stays paired. (--helper, from older instructions, is
                     the default and changes nothing.)
  --keep <host:port> the Keep's address for the helper, when the display
                     isn't served by the Keep itself
  --uninstall        stop opening the display on login and remove what this
                     installed (the screen's pairing is kept in Chromium;
                     keepcmd and the helper's pairing are kept too)
EOF
}

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

LAUNCHER="$HOME/.local/bin/hearth-kiosk"
CONF_DIR="$HOME/.config/hearth-kiosk"
AUTOSTART="$HOME/.config/autostart/hearth-kiosk.desktop"
WIFI_UNIT="/etc/systemd/system/hearth-kiosk-wifi-powersave.service"
HELPER_BIN="$HOME/.local/bin/keepcmd"
HELPER_UNIT_NAME="keepcmd-display-helper.service"
HELPER_UNIT="$HOME/.config/systemd/user/$HELPER_UNIT_NAME"
KEEPCMD_INSTALLER="${KEEPCMD_INSTALLER:-https://get.keepcmd.com/install.sh}"
WIFI_HELPER="/usr/local/sbin/hearth-kiosk-wifi-powersave"
NM_CONF="/etc/NetworkManager/conf.d/hearth-kiosk-wifi-powersave.conf"

preflight() {
  [ "$(uname -s)" = Linux ] || die "this sets up a Linux screen (Raspberry Pi OS, Debian, Ubuntu)"
  [ "$(id -u)" -ne 0 ] || die "run this as the user the screen logs in as, not as root (it uses sudo where it needs to)"
  have apt-get || die "this needs a Debian-family system (Raspberry Pi OS, Debian, Ubuntu)"
  have sudo || die "sudo is needed"
  have curl || die "curl is needed"
}

# normalize_url accepts only http(s)://host[:port] (an optional trailing slash is
# dropped). The address is stored in a config file and passed to the browser as
# one argument, never evaluated, but a strict shape still keeps a typo from
# turning into something surprising.
normalize_url() {
  local u="${1%/}"
  [[ "$u" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] ||
    die "'$1' doesn't look like a display address (expected e.g. http://192.168.1.20:8090)"
  printf '%s' "$u"
}

ensure_browser() {
  if have chromium-browser || have chromium; then
    return
  fi
  say "Installing Chromium"
  sudo apt-get update -qq
  # Raspberry Pi OS Bullseye calls it chromium-browser; Bookworm and Debian call
  # it chromium.
  sudo apt-get install -y chromium-browser 2>/dev/null || sudo apt-get install -y chromium ||
    die "couldn't install Chromium"
}

write_launcher() {
  say "Installing the screen launcher ($LAUNCHER)"
  mkdir -p "$(dirname "$LAUNCHER")" "$CONF_DIR"
  printf '%s\n' "$1" >"$CONF_DIR/url"
  cat >"$LAUNCHER" <<'LAUNCHER'
#!/usr/bin/env bash
# Opens the Hearth display full-screen and keeps it open. Installed by the Hearth
# kiosk installer, which starts it on login; the address is in
# ~/.config/hearth-kiosk/url.
set -u
URL="$(head -n1 "$HOME/.config/hearth-kiosk/url" 2>/dev/null || true)"
[ -n "$URL" ] || { echo "hearth-kiosk: no display address in ~/.config/hearth-kiosk/url" >&2; exit 1; }

# One at a time: login can start this more than once (e.g. an older autostart
# entry), and two copies would fight over the browser.
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/hearth-kiosk.lock"
flock -n 9 || exit 0

BROWSER="$(command -v chromium-browser || command -v chromium)"
PREFS="$HOME/.config/chromium/Default/Preferences"

# X11 blanks the screen by itself unless told not to (Wayland is handled by the
# installer's raspi-config step).
if [ "${XDG_SESSION_TYPE:-}" = x11 ] && command -v xset >/dev/null; then
  xset s off; xset -dpms; xset s noblank
fi

while true; do
  # Wait until the display answers. After a power cut this computer often boots
  # before the one serving the display, and a page that never loaded can't
  # retry by itself: Chromium's error page doesn't.
  until curl -fsS -o /dev/null --max-time 5 "$URL/"; do sleep 5; done

  # Clear Chromium's "didn't shut down cleanly" state, so a power cut doesn't
  # leave a restore prompt nobody is there to dismiss.
  [ -f "$PREFS" ] && sed -i 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[^"]*"/"exit_type":"Normal"/' "$PREFS"

  # Never --incognito: the screen's pairing lives in this profile.
  "$BROWSER" \
    --kiosk --noerrdialogs --disable-infobars --no-first-run \
    --disable-session-crashed-bubble --disable-features=Translate \
    --check-for-update-interval=31536000 \
    "$URL" && break   # closed on purpose (Alt+F4): stay at the desktop

  sleep 5             # crashed or killed: wait for the display again, reopen
done
LAUNCHER
  chmod 0755 "$LAUNCHER"
}

# write_autostart [command]: the desktop's autostart entry, running the
# launcher, or the helper's kiosk command (D-611).
write_autostart() {
  local exec_line="${1:-$LAUNCHER}"
  say "Starting it when you log in"
  mkdir -p "$(dirname "$AUTOSTART")"
  cat >"$AUTOSTART" <<EOF
[Desktop Entry]
Type=Application
Name=Hearth display
Comment=Opens the Hearth display full-screen
Exec=$exec_line
X-GNOME-Autostart-enabled=true
EOF
}

# The setup guide used to have people write ~/kiosk.sh and start it from their
# desktop's autostart. Point it at the launcher, so whichever entry starts it
# runs the same thing (the launcher's lock keeps it to one copy).
migrate_old_kiosk_script() {
  local old="$HOME/kiosk.sh"
  [ -f "$old" ] || return 0
  grep -q 'hearth-kiosk' "$old" 2>/dev/null && return 0
  cp "$old" "$old.bak"
  printf '#!/usr/bin/env bash\n# Replaced by the Hearth kiosk installer (your old script is ~/kiosk.sh.bak).\nexec %s\n' "$LAUNCHER" >"$old"
  chmod 0755 "$old"
  note "Your old ~/kiosk.sh now starts the new launcher (saved as ~/kiosk.sh.bak)."
}

configure_raspi() {
  if [ "$1" = 1 ]; then
    say "Logging in to the desktop automatically"
    sudo raspi-config nonint do_boot_behaviour B4 || warn "couldn't turn on desktop autologin; set it in raspi-config → System Options → Boot / Auto Login"
  fi
  say "Turning off screen blanking"
  # raspi-config's nonint toggles take 0 = on, 1 = off.
  sudo raspi-config nonint do_blanking 1 || warn "couldn't turn off screen blanking; set it in raspi-config → Display Options → Screen Blanking"
}

wifi_power_save_off() {
  local ifaces=() i
  for i in /sys/class/net/*; do
    [ -d "$i/wireless" ] && ifaces+=("$(basename "$i")")
  done
  [ "${#ifaces[@]}" -gt 0 ] || return 0
  say "Turning off Wi-Fi power saving"
  have iw || sudo apt-get install -y iw >/dev/null || { warn "couldn't install iw; Wi-Fi power saving left on"; return 0; }
  for i in "${ifaces[@]}"; do sudo iw dev "$i" set power_save off 2>/dev/null || true; done
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    # NetworkManager turns it back on at every reconnect unless told otherwise
    # (2 = disable).
    printf '[connection]\nwifi.powersave = 2\n' | sudo tee "$NM_CONF" >/dev/null
  fi
  # A script, not an inline ExecStart loop: systemd expands $ in ExecStart itself.
  sudo tee "$WIFI_HELPER" >/dev/null <<'HELPER'
#!/bin/sh
# Turns off Wi-Fi power saving on every wireless interface (Hearth display).
for i in /sys/class/net/*; do
  [ -d "$i/wireless" ] && iw dev "$(basename "$i")" set power_save off
done
exit 0
HELPER
  sudo chmod 0755 "$WIFI_HELPER"
  sudo tee "$WIFI_UNIT" >/dev/null <<EOF
[Unit]
Description=Turn off Wi-Fi power saving for the Hearth display
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$WIFI_HELPER

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable --quiet hearth-kiosk-wifi-powersave.service
}

# helper_preflight: the helper is keepcmd, built for 64-bit ARM and x86-64,
# run as a systemd user service. Without either, the screen is set up with
# the bash launcher, as with --no-helper.
helper_preflight() {
  case "$(uname -m)" in
    aarch64|arm64|x86_64|amd64) ;;
    *)
      warn "the display helper needs a 64-bit system (64-bit Raspberry Pi OS); this one is $(uname -m). Setting up the browser alone (--no-helper)."
      return 1
      ;;
  esac
  if ! have systemctl; then
    warn "the display helper runs as a systemd user service, and this system has no systemctl. Setting up the browser alone (--no-helper)."
    return 1
  fi
}

HELPER_REGROUPED=0

# install_helper_tools installs the helper's packages and keepcmd (or
# updates keepcmd on a rerun), and adds the user to the video group.
install_helper_tools() {
  say "Installing the display helper's tools (v4l-utils, ffmpeg)"
  sudo apt-get update -qq
  sudo apt-get install -y v4l-utils ffmpeg >/dev/null || die "couldn't install v4l-utils and ffmpeg"

  # Keep Cmd's own installer: it checks the download against the signed
  # release feed, and has keepcmd check the chain again before installing it.
  say "Installing keepcmd ($HELPER_BIN)"
  curl -fsSL --proto '=https' --tlsv1.2 "$KEEPCMD_INSTALLER" | KEEPCMD_INSTALL_DIR="$(dirname "$HELPER_BIN")" sh >/dev/null ||
    die "couldn't install keepcmd (see $KEEPCMD_INSTALLER)"

  # The HDMI-CEC adapter and the camera belong to the video group.
  if ! id -nG | tr ' ' '\n' | grep -qx video; then
    say "Adding $(id -un) to the video group (the camera and HDMI-CEC)"
    sudo usermod -aG video "$(id -un)"
    HELPER_REGROUPED=1
  fi
}

# pair_helper pairs the helper with the Keep: it shows a code and waits
# for someone to claim it onto the screen.
pair_helper() {
  local url="$1" keep="$2"
  say "Pairing the display helper with your Keep"
  note "First add the screen, if it isn't yet: claim the code it shows (Hearth app: Devices → Add a screen; or on the Keep, keepcmd display claim <code> --name <name>)."
  note "Then claim the helper's code below onto that screen, on the Keep."
  local pair=("$HELPER_BIN" display helper pair "$url")
  [ -z "$keep" ] || pair+=(--keep "$keep")
  "${pair[@]}"
}

# run_helper_service writes the helper's user service and (re)starts it.
# Restart, not just start: on a rerun the service is already running the
# keepcmd from before, and the one just installed must replace it.
run_helper_service() {
  say "Running the display helper as a service ($HELPER_UNIT_NAME)"
  mkdir -p "$(dirname "$HELPER_UNIT")"
  cat >"$HELPER_UNIT" <<UNIT
[Unit]
Description=Keep Cmd display helper (screen power, camera snapshots and the screen's browser)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$HELPER_BIN display helper
# It exits to restart after updating itself; status 3 means it isn't
# paired (its screen was removed), so it stays down until it's paired again.
Restart=always
RestartSec=30
RestartPreventExitStatus=3

[Install]
WantedBy=default.target
UNIT
  # Started at boot, before anyone logs in.
  sudo loginctl enable-linger "$(id -un)" || warn "couldn't turn on lingering; the helper starts when you log in"
  systemctl --user daemon-reload
  systemctl --user enable --quiet "$HELPER_UNIT_NAME"
  if [ "$HELPER_REGROUPED" = 1 ]; then
    # The user's service manager has the groups from before; started now,
    # the helper couldn't reach the camera or the CEC adapter.
    note "The helper starts after the restart (the new group takes effect then)."
  elif systemctl --user restart "$HELPER_UNIT_NAME"; then
    note "The helper is running ($("$HELPER_BIN" version 2>/dev/null | head -n1 || true)): journalctl --user -u $HELPER_UNIT_NAME"
  else
    warn "the display helper didn't start; see journalctl --user -u $HELPER_UNIT_NAME"
  fi
  note "What it found: $HELPER_BIN display helper detect"
}

# helper_paired: a rerun keeps the helper's pairing (pairing again would
# unpair it until someone claims a new code).
helper_paired() {
  grep -q '"paired": *true' "$HOME/.keepcmd/display-helper.json" 2>/dev/null
}

# helper_runs_kiosk: the installed keepcmd has `display helper kiosk`
# (D-611); one from before says "Usage" and fails.
helper_runs_kiosk() {
  "$HELPER_BIN" display helper kiosk --help >/dev/null 2>&1
}

# stop_kiosk_browsers ends the old launcher, a running supervisor and every
# kiosk browser of this user (SIGTERM, then SIGKILL after 15 seconds), so
# the profile is free to move and the supervisor starts fresh.
stop_kiosk_browsers() {
  local uid i
  uid="$(id -u)"
  pkill -u "$uid" -f "$LAUNCHER" 2>/dev/null || true
  pkill -u "$uid" -f "$HELPER_BIN display helper kiosk" 2>/dev/null || true
  pkill -u "$uid" -f -- 'chrom.*--kiosk' 2>/dev/null || true
  for i in $(seq 1 15); do
    pgrep -u "$uid" -f -- 'chrom.*--kiosk' >/dev/null 2>&1 || return 0
    sleep 1
  done
  pkill -KILL -u "$uid" -f -- 'chrom.*--kiosk' 2>/dev/null || true
  sleep 1
}

# write_kiosk_launcher points the old launcher's path at the helper, so
# other entries that start it (a labwc or wayfire autostart line,
# ~/kiosk.sh) run the new command.
write_kiosk_launcher() {
  mkdir -p "$(dirname "$LAUNCHER")"
  {
    printf '#!/usr/bin/env bash\n'
    printf '# The display helper runs the screen browser now (Hearth kiosk installer).\n'
    printf 'exec %q display helper kiosk "$@"\n' "$HELPER_BIN"
  } >"$LAUNCHER"
  chmod 0755 "$LAUNCHER"
}

# handover_kiosk moves the browser to the helper (D-615): stops the old
# launcher and its browser, saves the address and moves the profile
# (`keepcmd display helper kiosk setup`), and points the autostart entry
# and the old launcher's path at `keepcmd display helper kiosk`.
handover_kiosk() {
  say "Handing the browser over to the display helper"
  stop_kiosk_browsers
  mkdir -p "$CONF_DIR"
  # Kept for a supervisor from before the address was in the helper's state.
  printf '%s\n' "$1" >"$CONF_DIR/url"
  "$HELPER_BIN" display helper kiosk setup "$1" ||
    die "couldn't move the browser's profile; close Chromium and run this again"
  write_kiosk_launcher
  write_autostart "$HELPER_BIN display helper kiosk"
}

# start_kiosk starts the supervisor now (detached, as from SSH), so no
# reboot is needed. With no desktop session yet, the autostart starts it at
# the next login.
start_kiosk() {
  if "$HELPER_BIN" display helper kiosk --detach; then
    note "The display helper runs the screen's browser: $HELPER_BIN display helper kiosk --status"
  else
    note "The display helper opens the browser when the desktop session starts (after the restart)."
    return 1
  fi
}

check_reachable() {
  if curl -fsS -o /dev/null --max-time 5 "$1/"; then
    note "The display at $1 answered."
  else
    warn "the display at $1 didn't answer just now. The screen will wait for it, but check the address in the Hearth app (Hosts) and that the computer running the display is on."
  fi
}

# finish [opened]: opened is 1 when the browser is already up.
finish() {
  say "Done."
  if [ "${1:-0}" = 1 ] && [ "$HELPER_REGROUPED" = 0 ]; then
    note "The screen is up; no restart needed (a restart checks it comes back by itself: sudo reboot)."
  else
    note "Restart to start the screen:  sudo reboot"
  fi
  note "A new screen shows a code: add it in the Hearth app (Devices → Add a screen)."
  note "To change the address, run this again with the new one. To undo: --uninstall"
}

do_uninstall() {
  say "Removing the Hearth screen setup"
  pkill -u "$(id -u)" -f "$LAUNCHER" 2>/dev/null || true
  # The helper's kiosk supervisor (D-611); its browser stays open until the
  # next restart, and its profile (the screen's pairing) is kept.
  pkill -u "$(id -u)" -f "$HELPER_BIN display helper kiosk" 2>/dev/null || true
  rm -f "$LAUNCHER" "$AUTOSTART"
  rm -rf "$CONF_DIR"
  if [ -f "$HOME/kiosk.sh.bak" ] && grep -q 'hearth-kiosk' "$HOME/kiosk.sh" 2>/dev/null; then
    mv "$HOME/kiosk.sh.bak" "$HOME/kiosk.sh"
    note "Restored your old ~/kiosk.sh."
  fi
  if [ -f "$WIFI_UNIT" ] || [ -f "$NM_CONF" ]; then
    sudo systemctl disable --quiet hearth-kiosk-wifi-powersave.service 2>/dev/null || true
    sudo rm -f "$WIFI_UNIT" "$WIFI_HELPER" "$NM_CONF"
    sudo systemctl daemon-reload
  fi
  if [ -f "$HELPER_UNIT" ]; then
    systemctl --user disable --now --quiet "$HELPER_UNIT_NAME" 2>/dev/null || true
    rm -f "$HELPER_UNIT"
    systemctl --user daemon-reload 2>/dev/null || true
    note "Stopped the display helper. keepcmd and its pairing (~/.keepcmd/display-helper.json) are kept; remove them to forget it."
  fi
  note "Left as they were: automatic login, screen blanking, and Chromium (with the screen's pairing; ~/.local/share/keepcmd/kiosk/chromium once the helper ran it)."
}

main "$@"
