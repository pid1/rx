#!/usr/bin/env bash
#
# Provisioning for a ClockworkPi uConsole (CM4) on Rex's Debian Bookworm image
# with the HackerGadgets AIO v2 board. See README.md in this directory for
# what it installs, key bindings, and post-install steps.
#
#   curl -fsSL pid1.space/rx | sudo bash
#
# pid1.space/rx redirects to rx.pid1.space, which Cloudflare deploys straight
# from this repository on every push. If it is unreachable, the raw URL still
# works:
#
#   curl -fsSL https://raw.githubusercontent.com/pid1/rx/main/setup.sh | sudo bash
#
# Flags must go through `bash -s --`; `| sudo bash --dry-run` hands the flag to
# bash instead of to this script:
#
#   ... | sudo bash -s -- --dry-run
#   ... | sudo bash -s -- --only sdr --skip lora
#   ... | sudo TS_AUTHKEY=tskey-auth-... bash -s -- --only tailscale
#
# Two constraints shape this file:
#
#   The body is wrapped in main() so a truncated download -- the pipe dropping
#   mid-transfer -- dies on an incomplete function definition instead of
#   executing half a script that rewrites config.txt.
#
#   stdin is the script itself, so nothing here may read from it. apt is fully
#   non-interactive; the escape hatch for a real prompt is `< /dev/tty`.
#
# Every step is idempotent: re-running is the intended way to use this as
# config management. A run that changes nothing writes nothing.

main() {
  set -euo pipefail

  # ------------------------------------------------------------------ config

  local GH_KEY_USER=pid1
  local DEFAULT_USER=jroemer
  local TIMEZONE=America/Chicago   # US/Central; America/Chicago is the canonical name
  # Meshtastic will not transmit until a region is set. Wrong region is a
  # regulatory problem, so this is explicit rather than guessed.
  local LORA_REGION=US
  # Node identity as it appears to everyone else on the mesh. Short name is
  # capped at 4 characters.
  local NODE_NAME=KA1PID
  local NODE_SHORT=PID1
  # This station, for rxd (/etc/rxd/station.json): the callsign and grid WSPR
  # spots are reported as, and the RTL-SDR's serial (a Nooelec NESDR SMArt v5,
  # behind the Ham It Up). When it isn't plugged in, rxd uses the AIO v2's
  # built-in RTL-SDR (SDR_FALLBACK_SERIAL), which has no upconverter.
  local STATION_CALL=KA1PID
  local STATION_GRID=EM13lc
  local SDR_SERIAL=57818712
  local SDR_FALLBACK_SERIAL=25120901
  # Offline map style for meshtastic-ui; bundles live in meshtastic/device-ui.
  # Alternatives: positron, atlas, dark-matter-brown.
  local MAP_STYLE=osm
  local AIOV2_REPO=https://github.com/hackergadgets/aiov2_ctl.git
  local AIOV2_DIR=/opt/aiov2_ctl
  local MESHTASTIC_REPO=http://download.opensuse.org/repositories/network:/Meshtastic:/beta/Raspbian_12/
  # Rex (ak-rex) maintains the ClockworkPi apt repo that his Bookworm image
  # ships with. It is served straight out of a GitHub repo, and carries the
  # things Debian does not have: the hackergadgets AIO metapackage, pinctrl,
  # and the rtlsdrblog fork of rtl-sdr.
  # Anthropic's release signing key, per code.claude.com/docs/en/setup.
  local CLAUDE_KEY_URL=https://downloads.claude.ai/keys/claude-code.asc
  local CLAUDE_KEY=/etc/apt/keyrings/claude-code.asc
  local CLAUDE_KEY_FP=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
  local CLAUDE_LIST=/etc/apt/sources.list.d/claude-code.list

  # AIO v2 puts each subsystem behind a GPIO-switched power rail. Nothing on
  # the board responds until these are driven high. (V1 had no such gating.)
  local RAIL_GPS=27 RAIL_LORA=16 RAIL_SDR=7 RAIL_USB=23

  # Rails brought up at boot. SDR needs USB as well: the RTL-SDR is an
  # internal USB device behind the AIO hub, so powering the SDR rail alone
  # will not make it enumerate. GPS is up because chrony disciplines the clock
  # from it, and LoRa because meshtasticd runs at boot.
  local BOOT_RAILS=(SDR USB GPS LORA)

  local BEGIN_MARK='# >>> uconsole-setup >>>'
  local END_MARK='# <<< uconsole-setup <<<'

  local ALL_SECTIONS=(base firewall desktop wifi claude aio rtc gps lora sdr ham tailscale)

  # Hardware groups. The account created by the image's first-boot wizard is
  # not in these, and no AIO peripheral works non-root without them.
  local HW_GROUPS=(dialout spi i2c gpio plugdev audio video netdev)

  # Kernel and boot firmware are held. The display, panel rotation and the AIO
  # overlays all depend on kernel patches matched to this image, and the apt
  # suite configured here carries newer kernels than the image ships -- so an
  # unattended `maint` run could otherwise replace the kernel and leave a
  # portable device with no display, away from a desk. Upgrade these
  # deliberately: unhold, upgrade, reboot, verify, re-hold.
  local HOLD_PACKAGES=(akrex-kernel clockworkpi-kernel clockworkpi-cm-firmware
                       raspberrypi-kernel raspberrypi-bootloader)

  # --------------------------------------------------------------- arg parse

  local DRY_RUN=false
  local DESKTOP_USER=""
  local -a ONLY=() SKIP=()

  while (( $# )); do
    case $1 in
      --dry-run)      DRY_RUN=true ;;
      --user)         DESKTOP_USER=${2:?--user needs a value}; shift ;;
      --user=*)       DESKTOP_USER=${1#*=} ;;
      --only)         ONLY+=("${2:?--only needs a section}"); shift ;;
      --only=*)       ONLY+=("${1#*=}") ;;
      --skip)         SKIP+=("${2:?--skip needs a section}"); shift ;;
      --skip=*)       SKIP+=("${1#*=}") ;;
      -h|--help)
        printf 'usage: setup.sh [--dry-run] [--user NAME] [--only SECTION]... [--skip SECTION]...\n'
        printf 'sections: %s\n' "${ALL_SECTIONS[*]}"
        return 0 ;;
      *) printf 'unknown argument: %s\n' "$1" >&2; return 2 ;;
    esac
    shift
  done

  # ---------------------------------------------------------------- plumbing

  local -a NOTES=()

  log()     { printf '  %s\n' "$*"; }
  warn()    { printf '  !! %s\n' "$*" >&2; }
  die()     { printf '\nFATAL: %s\n' "$*" >&2; exit 1; }
  section() { printf '\n== %s\n' "$*"; }
  note()    { NOTES+=("$*"); }

  run() {
    if $DRY_RUN; then printf '  [dry-run] %s\n' "$*"; return 0; fi
    "$@"
  }

  # write_file <path> [mode]; content on stdin. Writes via a same-directory
  # temp file so a failure part-way never leaves a truncated target.
  write_file() {
    local path=$1 mode=${2:-0644} content tmp
    content=$(cat)
    if $DRY_RUN; then
      printf '  [dry-run] write %s (mode %s):\n' "$path" "$mode"
      printf '%s\n' "$content" | sed 's/^/    | /'
      return 0
    fi
    mkdir -p "$(dirname "$path")"
    tmp=$(mktemp "${path}.XXXXXX")
    printf '%s\n' "$content" > "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$path"
  }

  pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed'
  }

  pkg_available() {
    local cand
    cand=$(apt-cache policy "$1" 2>/dev/null | awk -F': ' '/Candidate:/{print $2}')
    [[ -n $cand && $cand != '(none)' ]]
  }

  apt_install() { run apt-get install -y "$@"; }

  # For optional extras: warn rather than abort. A missing optional package
  # should not take down a whole provisioning run, and under set -e a plain
  # apt_install would.
  apt_install_opt() {
    run apt-get install -y "$@" || warn "optional install failed: $*"
    return 0
  }

  # apt refuses to update a repo whose Release metadata changed, until the
  # change is confirmed. Two benign ones show up here: Debian bumping Version
  # across point releases (12.13 -> 12.15), and Rex relabelling his repo. Both
  # are accepted narrowly by field.
  #
  # Origin, Codename and Suite are deliberately NOT accepted: those indicate
  # the repository is claiming to be something other than what it was, which is
  # the case apt-secure(8) actually exists to stop. Confirm those by hand.
  #
  # Non-fatal: one third-party repo failing should not abort provisioning, and
  # the error stays visible above the warning.
  # Reports apt's real exit status, so callers that need to roll back can.
  apt_update() {
    run apt-get update -y \
      --allow-releaseinfo-change-version \
      --allow-releaseinfo-change-label
  }

  # Never fatal: one third-party repo failing should not abort provisioning,
  # and apt's own error stays visible above the warning.
  apt_update_soft() {
    apt_update || warn "apt-get update reported errors (see above); continuing anyway"
    return 0
  }

  # Replace our marker-delimited block in a file, or append it if absent.
  apply_block() {
    local file=$1 content stripped
    content=$(cat)
    stripped=$(sed "\|^${BEGIN_MARK}\$|,\|^${END_MARK}\$|d" "$file")
    printf '%s\n\n%s\n%s\n%s\n' \
      "$stripped" "$BEGIN_MARK" "$content" "$END_MARK" | write_file "$file" 0644
  }

  # Rex's image ships his apt repo already configured (it appears as
  # ClockworkPi-apt), and that is where the HackerGadgets AIO metapackage,
  # pinctrl and the rtlsdrblog rtl-sdr build come from. This
  # script targets that image, so it verifies the repo is there rather than
  # carrying the key-fetch and sources.list plumbing to install a second copy
  # of the same packages under a different name.
  local AKREX_CHECKED=false
  require_akrex_repo() {
    $AKREX_CHECKED && return 0
    AKREX_CHECKED=true
    pkg_available hackergadgets-uconsole-aio-board || {
      warn "Rex's ClockworkPi apt repo does not look configured: hackergadgets-uconsole-aio-board does not resolve."
      warn "This script targets Rex's image, which ships it. On another image, add it from"
      warn "  https://github.com/ak-rex/akrex-arm-repo   then re-run."
    }
    return 0
  }

  want() {
    local s=$1 x
    if (( ${#ONLY[@]} )); then
      for x in "${ONLY[@]}"; do [[ $x == "$s" ]] && return 0; done
      return 1
    fi
    for x in "${SKIP[@]}"; do [[ $x == "$s" ]] && return 1; done
    return 0
  }

  # --------------------------------------------------------------- preflight

  section "Preflight"

  (( EUID == 0 )) || die "must run as root (pipe to 'sudo bash', not 'bash')"

  local s known
  for s in "${ONLY[@]}" "${SKIP[@]}"; do
    known=false
    for x in "${ALL_SECTIONS[@]}"; do [[ $x == "$s" ]] && known=true; done
    $known || die "unknown section '$s' (valid: ${ALL_SECTIONS[*]})"
  done

  $DRY_RUN && log "DRY RUN — no changes will be made"

  # Bookworm moved the firmware partition; older images still use /boot.
  local BOOT_DIR
  if [[ -f /boot/firmware/config.txt ]]; then
    BOOT_DIR=/boot/firmware
  elif [[ -f /boot/config.txt ]]; then
    BOOT_DIR=/boot
  else
    die "cannot find config.txt in /boot/firmware or /boot — is this a Pi image?"
  fi
  log "boot dir: $BOOT_DIR"

  local OS_ID=debian OS_CODENAME=bookworm
  if [[ -r /etc/os-release ]]; then
    OS_ID=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2}' /etc/os-release)
    OS_CODENAME=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release)
  fi
  log "os: ${OS_ID} ${OS_CODENAME}"
  [[ $OS_CODENAME == bookworm ]] || warn "expected bookworm, found '${OS_CODENAME}' — continuing anyway"

  local MODEL="unknown"
  [[ -r /proc/device-tree/model ]] && MODEL=$(tr -d '\0' < /proc/device-tree/model)
  log "model: $MODEL"
  case $MODEL in
    *"Compute Module 4"*) ;;
    *) warn "this script targets CM4; overlays and device paths may be wrong on '$MODEL'" ;;
  esac

  # Resolve the desktop account. Never create it — the password policy and
  # sudo membership are decisions this script should not be making silently.
  [[ -n $DESKTOP_USER ]] || DESKTOP_USER=$DEFAULT_USER
  # Rex's Lite image runs a first-boot wizard that creates the user account, so
  # by the time this runs it should already exist.
  if ! id -u "$DESKTOP_USER" >/dev/null 2>&1; then
    if [[ -n ${SUDO_USER:-} ]] && id -u "$SUDO_USER" >/dev/null 2>&1; then
      warn "user '$DESKTOP_USER' does not exist; falling back to '\$SUDO_USER' ($SUDO_USER)"
      DESKTOP_USER=$SUDO_USER
    else
      die "user '$DESKTOP_USER' does not exist. Create it first:
    adduser $DESKTOP_USER && adduser $DESKTOP_USER sudo
  then re-run, or pass --user NAME for a different account."
    fi
  fi

  local USER_HOME USER_GROUP
  USER_HOME=$(getent passwd "$DESKTOP_USER" | cut -d: -f6)
  USER_GROUP=$(id -gn "$DESKTOP_USER")
  [[ -d $USER_HOME ]] || die "home directory '$USER_HOME' for '$DESKTOP_USER' does not exist"
  log "desktop user: $DESKTOP_USER ($USER_HOME)"

  # Back up the boot files once per run, before anything touches them.
  local STAMP; STAMP=$(date +%Y%m%d-%H%M%S)
  # Back up once, not per run: this script is meant to be re-runnable as
  # config management, and /boot/firmware is a small FAT partition that would
  # slowly fill with timestamped copies. The first backup is the pristine
  # pre-script state, which is the one worth keeping.
  local f
  for f in "$BOOT_DIR/config.txt" "$BOOT_DIR/cmdline.txt"; do
    [[ -f $f ]] || continue
    if compgen -G "${f}.bak-*" >/dev/null; then
      log "$(basename "$f"): pre-existing backup kept ($(basename "$(ls -1 "${f}".bak-* | head -1)"))"
    else
      run cp -a "$f" "${f}.bak-${STAMP}"
      log "$(basename "$f") backed up as .bak-${STAMP}"
    fi
  done

  export DEBIAN_FRONTEND=noninteractive
  apt_update_soft

  # -------------------------------------------------------------------- base

  if want base; then
    section "Base system"

    # US/Central. Also matters beyond the clock display: rxd's slot decoders
    # and the RTC both care, and gpsd/chrony will be feeding real time in shortly.
    if command -v timedatectl >/dev/null 2>&1; then
      local current_tz
      current_tz=$(timedatectl show -p Timezone --value 2>/dev/null || echo "")
      if [[ $current_tz == "$TIMEZONE" ]]; then
        log "timezone already $TIMEZONE"
      else
        run timedatectl set-timezone "$TIMEZONE"
        log "timezone set to $TIMEZONE (was ${current_tz:-unknown})"
      fi
    else
      warn "timedatectl not found — timezone unchanged"
    fi

    run touch /root/.hushlogin
    run install -o "$DESKTOP_USER" -g "$USER_GROUP" -m 0644 /dev/null "$USER_HOME/.hushlogin"
    log "hushlogin set for root and $DESKTOP_USER"

    # -A generates one host key per supported type, skipping any that exist.
    run ssh-keygen -A
    log "ssh host keys present"

    # pi-gen's stage2 contains both `systemctl enable ssh` and
    # `systemctl disable ssh` behind a build-time condition, so whether the
    # image arrives with a listener is not something to assume either way.
    apt_install openssh-server

    # A masked unit cannot be enabled, and `systemctl enable` on one fails --
    # which under set -e would take the whole base section down. Some images
    # ship ssh masked rather than merely disabled.
    run systemctl unmask ssh.service 2>/dev/null || true
    run systemctl unmask ssh.socket  2>/dev/null || true

    # Bookworm uses ssh.service; socket activation (ssh.socket) exists but is
    # not the default. If the socket is enabled, the service is held inactive
    # and starting it directly conflicts -- so defer to whichever is in play.
    if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
      run systemctl restart ssh.socket || warn "ssh.socket would not start"
      log "sshd via socket activation (ssh.socket)"
    else
      run systemctl enable ssh || warn "could not enable ssh"
      run systemctl restart ssh || warn "could not start ssh"
      log "sshd enabled (ssh.service)"
    fi

    # Say plainly whether anything is actually listening, rather than leaving
    # a 'connection refused' to be discovered from another machine.
    if ! $DRY_RUN; then
      if ss -tln 2>/dev/null | grep -qE ':22[[:space:]]'; then
        log "sshd listening on 22"
      else
        warn "nothing is listening on port 22 — check: systemctl status ssh; journalctl -u ssh -n 30"
        note "SSH is not listening. 'systemctl status ssh' and 'journalctl -u ssh -n 30' will say why; a missing host key or a masked unit are the usual causes."
      fi
    fi

    apt_install curl ca-certificates gnupg git

    # GitHub-backed authorized_keys sync. Fetches to a temp file, requires the
    # result to be non-empty and to parse as SSH public keys, and only then
    # swaps it in atomically: a failed fetch must never be able to empty
    # authorized_keys on a device whose only other input is its own keyboard.
    write_file /usr/local/sbin/sync-github-keys 0755 <<'SYNCKEYS'
#!/bin/sh
# Managed by rx/setup.sh — refresh authorized_keys from GitHub.
set -eu

GH_USER="__GH_USER__"
URL="https://github.com/${GH_USER}.keys"

sync_for() {
    _user=$1
    _home=$2
    [ -d "$_home" ] || return 0

    _tmp=$(mktemp "${_home}/.ssh-keys.XXXXXX" 2>/dev/null) || return 0

    if ! curl -fsSL --max-time 20 "$URL" -o "$_tmp"; then
        rm -f "$_tmp"
        return 0
    fi
    # Empty response, or an HTML error page, must never reach authorized_keys.
    if [ ! -s "$_tmp" ] || ! ssh-keygen -l -f "$_tmp" >/dev/null 2>&1; then
        rm -f "$_tmp"
        return 0
    fi

    # Only rewrite when the content actually differs — this runs every 5
    # minutes against an SD card, and an unchanged key set is the normal case.
    if [ -f "${_home}/.ssh/authorized_keys" ] \
       && cmp -s "$_tmp" "${_home}/.ssh/authorized_keys"; then
        rm -f "$_tmp"
        return 0
    fi

    mkdir -p "${_home}/.ssh"
    chmod 700 "${_home}/.ssh"
    chown "$_user" "${_home}/.ssh"
    chmod 600 "$_tmp"
    chown "$_user" "$_tmp"
    mv -f "$_tmp" "${_home}/.ssh/authorized_keys"
}

sync_for root /root
sync_for "__DESKTOP_USER__" "__USER_HOME__"
SYNCKEYS

    if ! $DRY_RUN; then
      sed -i \
        -e "s|__GH_USER__|${GH_KEY_USER}|" \
        -e "s|__DESKTOP_USER__|${DESKTOP_USER}|" \
        -e "s|__USER_HOME__|${USER_HOME}|" \
        /usr/local/sbin/sync-github-keys
    fi

    write_file /etc/cron.d/keys 0644 <<'CRON'
# Managed by rx/setup.sh
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
*/5 * * * *   root   /usr/local/sbin/sync-github-keys
CRON

    # Seed immediately so the first login does not wait on cron.
    run /usr/local/sbin/sync-github-keys || warn "initial key sync failed (network?); cron will retry"
    log "github key sync installed (${GH_KEY_USER}, every 5 min)"

    # Key-only SSH. Guarded on a usable key actually being present: turning
    # password auth off against an empty authorized_keys would leave the
    # physical console as the only way in.
    local ak="$USER_HOME/.ssh/authorized_keys"
    if [[ -s $ak ]] && ssh-keygen -l -f "$ak" >/dev/null 2>&1; then
      # KbdInteractiveAuthentication too: with it left on, PAM can still put
      # up a password prompt even when PasswordAuthentication is no.
      if grep -qs '^[[:space:]]*Include[[:space:]]\+/etc/ssh/sshd_config.d/\*.conf' /etc/ssh/sshd_config; then
        write_file /etc/ssh/sshd_config.d/10-no-password.conf 0644 <<'SSHDNOPW'
# Managed by rx/setup.sh
PasswordAuthentication no
KbdInteractiveAuthentication no
SSHDNOPW
      else
        printf '%s\n' \
          'PasswordAuthentication no' \
          'KbdInteractiveAuthentication no' \
          | apply_block /etc/ssh/sshd_config
      fi

      # Validate before reloading: a config sshd rejects would otherwise take
      # the listener down on restart.
      if $DRY_RUN; then
        log "[dry-run] would disable SSH password authentication"
      elif sshd -t 2>/dev/null; then
        systemctl reload ssh 2>/dev/null || systemctl restart ssh 2>/dev/null || true
        log "SSH password authentication disabled (keys only)"
      else
        warn "sshd rejected the config; password auth left enabled:"
        sshd -t 2>&1 | sed 's/^/      /' >&2
      fi
    else
      warn "not disabling SSH password auth: no usable key in $ak"
      note "SSH password auth is still enabled because $ak held no usable key. Once 'ssh-keygen -l -f $ak' succeeds, re-run --only base."
    fi

    # One command for routine upkeep: package updates plus a re-apply of this
    # script, which is idempotent and so only changes what has drifted or is
    # newly added. /usr/local/bin rather than sbin -- Debian keeps sbin off a
    # normal user's PATH, so `sudo maint` would not resolve.
    write_file /usr/local/bin/maint 0755 <<'MAINT'
#!/bin/bash
# Managed by rx/setup.sh — daily maintenance.
#
#   sudo maint              update packages, then re-apply configuration
#   sudo maint --dry-run    show what the config step would change
#
# Arguments pass through to setup.sh, so --only/--skip work here too.
set -euo pipefail

# pid1.space/rx first. It is no longer a mirror that can silently freeze:
# Cloudflare deploys it from the repository on push, and a push Cloudflare
# misses is caught by .github/workflows/cf-fallback.yml, which redeploys when
# the live /.build-id does not match the commit. The raw URL stays as the
# fallback for when Cloudflare is unreachable.
PRIMARY=https://pid1.space/rx
FALLBACK=https://raw.githubusercontent.com/pid1/rx/main/setup.sh

if [ "$(id -u)" -ne 0 ]; then
    echo "maint: needs root — run: sudo maint $*" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "== packages"
# Benign Release metadata changes (Debian point releases, Rex relabelling his
# repo) would otherwise abort the update. Origin/Codename/Suite still stop it.
apt-get update -y \
    --allow-releaseinfo-change-version \
    --allow-releaseinfo-change-label \
    || echo "maint: apt update reported errors, continuing" >&2
apt-get full-upgrade -y
apt-get autoremove --purge -y

echo
echo "== held packages"
# Held packages are skipped by the upgrade above by design, so say when one
# has an update waiting rather than letting it sit unnoticed for months.
held=$(apt-mark showhold 2>/dev/null || true)
if [ -z "$held" ]; then
    echo "  none"
else
    for p in $held; do
        inst=$(apt-cache policy "$p" 2>/dev/null | awk '/Installed:/{print $2}')
        cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2}')
        if [ "$inst" != "$cand" ]; then
            echo "  $p: held at $inst, $cand available"
            echo "     upgrade deliberately: sudo apt-mark unhold $p && sudo apt install $p"
            echo "     then reboot and confirm the display comes up before re-holding"
        else
            echo "  $p: $inst (current)"
        fi
    done
fi

echo
echo "== configuration"
tmp=$(mktemp)
src=""
trap 'rm -f "$tmp"' EXIT

# The last setup.sh that passed the checks below, for when neither URL
# answers: with it, and the rxd release setup.sh caches beside it, a run
# without network re-applies the same configuration.
CACHE=/var/cache/rx/setup.sh

if curl -fsSL --max-time 30 "$PRIMARY" -o "$tmp"; then
    src=$PRIMARY
elif curl -fsSL --max-time 30 "$FALLBACK" -o "$tmp"; then
    src=$FALLBACK
    echo "maint: pid1.space unreachable, fetched from GitHub instead" >&2
elif [ -s "$CACHE" ]; then
    cp "$CACHE" "$tmp"
    src="$CACHE (cached; no network)"
    echo "maint: could not fetch setup.sh; re-applying the cached copy" >&2
fi

if [ -s "$tmp" ]; then
    # Say what is being applied, so a wrong or stale copy is visible rather
    # than inferred from behaviour.
    echo "  source: $src"
    echo "  sha256: $(sha256sum "$tmp" | cut -c1-16)  ($(wc -l < "$tmp") lines)"
    # Downloaded to a file rather than piped, so a truncated transfer is caught
    # here instead of part-executing. Same checks the publish workflow applies:
    # the body lives inside main(), so a file missing its trailing invocation
    # parses fine and then silently does nothing.
    if bash -n "$tmp" \
       && head -1 "$tmp" | grep -qx '#!/usr/bin/env bash' \
       && tail -1 "$tmp" | grep -qx 'main "\$@"'; then
        if [ "$src" = "$PRIMARY" ] || [ "$src" = "$FALLBACK" ]; then
            mkdir -p /var/cache/rx && install -m 0644 "$tmp" "$CACHE.part" && mv -f "$CACHE.part" "$CACHE"
        fi
        bash "$tmp" "$@"
    else
        echo "maint: downloaded setup.sh failed verification; config step skipped" >&2
        exit 1
    fi
else
    echo "maint: could not fetch setup.sh from either URL; config step skipped" >&2
    exit 1
fi

if [ -f /var/run/reboot-required ]; then
    echo
    echo "== reboot required"
    sed 's/^/   /' /var/run/reboot-required.pkgs 2>/dev/null || true
fi
MAINT
    log "installed the 'maint' maintenance command"

    local hp
    for hp in "${HOLD_PACKAGES[@]}"; do
      pkg_installed "$hp" || continue
      if apt-mark showhold 2>/dev/null | grep -qx "$hp"; then
        log "already held: $hp"
      else
        run apt-mark hold "$hp" || warn "could not hold $hp"
      fi
    done

    # Hardware group membership — required for the AIO peripherals to be
    # usable without sudo. Only add groups that actually exist on this image.
    local g present=()
    for g in "${HW_GROUPS[@]}"; do
      getent group "$g" >/dev/null 2>&1 && present+=("$g")
    done
    if (( ${#present[@]} )); then
      local joined; joined=$(IFS=,; printf '%s' "${present[*]}")
      run usermod -aG "$joined" "$DESKTOP_USER"
      log "added $DESKTOP_USER to: ${present[*]}"
      note "Group changes need a full logout/login (or reboot) before they apply."
    note "Routine upkeep is one command: 'sudo maint' — apt update + full-upgrade + autoremove, then re-applies this script (idempotent, so only drift changes). 'sudo maint --dry-run' previews the config half."
    note "SSH is listening on 22, key-only (password auth disabled), keys synced from github.com/${GH_KEY_USER}.keys every 5 minutes."
    fi
  fi

  # ---------------------------------------------------------------- firewall

  # Default-deny inbound. Nothing on this device needs to accept unsolicited
  # traffic except SSH, and rxd's HTTP port from the LAN, and some of what it
  # runs would otherwise be wide open -- meshtasticd serves an unauthenticated
  # API (4403) and web client (443) on every interface, as packaged.
  #
  # Its own table and its own unit rather than /etc/nftables.conf: Debian's
  # file starts with `flush ruleset`, which would wipe the rules Tailscale
  # installs through iptables-nft. A separate table's drop still applies to
  # everything, since a packet must pass every base chain on its hook.
  if want firewall; then
    section "Firewall"
    apt_install nftables

    write_file /etc/rx/firewall.nft 0644 <<'NFT'
#!/usr/sbin/nft -f
# Managed by rx/setup.sh — inbound: SSH, rxd's HTTP from the LAN, DHCP on
# the fallback Wi-Fi while it is up, and replies. Loaded by rx-firewall.service. Replaces only its own table, never
# the ruleset.

table inet rx_firewall
delete table inet rx_firewall

table inet rx_firewall {
    # The LAN: private IPv4, IPv6 unique-local and link-local. The tailnet is
    # matched by interface instead.
    set lan4 {
        type ipv4_addr; flags interval;
        elements = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }
    }
    set lan6 {
        type ipv6_addr; flags interval;
        elements = { fc00::/7, fe80::/10 }
    }
    # The Wi-Fi interface, only while it is this device's own access point:
    # rx-wifi adds and removes it. On anybody else's network it is empty.
    set ap_ifs {
        type ifname;
    }

    chain input {
        type filter hook input priority filter; policy drop;

        iif "lo" accept
        ct state established,related accept
        ct state invalid drop

        # IPv6 does not work without these: neighbour discovery, router
        # adverts (link-local, hop limit 255) and DHCPv6 replies, which go
        # to a multicast solicit that conntrack cannot match.
        icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept
        ip6 saddr fe80::/10 ip6 hoplimit 255 icmpv6 type nd-router-advert accept
        ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept

        # Key-only (sshd_config.d/10-no-password.conf), on every interface.
        tcp dport 22 accept

        # rxd's HTTP API and browser UI, from the LAN and the tailnet only.
        # Unauthenticated: anyone allowed here can tune the radio. rxd
        # listens on it only when /etc/rxd/rxd.env says so.
        ip saddr @lan4 tcp dport 8073 accept
        ip6 saddr @lan6 tcp dport 8073 accept
        iifname "tailscale0" tcp dport 8073 accept

        # A phone joining the fallback Wi-Fi asking for an address. Phones on
        # it are 10.0.0.0/24, so @lan4 already admits them to rxd.
        iifname @ap_ifs meta nfproto ipv4 udp sport 68 udp dport 67 accept
        # ... and asking who cp.local is (mDNS).
        iifname @ap_ifs meta nfproto ipv4 udp dport 5353 accept
        # A browser that tries https:// first hears no at once, not a timeout.
        iifname @ap_ifs tcp dport 443 reject with tcp reset
    }

    # On the fallback Wi-Fi, http://cp.local needs no :8073.
    chain prerouting {
        type nat hook prerouting priority dstnat;
        iifname @ap_ifs ip daddr 10.0.0.1 tcp dport 80 redirect to :8073
    }

    # Not a router.
    chain forward {
        type filter hook forward priority filter; policy drop;
    }
}
NFT

    write_file /etc/systemd/system/rx-firewall.service 0644 <<'FWUNIT'
[Unit]
Description=rx inbound firewall (SSH, rxd from the LAN, and replies)
DefaultDependencies=no
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/usr/sbin/nft -c -f /etc/rx/firewall.nft
ExecStart=/usr/sbin/nft -f /etc/rx/firewall.nft
ExecReload=/usr/sbin/nft -f /etc/rx/firewall.nft
ExecStop=-/usr/sbin/nft delete table inet rx_firewall

[Install]
WantedBy=sysinit.target
FWUNIT
    run systemctl daemon-reload
    run systemctl enable rx-firewall.service

    # Check before loading: a ruleset that fails to parse loads nothing, but
    # this says so here rather than leaving the device open without a word.
    # Loading keeps established connections, an SSH session included.
    if $DRY_RUN; then
      log "[dry-run] nft -c -f /etc/rx/firewall.nft, then load it"
    elif nft -c -f /etc/rx/firewall.nft; then
      run systemctl restart rx-firewall.service
      log "firewall loaded: inbound SSH, rxd HTTP from the LAN, and replies"
    else
      warn "firewall rules failed to parse; NOT loaded — the device is unfiltered"
    fi
    note "Firewall: nothing reaches this device unsolicited except SSH on 22, and rxd's HTTP on 8073 from private addresses and Tailscale (and DHCP on the fallback Wi-Fi, only while it is up). Other machines can no longer resolve clockworkpi.local (mDNS answers are inbound); use its IP or Tailscale name. Rules: /etc/rx/firewall.nft; 'sudo nft list table inet rx_firewall'."
  fi

  # ----------------------------------------------------------------- desktop

  if want desktop; then
    section "Desktop (i3 + X11)"

    apt_install xserver-xorg xinit x11-xserver-utils \
                i3 i3status dmenu alacritty brightnessctl \
                fonts-dejavu-core fontconfig

    # A Lite image has no audio userland at all, and rxd needs one. clockworkpi-audio carries the device-specific config.
    apt_install pipewire pipewire-pulse wireplumber || warn "audio stack install failed"
    if pkg_available clockworkpi-audio; then
      apt_install clockworkpi-audio || warn "clockworkpi-audio failed"
    fi

    # The complete config, written here rather than patched onto Debian's, so
    # every binding in it is one this script set. Writing it also avoids i3's
    # interactive first-run config wizard, which would block a headless boot.
    #
    # No binding uses a bare Return anywhere, including to leave resize mode.
    # Enter is always just Enter.
    #
    # This file is managed: local edits are overwritten on the next run.
    write_file "$USER_HOME/.config/i3/config" 0644 <<'I3CONF'
# Managed by rx/setup.sh -- edits here are overwritten on the next run.

# $mod is Alt (Mod1). The uConsole's CMD key needs Fn+CMD, a two-key chord for
# every window operation.
#
# i3 grabs $mod combinations globally, so any plain Alt+<letter> bound here is
# unavailable to the shell, where readline uses Meta for word motion. Window
# management therefore lives on Alt+Shift, and i3 claims only these:
#
#   taken by i3:              Alt+h/j/k/l (focus), Alt+1..9 (workspaces),
#                             Alt+r, Alt+Return
#   left to bash:             Alt+b Alt+f Alt+d Alt+t Alt+u Alt+p Alt+y Alt+.
#                             Alt+BackSpace  (word motion, kill-word, yank-arg)
#
# The cost is readline's M-l, M-r and M-<digit>.
set $mod Mod1

# 12pt is a starting point for the 5" 720p panel (~290 DPI); raise if small.
font pango:Atkinson Hyperlegible Mono 12

# --- launching --------------------------------------------------------------
bindsym $mod+Return       exec alacritty
bindsym $mod+Shift+Return exec alacritty
bindsym $mod+Shift+d      exec dmenu_run
bindsym $mod+Shift+q      kill

# --- focus ------------------------------------------------------------------
bindsym $mod+h focus left
bindsym $mod+j focus down
bindsym $mod+k focus up
bindsym $mod+l focus right
bindsym $mod+Left  focus left
bindsym $mod+Down  focus down
bindsym $mod+Up    focus up
bindsym $mod+Right focus right

# --- moving -----------------------------------------------------------------
bindsym $mod+Shift+h move left
bindsym $mod+Shift+j move down
bindsym $mod+Shift+k move up
bindsym $mod+Shift+l move right
bindsym $mod+Shift+Left  move left
bindsym $mod+Shift+Down  move down
bindsym $mod+Shift+Up    move up
bindsym $mod+Shift+Right move right

# --- layout -----------------------------------------------------------------
# The panel is wide and short, so default to side-by-side splits.
bindsym $mod+Shift+b split h
bindsym $mod+Shift+v split v
bindsym $mod+Shift+f fullscreen toggle
bindsym $mod+Shift+s layout stacking
bindsym $mod+Shift+w layout tabbed
bindsym $mod+Shift+e layout toggle split
bindsym $mod+Shift+space floating toggle
bindsym $mod+Shift+a focus parent

# --- workspaces -------------------------------------------------------------
bindsym $mod+1 workspace number 1
bindsym $mod+2 workspace number 2
bindsym $mod+3 workspace number 3
bindsym $mod+4 workspace number 4
bindsym $mod+5 workspace number 5
bindsym $mod+6 workspace number 6
bindsym $mod+7 workspace number 7
bindsym $mod+8 workspace number 8
bindsym $mod+9 workspace number 9
bindsym $mod+Shift+1 move container to workspace number 1
bindsym $mod+Shift+2 move container to workspace number 2
bindsym $mod+Shift+3 move container to workspace number 3
bindsym $mod+Shift+4 move container to workspace number 4
bindsym $mod+Shift+5 move container to workspace number 5
bindsym $mod+Shift+6 move container to workspace number 6
bindsym $mod+Shift+7 move container to workspace number 7
bindsym $mod+Shift+8 move container to workspace number 8
bindsym $mod+Shift+9 move container to workspace number 9

# --- session ----------------------------------------------------------------
bindsym $mod+Shift+c reload
bindsym $mod+Shift+r restart
bindsym $mod+Shift+x exec "i3-nagbar -t warning -m 'Exit i3?' -B 'Yes' 'i3-msg exit'"

# --- hardware keys ----------------------------------------------------------
bindsym XF86MonBrightnessUp   exec brightnessctl set +10%
bindsym XF86MonBrightnessDown exec brightnessctl set 10%-

# Automatic blanking is disabled (the panel does not survive DPMS), so this is
# the deliberate way to kill the backlight on battery. Brightness-up restores
# it; --save/--restore keeps the previous level.
bindsym $mod+Shift+o exec --no-startup-id brightnessctl --save set 0
bindsym $mod+Shift+p exec --no-startup-id brightnessctl --restore

bindsym XF86AudioRaiseVolume  exec wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+
bindsym XF86AudioLowerVolume  exec wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-
bindsym XF86AudioMute         exec wpctl set-mute   @DEFAULT_AUDIO_SINK@ toggle

# --- resize -----------------------------------------------------------------
# Escape only. Debian's default also binds a bare Return here, which is
# exactly the kind of stray Enter binding this config avoids.
mode "resize" {
        bindsym h resize shrink width  10 px or 10 ppt
        bindsym j resize grow   height 10 px or 10 ppt
        bindsym k resize shrink height 10 px or 10 ppt
        bindsym l resize grow   width  10 px or 10 ppt
        bindsym Escape mode "default"
}
bindsym $mod+r mode "resize"

# --- application workspaces -------------------------------------------------
# meshtastic-ui sets no WM_CLASS at all, so assign has no criteria to match
# on. for_window fires once the window is mapped and titled instead.
for_window [title="^Meshtastic"] move to workspace number 3

# Only the receiver starts on its own. The Meshtastic dashboard keeps its
# placement rule above, so it lands on 3 whenever started -- from dmenu, or
# via `radio mesh`, which also brings meshtasticd up.
#
# rxd is headless, so it has no window to place. `radio resume` brings the
# active profile back up as the rxd@PROFILE user service, already playing,
# rather than starting rxd by hand.
exec --no-startup-id radio resume

# The fallback Wi-Fi's name and password, full screen, once each time that
# network comes up. q closes it; 'radio wifi' opens it again.
for_window [class="^rx-wifi$"] fullscreen enable
exec --no-startup-id /usr/local/bin/radio-wifi --watch

bar {
        status_command i3status
        position top
        tray_output primary
}
I3CONF
    log "wrote a managed i3 config (no bare Return bindings)"

    # Alacritty config, pulled from this same repo. Its theme import points at
    # cytracom_light.toml, which is in neither the upstream alacritty-theme
    # repo nor any local checkout, so the import is commented out and the
    # built-in default colours are used. Uncomment once the file exists.
    local aldir="$USER_HOME/.config/alacritty"
    run mkdir -p "$aldir"
    if $DRY_RUN; then
      log "[dry-run] fetch alacritty.toml into $aldir"
    elif curl -fsSL --max-time 20 \
           "https://raw.githubusercontent.com/${GH_KEY_USER}/rx/main/alacritty.toml" \
           -o "$aldir/alacritty.toml"; then
      sed -i 's|^\( *\)\("~/.*themes.*\.toml"\)|\1# \2  # uconsole-setup: no such file|' \
        "$aldir/alacritty.toml"
      log "installed alacritty.toml (theme import disabled, using defaults)"
    else
      warn "could not fetch alacritty.toml — using alacritty defaults"
    fi

    # Atkinson Hyperlegible Next and Mono. Debian's fonts-atkinson-hyperlegible
    # is the original family only; Next and Mono are separate newer families
    # and are not packaged, so take them from the upstream Google Fonts repos.
    # alacritty.toml asks for "Atkinson Hyperlegible Mono", which is the family
    # name shipped by the -next-mono repo.
    local fontdir=/usr/local/share/fonts frepo dest tmpd
    for frepo in atkinson-hyperlegible-next atkinson-hyperlegible-next-mono; do
      dest="$fontdir/$frepo"
      if [[ -d $dest ]]; then
        log "fonts: $frepo already present"
        continue
      fi
      if $DRY_RUN; then
        log "[dry-run] install fonts from googlefonts/$frepo"
        continue
      fi
      tmpd=$(mktemp -d)
      if git clone --depth 1 "https://github.com/googlefonts/$frepo" "$tmpd" >/dev/null 2>&1 \
         && compgen -G "$tmpd/fonts/otf/*.otf" >/dev/null; then
        mkdir -p "$dest"
        cp "$tmpd"/fonts/otf/*.otf "$dest"/
        chmod 0644 "$dest"/*.otf
        log "fonts: installed $frepo ($(ls "$dest" | wc -l | tr -d ' ') faces)"
      else
        warn "fonts: could not fetch googlefonts/$frepo"
      fi
      rm -rf "$tmpd"
    done
    # Point the generic families at Atkinson: Mono for monospace, Next for
    # both proportional families. <prefer> puts these at the head of the
    # substitution list without removing the existing fallbacks, so anything
    # they lack a glyph for still resolves.
    write_file /etc/fonts/local.conf 0644 <<'FONTCONF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<!-- Managed by rx/setup.sh -->
<fontconfig>
  <alias>
    <family>monospace</family>
    <prefer><family>Atkinson Hyperlegible Mono</family></prefer>
  </alias>
  <alias>
    <family>sans-serif</family>
    <prefer><family>Atkinson Hyperlegible Next</family></prefer>
  </alias>
  <alias>
    <family>serif</family>
    <prefer><family>Atkinson Hyperlegible Next</family></prefer>
  </alias>
</fontconfig>
FONTCONF

    if ! $DRY_RUN; then
      fc-cache -f >/dev/null 2>&1 || warn "fc-cache failed"
      # Confirm the aliases actually resolve; a silent miss here means every
      # generic-family lookup quietly falls back to DejaVu.
      local generic resolved
      for generic in monospace sans-serif serif; do
        resolved=$(fc-match "$generic" 2>/dev/null | head -1) || resolved=""
        case $resolved in
          *Atkinson*) log "font: $generic -> $resolved" ;;
          *) warn "font: $generic resolved to '$resolved', not Atkinson" ;;
        esac
      done
    fi

    # i3status: Debian's default shows "ethernet" and "battery all", neither of
    # which reports anything here -- there is no wired NIC, and the uConsole
    # battery is not exposed as a standard power_supply device. Replaced with
    # labelled CPU, RAM and temperature so the numbers are identifiable.
    write_file "$USER_HOME/.config/i3status/config" 0644 <<'I3STATUS'
# Managed by rx/setup.sh
general {
        colors = true
        interval = 5
}

order += "battery 0"
order += "cpu_usage"
order += "memory"
order += "cpu_temperature 0"
order += "disk /"
order += "wireless _first_"
order += "tztime local"

# The PMIC exposes the pack as axp20x-battery rather than BAT0, so the path is
# given explicitly. It reports ENERGY_NOW/ENERGY_FULL and POWER_NOW, so
# %remaining is meaningful while discharging.
battery 0 {
        # No %remaining: it reads 00:00 whenever the pack is charging or full,
        # which is most of the time on a device that is usually plugged in.
        # format_percentage drops the two decimal places i3status defaults to.
        format = "BAT %status %percentage"
        format_percentage = "%.00f%s"
        format_down = "BAT n/a"
        path = "/sys/class/power_supply/axp20x-battery/uevent"
        # Without this i3status divides ENERGY_NOW (uWh) by CHARGE_FULL_DESIGN
        # (uAh) -- different units, and the result reads several hundred
        # percent. last_full_capacity makes it use ENERGY_FULL as denominator.
        last_full_capacity = true
        status_chr = "CHR"
        status_bat = "DIS"
        status_full = "FULL"
        low_threshold = 20
        threshold_type = percentage
}

cpu_usage {
        format = "CPU %usage"
}

memory {
        format = "RAM %used / %total"
        threshold_degraded = "10%"
        format_degraded = "RAM LOW %available"
}

cpu_temperature 0 {
        format = "TEMP %degrees°C"
        path = "/sys/class/thermal/thermal_zone0/temp"
}

disk "/" {
        format = "SD %avail"
}

wireless _first_ {
        format_up = "%essid %quality"
        format_down = "no wifi"
}

tztime local {
        format = "%H:%M"
}
I3STATUS
    log "wrote i3status config (CPU/RAM/temp/disk/wifi/clock)"

    # Start X on tty1 only. The panel is mounted rotated, so it comes up
    # portrait and needs a transform; detect at runtime rather than assume,
    # because some images already apply it at the DRM level and rotating a
    # second time leaves the display sideways.
    # Screen blanking and power management are disabled at every layer, not
    # just in X. This device is almost always on battery and the screen is
    # wanted on regardless; the DSI panel also wakes from DPMS to a grey
    # screen, so blanking is actively harmful here rather than merely unwanted.
    #
    # 1. Xorg itself, from server start. This is the durable one: it applies
    #    before any session script runs and survives anything that resets xset.
    write_file /etc/X11/xorg.conf.d/10-no-blanking.conf 0644 <<'XORGBLANK'
# Managed by rx/setup.sh
Section "ServerFlags"
    Option "BlankTime"   "0"
    Option "StandbyTime" "0"
    Option "SuspendTime" "0"
    Option "OffTime"     "0"
EndSection

Section "Extensions"
    Option "DPMS" "Disable"
EndSection
XORGBLANK

    # 2. logind, so no idle action fires at the seat level.
    write_file /etc/systemd/logind.conf.d/10-no-idle.conf 0644 <<'LOGIND'
# Managed by rx/setup.sh
[Login]
IdleAction=ignore
IdleActionSec=0
LOGIND

    # 3. The kernel framebuffer console, which blanks independently of X and
    #    is what you land on if X ever exits. consoleblank is a boot parameter,
    #    so this needs the reboot the overlays already require.
    if [[ -f $BOOT_DIR/cmdline.txt ]]; then
      if grep -q 'consoleblank=' "$BOOT_DIR/cmdline.txt"; then
        $DRY_RUN || sed -i 's/consoleblank=[0-9]*/consoleblank=0/' "$BOOT_DIR/cmdline.txt"
      else
        # cmdline.txt must stay exactly one line.
        $DRY_RUN || sed -i '1s/$/ consoleblank=0/' "$BOOT_DIR/cmdline.txt"
      fi
      log "console blanking disabled (consoleblank=0)"
    fi

    write_file "$USER_HOME/.xinitrc" 0755 <<'XINITRC'
#!/bin/sh
# Managed by rx/setup.sh
line=$(xrandr | grep -m1 ' connected')
out=${line%% *}
geom=$(printf '%s\n' "$line" | grep -oE '[0-9]+x[0-9]+\+[0-9]+\+[0-9]+' | head -1)
w=${geom%%x*}
h=${geom#*x}; h=${h%%+*}
case "$w" in ''|*[!0-9]*) w=0 ;; esac
case "$h" in ''|*[!0-9]*) h=0 ;; esac
if [ -n "$out" ] && [ "$h" -gt "$w" ]; then
    xrandr --output "$out" --rotate right
fi

# Belt and braces. Xorg is already configured not to blank (see
# /etc/X11/xorg.conf.d/10-no-blanking.conf), but anything in a session can
# turn it back on at runtime, so assert it here too. The panel wakes from
# DPMS to a solid grey screen that needs a VT switch to clear, and this
# device is almost always on battery with the screen wanted on regardless.
xset s off
xset s noblank
xset -dpms

exec i3
XINITRC

    # Sourcing .profile keeps this from shadowing the shell's normal setup,
    # which bash would otherwise skip once .bash_profile exists.
    write_file "$USER_HOME/.bash_profile" 0644 <<'BASHPROF'
# Managed by rx/setup.sh
[ -f "$HOME/.profile" ] && . "$HOME/.profile"

# Deliberately not `exec startx`: with exec, a failing X replaces the login
# shell, the shell exits, getty respawns, autologin fires again -- an endless
# tty1 login loop with no prompt to debug from. This way a failure (or exiting
# i3) drops you at a shell on tty1 instead.
if [ -z "${DISPLAY:-}" ] && [ "$(tty)" = "/dev/tty1" ]; then
    startx || echo "startx exited ($?); you are at a shell on tty1."
fi
BASHPROF

    write_file /etc/systemd/system/getty@tty1.service.d/autologin.conf 0644 <<AUTOLOGIN
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin ${DESKTOP_USER} --noclear %I \$TERM
AUTOLOGIN
    run systemctl daemon-reload

    run chown -R "${DESKTOP_USER}:${USER_GROUP}" \
      "$USER_HOME/.config" "$USER_HOME/.xinitrc" "$USER_HOME/.bash_profile"

    log "i3 + X11 configured, autologin on tty1 as $DESKTOP_USER"
    note "Desktop: tty1 autologins as $DESKTOP_USER and starts i3. Mod is ALT: Alt+Return for a terminal, Alt+Shift+d for dmenu, Alt+Shift+q to close. Window management sits on Alt+Shift so bash keeps Alt+b/f/d/. for word motion."
    note "i3status shows battery, CPU, RAM, temperature, disk, wifi and the clock. Config: ~/.config/i3status/config (Alt+Shift+r reloads i3)."
    note "Fonts: monospace -> Atkinson Hyperlegible Mono, serif/sans-serif -> Atkinson Hyperlegible Next, via /etc/fonts/local.conf. i3 uses Mono at 12pt (~/.config/i3/config); raise it if it reads small on the 5\" panel."
    note "Display: blanking and power management are off at every layer — Xorg (10-no-blanking.conf), logind (IdleAction=ignore), the kernel console (consoleblank=0, needs the reboot) and xset in .xinitrc. Nothing locks or blanks the screen. Mod+Shift+b kills the backlight deliberately, Mod+Shift+n restores it."
    note "Desktop: screen rotation is detected at X startup, so it is a no-op if the image already rotates the panel. If it lands sideways, edit ~/.xinitrc."
    note "Wi-Fi on a Lite image: 'sudo raspi-config' (System Options -> Wireless LAN), or nmtui if NetworkManager is in use."
  fi

  # -------------------------------------------------------------------- wifi

  # Fallback Wi-Fi: with no saved network in range, the uConsole is its own
  # access point, so a phone can reach rxd and SSH with no router or internet
  # around. rx-wifi (root, a service) decides when; radio-wifi ('radio wifi')
  # is the command, and the screen that shows how to join.
  #
  # Not left to NetworkManager's autoconnect priorities: those can start an
  # access point before the first scan has found the network at home, and
  # nothing then goes back.
  if want wifi; then
    section "Fallback Wi-Fi"
    # dnsmasq-base is the program without Debian's dnsmasq service.
    apt_install python3 iw dnsmasq-base avahi-daemon avahi-utils
    apt_install_opt qrencode

    write_file /usr/local/share/rx/wifi-words 0644 <<'WIFIWORDS'
able about above acorn actor adapt adopt adult after again agent agile agree ahead alarm
album alert alike alive alley allow alone along aloud alpha amber ample ankle apple apply
apron arena argue arise armor army aroma arrow aside atlas attic audio aunt avoid awake
award aware away awful axis baby back bacon badge bagel baker ball balm band banjo bank
barge bark barn basil basin basis batch bath beach beam bean beard beast beat begin being
bell below belt bench bend berry best bike bird birth bison black blade blank blast blaze
blend bless blimp blink block bloom blue bluff blunt blur blush board boast boat body bold
bolt bond bone bonus book boost boot booth born both bowl brain brand brass brave bread
breed brick bride brief bring brisk broad broom broth brown brush bugle build built bulb
bulk bunch bunny burst bush bushy busy buzz cabin cable cake calf call calm camel camp canal
candy cane canoe cape card cargo carol carry cart carve case cash cast cause cedar chain
chair chalk champ chant charm chart chase cheek cheer chess chest chew chief child chili
chill chime chin chip choir chop chord civic claim clam clap class claw clay clean clear
clerk click cliff climb clip cloak clock close cloth cloud clove clown club clue coach coal
coast coat cobra cocoa coil coin cold color comb come comet comic cook cool copy coral cord
core cork corn cost couch cough count court cover cozy crab craft crane crate crawl crazy
cream creek crew crib crisp crop cross crowd crown crumb crust cube cubic curb cure curl
curly curve cycle daily dairy daisy dance dark dart dash data date dawn decal deck deep
delay delta dense desk dial diary diner dirt dish disk dive diver dock dodge dome door dose
dough dove down dozen draft drama draw dream dress drift drill drink drive drop drum duck
dune dusk dust duty eager eagle early earn earth ease east easy echo edge edit eight elbow
elder elect elite empty enjoy enter entry equal equip essay even event every exact exam exit
extra fable fact fair fairy fall fame fancy farm fast favor feast fence fern ferry fetch
fiber field fifth fifty film final finch find fine fire firm first fish five flag flake
flame flash flat fleet flex flick flint flip float flock flood floor flora flow fluid flute
foam focus foggy foil fold folk food foot force forge fork form forty forum found frame free
fresh frog front frost fruit fuel full funny fuse fuzzy gain game gate gauge gear ghost
giant gift give given glad glass gleam glide globe glory glove glow glue goal goat gold golf
good goose grab grace grade grain grand grant grape graph grass gravy gray great green greet
grid grill grin grip group grove grow guard guess guest guide gulf gust habit half hall hand
handy happy hard harp hasty hatch hawk hazel head heap heart heat heavy hedge hello help
herb hero hike hill hint hive hobby hold home honey honor hood hoof hook hoop hope horn
horse hose host hotel house hover human humor hurry husky icing icon idea igloo image inch
index inlet inner input iris iron item ivory jade jazz jeans jelly jewel join joke jolly
judge juice juicy july jumbo jump june kayak keen keep kelp kick kind king kite kitty kiwi
knack knee knife knob knock knot know known koala label lace lady lake lamb lamp land lane
large laser last latch late later laugh lava lawn layer lazy lead leaf leap learn leave left
legal lemon lens level lever light like lilac lily limb lime limit line linen lion list
llama load loaf lobby local lodge logic long look loop loose loud love loyal lucky lunar
lunch lung lyric magic major make mango many maple march mark marsh mask match maybe mayor
meal mean medal media melon melt menu merry mesh metal meter might mild mile milk mill mind
mine mint misty mixer model mole money month mood moon moose moral more moss most motel moth
motor mount mouse mouth move movie much muddy mule mural music myth nail name near neat neck
need nest never news next nice nine noble noise noon north nose note novel nurse nylon oasis
ocean offer often olive onion open opera orbit order otter outer oval oven over owner pack
page paint pair palm panda panel paper park part party pass pasta paste patch path patio
pause peach peak pear pearl pecan pedal penny perch perky petal phone photo piano pick pilot
pinch pine pink pipe pitch pivot pixel pizza place plaid plan plant plate play plaza plot
plow plug plum plus poem poet point polar pole polka pond pony pool poppy porch port post
pouch pound power press price pride prime print prism prize proof proud prune pull pulse
puma pump punch pupil puppy pure push quack quail quake quart queen quest quick quiet quill
quilt quite quiz quote race radar radio raft rail rain rainy raise rake ramp ranch range
rank rapid raven razor reach react read ready reef relax relay remix rent reply rest rice
rich ride ridge ring rinse ripe ripen rise river roast robe robin robot rock rocky rodeo
role roll roof room root rope rose rough round route rover royal ruby rugby ruler rural
rusty safe sage salad salsa salt same sand sandy satin sauce save scale scarf scene scent
scoop scope score scout scrub seal seat seed seek seem self sell send sense serve seven
shade shake shape share shark sharp shawl sheep shelf shell shift shine shiny ship shirt
shoe shop shore short shout show shrub side sign silk silly sing sink siren sixth sixty size
skate skill skirt slab slate sled sleek sleep sleet slice slide slim slope slow small smart
smell smile snack snail snake sneak snow snowy soap soar sock soda sofa soft soil solar
solid solo solve song soon sort sound soup south space spark speak spear speed spell spend
spice spicy spike spin spoke spoon sport spot spray squad squid stack staff stage stair
stamp stand star stare start state stay steam steep stem step stew stick still stir stone
stool stop store stork storm story stove straw study stump style sugar suit sunny super surf
sushi swamp swan swift swim swing syrup table take talk tall tame tango tank tape task taste
tasty taxi teach team tell tent term test text thank thick thin thing think third thorn
three throw thumb tick tidal tide tidy tiger tile time tiny tire title toad toast today
token tone tool tooth topic torch total touch tough tour towel tower town track trade trail
train tray treat tree trend trial tribe trick trim trio trip trout truck true trunk trust
truth tuba tube tulip tuna tune turf turn tutor twice twig twin twirl twist type ultra uncle
under union unit unite untie upper urban usual valid value valve vapor vase vast verb verse
video view villa vine vinyl visit visor vital vivid vocal voice voter wafer wage wagon wake
walk wall waltz want warm wash wasp watch water wave wavy weave well west whale wharf wheat
wheel whip white wide wild wind wing wire wise wish wolf wool word work world worth woven
wrap wren wrist yacht yard yarn year yeast yoga young youth zebra zero zesty zone zoom
WIFIWORDS

    write_file /usr/local/sbin/rx-wifi 0755 <<'RXWIFI'
#!/usr/bin/env python3
"""Managed by rx/setup.sh: the uConsole's own Wi-Fi, for when no saved network
is in range.

  rx-wifi run            the service: decide when the access point is up
  rx-wifi init           make /etc/rx/wifi.conf (name, password) if missing
  rx-wifi status         what it is doing, as JSON
  rx-wifi credentials    the name and password, as JSON
  rx-wifi set            change them: JSON {"name":, "password":} on stdin;
                         a null password makes three new words
  rx-wifi on|off|auto    by hand, until changed or the next reboot

Run as root; radio-wifi calls it through sudo.

There is one radio, so it is either on a saved network or the access point.
In auto, the access point starts once NetworkManager has finished at least two
scans over at least 30 s without seeing a saved network. It stops only to go
back to a saved network, and only after nobody has been connected for five
minutes.
"""
import fcntl
import json
import os
import re
import secrets
import subprocess
import sys
import time

CONF = "/etc/rx/wifi.conf"
WORDS = "/usr/local/share/rx/wifi-words"
PROFILE = "rx-fallback-ap"
PROFILE_UUID = "6c1f7a52-0f0e-4d0b-9a57-7a1d7b0c8073"
PROFILE_FILE = "/etc/NetworkManager/system-connections/%s.nmconnection" % PROFILE
RUN = "/run/rx/wifi"
ADDRESS = "10.0.0.1"
DEFAULT_NAME = "uconsole"

TICK = 5            # seconds between looks at the radio
SEARCH = 30         # look for a saved network this long before giving up on it
STUCK = 120         # a saved network is in range but won't connect
QUIET = 300         # nobody connected for this long before leaving the AP
LOOK = 300          # between looks for a saved network while the AP stays up
LOOK_BLIND = 900    # the same, when the AP has to come down to look
RETRY = 900         # after a saved network was seen but wouldn't connect


def clock():
    # LastScan below is in this clock's milliseconds.
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def log(msg):
    print("rx-wifi: " + msg, flush=True)


def run(*argv, timeout=60):
    """(exit code, output); 127 when the program isn't there."""
    env = dict(os.environ, LC_ALL="C", PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
    try:
        p = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                           errors="replace", timeout=timeout, env=env, stdin=subprocess.DEVNULL)
    except FileNotFoundError:
        return 127, ""
    except subprocess.TimeoutExpired:
        return 124, ""
    return p.returncode, p.stdout


def write(path, text, mode):
    """Atomically, and never readable more widely than mode."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".new"
    if os.path.lexists(tmp):
        os.unlink(tmp)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        os.fchmod(fd, mode)
        fh.write(text)
        fh.flush()
        os.fsync(fd)
    os.replace(tmp, path)


def read(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return ""


# ----------------------------------------------------------- name and password

def new_password():
    words = read(WORDS).split()
    if len(words) < 1000:
        sys.exit("rx-wifi: %s is missing or short; run setup.sh --only wifi" % WORDS)
    while True:
        password = "".join(secrets.choice(words) for _ in range(3))
        # At most 14, so it fits the screen on one line in the largest size.
        if 12 <= len(password) <= 14:
            return password


def problem(name, password):
    """Why these can't be used, or None."""
    if not re.fullmatch(r"[\x20-\x7e]{1,32}", name) or name != name.strip():
        return "the name must be 1 to 32 plain letters, digits or symbols"
    if not re.fullmatch(r"[\x20-\x7e]{8,63}", password) or password != password.strip():
        return "the password must be 8 to 63 plain letters, digits or symbols"
    return None


def credentials():
    found = {}
    for line in read(CONF).splitlines():
        key, sep, value = line.partition("=")
        if sep and not key.startswith("#"):
            found[key.strip()] = value.strip()
    return found.get("name", ""), found.get("password", "")


def save(name, password):
    write(CONF, "# The uConsole's own Wi-Fi: made once by rx/setup.sh, then left alone.\n"
                "# Change it here or with 'radio wifi set'. Name 1-32 characters,\n"
                "# password 8-63. Readable by root only.\n"
                "name=%s\npassword=%s\n" % (name, password), 0o600)


def init():
    if os.path.exists(CONF):
        os.chmod(CONF, 0o600)
        why = problem(*credentials())
        if why:
            sys.exit("rx-wifi: %s is not usable (%s); left as it is. Fix it with: radio wifi set" % (CONF, why))
        print("rx-wifi: kept the existing name and password")
    else:
        save(DEFAULT_NAME, new_password())
        print("rx-wifi: made a name and password ('radio wifi' shows them)")


def keyfile(name, password):
    """The access point as a NetworkManager profile. It never connects by
    itself. 'manual' rather than 'shared' addressing: 'shared' would also turn
    on forwarding and NAT, and this shares no internet."""
    psk = password.replace("\\", "\\\\")
    return """# Managed by rx-wifi, from %s.
[connection]
id=%s
uuid=%s
type=wifi
autoconnect=false

[wifi]
mode=ap
band=bg
channel=6
powersave=2
ssid=%s

[wifi-security]
key-mgmt=wpa-psk
proto=rsn;
pairwise=ccmp;
group=ccmp;
pmf=1
wps-method=1
psk=%s

[ipv4]
method=manual
address1=%s/24

[ipv6]
method=disabled
""" % (CONF, PROFILE, PROFILE_UUID, "".join("%d;" % b for b in name.encode()), psk, ADDRESS)


# --------------------------------------------------------------- NetworkManager

def fields(line):
    """One line of nmcli -t, which escapes ':' and '\\' with a backslash."""
    out, cur, i = [], "", 0
    while i < len(line):
        if line[i] == "\\" and i + 1 < len(line):
            cur += line[i + 1]
            i += 1
        elif line[i] == ":":
            out.append(cur)
            cur = ""
        else:
            cur += line[i]
        i += 1
    return out + [cur]


def device():
    """(name, state, connection) of the Wi-Fi device; None without one.
    Raises OSError when NetworkManager can't answer."""
    rc, out = run("nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status")
    if rc:
        raise OSError("NetworkManager isn't running")
    rows = sorted(f for f in map(fields, out.splitlines()) if len(f) == 4 and f[1] == "wifi")
    rows.sort(key=lambda f: f[2] == "unmanaged")
    return (rows[0][0], rows[0][2], rows[0][3]) if rows else None


def wifi_blocked():
    rc, out = run("nmcli", "-t", "-f", "WIFI-HW,WIFI", "radio")
    return rc == 0 and "disabled" in fields(out.strip())


def saved():
    """{SSID: hidden} of the networks NetworkManager would join by itself."""
    out = {}
    rows = run("nmcli", "-t", "-f", "UUID,TYPE,AUTOCONNECT", "connection", "show")[1]
    for row in map(fields, rows.splitlines()):
        if len(row) != 3 or row[1] != "802-11-wireless" or row[2] != "yes" or row[0] == PROFILE_UUID:
            continue
        text = run("nmcli", "-t", "-f", "802-11-wireless.ssid,802-11-wireless.mode,802-11-wireless.hidden",
                   "connection", "show", row[0])[1]
        conf = dict(line.partition(":")[::2] for line in text.splitlines())
        if conf.get("802-11-wireless.mode", "") in ("", "infrastructure") and conf.get("802-11-wireless.ssid"):
            out[conf["802-11-wireless.ssid"]] = conf.get("802-11-wireless.hidden") == "yes"
    return out


def visible(dev):
    rows = run("nmcli", "-t", "-f", "SSID", "device", "wifi", "list", "ifname", dev, "--rescan", "no")[1]
    return {fields(line)[0] for line in rows.splitlines()}


def last_scan(dev):
    """When the last finished scan ended, in clock() seconds; None if none has."""
    path = run("nmcli", "-g", "GENERAL.DBUS-PATH", "device", "show", dev)[1].strip()
    if not path.startswith("/"):
        return None
    rc, out = run("busctl", "--system", "get-property", "org.freedesktop.NetworkManager", path,
                  "org.freedesktop.NetworkManager.Device.Wireless", "LastScan")
    m = re.fullmatch(r"x (\d+)", out.strip())
    return int(m.group(1)) / 1000 if rc == 0 and m else None


# ------------------------------------------------------------------ the driver

def clients(dev):
    """How many devices are connected to the access point; None if unknown."""
    rc, out = run("iw", "dev", dev, "station", "dump")
    return len(re.findall(r"^Station ", out, re.M)) if rc == 0 else None


def scan_on_ap(dev):
    """SSIDs seen while the access point stays up; None when this driver can't
    do that, False when it was only busy."""
    rc, out = run("iw", "dev", dev, "scan", "ap-force")
    if rc == 0:
        raw = re.findall(r"^\tSSID: (.*)$", out, re.M)
        return {re.sub(rb"\\x([0-9a-f]{2})", lambda m: bytes([int(m.group(1), 16)]),
                       s.encode()).decode("utf-8", "replace") for s in raw}
    return None if rc in (127, 161) or "not supported" in out else False


def country():
    """The regulatory domain in force, or "" when none is set."""
    m = re.search(r"^country (\w\w):", run("iw", "reg", "get")[1], re.M)
    return m.group(1) if m and m.group(1) not in ("00", "99") else ""


# ------------------------------------------------------------------ the service

def mode():
    text = read(RUN + "/mode").strip()
    return text if text in ("on", "off") else "auto"


def stamp():
    try:
        return os.stat(CONF).st_mtime_ns
    except OSError:
        return 0


class Service:
    def __init__(self):
        try:
            old = json.loads(read(RUN + "/status.json"))
        except ValueError:
            old = {}
        # One number per stretch on the access point, so the screen opens once
        # for it; brief looks for a saved network don't start a new one.
        self.session = old.get("session", 0)
        self.applied = int(read(RUN + "/applied") or 0)
        self.status = None
        self.mode = mode()
        self.dev = None          # the interface the access point was opened on
        self.up_since = None
        self.quiet_since = None
        self.next_look = 0
        self.busy_scans = 0
        self.retry_at = 0
        self.failures = 0
        self.warned = False
        self.probing = False     # down only to look for a saved network
        self.reset_search()
        self.country = None
        self.country_at = -1e9

    def reset_search(self):
        self.since = None
        self.scans = 0
        self.mark = 0
        self.asked = -1e9
        self.in_range = False

    def say(self, state, reason="", **extra):
        now = clock()
        if now - self.country_at > 300:
            self.country, self.country_at = country(), now
        new = dict({"mode": self.mode, "state": state, "reason": reason, "clients": 0, "network": ""}, **extra)
        new.update(session=self.session, country=self.country, address=ADDRESS)
        if new == self.status:
            return
        if not self.status or (state, reason) != (self.status["state"], self.status["reason"]):
            log(state + (": " + reason if reason else ""))
        self.status = new
        write(RUN + "/status.json", json.dumps(new) + "\n", 0o644)

    # The firewall admits DHCP only on interfaces in this set, so only while
    # the access point is up. Repeated each tick: reloading the rules empties it.
    def open_door(self, dev):
        self.dev = dev
        rc, _ = run("nft", "add", "element", "inet", "rx_firewall", "ap_ifs", '{ "%s" }' % dev)
        if rc and not self.warned and run("nft", "list", "table", "inet", "rx_firewall")[0] == 0:
            self.warned = True
            log("the firewall has no ap_ifs set, so phones get no address; run setup.sh --only firewall")
        unit = "rx-wifi-dhcp@%s.service" % dev
        if run("systemctl", "is-active", "--quiet", unit)[0]:
            run("systemctl", "reset-failed", unit)
            if run("systemctl", "start", unit)[0]:
                log("%s would not start; see: journalctl -u %s" % (unit, unit))

    def close_door(self, dev):
        run("systemctl", "stop", "rx-wifi-dhcp@%s.service" % dev)
        run("nft", "flush", "set", "inet", "rx_firewall", "ap_ifs")
        self.dev = None
        self.up_since = None

    def start_ap(self, dev, now, why):
        if now < self.retry_at:
            return
        name, password = credentials()
        bad = problem(name, password)
        if bad:
            self.retry_at = now + 30
            self.say("failed", "%s: %s" % (CONF, bad))
            return
        self.applied = stamp()
        write(RUN + "/applied", "%d\n" % self.applied, 0o600)
        text = keyfile(name, password)
        if read(PROFILE_FILE) != text:
            write(PROFILE_FILE, text, 0o600)
        run("nmcli", "connection", "load", PROFILE_FILE)
        rc, out = run("nmcli", "--wait", "30", "connection", "up", "uuid", PROFILE_UUID, "ifname", dev)
        if rc:
            self.failures += 1
            self.retry_at = now + min(30 * self.failures, 300)
            last = out.strip().splitlines()
            self.say("failed", "the access point would not start: " + (last[-1] if last else "nmcli gave up"))
            return
        if not self.probing:
            self.session += 1
        if self.in_range:     # a saved network is here but wouldn't connect
            self.next_look = now + RETRY
        elif not self.probing:
            self.next_look = now + LOOK
        self.failures, self.retry_at, self.probing = 0, 0, False
        self.reset_search()
        self.quiet_since = self.up_since = clock()
        self.open_door(dev)
        self.say("ap", why, clients=clients(dev) or 0)

    def stop_ap(self, dev):
        run("nmcli", "connection", "down", "uuid", PROFILE_UUID)
        self.close_door(dev)

    def on_ap(self, dev, now):
        if self.up_since is None:    # already up when this service (re)started
            self.up_since = self.quiet_since = now
            self.next_look = max(self.next_look, now + LOOK)
        if self.mode == "off":
            self.stop_ap(dev)
            self.say("off", "off by hand")
            return
        if stamp() != self.applied:  # the owner changed the name or password
            self.stop_ap(dev)
            self.start_ap(dev, now, "restarted with the new name or password")
            return
        self.open_door(dev)
        n = clients(dev)
        if n != 0:                   # unknown counts as somebody
            self.quiet_since = now
        self.say("ap", "on by hand" if self.mode == "on" else "no saved network in range", clients=n or 0)
        if self.mode == "auto" and now - self.quiet_since >= QUIET and now >= self.next_look:
            self.look(dev, now)

    def look(self, dev, now):
        """Is a saved network back? Only called while nobody is connected."""
        names = saved()
        self.next_look = now + LOOK
        if not names:
            return
        seen = None if any(names.values()) else scan_on_ap(dev)
        if seen is False:
            self.busy_scans += 1
            if self.busy_scans < 3:
                return
            seen = None
        self.busy_scans = 0
        if seen is None:
            # NetworkManager can't scan as an access point and neither can this
            # driver: go off the air for a few seconds, less often.
            self.next_look = now + LOOK_BLIND
        elif not seen & set(names):
            return
        if clients(dev) != 0:        # somebody joined during the scan
            self.quiet_since = now
            return
        self.probing = True
        self.stop_ap(dev)
        self.reset_search()
        self.say("looking", "checking for a saved network")

    def search(self, dev, state, now):
        """Not connected to anything. Give a saved network its chance first."""
        if self.since is None:
            self.reset_search()
            self.since = self.mark = now
        done = last_scan(dev)
        if done is not None and done > self.mark:
            self.mark = done
            self.scans += 1
            self.in_range = bool(set(saved()) & visible(dev))
        connecting = state.startswith("connecting") or state == "deactivating"
        if not connecting and now - self.asked >= 10:
            self.asked = now
            run("nmcli", "device", "wifi", "rescan", "ifname", dev)
        waited = now - self.since
        if connecting or self.in_range:
            if waited >= STUCK:
                self.in_range = True
                self.start_ap(dev, now, "a saved network is in range but would not connect")
            else:
                self.say("looking", "joining a saved network")
        elif self.scans >= (1 if self.probing else 2) and (self.probing or waited >= SEARCH):
            self.start_ap(dev, now, "no saved network in range")
        else:
            self.say("looking", "looking for a saved network")

    def tick(self):
        now = clock()
        new = mode()
        if new != self.mode:
            log("set to %s by hand" % new)
            self.mode = new
            self.retry_at = 0
            if new == "auto":        # don't make the owner wait to go back
                self.next_look = now
                if self.quiet_since is not None and (self.status or {}).get("clients") == 0:
                    self.quiet_since = now - QUIET
        try:
            found = device()
        except OSError as exc:
            self.reset_search()
            self.say("waiting", str(exc))
            return
        if not found:
            self.reset_search()
            self.say("waiting", "no Wi-Fi device")
            return
        dev, state, connection = found
        if connection == PROFILE:
            if state.startswith("connected"):
                self.on_ap(dev, now)
            return
        if self.up_since is not None or self.dev is not None or self.status is None:
            self.close_door(self.dev or dev)
        if self.mode == "off":
            self.reset_search()
            self.probing = False
            if state.startswith("connected"):
                self.say("online", "off by hand", network=connection)
            else:
                self.say("off", "off by hand")
        elif wifi_blocked():
            # Raspberry Pi images keep Wi-Fi off until its country is set. Which
            # country is the owner's to say, so this doesn't turn it on.
            self.reset_search()
            self.say("blocked", "Wi-Fi is turned off. If its country was never set: "
                                "sudo raspi-config, Localisation Options, WLAN Country")
        elif state in ("unavailable", "unmanaged"):
            self.reset_search()
            self.say("waiting", "NetworkManager doesn't manage the Wi-Fi" if state == "unmanaged"
                     else "the Wi-Fi isn't ready")
        elif self.mode == "on":
            self.start_ap(dev, now, "on by hand")
        elif state.startswith("connected"):
            self.reset_search()
            self.probing = False
            self.say("online", network=connection)
        else:
            self.search(dev, state, now)


def serve():
    os.makedirs(RUN, exist_ok=True)
    lock = open(RUN + "/lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit("rx-wifi: already running")
    service = Service()
    if run("nmcli", "--version")[0] == 127:
        service.say("unsupported", "NetworkManager isn't installed, so there is no fallback Wi-Fi")
        return
    while True:
        try:
            service.tick()
        except Exception as exc:     # one bad answer must not end the fallback
            log("%s: %s" % (type(exc).__name__, exc))
        before = (mode(), stamp())
        for _ in range(TICK):
            time.sleep(1)
            if (mode(), stamp()) != before:
                break


def main():
    cmd = sys.argv[1] if len(sys.argv) == 2 else ""
    if cmd not in ("run", "init", "status", "credentials", "set", "on", "off", "auto"):
        sys.exit(__doc__)
    if os.geteuid() != 0:
        sys.exit("rx-wifi: needs root")
    if cmd == "run":
        serve()
    elif cmd == "init":
        init()
    elif cmd == "status":
        print(read(RUN + "/status.json").strip() or "{}")
    elif cmd == "credentials":
        name, password = credentials()
        print(json.dumps({"name": name, "password": password}))
    elif cmd == "set":
        try:
            want = json.load(sys.stdin)
            name, password = str(want["name"]), want["password"]
        except (ValueError, KeyError, TypeError):
            sys.exit("rx-wifi: set wants JSON with name and password on stdin")
        password = new_password() if password is None else str(password)
        why = problem(name, password)
        if why:
            sys.exit("rx-wifi: " + why)
        if (name, password) != credentials():
            save(name, password)
    else:
        write(RUN + "/mode", cmd + "\n", 0o644)


if __name__ == "__main__":
    main()
RXWIFI

    write_file /usr/local/bin/radio-wifi 0755 <<'RADIOWIFI'
#!/usr/bin/env python3
"""Managed by rx/setup.sh: 'radio wifi', the uConsole's own Wi-Fi.

With no saved network in range, the uConsole makes its own, so a phone can
still reach rxd at http://cp.local. The name and password come up on its
screen. It shares no internet.

  radio wifi           show the name, password and QR code again (q closes it)
  radio wifi status    what the Wi-Fi is doing, and how many are connected
  radio wifi on        use its own network now, even with a saved one in range
  radio wifi off       never use its own network
  radio wifi auto      back to normal: only with no saved network in range
  radio wifi set       change the name or password
  radio wifi help      this

on and off last until you change them or reboot. In auto, it goes back to a
saved network only when nobody has been connected for five minutes.
"""
import fcntl
import json
import os
import re
import select
import shutil
import socket
import subprocess
import sys
import termios
import time
import tty

HELPER = "/usr/local/sbin/rx-wifi"
STATUS = "/run/rx/wifi/status.json"
URL = "http://cp.local"
PLAIN_URL = "http://10.0.0.1"    # for a phone that can't look up .local names
CLASS = "rx-wifi"
SELF = "/usr/local/bin/radio-wifi"


def say(msg, kind=None):
    print("radio: " + msg, file=sys.stderr)
    # From dmenu or a launcher there is no terminal; surface what matters.
    if kind and os.environ.get("DISPLAY") and not sys.stderr.isatty() and shutil.which("i3-nagbar"):
        subprocess.Popen(["i3-nagbar", "-t", kind, "-m", "radio: " + msg],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def die(msg):
    say(msg, "error")
    sys.exit(1)


def status():
    try:
        with open(STATUS, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def helper(*args, text=None):
    p = subprocess.run(["sudo", "-n", HELPER, *args], input=text, capture_output=True, text=True)
    if p.returncode:
        die(p.stderr.strip() or "%s failed; re-run setup.sh --only wifi" % HELPER)
    return p.stdout


def credentials():
    c = json.loads(helper("credentials"))
    if not c["name"] or not c["password"]:
        die("no Wi-Fi name and password yet; run: sudo rx-wifi init")
    return c["name"], c["password"]


def runtime(name):
    return os.path.join(os.environ.get("XDG_RUNTIME_DIR") or "/run/user/%d" % os.getuid(), name)


# ------------------------------------------------------------------ the QR code

def wifi_uri(name, password):
    """What phone cameras read as 'join this network'."""
    def esc(s):
        return re.sub(r'([\\;,:"])', r"\\\1", s)
    ssid = esc(name)
    if re.fullmatch(r"(?:[0-9A-Fa-f]{2})+", name):
        ssid = '"%s"' % ssid   # else it reads as hexadecimal bytes
    return "WIFI:T:WPA;S:%s;P:%s;;" % (ssid, esc(password))


def qr(text):
    """Rows of booleans, True for dark, with the quiet zone; [] without qrencode."""
    try:
        # On stdin: the process list shows arguments to everybody.
        p = subprocess.run(["qrencode", "-t", "ASCII", "-m", "4", "-l", "M"], input=text,
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return []
    rows = [line for line in p.stdout.split("\n") if line]
    return [[line[i] == "#" for i in range(0, len(line), 2)] for line in rows] if p.returncode == 0 else []


# ------------------------------------------------------------------- the screen

# A 5x7 font, five columns a letter, the lowest bit at the top (the eighth row
# is for descenders). Space to '~'. The terminal's own font has one size, so
# the screen draws its letters from these, in blocks.
FONT = bytes.fromhex(
    "0000000000" "00005f0000" "0007000700" "147f147f14" "242a7f2a12" "2313086462" "3649562050" "0008070300"
    "001c224100" "0041221c00" "2a1c7f1c2a" "08083e0808" "0080703000" "0808080808" "0000606000" "2010080402"
    "3e5149453e" "00427f4000" "7249494946" "2141494d33" "1814127f10" "2745454539" "3c4a494931" "4121110907"
    "3649494936" "464949291e" "0000240000" "0040340000" "0008142241" "1414141414" "0041221408" "0201590906"
    "3e415d594e" "7c1211127c" "7f49494936" "3e41414122" "7f4141413e" "7f49494941" "7f09090901" "3e41415173"
    "7f0808087f" "00417f4100" "2040413f01" "7f08142241" "7f40404040" "7f021c027f" "7f0408107f" "3e4141413e"
    "7f09090906" "3e4151215e" "7f09192946" "2649494932" "03017f0103" "3f4040403f" "1f2040201f" "3f4038403f"
    "6314081463" "0304780403" "6159494d43" "007f414141" "0204081020" "004141417f" "0402010204" "4040404040"
    "0003070800" "2054545478" "7f28444438" "3844444428" "384444287f" "3854545418" "00087e0902" "18a4a49c78"
    "7f08040478" "00447d4000" "2040403d00" "7f10284400" "00417f4000" "7c04780478" "7c08040478" "3844444438"
    "fc18242418" "18242418fc" "7c08040408" "4854545424" "04043f4424" "3c4040207c" "1c2040201c" "3c4030403c"
    "4428102844" "4c9090907c" "4464544c44" "0008364100" "0000770000" "0041360800" "0201020402")

INK, DIM, PAPER, QR_DARK, QR_LIGHT = range(5)
COLORS = {INK: "242;240;234", DIM: "185;192;199", PAPER: "16;20;24", QR_DARK: "0;0;0", QR_LIGHT: "255;255;255"}


def glyph(ch):
    """Its columns, without the blank ones at its sides."""
    if ch == " ":
        return b"\0\0\0"
    i = (ord(ch) - 32) * 5 if " " < ch <= "~" else (ord("?") - 32) * 5
    return FONT[i:i + 5].strip(b"\0")


def width(text, scale):
    return scale * (sum(len(glyph(c)) + 1 for c in text) - 1)


def wrap(text, room, scale):
    lines, cur = [], ""
    for c in text:
        if cur and width(cur + c, scale) > room:
            lines.append(cur)
            cur = ""
        cur += c
    return lines + [cur]


def big(text, room, scale=3):
    """(scale, lines): on one line as large as fits, or wrapped at the smallest."""
    while scale > 1 and width(text, scale) > room:
        scale -= 1
    return scale, wrap(text, room, scale)


class Canvas:
    def __init__(self, w, h):
        self.w, self.h = w, h
        self.px = [[PAPER] * w for _ in range(h)]

    def box(self, x, y, w, h, color):
        for row in self.px[max(y, 0):y + h]:
            for i in range(max(x, 0), min(x + w, self.w)):
                row[i] = color

    def text(self, x, y, text, scale, color):
        for ch in text:
            for col in glyph(ch):
                for bit in range(8):
                    if col >> bit & 1:
                        self.box(x, y + bit * scale, scale, scale, color)
                x += scale
            x += scale

    def ansi(self):
        """Two pixels to a character: the upper half block."""
        out = []
        for r in range(0, self.h - 1, 2):
            line, last = ["\x1b[%d;1H" % (r // 2 + 1)], None
            for pair in zip(self.px[r], self.px[r + 1]):
                if pair != last:
                    line.append("\x1b[38;2;%s;48;2;%sm" % (COLORS[pair[0]], COLORS[pair[1]]))
                    last = pair
                line.append("▀" if pair[0] != pair[1] else " ")
            out.append("".join(line))
        return "".join(out) + "\x1b[0m"


def connected(st):
    """The bottom line of the screen."""
    if st.get("state") == "looking":
        return "Checking for a saved network. One moment."
    if st.get("state") != "ap":
        return "This network is off right now."
    n = st.get("clients", 0)
    return "Nobody connected yet." if not n else "%d device%s connected." % (n, "" if n == 1 else "s")


def draw(w, h, name, password, code, foot):
    """The screen as a Canvas, or None when it doesn't fit."""
    edge, gap = 5, 4
    q = len(code)
    size = max(1, min(w * 34 // 100 // q, (h * 60 // 100) // q)) if q else 0
    q *= size
    room = w - 2 * edge - (q + gap if q else 0)
    if room < 100:
        return None
    rows = []       # (text, scale, color, space above)
    for label, value in (("Wi-Fi network", name), ("Password", password)):
        rows.append((label, 1, DIM, 3))
        scale, lines = big(value, room, 2)
        rows += [(line, scale, INK, 1) for line in lines]
    beside = len(rows)
    rows.append(("Then open (or %s)" % PLAIN_URL, 1, DIM, 3))
    scale, lines = big(URL, w - 2 * edge, 2)
    rows += [(line, scale, INK, 1) for line in lines]
    rows += [(line, 1, DIM, 3) for line in wrap(foot + " Press q to close.", w - 2 * edge, 1)]

    # Space is shared out between the rows, in proportion to the last column.
    def place(unit):
        y, at = edge, []
        for i, (_, scale, _, above) in enumerate(rows):
            if i:
                y += above * unit // 2 + 1
            if i == beside and q:
                y = max(y, edge + q + 3)
            at.append(y)
            y += 8 * scale
        return at, y
    fits = [u for u in range(0, 9) if place(u)[1] <= h - edge + 1]
    if not fits:
        return None
    at, _ = place(fits[-1])
    c = Canvas(w, h)
    for (text, scale, color, _), y in zip(rows, at):
        c.text(edge, y, text, scale, color)
    for j, line in enumerate(code):
        for i, dark in enumerate(line):
            c.box(w - edge - q + i * size, edge + j * size, size, size, QR_DARK if dark else QR_LIGHT)
    if q:
        hint = "Scan to join"
        c.text(w - edge - (q + width(hint, 1)) // 2, edge + q + 3, hint, 1, DIM)
    return c


def plain(name, password, code, foot):
    """For SSH, or a terminal too small to draw in."""
    out = ["", "  Wi-Fi network  " + name, "  Password       " + password,
           "  Then open      %s (or %s)" % (URL, PLAIN_URL), "  " + foot, ""]
    if code:
        c = Canvas(len(code[0]), len(code) + len(code) % 2)
        c.box(0, 0, c.w, c.h, QR_LIGHT)
        for j, line in enumerate(code):
            for i, dark in enumerate(line):
                c.box(i, j, 1, 1, QR_DARK if dark else QR_LIGHT)
        out += ["  " + re.sub(r"\x1b\[\d+;1H", "", line) + "\x1b[0m"
                for line in re.split(r"(?=\x1b\[\d+;1H)", c.ansi())[1:]] + [""]
    return "\n".join(out)


def screen():
    """In the terminal window: draw until q, or until the network is gone."""
    lock = open(runtime("rx-wifi-screen.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return
    fd = sys.stdin.fileno()
    before = termios.tcgetattr(fd)
    shown, session, code, gone = None, None, [], 0
    try:
        tty.setcbreak(fd)
        sys.stdout.write("\x1b[?1049h\x1b[?25l")
        while True:
            st = status()
            if st.get("session") != session or not shown:
                session = st.get("session")
                name, password = credentials()
                code = qr(wifi_uri(name, password))
            gone = 0 if st.get("state") in ("ap", "looking") else gone + 1
            if gone > 3:
                return
            size = os.get_terminal_size(fd)
            want = (size, name, password, connected(st))
            if want != shown:
                c = draw(size.columns, size.lines * 2, name, password, code, connected(st))
                sys.stdout.write("\x1b[0m\x1b[2J" + (c.ansi() if c else "\x1b[H" + plain(
                    name, password, code if size.columns > 40 and size.lines > 26 else [],
                    connected(st) + " Press q to close.").replace("\n", "\r\n")))
                sys.stdout.flush()
                shown = want
            if select.select([fd], [], [], 1)[0]:
                key = os.read(fd, 64)
                if not key or b"q" in key.lower() or key == b"\x1b":
                    return
    except KeyboardInterrupt:
        pass
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, before)
        sys.stdout.write("\x1b[0m\x1b[?25h\x1b[?1049l")
        sys.stdout.flush()


def open_window():
    """Full screen on the desktop. A window already open is brought forward."""
    with open(runtime("rx-wifi-screen.lock"), "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            subprocess.run(["i3-msg", "-q", '[class="^%s$"] focus' % CLASS],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return
    # DejaVu and a fixed scale give a cell twice as high as it is wide, 5 by 10
    # or so: some 256 by 144 blocks on this panel, whatever alacritty.toml says.
    subprocess.Popen(["alacritty", "--class", "%s,%s" % (CLASS, CLASS), "--title", "uConsole Wi-Fi",
                      "-o", "font.size=6.25", "-o", 'font.normal.family="DejaVu Sans Mono"',
                      "-o", 'font.normal.style="Book"',
                      "-o", "window.padding.x=0", "-o", "window.padding.y=0",
                      "-e", SELF, "--screen"],
                     env=dict(os.environ, WINIT_X11_SCALE_FACTOR="1"), stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def i3_alive():
    path = os.environ.get("I3SOCK")
    if not path:
        return True
    with socket.socket(socket.AF_UNIX) as s:
        try:
            s.connect(path)
            return True
        except OSError:
            return False


def watch():
    """Started by i3 at login: open the screen once each time the network comes
    up, and not again until it has been away."""
    lock = open(runtime("rx-wifi-watch.lock"), "w")
    fcntl.flock(lock, fcntl.LOCK_EX)      # waits for an older one to notice its i3 is gone
    seen, misses = runtime("rx-wifi-shown"), 0
    while misses < 3:
        st = status()
        if st.get("state") == "ap":
            try:
                with open(seen, encoding="utf-8") as fh:
                    last = fh.read().strip()
            except OSError:
                last = ""
            if str(st.get("session")) != last:
                with open(seen, "w", encoding="utf-8") as fh:
                    fh.write("%s\n" % st.get("session"))
                open_window()
        time.sleep(2)
        misses = 0 if i3_alive() else misses + 1


# ----------------------------------------------------------------- the commands

STATES = {
    "ap": "its own network is up",
    "online": "on a saved network",
    "looking": "looking for a saved network",
    "off": "not connected, and its own network is off",
    "blocked": "turned off",
    "waiting": "not ready",
    "failed": "its own network would not start",
    "unsupported": "no fallback network here",
}
MODES = {"auto": "automatic", "on": "on by hand, until changed or rebooted",
         "off": "off by hand, until changed or rebooted"}


def show_status():
    st = status()
    if not st:
        die("nothing to report; see: systemctl status rx-wifi")
    state = STATES.get(st["state"], st["state"])
    if st["state"] == "online" and st.get("network"):
        state += " (%s)" % st["network"]
    elif st.get("reason") and st["state"] in ("ap", "blocked", "waiting", "failed", "unsupported"):
        state += ": " + st["reason"]
    print("wifi       " + state)
    print("fallback   " + MODES.get(st["mode"], st["mode"]))
    if st["state"] == "ap":
        print("connected  %d" % st["clients"])
        print("open       %s (or %s)" % (URL, PLAIN_URL))
    print("country    " + (st.get("country") or "not set; sudo raspi-config, Localisation Options, WLAN Country"))


def show(focus):
    st = status()
    if not st:
        die("the Wi-Fi service isn't running; see: systemctl status rx-wifi")
    if st["state"] not in ("ap", "looking"):
        say("the uConsole's own network is off: %s. 'radio wifi on' starts it." % (
            STATES.get(st["state"], st["state"])), "warning")
        return
    if focus and os.environ.get("DISPLAY") and shutil.which("alacritty"):
        open_window()
        return
    name, password = credentials()
    print(plain(name, password, qr(wifi_uri(name, password)), connected(st)))


def choose(mode, focus):
    before = status()
    if mode == "on" and before.get("state") == "online":
        print("Leaving the saved network; anything connected through it, SSH included, will drop.", flush=True)
    helper(mode)
    for _ in range(50):
        st = status()
        if st.get("mode") == mode and (mode != "on" or st.get("state") in ("ap", "failed", "blocked", "unsupported")):
            break
        time.sleep(1)
    else:
        die("the Wi-Fi service did not answer; see: systemctl status rx-wifi")
    show_status()
    # The desktop opens the screen by itself when the network comes up.
    if mode == "on" and before.get("state") == "ap":
        show(focus)


def change():
    if not sys.stdin.isatty():
        die("radio wifi set asks questions, so it needs a terminal")
    name, _ = credentials()
    new = input("Network name [%s]: " % name).strip() or name
    print("Password: at least 8 characters. Enter keeps it; 'new' makes three new words.")
    password = input("Password: ").strip()
    if password == "new":
        password = None
    elif not password:
        password = credentials()[1]
    helper("set", text=json.dumps({"name": new, "password": password}))
    if status().get("state") == "ap":
        print("Saved. The network restarts now, so connected phones have to join again.")
    else:
        print("Saved, for the next time the network comes up.")


def main():
    args, focus = sys.argv[1:], True
    if args[:1] == ["--no-focus"]:
        args, focus = args[1:], False
    if args[:1] == ["--complete"]:
        if len(args) < 2:
            print("\n".join(("status", "on", "off", "auto", "set", "help")))
        return
    cmd = args[0] if args else ""
    if len(args) > 1:
        die("radio wifi takes one command (see: radio wifi help)")
    if cmd == "":
        show(focus)
    elif cmd == "status":
        show_status()
    elif cmd in ("on", "off", "auto"):
        choose(cmd, focus)
    elif cmd == "set":
        change()
    elif cmd == "--screen":
        screen()
    elif cmd == "--watch":
        watch()
    elif cmd in ("help", "-h", "--help"):
        print(__doc__.split("\n\n", 1)[1].strip())
    else:
        die("unknown Wi-Fi command '%s' (see: radio wifi help)" % cmd)


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit(130)
RADIOWIFI

    # Addresses for phones, and nothing else. No router or DNS server is
    # offered, because there is no internet here to offer: a phone told of a
    # router would send everything this way and lose its mobile data.
    write_file /etc/rx/wifi-dnsmasq.conf 0644 <<'WIFIDHCP'
# Managed by rx/setup.sh — DHCP for the fallback Wi-Fi (rx-wifi-dhcp@.service).
# port=0: no DNS.
port=0
bind-dynamic
except-interface=lo
dhcp-authoritative
dhcp-range=10.0.0.10,10.0.0.200,255.255.255.0,12h
# Empty: no router (3), no DNS server (6).
dhcp-option=3
dhcp-option=6
dhcp-leasefile=/var/lib/misc/rx-wifi.leases
WIFIDHCP
    write_file /etc/systemd/system/rx-wifi-dhcp@.service 0644 <<'WIFIDHCPUNIT'
[Unit]
Description=Addresses for the fallback Wi-Fi on %i
# Started and stopped by rx-wifi, with the access point.
Wants=rx-wifi-name@%i.service

[Service]
ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --conf-file=/etc/rx/wifi-dnsmasq.conf --interface=%i
Restart=on-failure
RestartSec=2
WIFIDHCPUNIT
    # .local, over mDNS: phones ask the Wi-Fi itself for those names. They may
    # send any other name to mobile data, since this network offers no DNS.
    write_file /etc/systemd/system/rx-wifi-name@.service 0644 <<'WIFINAMEUNIT'
[Unit]
Description=The name cp.local on the fallback Wi-Fi on %i
# Comes and goes with the addresses.
BindsTo=rx-wifi-dhcp@%i.service
After=rx-wifi-dhcp@%i.service avahi-daemon.service
Wants=avahi-daemon.service

[Service]
ExecStart=/usr/bin/avahi-publish -a -R cp.local 10.0.0.1
# Not DynamicUser: D-Bus turns those away.
User=avahi
Restart=always
RestartSec=5
WIFINAMEUNIT
    write_file /etc/systemd/system/rx-wifi.service 0644 <<'WIFIUNIT'
[Unit]
Description=Fallback Wi-Fi: an access point when no saved network is in range
After=NetworkManager.service rx-firewall.service

[Service]
ExecStart=/usr/local/sbin/rx-wifi run
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
WIFIUNIT

    # The desktop user shows the password on the screen and switches modes
    # through this one helper, which checks its own arguments. Validated
    # before installing: a malformed drop-in makes sudo refuse to run at all.
    # The password goes through no write_file and no log line: --dry-run
    # prints what write_file writes.
    if $DRY_RUN; then
      log "[dry-run] rx-wifi init: make a name and password in /etc/rx/wifi.conf (root only) if there are none"
      log "[dry-run] let $DESKTOP_USER run rx-wifi through sudo"
    else
      rx-wifi init || warn "the fallback Wi-Fi has no usable name and password (above)"
      local wifi_sudo; wifi_sudo=$(mktemp)
      printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/rx-wifi\n' "$DESKTOP_USER" > "$wifi_sudo"
      if visudo -cqf "$wifi_sudo" 2>/dev/null; then
        install -m 0440 -o root -g root "$wifi_sudo" /etc/sudoers.d/50-rx-wifi
        log "sudo rule installed: $DESKTOP_USER may run rx-wifi"
      else
        warn "sudoers snippet failed validation; not installed"
      fi
      rm -f "$wifi_sudo"
    fi

    run systemctl daemon-reload
    # A restart leaves an access point that is up, and its phones, alone.
    run systemctl enable rx-wifi.service
    run systemctl restart rx-wifi.service || warn "rx-wifi would not start — see: journalctl -u rx-wifi"

    # Rex's image runs NetworkManager. Installing it here, on an image that
    # uses something else, could take the network down mid-run, so only say so.
    if ! command -v nmcli >/dev/null 2>&1 || ! systemctl is-active --quiet NetworkManager; then
      warn "NetworkManager is not running, so there is no fallback Wi-Fi"
      note "Fallback Wi-Fi needs NetworkManager, which is not running here. Everything else works without it. To use it, move Wi-Fi to NetworkManager (sudo raspi-config, Advanced Options, Network Config), then reboot."
    fi
    if ! $DRY_RUN && ! grep -qs 'ap_ifs.*dport 5353' /etc/rx/firewall.nft; then
      warn "the firewall rules don't admit DHCP for the fallback Wi-Fi yet — run --only firewall"
    fi
    # Which radio rules apply is the owner's to say, as with LORA_REGION; the
    # access point stays on channel 6, which is allowed everywhere.
    local wifi_country; wifi_country=$(iw reg get 2>/dev/null | awk '/^country/ && !n++ {sub(":","",$2); print $2}') || wifi_country=""
    case $wifi_country in
      ''|00|99)
        note "The Wi-Fi country is not set (or not reported), and Wi-Fi can stay switched off until it is: sudo raspi-config, Localisation Options, WLAN Country. This script does not guess it." ;;
      *) log "Wi-Fi country: $wifi_country" ;;
    esac

    log "fallback Wi-Fi installed (radio wifi)"
    note "Fallback Wi-Fi: with no saved network in range for about 30 seconds, the uConsole makes its own and shows the name and password on its screen. rxd is then at http://cp.local (or http://10.0.0.1). 'radio wifi' shows the screen again, 'radio wifi on' tries it now, 'radio wifi set' changes the name or password. The screen opens by itself only after the next login to i3 (reboot)."
  fi

  # ------------------------------------------------------------------ claude

  if want claude; then
    section "Claude Code"

    # The signed apt repo rather than the native curl|bash installer. That
    # installer puts everything under $HOME and explicitly refuses to run
    # under sudo -- here it would either abort or land in /root/.local/bin,
    # where the desktop user's shell would never find it. apt also makes this
    # step idempotent for free and folds updates into the normal upgrade path.
    if ! pkg_available claude-code; then
      apt_install curl gnupg
      if $DRY_RUN; then
        log "[dry-run] add downloads.claude.ai apt repo (key ${CLAUDE_KEY_FP})"
      else
        install -d -m 0755 /etc/apt/keyrings
        if curl -fsSL --max-time 30 "$CLAUDE_KEY_URL" -o "$CLAUDE_KEY"; then
          # Check the key is the expected one before trusting it. A truncated
          # or captive-portal-mangled download otherwise shows up much later
          # as an opaque NO_PUBKEY error, and a substituted key would be worse.
          local fp
          fp=$(gpg --show-keys --with-colons "$CLAUDE_KEY" 2>/dev/null \
               | awk -F: '/^fpr:/{print $10; exit}')
          if [[ $fp == "$CLAUDE_KEY_FP" ]]; then
            printf 'deb [signed-by=%s] https://downloads.claude.ai/claude-code/apt/stable stable main\n' \
              "$CLAUDE_KEY" > "$CLAUDE_LIST"
            apt_update_soft
            log "added the Claude Code apt repo (key verified)"
          else
            rm -f "$CLAUDE_KEY"
            warn "claude-code signing key fingerprint mismatch (got '${fp:-none}', expected $CLAUDE_KEY_FP) — repo NOT added"
          fi
        else
          warn "could not fetch the Claude Code signing key"
        fi
      fi
    fi

    if pkg_available claude-code || $DRY_RUN; then
      apt_install claude-code
      log "installed claude-code"
      note "Claude Code: run 'claude' to start; log in via the browser prompt. Needs a Pro/Max/Team/Enterprise or Console account (the free plan does not include it)."
      note "Claude Code installed from apt does not auto-update: 'sudo apt upgrade claude-code'."
    else
      warn "claude-code not available from apt"
      note "Claude Code was not installed. Fall back to the native installer, run as your own user and NOT with sudo: curl -fsSL https://claude.ai/install.sh | bash"
    fi
  fi

  # --------------------------------------------------------------- AIO board

  local AIO_VIA_PACKAGE=false
  if want aio; then
    section "HackerGadgets AIO v2 board"
    require_akrex_repo

    if pkg_available hackergadgets-uconsole-aio-board; then
      log "vendor metapackage available — using it"
      # No --install-recommends: the Recommends are tar1090, sdrpp-brown (an
      # SDR++ build, which rxd replaces) and pygpsclient. tar1090 is an ADS-B
      # stack that builds from source in its postinst (pulling gcc, make, git,
      # lighttpd, tk-dev) and starts readsb, which claims the RTL-SDR and
      # fails when none is visible. Only Depends: rtl-sdr is required here.
      if run apt-get install -y --no-install-recommends hackergadgets-uconsole-aio-board; then
        AIO_VIA_PACKAGE=true
      else
        warn "hackergadgets-uconsole-aio-board failed to install — falling back to manual overlays"
        note "The AIO metapackage failed. Check 'sudo dpkg --configure -a' output; the boot overlays were written by hand instead."
      fi
    else
      log "vendor metapackage not in any configured repo — writing overlays by hand"
      note "hackergadgets-uconsole-aio-board was unavailable; boot config was written manually. If you later add Rex's ClockworkPi apt repo, the metapackage is the more maintainable path."
    fi

    # The metapackage's postinst writes into the desktop user's home while
    # running as root -- a pygpsclient venv, a .cache directory, an installer
    # script. A root-owned .cache in particular breaks any GUI app that tries
    # to write its own cache, so hand these back.
    if ! $DRY_RUN; then
      local stray
      while IFS= read -r stray; do
        [[ -n $stray ]] || continue
        chown -R "${DESKTOP_USER}:${USER_GROUP}" "$stray" 2>/dev/null \
          && log "reclaimed $(basename "$stray") from root"
      done < <(find "$USER_HOME" -mindepth 1 -maxdepth 1 ! -user "$DESKTOP_USER" 2>/dev/null)
    fi

    # aiov2_ctl drives the v2 power rails and reapplies them at boot. Install
    # it regardless of which path above ran — the metapackage may or may not
    # include it, and the rails are what make the board respond at all.
    if command -v aiov2_ctl >/dev/null 2>&1; then
      log "aiov2_ctl already installed"
    else
      apt_install python3 python3-pyqt6
      if [[ -d $AIOV2_DIR/.git ]]; then
        run git -C "$AIOV2_DIR" pull --ff-only
      else
        run git clone --depth 1 "$AIOV2_REPO" "$AIOV2_DIR"
      fi
      if ! run python3 "$AIOV2_DIR/aiov2_ctl.py" --install; then
        warn "aiov2_ctl install failed — falling back to a plain pinctrl rail unit"
      fi
    fi

    if command -v aiov2_ctl >/dev/null 2>&1 || $DRY_RUN; then
      local rail
      local rail
      for rail in "${BOOT_RAILS[@]}"; do
        # Current state, and separately the state applied at boot. These are
        # distinct in aiov2_ctl: `aiov2_ctl SDR on` powers the rail now, while
        # aiov2-rails-boot.service replays only what --boot-rail has recorded,
        # so setting just the former leaves every rail dark after a reboot.
        run aiov2_ctl "$rail" on || warn "aiov2_ctl $rail on failed"
        run aiov2_ctl --boot-rail "$rail" on || warn "could not set $rail to come up at boot"
      done
      # GPS and LoRa are deliberately not touched rather than forced off, so a
      # re-run does not undo a rail you switched on by hand.
      run systemctl enable aiov2-rails-boot.service \
        || warn "aiov2-rails-boot.service not found; rails may not persist across reboot"
      log "power rails on now and at boot: ${BOOT_RAILS[*]} (others left as-is)"
    else
      # Fallback: raw pinctrl plus our own oneshot, so the board still comes
      # up with its rails on even without the vendor tooling.
      apt_install pinctrl || apt_install raspi-utils || true
      write_file /usr/local/sbin/uconsole-aio-rails 0755 <<'RAILS'
#!/bin/sh
# Managed by rx/setup.sh — AIO v2 GPIO power rails.
#
#   usage: uconsole-aio-rails [on|off]           boot rails (SDR + USB hub)
#          uconsole-aio-rails <RAIL> [on|off]    one rail by name
#
# Rails: GPS LORA SDR USB. Only the boot set comes up automatically; the
# RTL-SDR needs USB too, being an internal USB device behind the AIO hub.
set -eu

rail_pin() {
    case "$1" in
        GPS)  echo __RAIL_GPS__ ;;
        LORA) echo __RAIL_LORA__ ;;
        SDR)  echo __RAIL_SDR__ ;;
        USB)  echo __RAIL_USB__ ;;
        *)    echo "unknown rail: $1 (GPS LORA SDR USB)" >&2; exit 2 ;;
    esac
}

level_for() {
    case "$1" in
        on)  echo dh ;;
        off) echo dl ;;
        *)   echo "usage: $0 [RAIL] [on|off]" >&2; exit 2 ;;
    esac
}

case "${1:-}" in
    GPS|LORA|SDR|USB)
        pin=$(rail_pin "$1")
        lvl=$(level_for "${2:-on}")
        pinctrl "$pin" op
        pinctrl "$pin" "$lvl"
        ;;
    *)
        lvl=$(level_for "${1:-on}")
        for r in __BOOT_RAILS__; do
            pin=$(rail_pin "$r")
            pinctrl "$pin" op
            pinctrl "$pin" "$lvl"
        done
        ;;
esac
RAILS
      if ! $DRY_RUN; then
        sed -i \
          -e "s|__RAIL_GPS__|${RAIL_GPS}|" \
          -e "s|__RAIL_LORA__|${RAIL_LORA}|" \
          -e "s|__RAIL_SDR__|${RAIL_SDR}|" \
          -e "s|__RAIL_USB__|${RAIL_USB}|" \
          -e "s|__BOOT_RAILS__|${BOOT_RAILS[*]}|" \
          /usr/local/sbin/uconsole-aio-rails
      fi
      write_file /etc/systemd/system/uconsole-aio-rails.service 0644 <<'UNIT'
[Unit]
Description=uConsole AIO v2 power rails
DefaultDependencies=no
After=sysinit.target
Before=basic.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/uconsole-aio-rails on

[Install]
WantedBy=sysinit.target
UNIT
      run systemctl daemon-reload
      run systemctl enable uconsole-aio-rails.service
      run /usr/local/sbin/uconsole-aio-rails on || warn "pinctrl rail enable failed (pinctrl missing?)"
      log "power rails on via pinctrl fallback unit: ${BOOT_RAILS[*]}"
    fi
  fi

  # ----------------------------------------------------- boot config (CM4)

  # --------------------------------------------------------- boot config

  # The overlays this hardware needs, independent of which sections are
  # running. Building the list from the active sections means `--only gps`
  # rewrites the block with just the GPS lines and silently drops the RTC and
  # SPI overlays the other subsystems depend on.
  #
  # Lines already set elsewhere in config.txt are skipped rather than
  # repeated: the AIO metapackage writes some of these itself, and a second
  # dtoverlay for the same device would try to instantiate it twice.
  if [[ -f $BOOT_DIR/config.txt ]]; then
    section "Boot configuration ($BOOT_DIR/config.txt)"

    # The uConsole CM4 overlay enables SPI4 on GPIO 4 (CS), 6 (MOSI) and 7
    # (clock) and has no parameter to turn it off. The bus is dead with the
    # AIO fitted anyway -- GPIO 7 is the SDR rail -- but its driver still
    # claims GPIO 6 first, and pps-gpio then fails to probe ("pin gpio6
    # already requested by fe204800.spi"), so there is no PPS at all. This
    # overlay switches SPI4 back off; it has to load after the uConsole one
    # and before pps-gpio, which its place in the block below gives it.
    local spi4_off=uconsole-aio-spi4-off spi4_line=""
    if [[ -d $BOOT_DIR/overlays ]]; then
      apt_install device-tree-compiler
      write_file "/usr/local/share/uconsole/${spi4_off}.dts" 0644 <<'DTS'
// Managed by rx/setup.sh — disable SPI4 so pps-gpio can claim GPIO 6.
/dts-v1/;
/plugin/;

/ {
    compatible = "brcm,bcm2711";

    fragment@0 {
        target-path = "/soc/spi@7e204800";
        __overlay__ {
            status = "disabled";
        };
    };
};
DTS
      if $DRY_RUN; then
        log "[dry-run] compile ${spi4_off}.dtbo into $BOOT_DIR/overlays"
        spi4_line="dtoverlay=${spi4_off}"
      elif dtc -I dts -O dtb -o "$BOOT_DIR/overlays/${spi4_off}.dtbo" \
               "/usr/local/share/uconsole/${spi4_off}.dts"; then
        spi4_line="dtoverlay=${spi4_off}"
      else
        warn "could not build ${spi4_off}.dtbo — SPI4 keeps GPIO 6 and PPS will not bind"
      fi
    fi

    local -a want_overlays=(
      "dtparam=i2c_arm=on"                 # RTC bus
      "dtoverlay=i2c-rtc,pcf85063a"        # RTC
      "enable_uart=1"                      # GPS on the PL011
      ${spi4_line:+"$spi4_line"}           # frees GPIO 6 for the PPS line
      "dtoverlay=pps-gpio,gpiopin=6"       # GPS PPS for chrony
      "dtparam=spi=on"
      "dtoverlay=spi1-1cs"                 # LoRa: creates /dev/spidev1.0
    )

    local -a stanza=("[all]" "# HackerGadgets AIO v2 on uConsole CM4")
    local ov existing
    existing=$(sed "\|^${BEGIN_MARK}\$|,\|^${END_MARK}\$|d" "$BOOT_DIR/config.txt" \
               | grep -vE '^[[:space:]]*#')
    for ov in "${want_overlays[@]}"; do
      if printf '%s\n' "$existing" | grep -qxF "$ov"; then
        log "already set elsewhere: $ov"
      else
        stanza+=("$ov")
        log "adding: $ov"
      fi
    done

    if (( ${#stanza[@]} > 2 )); then
      printf '%s\n' "${stanza[@]}" | apply_block "$BOOT_DIR/config.txt"
      note "Boot overlays changed — a reboot is required before RTC/GPS/LoRa work."
    else
      # Still rewrite, so a block left over from an earlier narrower run is
      # replaced by the full set rather than kept.
      printf '%s\n' "${stanza[@]}" | apply_block "$BOOT_DIR/config.txt"
      log "all required overlays already present"
    fi
  fi

  # --------------------------------------------------------------------- rtc

  if want rtc; then
    section "Real-time clock"
    apt_install i2c-tools

    # The kernel probes the PCF85063A early in boot, before aiov2-rails-boot
    # has brought the AIO rails up, gets no answer ("RTC chip is not present",
    # -121) and gives up -- so /dev/rtc0 never appears and the clock boots at
    # whatever date systemd last knew. The chip answers fine once the rails
    # are on, so bind it then, and load the time from it before chrony starts.
    #
    # The same script seeds the chip when the system clock is already
    # disciplined, which is the state any re-run of this script finds it in.
    # That replaces a manual 'hwclock -w' that could never work while the
    # chip was unbound.
    write_file /usr/local/sbin/uconsole-rtc 0755 <<'RTC'
#!/bin/sh
# Managed by rx/setup.sh — bind the AIO v2 RTC once the power rails are up,
# then either load the system clock from it (boot) or seed it (clock synced).
set -u

if [ ! -e /dev/rtc0 ]; then
    for dev in /sys/bus/i2c/devices/*-0051; do
        [ -e "$dev" ] || continue
        [ -e "$dev/driver" ] && continue
        # The rail may still be settling; give the chip a few seconds.
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            echo "${dev##*/}" > /sys/bus/i2c/drivers/rtc-pcf85063/bind 2>/dev/null && break
            sleep 1
        done
    done
fi

if [ ! -e /dev/rtc0 ]; then
    echo "uconsole-rtc: no RTC bound — the chip is not answering at 0x51" >&2
    exit 1
fi

# At boot this runs before chrony, so 'tracking' fails and the RTC is read.
# Run later against a disciplined clock, it writes the chip instead -- never
# the other way round, which would step good time back to the RTC's drift.
if chronyc -n tracking 2>/dev/null | grep -q '^Leap status *: Normal'; then
    hwclock --systohc && echo "uconsole-rtc: RTC seeded from the synchronised system clock"
elif hwclock --hctosys; then
    echo "uconsole-rtc: system clock set from the RTC"
else
    # A chip that lost power (flat or missing CR1220) holds no valid time.
    # The clock then keeps fake-hwclock's restore until GPS or NTP fixes it.
    echo "uconsole-rtc: RTC holds no valid time; system clock left alone" >&2
fi
exit 0
RTC
    write_file /etc/systemd/system/uconsole-rtc.service 0644 <<'UNIT'
[Unit]
Description=uConsole AIO v2 RTC (bind after the power rails, then load time)
After=aiov2-rails-boot.service uconsole-aio-rails.service fake-hwclock.service
Before=chrony.service time-sync.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/uconsole-rtc

[Install]
WantedBy=multi-user.target
UNIT
    run systemctl daemon-reload
    run systemctl enable uconsole-rtc.service
    # Not --now: start is a no-op on an already-active oneshot, so call the
    # script directly; on a synced clock that binds and seeds the chip.
    run /usr/local/sbin/uconsole-rtc || warn "RTC did not bind — see 'dmesg | grep -i rtc'"

    # fake-hwclock stays on as the fallback for a flat CR1220. It restores
    # the last-saved time early in boot and only ever moves the clock
    # forward, and uconsole-rtc runs after it, so a working RTC still wins.
    if pkg_installed fake-hwclock; then
      run systemctl enable fake-hwclock
      log "fake-hwclock enabled as the fallback behind the RTC"
    fi
    note "RTC: 'systemctl status uconsole-rtc' says whether the chip bound and which way time went. 'Power loss detected' in dmesg after a full power-off means the CR1220 is flat, missing or in backwards."
  fi

  # --------------------------------------------------------------------- gps

  if want gps; then
    section "GPS"
    apt_install gpsd gpsd-clients pps-tools minicom

    # The kernel serial console owns /dev/ttyS0 and will fight gpsd for it.
    if [[ -f $BOOT_DIR/cmdline.txt ]] && grep -q 'console=serial0,115200' "$BOOT_DIR/cmdline.txt"; then
      if $DRY_RUN; then
        log "[dry-run] strip console=serial0,115200 from cmdline.txt"
      else
        sed -i 's/console=serial0,115200 *//' "$BOOT_DIR/cmdline.txt"
      fi
      log "removed serial console from cmdline.txt"
    fi
    run systemctl disable --now serial-getty@ttyS0.service 2>/dev/null || true

    write_file /etc/default/gpsd 0644 <<'GPSD'
# Managed by rx/setup.sh — AIO v2 GPS on the CM4 PL011 UART.
START_DAEMON="true"
USBAUTO="false"
DEVICES="/dev/ttyS0"
# -n polls the receiver without waiting for a client to connect.
GPSD_OPTIONS="-n -s 9600"
GPSD
    # The service, not just the socket: socket activation only starts gpsd when
    # a client connects to 2947, and chrony reads shared memory rather than
    # that socket -- so under socket activation alone gpsd would never run and
    # no time would ever reach chrony.
    run systemctl enable gpsd.socket
    run systemctl enable --now gpsd.service || warn "gpsd.service would not start"
    log "gpsd running against /dev/ttyS0 @ 9600"

    # GPS-disciplined time. This matters off-grid: JS8 and FT8 need sub-second
    # accuracy, which is exactly when there is no network to get it from.
    apt_install chrony
    # Only one thing may discipline the clock.
    run systemctl disable --now systemd-timesyncd 2>/dev/null || true

    # chronyd treats a refclock it cannot open as fatal, so a missing
    # /dev/pps0 (pps-gpio failing to claim its pin, say) used to leave the
    # box with no time daemon at all -- not even NTP. The PPS refclock is
    # therefore generated at each chrony start, and only when the kernel has
    # a real PPS source; without one chrony still runs on NMEA and the pool.
    #
    # It also picks the device rather than assuming pps0: gpsd registers its
    # own line-discipline source on the UART, which takes pps0 whenever
    # pps-gpio is absent and carries no pulses on this board.
    write_file /usr/local/sbin/uconsole-pps 0755 <<'PPS'
#!/bin/sh
# Managed by rx/setup.sh — writes chrony's PPS refclock only if a kernel GPIO
# PPS source exists. Runs before each chronyd start (chrony.service drop-in).
# udev runs it with 'hotplug' when a PPS source appears after that; chronyd
# cannot add a refclock while running, so it is restarted if the answer changed.
set -u

dir=/run/uconsole-pps
conf=$dir/pps.conf

want= name=
for src in /sys/class/pps/pps*; do
    [ -r "$src/name" ] || continue
    # Line-discipline sources (gpsd on the UART) name their tty in 'path';
    # the pps-gpio source leaves it empty.
    [ -n "$(cat "$src/path" 2>/dev/null)" ] && continue
    dev=/dev/${src##*/}
    [ -c "$dev" ] || continue
    want="refclock PPS $dev refid PPS lock NMEA"
    name=$(cat "$src/name")
    break
done

if [ "${1:-}" = hotplug ]; then
    [ "$want" = "$(cat "$conf" 2>/dev/null)" ] && exit 0
    # The restart re-runs this script without 'hotplug', which writes the file.
    exec systemctl --no-block try-restart chrony.service
fi

mkdir -p "$dir"
if [ -n "$want" ]; then
    printf '%s\n' "$want" > "$conf"
    echo "uconsole-pps: PPS refclock on $dev ($name)"
else
    rm -f "$conf"
    echo "uconsole-pps: no kernel PPS source (see 'dmesg | grep -i pps'); chrony runs on NMEA and NTP only" >&2
fi
exit 0
PPS
    write_file /etc/systemd/system/chrony.service.d/10-uconsole-pps.conf 0644 <<'DROPIN'
# Managed by rx/setup.sh — decide at each start whether there is a PPS
# device for chronyd to open. '+' runs it unsandboxed, as root.
[Service]
ExecStartPre=+/usr/local/sbin/uconsole-pps
DROPIN
    # A PPS source that registers after chrony is up (a late module load, a
    # runtime overlay) is picked up without waiting for a reboot.
    write_file /etc/udev/rules.d/90-uconsole-pps.rules 0644 <<'PPSRULE'
# Managed by rx/setup.sh — tell chrony when a kernel PPS source appears.
ACTION=="add", SUBSYSTEM=="pps", RUN+="/usr/local/sbin/uconsole-pps hotplug"
PPSRULE
    run systemctl daemon-reload
    run udevadm control --reload

    local chrony_conf=/etc/chrony/chrony.conf
    local chrony_drop=/etc/chrony/conf.d/10-uconsole-gps.conf
    local chrony_target="$chrony_conf"
    [[ -d /etc/chrony/conf.d ]] && chrony_target="$chrony_drop"

    # rtcsync is in Debian's shipped chrony.conf; declaring it twice is a
    # config error, so only add it when it is not already there.
    local rtcsync_line=""
    if ! grep -qs '^[[:space:]]*rtcsync' "$chrony_conf"; then
      rtcsync_line=$'\n# Keep the battery-backed RTC in step, so the clock is right at boot\n# before any GPS fix or network.\nrtcsync'
    fi

    if [[ $chrony_target == "$chrony_drop" ]]; then
      write_file "$chrony_drop" 0644 <<CHRONYGPS
# Managed by rx/setup.sh — GPS-disciplined time.
#
# gpsd publishes NMEA time on SHM segment 0. That is only good to ~100 ms, so
# it supplies coarse time while the kernel PPS device from the pps-gpio
# overlay (GPIO 6) does the actual disciplining. 'lock NMEA' ties the PPS
# pulses to NMEA's seconds so chrony knows which second each pulse belongs to.
#
# The PPS refclock line is not here: chronyd refuses to start when it cannot
# open the device. /usr/local/sbin/uconsole-pps writes it into the directory
# below before each start, only when a kernel PPS source exists. Without one
# chrony falls back to NMEA and the NTP pool.
refclock SHM 0 refid NMEA offset 0.2 delay 0.2 poll 3
include /run/uconsole-pps/*.conf${rtcsync_line}
CHRONYGPS
    else
      printf '%s\n' \
        '# GPS-disciplined time: NMEA over gpsd shared memory for coarse time,' \
        '# kernel PPS (pps-gpio on GPIO 6) for the actual disciplining. The PPS' \
        '# refclock is written by uconsole-pps before each start, only when the' \
        '# device exists; without it chrony runs on NMEA and the NTP pool.' \
        'refclock SHM 0 refid NMEA offset 0.2 delay 0.2 poll 3' \
        'include /run/uconsole-pps/*.conf'"${rtcsync_line}" \
        | apply_block "$chrony_conf"
    fi

    if ! $DRY_RUN; then
      if chronyd -Q -f "$chrony_conf" >/dev/null 2>&1 || true; then :; fi
      systemctl restart chrony 2>/dev/null || warn "chrony would not restart"
    fi
    log "chrony configured for GPS + PPS (wrote ${chrony_target})"
    note "GPS time: after reboot check 'chronyc sources' — NMEA and PPS should both appear, PPS with a '*' once locked. 'ppstest /dev/pps0' proves the pulse itself. If PPS is missing, 'journalctl -u chrony | grep uconsole-pps' says why; chrony then keeps time from NMEA and the NTP pool."
    note "GPS: needs the antenna on the 'GPS' IPEX pad and a clear sky view. The rail comes up at boot; check with 'cgps -s' or 'gpsmon'."
  fi

  # -------------------------------------------------------------------- lora

  if want lora; then
    section "LoRa mesh (Meshtastic / MeshCore)"
    require_akrex_repo

    apt_install libgpiod-dev libyaml-cpp-dev libbluetooth-dev libusb-1.0-0-dev \
                libi2c-dev openssl libssl-dev

    if ! pkg_available meshtasticd; then
      log "adding the Meshtastic apt repo"
      # The vendor guide wgets a pinned .deb that is long stale; the OBS repo
      # keeps meshtasticd updatable through normal apt upgrades.
      if $DRY_RUN; then
        log "[dry-run] fetch Meshtastic signing key and add ${MESHTASTIC_REPO}"
      else
        mkdir -p /etc/apt/keyrings
        if curl -fsSL --max-time 30 "${MESHTASTIC_REPO}Release.key" \
             | gpg --dearmor --yes -o /etc/apt/keyrings/meshtastic.gpg; then
          chmod 0644 /etc/apt/keyrings/meshtastic.gpg
          printf 'deb [signed-by=/etc/apt/keyrings/meshtastic.gpg] %s /\n' "$MESHTASTIC_REPO" \
            > /etc/apt/sources.list.d/meshtastic.list
          apt_update_soft
        else
          warn "could not fetch the Meshtastic signing key"
        fi
      fi
    fi

    if pkg_available meshtasticd || $DRY_RUN; then
      apt_install meshtasticd
    else
      warn "meshtasticd unavailable; install it by hand from https://github.com/meshtastic/firmware/releases"
      note "meshtasticd was not installed — the SPI overlays are in place, so the radio is ready once you do."
    fi

    # meshtasticd gets a config of its own rather than the packaged
    # config.yaml, which the AIO metapackage edits to add `GPS: SerialPath:
    # /dev/ttyS0`. A config.d drop-in cannot remove that key, and gpsd owns
    # the port to feed chrony; two readers on one UART garble both streams.
    # Same state directory as before, so the node keeps its identity.
    if [[ -f /etc/meshtasticd/config.d/uconsole-aio-v2.yaml ]] \
       && grep -qs 'Managed by rx/setup.sh' /etc/meshtasticd/config.d/uconsole-aio-v2.yaml; then
      run rm -f /etc/meshtasticd/config.d/uconsole-aio-v2.yaml
      log "removed the old config.d drop-in (superseded by rx.yaml)"
    fi
    write_file /etc/meshtasticd/rx.yaml 0644 <<'MESHYAML'
# Managed by rx/setup.sh — meshtasticd on the HackerGadgets AIO v2 (SX1262).
# Started with --config by meshtasticd.service.d/50-rx.conf, in place of the
# packaged config.yaml.
Lora:
  Module: sx1262
  DIO2_AS_RF_SWITCH: true
  DIO3_TCXO_VOLTAGE: true
  IRQ: 26
  Busy: 24
  Reset: 25
  spidev: spidev1.0

# No GPS block on purpose: gpsd owns /dev/ttyS0 to feed chrony.

Logging:
  LogLevel: info

Webserver:
  Port: 443
  RootPath: /usr/share/meshtasticd/web
  SSLKey: /etc/meshtasticd/ssl/private_key.pem
  SSLCert: /etc/meshtasticd/ssl/certificate.pem

General:
  MaxNodes: 200
  MaxMessageQueue: 100
  ConfigDirectory: /etc/meshtasticd/config.d/
MESHYAML

    # Both mesh daemons drive the same SX1262, so at most one may run, and
    # only when asked for. aiov2_ctl starts meshtasticd every time it powers
    # the LoRa rail -- at boot, and on every run of the aio section -- so
    # rather than fight it, each unit refuses to start unless rx-mesh has
    # left a flag in /run, which is empty at every boot.
    write_file /etc/systemd/system/meshtasticd.service.d/50-rx.conf 0644 <<'MESHUNIT'
# Managed by rx/setup.sh — start only through rx-mesh, with rx's config.
[Service]
ExecCondition=/usr/bin/test -e /run/rx/mesh/meshtastic
ExecStart=
ExecStart=/usr/bin/meshtasticd --config=/etc/meshtasticd/rx.yaml
MESHUNIT

    write_file /usr/local/sbin/rx-mesh 0755 <<'RXMESH'
#!/bin/sh
# Managed by rx/setup.sh — the one way to start or stop the mesh daemons that
# share the AIO's LoRa radio. Run as root (radio calls it through sudo).
#
#   rx-mesh start meshtastic|meshcore   stop the other, then start this one
#   rx-mesh stop                        stop both
#   rx-mesh status                      the running network, or "off"
#   rx-mesh release-pins                free the radio's GPIO lines
#
# Each unit has ExecCondition=test -e /run/rx/mesh/<network>, so nothing else
# can start it: not boot, and not aiov2_ctl, which starts meshtasticd whenever
# it powers the LoRa rail.
set -eu
FLAGS=/run/rx/mesh

unit() {
    case $1 in
        meshtastic) echo meshtasticd ;;
        meshcore)   echo raspberrypimc-companion ;;
        *)          echo "rx-mesh: unknown network '$1'" >&2; exit 2 ;;
    esac
}

release_pins() {
    # MeshCoreRPI drives BUSY, RESET and IRQ through sysfs and leaves them
    # exported when it stops; meshtasticd then cannot claim them ("cannot
    # claim pin GPIO26"). sysfs numbers are offset by the lowest chip base,
    # 512 on current Pi kernels -- the same rule MeshCoreRPI uses.
    base=""
    for c in /sys/class/gpio/gpiochip*; do
        [ -e "$c/base" ] || continue
        b=$(cat "$c/base")
        if [ -z "$base" ] || [ "$b" -lt "$base" ]; then base=$b; fi
    done
    [ -n "$base" ] || return 0
    for pin in 24 25 26; do
        n=$((base + pin))
        if [ -e "/sys/class/gpio/gpio$n" ]; then echo "$n" > /sys/class/gpio/unexport || true; fi
    done
}

stop_all() {
    rm -f "$FLAGS/meshtastic" "$FLAGS/meshcore"
    systemctl stop meshtasticd raspberrypimc-companion 2>/dev/null || true
    release_pins
}

case ${1:-} in
    start)
        net=${2:-}; u=$(unit "$net")
        if [ -e "$FLAGS/$net" ] && systemctl is-active --quiet "$u"; then exit 0; fi
        stop_all
        mkdir -p "$FLAGS"
        : > "$FLAGS/$net"
        systemctl reset-failed "$u" 2>/dev/null || true
        systemctl start "$u"
        ;;
    stop)
        stop_all
        ;;
    status)
        for net in meshtastic meshcore; do
            if systemctl is-active --quiet "$(unit "$net")"; then echo "$net"; exit 0; fi
        done
        echo off
        ;;
    release-pins)
        release_pins
        ;;
    *)
        echo "usage: rx-mesh start meshtastic|meshcore | stop | status | release-pins" >&2
        exit 2
        ;;
esac
RXMESH
    run systemctl daemon-reload
    # Not at boot: the flags above already guarantee that, and disabling
    # keeps systemctl's own view honest. aiov2_ctl's switch is left off too,
    # but only written when it is not already -- its "off" path runs
    # `disable --now`, which would stop a running node on every maint run.
    run systemctl disable meshtasticd 2>/dev/null || true
    if command -v aiov2_ctl >/dev/null 2>&1 \
       && ! aiov2_ctl --mesh-on-boot status 2>/dev/null | grep -q 'mesh_on_boot: off'; then
      run aiov2_ctl --mesh-on-boot off || warn "could not turn off aiov2_ctl's mesh autostart"
    fi

    # meshtastic-mui provides /usr/bin/meshtastic-ui, the dashboard.
    if pkg_available meshtastic-mui; then
      apt_install_opt meshtastic-mui
    else
      warn "meshtastic-mui not available in any configured repo"
    fi

    # The radio needs /dev/spidev1.0 from the spi1-1cs overlay. Say so plainly
    # rather than leaving a daemon that starts and finds nothing.
    if ! $DRY_RUN && [[ ! -e /dev/spidev1.0 ]]; then
      warn "/dev/spidev1.0 does not exist — the LoRa radio cannot be reached until the spi1-1cs overlay is active (reboot)."
      note "LoRa: /dev/spidev1.0 was missing at setup time. Reboot, then check it exists before 'radio meshtastic'."
    fi

    # MeshCore on Linux: MeshCoreRPI, a port of the MeshCore firmware to the
    # Pi, run as a companion (the node a client app talks to). A third-party
    # fork, so pinned to one release and checked against its digest; bump
    # both together. Its 1.8 V TCXO default and its handling of the 512 sysfs
    # GPIO offset were read in its source before choosing it.
    local MC_VER=0.2.4+de72da2
    local MC_DEB="raspberrypimc-native-companion_${MC_VER}_arm64.deb"
    local MC_URL="https://github.com/engperini/MeshCoreRPI/releases/download/v${MC_VER%%+*}/${MC_DEB}"
    local MC_SHA=3301d139cc206c4bd548c5935cf59afcfc0353cd1d62fed9292e067b72a7a318

    # The env file first: the package's postinst copies its example only when
    # none exists, and restarts the service on upgrade (which the
    # ExecCondition below then refuses unless MeshCore is the active network).
    write_file /etc/raspberrypimc/companion.env 0644 <<'MCENV'
# Managed by rx/setup.sh — MeshCoreRPI companion on the AIO v2's SX1262.
# Radio: the North Texas MeshCore settings (ntxmesh.com/join): 910.525 MHz,
# 62.5 kHz, SF 7, CR 5. Applied at every start; the client app cannot
# change them.
RPI_FREQ_HZ=910525000
RPI_BW_HZ=62500
RPI_SF=7
RPI_CR=5
# The firmware reports 20 dBm as its maximum.
RPI_TX_DBM=20
RPI_RADIO_DRIVER=sx1262
RPI_DATA_DIR=/var/lib/raspberrypimc/userdata
# spidev1.0, with chip select left to the kernel (-1: no manual CS pin).
RPI_SPI_DEV_PREFIX=/dev/spidev
RPI_SPI_BUS=1
RPI_SPI_CS=0
RPI_CS_PIN=-1
RPI_SPI_SPEED_HZ=1000000
RPI_RESET_PIN=25
RPI_BUSY_PIN=24
RPI_IRQ_PIN=26
RPI_TXEN_PIN=-1
RPI_RXEN_PIN=-1
# 1.8 V TCXO on DIO3, RF switch on DIO2 -- as in meshtasticd's config.
RPI_USE_TCXO=1
RPI_USE_DIO2_RF=1
# Clients connect over loopback only: the port is unauthenticated.
RPI_COMPANION_TCP_PORT=5000
RPI_COMPANION_TCP_HOST=127.0.0.1
RPI_COMPANION_BLE_ENABLE=0
# Its web GUI would listen on 0.0.0.0:8080 without a password.
RPI_COMPANION_WEB_ENABLE=0
RPI_ADVERT_INTERVAL_MIN=0
RPI_ADVERT_MODE=flood
MCENV
    write_file /etc/systemd/system/raspberrypimc-companion.service.d/50-rx.conf 0644 <<'MCUNIT'
# Managed by rx/setup.sh — start only through rx-mesh; free the radio's pins
# on the way out so meshtasticd can claim them.
[Service]
ExecCondition=/usr/bin/test -e /run/rx/mesh/meshcore
ExecStopPost=/usr/local/sbin/rx-mesh release-pins
MCUNIT
    run systemctl daemon-reload

    local mc_have=""
    mc_have=$(dpkg-query -W -f='${Version}' raspberrypimc-native-companion 2>/dev/null) || mc_have=""
    if [[ $mc_have == "$MC_VER" ]]; then
      log "MeshCoreRPI companion $MC_VER already installed"
    elif [[ $(dpkg --print-architecture) != arm64 ]]; then
      warn "MeshCoreRPI ships arm64 only; skipping MeshCore"
    elif $DRY_RUN; then
      log "[dry-run] install MeshCoreRPI companion $MC_VER from $MC_URL"
    else
      local mc_tmp; mc_tmp=$(mktemp -d)
      if curl -fsSL --max-time 120 "$MC_URL" -o "$mc_tmp/$MC_DEB" \
         && printf '%s  %s\n' "$MC_SHA" "$mc_tmp/$MC_DEB" | sha256sum -c --quiet -; then
        if apt-get install -y "$mc_tmp/$MC_DEB"; then
          log "installed MeshCoreRPI companion $MC_VER"
        else
          warn "MeshCoreRPI install failed"
        fi
      else
        warn "MeshCoreRPI download failed or did not match its pinned digest; MeshCore not installed"
      fi
      rm -rf "$mc_tmp"
    fi
    # Its postinst enables the service at boot; rx-mesh starts it instead.
    if [[ -f /lib/systemd/system/raspberrypimc-companion.service ]]; then
      run systemctl disable raspberrypimc-companion 2>/dev/null || true
    fi

    # Python clients, each in a venv: neither has a Debian package, and
    # bookworm marks the system interpreter externally-managed. radio talks
    # to the nodes through them.
    local mtcli=/opt/meshtastic-cli mccli=/opt/meshcore-cli
    if ! $DRY_RUN; then
      apt_install_opt python3-venv
      if [[ ! -x $mtcli/bin/meshtastic ]]; then
        if python3 -m venv "$mtcli" 2>/dev/null \
           && "$mtcli/bin/pip" install --quiet --upgrade pip meshtastic 2>/dev/null; then
          log "installed the meshtastic CLI into $mtcli"
        else
          warn "could not install the meshtastic CLI"
        fi
      fi
      [[ -x $mtcli/bin/meshtastic ]] && ln -sf "$mtcli/bin/meshtastic" /usr/local/bin/meshtastic
      if [[ ! -x $mccli/bin/meshcli ]]; then
        if python3 -m venv "$mccli" 2>/dev/null \
           && "$mccli/bin/pip" install --quiet --upgrade pip meshcore-cli 2>/dev/null; then
          log "installed meshcore-cli into $mccli"
        else
          warn "could not install meshcore-cli"
        fi
      fi
      [[ -x $mccli/bin/meshcli ]] && ln -sf "$mccli/bin/meshcli" /usr/local/bin/meshcore-cli
    fi

    # The node-side half of `radio meshtastic`: its settings and the mesh
    # commands, through the meshtastic library in the CLI's venv. Identity
    # and region come from the config at the top of this script.
    write_file /usr/local/lib/rx/meshtastic_ops.py 0644 <<'MTOPS'
"""Managed by rx/setup.sh — Meshtastic operations for radio, run with the
meshtastic CLI's venv interpreter (/opt/meshtastic-cli/bin/python).

  apply            put the North Texas settings and our identity in effect
  nodes            heard nodes, most recent first
  send TEXT        to the primary channel
  dm NAME TEXT     direct message; NAME is a long or short name, or !id
  join URL         add the channels in a shared URL, keeping ours
  info             identity, radio, channels and policy

Settings follow NTX Mesh (ntxmesh.com/join): every metroplex county runs
LONG_FAST except Wise. Position is never sent.
"""
import json
import logging
import os
import sys
import time

from meshtastic.tcp_interface import TCPInterface

# The library logs tracebacks from its heartbeat thread whenever a connection
# closes under it, which every short-lived command here does.
logging.disable(logging.CRITICAL)


def mesh_conf():
    # Written by setup.sh from the config at the top of it.
    conf = {}
    with open("/etc/rx/mesh.conf", encoding="utf-8") as fh:
        for line in fh:
            key, sep, value = line.strip().partition("=")
            if sep and not key.startswith("#"):
                conf[key] = value
    return conf


CONF = mesh_conf()
OWNER_LONG, OWNER_SHORT, REGION = CONF["NODE_NAME"], CONF["NODE_SHORT"], CONF["LORA_REGION"]

# Slot 20 is LongFast's default, 906.875 MHz in the US. Pinned rather than
# left at 0, which hashes the primary channel's name: joining a private
# channel as primary would otherwise move the node off the regional
# frequency.
WANT = {
    "config": {
        "lora": {"region": REGION, "use_preset": True, "modem_preset": "LONG_FAST",
                 "channel_num": 20, "hop_limit": 3, "tx_enabled": True,
                 "ignore_mqtt": True, "config_ok_to_mqtt": False},
        "device": {"role": "CLIENT", "node_info_broadcast_secs": 10800},
        # NTX also suggests a 60 s smart minimum interval; the firmware clamps
        # it to 300, and with no position ever sent it would not matter.
        "position": {"gps_mode": "NOT_PRESENT", "fixed_position": False,
                     "position_broadcast_secs": 3600,
                     "position_broadcast_smart_enabled": True,
                     "broadcast_smart_minimum_distance": 100},
    },
    "module": {
        "telemetry": {"device_update_interval": 10800, "environment_update_interval": 3600},
        "mqtt": {"enabled": False},
    },
}

NAMES_CACHE = os.path.expanduser("~/.cache/rx/mesh-names-meshtastic")


def connect():
    last = None
    for _ in range(20):
        try:
            iface = TCPInterface(hostname="localhost")
        except Exception as exc:  # the daemon takes a few seconds to listen
            last = exc
            time.sleep(1.5)
            continue
        # The library's reader thread finishes connecting -- and sends its
        # first heartbeat -- just after the constructor returns. Closing
        # before then makes it print a BrokenPipe traceback.
        time.sleep(0.5)
        return iface
    sys.exit("meshtastic: cannot reach meshtasticd on localhost:4403 (%s)" % last)


def coerce(msg, key, value):
    field = msg.DESCRIPTOR.fields_by_name[key]
    if field.enum_type is not None and isinstance(value, str):
        return field.enum_type.values_by_name[value].number
    return value


def differences(iface):
    node = iface.localNode
    out = []
    for kind, groups in WANT.items():
        root = node.localConfig if kind == "config" else node.moduleConfig
        for group, fields in groups.items():
            msg = getattr(root, group)
            for key, value in fields.items():
                value = coerce(msg, key, value)
                if getattr(msg, key) != value:
                    out.append((msg, group, key, value))
    user = (iface.getMyNodeInfo() or {}).get("user", {})
    owner_ok = user.get("longName") == OWNER_LONG and user.get("shortName") == OWNER_SHORT
    return out, owner_ok


def apply():
    # A config write makes the node reboot itself about 7 s later, and writes
    # that land around that reboot can be lost -- seen with lora and position
    # together. So write, wait out the reboot, read back, and retry what is
    # still different.
    applied = set()
    for _ in range(3):
        iface = connect()
        try:
            diffs, owner_ok = differences(iface)
            if not diffs and owner_ok:
                break
            if diffs:
                iface.localNode.beginSettingsTransaction()
                for msg, group, key, value in diffs:
                    setattr(msg, key, value)
                    applied.add("%s.%s" % (group, key))
                for group in sorted({d[1] for d in diffs}):
                    iface.localNode.writeConfig(group)
                iface.localNode.commitSettingsTransaction()
            if not owner_ok:
                iface.localNode.setOwner(long_name=OWNER_LONG, short_name=OWNER_SHORT)
                applied.add("owner")
            time.sleep(2)
        finally:
            iface.close()
        time.sleep(12)
    else:
        iface = connect()
        try:
            diffs, owner_ok = differences(iface)
        finally:
            iface.close()
        left = ["%s.%s" % (d[1], d[2]) for d in diffs] + ([] if owner_ok else ["owner"])
        if left:
            sys.exit("meshtastic: these would not stick: " + ", ".join(left))
    print("meshtastic: applied " + ", ".join(sorted(applied)) if applied
          else "meshtastic: settings already in effect")


def heard(iface):
    me = iface.myInfo.my_node_num
    rows = []
    for n in (iface.nodes or {}).values():
        if n.get("num") == me:
            continue
        u = n.get("user", {})
        rows.append({"id": u.get("id", ""), "long": u.get("longName", "?"),
                     "short": u.get("shortName", ""), "hw": u.get("hwModel", ""),
                     "role": u.get("role", "CLIENT"), "snr": n.get("snr"),
                     "hops": n.get("hopsAway"), "last": n.get("lastHeard") or 0})
    rows.sort(key=lambda r: r["last"], reverse=True)
    os.makedirs(os.path.dirname(NAMES_CACHE), exist_ok=True)
    with open(NAMES_CACHE, "w", encoding="utf-8") as fh:
        fh.write("\n".join(r["short"] or r["long"] for r in rows if r["short"] or r["long"]) + "\n")
    return rows


def age(epoch):
    if not epoch:
        return "-"
    s = int(time.time() - epoch)
    for unit, n in (("d", 86400), ("h", 3600), ("m", 60)):
        if s >= n:
            return "%d%s ago" % (s // n, unit)
    return "%ds ago" % s


def nodes(iface):
    rows = heard(iface)
    if not rows:
        print("no nodes heard yet — node info goes out every few hours, or when a node boots")
        return
    print("%-20s %-5s %-10s %-12s %6s %4s  %s" % ("NAME", "SHORT", "ID", "HARDWARE", "SNR", "HOPS", "LAST HEARD"))
    for r in rows:
        snr = "" if r["snr"] is None else "%.1f" % r["snr"]
        hops = "" if r["hops"] is None else str(r["hops"])
        print("%-20s %-5s %-10s %-12s %6s %4s  %s" % (r["long"][:20], r["short"][:5], r["id"],
                                                      r["hw"][:12], snr, hops, age(r["last"])))


def resolve(iface, name):
    want = name.lower()
    for n in (iface.nodes or {}).values():
        u = n.get("user", {})
        if want in (u.get("id", "").lower(), u.get("longName", "").lower(), u.get("shortName", "").lower()):
            return u["id"], u.get("longName", u["id"])
    sys.exit("meshtastic: no heard node named '%s' (see: radio mesh nodes)" % name)


def info(iface):
    node = iface.localNode
    lora, dev = node.localConfig.lora, node.localConfig.device
    enum = lambda msg, key: msg.DESCRIPTOR.fields_by_name[key].enum_type.values_by_number[getattr(msg, key)].name
    me = (iface.getMyNodeInfo() or {}).get("user", {})
    print("network   Meshtastic")
    print("identity  %s (%s) %s" % (me.get("longName"), me.get("shortName"), me.get("id")))
    print("radio     %s %s, slot %d, hop limit %d, tx %s" % (
        enum(lora, "region"), enum(lora, "modem_preset"), lora.channel_num, lora.hop_limit,
        "on" if lora.tx_enabled else "off"))
    print("role      %s; node info every %dh; position never sent" % (
        enum(dev, "role"), dev.node_info_broadcast_secs // 3600))
    print("mqtt      %s" % ("on" if node.moduleConfig.mqtt.enabled else "off"))
    for ch in node.channels or []:
        if ch.role == 0:
            continue
        role = "primary" if ch.role == 1 else "secondary"
        print("channel   %d %s %s" % (ch.index, role, ch.settings.name or "(default LongFast)"))
    print("heard     %d nodes" % len(heard(iface)))


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "apply":
        apply()
        return
    iface = connect()
    try:
        if cmd == "nodes":
            nodes(iface)
        elif cmd == "send" and args:
            iface.sendText(" ".join(args))
            time.sleep(2)  # let the queue drain before disconnecting
            print("sent to the primary channel")
        elif cmd == "dm" and len(args) >= 2:
            dest, label = resolve(iface, args[0])
            iface.sendText(" ".join(args[1:]), destinationId=dest, wantAck=True)
            time.sleep(2)
            print("sent to %s" % label)
        elif cmd == "join" and len(args) == 1:
            iface.localNode.setURL(args[0], addOnly=True)
            print("joined; channels now:")
            info(iface)
        elif cmd == "info":
            info(iface)
        else:
            sys.exit(__doc__)
    finally:
        iface.close()


if __name__ == "__main__":
    main()
MTOPS
    # Identity for both networks, read by radio and meshtastic_ops.py.
    write_file /etc/rx/mesh.conf 0644 <<MESHCONF
# Managed by rx/setup.sh — mesh identity, from the config at the top of it.
NODE_NAME=${NODE_NAME}
NODE_SHORT=${NODE_SHORT}
LORA_REGION=${LORA_REGION}
MESHCONF

    # radio starts and stops the daemons through rx-mesh; that one helper is
    # all the desktop user may run as root. It validates its own arguments.
    # Validated before installing: a malformed drop-in makes sudo refuse to
    # run at all.
    if ! $DRY_RUN; then
      local sudo_tmp; sudo_tmp=$(mktemp)
      printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/rx-mesh\n' "$DESKTOP_USER" > "$sudo_tmp"
      if visudo -cqf "$sudo_tmp" 2>/dev/null; then
        install -m 0440 -o root -g root "$sudo_tmp" /etc/sudoers.d/50-rx-mesh
        log "sudo rule installed: $DESKTOP_USER may run rx-mesh"
        # Superseded: it allowed only `systemctl start meshtasticd`.
        rm -f /etc/sudoers.d/50-meshtasticd
      else
        warn "sudoers snippet failed validation; not installed"
      fi
      rm -f "$sudo_tmp"
    fi

    # `radio mesh` replaces the old `mesh` launcher. Remove it, if ours.
    if grep -qs 'Managed by rx/setup.sh' /usr/local/bin/mesh; then
      run rm -f /usr/local/bin/mesh
      log "removed the old mesh launcher (now: radio mesh)"
    fi

    # Offline map tiles for meshtastic-ui, in the SD-card layout its bundles
    # use: maps/<style>/z/x/y.png. They live under the portduino emulated
    # filesystem root, ~/.portduino/default, with /maps symlinked to the same
    # tree so the path resolves whether it is read through the emulated
    # filesystem or as an absolute one.
    local mapdir="$USER_HOME/.portduino/default/maps"
    if [[ -d $mapdir ]] && [[ -n $(find "$mapdir" -name '*.png' -print -quit 2>/dev/null) ]]; then
      log "map tiles already installed ($mapdir)"
    elif $DRY_RUN; then
      log "[dry-run] download and install meshtastic map tiles"
    else
      apt_install_opt unzip
      local mz; mz=$(mktemp /tmp/osm-tiles.XXXXXX.zip)
      if curl -fsSL --max-time 300 \
           "https://raw.githubusercontent.com/meshtastic/device-ui/master/maps/${MAP_STYLE}.zip" \
           -o "$mz" && unzip -qo "$mz" -d "$USER_HOME/.portduino/default/"; then
        chown -R "${DESKTOP_USER}:${USER_GROUP}" "$USER_HOME/.portduino"
        log "installed map tiles: $(find "$mapdir" -name '*.png' | wc -l | tr -d ' ') tiles"
      else
        warn "could not install map tiles"
      fi
      rm -f "$mz"
    fi
    if [[ -d $mapdir ]] && [[ ! -e /maps ]]; then
      run ln -sfn "$mapdir" /maps
    fi

    note "Mesh: 'radio meshtastic' or 'radio meshcore' picks the network (North Texas settings), and 'radio mesh nodes|send|dm|join|info|on|off' works on whichever is active, starting it if needed. Neither runs at boot. 'radio mesh' alone opens the dashboard."
    note "Map tiles cover zoom 1-6 worldwide. For detail around home, fetch a regional bundle from https://download.tiles.coalition.space/ and unzip it into ~/.portduino/default/ keeping the maps/<style>/z/x/y layout."
  fi

  # --------------------------------------------------------------------- sdr

  if want sdr; then
    section "SDR"
    require_akrex_repo
    apt_install rtl-sdr librtlsdr0 libpulse0 python3 python3-numpy python3-scipy

    # The DVB-T driver claims the dongle on plug-in and starves SDR software.
    write_file /etc/modprobe.d/blacklist-dvb-rtl.conf 0644 <<'BLACKLIST'
# Managed by rx/setup.sh — keep the DVB-T drivers off the RTL-SDR.
# Without this the kernel binds the dongle as a TV tuner and every SDR tool
# fails with usb_claim_interface error -6 (LIBUSB_ERROR_BUSY).
blacklist dvb_usb_rtl28xxu
blacklist rtl2832
blacklist rtl2830
blacklist rtl2832_sdr
blacklist dvb_usb_v2
BLACKLIST
    log "blacklisted the DVB-T kernel drivers"

    # A blacklist only stops the module loading next boot; if it is already
    # bound to the dongle, the device stays claimed until it is unloaded.
    if ! $DRY_RUN; then
      local mod
      for mod in dvb_usb_rtl28xxu rtl2832_sdr rtl2832 rtl2830 dvb_usb_v2; do
        if lsmod 2>/dev/null | grep -q "^${mod} "; then
          modprobe -r "$mod" 2>/dev/null \
            && log "unloaded $mod (was holding the dongle)" \
            || warn "$mod is loaded and would not unload — reboot to release the SDR"
        fi
      done
    fi

    # Report what is actually there, rather than leaving a silent failure to
    # be discovered later when rxd will not start. The rails matter here: the RTL-SDR sits
    # behind the AIO's internal USB hub, so SDR alone is not enough.
    if ! $DRY_RUN; then
      if lsusb 2>/dev/null | grep -qiE 'RTL2832|RTL2838|Realtek.*DVB|0bda:2838'; then
        log "RTL-SDR present on USB"
        if command -v rtl_test >/dev/null 2>&1; then
          local out
          out=$(timeout 10 rtl_test -t </dev/null 2>&1 || true)
          if printf '%s' "$out" | grep -q 'Found 1 device' \
             && ! printf '%s' "$out" | grep -q 'Failed to open'; then
            log "rtl_test: device opens cleanly"
          elif printf '%s' "$out" | grep -q 'usb_claim_interface error -6'; then
            warn "RTL-SDR is enumerated but BUSY (usb_claim_interface -6): something already holds it."
            # Name the actual holder rather than leaving a guessing game. An
            # ADS-B decoder is the usual one: it is a service, so it restarts
            # itself and reclaims the dongle after every attempt to free it.
            local svc
            for svc in readsb dump1090-fa dump1090 dump1090-mutability adsbexchange-feed skyaware978; do
              if systemctl is-active --quiet "$svc" 2>/dev/null; then
                warn "  '$svc' is running and holds the SDR: sudo systemctl disable --now $svc"
                note "The '$svc' service holds the RTL-SDR and restarts itself, so disable and mask it: sudo systemctl disable --now $svc && sudo systemctl mask $svc. Some decoders are built into /usr/bin by a postinst rather than installed as packages, so 'apt purge' may not remove them."
              fi
            done
            warn "  otherwise:  pgrep -a rxd   |   sudo fuser -v /dev/bus/usb/*/*"
          elif [[ -n $out ]]; then
            warn "RTL-SDR enumerates but rtl_test cannot open it — check the plugdev group (needs a full re-login):"
            printf '%s\n' "$out" | sed 's/^/      /' >&2
          fi
        fi
      else
        warn "no RTL-SDR on USB. Check the power rails: 'pinctrl get ${RAIL_SDR}' and 'pinctrl get ${RAIL_USB}' should read hi, and the dongle sits behind the internal USB hub so both are needed."
        note "SDR not detected on USB. Turn the rails on with 'sudo uconsole-aio-rails on' (or 'sudo aiov2_ctl SDR on; sudo aiov2_ctl USB on'), then re-check with 'lsusb | grep -i rtl'."
      fi
    fi

    # rxd is the receiver (github.com/pid1/rxd): a headless Python daemon that
    # demodulates one channel from the RTL-SDR, plays it to PipeWire and
    # decodes JS8 and WSPR, with 'radio' to switch its profiles, rxd-tui and a
    # browser UI on port 8073. rx installs a pinned release, checked against
    # its SHA-256, and keeps the tarball in /var/cache/rx/ so a re-run without
    # network installs the same one again. rxd's own install.py puts rxd,
    # radio, rxd-tui and the browser UI under /usr/local, writes the
    # rxd@.service user unit, and fetches JS8's JSC word table and the
    # callsign database as the desktop user (a failure there keeps what is
    # installed). What makes this uConsole this station is rx's to say:
    # /etc/rxd/station.json and /etc/rxd/rxd.env, below.
    #
    # A new rxd release is a PR here changing RXD_VERSION and RXD_SHA256.
    # The release build is reproducible, so this is also what
    # scripts/release.py makes from the v0.6.5 tag.
    # RX_RXD_TARBALL=/path/rxd-X.Y.Z.tar.gz installs that file instead of
    # downloading, for trying a build before it is published; it must still
    # match RXD_SHA256.
    local RXD_VERSION=0.7.3
    local RXD_SHA256=11c9f43c660a27d050e63f7b24d6611e94d361cb5249ff3bdbf429586fd4c5db
    local rxd_tar="rxd-${RXD_VERSION}.tar.gz"
    local rxd_url="https://github.com/pid1/rxd/releases/download/v${RXD_VERSION}/${rxd_tar}"
    local rxd_cache="/var/cache/rx/${rxd_tar}"
    rxd_sha_ok() { [[ -f $1 && $(sha256sum "$1" | cut -d' ' -f1) == "$RXD_SHA256" ]]; }
    if $DRY_RUN; then
      log "[dry-run] would install rxd ${RXD_VERSION} (${rxd_url}, sha256 ${RXD_SHA256:0:16}…)"
    else
      mkdir -p /var/cache/rx
      local rxd_tmp rxd_dir
      if [[ -n ${RX_RXD_TARBALL:-} ]]; then
        rxd_sha_ok "$RX_RXD_TARBALL" \
          || die "RX_RXD_TARBALL=$RX_RXD_TARBALL is not the pinned rxd ${RXD_VERSION} (its sha256 differs from RXD_SHA256)"
        rxd_tmp=$(mktemp "${rxd_cache}.XXXXXX")
        cp "$RX_RXD_TARBALL" "$rxd_tmp" && chmod 0644 "$rxd_tmp" && mv -f "$rxd_tmp" "$rxd_cache"
        log "rxd ${RXD_VERSION}: from RX_RXD_TARBALL ($RX_RXD_TARBALL)"
      elif rxd_sha_ok "$rxd_cache"; then
        log "rxd ${RXD_VERSION}: the cached $rxd_cache"
      else
        rxd_tmp=$(mktemp "${rxd_cache}.XXXXXX")
        if curl -fsSL --max-time 120 -o "$rxd_tmp" "$rxd_url" && rxd_sha_ok "$rxd_tmp"; then
          chmod 0644 "$rxd_tmp"
          mv -f "$rxd_tmp" "$rxd_cache"
          log "rxd ${RXD_VERSION}: downloaded and checked"
        else
          rm -f "$rxd_tmp"
          warn "could not download rxd ${RXD_VERSION}, or it did not match RXD_SHA256 (${rxd_url})"
        fi
      fi
      if rxd_sha_ok "$rxd_cache"; then
        rxd_dir=$(mktemp -d /tmp/rxd.XXXXXX)
        if tar -xzf "$rxd_cache" -C "$rxd_dir" --no-same-owner \
            && python3 "$rxd_dir/rxd-${RXD_VERSION}/install.py" --prefix /usr/local \
                 --user "$DESKTOP_USER"; then
          log "rxd ${RXD_VERSION} installed"
        else
          warn "rxd ${RXD_VERSION}'s installer failed (above); the rxd installed before, if any, is kept"
        fi
        rm -rf "$rxd_dir"
        # Only the pinned release is kept.
        find /var/cache/rx -maxdepth 1 -name 'rxd-*.tar.gz' ! -name "$rxd_tar" -delete
      else
        warn "no rxd ${RXD_VERSION} to install (no network and nothing cached); the rxd installed before, if any, is kept"
        note "rxd ${RXD_VERSION} was not installed: re-run with the network up (sudo maint)."
      fi
    fi

    # This station, for rxd and radio (rxd's docs/station.md): who it is (the
    # grid is the default; rxd takes the station's grid from the AIO's GPS,
    # through gpsd, once it has a believable fix, and says which it uses), the
    # Nooelec behind the Ham It Up (opened by serial, however USB enumerated
    # it), the Ham It Up itself, whose UPCONVERT/BYPASS switch only a person
    # can flip, the speaker, and the local profiles.
    write_file /etc/rxd/station.json 0644 <<STATION
{
  "call": "${STATION_CALL}",
  "grid": "${STATION_GRID}",
  "sdr": {"serial": "${SDR_SERIAL}", "fallback_serial": "${SDR_FALLBACK_SERIAL}"},
  "upconverter": {"name": "Ham It Up", "hz": 125000000, "below_hz": 30000000, "switch": true},
  "sink": "Built-in Audio",
  "gps": {"enabled": true, "gpsd": "127.0.0.1:2947"},
  "profiles": {
    "dcara":    {"description": "DCARA", "frequency": 146920000, "demod": "FM",
                 "demod_settings": {"bandwidth": 12500}, "rtl": {"gain": 20}},
    "fm-93.3":  {"description": "93.3 FM", "frequency": 93300000, "demod": "WFM",
                 "demod_settings": {"bandwidth": 150000}, "rtl": {"gain": 10}},
    "fm-94.5":  {"description": "94.5 FM (HD)", "frequency": 94500000, "demod": "WFM",
                 "demod_settings": {"bandwidth": 150000}, "rtl": {"gain": 10}},
    "fm-105.3": {"description": "105.3 FM", "frequency": 105300000, "demod": "WFM",
                 "demod_settings": {"bandwidth": 150000}, "rtl": {"gain": 10}},
    "am-820":   {"description": "820 AM", "frequency": 820000, "demod": "AM",
                 "demod_settings": {"bandwidth": 10000}, "rtl": {"gain": 4}}
  }
}
STATION
    log "wrote /etc/rxd/station.json (${STATION_CALL} at ${STATION_GRID}, the Nooelec behind the Ham It Up, else the AIO's own SDR)"

    # Where rxd listens. Written once and then left alone, so turning the LAN
    # off survives 'maint'.
    if [[ -e /etc/rxd/rxd.env ]]; then
      log "kept /etc/rxd/rxd.env as it is"
    else
      write_file /etc/rxd/rxd.env 0644 <<'RXDENV'
# Written once by rx/setup.sh: edits here survive re-runs.
# Read by rxd@.service; after a change, 'systemctl --user restart rxd@*'.
#
# RXD_HTTP is where rxd listens, as HOST:PORT (a --http flag wins).
# 0.0.0.0:8073 serves rxd's API and browser UI to the LAN and the tailnet
# (the firewall admits 8073 from nowhere else). There is no authentication:
# anyone on the LAN can tune the radio. To keep it to this machine, set
# RXD_HTTP=127.0.0.1:8073.
RXD_HTTP=0.0.0.0:8073
RXDENV
      log "wrote /etc/rxd/rxd.env (HTTP on the LAN)"
    fi

    # The mesh commands of radio: rxd's radio runs radio-CMD for a command
    # that isn't a profile, so this is 'radio mesh ...'; radio-meshtastic and
    # radio-meshcore are 'radio meshtastic' and 'radio meshcore'.
    write_file /usr/local/bin/radio-mesh 0755 <<'RADIOMESH'
#!/usr/bin/env python3
"""Managed by rx/setup.sh: the uConsole's LoRa mesh commands for radio.

rxd's radio runs radio-CMD for a command that isn't a profile, so these are
'radio mesh ...', 'radio meshtastic' and 'radio meshcore' (radio-meshtastic
and radio-meshcore are links to this file).

  radio meshtastic     put the LoRa radio on Meshtastic, North Texas settings
  radio meshcore       put the LoRa radio on MeshCore, North Texas settings
  radio mesh           start the active mesh and open its client
  radio mesh nodes     who has been heard
  radio mesh send TEXT          to the primary (Meshtastic) or public channel
  radio mesh dm NAME TEXT       direct message; Tab completes names
  radio mesh join URL           Meshtastic: add channels from a shared URL
  radio mesh join NAME [KEY]    MeshCore: add a channel (#name needs no key)
  radio mesh info      identity, radio settings, channels -- without starting it
  radio mesh on | off  start / stop the active mesh

  --no-focus           leave focus where it is (radio mesh opens its client)

Every mesh command but info starts the mesh if it is not running. The two
networks share one radio, so choosing one stops the other. Neither starts at
boot. The active network is kept in ~/.config/rx/mesh.
"""
import json
import os
import shutil
import socket
import subprocess
import sys
import time

HOME = os.path.expanduser("~")


def say(msg, kind=None):
    print("radio: " + msg, file=sys.stderr)
    # From dmenu or a launcher there is no terminal; surface what matters.
    if kind and os.environ.get("DISPLAY") and shutil.which("i3-nagbar"):
        subprocess.Popen(["i3-nagbar", "-t", kind, "-m", "radio: " + msg],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True)


def die(msg):
    say(msg, "error")
    sys.exit(1)



# ------------------------------------------------------------------ apps

def running(proc):
    return subprocess.run(["pgrep", "-x", proc],
                          stdout=subprocess.DEVNULL).returncode == 0


_desktop = {}


def desktop():
    """The environment for i3-msg (radio mesh moves its client's window): the
    desktop's, even when radio runs from SSH, a service or rxd (band plan
    switches), where DISPLAY and I3SOCK are unset. i3's socket is found the way i3 --get-socketpath would
    be asked, or failing that from i3's runtime directory."""
    if _desktop:
        return _desktop
    env = dict(os.environ)
    env.setdefault("DISPLAY", ":0")
    if not env.get("XAUTHORITY") and os.path.isfile(os.path.join(HOME, ".Xauthority")):
        env["XAUTHORITY"] = os.path.join(HOME, ".Xauthority")
    if not env.get("I3SOCK"):
        sock = ""
        try:
            sock = subprocess.run(["i3", "--get-socketpath"], env=env, capture_output=True,
                                  text=True, timeout=5).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
        if not sock:
            import glob
            found = glob.glob("/run/user/%d/i3/ipc-socket.*" % os.getuid())
            sock = max(found, key=os.path.getmtime) if found else ""
        if sock:
            env["I3SOCK"] = sock
    _desktop.update(env)
    return _desktop


def i3(cmd):
    subprocess.run(["i3-msg", "-q", cmd], env=desktop(),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# --------------------------------------------------------------------- mesh

# Both networks share the AIO's SX1262, so one runs at a time. rx-mesh (root,
# through sudo) is the only thing that starts or stops their daemons.
MESHES = ("meshtastic", "meshcore")
MESH_FILE = os.path.join(HOME, ".config", "rx", "mesh")
MESH_UNITS = {"meshtastic": "meshtasticd", "meshcore": "raspberrypimc-companion"}
MESH_PORTS = {"meshtastic": 4403, "meshcore": 5000}
RX_MESH = "/usr/local/sbin/rx-mesh"
MT_PY = "/opt/meshtastic-cli/bin/python"
MT_OPS = "/usr/local/lib/rx/meshtastic_ops.py"
MESHCLI = "/opt/meshcore-cli/bin/meshcli"
NAMES_CACHE = os.path.join(HOME, ".cache", "rx", "mesh-names-%s")
MC_TYPES = {1: "companion", 2: "repeater", 3: "room", 4: "sensor"}


def mesh_conf():
    conf = {}
    try:
        with open("/etc/rx/mesh.conf", encoding="utf-8") as fh:
            for line in fh:
                key, sep, value = line.strip().partition("=")
                if sep and not key.startswith("#"):
                    conf[key] = value
    except OSError:
        die("no /etc/rx/mesh.conf — run setup.sh --only lora")
    return conf


def mesh_network():
    try:
        with open(MESH_FILE, encoding="utf-8") as fh:
            name = fh.read().strip()
    except OSError:
        name = ""
    return name if name in MESHES else "meshtastic"


def mesh_running():
    for net in MESHES:
        if subprocess.run(["systemctl", "is-active", "--quiet", MESH_UNITS[net]]).returncode == 0:
            return net
    return None


def wait_port(port, secs=60):
    for _ in range(secs * 2):
        with socket.socket() as sock:
            sock.settimeout(0.5)
            if sock.connect_ex(("127.0.0.1", port)) == 0:
                return True
        time.sleep(0.5)
    return False


def mesh_up(net, apply=False):
    """Make net the running mesh, applying its settings when it (re)starts."""
    started = False
    if mesh_running() != net:
        if subprocess.run(["sudo", "-n", RX_MESH, "start", net]).returncode != 0:
            die("could not start %s (rx-mesh via sudo; re-run setup.sh --only lora)" % net)
        started = True
    if not wait_port(MESH_PORTS[net]):
        die("%s started but is not answering on port %d" % (net, MESH_PORTS[net]))
    if apply or started:
        mesh_apply(net, started)


def mt_ops(*args, check=True):
    if not os.path.exists(MT_OPS):
        die("no %s — run setup.sh --only lora" % MT_OPS)
    rc = subprocess.run([MT_PY, MT_OPS, *args]).returncode
    if check and rc != 0:
        sys.exit(rc)
    return rc


def meshcli(*args, as_json=False):
    cmd = [MESHCLI, "-q", "-t", "127.0.0.1", "-p", str(MESH_PORTS["meshcore"])]
    if as_json:
        cmd.append("-j")
    out = subprocess.run(cmd + list(args), capture_output=True, text=True, timeout=90)
    if out.returncode != 0:
        die("meshcore-cli %s failed: %s" % (args[0], (out.stderr or out.stdout).strip()[-200:]))
    if not as_json:
        return out.stdout
    text = out.stdout.strip()
    try:
        return json.loads(text) if text else {}
    except ValueError:
        die("meshcore-cli %s returned something unexpected" % args[0])


def mesh_apply(net, started):
    conf = mesh_conf()
    if net == "meshtastic":
        mt_ops("apply")  # waits out the node's own reboot
        wait_port(MESH_PORTS[net])
        return
    # MeshCore's radio settings live in companion.env and are applied at
    # every start; only the identity is set through the client.
    info = meshcli("infos", as_json=True)
    if info.get("name") != conf["NODE_NAME"]:
        meshcli("set", "name", conf["NODE_NAME"])
        print("meshcore: name set to %s" % conf["NODE_NAME"])
    # One flood advert per start, so the mesh learns this node exists --
    # MeshCore nodes only appear in each other's contacts from adverts.
    if started:
        meshcli("floodadv")
        print("meshcore: sent an advert")


def age(epoch):
    if not epoch:
        return "-"
    secs = int(time.time() - epoch)
    for unit, n in (("d", 86400), ("h", 3600), ("m", 60)):
        if secs >= n:
            return "%d%s ago" % (secs // n, unit)
    return "%ds ago" % secs


def mc_nodes():
    contacts = meshcli("contacts", as_json=True) or {}
    rows = sorted(contacts.values(), key=lambda c: c.get("last_advert", 0), reverse=True)
    os.makedirs(os.path.dirname(NAMES_CACHE), exist_ok=True)
    with open(NAMES_CACHE % "meshcore", "w", encoding="utf-8") as fh:
        fh.write("".join(c["adv_name"] + "\n" for c in rows if c.get("adv_name") and " " not in c["adv_name"]))
    if not rows:
        print("no contacts yet — MeshCore learns nodes from their adverts")
        return
    print("%-24s %-10s %-6s %s" % ("NAME", "TYPE", "HOPS", "LAST ADVERT"))
    for c in rows:
        hops = c.get("out_path_len", -1)
        print("%-24s %-10s %-6s %s" % (c.get("adv_name", "?")[:24], MC_TYPES.get(c.get("type"), "?"),
                                       "flood" if hops < 0 else hops, age(c.get("last_advert"))))


def mc_info():
    me = meshcli("infos", as_json=True)
    print("network   MeshCore")
    print("identity  %s %s" % (me.get("name"), me.get("public_key", "")[:16]))
    print("radio     %.3f MHz, %.1f kHz, SF %s, CR %s, %s dBm" % (
        me.get("radio_freq", 0), me.get("radio_bw", 0), me.get("radio_sf"), me.get("radio_cr"),
        me.get("tx_power")))
    print("position  %s" % ("never sent" if not me.get("adv_lat") and not me.get("adv_lon") else "in adverts"))
    chans = meshcli("get_channels", as_json=True) or []
    for ch in chans if isinstance(chans, list) else []:
        print("channel   %s %s" % (ch.get("channel_idx"), ch.get("channel_name")))
    contacts = meshcli("contacts", as_json=True) or {}
    print("heard     %d contacts" % len(contacts))


def mesh_main(argv, focus):
    net = mesh_network()
    sub, args = (argv[0] if argv else None), argv[1:]

    if sub == "info":
        if mesh_running() == net:
            mt_ops("info") if net == "meshtastic" else mc_info()
        else:
            print("network   %s (off; 'radio mesh on' starts it)" % ("Meshtastic" if net == "meshtastic" else "MeshCore"))
        return
    if sub == "off":
        subprocess.run(["sudo", "-n", RX_MESH, "stop"], check=False)
        print("mesh off")
        return
    if sub not in (None, "on", "nodes", "send", "dm", "join"):
        die("unknown mesh command '%s' (see: radio help)" % sub)

    mesh_up(net)
    if sub == "on":
        print("%s on" % net)
    elif sub is None:
        if net == "meshtastic":
            # It sets no WM_CLASS, so there is no window to wait for by class;
            # i3's title rule moves it to workspace 3.
            if not running("meshtastic-ui"):
                subprocess.Popen(["meshtastic-ui"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, start_new_session=True)
            if focus:
                i3("workspace number 3")
        elif sys.stdin.isatty():
            os.execv(MESHCLI, [MESHCLI, "-t", "127.0.0.1", "-p", str(MESH_PORTS["meshcore"])])
        else:
            print("MeshCore is up; for its chat client run: meshcore-cli -t 127.0.0.1")
    elif net == "meshtastic":
        mt_ops(sub, *args)
    elif sub == "nodes":
        mc_nodes()
    elif sub == "send" and args:
        meshcli("public", " ".join(args))
        print("sent to the public channel")
    elif sub == "dm" and len(args) >= 2:
        sys.stdout.write(meshcli("msg", args[0], " ".join(args[1:])))
    elif sub == "join" and args:
        meshcli("add_channel", *args[:2])
        mc_info()
    else:
        die("usage: radio mesh %s ... (see: radio help)" % sub)


def choose_mesh(net, focus):
    os.makedirs(os.path.dirname(MESH_FILE), exist_ok=True)
    with open(MESH_FILE, "w", encoding="utf-8") as fh:
        fh.write(net + "\n")
    mesh_up(net, apply=True)
    mt_ops("info") if net == "meshtastic" else mc_info()



def complete(words):
    """For radio's bash completion: candidates for the next word."""
    if not words:
        return ["nodes", "send", "dm", "join", "info", "on", "off"]
    if words[0] == "dm" and len(words) == 1:
        try:
            with open(NAMES_CACHE % mesh_network(), encoding="utf-8") as fh:
                return fh.read().split()
        except OSError:
            return []
    return []


def main():
    me = os.path.basename(sys.argv[0])
    args = sys.argv[1:]
    focus = True
    if args[:1] == ["--no-focus"]:
        args, focus = args[1:], False
    if args[:1] == ["--complete"]:
        if me == "radio-mesh":
            print("\n".join(complete(args[1:])))
        return
    if me in ("radio-meshtastic", "radio-meshcore"):
        choose_mesh(me[len("radio-"):], focus)
    else:
        mesh_main(args, focus)


if __name__ == "__main__":
    main()
RADIOMESH
    run ln -sfn radio-mesh /usr/local/bin/radio-meshtastic
    run ln -sfn radio-mesh /usr/local/bin/radio-meshcore
    log "installed radio's mesh commands"

    note "radio: 'radio' lists profiles, 'radio NAME' (Tab completes) closes whatever runs and brings NAME up; 'radio off' closes everything. Each profile resumes where it was left. Local profiles (dcara fm-93.3 fm-94.5 fm-105.3 am-820) are in /etc/rxd/station.json. Switching across the Ham It Up's sides (upconvert for HF and AM, bypass for VHF/UHF and FM) asks you to flip it and confirm. FM profiles play HD Radio when the station has it (fm-94.5 does)."

    note "SDR needs the antenna on the 'SDR' IPEX pad (the GPS pad is a separate path). All four AIO rails (SDR, USB, GPS, LoRa) come up at boot — see docs/hardware.md for switching them."
    note "rxd: 'systemctl --user status rxd@NAME' and 'journalctl --user -u rxd@NAME' show the receiver for profile NAME; 'curl -s 127.0.0.1:8073/api/v1/status' shows its frequency, mode, gain and dropped blocks. Test against a strong FM broadcast (88-108 MHz) before anything weak. rxd's own docs: https://github.com/pid1/rxd"
    note "rxd-tui tunes rxd from a terminal ('?' lists its keys), and http://$(hostname):8073/ does the same from a browser anywhere on the LAN or tailnet. No authentication: anyone on the LAN can tune the radio. To keep it local, set RXD_HTTP=127.0.0.1:8073 in /etc/rxd/rxd.env, then 'systemctl --user restart rxd@*'."
    note "If rxd plays silence, prove the hardware first with 'rtl_test -t' and 'timeout 10 rtl_test -s 2400000'. The dongle is behind the AIO's internal USB hub, so 'lost at least N bytes' there is a hub or power problem, not an rxd setting."
  fi

  # --------------------------------------------------------------------- ham

  if want ham; then
    section "Amateur radio"
    apt_install python3

    # wsjtx for wsprd, the WSPR decoder rxd runs on its own recordings (the
    # WSJT-X GUI itself is not used). Pinned to Debian's build: the ClockworkPi
    # repo's wsjtx 2.7.0 overwrites a file of Debian's wsjtx-data 2.6.1, so
    # installing or upgrading to it fails, and that would break 'maint' too.
    write_file /etc/apt/preferences.d/rx-wsjtx 0644 <<'WSJTXPIN'
# Managed by rx/setup.sh. wsjtx from Debian, matching Debian's wsjtx-data:
# the ClockworkPi repo's newer wsjtx conflicts with it.
Package: wsjtx wsjtx-data wsjtx-doc
Pin: origin deb.debian.org
Pin-Priority: 990
WSJTXPIN
    apt_install_opt --no-install-recommends wsjtx

    # nrsc5, for rxd's HD Radio on FM profiles (rxd plays analog without it).
    # Built here from a pinned upstream commit rather than shipped, since it
    # is GPL-3 and not in Debian; rxd runs it as a separate program. Skipped
    # when the installed one is already this commit. The build fetches FAAD2
    # from GitHub, so it needs the network the first time.
    local NRSC5_COMMIT=a5c09723b135327aeef157770caae9aebf597547  # v3.2.0
    if nrsc5 -v 2>/dev/null | grep -q "revision ${NRSC5_COMMIT:0:7}"; then
      log "nrsc5 ${NRSC5_COMMIT:0:7} already installed"
    elif $DRY_RUN; then
      log "[dry-run] build nrsc5 ${NRSC5_COMMIT:0:7}"
    else
      apt_install_opt git build-essential cmake autoconf libtool pkgconf \
        libao-dev libfftw3-dev librtlsdr-dev
      local nrsc5_src; nrsc5_src=$(mktemp -d)
      if git clone -q https://github.com/theori-io/nrsc5 "$nrsc5_src" \
          && git -C "$nrsc5_src" checkout -q "$NRSC5_COMMIT" \
          && cmake -S "$nrsc5_src" -B "$nrsc5_src/build" -DUSE_NEON=ON -DCMAKE_BUILD_TYPE=Release >/dev/null \
          && make -C "$nrsc5_src/build" -j4 >/dev/null \
          && make -C "$nrsc5_src/build" install >/dev/null && ldconfig; then
        log "built and installed nrsc5 ${NRSC5_COMMIT:0:7} (HD Radio)"
      else
        warn "nrsc5 didn't build; rxd plays FM without HD Radio"
      fi
      rm -rf "$nrsc5_src"
    fi

    # CHIRP, for programming handhelds. Debian's package rather than
    # upstream's newer build: chirpmyradio.com's archive returns 403 to
    # anything scripted, so a current wheel cannot be fetched unattended.
    # Note that `chirp` on PyPI is an unrelated bioacoustics library.
    apt_install_opt chirp
    # The Debian package installs the binary as chirpw. Symlink the name
    # everyone actually types, which is also what dmenu will show.
    if [[ -x /usr/bin/chirpw ]]; then
      run ln -sf /usr/bin/chirpw /usr/local/bin/chirp
    fi

    note "CHIRP: run 'chirp' or 'chirpw' (dmenu, Alt+Shift+d). Serial cables need the dialout group, which you have — it applies after a full re-login."
    note "CHIRP is Debian's build and lags upstream, so a radio released since then may not be listed. For a current one, download the wheel from chirpmyradio.com in a browser (its archive blocks scripted access), then: sudo apt remove chirp && pipx install --system-site-packages ./chirp-*.whl"
    log "installed wsjtx (for wsprd) and CHIRP"

    note "JS8 and WSPR receive: rxd decodes both itself. 'radio js8', 'radio ghostnet' (7.107, GhostNet) or 'radio wspr', then watch the Digital view at http://$(hostname):8073/ or in rxd-tui."
  fi

  # ---------------------------------------------------------------- tailscale

  if want tailscale; then
    section "Tailscale"

    if ! pkg_available tailscale; then
      local ts_id=$OS_ID
      case $ts_id in
        debian|raspbian) ;;
        *) warn "unrecognised distro '$ts_id' for the Tailscale repo; using debian"; ts_id=debian ;;
      esac
      local ts_base="https://pkgs.tailscale.com/stable/${ts_id}/${OS_CODENAME}"
      if $DRY_RUN; then
        log "[dry-run] add Tailscale repo from ${ts_base}"
      else
        # These are served pre-dearmored, so no gpg step.
        curl -fsSL --max-time 30 "${ts_base}.noarmor.gpg" \
          -o /usr/share/keyrings/tailscale-archive-keyring.gpg \
          || die "could not fetch the Tailscale signing key"
        curl -fsSL --max-time 30 "${ts_base}.tailscale-keyring.list" \
          -o /etc/apt/sources.list.d/tailscale.list \
          || die "could not fetch the Tailscale apt source"
        apt_update_soft
      fi
    fi

    apt_install tailscale
    run systemctl enable --now tailscaled

    # 'tailscale up' needs interactive auth, which a piped script cannot do.
    if tailscale status >/dev/null 2>&1; then
      log "tailscale already authenticated; leaving it alone"
    elif [[ -n ${TS_AUTHKEY:-} ]]; then
      run tailscale up --authkey "$TS_AUTHKEY" --hostname uconsole \
        || warn "tailscale up failed — check the auth key"
      log "tailscale brought up as 'uconsole'"
    else
      note "Tailscale is installed but not authenticated. Run: sudo tailscale up
    (or re-run with the key set after sudo: curl -fsSL <url> | sudo TS_AUTHKEY=tskey-... bash -s -- --only tailscale)"
    fi
  fi

  # -------------------------------------------------------------- postflight

  section "Done"
  if (( ${#NOTES[@]} )); then
    printf '\nNext steps:\n'
    local n
    for n in "${NOTES[@]}"; do printf '  * %s\n' "$n"; done
  fi
  printf '\n'
  if $DRY_RUN; then
    log "dry run complete — nothing was changed"
  else
    log "reboot to load the new overlays: sudo reboot"
  fi
}

main "$@"
