#!/bin/bash
# =========================================
# Pemasang jadual backup VPS (systemd timer, fallback cron)
#
# Selepas dipasang, jadual terus aktif dan satu backup dijalankan
# serta-merta supaya ada bukti ia betul-betul berjalan.
# Guna: bash install-backup-timer.sh [pilihan]
#   -s, --script PATH   Lokasi skrip backup (auto-cari jika tidak diberi)
#   -a, --at LIST       Masa jalan, cth: "00:00,06:00,12:00,18:00" (lalai)
#       --run-now       Jalankan satu backup sejurus selepas pemasangan (lalai)
#       --no-run-now    Jangan jalankan backup pertama secara automatik
#       --cron          Paksa guna cron walaupun systemd ada
#       --dry-run       Tunjuk fail yang akan ditulis, jangan ubah apa-apa
#   -u, --uninstall     Buang timer/service (dan entri cron) yang dipasang
#   -h, --help          Tunjuk bantuan ini
# =========================================
set -eu
set -o pipefail
umask 077

UNIT="vps-backup"
UNIT_DIR="/etc/systemd/system"
LOG="/var/log/${UNIT}.log"
CRON_MARK="# ${UNIT}-timer"
DEFAULT_TIMES="00:00,06:00,12:00,18:00"

red='\e[1;31m'; green='\e[0;32m'; orange='\e[0;33m'; NC='\e[0m'
info() { echo -e "[ ${green}INFO${NC} ] $*"; }
warn() { echo -e "[ ${orange}AMARAN${NC} ] $*"; }
die()  { echo -e "[ ${red}RALAT${NC} ] $*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Guna: bash install-backup-timer.sh [pilihan]
  -s, --script PATH   Lokasi skrip backup (auto-cari jika tidak diberi)
  -a, --at LIST       Masa jalan, cth: "00:00,06:00,12:00,18:00" (lalai)
      --run-now       Jalankan satu backup sejurus selepas pemasangan (lalai)
      --no-run-now    Jangan jalankan backup pertama secara automatik
      --cron          Paksa guna cron walaupun systemd ada
      --dry-run       Tunjuk fail yang akan ditulis, jangan ubah apa-apa
  -u, --uninstall     Buang timer/service (dan entri cron) yang dipasang
  -h, --help          Tunjuk bantuan ini
EOF
}

SCRIPT_PATH=""
TIMES="$DEFAULT_TIMES"
DO_RUN=1
FORCE_CRON=0
DRY_RUN=0
UNINSTALL=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--script|-a|--at)
            [[ $# -ge 2 && -n ${2:-} && ${2:-} != -* ]] || die "Pilihan $1 perlukan nilai."
            ;;
    esac
    case "$1" in
        -s|--script)  SCRIPT_PATH="${2:-}"; shift 2 ;;
        -a|--at)      TIMES="${2:-}"; shift 2 ;;
        --run-now)    DO_RUN=1; shift ;;
        --no-run-now) DO_RUN=0; shift ;;
        --cron)       FORCE_CRON=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -u|--uninstall) UNINSTALL=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) die "Pilihan tidak dikenali: $1" ;;
    esac
done

# --dry-run dibenarkan untuk pengguna biasa supaya boleh disemak dulu.
if [[ $DRY_RUN -eq 0 && "$(id -u)" -ne 0 ]]; then
    die "Skrip ini perlu dijalankan sebagai root."
fi

have_systemd() {
    [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1
}

# Bezakan crontab kosong daripada kegagalan membaca jadual sedia ada.
read_crontab() {
    local listing
    if listing=$(LC_ALL=C crontab -l 2>&1); then
        printf '%s' "$listing"
    elif [[ "$listing" == "no crontab for root" ]]; then
        return 0
    else
        die "Gagal membaca crontab: $listing"
    fi
}

update_crontab() {
    local old kept
    old=$(read_crontab) || exit 1
    kept=$(awk -v mark="$CRON_MARK" 'index($0,mark) && substr($0,length($0)-length(mark)+1)==mark {next} {print}' <<< "$old")
    if [[ -z "$1" && "$kept" == "$old" ]]; then return 0; fi
    {
        if [[ -n "$kept" ]]; then printf '%s\n' "$kept"; fi
        printf '%s' "$1"
    } | crontab -
}

# ---------- Semakan status ----------
log_tail() {
    [[ -s "$LOG" ]] || return 0
    tail -n 20 "$LOG" 2>/dev/null | sed 's/^/    /'
}

# Timer systemd betul-betul aktif DAN ada jadual seterusnya?
timer_armed() {
    local next
    systemctl is-active --quiet "${UNIT}.timer" 2>/dev/null || return 1
    next=$(systemctl show "${UNIT}.timer" -p NextElapseUSecRealtime --value 2>/dev/null || true)
    [[ -n "$next" && "$next" != "0" && "$next" != "n/a" ]]
}

# Kalau timer tak aktif / tiada jadual, muat semula unit dan cuba lagi.
ensure_timer_armed() {
    local i
    for i in 1 2; do
        if timer_armed; then return 0; fi
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl start "${UNIT}.timer" >/dev/null 2>&1 || true
        sleep 1
    done
    timer_armed
}

# Daemon cron mesti hidup, kalau tidak entri cron takkan jalan langsung.
cron_daemon_active() {
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1
    else
        ps -e 2>/dev/null | grep -qE ' (cron|crond)$'
    fi
}

ensure_cron_daemon() {
    local svc
    cron_daemon_active && return 0

    if have_systemd; then
        for svc in cron crond; do
            if systemctl list-unit-files --type=service 2>/dev/null | grep -q "^${svc}\.service"; then
                systemctl enable "${svc}.service" >/dev/null 2>&1 || true
                systemctl start "${svc}.service" >/dev/null 2>&1 || true
                cron_daemon_active && return 0
            fi
        done
    fi

    if command -v service >/dev/null 2>&1; then
        for svc in cron crond; do
            service "$svc" start >/dev/null 2>&1 || true
            cron_daemon_active && return 0
        done
    fi

    return 1
}

# ---------- Nyahpasang ----------
if [[ $UNINSTALL -eq 1 ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
        info "(dry-run) akan buang unit, konfigurasi logrotate dan entri cron $UNIT"
        exit 0
    fi
    if have_systemd; then
        systemctl disable --now "${UNIT}.timer" >/dev/null 2>&1 || true
        systemctl stop "${UNIT}.service" >/dev/null 2>&1 || true
    fi
    rm -f "${UNIT_DIR}/${UNIT}.service" "${UNIT_DIR}/${UNIT}.timer" "/etc/logrotate.d/${UNIT}"
    if have_systemd; then systemctl daemon-reload; fi
    if command -v crontab >/dev/null 2>&1; then update_crontab ""; fi
    info "Jadual dibuang. Log ${LOG} dikekalkan."
    exit 0
fi

# ---------- Sahkan masa ----------
[[ "$TIMES" != *, ]] || die "Senarai masa berakhir dengan koma."
IFS=',' read -r -a TIME_LIST <<< "$TIMES"
[[ ${#TIME_LIST[@]} -gt 0 ]] || die "Senarai masa kosong."
for t in "${TIME_LIST[@]}"; do
    [[ "$t" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] ||
        die "Format masa tidak sah: '$t' (guna HH:MM, cth 06:00)."
done

# ---------- Cari skrip backup ----------
if [[ -z "$SCRIPT_PATH" ]]; then
    self_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
    for candidate in "$self_dir/backup" "$PWD/backup" /usr/local/bin/backup \
                     /root/backup /usr/local/sbin/backup /usr/bin/backup \
                     "$self_dir/backup.sh" "$PWD/backup.sh" /root/backup.sh; do
        if [[ -f "$candidate" ]]; then SCRIPT_PATH="$candidate"; break; fi
    done
fi
[[ -n "$SCRIPT_PATH" ]] || die "Skrip backup tidak dijumpai. Guna: -s /path/ke/backup"
[[ -f "$SCRIPT_PATH" ]] || die "Fail tidak wujud: $SCRIPT_PATH"
SCRIPT_PATH=$(readlink -f -- "$SCRIPT_PATH")

[[ ! "$SCRIPT_PATH" -ef "$0" ]] || die "Pilih skrip sandaran sebenar untuk -s."
[[ "$SCRIPT_PATH" != *[[:cntrl:]]* ]] || die "Laluan skrip mengandungi aksara kawalan."
info "Skrip backup : $SCRIPT_PATH"
info "Jadual       : ${TIMES//,/ , }"

# ---------- Pilih mod ----------
MODE="systemd"
if ! have_systemd; then
    MODE="cron"
    if [[ $FORCE_CRON -eq 0 ]]; then
        warn "systemd tidak aktif (kemungkinan container). Bertukar ke cron."
    fi
elif [[ $FORCE_CRON -eq 1 ]]; then
    MODE="cron"
    info "Mod cron dipaksa oleh --cron."
fi

# ---------- Bina fail unit ----------
build_service() {
    local use_append="$1" arg="$SCRIPT_PATH"
    arg=${arg//\\/\\\\}
    arg=${arg//\"/\\\"}
    arg=${arg//%/%%}
    arg=${arg//\$/\$\$}
    echo "[Unit]"
    echo "Description=VPS data backup (${UNIT})"
    echo "Wants=network-online.target"
    echo "After=network-online.target"
    echo ""
    echo "[Service]"
    echo "Type=oneshot"
    echo "UMask=0077"
    echo "Environment=HOME=/root"
    if [[ $use_append -eq 1 ]]; then
        echo "ExecStart=/usr/bin/env bash -- \"${arg}\""
        echo "StandardOutput=append:${LOG}"
        echo "StandardError=append:${LOG}"
    else
        printf 'ExecStart=/usr/bin/env bash -c \x27exec bash -- "$$1" >>%s 2>&1\x27 _ "%s"\n' "$LOG" "$arg"
    fi
    echo "Nice=10"
    echo "IOSchedulingClass=idle"
    echo "TimeoutStartSec=6h"
}

build_timer() {
    local t
    echo "[Unit]"
    echo "Description=Jadual backup VPS (${UNIT})"
    echo ""
    echo "[Timer]"
    for t in "${TIME_LIST[@]}"; do
        echo "OnCalendar=*-*-* ${t}:00"
    done
    echo "Persistent=true"
    echo "RandomizedDelaySec=300"
    echo "AccuracySec=1min"
    echo ""
    echo "[Install]"
    echo "WantedBy=timers.target"
}

# ---------- Pasang ----------
if [[ $MODE == "systemd" ]]; then
    sd_version=$(systemctl --version 2>/dev/null | awk 'NR==1 {print $2}')
    sd_version=${sd_version:-0}
    use_append=0
    [[ "$sd_version" -ge 240 ]] 2>/dev/null && use_append=1
    [[ $use_append -eq 0 ]] && warn "systemd $sd_version < 240: output ke ${LOG} melalui shell, bukan StandardOutput=append."

    if [[ $DRY_RUN -eq 1 ]]; then
        echo "---------- ${UNIT_DIR}/${UNIT}.service ----------"
        build_service "$use_append"
        echo "---------- ${UNIT_DIR}/${UNIT}.timer ----------"
        build_timer
        exit 0
    fi

    build_service "$use_append" > "${UNIT_DIR}/${UNIT}.service"
    build_timer > "${UNIT_DIR}/${UNIT}.timer"
    chmod 644 "${UNIT_DIR}/${UNIT}.service" "${UNIT_DIR}/${UNIT}.timer"

    # Log mengandungi pautan muat turun backup: hadkan akses.
    : >> "$LOG"
    chmod 600 "$LOG"

    mkdir -p /etc/logrotate.d
    cat > "/etc/logrotate.d/${UNIT}" <<EOF
${LOG} {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
EOF
    chmod 644 "/etc/logrotate.d/${UNIT}"

    # Elak jadual berganda jika cron lama masih wujud.
    if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -qF "$SCRIPT_PATH"; then
        warn "Crontab sedia ada masih merujuk ${SCRIPT_PATH} — mungkin backup akan berjalan dua kali."
        warn "Buang baris itu: crontab -e"
    fi

    systemctl daemon-reload || die "systemctl daemon-reload gagal."
    systemctl enable "${UNIT}.timer" >/dev/null 2>&1 ||
        die "Gagal mengaktifkan ${UNIT}.timer (mungkin unit di-mask). Semak: systemctl status ${UNIT}.timer"

    # restart: paksa systemd guna fail unit yang baru ditulis, bukan
    # jadual lama yang mungkin masih dimuatkan dari pemasangan sebelum ini.
    systemctl restart "${UNIT}.timer" >/dev/null 2>&1 ||
        systemctl start "${UNIT}.timer" >/dev/null 2>&1 || true

    if ! ensure_timer_armed; then
        die "Timer dipasang tetapi TIDAK aktif atau tiada jadual seterusnya.
  Semak: systemctl status ${UNIT}.timer
         journalctl -u ${UNIT}.timer -n 30 --no-pager"
    fi

    echo ""
    info "Dipasang dan jadual aktif:"
    systemctl list-timers "${UNIT}.timer" --no-pager 2>/dev/null | sed 's/^/    /'

    if [[ $DO_RUN -eq 1 ]]; then
        echo ""
        info "Menjalankan backup pertama sekarang . . ."
        log_before=$(wc -c < "$LOG" 2>/dev/null || echo 0)
        # Type=oneshot: systemctl start menunggu sehingga backup selesai.
        if systemctl start "${UNIT}.service"; then
            info "Backup pertama selesai (result: $(systemctl show "${UNIT}.service" -p Result --value 2>/dev/null || echo unknown))."
            log_after=$(wc -c < "$LOG" 2>/dev/null || echo 0)
            if [[ "$log_after" == "$log_before" ]]; then
                warn "Skrip backup tidak cetak apa-apa ke ${LOG}. Log kosong bukan bermakna ia tidak jalan."
            fi
        else
            rc=$?
            warn "Backup pertama GAGAL (exit ${rc})."
            log_tail
            die "Jadual dipasang tetapi backup gagal berjalan. Betulkan skrip backup dahulu."
        fi
    fi

    echo ""
    info "Enabled       : $(systemctl is-enabled "${UNIT}.timer" 2>/dev/null || echo '?')"
    info "Aktif         : $(systemctl is-active "${UNIT}.timer" 2>/dev/null || echo '?')"
    info "Uji sekarang  : systemctl start ${UNIT}.service"
    info "Lihat log     : tail -f ${LOG}"
    info "Status        : systemctl status ${UNIT}.timer"
    info "Nyahpasang    : bash $0 --uninstall"
    exit 0
fi

# ---------- Mod cron ----------
# Cron mentafsir % sebelum arahan diserahkan kepada shell.
[[ "$SCRIPT_PATH" != *%* ]] || die "Untuk mod cron, pilih laluan tanpa aksara %."
cron_path="'${SCRIPT_PATH//\'/\'\\\'\'}'"
cron_lines=""
for t in "${TIME_LIST[@]}"; do
    hh="${t%%:*}"; mm="${t##*:}"
    hh=$((10#$hh)); mm=$((10#$mm))
    cron_lines+="${mm} ${hh} * * * flock -n /var/lock/${UNIT}.lock /bin/bash -- ${cron_path} >>${LOG} 2>&1 ${CRON_MARK}"$'\n'
done

if [[ $DRY_RUN -eq 1 ]]; then
    echo "---------- crontab ----------"
    printf '%s' "$cron_lines"
    exit 0
fi

command -v crontab >/dev/null 2>&1 || die "crontab tidak dipasang. Pasang cron dahulu."
command -v flock   >/dev/null 2>&1 || die "Mod cron memerlukan flock."

# Entri cron takkan jalan kalau daemon cron sendiri tidak aktif.
ensure_cron_daemon || die "Daemon cron tidak aktif, jadi jadual tidak akan berjalan.
  Aktifkan dahulu: systemctl enable --now cron   (atau: service cron start)
  Kemudian jalankan semula skrip ini."

: >> "$LOG"; chmod 600 "$LOG"
update_crontab "$cron_lines" || die "Gagal mengemas kini crontab."
crontab -l 2>/dev/null | grep -qF "$CRON_MARK" ||
    die "Entri cron tidak dijumpai selepas dipasang. Semak: crontab -l"

mkdir -p /etc/logrotate.d
cat > "/etc/logrotate.d/${UNIT}" <<EOF
${LOG} {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
}
EOF

info "Dipasang melalui cron:"
printf '%s' "$cron_lines" | sed 's/^/    /'

if [[ $DO_RUN -eq 1 ]]; then
    echo ""
    info "Menjalankan backup pertama sekarang . . ."
    log_before=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    if flock -n "/var/lock/${UNIT}.lock" /bin/bash -- "$SCRIPT_PATH" >> "$LOG" 2>&1; then
        info "Backup pertama selesai."
        log_after=$(wc -c < "$LOG" 2>/dev/null || echo 0)
        if [[ "$log_after" == "$log_before" ]]; then
            warn "Skrip backup tidak cetak apa-apa ke ${LOG}. Log kosong bukan bermakna ia tidak jalan."
        fi
    else
        rc=$?
        warn "Backup pertama GAGAL (exit ${rc})."
        log_tail
        die "Jadual dipasang tetapi backup gagal berjalan. Betulkan skrip backup dahulu."
    fi
fi

echo ""
info "Lihat log: tail -f ${LOG}"
info "Nyahpasang: bash $0 --uninstall"
