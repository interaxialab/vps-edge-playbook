# Аварийный российский Relay (входной узел на случай белых списков)

> [!IMPORTANT]
> **Это аварийный резерв, а не схема по умолчанию.** Поднимайте его только тогда, когда на вашем провайдере/мобильном операторе перестали пробиваться вообще любые прямые зарубежные IP (включая новый чистый IP и `XHTTP`).

---

## 1. Когда нужен РФ Relay, а когда нет

| Симптом (проверять с мобильного/домашнего интернета без VPN) | Причина | Что делать |
|---|---|---|
| Соседние IP в подсети зарубежного VPS пингуются, а ваш IP — нет | Точечный `/32` IP-бан | Дешевле и быстрее взять 2-й IPv4 + `sendThrough` (см. [`03-xhttp-reality-and-cascade.md`](03-xhttp-reality-and-cascade.md)) |
| На Wi-Fi работает, а на мобильном LTE не открывается **ни один** зарубежный IP (включая Cloudflare), но открываются российские сайты | **Мобильные белые списки (allowlist)** | Нужен российский relay-узел |
| Не открывается ничего, включая российские сервисы | Отключён интернет | Relay не поможет |

### Важные предостережения
1. **Никогда не ставьте VPN-relay на сервер, где работает ваш боевой сайт/проект.** Российские хостеры могут заблокировать VPS за проксирование трафика — не смешивайте личный обход и продакшн-проекты.
2. **География и бюджет (на конец 2026):** для пользователей на Дальнем Востоке реальные локальные ЦОД во Владивостоке/Хабаровске стоят заметно дороже московских (обычно от ~900–1 000 ₽/мес, большинство дешёвых предложений в поиске фактически находятся в Москве и добавляют +130 мс крюка).
3. **Анонимность:** российский хостер знает владельца VPS (KYC/оплата картой РФ). Не раздавайте адрес такого узла посторонним.

---

## 2. Архитектура «Zero-Key L4 Relay» (`nftables`)

```text
Клиент ──► ENTRY (РФ VPS: только L4 DNAT + masquerade) ──► EXIT (зарубежный VPS: Xray / Hysteria 2)
```

**Главный принцип безопасности: на российском узле НЕТ ни одного ключа VPN, сертификата, UUID или Xray.**
* Шифрование сквозное — от устройства до зарубежного выходного сервера.
* Выходной сервер менять вообще не требуется.
* Для обслуживания двух выходных серверов через один РФ-узел достаточно развести порты:
  * Выход №1: `443/tcp → EXIT1:443`, `2083/tcp → EXIT1:2083`, `8443/udp → EXIT1:8443`
  * Выход №2: `4443/tcp → EXIT2:443`, `2087/tcp → EXIT2:2083`, `9443/udp → EXIT2:8443`
  * Сам узел: `2244/tcp` (SSH).
* DNS-запись на российский IP **не создавать** — клиенты подключаются по IP (сохраняя прежний SNI/TLS выходного сервера).

---

## 3. Минимальная конфигурация `nftables` на Ubuntu 24.04

1. Включите IP forwarding и BBR (`/etc/sysctl.d/99-relay.conf`):
   ```ini
   net.ipv4.ip_forward = 1
   net.core.default_qdisc = fq
   net.ipv4.tcp_congestion_control = bbr
   net.ipv6.conf.all.disable_ipv6 = 1
   net.ipv6.conf.default.disable_ipv6 = 1
   ```
   Применить: `sysctl --system`.
2. Пример `/etc/nftables.conf` (подставьте свои `<EXIT1_IP>`, `<EXIT2_IP>` и имя сетевого интерфейса `eth0`; **перед применением поставьте автооткат через `systemd-run --on-active=180`**, чтобы не потерять SSH!):
   ```nft
   #!/usr/sbin/nft -f
   flush ruleset

   define WAN_IF = "eth0"
   define EXIT1  = <EXIT1_IP>
   define EXIT2  = <EXIT2_IP>

   table inet filter {
     chain input {
       type filter hook input priority 0; policy drop;
       iif "lo" accept
       ct state established,related accept
       ct state invalid drop
       tcp dport 2244 accept
       icmp type echo-request limit rate 5/second accept
     }
     chain forward {
       type filter hook forward priority 0; policy drop;
       ct state established,related accept
       ct state invalid drop
       ip daddr $EXIT1 tcp dport { 443, 2083, 2053 } accept
       ip daddr $EXIT1 udp dport 8443 accept
       ip daddr $EXIT2 tcp dport { 443, 2083, 2053 } accept
       ip daddr $EXIT2 udp dport 8443 accept
     }
     chain output {
       type filter hook output priority 0; policy accept;
     }
   }

   table ip nat {
     chain prerouting {
       type nat hook prerouting priority dstnat; policy accept;
       iifname $WAN_IF tcp dport 443  dnat to $EXIT1:443
       iifname $WAN_IF tcp dport 2083 dnat to $EXIT1:2083
       iifname $WAN_IF udp dport 8443 dnat to $EXIT1:8443
       iifname $WAN_IF tcp dport 4443 dnat to $EXIT2:443
       iifname $WAN_IF tcp dport 2087 dnat to $EXIT2:2083
       iifname $WAN_IF udp dport 9443 dnat to $EXIT2:8443
     }
     chain postrouting {
       type nat hook postrouting priority srcnat; policy accept;
       oifname $WAN_IF ip daddr { $EXIT1, $EXIT2 } masquerade
     }
   }
   ```
3. Проверка и запуск:
   ```bash
   nft -c -f /etc/nftables.conf && systemctl enable --now nftables
   ```
4. **На клиенте:** просто замените `address` на `<RU_ENTRY_IP>` (и порт на `2083` / `2087`), оставив `sni`, `publicKey`, `shortId`, `path` и `uuid` выходного сервера без изменений!
