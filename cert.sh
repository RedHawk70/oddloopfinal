#!/bin/bash
# Renew SSL certificate untuk Xray.
# Perkhidmatan yang memegang port 80 dihentikan sementara dan dihidupkan semula
# selepas selesai, termasuk jika berlaku ralat.

GitUser="RedHawk70"

source /var/lib/premium-script/ipvps.conf 2>/dev/null || true

ACME_SH="/root/.acme.sh/acme.sh"
CERT_DIR="/usr/local/etc/xray"
DOMAIN_FILE="${CERT_DIR}/domain"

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
    if systemctl start "$unit"; then
      echo -e "\e[0;32m[OK] ${unit} dihidupkan semula.\e[0m"
    else
      echo -e "\e[0;31m[X] Gagal menghidupkan semula ${unit}.\e[0m" >&2
      failed=1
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

domain=""
if [[ -r "$DOMAIN_FILE" ]]; then
  domain=$(tr -d '[:space:]' < "$DOMAIN_FILE")
fi
if [[ -z "$domain" ]]; then
  echo -e "\e[0;31m[X] Domain tidak dijumpai dalam ${DOMAIN_FILE}.\e[0m" >&2
  exit 1
fi

if [[ ! -x "$ACME_SH" ]]; then
  echo -e "\e[0;31m[X] acme.sh tidak dijumpai di ${ACME_SH}.\e[0m" >&2
  exit 1
fi

clear 2>/dev/null || true
echo "start"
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

issue_rc=0
"$ACME_SH" --issue -d "$domain" --standalone -k ec-256 || issue_rc=$?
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
