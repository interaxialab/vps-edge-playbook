# VPS Edge Playbook (2026)

Практическая база знаний и рабочие конфигурации для построения отказоустойчивого личного VPN-сервера в условиях современного DPI / ТСПУ (конец 2026 года): **`Xray 26+` (`VLESS + XHTTP + REALITY` + `xmux`)**, **разделение входного и выходного IP (`Ingress ≠ Egress`)**, **каскадный мост `Entry → Exit`**, **сплит-роутинг Google/AI через `WARP IPv6` с авторотацией**, **`Hysteria 2`** и **hardening Ubuntu 24.04**.

> [!NOTE]
> Все материалы очищены от персональных данных, реальных IP-адресов, доменов и ключей. Используйте только для собственной инфраструктуры и законных задач доступа/тестирования сетей.

---

## Архитектура, которая реально выживает в 2026 году

```mermaid
flowchart LR
    Client["Клиент (Happ / AmneziaVPN 5.1+)<br/>VLESS + XHTTP + REALITY<br/>xmux maxConnections=2, fp=firefox"]
    Entry["Входной IP (Ingress)<br/>НИКОГДА не светится наружу<br/>(2-й IPv4 или Entry VPS)"]
    Exit["Выходной IP (Egress)<br/>sendThrough или Exit VPS<br/>(может быть даже забанен из РФ)"]
    Warp["WARP IPv6 (ForceIPv6v4)<br/>+ SNI Sniffing + Watchdog"]
    Net["Интернет / Claude / YouTube"]
    Google["Google / Gemini / Google One"]

    Client -->|"XHTTP :2083 (self-steal TLS)"| Entry
    Entry -->|"внутренний маршрут / мост"| Exit
    Exit -->|"direct"| Net
    Exit -->|"split-routing"| Warp --> Google
```

### Ключевые принципы
1. **Уход от голого TCP + Vision:** классический `VLESS + REALITY` поверх `raw TCP` вызывает всплеск TLS-рукопожатий и режется на ~16 КБ. Используйте **`VLESS + XHTTP + REALITY`** с явным **`xmux` (`maxConnections: 2`)** и uTLS-отпечатком **`firefox`** (`Xray >= 26.10.21`).
2. **Входной IP ≠ Выходной IP (`Ingress ≠ Egress`):** главная причина точечных `/32` IP-банов — засвет внешнего IP через мобильные приложения и трекеры. Входной адрес должен только принимать туннели и **никогда** не выходить в интернет напрямую (реализуется через второй IPv4 + `sendThrough` на том же VPS либо через каскад `Entry VPS → Exit VPS`).
3. **Не полагайтесь на Cloudflare как на «вечную запаску»:** WebSocket через Cloudflare массово попадает под срез 16 КБ. Держите резерв на другом порту/транспорте/VPS.
4. **Чистая геолокация Google/AI без деградации всего трафика:** если IP дата-центра ошибочно приписан к ЕЭЗ/другой стране (что ломает функции Gemini/Google One), заворачивайте *только* домены Google/AI в валидированный **WARP IPv6** (`ForceIPv6v4`) с автопроверкой и авторотацией (`warp-watchdog`), оставляя остальной трафик прямым.
5. **Безопасность узла:** `00-hardening.conf` для OpenSSH, раздельные `webroot`-сертификаты Let's Encrypt, блокировка `geoip:private` + собственного публичного IP в Xray **и** Hysteria 2, защита VPN от OOM-killer (`OOMScoreAdjust=-500`) и строгая изоляция соседних сервисов/ботов.

---

## Навигация по репозиторию

| Раздел | Файл | О чём внутри |
|---|---|---|
| **1. Анализ ТСПУ 2026 и архитектура** | [`docs/01-tspu-2026-and-architecture.md`](docs/01-tspu-2026-and-architecture.md) | 4 слоя блокировок ТСПУ, как отличить бан `/32` от бана подсети и среза 16 КБ за 2 минуты, сравнение 3 схем `Ingress ≠ Egress` |
| **2. Базовый сервер и Hardening** | [`docs/02-base-server-hardening.md`](docs/02-base-server-hardening.md) | Ubuntu 24.04, ловушка OpenSSH `00-hardening.conf`, раздельные certbot `webroot`, закрытие дыры Hysteria на `127.0.0.1`, OOM/Swap/systemd |
| **3. XHTTP + REALITY и мост `Entry → Exit`** | [`docs/03-xhttp-reality-and-cascade.md`](docs/03-xhttp-reality-and-cascade.md) | Настройка `XHTTP` (`:2083`) + `xmux=2`, каскад через второй VPS, схема с 2-м IPv4 (`sendThrough`), клиенты Happ/AmneziaVPN и баг Android Always-On VPN |
| **4. WARP IPv6 Split-Routing + Watchdog** | [`docs/04-warp-ipv6-split-routing.md`](docs/04-warp-ipv6-split-routing.md) | Лечение кривого GeoIP Google/Gemini через чистый WARP IPv6 (`ForceIPv6v4`), SNI sniffing для TUN-клиентов и авторотация каждые 30 мин |
| **5. Аварийный РФ Relay (белые списки)** | [`docs/05-ru-relay-whitelist-fallback.md`](docs/05-ru-relay-whitelist-fallback.md) | Stateless L4-проброс на `nftables` без единого VPN-ключа на российском сервере, когда он нужен и почему нельзя трогать боевой сервер сайта |
| **Шаблоны конфигов** | [`templates/`](templates/) | Готовые шаблоны Xray (сервер + клиент), Happ URI, systemd drop-in'ы |
| **Скрипт диагностики** | [`scripts/check_vps_readonly.ps1`](scripts/check_vps_readonly.ps1) | Read-only проверка служб, RAM/Disk, сертификатов, `reboot-required` и WARP с Windows |

---

## Быстрая шпаргалка: если VPN внезапно «умер»

Перед тем как менять протоколы, проверьте с домашнего/мобильного провайдера **без VPN**:
1. `ping <SERVER_IP>` и `ping <NEIGHBOR_IP>` (соседний адрес `±1` в той же `/24`):
   * сосед отвечает, а ваш IP молчит → **точечный `/32` IP-бан ТСПУ** (смена протокола на этом IP не поможет — нужен новый входной IP или мост через второй VPS; старый IP отлично послужит выходом `egress`!).
   * молчат оба → **бан подсети/ASN** или обрыв маршрута.
2. Загрузка `> 50 КБ` и проверка `$body_bytes_sent` в `nginx/access.log`:
   * соединения доходят (`101` / `200`), но все обрываются до `~13.5–16 КБ` → **поведенческий 16 КБ срез ТСПУ** (переход на `XHTTP + xmux=2 + firefox` и/или смена входного IP/каскад).
3. С другого сервера/сети ваш VPS отвечает `200`, а с мобильного LTE не открывается даже Cloudflare → **мобильные белые списки** (см. [`docs/05-ru-relay-whitelist-fallback.md`](docs/05-ru-relay-whitelist-fallback.md)).

---

## Лицензия

[MIT](LICENSE)
