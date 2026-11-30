#!/bin/bash
# =========================================
# Pemasang jadual backup VPS (systemd timer, fallback cron)
# Guna: bash install-backup-timer.sh [pilihan]
#   -s, --script PATH   Lokasi skrip backup (auto-cari jika tidak diberi)
#   -a, --at LIST       Masa jalan, cth: "00:00,06:00,12:00,18:00" (lalai)
#       --run-now       Jalankan satu backup sejurus selepas pemasangan
#       --cron          Paksa guna cron walaupun systemd ada
#       --dry-run       Tunjuk fail yang akan ditulis, jangan ubah apa-apa
#   -u, --uninstall     Buang timer/service (dan entri cron) yang dipasang
# =========================================
set -u

UNIT="vps-backup"
UNIT_DIR="/etc/systemd/system"
LOG="/var/log/${UNIT}.log"
CRON_MARK="# ${UNIT}-timer"
DEFAULT_TIMES="00:00,06:00,12:00,18:00"

red='\e[1;31m'; green='\e[0;32m'; orange='\e[0;33m'; NC='\e[0m'
info() { echo -e "[ ${green}INFO${NC} ] $*"; }
warn() { echo -e "[ ${orange}AMARAN${NC} ] $*"; }
die()  { echo -e "[ ${red}RALAT${NC} ] $*" >&2; exit 1; }

SCRIPT_PATH=""
TIMES="$DEFAULT_TIMES"
DO_RUN=0
FORCE_CRON=0
DRY_RUN=0
UNINSTALL=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--script)  SCRIPT_PATH="${2:-}"; shift 2 ;;
        -a|--at)      TIMES="${2:-}"; shift 2 ;;
        --run-now)    DO_RUN=1; shift ;;
        --cron)       FORCE_CRON=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -u|--uninstall) UNINSTALL=1; shift ;;
        -h|--help)    sed -n '2,11p' "$0"; exit 0 ;;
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

# ---------- Nyahpasang ----------
if [[ $UNINSTALL -eq 1 ]]; then
    if have_systemd; then
        systemctl disable --now "${UNIT}.timer" >/dev/null 2>&1 || true
        systemctl stop "${UNIT}.service" >/dev/null 2>&1 || true
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        info "(dry-run) akan buang ${UNIT_DIR}/${UNIT}.{service,timer} dan entri cron"
    else
        rm -f "${UNIT_DIR}/${UNIT}.service" "${UNIT_DIR}/${UNIT}.timer" \
              "/etc/logrotate.d/${UNIT}"
        have_systemd && systemctl daemon-reload >/dev/null 2>&1 || true
        if command -v crontab >/dev/null 2>&1; then
            crontab -l 2>/dev/null | grep -vF "$CRON_MARK" | crontab - 2>/dev/null || true
        fi
        info "Timer/service dibuang. Log ${LOG} dikekalkan."
    fi
    exit 0
fi

# ---------- Sahkan masa ----------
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
                     /root/backup /usr/local/sbin/backup /usr/bin/backup; do
        if [[ -f "$candidate" ]]; then SCRIPT_PATH="$candidate"; break; fi
    done
fi
[[ -n "$SCRIPT_PATH" ]] || die "Skrip backup tidak dijumpai. Guna: -s /path/ke/backup"
[[ -f "$SCRIPT_PATH" ]] || die "Fail tidak wujud: $SCRIPT_PATH"
SCRIPT_PATH=$(readlink -f "$SCRIPT_PATH")

# Skrip backup mesti boleh dilaksanakan oleh systemd/cron.
if [[ ! -x "$SCRIPT_PATH" ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
        info "(dry-run) akan chmod +x $SCRIPT_PATH"
    else
        chmod +x "$SCRIPT_PATH" || die "Gagal chmod +x $SCRIPT_PATH"
    fi
fi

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
    local use_append="$1" line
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
        echo "ExecStart=/usr/bin/env bash \"${SCRIPT_PATH}\""
        echo "StandardOutput=append:${LOG}"
        echo "StandardError=append:${LOG}"
    else
        echo "ExecStart=/usr/bin/env bash -c '${SCRIPT_PATH} >>${LOG} 2>&1'"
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
    install -m 600 -o root -g root /dev/null "$LOG" 2>/dev/null || : > "$LOG"
    chmod 600 "$LOG"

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
    systemctl enable --now "${UNIT}.timer" || die "Gagal mengaktifkan ${UNIT}.timer."

    echo ""
    info "Dipasang. Jadual aktif:"
    systemctl list-timers "${UNIT}.timer" --no-pager 2>/dev/null | sed 's/^/    /'
    echo ""
    info "Uji sekarang  : systemctl start ${UNIT}.service"
    info "Lihat log     : tail -f ${LOG}"
    info "Status        : systemctl status ${UNIT}.timer"
    info "Nyahpasang    : bash $0 --uninstall"

    if [[ $DO_RUN -eq 1 ]]; then
        info "Menjalankan backup pertama . . ."
        systemctl start "${UNIT}.service" || die "Backup pertama gagal bermula."
        info "Selesai. Semak: tail -n 50 ${LOG}"
    fi
    exit 0
fi

# ---------- Mod cron ----------
cron_lines=""
for t in "${TIME_LIST[@]}"; do
    hh="${t%%:*}"; mm="${t##*:}"
    hh=$((10#$hh)); mm=$((10#$mm))
    cron_lines+="${mm} ${hh} * * * flock -n /var/lock/${UNIT}.lock ${SCRIPT_PATH} >>${LOG} 2>&1 ${CRON_MARK}"$'\n'
done

if [[ $DRY_RUN -eq 1 ]]; then
    echo "---------- crontab ----------"
    printf '%s' "$cron_lines"
    exit 0
fi

command -v crontab >/dev/null 2>&1 || die "crontab tidak dipasang. Pasang cron dahulu."
command -v flock   >/dev/null 2>&1 || warn "flock tiada; backup bertindih tidak dapat dielakkan."

: >> "$LOG"; chmod 600 "$LOG"
current=$(crontab -l 2>/dev/null | grep -vF "$CRON_MARK" || true)
{ [[ -n "$current" ]] && printf '%s\n' "$current"; printf '%s' "$cron_lines"; } | crontab - ||
    die "Gagal menulis crontab."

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
info "Lihat log: tail -f ${LOG}"
info "Nyahpasang: bash $0 --uninstall"
