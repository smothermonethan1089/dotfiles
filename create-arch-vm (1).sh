#!/usr/bin/env bash
#
# create-arch-vm.sh (Proxmox VE edition)
#   Unattended Arch Linux VM with roosta's old i3-era dotfiles installed. Run as root on the Proxmox host.
#   (INSTALL_DOTS=0 gives plain Arch with the dots only staged in ~/etc)
#
#   1. downloads + checksum-verifies the latest official Arch ISO into Proxmox
#   2. creates a normal Proxmox VM (shows up in the web UI)
#   3. installs Arch, then packages + AUR + stow-links his configs (i3, polybar, rofi, zsh, ls++...)
#   4. STAGES roosta's old (pre-Hyprland, 2023) dotfiles in the user's home
#      so you can install them by hand later:
#         ~/etc/   roosta/etc of his i3 / polybar / neofetch era
#         ~/Pictures/roosta/   screenshots from your zip
#         ~/INSTALL-DOTS.txt   hand-install notes
#
# Usage:  bash ./create-arch-vm.sh [--force] [pics.zip]
#   (run it with bash; do NOT paste it into the shell or source it)
#
# Overrides, e.g.:  VM_RAM=8192 VM_STORAGE=local-zfs BRIDGE=vmbr1 bash ./create-arch-vm.sh
#   DOTS_REF=<commit|tag>   roosta commit to check out (default: 96f002a0aeb5, from roosta/etc)
#   DOTS_BEFORE=2024-01-01  fallback: newest commit before this date
#   GITHUB_TOKEN=ghp_...    optional: avoids GitHub's 60/hour anonymous API limit

# If this file was sourced (". ./create-arch-vm.sh"), any error would exit
# and close your terminal ("logout"). Run it as its own process instead.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
    bash "${BASH_SOURCE[0]}" "$@"
    return $? 2>/dev/null || exit $?
fi

set -Eeuo pipefail

# ----------------------------- settings ------------------------------------
VM_NAME="${VM_NAME:-archvm}"
VM_DISK_GB="${VM_DISK_GB:-100}"           # thin/sparse on lvm-thin, zfs, qcow2
VM_STORAGE="${VM_STORAGE:-}"              # empty = auto (local-lvm, local-zfs, local...)
ISO_STORAGE="${ISO_STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"                 # needs DHCP on this network

VM_USER="${VM_USER:-ethan}"
VM_PASSWORD="${VM_PASSWORD:-1234}"
VM_HOSTNAME="${VM_HOSTNAME:-$VM_NAME}"
VM_TIMEZONE="${VM_TIMEZONE:-}"            # empty = copy the host's timezone

DOTS_REPOS="${DOTS_REPOS:-https://github.com/roosta/etc.git https://github.com/roosta/dotfiles.git}"
DOTS_REF="${DOTS_REF:-96f002a0aeb5d622a046554e98ef32386c0bab40}"   # pinned roosta/etc commit (git fallback only)
INSTALL_DOTS="${INSTALL_DOTS:-1}"           # 1 = install his configs automatically
MY_ZIP_URL="${MY_ZIP_URL:-https://github.com/smothermonethan1089/dotfiles/raw/main/etc-main.zip}"
DOTS_BEFORE="${DOTS_BEFORE:-2024-01-01}"

ISO_MIRROR="${ISO_MIRROR:-https://geo.mirror.pkgbuild.com/iso/latest}"
# ---------------------------------------------------------------------------

FORCE=0 PICS_ZIP="" ETC_ZIP=""
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        -*) echo "unknown option: $arg" >&2; exit 2 ;;
        *etc*.zip) ETC_ZIP="$arg" ;;
        *) PICS_ZIP="$arg" ;;
    esac
done

c_blue=$'\e[1;34m' c_red=$'\e[1;31m' c_yel=$'\e[1;33m' c_grn=$'\e[1;32m' c_off=$'\e[0m'
msg()  { printf '%s==>%s %s\n' "$c_blue" "$c_off" "$*"; }
warn() { printf '%s==> WARNING:%s %s\n' "$c_yel" "$c_off" "$*" >&2; }
die()  { printf '%s==> ERROR:%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------------------------------------ host checks
[[ $EUID -eq 0 ]] || die "run this as root on the Proxmox host"
need qm && need pvesm && need pvesh || die "this version is for a Proxmox VE host (qm/pvesm not found)"
[[ -r /dev/kvm ]] || die "/dev/kvm missing: enable VT-x/AMD-V virtualization in the server's BIOS"

pkgs=()
need bsdtar  || pkgs+=(libarchive-tools)
need python3 || pkgs+=(python3)
need curl    || pkgs+=(curl)
if [[ ${#pkgs[@]} -gt 0 ]]; then
    msg "Installing host packages: ${pkgs[*]}"
    apt-get update -qq || warn "apt-get update had errors (enterprise repo without subscription?) — continuing"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" \
        || die "could not install ${pkgs[*]} (check your Proxmox apt repositories)"
fi

# --------------------------------------------------------- sizes, storage
if [[ -z ${VM_RAM:-} ]]; then
    host_mb=$(( $(awk '/^MemTotal/{print $2}' /proc/meminfo) / 1024 ))
    VM_RAM=$(( host_mb / 2 )); (( VM_RAM > 8192 )) && VM_RAM=8192; (( VM_RAM < 4096 )) && VM_RAM=4096
fi
if [[ -z ${VM_CPUS:-} ]]; then
    n=$(nproc); VM_CPUS=$(( n > 1 ? n - 1 : 1 )); (( VM_CPUS > 6 )) && VM_CPUS=6
fi

if [[ -z $VM_STORAGE ]]; then
    avail_st="$(pvesm status --content images 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')"
    for s in local-lvm local-zfs $avail_st; do
        grep -qx "$s" <<<"$avail_st" && { VM_STORAGE="$s"; break; }
    done
    [[ -n $VM_STORAGE ]] || die "no active storage for VM disks found (set VM_STORAGE=...)"
fi
pvesm status --content iso 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$ISO_STORAGE" \
    || die "storage '$ISO_STORAGE' can't hold ISOs (set ISO_STORAGE=... to one that can)"

ip -4 -o addr show dev "$BRIDGE" >/dev/null 2>&1 || die "bridge $BRIDGE not found (set BRIDGE=...)"
HOST_IP="$(ip -4 -o addr show dev "$BRIDGE" | awk '{print $4}' | cut -d/ -f1 | head -1)"
[[ -n $HOST_IP ]] || die "bridge $BRIDGE has no IPv4 address; the installer VM needs to reach this host"

FINAL_VGA="std"

# ---------------------------------------------------- roosta etc zip
if [[ -z $ETC_ZIP ]]; then
    for f in "$(dirname "$0")/etc-main.zip" "$PWD/etc-main.zip"; do [[ -f $f ]] && { ETC_ZIP="$f"; break; }; done
fi
[[ -z $ETC_ZIP || -f $ETC_ZIP ]] || die "zip not found: $ETC_ZIP"
[[ -n $ETC_ZIP ]] || warn "no etc-main.zip next to the script: the VM will download it from your GitHub repo"

# ---------------------------------------------------- screenshots zip
if [[ -z $PICS_ZIP ]]; then
    shopt -s nullglob
    candidates=("$(dirname "$0")"/drive-download*.zip "$PWD"/drive-download*.zip)
    shopt -u nullglob
    [[ ${#candidates[@]} -gt 0 ]] && PICS_ZIP="${candidates[0]}"
fi
[[ -z $PICS_ZIP || -f $PICS_ZIP ]] || die "zip not found: $PICS_ZIP"
if [[ -z $PICS_ZIP ]]; then
    PICS_URL="${PICS_URL:-https://github.com/smothermonethan1089/dotfiles/raw/main/pics.zip}"
    if curl -fsSL --retry 2 "$PICS_URL" -o /tmp/archvm-pics.zip 2>/dev/null && [[ -s /tmp/archvm-pics.zip ]]; then PICS_ZIP=/tmp/archvm-pics.zip
    else warn "no screenshots zip found (next to the script or at $PICS_URL) - continuing without pictures"; fi
fi

# ------------------------------------------------------- existing VM?
existing="$(qm list 2>/dev/null | awk -v n="$VM_NAME" '$2==n{print $1}' | head -1)"
if [[ -n $existing ]]; then
    if [[ $FORCE -eq 1 ]]; then
        :
    elif ! qm config "$existing" | grep -q 'archvm-complete'; then
        msg "Found an unfinished '$VM_NAME' (VM $existing) from an earlier attempt — replacing it"
    elif [[ -t 0 ]]; then
        printf '%s==>%s A finished VM "%s" (ID %s) already exists.\n' "$c_yel" "$c_off" "$VM_NAME" "$existing"
        read -r -p "    Destroy it and build a new one? [y/N] " ans
        [[ $ans == [yY]* ]] || { msg "Kept VM $existing. Open it in the Proxmox web UI -> Console."; exit 0; }
    else
        die "VM '$VM_NAME' (ID $existing) already exists (add --force to rebuild it)"
    fi
    msg "Destroying VM $existing"
    qm stop "$existing" --skiplock 1 >/dev/null 2>&1 || true
    qm destroy "$existing" --purge 1 --skiplock 1
fi
[[ -d /root/vms/archvm ]] && warn "leftover from the earlier non-Proxmox script: /root/vms/archvm (safe to delete: rm -rf /root/vms/archvm)"

VMID="$(pvesh get /cluster/nextid)"
WORK="$(mktemp -d /tmp/arch-vm.XXXXXX)"
BOOTDIR="/var/lib/vz/archvm-installer-$VMID"
HTTP_PID="" TAIL_PID=""
cleanup() {
    [[ -n $TAIL_PID ]] && kill "$TAIL_PID" 2>/dev/null
    [[ -n $HTTP_PID ]] && kill "$HTTP_PID" 2>/dev/null
    rm -rf "$WORK" "$BOOTDIR"
}
trap cleanup EXIT

# ------------------------------------------------------------ ISO download
ISO_FILE="archlinux-x86_64.iso"
ISO="$(pvesm path "$ISO_STORAGE:iso/$ISO_FILE")"
mkdir -p "$(dirname "$ISO")"

msg "Checking latest Arch ISO at $ISO_MIRROR"
curl -fsSL --retry 3 "$ISO_MIRROR/sha256sums.txt" -o "$WORK/sha256sums.txt" \
    || die "could not reach $ISO_MIRROR (set ISO_MIRROR to another mirror's /iso/latest)"
ISO_NAME="archlinux-x86_64.iso"
ISO_SUM="$(awk -v f="$ISO_NAME" '$2==f || $2=="*"f {print $1}' "$WORK/sha256sums.txt")"
if [[ -z $ISO_SUM ]]; then
    ISO_NAME="$(awk '$2 ~ /^archlinux-[0-9.]+-x86_64\.iso$/ {print $2; exit}' "$WORK/sha256sums.txt")"
    ISO_SUM="$(awk -v f="$ISO_NAME" '$2==f {print $1}' "$WORK/sha256sums.txt")"
fi
[[ -n $ISO_SUM ]] || die "could not find the ISO checksum in sha256sums.txt"

if [[ -f $ISO && $(sha256sum "$ISO" | awk '{print $1}') == "$ISO_SUM" ]]; then
    msg "Using existing ISO ($ISO)"
else
    for attempt in 1 2; do
        msg "Downloading $ISO_NAME -> $ISO (attempt $attempt)"
        curl -fL --retry 5 -C - --progress-bar "$ISO_MIRROR/$ISO_NAME" -o "$ISO.part" || true
        if [[ -f $ISO.part && $(sha256sum "$ISO.part" | awk '{print $1}') == "$ISO_SUM" ]]; then
            mv -f "$ISO.part" "$ISO"; break
        fi
        warn "checksum mismatch, discarding partial download"
        rm -f "$ISO.part"
        [[ $attempt -eq 2 ]] && die "ISO download failed checksum twice"
    done
    msg "ISO verified (sha256 OK)"
fi

# ------------------------------------------- extract kernel + boot options
msg "Extracting installer kernel from ISO"
mkdir -p "$WORK/iso" "$BOOTDIR"
for p in arch/boot/x86_64/vmlinuz-linux arch/boot/x86_64/initramfs-linux.img \
         loader/entries/01-archiso-x86_64-linux.conf boot/syslinux/archiso_sys-linux.cfg; do
    bsdtar -xf "$ISO" -C "$WORK/iso" "$p" 2>/dev/null || true
done
[[ -f $WORK/iso/arch/boot/x86_64/vmlinuz-linux && -f $WORK/iso/arch/boot/x86_64/initramfs-linux.img ]] \
    || die "could not extract kernel/initramfs from the ISO"
cp "$WORK/iso/arch/boot/x86_64/vmlinuz-linux" "$BOOTDIR/vmlinuz"
cp "$WORK/iso/arch/boot/x86_64/initramfs-linux.img" "$BOOTDIR/initramfs.img"

BOOT_OPTS="$(cat "$WORK/iso/loader/entries/"*.conf "$WORK/iso/boot/syslinux/"*.cfg 2>/dev/null \
    | grep -oE 'archiso(basedir|searchuuid|label)=[^ ]+' | sort -u | tr '\n' ' ' || true)"
if ! grep -qE 'archiso(searchuuid|label)=' <<<"$BOOT_OPTS"; then
    label="$(dd if="$ISO" bs=1 skip=32808 count=32 2>/dev/null | tr -d ' \0')"
    [[ -n $label ]] || die "could not determine ISO boot parameters"
    BOOT_OPTS="archisobasedir=arch archisolabel=$label"
fi
grep -q 'archisobasedir=' <<<"$BOOT_OPTS" || BOOT_OPTS="archisobasedir=arch $BOOT_OPTS"
BOOT_OPTS="$(echo $BOOT_OPTS)"   # trim
# ------------------------------------------------------------ guest scripts
if [[ -z $VM_TIMEZONE ]]; then
    VM_TIMEZONE="$( (timedatectl show -p Timezone --value 2>/dev/null) || true)"
    [[ -n $VM_TIMEZONE ]] || VM_TIMEZONE="$(readlink /etc/localtime 2>/dev/null | sed 's#.*/zoneinfo/##')"
    [[ -n $VM_TIMEZONE ]] || VM_TIMEZONE="UTC"
fi

PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("",0));print(s.getsockname()[1])')"
SERVE="$WORK/serve"
mkdir -p "$SERVE"
if [[ -n $PICS_ZIP ]]; then cp "$PICS_ZIP" "$SERVE/pics.zip"; else : > "$SERVE/pics.zip"; fi
if [[ -n $ETC_ZIP ]]; then cp "$ETC_ZIP" "$SERVE/etc.zip"; else : > "$SERVE/etc.zip"; fi

# =========================================================================
# installer: runs as root inside the Arch live ISO (plain Arch only)
# =========================================================================
{
    echo '#!/usr/bin/env bash'
    printf 'VM_USER=%q\nVM_PASSWORD=%q\nVM_HOSTNAME=%q\nVM_TIMEZONE=%q\n' \
        "$VM_USER" "$VM_PASSWORD" "$VM_HOSTNAME" "$VM_TIMEZONE"
    printf 'DOTS_REPOS=%q\nDOTS_REF=%q\nDOTS_BEFORE=%q\nMY_ZIP_URL=%q\nHOST_URL=%q\n' \
        "$DOTS_REPOS" "$DOTS_REF" "$DOTS_BEFORE" "$MY_ZIP_URL" "http://$HOST_IP:$PORT"
    printf 'INSTALL_DOTS=%q\nGITHUB_TOKEN=%q\n' "$INSTALL_DOTS" "${GITHUB_TOKEN:-}"
    cat <<'GUEST'
set -Eeuo pipefail
exec > >(tee -a /dev/ttyS0) 2>&1
trap 'echo "ARCHVM_INSTALL_FAILED at line $LINENO: $BASH_COMMAND"; sleep 3; poweroff' ERR
log() { printf '\n\e[1;32m==> [archvm] %s\e[0m\n' "$*"; }

DISK=/dev/vda
[[ -b $DISK ]] || { echo "no $DISK found"; false; }

log "Waiting for the live system to finish booting"
systemctl is-system-running --wait >/dev/null 2>&1 || true
systemctl stop reflector.service 2>/dev/null || true
cat > /etc/pacman.d/mirrorlist <<'EOF'
Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch
Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch
Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch
EOF
sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
timedatectl set-ntp true || true
pacman -Sy --noconfirm --needed archlinux-keyring

log "Partitioning $DISK"
wipefs -af "$DISK"
parted -s "$DISK" mklabel msdos mkpart primary ext4 1MiB 100% set 1 boot on
udevadm settle
mkfs.ext4 -F -L archroot "${DISK}1"
mount "${DISK}1" /mnt

log "Installing base system"
pacstrap -K /mnt base base-devel linux linux-headers grub sudo openssh git curl \
    zsh stow vim nano man-db man-pages less which unzip qemu-guest-agent
genfstab -U /mnt >> /mnt/etc/fstab

cat > /mnt/etc/systemd/network/20-wired.network <<'EOF'
[Match]
Name=en* eth*

[Network]
DHCP=yes
EOF

log "Configuring system"
arch-chroot /mnt env VM_USER="$VM_USER" VM_PASSWORD="$VM_PASSWORD" \
    VM_HOSTNAME="$VM_HOSTNAME" VM_TIMEZONE="$VM_TIMEZONE" DISK="$DISK" \
    bash -Eeuo pipefail -s <<'CHROOT'
[[ -f /usr/share/zoneinfo/$VM_TIMEZONE ]] || VM_TIMEZONE=UTC
ln -sf "/usr/share/zoneinfo/$VM_TIMEZONE" /etc/localtime
hwclock --systohc || true
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf
echo 'KEYMAP=us' > /etc/vconsole.conf
echo "$VM_HOSTNAME" > /etc/hostname
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s\n' "$VM_HOSTNAME" > /etc/hosts

useradd -m -G wheel -s /bin/bash "$VM_USER"
printf '%s:%s\n' "$VM_USER" "$VM_PASSWORD" | chpasswd
passwd -l root
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel

systemctl enable systemd-networkd systemd-resolved systemd-timesyncd sshd qemu-guest-agent

sed -i -e 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=1/' \
    -e 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3 console=tty0 console=ttyS0,115200"/' \
    /etc/default/grub
grub-install --target=i386-pc "$DISK"
grub-mkconfig -o /boot/grub/grub.cfg
CHROOT

# ---- stage roosta's old dotfiles (NOT installed, just sitting in home) ----
log "Staging roosta's old dotfiles + screenshots in /home/$VM_USER"
curl -fsSL --retry 5 "$HOST_URL/stage-dots.sh" -o /mnt/var/tmp/stage-dots.sh
curl -fsSL --retry 5 "$HOST_URL/pics.zip"      -o /mnt/var/tmp/pics.zip
curl -fsSL --retry 5 "$HOST_URL/etc.zip"       -o /mnt/var/tmp/etc.zip
STAGE_STATUS=ok
arch-chroot /mnt env VM_USER="$VM_USER" DOTS_REPOS="$DOTS_REPOS" DOTS_REF="$DOTS_REF" \
    DOTS_BEFORE="$DOTS_BEFORE" MY_ZIP_URL="$MY_ZIP_URL" bash /var/tmp/stage-dots.sh || STAGE_STATUS=warnings
rm -f /mnt/var/tmp/stage-dots.sh /mnt/var/tmp/pics.zip /mnt/var/tmp/etc.zip

if [[ $INSTALL_DOTS == 1 ]]; then
    log "Installing roosta's configs automatically (long part: packages, AUR, rust)"
    curl -fsSL --retry 5 "$HOST_URL/install-dots.sh" -o /mnt/var/tmp/install-dots.sh
    arch-chroot /mnt env VM_USER="$VM_USER" GITHUB_TOKEN="${GITHUB_TOKEN:-}" bash /var/tmp/install-dots.sh || STAGE_STATUS=warnings
    rm -f /mnt/var/tmp/install-dots.sh
fi

# done last: arch-chroot needs a real resolv.conf while it runs
ln -sf ../run/systemd/resolve/stub-resolv.conf /mnt/etc/resolv.conf

sync
umount -R /mnt
echo "ARCHVM_INSTALL_OK dots=$STAGE_STATUS"
sleep 3
poweroff
GUEST
} > "$SERVE/install.sh"

# =========================================================================
# stager: runs as root in the new system (arch-chroot). Never fails the install.
# =========================================================================
cat > "$SERVE/stage-dots.sh" <<'STAGE'
#!/usr/bin/env bash
set -uo pipefail
U="$VM_USER"; H="/home/$U"; D="$H/etc"   # roosta's Makefile expects the repo at ~/etc; NOTE=""
as_user() { runuser -u "$U" -- env HOME="$H" "$@"; }
say() { printf '\n\e[1;35m==> [dots] %s\e[0m\n' "$*"; }

ok=0
# 1) zip bundled by the host script, 2) etc-main.zip from your GitHub repo, 3) git clone of roosta's repo
if [[ ! -s /var/tmp/etc.zip ]]; then
    say "No bundled zip, downloading $MY_ZIP_URL"
    curl -fsSL --retry 3 "$MY_ZIP_URL" -o /var/tmp/etc.zip || { rm -f /var/tmp/etc.zip; echo "download failed"; }
fi
if [[ -s /var/tmp/etc.zip ]]; then
    say "Unpacking roosta/etc from the uploaded zip"
    rm -rf /var/tmp/etcx && mkdir -p /var/tmp/etcx && unzip -q /var/tmp/etc.zip -d /var/tmp/etcx
    top=(/var/tmp/etcx/*)
    if [[ ${#top[@]} -eq 1 && -d ${top[0]} ]]; then
        rm -rf "$D"; mv "${top[0]}" "$D"; chown -R "$U:$U" "$D"
        NOTE="source: etc-main.zip (roosta/etc snapshot, no git history)"
        ln -sfn etc "$H/roosta-old-dots"; chown -h "$U:$U" "$H/roosta-old-dots"
        ok=2
    fi
    rm -rf /var/tmp/etcx
fi
[[ $ok -eq 2 ]] || say "No zip, cloning roosta's repo from GitHub"
for url in $([[ $ok -eq 2 ]] || echo "$DOTS_REPOS"); do
    rm -rf "$D"
    if as_user git clone -q "$url" "$D"; then
        if [[ -z $DOTS_REF ]] || (cd "$D" && as_user git cat-file -e "$DOTS_REF^{commit}" 2>/dev/null); then
            ok=1; echo "cloned $url"; break
        fi
        echo "$url does not contain commit $DOTS_REF, trying next"
    else
        echo "could not clone $url"
    fi
done

if [[ $ok -eq 2 ]]; then
    :
elif [[ $ok -eq 1 ]]; then
    cd "$D" || exit 0
    # pick the pre-Hyprland snapshot
    ref="$DOTS_REF"
    if [[ -z $ref ]]; then
        first="$(as_user git log --reverse --format=%H -i -E --grep='hypr' 2>/dev/null | head -1)"
        [[ -n $first ]] || first="$(as_user git log --reverse --format=%H -- '.config/hypr' 'hypr' '.config/hypr*' 2>/dev/null | head -1)"
        [[ -n $first ]] && ref="$(as_user git rev-parse -q --verify "$first^" 2>/dev/null)"
        [[ -n $ref ]] || ref="$(as_user git rev-list -1 --before="$DOTS_BEFORE" HEAD 2>/dev/null)"
    fi
    if [[ -n $ref ]] && as_user git -c advice.detachedHead=false checkout -q "$ref"; then
        say "Checked out $(as_user git log -1 --format='%h %ad %s' --date=short)"
        NOTE="checked out: $(as_user git log -1 --format='%H  %ad  %s' --date=short)"
    else
        NOTE="could not pick an old commit; left on latest. Use: git log --oneline, then git checkout <commit>"
    fi
    as_user git submodule update --init --recursive -q 2>/dev/null \
        || echo "(some submodules are gone upstream, skipped)"
else
    NOTE="all sources failed (no network?). Run:  git clone https://github.com/roosta/etc ~/etc"
fi

# screenshots
if [[ -s /var/tmp/pics.zip ]]; then
    as_user mkdir -p "$H/Pictures/roosta"
    as_user unzip -oq /var/tmp/pics.zip -d "$H/Pictures/roosta" || echo "pics unzip failed"
fi

[[ -d $D && ! -e $H/roosta-old-dots ]] && ln -sfn etc "$H/roosta-old-dots"
cat > "$H/INSTALL-DOTS.txt" <<EOF
roosta's old (i3-era) dotfiles are staged in ~/etc and (INSTALL_DOTS=1) installed automatically.

  ~/etc/                  roosta/etc  (also reachable as ~/roosta-old-dots)
  ~/Pictures/roosta/      reference screenshots (firefox.png, busy.png, busy2.png, clean.jpg)

$NOTE

His setup is one folder per program in ~/etc/conf, linked into \$HOME with GNU stow
(stow is already installed). The repo must stay at ~/etc.

Look around:   cd ~/etc && ls conf
Try one thing: sudo pacman -S --needed i3-wm polybar rofi picom feh xorg-server xorg-xinit alacritty
               cd ~/etc/conf && stow -t ~ i3          # same for polybar, zsh, ls++, rofi, ...
Undo it:       cd ~/etc/conf && stow -D -t ~ i3
Move aside any file stow complains about first (e.g. mv ~/.zshrc ~/.zshrc.bak).

Pink ls look = conf/ls++ (needs the ls++ program from the AUR) + his LS_COLORS (lib_repositories.txt).
His full 'make install' is untested by him (README says so): cherry-pick instead.
EOF
chown -R "$U:$U" "$H"
exit 0
STAGE

cat > "$SERVE/install-dots.sh" <<'DOTSEOF'
#!/usr/bin/env bash
# runs as root inside the new system (arch-chroot): installs roosta's configs from ~/etc
set -uo pipefail
U="$VM_USER"; H="/home/$U"; E="$H/etc"; HOSTN="$(cat /etc/hostname)"; FAILED=()
log()  { printf '\n\e[1;35m==> [dots-install] %s\e[0m\n' "$*"; }
fail() { echo "  !! $*"; FAILED+=("$*"); }
as_user() { runuser -u "$U" -- env HOME="$H" USER="$U" LOGNAME="$U" GIT_TERMINAL_PROMPT=0 \
    PATH="$H/.cargo/bin:$H/bin:$H/.local/bin:/usr/local/bin:/usr/bin" "$@"; }
retry() { local i; for i in 1 2 3; do "$@" && return 0; echo "  (retry $i failed: $*)"; sleep 5; done; return 1; }
avail() { pacman -Si "$1" >/dev/null 2>&1; }
PAC=(pacman -S --needed --noconfirm --ask 4)

[[ -d $E/conf ]] || { echo "no $E/conf — nothing to install"; exit 1; }
echo "$U ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/99-archvm-build; chmod 440 /etc/sudoers.d/99-archvm-build
trap 'rm -f /etc/sudoers.d/99-archvm-build' EXIT
sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
pacman -Sy --noconfirm

# ------------------------------------------------------------ packages
log "Installing packages (X11, i3, polybar, rofi, fonts, terminals, tools)"
WANT=(xorg-server xorg-xinit xorg-xrandr xorg-xrdb xorg-xset xorg-xsetroot xorg-setxkbmap xorg-xmodmap
  xorg-xinput xorg-fonts-misc xf86-input-libinput mesa xbindkeys xclip xsel xdotool numlockx
  i3-wm i3lock polybar rofi rofi-calc dunst picom feh nitrogen alacritty rxvt-unicode
  tmux neovim vim zsh stow git fzf bat fd ripgrep starship ttf-iosevka-nerd ttf-font-awesome
  noto-fonts noto-fonts-emoji ttf-dejavu firefox pavucontrol playerctl pipewire pipewire-pulse
  wireplumber alsa-utils scrot flameshot htop ncdu w3m zathura zathura-pdf-poppler ranger vifm
  gnome-keyring lxqt-policykit imagemagick jq parallel gawk pacman-contrib plocate atool zip
  cmake ctags diff-so-fancy inotify-tools rustup figlet toilet pkgfile python python-pip
  neofetch fastfetch spice-vdagent xdg-utils)
PK=(); for p in "${WANT[@]}"; do avail "$p" && PK+=("$p") || echo "  (not in repos: $p)"; done
if ! retry "${PAC[@]}" "${PK[@]}"; then
    log "Batch failed, installing one at a time"
    for p in "${PK[@]}"; do "${PAC[@]}" "$p" || fail "pacman: $p"; done
fi

# ------------------------------------------------------------ AUR (paru)
build_aur() { as_user bash -c "set -e; mkdir -p ~/build && cd ~/build && rm -rf '$1' &&
    git clone -q https://aur.archlinux.org/$1.git && cd '$1' && makepkg -si --noconfirm --needed"; }
if ! command -v paru >/dev/null; then
    log "Installing paru"
    build_aur paru-bin || { pacman -Rdd --noconfirm paru-bin 2>/dev/null; retry build_aur paru || fail "paru"; }
fi
if command -v paru >/dev/null; then
    log "Installing AUR packages (ls++ = the pink ls)"
    for grp in "ls++ ls++-git" "figlet-fonts" "teiler-git"; do
        ok=0
        for p in $grp; do
            as_user paru -S --needed --noconfirm --skipreview --removemake --mflags "--skippgpcheck" "$p" </dev/null && { ok=1; break; }
        done
        [[ $ok -eq 1 ]] || fail "AUR: $grp"
    done
fi

# ------------------------------------------------------------ rust (i3wsr)
if command -v rustup >/dev/null; then
    log "rustup + i3wsr"
    retry as_user rustup default stable || fail "rustup"
    as_user cargo install i3wsr || fail "cargo i3wsr"
fi

# ------------------------------------------------------------ lib/src repos
log "Cloning his lib/ and src/ repositories over https"
as_user mkdir -p "$H/lib" "$H/src" "$H/bin"
clone_list() {   # clone_list <file> <dest>   (full history, submodules best-effort)
    while read -r url; do
        [[ -n $url && $url != \#* ]] || continue
        url="${url/#git@github.com:/https://github.com/}"
        name="$(basename "$url" .git)"
        [[ -d $2/$name ]] && continue
        as_user timeout 900 git clone -q --recurse-submodules "$url" "$2/$name" || { as_user rm -rf "$2/$name"; fail "repo: $url"; continue; }
        echo "$2/$name" >> /var/tmp/cloned-repos.txt
    done < "$1"
}
: > /var/tmp/cloned-repos.txt
clone_list "$E/lib_repositories.txt" "$H/lib"
clone_list "$E/src_repositories.txt" "$H/src"
# every public repo of github.com/roosta AND the srcery-colors org.
# Uses the GitHub API (set GITHUB_TOKEN on the host to avoid the 60/h anonymous limit);
# if the API refuses, falls back to scraping the repository pages.
log "Cloning ALL repos of github.com/roosta and github.com/srcery-colors into ~/src"
: > /var/tmp/all-repos.txt
list_repos() {   # list_repos <users|orgs> <name>
    local kind="$1" name="$2" page n via_api=1 hdr=()
    [[ -n ${GITHUB_TOKEN:-} ]] && hdr=(-H "Authorization: Bearer $GITHUB_TOKEN")
    for page in $(seq 1 12); do
        if curl -fsSL "${hdr[@]}" "https://api.github.com/$kind/$name/repos?per_page=100&type=all&page=$page" -o /var/tmp/rr.json 2>/dev/null; then
            n="$(python3 -c 'import json;d=json.load(open("/var/tmp/rr.json"));[print(r["clone_url"]) for r in d];print(len(d),file=__import__("sys").stderr)' 2>&1 >> /var/tmp/all-repos.txt)"
            [[ $n -lt 100 ]] && return 0
        else via_api=0; break; fi
    done
    [[ $via_api -eq 1 ]] && return 0
    echo "  GitHub API refused (rate limit?) — scraping the repository pages for $name"
    local base="https://github.com/$name?tab=repositories"; [[ $kind == orgs ]] && base="https://github.com/orgs/$name/repositories?"
    for page in $(seq 1 15); do
        curl -fsSL "$base&page=$page" -o /var/tmp/rr.html 2>/dev/null || break
        grep -oE "href=\"/$name/[A-Za-z0-9_.-]+\"" /var/tmp/rr.html | sed -E "s#href=\"/$name/([^\"]+)\"#https://github.com/$name/\1.git#" > /var/tmp/rr.page
        [[ -s /var/tmp/rr.page ]] || break
        grep -qxFf /var/tmp/rr.page /var/tmp/all-repos.txt && [[ $page -gt 1 ]] && break
        cat /var/tmp/rr.page >> /var/tmp/all-repos.txt
    done
}
list_repos users roosta   || fail "repo list: roosta"
list_repos orgs srcery-colors || fail "repo list: srcery-colors"
sort -u /var/tmp/all-repos.txt -o /var/tmp/all-repos.txt
echo "$(grep -c . /var/tmp/all-repos.txt) repos listed"
[[ -s /var/tmp/all-repos.txt ]] || fail "no repos could be listed (GitHub rate limit; set GITHUB_TOKEN and rebuild)"
clone_list /var/tmp/all-repos.txt "$H/src"
rm -f /var/tmp/rr.json /var/tmp/rr.html /var/tmp/rr.page /var/tmp/all-repos.txt
[[ -f $H/lib/LS_COLORS/LS_COLORS ]] && as_user ln -sfn "$H/lib/LS_COLORS/LS_COLORS" "$H/.dircolors"
[[ -d $H/src/scripts ]] && as_user ln -sfn "$H/src/scripts" "$H/scripts"
[[ -d $H/src/colors ]]  && as_user ln -sfn "$H/src/colors"  "$H/colors"
[[ -f $E/scripts/ftl.sh ]] && as_user ln -sf "$E/scripts/ftl.sh" "$H/bin/ftl"
for pair in tmain:tmux-main.sh tupd:tmux-update-window.sh tssh:tmux-ssh.sh tmusic:tmux-music.sh; do
    [[ -f $H/scripts/${pair#*:} ]] && as_user ln -sf "$H/scripts/${pair#*:}" "$H/bin/${pair%%:*}"
done

# ------------------------------------------------------------ build/install every cloned repo
log "Building/installing each cloned repo (PKGBUILD, cargo, make install, pip) — failures are logged, not fatal"
build_repo() {   # build_repo <dir>
    local d="$1" n; n="$(basename "$d")"
    case "$n" in etc|dotfiles|paru*|yay*) return 0;; esac
    if   [[ -f $d/PKGBUILD ]]; then
        as_user bash -c "cd '$d' && timeout 1800 makepkg -si --noconfirm --needed --skippgpcheck"
    elif [[ -f $d/Cargo.toml ]] && grep -qE '^\[\[bin\]\]|^name *=' "$d/Cargo.toml" && [[ ! -f $d/package.json ]]; then
        as_user bash -c "cd '$d' && timeout 1800 cargo install --path . --locked || timeout 1800 cargo install --path ."
    elif [[ -f $d/Makefile ]] && grep -qE '^install:' "$d/Makefile"; then
        as_user bash -c "cd '$d' && timeout 900 make PREFIX=\$HOME/.local && timeout 300 make PREFIX=\$HOME/.local install"
    elif [[ -f $d/setup.py || -f $d/pyproject.toml ]]; then
        as_user bash -c "cd '$d' && timeout 900 pip install --user --break-system-packages ."
    elif [[ -f $d/install.sh && ( $n == *scripts* || $n == *utils* ) ]]; then
        as_user bash -c "cd '$d' && timeout 600 bash install.sh"
    fi
}
while read -r d; do
    [[ -d $d ]] || continue
    build_repo "$d" || fail "build: $(basename "$d")"
done < /var/tmp/cloned-repos.txt
# put every executable script from his scripts repo(s) on PATH
for sd in "$H/src/scripts" "$H/src/utils"; do
    [[ -d $sd ]] || continue
    while IFS= read -r f; do as_user ln -sf "$f" "$H/bin/$(basename "$f")"; done < <(find "$sd" -maxdepth 1 -type f -perm -u+x)
done
rm -f /var/tmp/cloned-repos.txt

# ------------------------------------------------------------ host variables + links
log "Linking configs with stow and generating i3/rofi/dunst configs"
as_user mkdir -p "$E/local/$HOSTN/conf"
cat > "$E/local/$HOSTN/variables.mk" <<EOF
primary_monitor = "Virtual-1"
secondary_monitor = "Virtual-2"
dpi = 96
bar_height = 26
lines = 40
font = "Iosevka 11"
dunst_geometry = "400-0+26"
EOF
chown -R "$U:$U" "$E/local"
as_user mkdir -p "$H/backup/original-system-files" "$H/.i3" "$H/.config/rofi" "$H/.config/dunst"
for f in "$H"/.bash_profile "$H"/.bashrc "$H"/.bash_logout; do
    [[ -e $f && ! -L $f ]] && as_user mv "$f" "$H/backup/original-system-files/"
done
# VM bar for polybar (his bars are named per host) + a launcher that finds the VM's output
cat >> "$E/conf/polybar/.config/polybar/config" <<'EOF'

[bar/archvm]
inherit = bar/lintilla-primary
monitor = ${env:MONITOR:Virtual-1}
dpi = 96
height = 26
modules-center =
modules-right = cpu memory date time
EOF
as_user mkdir -p "$H/.local/bin"
cat > "$H/.local/bin/launch-polybar-vm.sh" <<'EOF'
#!/usr/bin/env bash
killall -q polybar; while pgrep -x polybar >/dev/null; do sleep 0.3; done
MONITOR="$(xrandr --query | awk '/ connected/{print $1; exit}')" polybar archvm >>/tmp/polybar.log 2>&1 &
EOF
chmod +x "$H/.local/bin/launch-polybar-vm.sh"; chown -R "$U:$U" "$H/.local"

as_user bash -c "cd ~/etc && make HOST=$HOSTN user-fs link-conf ~/.i3/config ~/.config/rofi/config.rasi ~/.config/dunst/dunstrc" \
    || fail "make (stow/i3/rofi/dunst) — see output above"
# VM adjustments to the generated i3 config
if [[ -f $H/.i3/config ]]; then
    sed -i -e 's#^exec_always --no-startup-id \$HOME/scripts/launch-polybar.sh#exec_always --no-startup-id $HOME/.local/bin/launch-polybar-vm.sh#' \
           -e 's#^exec discord#exec --no-startup-id picom -b --config $HOME/.compton.conf#' \
           -e 's#^set \$locker i3lock .*#set $locker i3lock -c 1c1b19#' "$H/.i3/config"
else fail "~/.i3/config was not generated"; fi
[[ -f $H/.compton.conf ]] || fail "~/.compton.conf missing (picom will use defaults)"

# ------------------------------------------------------------ shell, plugins, login
log "zsh + zplug plugins, autologin into i3"
chsh -s /usr/bin/zsh "$U"
if [[ ! -d $H/.zplug ]]; then
    as_user git clone -q --depth 1 https://github.com/zplug/zplug "$H/.zplug" || fail "zplug"
fi
as_user mkdir -p "$H/.cache/zsh"
echo y | as_user timeout 600 zsh -ic 'zplug install' >/dev/null 2>&1 || echo "(zplug plugins will finish on first login)"
cat > "$H/.zprofile" <<'EOF'
# start X + roosta's i3 on the first console
if [[ -z $DISPLAY && ${XDG_VTNR:-0} -eq 1 ]]; then exec startx; fi
EOF
chown "$U:$U" "$H/.zprofile"
mkdir -p /etc/systemd/system/getty@tty1.service.d
cat > /etc/systemd/system/getty@tty1.service.d/autologin.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\u' --noclear --autologin $U %I \$TERM
EOF
# Xorg inside QEMU: let any console user start X
mkdir -p /etc/X11
printf 'allowed_users=anybody\nneeds_root_rights=yes\n' > /etc/X11/Xwrapper.config
as_user nvim --headless "+PlugInstall --sync" +qa </dev/null >/dev/null 2>&1 || true
as_user vim -es -u ~/.vimrc -c "PlugInstall" -c "qa" </dev/null >/dev/null 2>&1 || true
fc-cache -f >/dev/null 2>&1 || true
chown -R "$U:$U" "$H"

REPORT="$H/dots-install-report.txt"
{ echo "roosta/etc auto-install report — $(date)"
  echo "configs live in ~/etc (stowed into ~); VM-only: local/$HOSTN/variables.mk, polybar bar 'archvm', ~/.local/bin/launch-polybar-vm.sh"
  if [[ ${#FAILED[@]} -eq 0 ]]; then echo "No failures."; else echo "Failed (${#FAILED[@]}):"; printf '  - %s\n' "${FAILED[@]}"; fi
} > "$REPORT"; chown "$U:$U" "$REPORT"; cat "$REPORT"
[[ ${#FAILED[@]} -eq 0 ]]
DOTSEOF

# ---------------------------------------------------------------- install
( cd "$SERVE" && exec python3 -m http.server "$PORT" --bind "$HOST_IP" >/dev/null 2>&1 ) &
HTTP_PID=$!
sleep 1
curl -fsS -o /dev/null "http://$HOST_IP:$PORT/install.sh" || die "could not start the local install server on $HOST_IP:$PORT"

LOG="/var/log/archvm-install-$VMID.log"
: > "$LOG"

msg "Creating Proxmox VM $VMID '$VM_NAME' (${VM_RAM}M RAM, $VM_CPUS CPUs, ${VM_DISK_GB}G on $VM_STORAGE)"
qm create "$VMID" --name "$VM_NAME" --ostype l26 --cpu host \
    --memory "$VM_RAM" --cores "$VM_CPUS" \
    --virtio0 "$VM_STORAGE:$VM_DISK_GB,discard=on" \
    --ide2 "$ISO_STORAGE:iso/$ISO_FILE,media=cdrom" \
    --net0 "virtio,bridge=$BRIDGE" \
    --agent enabled=1 --tablet 1 --vga std \
    --description "Arch Linux (installing...)" \
    --args "-kernel $BOOTDIR/vmlinuz -initrd $BOOTDIR/initramfs.img -append '$BOOT_OPTS script=http://$HOST_IP:$PORT/install.sh console=tty0 console=ttyS0,115200' -serial file:$LOG" \
    >/dev/null

msg "Starting unattended install — expect about 5–15 min for plain Arch, 45–90 min with the dotfiles."
msg "Watch it here, or in the web UI: VM $VMID -> Console. Full log: $LOG"
tail -n +1 -F "$LOG" 2>/dev/null &
TAIL_PID=$!
qm start "$VMID"

started=$(date +%s)
while qm status "$VMID" | grep -q running; do
    sleep 10
    if ! grep -aq '\[archvm\]' "$LOG" && (( $(date +%s) - started > 900 )); then
        qm stop "$VMID" >/dev/null 2>&1 || true
        kill "$TAIL_PID" 2>/dev/null || true; TAIL_PID=""
        die "the installer never started its script after 15 minutes. Usually one of:
    - no DHCP server on bridge $BRIDGE (the VM must get an IP; set BRIDGE=...)
    - the Proxmox firewall blocks the VM from reaching $HOST_IP:$PORT
    Log: $LOG   (VM $VMID left in place; it will be replaced on the next run)"
    fi
done
sleep 1
kill "$TAIL_PID" 2>/dev/null || true; TAIL_PID=""
echo

if ! grep -aq 'ARCHVM_INSTALL_OK' "$LOG"; then
    grep -a 'ARCHVM_INSTALL_FAILED' "$LOG" | tail -1 >&2 || true
    die "install did not finish. Full log: $LOG (VM $VMID will be replaced on the next run)"
fi
grep -aq 'dots=warnings' "$LOG" \
    && warn "Arch installed, but staging the dotfiles had problems — see ~/dots-install-report.txt in the VM (or $LOG)"

# ----------------------------------------------- switch to the final setup
msg "Switching VM $VMID to boot from disk"
qm set "$VMID" --delete args >/dev/null
qm set "$VMID" --ide2 none,media=cdrom --boot order=virtio0 --vga "$FINAL_VGA" \
    --serial0 socket \
    --description "Arch Linux — archvm-complete. Login: $VM_USER" >/dev/null
qm start "$VMID"

printf '\n%s==> Done!%s Proxmox VM %s "%s" with roosta i3 setup is running.\n' "$c_grn" "$c_off" "$VMID" "$VM_NAME"
echo "    open:   Proxmox web UI -> $VM_NAME -> Console"
echo "    login:  $VM_USER / $VM_PASSWORD   (auto-logs in; i3 + polybar start by themselves; ~ has etc, Pictures/roosta, INSTALL-DOTS.txt)"
echo "    text console from this shell:  qm terminal $VMID   (exit with Ctrl+O)"

msg "Waiting for the VM's IP address (for SSH)..."
ip_addr=""
for _ in $(seq 1 30); do
    ip_addr="$(qm guest cmd "$VMID" network-get-interfaces 2>/dev/null \
        | python3 -c 'import sys,json
try:
    for i in json.load(sys.stdin):
        if i.get("name")=="lo": continue
        for a in i.get("ip-addresses",[]):
            if a.get("ip-address-type")=="ipv4": print(a["ip-address"]); raise SystemExit
except SystemExit: raise
except Exception: pass' 2>/dev/null || true)"
    [[ -n $ip_addr ]] && { echo "    ssh:    ssh $VM_USER@$ip_addr"; break; }
    sleep 5
done
[[ -n $ip_addr ]] || echo "    ssh:    (IP not reported yet — see the VM's Summary page in the web UI)"
