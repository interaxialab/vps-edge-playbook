# Базовая настройка и Hardening VPN-сервера (Ubuntu 24.04)

Сборник критических правил и исправлений, проверенных на боевых VPS (Ubuntu 24.04, Xray 26.x, Hysteria 2.14+, Nginx 1.24, Certbot). Эти пункты закрывают самые частые «тихие» ошибки из типовых гайдов.

---

## 1. Ядро и сеть (`/etc/sysctl.d/99-vpn.conf`)

Включаем `BBR` + `fq` (и при желании увеличиваем UDP-буферы под Hysteria 2 / QUIC) и отключаем системный IPv6, если провайдер не выдал чистый IPv6:

```ini
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
# Опционально под Hysteria 2 (QUIC) на 2 GB RAM:
# net.core.rmem_max = 8388608
# net.core.wmem_max = 8388608
```
Применение: `sysctl --system`.

---

## 2. SSH на нестандартном порту (`2244`) — главная ловушка Ubuntu 24.04

В OpenSSH для большинства директив действует правило **first-match-wins** (побеждает **первое** встреченное значение), а `Include /etc/ssh/sshd_config.d/*.conf` стоит в начале `sshd_config` и читается по алфавиту. Хостеры часто кладут `/etc/ssh/sshd_config.d/01-hoster.conf` с `PermitRootLogin yes`, который **перекрывает** `99-hardening.conf`!

1. Создавайте конфиг с префиксом **`00-`**:
   ```bash
   cat << 'EOF' > /etc/ssh/sshd_config.d/00-hardening.conf
   Port 2244
   PermitRootLogin prohibit-password
   PasswordAuthentication no
   KbdInteractiveAuthentication no
   PubkeyAuthentication yes
   X11Forwarding no
   EOF
   ```
   *(Если на существующем сервере `Port 2244` уже прописан в `99-hardening.conf`, не дублируйте `Port` в двух файлах — директива накопительная.)*
2. **Отключите `ssh.socket`** (в Ubuntu 24.04 сокет-активация игнорирует `Port` из `sshd_config` и держит порт `22`):
   ```bash
   systemctl disable --now ssh.socket
   systemctl mask ssh.socket      # защита от повторного включения при apt upgrade
   systemctl enable --now ssh
   ```
3. **Всегда проверяйте эффективную конфигурацию через `sshd -T`** (а не чтением файлов) и тестируйте новый вход при открытой резервной SSH-сессии / VNC-консоли хостера:
   ```bash
   sshd -t && sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication|x11forwarding) '
   ```
4. **Не ставьте `OOMScoreAdjust` для `ssh.service`:** мастер `sshd` сам ставит себе `-1000`, а значение из systemd-юнита наследуют все SSH-сессии и дочерние процессы.
5. **Не ставьте `MaxAuthTries 3`:** клиенты с несколькими ключами в `ssh-agent` исчерпают попытки до нужного ключа. Используйте `IdentitiesOnly yes` на клиентах.

---

## 3. UFW и NAT для Hysteria 2 (Port Hopping)

* Разрешите только нужные порты: `2244/tcp` (SSH), `80/tcp` (ACME), `443/tcp` (основной / decoy), `2083/tcp` (XHTTP + REALITY), `2053/tcp` (резерв gRPC), `8443/tcp`, `8443/udp`, и `20000:50000/udp`.
* Для port-hopping в `/etc/ufw/before.rules` добавляется таблица `*nat` с правилом:
  ```text
  -A PREROUTING -i eth0 -p udp --dport 20000:50000 -j REDIRECT --to-ports 8443
  ```
* Не ставьте пакеты `iptables-persistent` / `netfilter-persistent` — они конфликтуют с `ufw`.

---

## 4. TLS-сертификаты Let's Encrypt: раздельные lineage + `webroot`

> [!WARNING]
> **Частая ошибка:** один SAN-сертификат на основной домен `<MAIN_DOMAIN>` и Cloudflare-домен `<CF_DOMAIN>` через `certbot --nginx`. Если Cloudflare-проверка сорвётся (WAF, Bot Fight Mode, Always Use HTTPS), **протухнет сертификат основного домена**, сломав Hysteria 2, gRPC и REALITY decoy.

### Правильная схема
1. Выпускайте **два раздельных ECDSA-сертификата** методом `webroot` (`-w /var/www/site`, certbot не редактирует `edge.conf`):
   ```bash
   certbot certonly --webroot -w /var/www/site --cert-name <MAIN_DOMAIN> -d <MAIN_DOMAIN> --key-type ecdsa
   certbot certonly --webroot -w /var/www/site --cert-name <CF_DOMAIN> -d <CF_DOMAIN> --key-type ecdsa
   ```
2. В Nginx разделите SSL-блок на два независимых `server { ... }` (блок `<MAIN_DOMAIN>` идёт **первым** — отвечает по умолчанию для REALITY decoy и запросов без SNI; слушает `127.0.0.1:8444 ssl http2`, `2053 ssl http2`, `8443 ssl http2`).
3. Сделайте **lineage-aware deploy-hook** `/etc/letsencrypt/renewal-hooks/deploy/reload-edge.sh` (`chmod +x`), чтобы сертификат Hysteria копировался **только** при продлении `<MAIN_DOMAIN>`:
   ```bash
   #!/usr/bin/env bash
   set -euo pipefail
   if [[ "${RENEWED_LINEAGE:-}" == "/etc/letsencrypt/live/<MAIN_DOMAIN>" ]]; then
     install -o hysteria -g hysteria -m 640 "$RENEWED_LINEAGE/fullchain.pem" /etc/hysteria/cert.crt
     install -o hysteria -g hysteria -m 600 "$RENEWED_LINEAGE/privkey.pem" /etc/hysteria/cert.key
     systemctl restart hysteria-server
   fi
   nginx -t && systemctl reload nginx
   ```
4. Проверьте `certbot renew --dry-run` и убедитесь, что `certbot.timer` в статусе `active`.

---

## 5. Закрытие локальной сети и BitTorrent для VPN-клиентов (критическая безопасность!)

> [!CAUTION]
> **Реальная уязвимость из аудитов:** Xray 26.x закрывает частные адреса встроенными `finalRules` в `freedom`, **а Hysteria 2 по умолчанию НЕ закрывает ничего!** Без ACL клиент Hysteria 2 может подключиться к `127.0.0.1:2244` (SSH), `127.0.0.1:8444`, `127.0.0.1:10808` (WARP SOCKS) и частным сетям хостера. Кроме того, `ufw` **не фильтрует** трафик VPN-клиентов к **собственному публичному IP сервера** (он считается локальным).

1. **В Xray (`routing.rules` — самыми первыми правилами!):**
   ```json
   {
     "type": "field",
     "ip": ["geoip:private", "<SERVER_PUBLIC_IP>/32"],
     "outboundTag": "block"
   },
   {
     "type": "field",
     "protocol": ["bittorrent"],
     "outboundTag": "block"
   }
   ```
2. **В Hysteria 2 (`/etc/hysteria/config.yaml` — в начале `acl.inline`):**
   ```yaml
   acl:
     inline:
       - reject(0.0.0.0/8)
       - reject(10.0.0.0/8)
       - reject(100.64.0.0/10)
       - reject(127.0.0.0/8)
       - reject(169.254.0.0/16)
       - reject(172.16.0.0/12)
       - reject(192.168.0.0/16)
       - reject(224.0.0.0/3)
       - reject(::1/128)
       - reject(fc00::/7)
       - reject(fe80::/10)
       - reject(localhost)
       - reject(<SERVER_PUBLIC_IP>/32)
   ```
   *(ACL Hysteria проверяет IP в том числе после резолва домена — `localtest.me` тоже блокируется. BitTorrent Hysteria не распознаёт, поэтому торренты на клиенте пускайте мимо VPN.)*
3. **Все внутренние сервисы (API, SOCKS, боты, БД) слушайте строго на `127.0.0.1`, никогда на `0.0.0.0`.**

---

## 6. Права на конфиги и ловушка при автоматических правках

* `/usr/local/etc/xray/config.json` **должен принадлежать `root:xray` с правами `640`**.
  * **Частая ошибка скриптов:** `shutil.copy2` или атомарная перезапись от `root` без явного `chown root:xray` меняет владельца на `root:root 640`, после чего `xray run -test` от `root` проходит успешно, а `systemctl restart xray` (от `User=xray`) падает с `permission denied`!
  * Всегда после правки выполняйте `chown root:xray /usr/local/etc/xray/config.json && chmod 640 /usr/local/etc/xray/config.json`.
* `/etc/hysteria/config.yaml` — `640 root:hysteria`; `/etc/nginx/sites-available/edge.conf` — `600 root:root`; `/root/backups/*` — `700 root:root`.

---

## 7. Отказоустойчивость на слабом VPS (1 vCPU / 2 GB RAM)

1. **Автоперезапуск и защита от OOM-killer** (см. [`templates/systemd-vpn-resilience.conf`](../templates/systemd-vpn-resilience.conf)):
   * По умолчанию у `nginx` и `hysteria-server` часто стоит `Restart=no`. Через systemd drop-in задайте `Restart=on-failure`, `RestartSec=3s` и `OOMScoreAdjust=-500` для `xray`, `hysteria-server`, `nginx`.
2. **Swap 1 GB (`/swapfile`):** на VPS с 2 GB RAM, если там живёт ещё и Telegram-бот/скрипты, создайте `/swapfile` 1 GB (`chmod 600`, `vm.swappiness=10` в `/etc/sysctl.d/98-swap.conf`).
3. **Ограничение логов:** `/etc/systemd/journald.conf.d/size.conf` → `SystemMaxUse=150M` (иначе `journald` легко съедает 300+ МБ диска и 170+ МБ RAM).
4. **Изоляция соседних ботов/сервисов** (см. [`templates/systemd-bot-hardening.conf`](../templates/systemd-bot-hardening.conf)):
   * Непривилегированный пользователь `bots`, `MemoryMax=400M`, `MemorySwapMax=128M`, `OOMScoreAdjust=500`, `ProtectSystem=strict`, `InaccessiblePaths` на `/etc/hysteria`, `/usr/local/etc/xray`, `/etc/nginx`, `/etc/letsencrypt`, `/root/backups`.
   * Проверка: `systemd-analyze security <unit>` — цель `OK` (`< 5.0`), а не `EXPOSED`.
   * У ботов с терминалом/инструментами **никогда** не включайте allow-all — только явный allowlist ID пользователей/чатов.
5. **Обязательная пост-проверка после любых работ:**
   ```bash
   xray run -test -config /usr/local/etc/xray/config.json
   nginx -t
   systemctl is-active xray hysteria-server nginx ssh
   ```
