#!/bin/bash

GitUser="RedHawk70"
#curl https://rclone.org/install.sh | bash
# rclone v2
#wget https://rclone.org/install.sh
#chmod +x install.sh
#./install.sh
#printf "q\n" | rclone config

# rclone v3
#wget https://raw.githubusercontent.com/JebonRX/test/main/setup/rclone-v1.72.1-linux-amd64.zip
cd /root
LATEST=$(curl -s https://api.github.com/repos/rclone/rclone/releases/latest | grep tag_name | cut -d '"' -f4)
wget -O rclone.zip https://github.com/rclone/rclone/releases/download/${LATEST}/rclone-${LATEST}-linux-amd64.zip
unzip -o rclone.zip
cd rclone-${LATEST}-linux-amd64
cp rclone /usr/local/bin/
chmod 755 /usr/local/bin/rclone
rclone version
sleep 5

#wget -O /root/.config/rclone/rclone.conf "https://raw.githubusercontent.com/JebonRX/test/main/others/rclone.conf"
#git clone  https://github.com/MrMan21/wondershaper.git &> /dev/null
#cd wondershaper
#make install

# wonder v2
git clone https://github.com/MrMan21/wondershaper.git
cd wondershaper
chmod +x wondershaper
cp wondershaper /usr/local/bin/
cd
rm -rf wondershaper
cd /usr/bin
wget -O autobackup "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/system/autobackup.sh"
wget -O backup "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/system/backup.sh"
wget -O bckp "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/system/bckp.sh"
wget -O restore "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/system/restore.sh"
#wget -O strt "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/system/strt.sh"
wget -O limit-speed "https://raw.githubusercontent.com/${GitUser}/oddloopfinal/main/limit-speed.sh"
chmod +x autobackup
chmod +x backup
chmod +x bckp
chmod +x restore
#chmod +x strt
chmod +x limit-speed
chmod +x clear-log

cat <<EOF > /root/.config/rclone/rclone.conf
[dr]
type = drive
scope = drive
token = {"access_token":"ya29.a0AehfTOkNlZIylXXpz5aKg46kHycjSFDiDicMiUlqKvV5m1cK-Ytrjn9tdbf2IN4NKheMJyKPrERH2EErW6z4NV1-M16YSB037SkQw1y5mu8z5JHCcKG3bav9dYDcP-WxGAjw6ZG5U62i8U99k7TZtDauBaznqHAgIBwS28NIzh5mOKUuvhod0Qv68k_me65BY7ke4tq3aCgYKAUYSARUSFQHGX2MiCfYCMYdwf4K02Seg1Hezeg0207","token_type":"Bearer","refresh_token":"1//0gpPaBlDJuGhHCgYIARAAGBASSQF-L9IrYQH9Sra-Dk72BspBADGEWs4xW59KEAPzsvieV9RQaVh3IRkNZyKaOFCqwXTkeLY4o1iMW66AIKlG4yTcFwUFUUd-w7o","expiry":"2026-11-29T02:00:01.341827548+08:00","expires_in":3599}
client_id = 1027481433067-qslcjtkh61nuetnm4qh3op0d8qiqu2g1.apps.googleusercontent.com
client_secret = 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
team_drive = 

[mega]
type = mega
user = aznilwan2@gmail.com
pass = NM-dJHg3Spg-qkiuhbMCOlm7m-4CIfK4Gg
session_id = 1WdgrAP6ZVDCpr_v6lY-XWJsT241OWxYdVZvXU3TKPHhtjyM-r6_lFIdSA
master_key = Zc2H7QychzfZg3GhFJe8Yg==
EOF

# install speedtest ookla latest
# 1️⃣ Update package list
#apt-get update

# 2️⃣ Pasang curl kalau belum ada
#apt-get install curl -y

# 3️⃣ Tambah repository rasmi Ookla
curl -s https://packagecloud.io/install/repositories/ookla/speedtest-cli/script.deb.sh | bash

# 4️⃣ Pasang Speedtest CLI
apt-get install speedtest -y

# 5️⃣ Jalankan ujian speed
#speedtest

#Buat script helper systemd
cat <<'EOF' > /usr/local/bin/limit-speed-apply.sh
#!/bin/bash
LIMIT_FILE="/home/limit"

if [[ -f "$LIMIT_FILE" ]] && [[ -s "$LIMIT_FILE" ]]; then
    read NIC DOWN UP < "$LIMIT_FILE"
    wondershaper -c -a "$NIC" 2>/dev/null
    wondershaper -a "$NIC" -d $((DOWN*1000)) -u $((UP*1000))
fi
EOF

chmod +x /usr/local/bin/limit-speed-apply.sh


#Buat systemd service untuk auto-apply limit saat boot
cat <<EOF > /etc/systemd/system/limit-speed.service
[Unit]
Description=Apply bandwidth limit with wondershaper
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/limit-speed-apply.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

# start limit speed boot
systemctl daemon-reload
systemctl start limit-speed.service
#systemctl status limit-speed.service
systemctl enable limit-speed.service

#AUTO CLEAR LOG VPS EVERY 5 HOURS
tee /etc/systemd/system/clear-log.service > /dev/null <<'EOF'
[Unit]
Description=Run clear-log script

[Service]
Type=oneshot
ExecStart=/bin/bash /usr/bin/clear-log
EOF

#systemd timer (setiap 5 jam)
tee /etc/systemd/system/clear-log.timer > /dev/null <<'EOF'
[Unit]
Description=Run clear-log every 5 hours

[Timer]
OnBootSec=10min
OnUnitActiveSec=5h
Persistent=true

[Install]
WantedBy=timers.target
EOF

# Reload & enable timer
systemctl daemon-reload
systemctl enable --now clear-log.timer

#done
rm -r set-br.sh
rm -r rclone.zip
sleep 1
