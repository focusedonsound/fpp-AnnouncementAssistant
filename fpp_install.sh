#!/bin/bash
set -euo pipefail

PLUGIN_NAME="Announcement Assistant (Audio Ducking)"
PLUGIN_ID="AnnouncementAssistant"

# FPP Plugin Manager may pass these as args like: FPPDIR=/opt/fpp SRCDIR=... PLUGINDIR=...
FPPDIR="${FPPDIR:-}"
SRCDIR="${SRCDIR:-}"
PLUGINDIR="${PLUGINDIR:-}"

# Where FPP stores persistent config on real installs
CFG_DIR="/home/fpp/media/config"
CFG_FILE="${CFG_DIR}/announcementassistant.json"

# Defaults
APPLY_48K=1          # optional tweak; default ON
PIN_FPP_PULSE=1      # recommended; default ON

log() { echo "[$PLUGIN_ID] $*"; }

usage() {
  cat <<EOF
Usage: ./fpp_install.sh [options] [FPPDIR=/opt/fpp SRCDIR=... PLUGINDIR=...]

Options:
  --no-48k        Do NOT modify /etc/pulse/daemon.conf sample rate (default is to set 48k)
  --force-48k     Force set /etc/pulse/daemon.conf sample rate to 48k (same as default)
  --no-pin-fpp    Do NOT create /home/fpp/.config/pulse/client.conf (recommended to keep ON)
  -h, --help      Show this help

Notes:
  - This installer runs a system-wide PulseAudio with socket: /run/pulse/native
  - It validates the socket exists after restart (otherwise announcements will fail silently)
  - FPP Plugin Manager may pass FPPDIR=/opt/fpp style arguments; these are accepted.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-48k) APPLY_48K=0; shift ;;
      --force-48k) APPLY_48K=1; shift ;;
      --no-pin-fpp) PIN_FPP_PULSE=0; shift ;;
      -h|--help) usage; exit 0 ;;
      *=*)
        # Accept KEY=VALUE args (FPP Plugin Manager uses these)
        # Only export valid shell variable names to be safe.
        key="${1%%=*}"
        val="${1#*=}"
        if [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
          export "$key=$val"
          # Capture common FPP vars (optional; helpful for debugging)
          [[ "$key" == "FPPDIR" ]] && FPPDIR="$val"
          [[ "$key" == "SRCDIR" ]] && SRCDIR="$val"
          [[ "$key" == "PLUGINDIR" ]] && PLUGINDIR="$val"
        fi
        shift
        ;;
      *)
        log "ERROR: Unknown option: $1"
        usage
        exit 1
        ;;
    esac
  done
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    log "ERROR: fpp_install.sh must be run as root."
    exit 1
  fi
}

ensure_dir() {
  local d="$1"
  [[ -d "$d" ]] || mkdir -p "$d"
}

# FPP 10.x boxes run PipeWire (fpp-pipewire.service) as the system audio
# stack. Real, actual detection (a running service + its socket), not a
# version check - GStreamer/PipeWire availability doesn't line up cleanly
# with FPP major versions (same reasoning aa_play.sh's own probe uses).
PIPEWIRE_RUNTIME_DIR="/run/pipewire-fpp"
pipewire_present() {
  systemctl is-active --quiet fpp-pipewire.service 2>/dev/null && \
    [[ -S "${PIPEWIRE_RUNTIME_DIR}/pipewire-0" ]]
}

# Encore Radio and this plugin both expose the same /run/pulse/native
# socket, and each used to unconditionally tear down and rebuild it on
# every install/update - whichever ran last would `rm -rf /run/pulse` out
# from under the other, orphaning its still-running bridge process. Reuse
# an existing socket instead, same as Encore Radio already does - but
# check it's actually alive (a real pactl round trip), not just that the
# file exists: a stale file left by a crashed instance must still be
# replaced, a healthy one owned by the other plugin must not be torn down.
pulse_bridge_alive() {
  [[ -S /run/pulse/native ]] || return 1
  timeout 3 env PULSE_SERVER=unix:/run/pulse/native pactl info >/dev/null 2>&1
}

install_pkgs_if_missing() {
  local missing=0
  # Debian's `pipewire-alsa` package - the ALSA shim that routes ordinary
  # ALSA apps (including fppd's own show audio) through PipeWire - has a
  # hard `Conflicts: pulseaudio` in its own package metadata. Installing
  # the real `pulseaudio` package unconditionally forces apt to REMOVE
  # pipewire-alsa, silently breaking ALSA-via-PipeWire for everything else
  # on the box (reported by a real user: "installing pulseaudio breaks
  # pipewire" - and on real hardware, THIS plugin's install was what
  # actually triggered it, before Encore Radio even ran). `pipewire-pulse`
  # provides the identical PulseAudio wire protocol without that conflict
  # (verified: no Conflicts/Breaks against pipewire-alsa, dry-run install
  # removes nothing) - use it instead on PipeWire boxes, as our own
  # dedicated instance. See install_pipewire_pulse_bridge().
  local pulse_server_pkg="pulseaudio"
  pipewire_present && pulse_server_pkg="pipewire-pulse"
  local pkgs=(
    "$pulse_server_pkg"
    pulseaudio-utils
    libasound2-plugins
    alsa-utils
  )
  if pipewire_present; then
    # Repair, not just prevent (ported from fpp-EncoreRadio issue #5 - the
    # identical exposure exists here): a box hit by the real-pulseaudio/
    # pipewire-alsa conflict before this plugin's own PipeWire detection
    # existed is still sitting there with pipewire-alsa missing today.
    # Nothing currently installed makes that obvious - PipeWire itself,
    # fppd, and this plugin's own bridge all keep working fine regardless;
    # only ALSA-via-PipeWire clients silently break. This is a straight
    # dpkg -s check feeding the same install step below, so repair is just
    # "ask for it every run" - a no-op once it's actually present.
    # pipewire-audio-client-libraries has zero files of its own (confirmed
    # on real hardware: dpkg -L lists only its own doc/changelog) - a
    # transitional package that just depends on pipewire-alsa, included
    # here to leave dpkg's own state clean, not because it does anything.
    pkgs+=(pipewire-alsa pipewire-audio-client-libraries)
  fi

  for p in "${pkgs[@]}"; do
    if ! dpkg -s "$p" >/dev/null 2>&1; then
      missing=1
      break
    fi
  done

  if [[ "$missing" -eq 1 ]]; then
    log "Installing required packages (${pulse_server_pkg} + ALSA pulse plugin)…"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends "${pkgs[@]}"
  else
    log "Required packages already installed."
  fi
}

ensure_users_in_audio_group() {
  if id -u pulse >/dev/null 2>&1; then
    usermod -aG audio pulse || true
  fi

  if id -u fpp >/dev/null 2>&1; then
    usermod -aG audio fpp || true
  fi
}

install_pulse_system_pa() {
  local pulse_dir="/etc/pulse"
  local system_pa="${pulse_dir}/system.pa"

  ensure_dir "$pulse_dir"

  if [[ -f "$system_pa" && ! -f "${system_pa}.aa.bak" ]]; then
    cp -a "$system_pa" "${system_pa}.aa.bak"
    log "Backed up existing system.pa to system.pa.aa.bak"
  fi

  cat > "$system_pa" <<'EOF'
### Announcement Assistant system PulseAudio config
### Creates a local unix socket at /run/pulse/native for mixing/ducking use.

.nofail

# Local unix socket all local processes can connect to
# NOTE: Keep arguments minimal for compatibility across PulseAudio builds.
load-module module-native-protocol-unix auth-anonymous=1 socket=/run/pulse/native

# Detect ALSA devices
load-module module-udev-detect

# Always have a sink (prevents “no sink” edge cases)
load-module module-always-sink

# Nice defaults (safe if missing)
load-module module-stream-restore
load-module module-device-restore
load-module module-default-device-restore
EOF

  # Upgrade-proofing: strip socket_mode if an older install left it behind.
  sed -i -E 's/[[:space:]]+socket_mode=[0-9]+//g' "$system_pa"

  chmod 644 "$system_pa"
  log "Installed /etc/pulse/system.pa"
}

ensure_pulse_48k_daemon_conf() {
  local pulse_dir="/etc/pulse"
  local daemon_conf="${pulse_dir}/daemon.conf"

  ensure_dir "$pulse_dir"

  if [[ -f "$daemon_conf" && ! -f "${daemon_conf}.aa.bak" ]]; then
    cp -a "$daemon_conf" "${daemon_conf}.aa.bak"
    log "Backed up existing daemon.conf to daemon.conf.aa.bak"
  fi

  [[ -f "$daemon_conf" ]] || : > "$daemon_conf"

  if grep -qE '^[[:space:]]*default-sample-rate[[:space:]]*=' "$daemon_conf"; then
    sed -i -E 's|^[[:space:]]*default-sample-rate[[:space:]]*=.*|default-sample-rate = 48000|' "$daemon_conf"
  else
    echo 'default-sample-rate = 48000' >> "$daemon_conf"
  fi

  if grep -qE '^[[:space:]]*alternate-sample-rate[[:space:]]*=' "$daemon_conf"; then
    sed -i -E 's|^[[:space:]]*alternate-sample-rate[[:space:]]*=.*|alternate-sample-rate = 48000|' "$daemon_conf"
  else
    echo 'alternate-sample-rate = 48000' >> "$daemon_conf"
  fi

  chmod 644 "$daemon_conf" || true
  log "Ensured /etc/pulse/daemon.conf sample rate is 48000 Hz"
}

install_systemd_service_if_available() {
  if ! command -v systemctl >/dev/null 2>&1; then
    log "systemctl not found; skipping systemd service install."
    return 0
  fi

  local svc="/etc/systemd/system/announcementassistant-pulse.service"

  cat > "$svc" <<'EOF'
[Unit]
Description=Announcement Assistant - PulseAudio (system) for audio mixing/ducking
After=sound.target

[Service]
Type=simple

# /run is tmpfs; ensure pulse runtime dirs exist each boot with correct ownership
ExecStartPre=/usr/bin/install -d -o pulse -g pulse -m 0755 /run/pulse
ExecStartPre=/usr/bin/install -d -o pulse -g pulse -m 0700 /run/pulse/.config
ExecStartPre=/usr/bin/install -d -o pulse -g pulse -m 0700 /run/pulse/.config/pulse
ExecStartPre=/bin/sh -c 'touch /home/fpp/media/logs/plugin-fpp-AnnouncementAssistant.log && chown pulse:pulse /home/fpp/media/logs/plugin-fpp-AnnouncementAssistant.log'

ExecStart=/usr/bin/pulseaudio --system -nF /etc/pulse/system.pa --disallow-exit --exit-idle-time=-1 --log-target=file:/home/fpp/media/logs/plugin-fpp-AnnouncementAssistant.log

# Ensure local clients (fppd + plugin scripts) can connect to the socket.
# Group audio + 0660, not 0666 (Plugin Guidelines §2.4: never loosen
# device permissions) - the bridge runs as root and fppd-launched scripts
# are root too, so any process actually needing this socket is either
# root (unrestricted regardless) or in the audio group already
# (ensure_users_in_audio_group(), above in this script) - 0666 would let
# any local user or process play through, or record from, the system
# audio server, not just plugins that have a legitimate reason to.
ExecStartPost=/bin/sh -c 'chgrp audio /run/pulse/native && chmod 0660 /run/pulse/native || true'

Restart=on-failure
RestartSec=1

[Install]
WantedBy=multi-user.target
EOF

  chmod 644 "$svc"
  systemctl daemon-reload
  systemctl enable announcementassistant-pulse.service

  # Force a clean restart so updated system.pa takes effect and /run/pulse/native is created.
  systemctl stop announcementassistant-pulse.service 2>/dev/null || true
  pkill -u pulse pulseaudio 2>/dev/null || true
  rm -rf /run/pulse
  systemctl start announcementassistant-pulse.service
  sleep 1

  if [[ ! -S /run/pulse/native ]]; then
    log "ERROR: Pulse socket /run/pulse/native was not created. Announcements will not work."
    log "Last journal lines:"
    journalctl -u announcementassistant-pulse.service -b --no-pager | tail -n 60 || true
    exit 1
  fi

  log "Enabled and started announcementassistant-pulse.service"
}

# PipeWire boxes: run our OWN pipewire-pulse instance rather than the real
# `pulseaudio` package. Runs as root, matching FPP's own PipeWire-to-Pulse
# bridge (fpp-pipewire-pulse.service) - confirmed with strace that FPP's
# real PipeWire graph socket (/run/pipewire-fpp/pipewire-0) is root:audio
# mode 0755, group-readable but NOT group-writable, and AF_UNIX connect()
# requires write permission on the socket inode, so no unprivileged
# process can join that graph as a client at all; that's a property of
# FPP's own fpp-pipewire.service, not fixable from a plugin install
# script. Exposes the exact same /run/pulse/native socket path the legacy
# path below uses, so Encore Radio's "socket already present, reuse it"
# check keeps working either way, regardless of which plugin runs first.
install_pipewire_pulse_bridge() {
  log "PipeWire detected - setting up our own pipewire-pulse instance (not real pulseaudio, which conflicts with pipewire-alsa)."

  local svc="/etc/systemd/system/announcementassistant-pulse.service"
  cat > "$svc" <<EOF
[Unit]
Description=Announcement Assistant - PipeWire PulseAudio-compatible bridge for audio mixing/ducking
After=sound.target fpp-pipewire.service
Requires=fpp-pipewire.service

[Service]
Type=simple
Environment=PIPEWIRE_RUNTIME_DIR=${PIPEWIRE_RUNTIME_DIR}
Environment=XDG_RUNTIME_DIR=${PIPEWIRE_RUNTIME_DIR}
Environment=PULSE_RUNTIME_PATH=/run/pulse
ExecStartPre=/usr/bin/install -d -o pulse -g pulse -m 0755 /run/pulse
ExecStartPre=/bin/sh -c 'touch /home/fpp/media/logs/plugin-fpp-AnnouncementAssistant.log && chown pulse:pulse /home/fpp/media/logs/plugin-fpp-AnnouncementAssistant.log'
ExecStart=/usr/bin/pipewire-pulse
# Group audio + 0660, not 0666 - see the identical real-pulseaudio unit
# above for why.
ExecStartPost=/bin/sh -c 'for i in 1 2 3 4 5 6 7 8 9 10; do [ -S /run/pulse/native ] && break; sleep 0.2; done; chgrp audio /run/pulse/native && chmod 0660 /run/pulse/native || true'
Restart=on-failure
RestartSec=1

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$svc"
  systemctl daemon-reload
  systemctl enable announcementassistant-pulse.service

  systemctl stop announcementassistant-pulse.service 2>/dev/null || true
  pkill -u pulse pipewire-pulse 2>/dev/null || true
  rm -rf /run/pulse
  systemctl start announcementassistant-pulse.service
  sleep 1

  if [[ ! -S /run/pulse/native ]]; then
    log "ERROR: Pulse socket /run/pulse/native was not created. Announcements will not work."
    log "Last journal lines:"
    journalctl -u announcementassistant-pulse.service -b --no-pager | tail -n 60 || true
    exit 1
  fi

  log "Enabled and started announcementassistant-pulse.service (PipeWire bridge)"
}

pin_fpp_user_to_system_pulse() {
  if [[ "$PIN_FPP_PULSE" -ne 1 ]]; then
    log "Skipping fpp Pulse client pin (per --no-pin-fpp)"
    return 0
  fi

  if ! id -u fpp >/dev/null 2>&1; then
    return 0
  fi

  local d="/home/fpp/.config/pulse"
  ensure_dir "$d"

  cat > "${d}/client.conf" <<'EOF'
autospawn = no
default-server = unix:/run/pulse/native
EOF

  chown -R fpp:fpp "/home/fpp/.config" 2>/dev/null || true
  chmod 644 "${d}/client.conf" 2>/dev/null || true

  pkill -u fpp pulseaudio 2>/dev/null || true

  log "Pinned user 'fpp' Pulse client to system socket and disabled autospawn"
}

seed_default_config_if_missing() {
  ensure_dir "$CFG_DIR"

  # The Tune To renderer daemon (User=fpp) and the web UI preview endpoint
  # (Apache runs as fpp) both write into state/. fpp_install.sh runs as root,
  # so without this the dir is left root:root 0755 and every write fails with
  # "Could not write preview config." / a dead live preview. Own it to fpp and
  # make it group-writable so both paths can use it.
  local state_dir="/home/fpp/media/plugins/fpp-AnnouncementAssistant/state"
  ensure_dir "$state_dir"
  chown -R fpp:fpp "$state_dir" 2>/dev/null || true
  chmod 775 "$state_dir" 2>/dev/null || true

  # Persistent play-count store. plugindata/ survives a plugin update or
  # reinstall; the plugins/<name> checkout (and its state/ dir) does NOT -
  # it is wiped and re-cloned, which would reset the season's lifetime
  # totals. Create it fpp-owned + group-writable (the renderer/web run as
  # fpp, fppd Commands as root) and one-time migrate any counts left behind
  # in the old in-checkout location.
  local plugindata_dir="/home/fpp/media/plugindata/fpp-AnnouncementAssistant"
  ensure_dir "$plugindata_dir"
  chown -R fpp:fpp "$plugindata_dir" 2>/dev/null || true
  chmod 775 "$plugindata_dir" 2>/dev/null || true
  local old_counts="${state_dir}/aa_play_counts.json"
  local new_counts="${plugindata_dir}/aa_play_counts.json"
  if [[ -f "$old_counts" && ! -f "$new_counts" ]]; then
    cp -a "$old_counts" "$new_counts" 2>/dev/null || true
    chown fpp:fpp "$new_counts" 2>/dev/null || true
    log "Migrated play counts to persistent location: $new_counts"
  fi

  if [[ ! -f "$CFG_FILE" ]]; then
    cat > "$CFG_FILE" <<'EOF'
{
  "duck": "25%",
  "buttons": [
    { "label": "Announcement 1", "file": "" },
    { "label": "Announcement 2", "file": "" },
    { "label": "Announcement 3", "file": "" },
    { "label": "Announcement 4", "file": "" },
    { "label": "Announcement 5", "file": "" },
    { "label": "Announcement 6", "file": "" }
  ]
}
EOF
    chown fpp:fpp "$CFG_FILE" 2>/dev/null || true
    chmod 664 "$CFG_FILE" || true
    log "Created default config: $CFG_FILE"
  else
    log "Config already exists: $CFG_FILE"
  fi

  chown fpp:fpp "$CFG_FILE" 2>/dev/null || true
  chmod 664 "$CFG_FILE" 2>/dev/null || true
}

fix_plugin_script_perms() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

  if [[ -d "${here}/scripts" ]]; then
    chmod 775 "${here}/scripts"/*.sh 2>/dev/null || true
  fi

  log "Ensured plugin script permissions."
}

# ── Tune To (matrix sign) renderer ─────────────────────────────────────────
# Optional feature; its failures are non-fatal to the audio install.
install_tuneto_deps() {
  if dpkg -s python3-pil >/dev/null 2>&1; then
    log "python3-pil (Pillow) already installed."
    return 0
  fi
  log "Installing python3-pil (Pillow) for the Tune To renderer…"
  export DEBIAN_FRONTEND=noninteractive
  if ! apt-get install -y --no-install-recommends python3-pil >/dev/null 2>&1; then
    apt-get update -y >/dev/null 2>&1 || true
    apt-get install -y --no-install-recommends python3-pil \
      || log "WARN: python3-pil install failed; Tune To rendering is unavailable until it is installed."
  fi
}

# Only when the user has actually selected a Local sensor in the Tune To tab:
# install the matching CircuitPython lib and grant GPIO/I2C access. Weather
# via Open-Meteo needs none of this (pure HTTP from the renderer). Best-effort.
install_tuneto_sensor_support() {
  local cfg="/home/fpp/media/config/tuneto.json"
  [[ -f "$cfg" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local src stype
  src="$(python3 -c 'import json;print(json.load(open("/home/fpp/media/config/tuneto.json")).get("environment",{}).get("source",""))' 2>/dev/null || echo "")"
  [[ "$src" == "sensor" ]] || return 0
  stype="$(python3 -c 'import json;print(json.load(open("/home/fpp/media/config/tuneto.json")).get("environment",{}).get("sensor",{}).get("type","DHT22"))' 2>/dev/null || echo "DHT22")"

  log "Tune To Local sensor selected (${stype}); installing sensor support…"
  for g in gpio i2c; do
    getent group "$g" >/dev/null 2>&1 && usermod -aG "$g" fpp 2>/dev/null || true
  done
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y --no-install-recommends i2c-tools >/dev/null 2>&1 || true

  local lib="adafruit-circuitpython-dht"
  [[ "$stype" == "BME280" ]] && lib="adafruit-circuitpython-bme280"
  # Newer Debian needs --break-system-packages for a system pip install (PEP 668).
  if ! pip3 install --break-system-packages "$lib" >/dev/null 2>&1; then
    pip3 install "$lib" >/dev/null 2>&1 \
      || log "WARN: could not install ${lib}; Tune To sensor readings will be unavailable."
  fi
}

install_tuneto_service() {
  if ! command -v systemctl >/dev/null 2>&1; then
    log "systemctl not found; skipping Tune To renderer service (configure-only)."
    return 0
  fi
  local here svc unit
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  unit="${here}/announcementassistant-tuneto.service"
  svc="/etc/systemd/system/announcementassistant-tuneto.service"
  if [[ ! -f "$unit" ]]; then
    log "WARN: Tune To service unit not found in plugin dir; skipping."
    return 0
  fi
  cp -f "$unit" "$svc"
  chmod 644 "$svc"
  systemctl daemon-reload
  systemctl enable announcementassistant-tuneto.service 2>/dev/null || true
  # restart (not start) so an update reloads the new renderer code.
  systemctl restart announcementassistant-tuneto.service 2>/dev/null \
    || log "WARN: could not start Tune To renderer service (check: journalctl -u announcementassistant-tuneto)."
  log "Installed Tune To renderer service (announcementassistant-tuneto.service)."
}

post_install_notes() {
  cat <<EOF

[$PLUGIN_ID] Install complete.

Next steps in FPP UI:
  1) Set Audio Output Device to: pulse
  2) Restart fppd

Notes:
  - PulseAudio system socket: /run/pulse/native
  - Announcement audio files should be placed in: /home/fpp/media/music
  - 48kHz tweak: $(pipewire_present && echo "N/A (PipeWire path - daemon.conf isn't read)" || { [[ "$APPLY_48K" -eq 1 ]] && echo "ENABLED" || echo "DISABLED"; })

EOF
}

main() {
  parse_args "$@"
  need_root
  log "Installing ${PLUGIN_NAME}…"

  if [[ -n "${FPPDIR}" || -n "${SRCDIR}" || -n "${PLUGINDIR}" ]]; then
    log "FPP installer context: FPPDIR=${FPPDIR:-<unset>} SRCDIR=${SRCDIR:-<unset>} PLUGINDIR=${PLUGINDIR:-<unset>}"
  fi

  install_pkgs_if_missing
  ensure_users_in_audio_group

  if pulse_bridge_alive; then
    log "System PulseAudio socket already present and responding (/run/pulse/native) - reusing it, not rebuilding."
  elif pipewire_present; then
    install_pipewire_pulse_bridge
  else
    install_pulse_system_pa

    if [[ "$APPLY_48K" -eq 1 ]]; then
      ensure_pulse_48k_daemon_conf
    else
      log "Skipping 48kHz daemon.conf tweak (per --no-48k)"
    fi

    install_systemd_service_if_available
  fi

  # Shared marker directory both this plugin and Encore Radio write a file
  # into (named after their own repoName) whenever either one depends on
  # /run/pulse/native - regardless of which one actually owns the systemd
  # unit serving it. See Encore Radio's fpp_install.sh for the full
  # rationale: "does my own unit file exist" answers "do I need to create
  # the bridge" but not "is anyone else still depending on it", which is
  # what fpp_uninstall.sh actually needs to check before tearing it down.
  mkdir -p /etc/fpp-plugins/pulse-bridge-owners 2>/dev/null || true
  chmod 755 /etc/fpp-plugins/pulse-bridge-owners 2>/dev/null || true
  : > /etc/fpp-plugins/pulse-bridge-owners/fpp-AnnouncementAssistant 2>/dev/null || true

  pin_fpp_user_to_system_pulse
  seed_default_config_if_missing
  fix_plugin_script_perms
  install_tuneto_deps
  install_tuneto_sensor_support
  install_tuneto_service
  post_install_notes

  # Signal FPP to restart fppd so newly registered commands hot-load
  set +u
  . "${FPPDIR:-/opt/fpp}/scripts/common" 2>/dev/null || true
  set -u
  setSetting restartFlag 1 2>/dev/null || true

  log "Done."
}

main "$@"
