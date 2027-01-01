#!/bin/bash
# Renew SSL certificate untuk Xray.
# Perkhidmatan yang memegang port 80 dihentikan sementara dan dihidupkan semula
# selepas selesai, termasuk jika berlaku ralat.

GitUser="RedHawk70"

source /var/lib/premium-script/ipvps.conf 2>/dev/null || true

ACME_SH="/root/.acme.sh/acme.sh"
ACME_HOME="/root/.acme.sh"
ACME_URL="https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"
ACME_FALLBACK_URL="https://raw.githubusercontent.com/NiL070/oddloop/main/acme.sh"
CERT_DIR="/usr/local/etc/xray"
DOMAIN_FILE="${CERT_DIR}/domain"
CERT_SCRIPT_VERSION="2027-01-01-ec384-v4"

declare -a STOPPED_UNITS=()

stop_unit_if_active() {
  local unit="$1"
  if systemctl is-active --quiet "$unit"; then
    if systemctl stop "$unit"; then
      STOPPED_UNITS+=("$unit")
      echo -e "\e[0;33m[!] ${unit} dihentikan sementara.\e[0m"
    else
      echo -e "\e[0;31m[X] Gagal menghentikan ${unit}.\e[0m" >&2
      return 1
    fi
  fi
  return 0
}

restore_units() {
  local unit
  local failed=0
  if ((${#STOPPED_UNITS[@]} == 0)); then
    return 0
  fi
  for unit in "${STOPPED_UNITS[@]}"; do
    if systemctl start "$unit" >/dev/null 2>&1; then
      echo -e "\e[0;32m[OK] ${unit} dihidupkan semula.\e[0m"
    else
      case "$unit" in
        xray.service|xray@none.service)
          echo -e "\e[0;31m[X] Gagal menghidupkan semula ${unit}.\e[0m" >&2
          failed=1
          ;;
        nginx.service)
          echo -e "\e[0;33m[!] nginx gagal dihidupkan semula secara automatik. Kemungkinan port 80/443 sedang digunakan oleh Xray. Semak 'systemctl status nginx' dan 'ss -ltnp | grep -E :(80|443)'; ubah listen nginx atau hentikan Xray jika perlu.\e[0m" >&2
          ;;
        *)
          echo -e "\e[0;33m[!] ${unit} gagal dihidupkan semula. Semak 'systemctl status ${unit}'.\e[0m" >&2
          ;;
      esac
    fi
  done
  STOPPED_UNITS=()
  return "$failed"
}

cleanup() {
  local rc=$?
  trap - EXIT INT TERM HUP
  if ((${#STOPPED_UNITS[@]} > 0)); then
    restore_units || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

acme_key_is_p384() {
  local key="$1" info
  [[ -s "$key" ]] || return 1
  info=$(LC_ALL=C openssl pkey -in "$key" -text -noout 2>/dev/null || true)
  [[ "$info" == *secp384r1* || "$info" == *P-384* ]]
}

# Buang state domain ec-256 yang lama dengan selamat supaya acme.sh tidak
# memakai semula Le_Keylength lama atau gagal kerana kunci lama sudah wujud.
prepare_acme_ec384_state() {
  local target_domain="$1"
  local domain_dir="$ACME_HOME/${target_domain}_ecc"
  local conf="$domain_dir/${target_domain}.conf"
  local key="$domain_dir/${target_domain}.key"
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
  backup="$backup_root/${target_domain}-${stamp}-$$"
  mkdir -p "$backup_root" || return 1
  echo -e "\e[0;33m[!] State acme.sh lama untuk ${target_domain} dikesan (Le_Keylength='${conf_keylength:-tiada}'). Sandaran ke ${backup}...\e[0m"
  if ! mv "$domain_dir" "$backup/"; then
    echo -e "\e[0;31m[X] Gagal memindahkan state acme.sh lama ${domain_dir}.\e[0m" >&2
    return 1
  fi
  echo -e "\e[0;32m[OK] State lama disandarkan; sijil akan dikeluarkan semula dengan EC-384.\e[0m"
  return 0
}

domain=""
if [[ -r "$DOMAIN_FILE" ]]; then
  domain=$(tr -d '[:space:]' < "$DOMAIN_FILE")
fi
if [[ -z "$domain" ]]; then
  echo -e "\e[0;31m[X] Domain tidak dijumpai dalam ${DOMAIN_FILE}.\e[0m" >&2
  exit 1
fi

if [[ ! -s "$ACME_SH" ]] || ! grep -q 'PROJECT_NAME="acme.sh"' "$ACME_SH" 2>/dev/null; then
  mkdir -p "$ACME_HOME" || exit 1
  chmod 700 "$ACME_HOME" 2>/dev/null || true
  if command -v curl >/dev/null 2>&1; then
    if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
        -o "$ACME_SH" "$ACME_URL"; then
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 120 \
        -o "$ACME_SH" "$ACME_FALLBACK_URL" || exit 1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if ! wget -q --timeout=30 --tries=3 -O "$ACME_SH" "$ACME_URL"; then
      wget -q --timeout=30 --tries=3 -O "$ACME_SH" "$ACME_FALLBACK_URL" || exit 1
    fi
  else
    echo -e "\e[0;31m[X] curl/wget tiada; tidak dapat memuat turun acme.sh.\e[0m" >&2
    exit 1
  fi
  if ! grep -q 'PROJECT_NAME="acme.sh"' "$ACME_SH" 2>/dev/null; then
    echo -e "\e[0;31m[X] Fail acme.sh yang dimuat turun tidak sah.\e[0m" >&2
    exit 1
  fi
  chmod +x "$ACME_SH" || exit 1
fi
if [[ ! -x "$ACME_SH" ]]; then
  chmod +x "$ACME_SH" || exit 1
fi

clear 2>/dev/null || true
echo "start"
echo "cert.sh versi ${CERT_SCRIPT_VERSION}"
sleep 0.5

# Hentikan perkhidmatan yang mungkin memegang port 80.
# xray@config.service (port 443) tidak dihentikan dan akan di-restart selepas sijil baharu dipasang.
for unit in xray@none.service xray.service nginx apache2 httpd caddy; do
  stop_unit_if_active "$unit" || exit 1
done

# Pastikan port 80 benar-benar bebas sebelum cabaran standalone acme.sh.
if command -v ss >/dev/null 2>&1 && \
   ss -ltnH '( sport = :80 )' 2>/dev/null | grep -q .; then
  echo -e "\e[0;31m[X] Port 80 masih digunakan oleh proses lain. Renew dibatalkan.\e[0m" >&2
  exit 1
fi

echo -e "\e[0;32mStart renew your Certificate SSL\e[0m"
sleep 1

"$ACME_SH" --upgrade --auto-upgrade || \
  echo -e "\e[0;33m[!] Acme upgrade gagal; cuba teruskan dengan versi sedia ada.\e[0m" >&2
"$ACME_SH" --set-default-ca --server letsencrypt || \
  echo -e "\e[0;33m[!] Tetapan CA default gagal; cuba teruskan.\e[0m" >&2

prepare_acme_ec384_state "$domain" || exit 1

issue_rc=0
"$ACME_SH" --issue -d "$domain" --standalone -k ec-384 || issue_rc=$?
# Kod 2 bermakna sijil masih sah dan acme.sh melangkau pengeluaran baharu.
if (( issue_rc != 0 && issue_rc != 2 )); then
  echo -e "\e[0;31m[X] Gagal mengeluarkan sijil untuk ${domain}.\e[0m" >&2
  exit 1
fi

"$ACME_SH" --installcert -d "$domain" \
  --fullchainpath "${CERT_DIR}/xray.crt" \
  --keypath "${CERT_DIR}/xray.key" --ecc || {
    echo -e "\e[0;31m[X] Gagal memasang sijil ke ${CERT_DIR}.\e[0m" >&2
    exit 1
  }

if [[ ! -s "${CERT_DIR}/xray.crt" || ! -s "${CERT_DIR}/xray.key" ]]; then
  echo -e "\e[0;31m[X] Fail sijil/kunci tidak lengkap di ${CERT_DIR}.\e[0m" >&2
  exit 1
fi

if ! acme_key_is_p384 "${CERT_DIR}/xray.key"; then
  echo -e "\e[0;31m[X] Kunci sijil yang dipasang masih bukan EC-384. Siasat state acme.sh di ${ACME_HOME}.\e[0m" >&2
  exit 1
fi
echo -e "\e[0;32m[OK] Sijil EC-384 dipasang untuk ${domain}.\e[0m"

restore_failed=0
restore_units || restore_failed=1

# xray@config.service membaca sijil semasa mula; restart supaya sijil baharu digunakan.
config_failed=0
if systemctl is-active --quiet xray@config.service; then
  if systemctl restart xray@config.service; then
    echo -e "\e[0;32m[OK] xray@config.service dimulakan semula dengan sijil baharu.\e[0m"
  else
    echo -e "\e[0;31m[X] Gagal restart xray@config.service.\e[0m" >&2
    config_failed=1
  fi
fi

if (( restore_failed || config_failed )); then
  exit 1
fi

echo "Done"
sleep 0.5
echo -e "\e[0;32m All finished ! \e[0m"
sleep 1
clear 2>/dev/null || true
