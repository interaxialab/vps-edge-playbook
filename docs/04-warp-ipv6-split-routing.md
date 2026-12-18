# WARP IPv6 Split-Routing + SNI Sniffing + авторотация (`warp-watchdog`)

Инструкция для случаев, когда IP вашего VPS физически находится в нужной стране (например, Япония или Сингапур), но **Google / Gemini / Google One** ошибочно относят его к ЕЭЗ (например, Швеция по европейскому ASN) или к другому региону — из-за чего пропадают функции Gemini, меняется валюта или вылетают капчи.

---

## 1. Почему обычный WARP IPv4 перестал работать

* Общие выходные **IPv4**-пулы Cloudflare WARP в Азии (и части Европы) периодически загрязняются трафиком и начинают определяться Google (`policies.google.com/terms`) как `China` или `US`, ломая Gemini.
* При этом **IPv6**-пулы WARP (userspace WireGuard внутри Xray, системный IPv6 на сервере можно оставлять выключенным!) при правильной регистрации дают чистую страну **`12/12`**, корректную валюту в `one.google.com` и `HTTP 200` без капчи в `gemini.google.com/app`.
* Весь остальной трафик (`Claude`, `ChatGPT`, `YouTube`, обычный веб) остаётся на **прямом IP сервера** — без потерь скорости и без рисков для аккаунтов с привязкой к региону.

---

## 2. Критические требования (иначе не сработает на телефонах!)

1. **`domainStrategy: "ForceIPv6v4"`** на outbound `warp-exit` (Xray WireGuard `noKernelTun: true`, `address: ["<v4>/32", "<v6>/128"]`, `allowedIPs: ["0.0.0.0/0", "::/0"]`).
2. **SNI Sniffing на ВСЕХ точках входа** — иначе мобильные и десктопные TUN-клиенты, приходящие по сырому IPv4 без доменного имени, не попадут под доменные правила Google:
   * в Xray на каждом inbound (включая локальный `socks-warp` на `127.0.0.1:10808`):
     ```json
     "sniffing": {
       "enabled": true,
       "destOverride": ["http", "tls", "quic"]
     }
     ```
   * в Hysteria 2 (`/etc/hysteria/config.yaml`):
     ```yaml
     sniff:
       enable: true
       rewriteDomain: true
       tcpPorts: 80,443
       udpPorts: 443
     ```
3. **Не пускайте YouTube через WARP:** правило `geosite:youtube → direct` должно стоять **выше** правила `geosite:google → warp-exit`, чтобы тяжёлый видеотрафик шёл напрямую и не грузил туннель WARP.
4. **Добавляйте явные AI-домены Google:** помимо `geosite:google`, явно указывайте `domain:gemini.google`, `domain:labs.google`, `domain:notebooklm.google`, `domain:deepmind.google`, `domain:ai.dev`, `domain:google.dev`, `domain:idx.dev`, `domain:jules.google`, `domain:opal.google`, `domain:googleapis.com`, `domain:gstatic.com`, `domain:googleusercontent.com`, `domain:gvt1.com`, `domain:gvt2.com`, `domain:1e100.net`.

---

## 3. Как правильно проверять геолокацию Google (multi-shard проверка!)

Никогда не верьте одному `curl` — у Google разные шарды и сервисы обновляют GeoIP с разной задержкой (бывает, что `policies.google.com/terms` уже `12/12 Japan`, а `one.google.com/` ещё неделю отдаёт `SE`). Проверяйте сразу 5 точек:

```bash
PROXY="-x socks5h://127.0.0.1:10808"   # уберите для проверки прямого IP сервера

# 1. Выходной IP и дата-центр Cloudflare
curl -s --max-time 6 $PROXY https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|loc|colo|warp)='

# 2. 12 отдельных запросов к policies.google.com/terms (ловит частичную раскатку шардов)
for i in $(seq 1 12); do
  curl -sL --max-time 6 -H "Accept-Language: en-US,en;q=0.9" $PROXY \
    "https://policies.google.com/terms?hl=en" | grep -oE 'Country version: [^<]+' | head -n 1
done | sort | uniq -c

# 3. Страна в one.google.com/ и валюта тарифов
curl -sL --max-time 6 $PROXY https://one.google.com/ | grep -oE 'country="[A-Z]{2}"' | sort -u
curl -sL --max-time 6 $PROXY "https://one.google.com/about/plans?hl=en" | grep -oE '(JPY|SGD|USD|EUR|SEK|PKR)' | sort | uniq -c

# 4. Доступность Gemini и поиска без капчи
curl -s -o /dev/null -w "gemini=%{http_code}\n" --max-time 8 $PROXY https://gemini.google.com/app
curl -s -o /dev/null -w "search=%{http_code}\n" --max-time 8 $PROXY "https://www.google.com/search?q=weather&hl=en"
```

---

## 4. Архитектура авторотации `warp-watchdog` (`0 MB` фоновой RAM)

Даже чистый WARP IPv6 со временем может сменить геолокацию в базах Google (например, выдать `China` или `US`). Чтобы не следить руками, используется легковесный `systemd`-таймер:

* **Таймер `warp-watchdog.timer`:** запускает oneshot-скрипт `/usr/local/sbin/warp-watchdog` каждые **30 минут** (в простое занимает **0 MB RAM**).
* **Логика проверки (`--check`):** через локальный `socks5h://127.0.0.1:10808` проверяет `cloudflare trace` (`warp=on`, ожидаемый `colo`), `6× policies.google.com/terms`, `one.google.com` (`country=<EXPECTED_CC>`) и `gemini.google.com/app` (`HTTP 200`).
* **Защита от ложных срабатываний:** при сбое ждёт `8 секунд` и перепроверяет повторно (отсеивает разовые сетевые затыки).
* **Атомарная ротация:**
  1. В `/tmp` регистрирует новый WARP-ключ через официальное API Cloudflare, поднимает временный Xray на свободном локальном порту и валидирует, что новый IPv6 даёт **`12/12` нужной страны**.
  2. Делает бэкап `/usr/local/etc/xray/config.json` в `/root/backups/warp-auto-<timestamp>/` (`chmod 700`, хранит последние 5).
  3. Подставляет новые параметры WireGuard только в outbound `warp-*` (сохраняя `chown root:xray`, `chmod 640`), прогоняет `xray run -test`, перезапускает `xray`.
  4. Если после рестарта `xray` не поднялся — автоматический откат из бэкапа.
* **Предохранитель (rate limit):** не более **6 ротаций за 24 часа** (чтобы при массовом шторме у Cloudflare не устроить бесконечные рестарты `xray`). Состояние пишется в `/var/lib/warp-watchdog/state.json`.
* **Локальное использование:** любой бот/скрипт на самом сервере может ходить в Google/Gemini с нужной геолокацией через `socks5h://127.0.0.1:10808`.
