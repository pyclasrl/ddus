#!/usr/bin/env bash
#
# debian-12-to-13-upgrade.sh
# version 0.1
# Attended, phased in-place upgrade of a *vanilla* Debian 12 (bookworm)
# system to Debian 13 (trixie).
#
# USAGE
#   sudo ./debian-12-to-13-upgrade.sh check      # read-only pre-flight, changes nothing
#   sudo ./debian-12-to-13-upgrade.sh prepare    # bring bookworm fully up to date -> reboot
#   sudo ./debian-12-to-13-upgrade.sh upgrade    # switch sources to trixie, do the upgrade -> reboot
#   sudo ./debian-12-to-13-upgrade.sh finish     # post-upgrade verification and cleanup
#
# Run the phases in order and reboot when the script tells you to.
# Each phase is safe to re-run if it is interrupted or you abort an apt prompt.
#
# DESIGN NOTES
# * ATTENDED: apt runs interactively. Expect debconf and conffile prompts.
#   Run this from a console, or inside tmux/screen if over SSH.
# * LUKS/Clevis assumption: this system boots from an encrypted disk that is
#   unlocked via clevis. Therefore, at the end of EVERY phase that touches
#   packages -- i.e. before ANY reboot -- the script runs:
#       update-initramfs -u -k all
#       update-grub
# * Trixie split systemd's cryptsetup support into its own package
#   (release notes 5.1.10); the upgrade phase makes sure systemd-cryptsetup
#   is installed on LUKS systems.
# * VANILLA DEBIAN ONLY. Anything third-party (Docker CE, Proxmox, GPU
#   drivers, printer vendors, ...) is YOUR homework: the script detects
#   non-debian.org APT sources and refuses to continue until you confirm
#   you have dealt with them (disabled them, or verified they ship trixie
#   packages). Production services need your own tested procedure.
# * This script complements, and does not replace, the official release
#   notes: https://www.debian.org/releases/trixie/release-notes/
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# configuration
# ---------------------------------------------------------------------------
OLD_CODENAME=bookworm
NEW_CODENAME=trixie

MIN_ROOT_MB=5120     # free space wanted on / (and /usr, /var if separate)
MIN_BOOT_MB=200      # free space wanted on /boot: kernel + clevis-fattened initramfs

TS="$(date +%Y%m%d-%H%M%S)"
LOG_DIR=/var/log/deb13-upgrade
BACKUP_ROOT=/var/backups
BACKUP_DIR="$BACKUP_ROOT/deb13-upgrade-$TS"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
BOLD="" RED="" YELLOW="" GREEN="" RESET=""
if [ -t 1 ]; then
    BOLD=$(tput bold) RED=$(tput setaf 1) YELLOW=$(tput setaf 3)
    GREEN=$(tput setaf 2) RESET=$(tput sgr0)
fi

info()  { echo "${BOLD}[*]${RESET} $*"; }
ok()    { echo "${GREEN}[ok]${RESET} $*"; }
warn()  { echo "${YELLOW}[warn]${RESET} $*" >&2; }
die()   { echo "${RED}[FAIL]${RESET} $*" >&2; exit 1; }

confirm() {
    # confirm "question" -> returns 0 on yes, 1 otherwise (default: no)
    local reply
    read -r -p "${BOLD}$1 [y/N] ${RESET}" reply
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

require_root() {
    [ "$(id -u)" -eq 0 ] || die "Run as root: sudo $0 $PHASE"
}

setup_logging() {
    mkdir -p "$LOG_DIR"
    LOG_FILE="$LOG_DIR/$TS-$PHASE.log"
    # Log everything while keeping stdin attached for interactive prompts.
    # Note: because stdout is piped, debconf falls back to its plain-text
    # frontend. That is fine (and easier to log).
    exec > >(tee -a "$LOG_FILE") 2>&1
    info "Logging to $LOG_FILE"
}

on_error() {
    local rc=$?
    echo
    warn "Phase '$PHASE' aborted (exit $rc). The system may be in a partial state."
    warn "Fix the problem (see log: ${LOG_FILE:-n/a}) and re-run: sudo $0 $PHASE"
    warn "If you MUST reboot before that, first run, as per LUKS/Clevis rule:"
    warn "    update-initramfs -u -k all && update-grub"
    exit "$rc"
}
trap on_error ERR

regen_boot() {
    # LUKS/Clevis rule: always regenerate initramfs and grub config before
    # any reboot, so the clevis unlock hooks match the installed kernels.
    info "Regenerating initramfs for all kernels (LUKS/Clevis) ..."
    update-initramfs -u -k all
    info "Updating GRUB configuration ..."
    update-grub
    ok "initramfs and GRUB are up to date."
}

offer_reboot() {
    regen_boot
    echo
    if confirm "Reboot now?"; then
        info "Rebooting ..."
        systemctl reboot
    else
        warn "Reboot skipped. Reboot manually before the next phase."
        warn "(initramfs and GRUB have already been regenerated.)"
    fi
}

# ---------------------------------------------------------------------------
# pre-flight checks
# ---------------------------------------------------------------------------
os_codename() {
    # shellcheck disable=SC1091
    . /etc/os-release
    echo "${VERSION_CODENAME:-unknown}"
}

check_is_debian() {
    # shellcheck disable=SC1091
    . /etc/os-release
    [ "${ID:-}" = "debian" ] || die \
        "This is '$ID', not vanilla Debian. Derivatives (Raspberry Pi OS, DietPi, Proxmox, ...) have their own upgrade procedures -- use those."
    ok "OS is vanilla Debian."
}

check_codename() {
    local want=$1 have
    have=$(os_codename)
    [ "$have" = "$want" ] || die \
        "Expected codename '$want' for phase '$PHASE', found '$have'. (Already upgraded? Wrong phase order?)"
    ok "Codename is '$have', as expected for phase '$PHASE'."
}

check_architecture() {
    local arch
    arch=$(dpkg --print-architecture)
    case "$arch" in
        i386)
            die "i386 is no longer a supported architecture in trixie (release notes 5.1.2). Do not upgrade; reinstall as amd64 or retire the hardware." ;;
        armel)
            warn "trixie is the LAST release for armel (release notes 5.1.3). Plan accordingly." ;;
    esac
    ok "Architecture '$arch' is fine for trixie."
    # Make sure a kernel metapackage is installed so we actually get a trixie kernel.
    if ! dpkg -s "linux-image-$arch" >/dev/null 2>&1; then
        warn "Kernel metapackage 'linux-image-$arch' not installed. Make sure SOME kernel metapackage is, or you will keep the bookworm kernel."
    fi
}

check_session() {
    # Release notes 5.1.1: interrupted remote upgrades are a classic way to
    # wreck a system. Insist on console, tmux or screen.
    if [ -n "${SSH_CONNECTION:-}" ] && [ -z "${TMUX:-}" ] && [ -z "${STY:-}" ]; then
        warn "You appear to be on a plain SSH session (no tmux/screen)."
        warn "If the connection drops mid-upgrade you can end up with a broken system."
        confirm "Continue anyway (NOT recommended)?" || die "Re-run inside tmux or screen."
    else
        ok "Session looks safe (console, tmux or screen)."
    fi
}

check_disk_space() {
    local -A req=( ["/"]=$MIN_ROOT_MB ["/usr"]=$MIN_ROOT_MB ["/var"]=$MIN_ROOT_MB ["/boot"]=$MIN_BOOT_MB )
    local -A seen=()
    local p mnt avail
    for p in / /usr /var /boot; do
        [ -d "$p" ] || continue
        mnt=$(df --output=target "$p" | tail -1)
        [ -n "${seen[$mnt]:-}" ] && continue
        seen[$mnt]=1
        avail=$(df -BM --output=avail "$p" | tail -1 | tr -dc '0-9')
        if (( avail < req[$p] )); then
            die "Only ${avail} MB free on $mnt (want >= ${req[$p]} MB for $p). Free space (apt clean, old logs, old kernels) and retry."
        fi
        ok "$mnt has ${avail} MB free (>= ${req[$p]} MB needed for $p)."
    done
}

check_package_health() {
    local out
    out=$(dpkg --audit 2>&1 || true)
    if [ -n "$out" ]; then
        echo "$out" | sed 's/^/        /'
        die "dpkg --audit reports problems (above) -- fix these first."
    fi
    ok "dpkg database is consistent."

    out=$(apt-mark showhold)
    if [ -n "$out" ]; then
        echo "$out" | sed 's/^/        /'
        die "Packages are on hold (above) -- release or handle them first (apt-mark unhold ...)."
    fi
    ok "No packages on hold."

    apt-get check >/dev/null || die "apt-get check failed: broken dependencies. Fix with 'apt --fix-broken install' first."
    ok "No broken dependencies."
}

enabled_oneline_sources() {
    grep -rhsE '^[[:space:]]*deb(-src)?[[:space:]]' \
        /etc/apt/sources.list /etc/apt/sources.list.d/*.list 2>/dev/null || true
}

enabled_deb822_uris() {
    grep -hsE '^URIs:' /etc/apt/sources.list.d/*.sources 2>/dev/null | sed 's/^URIs:[[:space:]]*//' || true
}

check_apt_sources() {
    # 1) third-party repos: admin homework.
    local uris hosts foreign
    uris=$( { enabled_oneline_sources | sed -E 's/\[[^]]*\]//' | awk '{print $2}'
              enabled_deb822_uris | tr ' ' '\n'; } \
            | grep -E '^[a-z]+://' || true )
    hosts=$(echo "$uris" | sed -E 's|^[a-z]+://([^/]+)/?.*|\1|' | sort -u)
    foreign=$(echo "$hosts" | grep -vE '(^|\.)debian\.org$' || true)
    if [ -n "$foreign" ]; then
        warn "Non-debian.org APT sources found (third-party repos or local mirrors):"
        echo "$foreign" | sed 's/^/        /'
        warn "HOMEWORK: for each of these, either disable it for the upgrade or"
        warn "verify it provides $NEW_CODENAME packages. (E.g. a Docker CE repo on a"
        warn "production box deserves its own tested procedure, not this script.)"
        confirm "I have dealt with every repo listed above. Continue?" \
            || die "Handle third-party repositories first."
    else
        ok "Only debian.org APT sources found."
    fi

    # 2) backports: release notes say drop bookworm-backports before upgrading.
    if enabled_oneline_sources | grep -q "${OLD_CODENAME}-backports" \
       || grep -hsE '^Suites:.*'"${OLD_CODENAME}-backports" /etc/apt/sources.list.d/*.sources 2>/dev/null | grep -q .; then
        die "Enabled ${OLD_CODENAME}-backports sources found. Remove/comment them out first (re-add ${NEW_CODENAME}-backports after the upgrade)."
    fi
    ok "No ${OLD_CODENAME}-backports entries enabled."

    # 3) suites should use codenames, not 'stable' (release notes: codenames
    #    protect you from surprise upgrades and keep this script deterministic).
    if enabled_oneline_sources | grep -wq 'stable' \
       || grep -hsE '^Suites:.*\bstable\b' /etc/apt/sources.list.d/*.sources 2>/dev/null | grep -q .; then
        die "APT sources use the suite 'stable' instead of the codename '$OLD_CODENAME'. Convert them to codenames first."
    fi
    ok "APT sources use codenames."
}

check_luks_clevis() {
    if lsblk -o FSTYPE 2>/dev/null | grep -q crypto_LUKS; then
        ok "LUKS-encrypted block device(s) detected."
    else
        warn "No LUKS devices detected, although this script assumes LUKS/Clevis. Continuing; the initramfs/grub rule is harmless anyway."
    fi
    local p missing=""
    for p in cryptsetup-initramfs clevis-luks clevis-initramfs; do
        dpkg -s "$p" >/dev/null 2>&1 || missing="$missing $p"
    done
    if [ -n "$missing" ]; then
        warn "Expected LUKS/Clevis packages not installed:$missing"
        warn "If this box really unlocks via clevis at boot, investigate before rebooting."
    else
        ok "cryptsetup-initramfs, clevis-luks and clevis-initramfs are installed."
    fi
}

show_obsolete_packages() {
    info "Locally installed / obsolete packages (informational, review at leisure):"
    apt list '?obsolete' 2>/dev/null | sed 's/^/        /' || true
}

run_checks() {
    local want_codename=$1
    require_root
    check_is_debian
    check_codename "$want_codename"
    check_architecture
    check_session
    check_disk_space
    check_package_health
    check_apt_sources
    check_luks_clevis
}

# ---------------------------------------------------------------------------
# phases
# ---------------------------------------------------------------------------
phase_check() {
    run_checks "$OLD_CODENAME"
    show_obsolete_packages
    echo
    ok "Pre-flight checks passed. Next: sudo $0 prepare"
}

snapshot_state() {
    info "Recording system state in $BACKUP_DIR ..."
    mkdir -p "$BACKUP_DIR"
    dpkg --get-selections '*'    > "$BACKUP_DIR/dpkg-selections.txt"
    apt-mark showmanual          > "$BACKUP_DIR/apt-manual.txt"
    cp -a /etc/apt               "$BACKUP_DIR/etc-apt"
    cp -a /etc/fstab             "$BACKUP_DIR/fstab"
    [ -f /etc/crypttab ] && cp -a /etc/crypttab "$BACKUP_DIR/crypttab"
    df -h                        > "$BACKUP_DIR/df.txt"
    lsblk -f                     > "$BACKUP_DIR/lsblk.txt" 2>/dev/null || true
    uname -a                     > "$BACKUP_DIR/uname.txt"
    cp /etc/os-release             "$BACKUP_DIR/os-release"
    ok "State recorded. (This is metadata, NOT a backup: do your real backups/snapshots now if you haven't.)"
}

phase_prepare() {
    run_checks "$OLD_CODENAME"
    echo
    warn "REMINDER: this script does not back up your data. Snapshots/backups are your homework."
    confirm "Proceed with bringing $OLD_CODENAME fully up to date?" || die "Aborted by user."

    snapshot_state

    info "Updating package lists ($OLD_CODENAME) ..."
    apt-get update

    info "Installing latest $OLD_CODENAME point-release updates (apt full-upgrade) ..."
    apt full-upgrade

    info "Removing packages that are no longer needed ..."
    apt autoremove --purge

    show_obsolete_packages
    echo
    ok "System is now fully up to date on $OLD_CODENAME."
    info "After the reboot, run: sudo $0 upgrade"
    offer_reboot
}

switch_sources_to_trixie() {
    info "Backing up /etc/apt to $BACKUP_DIR/etc-apt-before-switch ..."
    mkdir -p "$BACKUP_DIR"
    cp -a /etc/apt "$BACKUP_DIR/etc-apt-before-switch"

    local f changed=0
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources; do
        if [ -f "$f" ] && grep -q "\b$OLD_CODENAME\b" "$f"; then
            info "Switching $f: $OLD_CODENAME -> $NEW_CODENAME"
            sed -i "s/\b$OLD_CODENAME\b/$NEW_CODENAME/g" "$f"
            changed=1
        fi
    done
    [ "$changed" -eq 1 ] || grep -rq "\b$NEW_CODENAME\b" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null \
        || die "No official sources referencing $OLD_CODENAME or $NEW_CODENAME found. Inspect /etc/apt yourself."

    # Anything else still pointing at bookworm was declared handled by the admin.
    local leftovers
    leftovers=$(grep -rls "\b$OLD_CODENAME\b" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null || true)
    if [ -n "$leftovers" ]; then
        warn "These files still reference $OLD_CODENAME (third-party homework?):"
        echo "$leftovers" | sed 's/^/        /'
        confirm "Leave them as-is and continue?" || die "Sort out the files above first."
    fi
    ok "APT sources now point at $NEW_CODENAME."
}

phase_upgrade() {
    if [ "$(os_codename)" = "$NEW_CODENAME" ]; then
        ok "System already reports $NEW_CODENAME. Run: sudo $0 finish"
        exit 0
    fi
    run_checks "$OLD_CODENAME"

    echo
    echo "${BOLD}${RED}==============================================================${RESET}"
    echo "${BOLD}  About to upgrade this system: Debian 12 -> Debian 13 (trixie)${RESET}"
    echo "${BOLD}  This is the point of no return. Downgrading is not supported.${RESET}"
    echo "${BOLD}${RED}==============================================================${RESET}"
    confirm "Type y to continue" || die "Aborted by user."

    switch_sources_to_trixie

    info "Updating package lists ($NEW_CODENAME) ..."
    apt-get update

    info "Step 1/2: minimal upgrade (apt upgrade --without-new-pkgs) ..."
    info "('Packages have been kept back' is NORMAL here; step 2 resolves them.)"
    apt upgrade --without-new-pkgs

    info "Step 2/2: full release upgrade (apt full-upgrade) ..."
    apt full-upgrade

    # Release notes 5.1.10: encrypted filesystems need systemd-cryptsetup,
    # which was split out of systemd in trixie.
    if lsblk -o FSTYPE 2>/dev/null | grep -q crypto_LUKS; then
        if ! dpkg -s systemd-cryptsetup >/dev/null 2>&1; then
            info "Installing systemd-cryptsetup (required for LUKS on trixie) ..."
            apt-get install -y systemd-cryptsetup
        else
            ok "systemd-cryptsetup already installed."
        fi
    fi

    info "Removing obsolete packages (review the list apt shows!) ..."
    apt autoremove --purge

    echo
    ok "Release upgrade complete."
    info "After the reboot, run: sudo $0 finish"
    offer_reboot
}

phase_finish() {
    require_root
    check_codename "$NEW_CODENAME"

    info "Sanity check: refreshing and confirming nothing is left half-done ..."
    apt-get update
    apt full-upgrade
    apt autoremove --purge
    apt clean

    if confirm "Convert APT sources to the modern deb822 format (apt modernize-sources)?"; then
        apt modernize-sources || warn "apt modernize-sources failed or unavailable; skipping."
    fi

    show_obsolete_packages

    echo
    ok "Running: Debian $(cat /etc/debian_version) ($(os_codename))"
    echo
    info "${BOLD}Post-upgrade homework (see release notes ch. 5):${RESET}"
    cat <<'EOF'
        * BEFORE closing this session: open a NEW SSH session and confirm you
          can still log in (OpenSSH dropped DSA keys and no longer reads
          ~/.pam_environment).
        * /tmp is now a tmpfs (RAM-backed) and /tmp and /var/tmp are cleaned
          automatically over time -- check any service that keeps big or
          long-lived files there.
        * /etc/sysctl.conf is no longer honored: move custom settings to
          /etc/sysctl.d/*.conf.
        * Re-enable your third-party repositories, pointed at trixie suites,
          one at a time, and test each. Consider trixie-backports if needed.
        * Confirm clevis still auto-unlocks the LUKS volume on the next
          reboot; keep a recovery passphrase at hand just in case.
EOF
    # Packages may have changed above; honor the LUKS/Clevis rule so any
    # later reboot is safe.
    regen_boot
    ok "All done. Reboot at your convenience (a newer kernel may be pending)."
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
PHASE="${1:-}"
case "$PHASE" in
    check)   require_root; setup_logging; phase_check ;;
    prepare) require_root; setup_logging; phase_prepare ;;
    upgrade) require_root; setup_logging; phase_upgrade ;;
    finish)  require_root; setup_logging; phase_finish ;;
    *)
        sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'
        exit 64
        ;;
esac
