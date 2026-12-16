#!/usr/bin/env bash
# Automatic Gentoo Linux installer (amd64)
# Run from the Gentoo "amd64 minimal installation CD" (live ISO).
# UEFI, GPT, ext4 or btrfs, GRUB, OpenRC or systemd, kernel choice, swap file,
# GPU drivers, optional dual boot, selectable desktop(s) + login manager,
# optional official binary packages (much faster), reviewable package list.
set -Eeuo pipefail

# ───────────────────────── Colors & helpers ─────────────────────────
if [[ -t 1 ]]; then
    RED=$'\e[1;31m'; GREEN=$'\e[1;32m'; YELLOW=$'\e[1;33m'
    BLUE=$'\e[1;34m'; MAGENTA=$'\e[1;35m'; CYAN=$'\e[1;36m'
    BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; MAGENTA=""; CYAN=""; BOLD=""; DIM=""; RESET=""
fi

STEP=0
TOTAL_STEPS=14

banner() {
    printf '%s' "$CYAN"
    cat <<'ART'
  ____            _
 / ___| ___ _ __ | |_ ___   ___
| |  _ / _ \ '_ \| __/ _ \ / _ \
| |_| |  __/ | | | || (_) | (_) |
 \____|\___|_| |_|\__\___/ \___/
 ___           _        _ _
|_ _|_ __  ___| |_ __ _| | | ___ _ __
 | || '_ \/ __| __/ _` | | |/ _ \ '__|
 | || | | \__ \ || (_| | | |  __/ |
|___|_| |_|___/\__\__,_|_|_|\___|_|
ART
    printf '%s' "$RESET"
    printf '%*s%sBuilt by %sPerz%s\n\n' 24 "" "$DIM" "$BOLD$BLUE" "$RESET"
}

step()    { STEP=$((STEP + 1)); printf '\n%s[%d/%d]%s %s%s%s\n' "$MAGENTA" "$STEP" "$TOTAL_STEPS" "$RESET" "$BOLD" "$*" "$RESET"; }
info()    { printf '%s::%s %s\n' "$BLUE" "$RESET" "$*"; }
ok()      { printf '%s✔%s  %s\n' "$GREEN" "$RESET" "$*"; }
warn()    { printf '%s!%s  %s\n' "$YELLOW" "$RESET" "$*"; }
err()     { printf '%s✘%s  %s\n' "$RED" "$RESET" "$*" >&2; }
die()     { err "$*"; exit 1; }
ask()     { printf '%s?%s  %s' "$CYAN" "$RESET" "$1"; }

trap 'err "Failed at line $LINENO: $BASH_COMMAND"' ERR
trap 'unset USER_PASS ROOT_PASS 2>/dev/null || true' EXIT

# in_list NEEDLE ITEM...  → success if NEEDLE is one of the items
in_list() {
    local needle="$1" item
    shift
    for item in "$@"; do
        if [[ "$item" == "$needle" ]]; then return 0; fi
    done
    return 1
}

# yesno "Question" Y|N  → success if the answer is yes
yesno() {
    local def="$2" hint="[Y/n]" a
    if [[ "$def" == "N" ]]; then hint="[y/N]"; fi
    ask "$1 $hint: "
    read -r a
    a="${a:-$def}"
    [[ "$a" =~ ^[Yy] ]]
}

# choose "Title" DEFAULT_NUMBER OUTPUT_VAR "option 1" "option 2" ...
# Prints a numbered menu and stores the chosen number (1-based) in OUTPUT_VAR.
choose() {
    local title="$1" default="$2" out="$3"
    shift 3
    local opts=("$@") i mark pick
    echo ""
    printf '%s%s%s\n' "$BOLD" "$title" "$RESET"
    for i in "${!opts[@]}"; do
        mark=""
        if (( i + 1 == default )); then mark=" ${GREEN}(default)${RESET}"; fi
        printf '  %s%d)%s %s%s\n' "$YELLOW" "$((i + 1))" "$RESET" "${opts[$i]}" "$mark"
    done
    while true; do
        ask "Enter choice [1-${#opts[@]}] [${default}]: "
        read -r pick
        pick="${pick:-$default}"
        if [[ "$pick" =~ ^[0-9]+$ ]] && (( 10#$pick >= 1 && 10#$pick <= ${#opts[@]} )); then
            printf -v "$out" '%d' "$((10#$pick))"
            return
        fi
        err "Invalid choice."
    done
}

# Size of the largest unallocated block on a disk, in GiB
free_gib() {
    local ss first last
    ss=$(blockdev --getss "$1")
    first=$(sgdisk -F "$1" | tail -n1)
    last=$(sgdisk -E "$1" | tail -n1)
    echo $(( (last - first + 1) * ss / 1073741824 ))
}

# fetch URL OUTPUT_FILE   /   fetch_text URL
fetch() {
    if command -v curl &>/dev/null; then
        curl -fL --retry 3 --retry-delay 2 -o "$2" "$1"
    elif command -v wget &>/dev/null; then
        wget -q --show-progress -O "$2" "$1"
    else
        die "Neither curl nor wget is available."
    fi
}
fetch_text() {
    if command -v curl &>/dev/null; then
        curl -fsSL --retry 3 "$1"
    else
        wget -qO- "$1"
    fi
}

# Best-effort clock sync (HTTPS downloads fail if the clock is far off)
sync_clock() {
    if command -v chronyd &>/dev/null; then
        chronyd -q 'pool pool.ntp.org iburst' &>/dev/null || true
    elif command -v ntpd &>/dev/null; then
        ntpd -gq &>/dev/null || true
    fi
}

# Detects common hypervisors from DMI data (no systemd on the Gentoo live ISO)
detect_virt() {
    local v p
    v=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
    p=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
    case "$v $p" in
        *QEMU*|*KVM*|*"Standard PC"*) echo kvm ;;
        *VMware*)                     echo vmware ;;
        *VirtualBox*|*innotek*)       echo oracle ;;
        *)                            echo none ;;
    esac
}

# ───────────────────────── Package lists ─────────────────────────
# Global PACKAGES array (category/name atoms). The kernel is handled separately.
PACKAGES=()
add_pkgs() {
    local p
    for p in "$@"; do
        if ! in_list "$p" "${PACKAGES[@]}"; then PACKAGES+=("$p"); fi
    done
}

PKG_RE='^[a-z0-9]+(-[a-z0-9]+)*/[A-Za-z0-9][A-Za-z0-9+_.-]*$'

show_packages() {
    local i n=${#PACKAGES[@]}
    printf '\n%sPackages to install (%d):%s\n' "$BOLD" "$n" "$RESET"
    for i in "${!PACKAGES[@]}"; do
        printf '  %s%3d)%s %-38s' "$YELLOW" "$((i + 1))" "$RESET" "${PACKAGES[$i]}"
        if (( (i + 1) % 2 == 0 )); then echo ""; fi
    done
    if (( n % 2 != 0 )); then echo ""; fi
    printf '  %sKernel (installed separately):%s %s\n' "$DIM" "$RESET" "$KERNEL_LABEL"
}

review_packages() {
    local choice input tok p found
    local -a drop new
    while true; do
        show_packages
        echo ""
        ask "[c] continue   [a] add packages   [r] remove packages   (Enter = continue): "
        read -r choice
        case "${choice,,}" in
            ""|c)
                break
                ;;
            a)
                ask "Packages to add as category/name, e.g. app-editors/vim (space-separated): "
                read -r input
                for tok in $input; do
                    if in_list "$tok" "${PACKAGES[@]}"; then
                        warn "$tok is already in the list."
                    elif [[ "$tok" =~ $PKG_RE ]]; then
                        PACKAGES+=("$tok")
                        ok "Added $tok (existence is checked once the Portage tree is synced)"
                    else
                        warn "'$tok' isn't a valid atom. Use category/name (e.g. app-editors/vim)."
                    fi
                done
                ;;
            r)
                ask "Numbers or names to remove (space-separated): "
                read -r input
                drop=()
                for tok in $input; do
                    if [[ "$tok" =~ ^[0-9]+$ ]] && (( 10#$tok >= 1 && 10#$tok <= ${#PACKAGES[@]} )); then
                        drop+=("${PACKAGES[$((10#$tok - 1))]}")
                    else
                        found=0
                        for p in "${PACKAGES[@]}"; do
                            if [[ "$p" == "$tok" || "${p#*/}" == "$tok" ]]; then
                                drop+=("$p"); found=1
                            fi
                        done
                        if (( ! found )); then warn "'$tok' isn't in the list."; fi
                    fi
                done
                new=()
                for p in "${PACKAGES[@]}"; do
                    if in_list "$p" "${drop[@]}"; then
                        if in_list "$p" "${PROTECTED[@]}"; then
                            warn "Keeping $p (required for a bootable system)."
                            new+=("$p")
                        else
                            info "Removed $p"
                        fi
                    else
                        new+=("$p")
                    fi
                done
                PACKAGES=("${new[@]}")
                ;;
            *)
                err "Please enter c, a or r."
                ;;
        esac
    done
}

# ───────────────────────── Pre-flight checks ─────────────────────────
banner

[[ $EUID -eq 0 ]]                  || die "Run this script as root."
[[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode. This script only supports UEFI."

for tool in sgdisk partprobe lsblk blkid blockdev mkfs.fat tar chroot; do
    command -v "$tool" &>/dev/null || die "Required tool '$tool' is missing. Use the Gentoo amd64 minimal installation CD."
done

info "Checking internet connection..."
if ! ping -c 1 -W 3 gentoo.org &>/dev/null; then
    fetch_text "http://distfiles.gentoo.org/" &>/dev/null \
        || die "No internet connection. Connect first (net-setup, or wpa_supplicant / ip)."
fi
ok "Online"

info "Syncing the clock..."
sync_clock

# ───────────────────────── Drive selection ─────────────────────────
step "Select target drive & install mode"

mapfile -t DISKS < <(lsblk -dpnro NAME,TYPE | awk '$2=="disk"{print $1}')
[[ ${#DISKS[@]} -gt 0 ]] || die "No disks found."

echo ""
for i in "${!DISKS[@]}"; do
    d="${DISKS[$i]}"
    size=$(lsblk -dnro SIZE "$d")
    model=$(lsblk -dno MODEL "$d" | sed 's/[[:space:]]*$//')
    printf '  %s%d)%s %s%-16s%s %s%-8s%s %s\n' \
        "$YELLOW" "$((i + 1))" "$RESET" "$BOLD" "$d" "$RESET" "$GREEN" "$size" "$RESET" "${model:-unknown}"
done
echo ""

while true; do
    ask "Enter choice [1-${#DISKS[@]}]: "
    read -r CHOICE
    if [[ "$CHOICE" =~ ^[0-9]+$ ]] && (( CHOICE >= 1 && CHOICE <= ${#DISKS[@]} )); then
        DISK="${DISKS[$((CHOICE - 1))]}"
        break
    fi
    err "Invalid choice."
done
ok "Selected ${BOLD}$DISK${RESET}"

choose "Installation mode" 1 MODE_CHOICE \
    "Erase entire disk ${DIM}(wipes everything on it)${RESET}" \
    "Dual boot ${DIM}(keep existing partitions, install into free space)${RESET}"

DUAL_BOOT=0
if (( MODE_CHOICE == 2 )); then DUAL_BOOT=1; fi

ROOT_GIB=0
ROOT_END="0"
if (( DUAL_BOOT )); then
    [[ "$(lsblk -dnro PTTYPE "$DISK")" == "gpt" ]] \
        || die "Dual boot needs a GPT-partitioned disk, and $DISK isn't one."

    echo ""
    lsblk -o NAME,SIZE,FSTYPE,LABEL,PARTTYPENAME "$DISK"
    echo ""

    # Reuse the existing EFI System Partition (never format it, that would break the other OS)
    mapfile -t ESPS < <(lsblk -nrpo NAME,PARTTYPE "$DISK" | awk 'tolower($2)=="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"{print $1}')
    (( ${#ESPS[@]} > 0 )) || die "No EFI System Partition found on $DISK. Pick the disk your other OS boots from, or use 'Erase entire disk'."
    if (( ${#ESPS[@]} == 1 )); then
        EFI_PART="${ESPS[0]}"
    else
        choose "Which EFI System Partition should GRUB use?" 1 ESP_CHOICE "${ESPS[@]}"
        EFI_PART="${ESPS[$((ESP_CHOICE - 1))]}"
    fi
    ok "Will reuse ${BOLD}$EFI_PART${RESET} as the EFI partition"

    FREE_GIB=$(free_gib "$DISK")
    (( FREE_GIB >= 20 )) || die "Only ${FREE_GIB} GiB of unallocated space on $DISK (need at least 20). Shrink a partition first (Windows: Disk Management → Shrink Volume), then run this again."
    info "Largest unallocated block: ${BOLD}${FREE_GIB} GiB${RESET}"

    while true; do
        ask "Size for Gentoo in GiB [20-${FREE_GIB}, Enter = all free space]: "
        read -r ROOT_GIB
        if [[ -z "$ROOT_GIB" ]]; then
            ROOT_GIB="$FREE_GIB"; ROOT_END="0"; break
        fi
        if [[ "$ROOT_GIB" =~ ^[0-9]+$ ]] && (( 10#$ROOT_GIB >= 20 && 10#$ROOT_GIB <= FREE_GIB )); then
            ROOT_GIB=$((10#$ROOT_GIB)); ROOT_END="+${ROOT_GIB}G"; break
        fi
        err "Enter a whole number between 20 and ${FREE_GIB}."
    done
    warn "Turn off Windows Fast Startup (and suspend BitLocker) first, or Windows may not be detected."
else
    # nvme0n1 / mmcblk0 need a "p" before the partition number
    if [[ "$DISK" =~ [0-9]$ ]]; then PART_PREFIX="${DISK}p"; else PART_PREFIX="$DISK"; fi
    EFI_PART="${PART_PREFIX}1"
    ROOT_PART="${PART_PREFIX}2"
fi

# ───────────────────────── System configuration ─────────────────────────
step "System configuration"

ask "Hostname [Gentoo]: "; read -r HOSTNAME; HOSTNAME="${HOSTNAME:-Gentoo}"

list_timezones() {
    find /usr/share/zoneinfo -type f 2>/dev/null | sed 's|^/usr/share/zoneinfo/||' \
        | grep -E '^[A-Z]' | grep -vE '^(posix|right|Etc)/' | sort
}
while true; do
    ask "Timezone [America/Toronto] (type 'list' to browse): "
    read -r TIMEZONE
    TIMEZONE="${TIMEZONE:-America/Toronto}"
    if [[ "$TIMEZONE" == "list" ]]; then
        list_timezones | less || true
        continue
    fi
    # The live ISO's timezone data may be missing or incomplete; the stage3 has the full set.
    # Accept anything well-formed here and verify it for real inside the chroot.
    if [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]]; then
        break
    elif [[ "$TIMEZONE" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]]; then
        warn "Can't verify $TIMEZONE on this ISO; it will be checked after the base system is unpacked."
        break
    fi
    err "Invalid timezone: $TIMEZONE"
done

LOCALES_FILE=/usr/share/i18n/SUPPORTED
while true; do
    ask "Locale [en_CA.UTF-8]: "
    read -r LOCALE
    LOCALE="${LOCALE:-en_CA.UTF-8}"
    if [[ "$LOCALE" != *.UTF-8 ]]; then
        err "Please use a UTF-8 locale (e.g. en_CA.UTF-8)."
        continue
    fi
    if [[ ! -f "$LOCALES_FILE" ]] || awk -v l="$LOCALE" '$1==l{f=1} END{exit !f}' "$LOCALES_FILE"; then break; fi
    err "Invalid locale: $LOCALE"
done

list_keymaps() {
    find /usr/share/keymaps /usr/share/kbd/keymaps -type f \( -name '*.map' -o -name '*.map.gz' \) 2>/dev/null \
        | sed -E 's|.*/||; s/\.map(\.gz)?$//' | sort -u
}
KEYMAPS_ALL=$(list_keymaps || true)
while true; do
    ask "Keyboard layout [us] (type 'list' to browse): "
    read -r KEYMAP
    KEYMAP="${KEYMAP:-us}"
    if [[ "$KEYMAP" == "list" ]]; then
        printf '%s\n' "$KEYMAPS_ALL" | less || true
        continue
    fi
    if [[ -z "$KEYMAPS_ALL" ]] || grep -qxF -- "$KEYMAP" <<<"$KEYMAPS_ALL"; then break; fi
    err "Unknown keyboard layout: $KEYMAP"
done
# Apply it now so the passwords below are typed with the layout you picked
if loadkeys "$KEYMAP" 2>/dev/null; then
    ok "Keyboard layout ${BOLD}$KEYMAP${RESET} applied to this session"
else
    warn "Couldn't apply $KEYMAP to this session (it will still be set on the installed system)."
fi

ask "Username: "; read -r USERNAME
while [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; do
    err "Invalid username (lowercase letters, digits, - and _ only)."
    ask "Username: "; read -r USERNAME
done

read_password() {  # $1 = label, $2 = output variable name
    local pass confirm
    while true; do
        printf '%s?%s  Enter password for %s: ' "$CYAN" "$RESET" "$1"; read -rs pass; echo ""
        printf '%s?%s  Confirm password for %s: ' "$CYAN" "$RESET" "$1"; read -rs confirm; echo ""
        if [[ -n "$pass" && "$pass" == "$confirm" ]]; then
            printf -v "$2" '%s' "$pass"
            return
        fi
        err "Passwords do not match or are empty. Try again."
    done
}

read_password "$USERNAME" USER_PASS
read_password "root" ROOT_PASS

# ───────────────────────── Gentoo options ─────────────────────────
step "Init system & build options"

choose "Init system" 1 INIT_CHOICE \
    "OpenRC   ${DIM}(Gentoo's default, simple and fast)${RESET}" \
    "systemd  ${DIM}(what most other distros use)${RESET}"
INIT="openrc"
if (( INIT_CHOICE == 2 )); then INIT="systemd"; fi

echo ""
info "Gentoo normally compiles everything from source (hours for a desktop)."
info "The official binary package host provides prebuilt packages for most of it."
BINHOST=0
if yesno "Use official binary packages where available (much faster)?" Y; then BINHOST=1; fi

MARCH_NATIVE=0
if yesno "Use -march=native for anything compiled from source?" N; then MARCH_NATIVE=1; fi

CORES=$(nproc)
MEM_GB=$(awk '/MemTotal/{printf "%d", $2/1048576}' /proc/meminfo)
JOBS=$(( MEM_GB / 2 ))
if (( JOBS > CORES )); then JOBS=$CORES; fi
if (( JOBS < 1 ));     then JOBS=1;      fi
EJOBS=1
if (( CORES >= 4 && MEM_GB >= 8 )); then EJOBS=2; fi
ok "Init: ${BOLD}${INIT}${RESET}  |  Binary packages: ${BOLD}$( ((BINHOST)) && echo yes || echo no )${RESET}  |  Build jobs: ${BOLD}${JOBS}${RESET}"

# ───────────────────────── Desktop & login manager ─────────────────────────
step "Select desktop environment(s) and login manager"

# Add or remove desktops here: key, label, and the packages each one needs.
DE_KEYS=(plasma gnome xfce cinnamon mate lxqt i3 sway hyprland niri)

# Window managers that only run on Wayland (LightDM and LXDM can't start these)
WAYLAND_ONLY=(sway hyprland niri)

declare -A DE_LABEL=(
    [plasma]="KDE Plasma"
    [gnome]="GNOME"
    [xfce]="XFCE"
    [cinnamon]="Cinnamon"
    [mate]="MATE"
    [lxqt]="LXQt"
    [i3]="i3 (tiling window manager, X11)"
    [sway]="Sway (tiling window manager, Wayland)"
    [hyprland]="Hyprland (tiling window manager, Wayland)"
    [niri]="niri (scrollable-tiling window manager, Wayland)"
)

declare -A DE_PKGS=(
    [plasma]="kde-plasma/plasma-meta kde-apps/konsole kde-apps/kate kde-apps/dolphin"
    [gnome]="gnome-base/gnome gnome-extra/gnome-tweaks"
    [xfce]="x11-base/xorg-server xfce-base/xfce4-meta"
    [cinnamon]="x11-base/xorg-server gnome-extra/cinnamon gnome-extra/nemo-fileroller x11-terms/gnome-terminal"
    [mate]="x11-base/xorg-server mate-base/mate mate-extra/mate-utils"
    [lxqt]="x11-base/xorg-server lxqt-base/lxqt-meta"
    [i3]="x11-base/xorg-server x11-apps/xinit x11-wm/i3 x11-misc/i3status x11-misc/i3lock x11-misc/dmenu x11-terms/xterm"
    [sway]="gui-wm/sway gui-apps/swaybg gui-apps/swaylock gui-apps/swayidle gui-apps/foot gui-apps/wmenu gui-apps/waybar gui-libs/xdg-desktop-portal-wlr"
    [hyprland]="gui-wm/hyprland x11-terms/kitty gui-apps/wofi gui-apps/waybar gui-libs/xdg-desktop-portal-hyprland kde-plasma/polkit-kde-agent dev-qt/qtwayland"
    [niri]="gui-wm/niri x11-terms/alacritty gui-apps/fuzzel gui-apps/waybar sys-apps/xdg-desktop-portal-gnome sys-apps/xdg-desktop-portal-gtk gnome-extra/polkit-gnome"
)

# Login managers: key order matches the menu numbers below.
DM_KEYS=(gdm sddm lightdm lxdm)

declare -A DM_LABEL=(
    [gdm]="GDM      (GNOME's login manager)"
    [sddm]="SDDM     (KDE's login manager)"
    [lightdm]="LightDM  (lightweight, works with any desktop)"
    [lxdm]="LXDM     (minimal, X11 only)"
)

declare -A DM_PKGS=(
    [gdm]="gnome-base/gdm"
    [sddm]="x11-misc/sddm"
    [lightdm]="x11-misc/lightdm x11-misc/lightdm-gtk-greeter"
    [lxdm]="lxde-base/lxdm"
)

declare -A DM_MAIN=(
    [gdm]="gnome-base/gdm"
    [sddm]="x11-misc/sddm"
    [lightdm]="x11-misc/lightdm"
    [lxdm]="lxde-base/lxdm"
)

echo ""
printf '%sDesktop environments & window managers%s\n' "$BOLD" "$RESET"
for i in "${!DE_KEYS[@]}"; do
    printf '  %s%d)%s %s\n' "$YELLOW" "$((i + 1))" "$RESET" "${DE_LABEL[${DE_KEYS[$i]}]}"
done
printf '  %s0)%s %s\n' "$YELLOW" "$RESET" "None (command-line only)"
echo ""

SELECTED_DES=()
while true; do
    ask "Choose one or more, e.g. 1 3 (or 0 for none) [1]: "
    read -r DE_INPUT
    DE_INPUT="${DE_INPUT:-1}"
    DE_INPUT="${DE_INPUT//,/ }"

    SELECTED_DES=()
    declare -A SEEN=()
    valid=true
    [[ -n "${DE_INPUT//[[:space:]]/}" ]] || valid=false

    for n in $DE_INPUT; do
        if [[ "$n" == "0" ]]; then
            # "0" is only valid on its own
            [[ "$DE_INPUT" =~ ^[[:space:]]*0[[:space:]]*$ ]] || valid=false
        elif [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n >= 1 && 10#$n <= ${#DE_KEYS[@]} )); then
            key="${DE_KEYS[$((10#$n - 1))]}"
            if [[ -z "${SEEN[$key]:-}" ]]; then
                SEEN[$key]=1
                SELECTED_DES+=("$key")
            fi
        else
            valid=false
        fi
    done
    unset SEEN

    if $valid; then break; fi
    err "Invalid selection."
done

DM="none"
DM_SERVICE=""
DE_SUMMARY="None (command-line only)"
HAS_DE=0

if (( ${#SELECTED_DES[@]} > 0 )); then
    HAS_DE=1
    names=()
    for key in "${SELECTED_DES[@]}"; do names+=("${DE_LABEL[$key]}"); done
    DE_SUMMARY="${names[0]}"
    for name in "${names[@]:1}"; do DE_SUMMARY+=", $name"; done

    DM_DEFAULT=1   # GDM is the default login manager
    NONE_NUM=$(( ${#DM_KEYS[@]} + 1 ))

    echo ""
    printf '%sLogin manager%s\n' "$BOLD" "$RESET"
    for i in "${!DM_KEYS[@]}"; do
        mark=""
        if (( i + 1 == DM_DEFAULT )); then mark=" ${GREEN}(default)${RESET}"; fi
        printf '  %s%d)%s %s%s\n' "$YELLOW" "$((i + 1))" "$RESET" "${DM_LABEL[${DM_KEYS[$i]}]}" "$mark"
    done
    printf '  %s%d)%s %s\n' "$YELLOW" "$NONE_NUM" "$RESET" "None (log in on the console and start the desktop manually)"
    echo ""

    while true; do
        ask "Enter choice [1-${NONE_NUM}] [${DM_DEFAULT}]: "
        read -r DM_CHOICE
        DM_CHOICE="${DM_CHOICE:-$DM_DEFAULT}"
        if [[ "$DM_CHOICE" =~ ^[0-9]+$ ]] && (( 10#$DM_CHOICE >= 1 && 10#$DM_CHOICE <= NONE_NUM )); then
            if (( 10#$DM_CHOICE == NONE_NUM )); then
                DM="none"
            else
                DM="${DM_KEYS[$((10#$DM_CHOICE - 1))]}"
                DM_SERVICE="$DM"
            fi
            break
        fi
        err "Invalid choice."
    done

    # Wayland-only sessions won't show up in LightDM / LXDM
    if [[ "$DM" == "lightdm" || "$DM" == "lxdm" ]]; then
        for key in "${SELECTED_DES[@]}"; do
            for wl in "${WAYLAND_ONLY[@]}"; do
                if [[ "$key" == "$wl" ]]; then
                    warn "${DE_LABEL[$key]} is Wayland-only and may not start from ${DM}. SDDM or GDM is safer."
                fi
            done
        done
    fi
fi

if [[ "$DM" == "none" ]]; then DM_SUMMARY="None"; else DM_SUMMARY="${DM_LABEL[$DM]%% *}"; fi
ok "Desktop(s): ${BOLD}${DE_SUMMARY}${RESET}  |  Login manager: ${BOLD}${DM_SUMMARY}${RESET}"

# Portage profile: one GNOME or Plasma gets its dedicated profile, anything else the generic desktop one
PROFILE="default/linux/amd64/23.0"
if (( HAS_DE )); then
    PROFILE+="/desktop"
    if (( ${#SELECTED_DES[@]} == 1 )); then
        case "${SELECTED_DES[0]}" in
            gnome)  PROFILE+="/gnome" ;;
            plasma) PROFILE+="/plasma" ;;
        esac
    fi
fi
if [[ "$INIT" == "systemd" ]]; then PROFILE+="/systemd"; fi

# ───────────────────────── Kernel, filesystem, swap & graphics ─────────────────────────
step "Kernel, filesystem, swap & graphics"

choose "Kernel" 1 KERNEL_CHOICE \
    "gentoo-kernel-bin  ${DIM}(prebuilt distribution kernel, fastest, recommended)${RESET}" \
    "gentoo-kernel      ${DIM}(distribution kernel compiled on your machine)${RESET}" \
    "gentoo-sources     ${DIM}(vanilla+patches, built with genkernel, long compile)${RESET}" \
    "zen-sources        ${DIM}(desktop-tuned Zen kernel, built with genkernel, long compile)${RESET}"
case "$KERNEL_CHOICE" in
    1) KERNEL_KIND="bin";       KERNEL_LABEL="sys-kernel/gentoo-kernel-bin" ;;
    2) KERNEL_KIND="dist";      KERNEL_LABEL="sys-kernel/gentoo-kernel" ;;
    3) KERNEL_KIND="genkernel"; KERNEL_LABEL="sys-kernel/gentoo-sources + sys-kernel/genkernel" ;;
    4) KERNEL_KIND="zen";       KERNEL_LABEL="sys-kernel/zen-sources + sys-kernel/genkernel" ;;
esac

choose "Filesystem" 1 FS_CHOICE \
    "ext4   ${DIM}(simple and rock solid)${RESET}" \
    "btrfs  ${DIM}(subvolumes + zstd compression, snapshot-ready)${RESET}"
FS="ext4"
if (( FS_CHOICE == 2 )); then FS="btrfs"; fi

# --- Swap (a swap file inside the root filesystem) ---
if (( DUAL_BOOT )); then
    SWAP_MAX=$(( ROOT_GIB - 15 ))
else
    SWAP_MAX=$(( $(blockdev --getsize64 "$DISK") / 1073741824 - 15 ))
fi
if (( SWAP_MAX > 128 )); then SWAP_MAX=128; fi
if (( SWAP_MAX < 0 ));   then SWAP_MAX=0;   fi
SWAP_DEF=$(( SWAP_MAX < 4 ? SWAP_MAX : 4 ))

echo ""
while true; do
    ask "Swap file size in GB [${SWAP_DEF}] (0 = no swap, max ${SWAP_MAX}): "
    read -r SWAP_GB
    SWAP_GB="${SWAP_GB:-$SWAP_DEF}"
    if [[ "$SWAP_GB" =~ ^[0-9]+$ ]] && (( 10#$SWAP_GB <= SWAP_MAX )); then
        SWAP_GB=$((10#$SWAP_GB))
        break
    fi
    err "Enter a whole number between 0 and ${SWAP_MAX}."
done
SWAP_FSTAB=""
if (( SWAP_GB > 0 )); then SWAP_SUMMARY="${SWAP_GB} GB swap file"; else SWAP_SUMMARY="None"; fi

# --- Graphics drivers ---
GPU_PKGS=()
VIDEO_CARDS_ARR=()
NVIDIA_PROPRIETARY=0
GPU_SUMMARY="Generic (Mesa)"
GPU_INFO=""
if command -v lspci &>/dev/null; then
    GPU_INFO=$(lspci -nn | grep -Ei 'vga|3d controller|display controller' || true)
fi

GPU_VENDORS=()
if grep -qi 'nvidia' <<<"$GPU_INFO"; then GPU_VENDORS+=(nvidia); fi
if grep -Eqi 'Advanced Micro Devices|\bAMD\b|\bATI\b|Radeon' <<<"$GPU_INFO"; then GPU_VENDORS+=(amd); fi
if grep -qi 'intel' <<<"$GPU_INFO"; then GPU_VENDORS+=(intel); fi

echo ""
printf '%sGraphics%s\n' "$BOLD" "$RESET"
if (( ${#GPU_VENDORS[@]} == 0 )); then
    info "No known GPU detected (virtual machine?). Using generic Mesa drivers."
else
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then info "Detected: ${line#*: }"; fi
    done <<<"$GPU_INFO"

    if yesno "Install drivers for the detected GPU(s)?" Y; then
        gpu_names=()
        for v in "${GPU_VENDORS[@]}"; do
            case "$v" in
                intel)
                    GPU_PKGS+=(media-libs/mesa media-libs/libva-intel-media-driver)
                    VIDEO_CARDS_ARR+=(intel)
                    gpu_names+=("Intel")
                    ;;
                amd)
                    GPU_PKGS+=(media-libs/mesa)
                    VIDEO_CARDS_ARR+=(amdgpu radeonsi)
                    gpu_names+=("AMD")
                    ;;
                nvidia)
                    choose "NVIDIA driver" 1 NV_CHOICE \
                        "nvidia-drivers  ${DIM}(proprietary userspace + open kernel modules, GTX 16xx / RTX 20xx and newer)${RESET}" \
                        "nouveau         ${DIM}(open-source Mesa driver, for older cards, slower)${RESET}"
                    if (( NV_CHOICE == 1 )); then
                        GPU_PKGS+=(x11-drivers/nvidia-drivers)
                        VIDEO_CARDS_ARR+=(nvidia)
                        NVIDIA_PROPRIETARY=1
                        gpu_names+=("NVIDIA (open modules)")
                    else
                        GPU_PKGS+=(media-libs/mesa)
                        VIDEO_CARDS_ARR+=(nouveau)
                        gpu_names+=("NVIDIA (nouveau)")
                    fi
                    ;;
            esac
        done
        GPU_SUMMARY="${gpu_names[0]}"
        for name in "${gpu_names[@]:1}"; do GPU_SUMMARY+=" + $name"; done
        if (( ${#GPU_VENDORS[@]} > 1 )); then
            info "Hybrid graphics detected: all drivers get installed. GPU switching (PRIME offload) is set up per application, see the Gentoo wiki."
        fi
    else
        GPU_SUMMARY="None (skipped)"
    fi
fi

# --- Virtual machine guest tools ---
VIRT_PKGS=()
EXTRA_SERVICES=()
VIRT=$(detect_virt)
case "$VIRT" in
    kvm)
        VIRT_PKGS=(app-emulation/qemu-guest-agent app-emulation/spice-vdagent)
        EXTRA_SERVICES=(qemu-guest-agent spice-vdagentd)
        if (( ${#VIDEO_CARDS_ARR[@]} == 0 )); then VIDEO_CARDS_ARR=(virgl); fi
        ;;
    vmware)
        VIRT_PKGS=(app-emulation/open-vm-tools)
        EXTRA_SERVICES=(vmtoolsd)
        if [[ "$INIT" == "systemd" ]]; then EXTRA_SERVICES+=(vmware-vmblock-fuse); fi
        if (( ${#VIDEO_CARDS_ARR[@]} == 0 )); then VIDEO_CARDS_ARR=(vmware); fi
        ;;
    oracle)
        VIRT_PKGS=(app-emulation/virtualbox-guest-additions)
        EXTRA_SERVICES=("virtualbox-guest-additions|vboxservice")
        if (( ${#VIDEO_CARDS_ARR[@]} == 0 )); then VIDEO_CARDS_ARR=(vmware); fi
        ;;
esac
if (( ${#VIRT_PKGS[@]} > 0 )); then info "Virtual machine detected, adding guest tools: ${VIRT_PKGS[*]}"; fi

VIDEO_CARDS="${VIDEO_CARDS_ARR[*]:-}"
ok "Kernel: ${BOLD}${KERNEL_LABEL}${RESET}  |  Filesystem: ${BOLD}${FS}${RESET}  |  Swap: ${BOLD}${SWAP_SUMMARY}${RESET}  |  Graphics: ${BOLD}${GPU_SUMMARY}${RESET}"

# ───────────────────────── Package review ─────────────────────────
step "Review packages"

CPU_VENDOR=""
case "$(grep -m1 vendor_id /proc/cpuinfo | awk '{print $3}')" in
    GenuineIntel) CPU_VENDOR="intel" ;;
    AuthenticAMD) CPU_VENDOR="amd" ;;
esac

add_pkgs sys-kernel/installkernel sys-kernel/linux-firmware sys-firmware/sof-firmware \
         sys-boot/grub sys-boot/efibootmgr sys-fs/dosfstools net-misc/networkmanager \
         app-editors/nano app-admin/sudo sys-apps/pciutils app-portage/gentoolkit
if [[ "$INIT" == "openrc" ]]; then add_pkgs app-admin/sysklogd net-misc/chrony; fi
if [[ "$FS" == "btrfs" ]]; then add_pkgs sys-fs/btrfs-progs; fi
if (( DUAL_BOOT )); then add_pkgs sys-boot/os-prober sys-fs/ntfs3g; fi

# Install the right CPU microcode automatically (AMD microcode ships inside linux-firmware)
case "$CPU_VENDOR" in
    intel) add_pkgs sys-firmware/intel-microcode; info "Intel CPU detected, adding intel-microcode" ;;
    amd)   info "AMD CPU detected, microcode comes with linux-firmware" ;;
esac

add_pkgs "${GPU_PKGS[@]}" "${VIRT_PKGS[@]}"

if (( HAS_DE )); then
    add_pkgs media-libs/mesa www-client/firefox-bin
    if [[ "$INIT" == "openrc" ]]; then add_pkgs sys-auth/elogind sys-apps/dbus; fi
    for key in "${SELECTED_DES[@]}"; do
        # shellcheck disable=SC2086
        add_pkgs ${DE_PKGS[$key]}
    done
fi

if [[ "$DM" != "none" ]]; then
    # shellcheck disable=SC2086
    add_pkgs ${DM_PKGS[$DM]}
    if [[ "$INIT" == "openrc" ]]; then add_pkgs gui-libs/display-manager-init; fi
fi

# Can't be removed in the review (the system wouldn't boot or get online)
PROTECTED=(sys-kernel/installkernel sys-kernel/linux-firmware sys-boot/grub sys-boot/efibootmgr
           sys-fs/dosfstools net-misc/networkmanager)
if [[ "$FS" == "btrfs" ]]; then PROTECTED+=(sys-fs/btrfs-progs); fi

# Packages that must be installed before (or together with) the kernel
EARLY_SET=(sys-kernel/installkernel sys-kernel/linux-firmware sys-firmware/sof-firmware sys-firmware/intel-microcode
           sys-boot/grub sys-boot/efibootmgr sys-boot/os-prober sys-fs/dosfstools sys-fs/btrfs-progs sys-fs/ntfs3g)

review_packages

# If the login manager package was removed, don't try to enable its service
if [[ -n "$DM_SERVICE" ]] && ! in_list "${DM_MAIN[$DM]}" "${PACKAGES[@]}"; then
    warn "${DM_MAIN[$DM]} was removed from the list, so no login manager will be enabled."
    DM="none"; DM_SERVICE=""; DM_SUMMARY="None"
fi

# ───────────────────────── Confirmation ─────────────────────────
if (( DUAL_BOOT )); then
    MODE_SUMMARY="Dual boot (new ${ROOT_GIB} GiB partition, reusing ${EFI_PART})"
else
    MODE_SUMMARY="Erase entire disk"
fi
BIN_SUMMARY="No (compile from source)"
if (( BINHOST )); then BIN_SUMMARY="Yes (official binhost)"; fi

echo ""
printf '%s┌──────────────── Summary ────────────────┐%s\n' "$YELLOW" "$RESET"
printf '  Disk:      %s%s%s\n' "$BOLD" "$DISK" "$RESET"
printf '  Mode:      %s\n' "$MODE_SUMMARY"
printf '  Hostname:  %s\n' "$HOSTNAME"
printf '  Timezone:  %s\n' "$TIMEZONE"
printf '  Locale:    %s\n' "$LOCALE"
printf '  Keyboard:  %s\n' "$KEYMAP"
printf '  User:      %s\n' "$USERNAME"
printf '  Init:      %s\n' "$INIT"
printf '  Profile:   %s\n' "$PROFILE"
printf '  Binaries:  %s\n' "$BIN_SUMMARY"
printf '  Kernel:    %s\n' "$KERNEL_LABEL"
printf '  Filesystem:%s %s\n' "" "$FS"
printf '  Swap:      %s\n' "$SWAP_SUMMARY"
printf '  Graphics:  %s\n' "$GPU_SUMMARY"
printf '  Desktop:   %s\n' "$DE_SUMMARY"
printf '  Login mgr: %s\n' "$DM_SUMMARY"
printf '  Packages:  %d\n' "${#PACKAGES[@]}"
printf '%s└─────────────────────────────────────────┘%s\n' "$YELLOW" "$RESET"
echo ""

if (( DUAL_BOOT )); then
    printf '%sNOTE:%s A new partition will be created in free space on %s%s%s. Existing partitions are kept, but back up anything important first.\n' \
        "$YELLOW" "$RESET" "$BOLD" "$DISK" "$RESET"
    ask "Type 'yes' to continue: "
    read -r CONFIRM
    [[ "$CONFIRM" == "yes" ]] || die "Aborting."
else
    printf '%sWARNING:%s ALL DATA on %s%s%s will be %sERASED%s.\n' "$RED" "$RESET" "$BOLD" "$DISK" "$RESET" "$RED" "$RESET"
    ask "Type the disk name (${DISK}) to confirm: "
    read -r CONFIRM
    [[ "$CONFIRM" == "$DISK" ]] || die "Confirmation did not match. Aborting."
fi

# ───────────────────────── Partitioning ─────────────────────────
step "Partitioning $DISK"

swapoff -a || true
umount -R /mnt 2>/dev/null || true

if (( DUAL_BOOT )); then
    before=$(lsblk -nrpo NAME "$DISK" | sort)
    sgdisk -n "0:0:${ROOT_END}" -t 0:8300 -c 0:"GENTOO" "$DISK" >/dev/null
    partprobe "$DISK"
    udevadm settle
    ROOT_PART=$(comm -13 <(printf '%s\n' "$before") <(lsblk -nrpo NAME "$DISK" | sort))
    [[ -b "$ROOT_PART" ]] || die "Couldn't find the newly created root partition."
    ok "Created ${ROOT_GIB} GiB root partition ($ROOT_PART), reusing $EFI_PART for GRUB"
else
    sgdisk --zap-all "$DISK" >/dev/null
    sgdisk -n 1:0:+512M -t 1:ef00 -c 1:"EFI"  "$DISK" >/dev/null
    sgdisk -n 2:0:0     -t 2:8300 -c 2:"ROOT" "$DISK" >/dev/null
    partprobe "$DISK"
    udevadm settle
    ok "Created EFI (512M) and ROOT partitions"
fi

step "Formatting & mounting"

if (( ! DUAL_BOOT )); then
    mkfs.fat -F32 "$EFI_PART" >/dev/null
fi

if [[ "$FS" == "btrfs" ]]; then
    mkfs.btrfs -f -q -L GENTOO "$ROOT_PART"
    mount "$ROOT_PART" /mnt
    SUBVOLS=(@ @home @log @cache @snapshots)
    if (( SWAP_GB > 0 )); then SUBVOLS+=(@swap); fi
    for sv in "${SUBVOLS[@]}"; do
        btrfs subvolume create "/mnt/$sv" >/dev/null
    done
    umount /mnt

    BTRFS_OPTS="noatime,compress=zstd"
    mount -o "${BTRFS_OPTS},subvol=@" "$ROOT_PART" /mnt
    mkdir -p /mnt/home /mnt/var/log /mnt/var/cache /mnt/.snapshots
    mount -o "${BTRFS_OPTS},subvol=@home"      "$ROOT_PART" /mnt/home
    mount -o "${BTRFS_OPTS},subvol=@log"       "$ROOT_PART" /mnt/var/log
    mount -o "${BTRFS_OPTS},subvol=@cache"     "$ROOT_PART" /mnt/var/cache
    mount -o "${BTRFS_OPTS},subvol=@snapshots" "$ROOT_PART" /mnt/.snapshots
    if (( SWAP_GB > 0 )); then
        # Swap files on btrfs must not be compressed or copy-on-write, so they get their own subvolume
        mkdir -p /mnt/swap
        mount -o "noatime,subvol=@swap" "$ROOT_PART" /mnt/swap
    fi
else
    mkfs.ext4 -F -q -L GENTOO "$ROOT_PART"
    mount "$ROOT_PART" /mnt
fi

mkdir -p /mnt/boot/efi
mount "$EFI_PART" /mnt/boot/efi
ok "Mounted $ROOT_PART ($FS) on /mnt and $EFI_PART on /mnt/boot/efi"

if (( SWAP_GB > 0 )); then
    info "Creating ${SWAP_GB} GB swap file..."
    if [[ "$FS" == "btrfs" ]]; then
        btrfs filesystem mkswapfile --size "${SWAP_GB}g" /mnt/swap/swapfile >/dev/null
        SWAP_FSTAB='/swap/swapfile none swap defaults 0 0'
    else
        fallocate -l "${SWAP_GB}G" /mnt/swapfile
        chmod 600 /mnt/swapfile
        mkswap /mnt/swapfile >/dev/null
        SWAP_FSTAB='/swapfile none swap defaults 0 0'
    fi
    ok "Swap file ready (${SWAP_GB} GB)"
fi

# ───────────────────────── Stage3 ─────────────────────────
step "Downloading & unpacking the Gentoo stage3"

AUTOBUILDS="https://distfiles.gentoo.org/releases/amd64/autobuilds"
LATEST_TXT=$(fetch_text "${AUTOBUILDS}/latest-stage3-amd64-${INIT}.txt") \
    || die "Couldn't fetch the stage3 index (check your connection and clock)."
STAGE_PATH=$(awk '$1 ~ /\.tar\.xz$/ {print $1; exit}' <<<"$LATEST_TXT")
[[ -n "$STAGE_PATH" ]] || die "Couldn't find a stage3 tarball in the index."
info "Latest stage3: ${BOLD}${STAGE_PATH##*/}${RESET}"

fetch "${AUTOBUILDS}/${STAGE_PATH}"     /mnt/stage3.tar.xz
fetch "${AUTOBUILDS}/${STAGE_PATH}.asc" /mnt/stage3.tar.xz.asc

verify_stage3() {
    local keyfile=/usr/share/openpgp-keys/gentoo-release.asc gh
    if ! command -v gpg &>/dev/null || [[ ! -f "$keyfile" ]]; then
        warn "gpg or the Gentoo release key isn't available, skipping the signature check."
        return 0
    fi
    gh=$(mktemp -d); chmod 700 "$gh"
    GNUPGHOME="$gh" gpg --quiet --import "$keyfile" 2>/dev/null || true
    if GNUPGHOME="$gh" gpg --quiet --verify /mnt/stage3.tar.xz.asc /mnt/stage3.tar.xz 2>/dev/null; then
        rm -rf "$gh"
        ok "Stage3 signature is valid"
    else
        rm -rf "$gh"
        die "Stage3 signature check FAILED. Refusing to continue."
    fi
}
verify_stage3

info "Unpacking (this takes a minute)..."
tar xpf /mnt/stage3.tar.xz -C /mnt --xattrs-include='*.*' --numeric-owner
rm -f /mnt/stage3.tar.xz /mnt/stage3.tar.xz.asc
ok "Stage3 unpacked"

# fstab (by UUID; btrfs mounts by subvolume name so snapshots/rollbacks don't break it)
write_fstab() {
    local ruuid euuid o
    ruuid=$(blkid -s UUID -o value "$ROOT_PART")
    euuid=$(blkid -s UUID -o value "$EFI_PART")
    {
        echo "# /etc/fstab: generated by the installer"
        if [[ "$FS" == "btrfs" ]]; then
            o="noatime,compress=zstd"
            printf 'UUID=%s /           btrfs %s,subvol=@ 0 0\n'          "$ruuid" "$o"
            printf 'UUID=%s /home       btrfs %s,subvol=@home 0 0\n'      "$ruuid" "$o"
            printf 'UUID=%s /var/log    btrfs %s,subvol=@log 0 0\n'       "$ruuid" "$o"
            printf 'UUID=%s /var/cache  btrfs %s,subvol=@cache 0 0\n'     "$ruuid" "$o"
            printf 'UUID=%s /.snapshots btrfs %s,subvol=@snapshots 0 0\n' "$ruuid" "$o"
            if (( SWAP_GB > 0 )); then
                printf 'UUID=%s /swap       btrfs noatime,subvol=@swap 0 0\n' "$ruuid"
            fi
        else
            printf 'UUID=%s /           ext4  defaults,noatime 0 1\n' "$ruuid"
        fi
        printf 'UUID=%s /boot/efi   vfat  umask=0077 0 2\n' "$euuid"
        if [[ -n "$SWAP_FSTAB" ]]; then echo "$SWAP_FSTAB"; fi
    } > /mnt/etc/fstab
}
write_fstab

# DNS + chroot mounts
cp --dereference /etc/resolv.conf /mnt/etc/
mount --types proc /proc /mnt/proc
mount --rbind /sys /mnt/sys;  mount --make-rslave /mnt/sys
mount --rbind /dev /mnt/dev;  mount --make-rslave /mnt/dev
mount --bind  /run /mnt/run;  mount --make-slave  /mnt/run
ok "fstab written and chroot mounts ready"

# ───────────────────────── Hand off to the chroot ─────────────────────────
# Package lists: early (before the kernel) and late (after it)
: > /mnt/root/pkgs-early.txt
: > /mnt/root/pkgs-late.txt
for p in "${PACKAGES[@]}"; do
    if in_list "$p" "${EARLY_SET[@]}"; then
        echo "$p" >> /mnt/root/pkgs-early.txt
    else
        echo "$p" >> /mnt/root/pkgs-late.txt
    fi
done

EXTRA_SERVICES_STR="${EXTRA_SERVICES[*]:-}"
ENV_VARS=(TIMEZONE LOCALE HOSTNAME USERNAME KEYMAP INIT FS DM DM_SERVICE KERNEL_KIND PROFILE VIDEO_CARDS
          BINHOST MARCH_NATIVE DUAL_BOOT NVIDIA_PROPRIETARY EXTRA_SERVICES_STR JOBS EJOBS CPU_VENDOR HAS_DE
          RED GREEN YELLOW BLUE CYAN BOLD DIM RESET)
{
    for v in "${ENV_VARS[@]}"; do
        printf '%s=%q\n' "$v" "${!v}"
    done
} > /mnt/root/installer.env
chmod 600 /mnt/root/installer.env

# Config script is quoted so nothing (especially passwords) gets expanded into it.
cat > /mnt/root/chroot-setup.sh <<'CHROOT'
#!/usr/bin/env bash
set -eo pipefail

source /root/installer.env
set +e
source /etc/profile
set -e

info() { printf '%s::%s %s\n' "$BLUE" "$RESET" "$*"; }
ok()   { printf '%s✔%s  %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s!%s  %s\n' "$YELLOW" "$RESET" "$*"; }
die()  { printf '%s✘%s  %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

# --autounmask-continue lets Portage apply the keyword/USE changes a package needs (e.g. newer WMs)
EMERGE=(emerge --quiet-build --autounmask-continue)

# ── Portage: config, sync, profile, @world ──
phase_portage() {
    mkdir -p /etc/portage/package.use /etc/portage/package.accept_keywords /etc/portage/package.license /etc/portage/repos.conf
    if [[ ! -e /etc/portage/repos.conf/gentoo.conf && -f /usr/share/portage/config/repos.conf ]]; then
        cp /usr/share/portage/config/repos.conf /etc/portage/repos.conf/gentoo.conf
    fi

    if [[ "$MARCH_NATIVE" == 1 ]]; then
        sed -i -E 's/^(COMMON_FLAGS="[^"]*)"/\1 -march=native"/' /etc/portage/make.conf
    fi

    local eopts="--jobs=${EJOBS}"
    {
        echo ""
        echo "# ── Added by the installer ──"
        echo "MAKEOPTS=\"-j${JOBS}\""
        echo 'ACCEPT_LICENSE="*"'
        echo 'GRUB_PLATFORMS="efi-64"'
        if [[ -n "$VIDEO_CARDS" ]]; then echo "VIDEO_CARDS=\"${VIDEO_CARDS}\""; fi
    } >> /etc/portage/make.conf

    if [[ "$BINHOST" == 1 ]]; then
        mkdir -p /etc/portage/binrepos.conf
        if ! compgen -G '/etc/portage/binrepos.conf/*.conf' >/dev/null; then
            printf '[gentoobinhost]\npriority = 1\nsync-uri = https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/\n' \
                > /etc/portage/binrepos.conf/gentoobinhost.conf
        fi
        printf 'FEATURES="${FEATURES} getbinpkg binpkg-request-signature"\n' >> /etc/portage/make.conf
        eopts+=" --getbinpkg"
        if ! getuto &>/dev/null; then
            warn "Couldn't set up the binary package keyring, falling back to compiling from source."
            sed -i '/getbinpkg binpkg-request-signature/d' /etc/portage/make.conf
            eopts="--jobs=${EJOBS}"
            BINHOST=0
        fi
    fi
    printf 'EMERGE_DEFAULT_OPTS="%s"\n' "$eopts" >> /etc/portage/make.conf

    {
        if [[ "$KERNEL_KIND" == "bin" || "$KERNEL_KIND" == "dist" ]]; then
            echo "sys-kernel/installkernel grub dracut"
            echo "sys-kernel/gentoo-kernel symlink"
            echo "sys-kernel/gentoo-kernel-bin symlink"
        else
            echo "sys-kernel/installkernel grub"
        fi
        echo "net-misc/networkmanager wifi"
        echo "net-wireless/wpa_supplicant dbus"
        if [[ "$NVIDIA_PROPRIETARY" == 1 ]]; then echo "x11-drivers/nvidia-drivers kernel-open"; fi
    } > /etc/portage/package.use/installer

    info "Syncing the Portage tree..."
    emerge-webrsync

    # Drop anything that doesn't exist in the Gentoo repository
    local repo p f
    repo=$(portageq get_repo_path / gentoo)
    for f in /root/pkgs-early.txt /root/pkgs-late.txt; do
        local keep=()
        while read -r p; do
            [[ -z "$p" ]] && continue
            if [[ -d "$repo/$p" ]]; then
                keep+=("$p")
            else
                warn "$p isn't in the Gentoo repository, skipping it."
            fi
        done < "$f"
        : > "$f"
        for p in "${keep[@]}"; do echo "$p" >> "$f"; done
    done

    info "Selecting profile ${PROFILE}..."
    eselect profile set "$PROFILE" || die "Couldn't select profile $PROFILE."

    if [[ "$BINHOST" != 1 ]]; then
        info "Detecting CPU flags..."
        "${EMERGE[@]}" --oneshot app-portage/cpuid2cpuflags
        echo "*/* $(cpuid2cpuflags)" > /etc/portage/package.use/00cpu-flags
    fi

    info "Updating @world for the new profile (this can take a while)..."
    "${EMERGE[@]}" --update --deep --newuse @world
    ok "Portage configured"
}

# ── Firmware, bootloader pieces, kernel ──
phase_kernel() {
    local early=() src gk=()
    mapfile -t early < /root/pkgs-early.txt
    if (( ${#early[@]} > 0 )); then
        info "Installing firmware, bootloader and filesystem tools..."
        "${EMERGE[@]}" --noreplace "${early[@]}"
    fi

    case "$KERNEL_KIND" in
        bin)
            info "Installing the prebuilt distribution kernel..."
            "${EMERGE[@]}" sys-kernel/gentoo-kernel-bin
            ;;
        dist)
            info "Building the distribution kernel (this takes a while)..."
            "${EMERGE[@]}" sys-kernel/gentoo-kernel
            ;;
        genkernel|zen)
            src="sys-kernel/gentoo-sources"
            if [[ "$KERNEL_KIND" == "zen" ]]; then src="sys-kernel/zen-sources"; fi
            info "Installing ${src} and genkernel..."
            "${EMERGE[@]}" "$src" sys-kernel/genkernel
            eselect kernel set 1
            gk=(--makeopts="-j${JOBS}")
            if [[ "$FS" == "btrfs" ]]; then gk+=(--btrfs); fi
            case "$CPU_VENDOR" in
                intel) gk+=(--microcode=intel) ;;
                amd)   gk+=(--microcode=amd) ;;
            esac
            info "Building the kernel and initramfs with genkernel (this takes a long while)..."
            genkernel "${gk[@]}" all
            ;;
    esac

    # Modules for NVIDIA etc. build against /usr/src/linux
    if [[ ! -e /usr/src/linux ]] && compgen -G '/usr/src/linux-*' >/dev/null; then
        eselect kernel set 1 || true
    fi

    if ! compgen -G '/boot/vmlinuz-*' >/dev/null && ! compgen -G '/boot/kernel-*' >/dev/null; then
        die "No kernel image found in /boot after the kernel install."
    fi
    ok "Kernel installed"
}

# ── Everything else ──
phase_packages() {
    local late=()
    mapfile -t late < /root/pkgs-late.txt
    if (( ${#late[@]} > 0 )); then
        info "Installing ${#late[@]} packages..."
        "${EMERGE[@]}" --noreplace "${late[@]}"
    fi
    # Merge any config updates Portage staged (nothing of ours is customised yet)
    etc-update --automode -5 &>/dev/null || true
    ok "Packages installed"
}

enable_svc() {  # name or name|alternative
    local spec="$1" alt
    local -a alts
    IFS='|' read -ra alts <<<"$spec"
    for alt in "${alts[@]}"; do
        if [[ "$INIT" == "systemd" ]]; then
            if systemctl enable "$alt" &>/dev/null; then ok "Enabled $alt"; return 0; fi
        else
            if [[ -e "/etc/init.d/$alt" ]] && rc-update add "$alt" default &>/dev/null; then ok "Enabled $alt"; return 0; fi
        fi
    done
    warn "Couldn't enable $spec"
    return 0
}

# ── Locale, users, services ──
phase_system() {
    [[ -f "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Timezone '$TIMEZONE' doesn't exist. Re-run the installer with a valid one (e.g. America/Toronto)."
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    if [[ "$INIT" == "openrc" ]]; then echo "$TIMEZONE" > /etc/timezone; fi

    printf '%s UTF-8\n' en_US.UTF-8 "$LOCALE" | sort -u >> /etc/locale.gen
    locale-gen
    if [[ "$INIT" == "openrc" ]]; then
        mkdir -p /etc/env.d
        printf 'LANG="%s"\nLC_COLLATE="C.UTF-8"\n' "$LOCALE" > /etc/env.d/02locale
    else
        printf 'LANG=%s\n' "$LOCALE" > /etc/locale.conf
    fi
    env-update

    # Console keymap
    if [[ "$INIT" == "openrc" ]]; then
        if grep -q '^keymap=' /etc/conf.d/keymaps 2>/dev/null; then
            sed -i "s/^keymap=.*/keymap=\"$KEYMAP\"/" /etc/conf.d/keymaps
        else
            echo "keymap=\"$KEYMAP\"" >> /etc/conf.d/keymaps
        fi
    else
        echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf
    fi

    # Hostname
    if [[ "$INIT" == "openrc" ]]; then
        echo "hostname=\"$HOSTNAME\"" > /etc/conf.d/hostname
    else
        echo "$HOSTNAME" > /etc/hostname
    fi
    printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s\n' "$HOSTNAME" > /etc/hosts

    if [[ "$INIT" == "systemd" ]]; then
        systemd-machine-id-setup || true
        systemctl preset-all --preset-mode=enable-only &>/dev/null || true
    fi

    # User
    local g groups=()
    for g in wheel users audio video usb input plugdev; do
        if getent group "$g" >/dev/null; then groups+=("$g"); fi
    done
    useradd -m -G "$(IFS=,; echo "${groups[*]}")" -s /bin/bash "$USERNAME"
    mkdir -p /etc/sudoers.d
    echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/wheel
    chmod 440 /etc/sudoers.d/wheel

    if [[ "$NVIDIA_PROPRIETARY" == 1 ]]; then
        mkdir -p /etc/modprobe.d
        echo "options nvidia-drm modeset=1" > /etc/modprobe.d/nvidia-drm.conf
    fi

    # Services
    enable_svc NetworkManager
    if [[ "$INIT" == "openrc" ]]; then
        enable_svc sysklogd
        enable_svc chronyd
        if [[ "$HAS_DE" == 1 ]]; then
            if [[ -e /etc/init.d/elogind ]]; then rc-update add elogind boot &>/dev/null && ok "Enabled elogind"; fi
            enable_svc dbus
        fi
        if [[ -n "$DM_SERVICE" ]]; then
            if [[ -e /etc/init.d/display-manager ]]; then
                echo "DISPLAYMANAGER=\"$DM_SERVICE\"" > /etc/conf.d/display-manager
                rc-update add display-manager default &>/dev/null && ok "Enabled display-manager ($DM_SERVICE)"
            else
                warn "display-manager init script not found, no login manager enabled."
            fi
        fi
    else
        enable_svc systemd-timesyncd
        if [[ -n "$DM_SERVICE" ]]; then enable_svc "$DM_SERVICE"; fi
    fi
    local svc
    for svc in $EXTRA_SERVICES_STR; do
        enable_svc "$svc"
    done
    ok "Locale, timezone, keyboard, user and services configured"
}

# ── GRUB ──
phase_boot() {
    if [[ "$DUAL_BOOT" == 1 ]]; then
        # No --removable here: that would overwrite the fallback boot file the other OS may rely on
        grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Gentoo

        if [[ -x /usr/bin/os-prober ]]; then
            if grep -q '^#\?GRUB_DISABLE_OS_PROBER' /etc/default/grub 2>/dev/null; then
                sed -i 's/^#\?GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub
            else
                echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
            fi
        else
            warn "os-prober isn't installed, so other operating systems won't be added to the GRUB menu."
        fi
    else
        grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Gentoo --removable
    fi

    grub-mkconfig -o /boot/grub/grub.cfg

    if [[ "$DUAL_BOOT" == 1 ]] && ! grep -qi 'windows' /boot/grub/grub.cfg; then
        warn "No Windows entry was detected. After booting into Gentoo, run: sudo grub-mkconfig -o /boot/grub/grub.cfg"
    fi
    ok "GRUB installed"
}

case "${1:-}" in
    portage)  phase_portage ;;
    kernel)   phase_kernel ;;
    packages) phase_packages ;;
    system)   phase_system ;;
    boot)     phase_boot ;;
    *)        die "Unknown phase: ${1:-}" ;;
esac
CHROOT

run_chroot() { chroot /mnt /bin/bash /root/chroot-setup.sh "$1"; }

step "Configuring Portage (sync, profile, @world)"
run_chroot portage

step "Installing firmware & kernel"
run_chroot kernel

step "Installing packages"
run_chroot packages

step "Configuring system"

# Same keyboard layout for X11/Wayland desktops when one exists
case "$KEYMAP" in
    uk)       XKB_LAYOUT="gb"; XKB_VARIANT="" ;;
    cf)       XKB_LAYOUT="ca"; XKB_VARIANT="fr" ;;
    dvorak)   XKB_LAYOUT="us"; XKB_VARIANT="dvorak" ;;
    colemak)  XKB_LAYOUT="us"; XKB_VARIANT="colemak" ;;
    *)        XKB_LAYOUT="${KEYMAP%%[-_.]*}"; XKB_VARIANT="" ;;
esac
if [[ -f "/mnt/usr/share/X11/xkb/symbols/$XKB_LAYOUT" ]]; then
    mkdir -p /mnt/etc/X11/xorg.conf.d
    {
        echo 'Section "InputClass"'
        echo '    Identifier "system-keyboard"'
        echo '    MatchIsKeyboard "on"'
        echo "    Option \"XkbLayout\" \"$XKB_LAYOUT\""
        if [[ -n "$XKB_VARIANT" ]]; then echo "    Option \"XkbVariant\" \"$XKB_VARIANT\""; fi
        echo 'EndSection'
    } > /mnt/etc/X11/xorg.conf.d/00-keyboard.conf
fi

run_chroot system

# Passwords go in over stdin, never on a command line or in a file
printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$USERNAME" "$USER_PASS" | chroot /mnt /usr/sbin/chpasswd
ok "Passwords set"

step "Installing bootloader"
run_chroot boot

# ───────────────────────── Done ─────────────────────────
rm -f /mnt/root/chroot-setup.sh /mnt/root/installer.env /mnt/root/pkgs-early.txt /mnt/root/pkgs-late.txt
unset USER_PASS ROOT_PASS

echo ""
printf '%s╔════════════════════════════════════╗%s\n' "$GREEN" "$RESET"
printf '%s║   Installation complete!  🎉       ║%s\n' "$GREEN" "$RESET"
printf '%s╚════════════════════════════════════╝%s\n' "$GREEN" "$RESET"
echo ""

ask "Unmount /mnt and reboot now? [y/N]: "
read -r REBOOT_NOW
if [[ "$REBOOT_NOW" =~ ^[Yy]$ ]]; then
    info "Unmounting and rebooting..."
    umount -R /mnt 2>/dev/null || umount -Rl /mnt
    reboot
else
    info "Not rebooting. Run ${BOLD}umount -R /mnt && reboot${RESET} when ready."
fi
