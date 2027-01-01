#!/bin/bash
# // wget https://github.com/${GitUser}/
GitUser="RedHawk70"

set -Eeuo pipefail

cert_dir=/usr/local/etc/xray
MODE="${1:-}"
SCRIPT_VERSION="2027-01-01-ec384-v4"
ACME_HOME="/root/.acme.sh"

# ------------------------- TETAPAN ----------------------------
FORK_URL="${FORK_URL:-https://github.com/RedHawk70/xraycore/releases/download/xrmodv26.2.6-1/Xray-linux-64-v26.2.6-1}"
BIN="${BIN:-/usr/local/bin/xray}"
BAK="${BAK:-/usr/local/bin/xray.bakk}"
INSTALLER_URL="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
ACME_URL="https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"
ACME_FALLBACK_URL="https://raw.githubusercontent.com/NiL070/oddloop/main/acme.sh"

red=$'\033[31m'; grn=$'\033[32m'; cyn=$'\033[36m'; rst=$'\033[0m'
step() { printf '\n%s==> %s%s\n' "$cyn" "$*" "$rst"; }
ok()   { printf '%s  [OK] %s%s\n' "$grn" "$*" "$rst"; }
warn() { printf '\033[33m  [!] %s%s\n' "$*" "$rst"; }
die()  { printf '%s  [X] %s%s\n' "$red" "$*" "$rst" >&2; exit 1; }

# Fail domain/IP dibaca dengan selamat: ambil baris pertama yang berisi,
# buang CR/ruang, dan turunkan huruf.
read_meta_file() {
  local file="$1" line
  [[ -r "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line//$'\r'/}
    line=${line//[[:space:]]/}
    [[ -n "$line" ]] || continue
    printf '%s' "$line"
    return 0
  done < "$file"
  return 0
}

ipv4_pattern='^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])[.]){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$'
domain_pattern='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'

is_valid_domain() {
  local value="$1"
  (( ${#value} <= 253 )) || return 1
  [[ "$value" =~ $domain_pattern ]]
}

domain=""
configured_ip=""
invalid_meta=""
domain_from_root=false

if [[ -f /root/domain ]]; then
  meta_value=$(read_meta_file /root/domain || true)
  if [[ -n "$meta_value" ]]; then
    meta_value=${meta_value%.}
    meta_value=${meta_value,,}
    if [[ "$meta_value" =~ $ipv4_pattern ]]; then
      configured_ip="$meta_value"
      domain_from_root=true
    elif is_valid_domain "$meta_value"; then
      domain="$meta_value"
      domain_from_root=true
    else
      invalid_meta="/root/domain: $meta_value"
    fi
  fi
fi

if [[ "$domain_from_root" != true && -f "$cert_dir/domain" ]]; then
  meta_value=$(read_meta_file "$cert_dir/domain" || true)
  if [[ -n "$meta_value" ]]; then
    meta_value=${meta_value%.}
    meta_value=${meta_value,,}
    if [[ "$meta_value" =~ $ipv4_pattern ]]; then
      configured_ip="$meta_value"
    elif is_valid_domain "$meta_value"; then
      domain="$meta_value"
    elif [[ -z "$invalid_meta" ]]; then
      invalid_meta="$cert_dir/domain: $meta_value"
    fi
  fi
fi

TMP="$(mktemp -d)"
runtime_touched=false
install_complete=false
prev_service_active=false
prev_service_enabled=false
prev_config_active=false
prev_none_active=false
web_stopped=()
web_reenable=()

restore_web_services() {
  local unit failed=0
  if (( ${#web_stopped[@]} == 0 && ${#web_reenable[@]} == 0 )); then
    return 0
  fi
  if (( ${#web_reenable[@]} > 0 )); then
    for unit in "${web_reenable[@]}"; do
      if systemctl enable "$unit" >/dev/null 2>&1; then
        ok "$unit di-enable semula supaya boleh bermula automatik selepas reboot."
      else
        warn "$unit tidak dapat di-enable; semak 'systemctl enable $unit'."
      fi
    done
    web_reenable=()
  fi
  for unit in "${web_stopped[@]}"; do
    if systemctl start "$unit" >/dev/null 2>&1; then
      ok "$unit dihidupkan semula."
    else
      if [[ "$unit" == "nginx.service" ]]; then
        warn "nginx gagal dihidupkan semula secara automatik. Kemungkinan port 80/443 sedang digunakan oleh Xray (xray@none/xray@config). Semak 'systemctl status nginx' dan 'ss -ltnp | grep -E :(80|443)'; ubah listen nginx atau hentikan Xray jika perlu."
      else
        warn "$unit gagal dihidupkan semula. Semak 'systemctl status $unit'."
      fi
      failed=1
    fi
  done
  web_stopped=()
  return "$failed"
}

cleanup() {
  local unit
  if [[ "$runtime_touched" == true && "$install_complete" != true ]]; then
    # Hentikan unit baharu yang sempat bermula supaya keadaan asal boleh dipulihkan.
    if [[ "$prev_config_active" != true ]]; then
      systemctl stop xray@config.service >/dev/null 2>&1 || true
    fi
    if [[ "$prev_none_active" != true ]]; then
      systemctl stop xray@none.service >/dev/null 2>&1 || true
    fi
    if [[ "$prev_service_active" != true ]]; then
      systemctl stop xray.service >/dev/null 2>&1 || true
    fi

    if [[ "$prev_service_enabled" == true ]]; then
      systemctl enable xray.service >/dev/null 2>&1 || true
    else
      systemctl disable xray.service >/dev/null 2>&1 || true
    fi

    if [[ "$prev_service_active" == true ]]; then
      systemctl start xray.service >/dev/null 2>&1 || warn "xray.service gagal dihidupkan semula."
    fi
    if [[ "$prev_config_active" == true ]]; then
      systemctl start xray@config.service >/dev/null 2>&1 || warn "xray@config gagal dihidupkan semula."
    fi
    if [[ "$prev_none_active" == true ]]; then
      systemctl start xray@none.service >/dev/null 2>&1 || warn "xray@none gagal dihidupkan semula."
    fi

    restore_web_services || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# --------------------- SEMAKAN AWAL ---------------------------
step "Semakan awal"
[[ "${EUID}" -eq 0 ]] || die "Kena jalan sebagai root. Guna: sudo bash $0"
[[ "$(uname -s)" == "Linux" ]] || die "Skrip ni untuk Linux sahaja."
case "$(uname -m)" in
  x86_64 | amd64) ;;
  *) die "Aset fork ni untuk x86_64/amd64 sahaja, bukan $(uname -m). Cari aset lain di https://github.com/RedHawk70/xraycore/releases" ;;
esac
systemctl list-units >/dev/null 2>&1 || die "Systemd perlu berjalan untuk pemasangan ini."

distro_name="Linux"
if [[ -r /etc/os-release ]]; then
  distro_name=$(
    # shellcheck disable=SC1091
    . /etc/os-release
    printf '%s' "${PRETTY_NAME:-Linux}"
  )
fi
ok "root, $distro_name ($(uname -m)), systemd tersedia"
ok "Versi skrip: $SCRIPT_VERSION"

# Simpan nama domain sahaja supaya menu tidak memaparkan IP sebagai domain.
save_domain_metadata() {
  mkdir -p "$cert_dir" /etc/xray
  printf '%s\n' "$domain" > "$cert_dir/domain"
  install -m 0644 "$cert_dir/domain" /etc/xray/domain
}

if [[ "$MODE" == "--refresh-domain-metadata" ]]; then
  if [[ -n "$invalid_meta" && -z "$domain" && -z "$configured_ip" ]]; then
    die "Nilai domain tidak sah: $invalid_meta"
  fi
  save_domain_metadata
  ok "Maklumat domain dikemas kini."
  exit 0
fi

# ------------------------ ROLLBACK ----------------------------
if [[ "$MODE" == "--rollback" ]]; then
  step "Rollback ke binari asal"
  [[ -f "$BAK" ]] || die "Tiada backup di $BAK - tak boleh rollback."
  rollback_units=()
  for unit in xray.service xray@config.service xray@none.service; do
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
      systemctl stop "$unit" || die "Gagal hentikan $unit sebelum rollback."
      rollback_units+=("$unit")
    fi
  done
  if ! install -m 0755 -o root -g root "$BAK" "$BIN"; then
    for unit in "${rollback_units[@]}"; do
      systemctl start "$unit" >/dev/null 2>&1 || true
    done
    die "Gagal salin binari backup ke $BIN."
  fi
  for unit in "${rollback_units[@]}"; do
    systemctl restart "$unit" || die "Gagal restart $unit selepas rollback."
  done
  ok "Dah pulih ke $BAK - $("$BIN" version 2>/dev/null | head -n1)"
  exit 0
fi

if [[ -n "$invalid_meta" && -z "$domain" && -z "$configured_ip" ]]; then
  if [[ "$MODE" == "--allow-ip-fallback" ]]; then
    warn "Nilai domain tidak sah diabaikan: $invalid_meta"
  else
    die "Nilai domain tidak sah: $invalid_meta. Betulkan fail domain atau guna --allow-ip-fallback."
  fi
fi

# ---------------------- PAKEJ SISTEM --------------------------
step "Kemas kini indeks pakej dan pasang kebergantungan"
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1
export APT_LISTCHANGES_FRONTEND=none

APT_OPTS=(
  -o Dpkg::Options::=--force-confdef
  -o Dpkg::Options::=--force-confold
  -o Dpkg::Lock::Timeout=180
  -o Acquire::Retries=3
)
apt_cmd() { apt-get "${APT_OPTS[@]}" "$@"; }

# Pulihkan sebarang pakej yang separuh terpasang sebelum meneruskan.
dpkg --configure -a >/dev/null 2>&1 || true

apt_update_ok=false
for attempt in 1 2 3; do
  if apt_cmd update; then
    apt_update_ok=true
    break
  fi
  warn "apt-get update gagal (cubaan $attempt/3). Cuba lagi..."
  sleep "$attempt"
done
if [[ "$apt_update_ok" != true ]]; then
  if apt-cache show iptables >/dev/null 2>&1; then
    warn "apt-get update gagal sepenuhnya; meneruskan dengan senarai pakej yang ada."
  else
    die "apt-get update gagal dan tiada senarai pakej. Semak /etc/apt/sources.list dan sambungan internet."
  fi
fi

# Elak soalan debconf ketika memasang iptables-persistent.
if command -v debconf-set-selections >/dev/null 2>&1; then
  printf '%s\n' \
    'iptables-persistent iptables-persistent/autosave_v4 boolean false' \
    'iptables-persistent iptables-persistent/autosave_v6 boolean false' \
    | debconf-set-selections >/dev/null 2>&1 || true
fi

install_pkgs() {
  local -a pkgs=("$@")
  local pkg
  local -a failed=()
  if apt_cmd install -y --no-install-recommends "${pkgs[@]}"; then
    return 0
  fi
  warn "Pemasangan serentak gagal; cuba satu per satu..."
  for pkg in "${pkgs[@]}"; do
    apt_cmd install -y --no-install-recommends "$pkg" || failed+=("$pkg")
  done
  if (( ${#failed[@]} > 0 )); then
    warn "Pakej gagal dipasang: ${failed[*]}"
    return 1
  fi
  return 0
}

CORE_PKGS=(
  ca-certificates curl wget socat xz-utils unzip openssl
  iptables iproute2 tzdata cron gzip
)
EXTRA_PKGS=(
  iptables-persistent netfilter-persistent dnsutils acl
  chrony gnupg lsb-release bash-completion
)

install_pkgs "${CORE_PKGS[@]}" || true

missing_cmds=()
for cmd in curl socat openssl iptables iptables-save iptables-restore unzip gzip; do
  command -v "$cmd" >/dev/null 2>&1 || missing_cmds+=("$cmd")
done
if (( ${#missing_cmds[@]} > 0 )); then
  die "Alat penting tiada selepas pemasangan: ${missing_cmds[*]}. Semak sambungan apt."
fi

# Pakej tambahan tidak wajib: satu pakej yang tiada pada sesuatu versi
# Debian/Ubuntu tidak boleh menggagalkan keseluruhan pemasangan.
install_pkgs "${EXTRA_PKGS[@]}" || true
if ! command -v dig >/dev/null 2>&1; then
  apt_cmd install -y --no-install-recommends bind9-dnsutils >/dev/null 2>&1 || true
fi

if timedatectl set-timezone Asia/Kuala_Lumpur >/dev/null 2>&1; then
  ok "Zon waktu ditetapkan ke Asia/Kuala_Lumpur."
else
  if [[ -f /usr/share/zoneinfo/Asia/Kuala_Lumpur ]]; then
    ln -sf /usr/share/zoneinfo/Asia/Kuala_Lumpur /etc/localtime || true
    printf '%s\n' 'Asia/Kuala_Lumpur' > /etc/timezone || true
    warn "timedatectl gagal; zon waktu ditetapkan melalui /etc/localtime."
  else
    warn "Data zon waktu tiada; zon waktu tidak diubah."
  fi
fi

if systemctl enable --now chrony.service >/dev/null 2>&1 || \
   systemctl enable --now chronyd.service >/dev/null 2>&1; then
  ok "Perkhidmatan penyelarasan masa aktif."
else
  systemctl enable --now systemd-timesyncd.service >/dev/null 2>&1 || true
  warn "chrony tidak dapat diaktifkan; cuba guna systemd-timesyncd jika tersedia."
fi

if systemctl enable --now cron.service >/dev/null 2>&1; then
  ok "Perkhidmatan cron aktif."
else
  warn "cron.service tidak dapat diaktifkan; pembaharuan automatik sijil mungkin tidak berjalan."
fi

# // MAKE FILE TROJAN TCP
mkdir -p /etc/xray
mkdir -p "$cert_dir"
mkdir -p /var/log/xray
touch "$cert_dir/akunxtr.conf"
touch /var/log/xray/access.log /var/log/xray/error.log

# ---------------------- PORT & PERKHIDMATAN --------------------
port_busy() {
  [[ -n "$(ss -H -ltn "sport = :$1" 2>/dev/null || true)" ]]
}
port_info() {
  ss -H -ltnp "sport = :$1" 2>/dev/null | tr '\n' ' ' || true
}
wait_port_free() {
  local port="$1" tries="$2"
  while port_busy "$port"; do
    (( tries > 0 )) || return 1
    tries=$((tries - 1))
    sleep 0.5
  done
  return 0
}
wait_active() {
  local unit="$1" tries=40
  while (( tries > 0 )); do
    systemctl is-active --quiet "$unit" && return 0
    tries=$((tries - 1))
    sleep 0.25
  done
  return 1
}

capture_and_stop_runtime() {
  local unit svc
  if systemctl is-enabled --quiet xray.service 2>/dev/null; then
    prev_service_enabled=true
  fi
  runtime_touched=true

  for unit in xray.service xray@config.service xray@none.service; do
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
      case "$unit" in
        xray.service) prev_service_active=true ;;
        xray@config.service) prev_config_active=true ;;
        xray@none.service) prev_none_active=true ;;
      esac
      systemctl stop "$unit" || die "Gagal hentikan $unit."
    fi
  done

  # Xray memerlukan port 80 dan 443. Hentikan pelayan web yang aktif
  # sementara sahaja dan hidupkan semula pada penghujung pemasangan.
  # Keadaan enable asal dikekalkan; servis yang aktif tetapi disabled akan
  # di-enable semula supaya ia benar-benar auto-start selepas reboot.
  for svc in nginx apache2 httpd caddy lighttpd openresty; do
    if systemctl is-active --quiet "$svc.service" 2>/dev/null; then
      if ! systemctl is-enabled --quiet "$svc.service" 2>/dev/null; then
        web_reenable+=("$svc.service")
        warn "$svc.service aktif tetapi belum enabled; ia akan di-enable semula supaya boleh auto-start selepas reboot."
      fi
      if systemctl stop "$svc.service"; then
        web_stopped+=("$svc.service")
        warn "$svc.service dihentikan sementara kerana Xray memerlukan port 80/443."
      else
        die "Gagal hentikan $svc.service yang mungkin menggunakan port 80/443."
      fi
    elif [[ "$svc" == "nginx" ]] && systemctl cat "$svc.service" >/dev/null 2>&1 && \
         ! systemctl is-enabled --quiet "$svc.service" 2>/dev/null; then
      warn "nginx.service tidak aktif dan tidak enabled. Jika ia dimatikan oleh versi skrip lama, jalankan 'systemctl enable --now nginx' selepas pemasangan."
    fi
  done

  if ! command -v ss >/dev/null 2>&1; then
    warn "Arahan ss tiada; semakan port 80/443 dilangkau."
    return 0
  fi
  if ! wait_port_free 80 20; then
    die "Port 80 masih digunakan oleh proses lain: $(port_info 80). Hentikan perkhidmatan itu dahulu."
  fi
  if ! wait_port_free 443 20; then
    die "Port 443 masih digunakan oleh proses lain: $(port_info 443). Hentikan perkhidmatan itu dahulu."
  fi
}

capture_and_stop_runtime

# ---------------- 1. ASAS: SERVICE + CONFIG + GEODATA ---------
step "Pasang asas Xray (servis systemd, config, geodata)"
base_ready=false
if [[ -x "$BIN" && -f /etc/systemd/system/xray.service && -f /etc/systemd/system/xray@.service ]]; then
  if grep -RqsF "$cert_dir/%i.json" /etc/systemd/system/xray@.service /etc/systemd/system/xray@.service.d 2>/dev/null; then
    base_ready=true
  fi
fi

if [[ "$base_ready" == true ]]; then
  ok "Asas dan unit systemd sedia ada - langkau langkah ni."
else
  # NOTA: JANGAN guna '-u www-data'. Flag tu dah DIBUANG dari skrip rasmi
  # (commit 1142d3d, 2026-10-18). Skrip sekarang auto-cipta user 'xray'.
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
    -o "$TMP/install-release.sh" "$INSTALLER_URL" \
    || die "Gagal muat turun install-release.sh - semak internet/DNS VPS."

  installer_first_line=$(head -n1 "$TMP/install-release.sh" 2>/dev/null || true)
  [[ "$installer_first_line" == *bash* ]] \
    || die "Skrip install bukan skrip bash yang sah (mungkin halaman HTML ralat)."
  installer_size=$(stat -c '%s' "$TMP/install-release.sh" 2>/dev/null || echo 0)
  (( installer_size > 10000 )) \
    || die "Skrip install terlalu kecil (${installer_size} bait)."
  bash -n "$TMP/install-release.sh" \
    || die "Skrip install rosak (sintaks bash tidak sah)."

  # --force memastikan unit systemd dan konfigurasi asas dipasang walaupun
  # versi binari rasmi sudah sama (installer biasa boleh langkau langkah itu).
  if ! bash "$TMP/install-release.sh" install --force; then
    if grep -q -- '--without-geodata' "$TMP/install-release.sh"; then
      warn "Pemasangan asas gagal (mungkin muat turun geodata). Cuba semula tanpa geodata..."
      bash "$TMP/install-release.sh" install --force --without-geodata \
        || die "Pemasangan asas gagal. Baca ralat di atas (selalunya DNS, tiada systemd, atau bukan root)."
    else
      die "Pemasangan asas gagal. Baca ralat di atas (selalunya DNS, tiada systemd, atau bukan root)."
    fi
  fi
  systemctl daemon-reload
  [[ -x "$BIN" && -f /etc/systemd/system/xray.service && -f /etc/systemd/system/xray@.service ]] \
    || die "Pemasangan asas tidak lengkap (binari atau unit systemd tiada)."
  ok "Asas siap dipasang."
fi

# Hentikan xray.service yang mungkin dihidupkan oleh installer asas supaya
# binari boleh diganti tanpa ralat 'Text file busy' dan tiada konflik port.
systemctl stop xray.service >/dev/null 2>&1 || true
if systemctl is-active --quiet xray.service 2>/dev/null; then
  die "xray.service masih aktif; binari tidak boleh diganti dengan selamat."
fi

# Tentukan pengguna/kumpulan sebenar unit xray@ sebelum menetapkan kebenaran.
service_user=$(systemctl show -p User --value xray@config.service 2>/dev/null | tr -d '[:space:]' || true)
if [[ -z "$service_user" ]]; then
  service_user=$(grep -hE '^User=' /etc/systemd/system/xray@.service /etc/systemd/system/xray@.service.d/*.conf 2>/dev/null | awk -F= 'NR==1 {print $2}' || true)
  service_user=${service_user//[[:space:]]/}
fi
[[ -n "$service_user" ]] || service_user=xray

if [[ "$service_user" != root ]] && ! id -u "$service_user" >/dev/null 2>&1; then
  if [[ "$service_user" == xray ]]; then
    if command -v systemd-sysusers >/dev/null 2>&1; then
      printf 'u xray - "Xray" /var/empty\n' | systemd-sysusers - >/dev/null 2>&1 || true
    fi
    if ! id -u xray >/dev/null 2>&1; then
      useradd --system --home-dir /var/empty --shell /usr/sbin/nologin --user-group xray \
        || die "Gagal mencipta pengguna sistem 'xray'."
    fi
  else
    die "Pengguna servis '$service_user' untuk xray@.service tidak wujud."
  fi
fi

service_group=$(systemctl show -p Group --value xray@config.service 2>/dev/null | tr -d '[:space:]' || true)
if [[ -z "$service_group" ]] || ! getent group "$service_group" >/dev/null 2>&1; then
  service_group=$(id -gn "$service_user" 2>/dev/null || true)
fi
[[ -n "$service_group" ]] || service_group=root

prepare_runtime_permissions() {
  install -d -m 0750 -o root -g "$service_group" "$cert_dir"
  if [[ "$service_user" == root ]]; then
    install -d -m 0755 /var/log/xray
  else
    install -d -m 0700 -o "$service_user" -g "$service_group" /var/log/xray
  fi
  touch /var/log/xray/access.log /var/log/xray/error.log
  if [[ "$service_user" != root ]]; then
    chown -R "$service_user:$service_group" /var/log/xray 2>/dev/null || true
    chmod 0700 /var/log/xray 2>/dev/null || true
    find /var/log/xray -type f -exec chmod 0640 {} + 2>/dev/null || true
  else
    chmod 0755 /var/log/xray 2>/dev/null || true
    chmod 0644 /var/log/xray/access.log /var/log/xray/error.log 2>/dev/null || true
  fi
  touch "$cert_dir/akunxtr.conf"
  chmod 0644 "$cert_dir/akunxtr.conf" 2>/dev/null || true
}
prepare_runtime_permissions

# ------------------- 2. MUAT TURUN BINARI ---------------------
step "Muat turun binari fork"
NEW="$TMP/xray.new"
curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 900 --progress-bar \
  -o "$NEW" "$FORK_URL" \
  || die "Muat turun gagal (404 / TLS / rangkaian). Uji: curl -I \"$FORK_URL\""

size=$(stat -c '%s' "$NEW" 2>/dev/null || echo 0)
(( size > 5000000 )) || die "Fail terlalu kecil (${size} bait) - itu bukan binari, mungkin halaman ralat."

magic=$(head -c 4 "$NEW" | od -An -tx1 | tr -d ' \n')
[[ "$magic" == "7f454c46" ]] || die "Bukan binari ELF (magic: $magic)."

chmod 0755 "$NEW"
"$NEW" version >/dev/null 2>&1 \
  || die "Binari tak boleh jalan pada CPU/kernel ni (glibc terlalu lama?)."
ok "Binari sah: $("$NEW" version 2>/dev/null | head -n1)"

# ------------------- 3. BACKUP + TUKAR ------------------------
step "Backup & ganti binari"
if [[ -f "$BIN" ]]; then
  if [[ ! -f "$BAK" ]]; then
    cp -a "$BIN" "$BAK"
    ok "Backup binari asal: $BAK"
  else
    ok "Backup sedia ada dikekalkan: $BAK"
  fi
else
  warn "Tiada binari lama untuk dibackup."
fi

if ! install -m 0755 -o root -g root "$NEW" "$BIN"; then
  if [[ -f "$BAK" ]]; then
    install -m 0755 -o root -g root "$BAK" "$BIN" || true
  fi
  die "Gagal memasang binari baharu ke $BIN."
fi

if ! "$BIN" version >/dev/null 2>&1; then
  if [[ -f "$BAK" ]]; then
    install -m 0755 -o root -g root "$BAK" "$BIN" || true
    die "Binari fork gagal jalan - dah auto-rollback ke backup."
  fi
  die "Binari fork gagal jalan dan tiada backup."
fi
ok "Terpasang: $("$BIN" version 2>/dev/null | head -n1)"

# -------------------- 4. SIJIL TLS ----------------------------
step "Sediakan sijil TLS"

detect_public_ipv4() {
  local url ip
  for url in \
    https://ipv4.icanhazip.com \
    https://api.ipify.org \
    https://ifconfig.me/ip \
    https://checkip.amazonaws.com; do
    ip=$(curl -4fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$ip" =~ $ipv4_pattern ]]; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

host_v4_ips() {
  local host="$1"
  getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | sort -u || true
}
host_v6_ips() {
  local host="$1"
  getent ahostsv6 "$host" 2>/dev/null | awk '{print $1}' | sort -u || true
}
host_has_any_record() {
  local v4 v6
  v4=$(host_v4_ips "$1")
  v6=$(host_v6_ips "$1")
  [[ -n "$v4" || -n "$v6" ]]
}
host_has_ipv6() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  local disabled
  disabled=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)
  [[ "$disabled" == 0 ]] || return 1
  if command -v ip >/dev/null 2>&1; then
    [[ -n "$(ip -6 addr show scope global 2>/dev/null || true)" ]] || return 1
  fi
  return 0
}
host_resolves_to_server() {
  local host="$1" target_ip="$2" v4 v6
  v4=$(host_v4_ips "$host")
  v6=$(host_v6_ips "$host")
  if [[ -n "$target_ip" ]]; then
    if [[ $'\n'"$v4"$'\n' == *$'\n'"$target_ip"$'\n'* ]]; then
      return 0
    fi
    if [[ -z "$v4" && -n "$v6" ]] && host_has_ipv6; then
      return 0
    fi
    return 1
  fi
  [[ -n "$v4" || -n "$v6" ]]
}

public_ipv4="$configured_ip"
if [[ -z "$public_ipv4" ]]; then
  public_ipv4=$(detect_public_ipv4 || true)
fi

acme_key_is_p384() {
  local key="$1" info
  [[ -s "$key" ]] || return 1
  info=$(LC_ALL=C openssl pkey -in "$key" -text -noout 2>/dev/null || true)
  [[ "$info" == *secp384r1* || "$info" == *P-384* ]]
}

# acme.sh menyimpan Le_Keylength dalam konf domain. Konf lama ec-256 boleh
# menyebabkan permintaan baharu terus memakai ec-256 atau gagal kerana kunci
# lama sudah wujud. Sandarkan dan bersihkan state lama sebelum --issue.
prepare_acme_ec384_state() {
  local domain="$1"
  local domain_dir="$ACME_HOME/${domain}_ecc"
  local conf="$domain_dir/${domain}.conf"
  local key="$domain_dir/${domain}.key"
  local conf_keylength=""
  local stamp backup_root backup

  [[ -d "$domain_dir" ]] || return 0

  if [[ -f "$conf" ]]; then
    conf_keylength=$(grep -E '^Le_Keylength=' "$conf" 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d "'\"[:space:]\r" || true)
  fi

  if [[ -f "$conf" && -s "$key" && "$conf_keylength" == "ec-384" ]] && acme_key_is_p384 "$key"; then
    return 0
  fi

  stamp=$(date +%Y%m%d-%H%M%S)
  backup_root="/root/.acme-backup/ec256"
  backup="$backup_root/${domain}-${stamp}-$$"
  mkdir -p "$backup_root" || return 1
  warn "State acme.sh lama untuk $domain dikesan (Le_Keylength='${conf_keylength:-tiada}'). Sandaran ke $backup dan state EC-384 baharu akan dijana..."
  if ! mv "$domain_dir" "$backup/"; then
    warn "Gagal memindahkan state acme.sh lama $domain_dir ke sandaran."
    return 1
  fi
  ok "State acme.sh lama disandarkan; sijil akan dikeluarkan semula dengan EC-384."
  return 0
}

issue_domain_certificate() {
  local acme issue_status
  local -a issue_args
  local alt_domain alt_included=false
  local v4_list

  if ! host_has_any_record "$domain"; then
    warn "Domain $domain tidak resolve (tiada rekod A/AAAA). Tetapkan DNS dahulu."
    return 1
  fi

  v4_list=$(host_v4_ips "$domain")
  if [[ -n "$public_ipv4" && -n "$v4_list" ]]; then
    if [[ $'\n'"$v4_list"$'\n' != *$'\n'"$public_ipv4"$'\n'* ]]; then
      warn "Rekod A $domain ($(printf '%s' "$v4_list" | tr '\n' ',' | sed 's/,$//')) tidak sepadan dengan IP awam $public_ipv4. ACME mungkin gagal."
    fi
  fi
  if [[ -z "$v4_list" && -n "$(host_v6_ips "$domain")" ]] && ! host_has_ipv6; then
    warn "Domain $domain hanya ada rekod AAAA tetapi VPS tiada IPv6; ACME mungkin gagal."
  fi

  install -d -m 0700 "$ACME_HOME" || return 1
  prepare_acme_ec384_state "$domain" || return 1
  acme="$ACME_HOME/acme.sh"
  if [[ ! -s "$acme" ]] || ! grep -q 'PROJECT_NAME="acme.sh"' "$acme" 2>/dev/null; then
    if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
        -o "$TMP/acme.sh" "$ACME_URL"; then
      warn "Muat turun acme.sh dari URL utama gagal; cuba URL rasmi..."
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
        -o "$TMP/acme.sh" "$ACME_FALLBACK_URL" || return 1
    fi
    grep -q 'PROJECT_NAME="acme.sh"' "$TMP/acme.sh" || return 1
    install -m 0700 "$TMP/acme.sh" "$acme" || return 1
  fi

  "$acme" --upgrade --auto-upgrade >/dev/null 2>&1 \
    || warn "Kemaskini acme.sh gagal; guna versi sedia ada."
  "$acme" --set-default-ca --server letsencrypt || return 1
  "$acme" --install-cronjob >/dev/null 2>&1 \
    || warn "Cron acme.sh gagal dipasang; pembaharuan automatik sijil mungkin tidak aktif."

  issue_args=(--issue -d "$domain" --standalone -k ec-384)
  alt_domain="sshws.$domain"
  if host_resolves_to_server "$alt_domain" "$public_ipv4"; then
    issue_args+=(-d "$alt_domain")
    alt_included=true
  else
    warn "Subdomain $alt_domain tidak resolve ke pelayan ini; sijil hanya untuk $domain."
  fi

  if host_has_ipv6; then
    if [[ -n "$(host_v6_ips "$domain")" ]] || { [[ "$alt_included" == true ]] && [[ -n "$(host_v6_ips "$alt_domain")" ]]; }; then
      issue_args+=(--listen-v6)
    fi
  fi

  issue_status=0
  "$acme" "${issue_args[@]}" || issue_status=$?
  # Kod 2 bermakna acme.sh melangkau pengeluaran sijil yang masih sah.
  (( issue_status == 0 || issue_status == 2 )) || return 1

  "$acme" --installcert -d "$domain" \
    --fullchainpath "$cert_dir/xray.crt" --keypath "$cert_dir/xray.key" \
    --reloadcmd "systemctl restart xray@config.service" --ecc || return 1
  [[ -s "$cert_dir/xray.crt" && -s "$cert_dir/xray.key" ]] || return 1
  if ! acme_key_is_p384 "$cert_dir/xray.key"; then
    warn "Kunci sijil yang dipasang masih bukan EC-384. Siasat state acme.sh di $ACME_HOME."
    return 1
  fi
  ok "Sijil EC-384 dipasang untuk $domain."
}

if [[ -n "$domain" ]] && ! issue_domain_certificate; then
  if [[ "$MODE" == "--allow-ip-fallback" ]]; then
    warn "Sijil untuk $domain gagal diperoleh. Pemasangan diteruskan dalam mod IP."
    domain=""
    save_domain_metadata || true
  else
    die "ACME gagal untuk $domain. Semak DNS, port 80, dan log acme.sh."
  fi
fi

endpoint="$domain"
if [[ -z "$domain" ]]; then
  endpoint="${configured_ip:-${public_ipv4:-}}"
  if [[ -z "$endpoint" ]]; then
    endpoint=127.0.0.1
    warn "IPv4 awam tidak dapat dikesan. Sijil TLS akan menggunakan $endpoint."
  fi

  cert_ok=false
  if [[ -s "$cert_dir/xray.crt" && -s "$cert_dir/xray.key" ]]; then
    if openssl x509 -in "$cert_dir/xray.crt" -noout -checkend 86400 >/dev/null 2>&1 \
       && openssl verify -partial_chain -trusted "$cert_dir/xray.crt" \
            -verify_ip "$endpoint" "$cert_dir/xray.crt" >/dev/null 2>&1; then
      cert_pub=$(openssl x509 -in "$cert_dir/xray.crt" -pubkey -noout 2>/dev/null || true)
      key_pub=$(openssl pkey -in "$cert_dir/xray.key" -pubout -passin pass: 2>/dev/null || true)
      if [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]]; then
        cert_ok=true
      fi
    fi
  fi

  if [[ "$cert_ok" != true ]]; then
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -x509 \
      -days 365 -subj "/CN=$endpoint" -addext "subjectAltName=IP:$endpoint" \
      -keyout "$TMP/xray.key" -out "$TMP/xray.crt" \
      || die "Gagal menjana sijil TLS untuk $endpoint."
    install -m 0600 -o root -g root "$TMP/xray.key" "$cert_dir/xray.key"
    install -m 0644 -o root -g root "$TMP/xray.crt" "$cert_dir/xray.crt"
  fi
  warn "TLS mod IP menggunakan sijil tandatangan sendiri. Percayai sijil ini pada klien."
fi

chown "root:$service_group" "$cert_dir/xray.crt" "$cert_dir/xray.key" \
  || die "Gagal menetapkan pemilik sijil TLS."
chmod 0644 "$cert_dir/xray.crt"
chmod 0640 "$cert_dir/xray.key"

if [[ "$(systemctl show -p LoadState --value squid.service 2>/dev/null || true)" == loaded ]]; then
  systemctl start squid.service >/dev/null 2>&1 || warn "squid.service gagal dihidupkan."
fi

# Jana kelayakan unik untuk konfigurasi baharu.
uuid=$(cat /proc/sys/kernel/random/uuid)

# // JSON WS & TCP XTLS
cat > "$TMP/config.json" << END
{
  "log": {
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "info"
  },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10085, # CEK USER QUOTA
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1"
      },
      "tag": "api"
    },
    {
      "port": 443,
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "flow": "xtls-rprx-vision",
            "level": 0
#xray-vless-xtls-rprx-vision
          }
        ],
        "decryption": "none",
        "fallbacks": [
          {
            "path": "/vless", # // VLESS WS TLS
            "dest": 1212,
            "xver": 1
          },
          {
            "path": "/httpupgrade", # // HTTPUPGRADE TLS
            "dest": 1213,
            "xver": 1
          },
          {
            "path": "/vmess", # // VMESS WS TLS
            "dest": 1214,
            "xver": 1
          },
          {
            "dest": 1216
          },
          {
            "path": "/trojanwstls", # // TROJAN WS TLS
            "dest": 1215,
            "xver": 1
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "tls",
        "tlsSettings": {
          "alpn": [
            "h2",
            "http/1.1"
          ],
          "certificates": [
            {
              "certificateFile": "/usr/local/etc/xray/xray.crt",
              "keyFile": "/usr/local/etc/xray/xray.key"
            }
          ],
          "minVersion": "1.2"
        }
      }
    },
    {
      "port": 1212,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "level": 0
#xray-vless-tls
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/vless"
        }
      }
    },
    {
      "port": 1214,
      "listen": "127.0.0.1",
      "protocol": "vmess",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "alterId": 0,
            "level": 0
#xray-vmess-tls
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/vmess"
        }
      }
    },
    {
      "port": 1215,
      "listen": "127.0.0.1",
      "protocol": "trojan",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "password": "$uuid"
#xray-trojan-tls
          }
        ],
        "udp": true
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/trojanwstls"
        }
      }
    },
    {
      "port": 1213,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "level": 0
#httpupgrade-tls
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "httpupgrade",
        "security": "none",
        "httpupgradeSettings": {
          "acceptProxyProtocol": true,
          "path": "/httpupgrade"
        }
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 1216,
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid"
#xray-vless-xhttp-tls
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "path": "/xhttp",
          "headers": {},
          "mode": "auto",
          "noSSEHeader": false,
          "scMaxEachPostBytes": "500000-1000000",
          "scMinPostsIntervalMs": "10-50",
          "scMaxBufferedPosts": 30
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "user": [
          "regexp:^blocked-"
        ],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "inboundTag": [
          "api"
        ],
        "outboundTag": "api"
      },
      {
        "type": "field",
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "ip": [
          "0.0.0.0/8",
          "10.0.0.0/8",
          "100.64.0.0/10",
          "169.254.0.0/16",
          "172.16.0.0/12",
          "192.0.0.0/24",
          "192.0.2.0/24",
          "192.168.0.0/16",
          "198.18.0.0/15",
          "198.51.100.0/24",
          "203.0.113.0/24",
          "::1/128",
          "fc00::/7",
          "fe80::/10"
        ],
        "outboundTag": "blocked"
      },

      /* ===== DOMAIN WARP (MUDAH BUANG) ===== */
      {
        "type": "field",
        "domain": [
          "domain:example.net"
        ],
        "outboundTag": "direct"
      }
    ]
  },

  "stats": {},

  "api": {
    "services": [
      "StatsService"
    ],
    "tag": "api"
  },

  "policy": {
    "levels": {
      "0": {
        "statsUserDownlink": true,
        "statsUserUplink": true
      }
    },
    "system": {
      "statsInboundUplink": true,
      "statsInboundDownlink": true
    }
  },

  "outbounds": [
    {
      "protocol": "freedom",
      "settings": {},
      "tag": "direct"
    },
    {
      "protocol": "socks",
      "tag": "warp",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": 40000
          }
        ]
      }
    },
    {
      "protocol": "blackhole",
      "settings": {},
      "tag": "blocked"
    },
    {
      "protocol": "freedom",
      "settings": {},
      "tag": "api"
    }
  ]
}
END

# // JSON WS NONE
cat > "$TMP/none.json" << END
{
  "log": {
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "info"
  },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10086, # CEK USER QUOTA
      "protocol": "dokodemo-door",
      "settings": {
        "address": "127.0.0.1"
      },
      "tag": "api"
    },
    {
      "listen": "0.0.0.0",
      "port": 80,
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid"
          }
        ],
        "decryption": "none",
        "fallbacks": [
          {
            "path": "/httpupgrade", # // HTTPUPGRADE NONE
            "dest": 1302,
            "xver": 1
          },
          {
            "path": "/vmess", # // VMESS NONE
            "dest": 1303,
            "xver": 1
          },
          {
            "path": "/trojanwsntls", # // TROJAN NONE
            "dest": 1304,
            "xver": 1
          },
          {
            "dest": 1305 # // XHTTP NONE
          },
          {
            "path": "/vless", # // VLESS NONE          
            "dest": 1301,
            "xver": 1
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "none"
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 1301,
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "decryption": "none",
        "clients": [
          {
            "id": "$uuid"
#xray-vless-nontls
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/vless"
        }
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 1302,
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "decryption": "none",
        "clients": [
          {
            "id": "$uuid",
            "level": 0
#httpupgrade-nontls
          }
        ]
      },
      "streamSettings": {
        "network": "httpupgrade",
        "security": "none",
        "httpupgradeSettings": {
          "acceptProxyProtocol": true,
          "path": "/httpupgrade"
        }
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 1303,
      "protocol": "vmess",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "alterId": 0
#xray-vmess-nontls
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/vmess"
        }
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 1304,
      "protocol": "trojan",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "password": "$uuid"
#xray-trojan-nontls
          }
        ],
        "udp": true
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/trojanwsntls"
        }
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 1305,
      "protocol": "vless",
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      },
      "settings": {
        "clients": [
          {
            "id": "$uuid"
#xray-vless-xhttp-nontls
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {
          "path": "/xhttp",
          "headers": {},
          "scMaxBufferedPosts": 20,
          "scMaxEachPostBytes": 800000,
          "noSSEHeader": false,
          "xPaddingBytes": "100-1000",
          "mode": "auto"
        }
      }
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "user": [
          "regexp:^blocked-"
        ],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "inboundTag": ["api"],
        "outboundTag": "api"
      },
      {
        "type": "field",
        "protocol": ["bittorrent"],
        "outboundTag": "blocked"
      },
      {
        "type": "field",
        "ip": [
          "0.0.0.0/8",
          "10.0.0.0/8",
          "100.64.0.0/10",
          "169.254.0.0/16",
          "172.16.0.0/12",
          "192.0.0.0/24",
          "192.0.2.0/24",
          "192.168.0.0/16",
          "198.18.0.0/15",
          "198.51.100.0/24",
          "203.0.113.0/24",
          "::1/128",
          "fc00::/7",
          "fe80::/10"
        ],
        "outboundTag": "blocked"
      },

      /* ===== DOMAIN WARP (MUDAH BUANG) ===== */
      {
        "type": "field",
        "domain": [
          "domain:example.net"
        ],
        "outboundTag": "direct"
      }
    ]
  },

  "stats": {},

  "api": {
    "services": [
      "StatsService"
    ],
    "tag": "api"
  },

  "policy": {
    "levels": {
      "0": {
        "statsUserDownlink": true,
        "statsUserUplink": true
      }
    },
    "system": {
      "statsInboundUplink": true,
      "statsInboundDownlink": true
    }
  },

  "outbounds": [
    {
      "protocol": "freedom",
      "settings": {},
      "tag": "direct"
    },
    {
      "protocol": "socks",
      "tag": "warp",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": 40000
          }
        ]
      }
    },
    {
      "protocol": "blackhole",
      "settings": {},
      "tag": "blocked"
    },
    {
      "protocol": "freedom",
      "settings": {},
      "tag": "api"
    }
  ]
}
END

# Sahkan konfigurasi. Kekalkan konfigurasi menu yang sah; jika konfigurasi
# lama tidak serasi dengan binari baharu, backup dan ganti dengan yang baharu.
step "Sahkan konfigurasi Xray"
for profile in config none; do
  config_path="$cert_dir/$profile.json"
  candidate="$TMP/$profile.json"
  keep_existing=false
  test_out=""

  if [[ -f "$config_path" ]] && grep -Eq '^#(xray-|httpupgrade-)' "$config_path"; then
    if test_out=$("$BIN" run -test -config "$config_path" 2>&1); then
      candidate="$config_path"
      keep_existing=true
      ok "Konfigurasi sedia ada $profile.json dikekalkan."
    else
      warn "Konfigurasi sedia ada $profile.json tidak sah dengan binari baharu; disalin dan diganti."
      if [[ -n "$test_out" ]]; then
        printf '%s\n' "$test_out" >&2
      fi
      cp -a "$config_path" "$config_path.bak.$(date +%Y%m%d-%H%M%S)" || true
    fi
  fi

  if [[ "$keep_existing" != true ]]; then
    if ! test_out=$("$BIN" run -test -config "$candidate" 2>&1); then
      if [[ -n "$test_out" ]]; then
        printf '%s\n' "$test_out" >&2
      fi
      die "Konfigurasi $profile gagal disahkan."
    fi
  fi

  if [[ "$candidate" != "$config_path" ]]; then
    install -m 0640 -o root -g "$service_group" "$candidate" "$config_path" \
      || die "Gagal memasang $config_path."
    ok "Konfigurasi $profile.json dipasang."
  else
    chown "root:$service_group" "$config_path" 2>/dev/null || true
    chmod 0640 "$config_path" 2>/dev/null || true
  fi
done

# ---------------------- IPTABLES ------------------------------
step "Tetapkan peraturan iptables"
for protocol in tcp udp; do
  for port in 443 8443 80 8080 8880; do
    rule=(-m state --state NEW -m "$protocol" -p "$protocol" --dport "$port" -j ACCEPT)
    if ! iptables -C INPUT "${rule[@]}" 2>/dev/null; then
      iptables -I INPUT "${rule[@]}" \
        || die "Gagal tambah peraturan iptables untuk $protocol/$port."
    fi
  done
done

deploy_nat_redirect() {
  local ports="$1" target_port="$2"
  if ! iptables -t nat -C PREROUTING -p tcp -m multiport --dports "$ports" \
       -j REDIRECT --to-ports "$target_port" 2>/dev/null; then
    iptables -t nat -A PREROUTING -p tcp -m multiport --dports "$ports" \
      -j REDIRECT --to-ports "$target_port" \
      || die "Gagal tambah peraturan NAT untuk port $ports."
  fi
}

# addons open port tls & ntls #NiLphreakz@CreditToNevermoreSSH
deploy_nat_redirect 8443,2083,2096 443
deploy_nat_redirect 8080,2052,2082,2095 80

# Simpan peraturan ke fail yang digunakan oleh netfilter-persistent dan
# skrip menu tukar port (port-xray2.sh).
mkdir -p /etc/iptables
if ! iptables-save > "$TMP/rules.v4"; then
  die "Gagal menyimpan peraturan iptables."
fi
install -m 0644 "$TMP/rules.v4" /etc/iptables.up.rules \
  || die "Gagal menulis /etc/iptables.up.rules."
install -m 0644 "$TMP/rules.v4" /etc/iptables/rules.v4 \
  || die "Gagal menulis /etc/iptables/rules.v4."

if command -v netfilter-persistent >/dev/null 2>&1; then
  netfilter-persistent save >/dev/null 2>&1 \
    || warn "netfilter-persistent save gagal; fail rules.v4 tetap disimpan terus."
  systemctl enable netfilter-persistent.service >/dev/null 2>&1 \
    || warn "netfilter-persistent.service tidak dapat di-enable."
  netfilter-persistent reload >/dev/null 2>&1 \
    || warn "netfilter-persistent reload gagal; peraturan sudah aktif untuk sesi ini."
else
  warn "netfilter-persistent tiada; unit sandaran akan memulihkan peraturan semasa boot."
fi

# Unit sandaran: restore peraturan selepas rangkaian/nftables/ufw dan sebelum
# Xray bermula. Ini juga melindungi daripada isu service netfilter-persistent
# yang tidak memulihkan rules pada sesetengah Ubuntu 24.04.
cat > /etc/systemd/system/xray-iptables.service <<'EOF'
[Unit]
Description=Pulihkan peraturan iptables Xray
After=network-pre.target nftables.service ufw.service netfilter-persistent.service
Before=xray.service xray@config.service xray@none.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'iptables-restore < /etc/iptables.up.rules'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable xray-iptables.service >/dev/null 2>&1 \
  || warn "Unit sandaran xray-iptables.service tidak dapat di-enable."

# ------------------- PERKHIDMATAN XRAY ------------------------
step "Aktifkan perkhidmatan Xray"
systemctl daemon-reload

if systemctl is-enabled --quiet xray.service 2>/dev/null; then
  systemctl disable xray.service >/dev/null 2>&1 \
    || warn "xray.service tidak dapat di-disable."
fi
systemctl stop xray.service >/dev/null 2>&1 || true

for port in 80 443; do
  if port_busy "$port"; then
    die "Port $port digunakan oleh proses lain sebelum Xray dimulakan: $(port_info "$port")"
  fi
done

for profile in config none; do
  unit="xray@$profile.service"
  systemctl enable "$unit" >/dev/null 2>&1 || die "Gagal enable $unit."
  systemctl restart "$unit" || die "$unit gagal dimulakan. Semak journalctl -u $unit."
done

for unit in xray@config.service xray@none.service; do
  if ! wait_active "$unit"; then
    journal_tail=$(journalctl -u "$unit" -n 30 --no-pager 2>/dev/null || true)
    if [[ -n "$journal_tail" ]]; then
      printf '%s\n' "$journal_tail" >&2
    fi
    die "$unit tidak aktif. Semak journalctl -u $unit."
  fi
done
ok "xray@config dan xray@none aktif."

if ! save_domain_metadata; then
  warn "Gagal mengemas kini metadata domain di /root/domain dan /etc/xray/domain."
fi

# Hidupkan semula pelayan web yang tadi dihentikan. Kegagalan nginx (contohnya
# kerana port 80/443 kini digunakan oleh Xray) hanya diberi amaran dan tidak
# menggagalkan pemasangan Xray.
restore_web_services || true

install_complete=true

# ------------------- SKRIP MENU -------------------------------
step "Muat turun skrip menu"
download_helpers() {
  local -a names=(port-xray certv2ray trojaan xraay)
  local -a urls=(
    "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/change-port/port-xray2.sh"
    "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/cert.sh"
    "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/menu/trojaan2.sh"
    "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/menu/xraay2.sh"
  )
  local i name url tmp success failed=()
  local script_dir="" source_note=""
  script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)

  patch_cert_helper() {
    local file="$1"
    sed -i -e 's/-k ec-256/-k ec-384/g' -e 's/--keylength ec-256/--keylength ec-384/g' "$file" 2>/dev/null || true
  }

  mkdir -p /usr/bin
  for i in "${!names[@]}"; do
    name=${names[$i]}
    url=${urls[$i]}
    tmp="$TMP/$name"
    success=false
    source_note=""

    if [[ "$name" == "certv2ray" ]]; then
      if [[ -n "$script_dir" && -s "$script_dir/cert.sh" ]] \
         && grep -q -- '-k ec-384' "$script_dir/cert.sh" 2>/dev/null \
         && ! grep -q -- '-k ec-256' "$script_dir/cert.sh" 2>/dev/null \
         && ! grep -q -- '--keylength ec-256' "$script_dir/cert.sh" 2>/dev/null \
         && [[ "$(head -c 2 "$script_dir/cert.sh" 2>/dev/null || true)" == '#!' ]]; then
        if install -m 0755 -o root -g root "$script_dir/cert.sh" "/usr/bin/$name"; then
          success=true
          source_note=" (daripada $script_dir/cert.sh)"
        fi
      fi
      if [[ "$success" != true && -s "/usr/bin/$name" ]] \
         && grep -q -- '-k ec-384' "/usr/bin/$name" 2>/dev/null \
         && ! grep -q -- '-k ec-256' "/usr/bin/$name" 2>/dev/null \
         && ! grep -q -- '--keylength ec-256' "/usr/bin/$name" 2>/dev/null \
         && [[ "$(head -c 2 "/usr/bin/$name" 2>/dev/null || true)" == '#!' ]]; then
        success=true
        source_note=" (sedia ada, EC-384)"
      fi
    fi

    if [[ "$success" != true ]]; then
      if curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
          -o "$tmp" "$url"; then
        if [[ -s "$tmp" ]] && [[ "$(head -c 2 "$tmp" 2>/dev/null || true)" == '#!' ]]; then
          if [[ "$name" == "certv2ray" ]]; then
            patch_cert_helper "$tmp"
          fi
          if install -m 0755 -o root -g root "$tmp" "/usr/bin/$name"; then
            success=true
          fi
        fi
      fi
    fi

    if [[ "$success" != true ]] && command -v wget >/dev/null 2>&1; then
      rm -f "$tmp"
      if wget -q --timeout=30 --tries=3 -O "$tmp" "$url" 2>/dev/null; then
        if [[ -s "$tmp" ]] && [[ "$(head -c 2 "$tmp" 2>/dev/null || true)" == '#!' ]]; then
          if [[ "$name" == "certv2ray" ]]; then
            patch_cert_helper "$tmp"
          fi
          if install -m 0755 -o root -g root "$tmp" "/usr/bin/$name"; then
            success=true
          fi
        fi
      fi
    fi

    if [[ "$success" == true ]]; then
      ok "Skrip $name siap${source_note}."
    else
      warn "Gagal muat turun skrip $name; fail lama (jika ada) dikekalkan."
      failed+=("$name")
    fi
  done

  if (( ${#failed[@]} > 0 )); then
    warn "Skrip menu yang gagal dikemas kini: ${failed[*]}. Pemasangan Xray tetap berjaya."
  fi
}
download_helpers || true

ok "Xray aktif pada $endpoint melalui xray@config dan xray@none."
