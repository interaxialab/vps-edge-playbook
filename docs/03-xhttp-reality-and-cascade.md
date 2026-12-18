# `VLESS + XHTTP + REALITY` (`xmux`), каскадный мост и схема `2-й IPv4 (sendThrough)`

Практическое руководство по переходу с устаревшего `VLESS + REALITY (raw TCP + Vision)` на современный транспорт **`XHTTP`** (`Xray >= 26.10.21`) и разделению входного/выходного IP.

---

## 1. Зачем переходить на `XHTTP + xmux + firefox`

* В классическом `raw TCP + Vision` клиент открывает отдельное TCP+TLS соединение на каждый целевой хост — ТСПУ ловит всплеск рукопожатий и режет поток на ~16 КБ.
* **`XHTTP`** (`stream-one` на клиенте, `auto` на сервере) + **`xmux`** (`maxConnections: 2`) упаковывает все запросы пользователя в **1–2 долгоживущих HTTP/2-подобных соединения** с рандомным паддингом (`xPaddingBytes: "100-1000"`).
* В качестве uTLS `fingerprint` используйте **`firefox`** (отпечатки `chrome`, `safari` и `ios` в 2026 году часто триггерят эвристики DPI).
* Порт `2083/tcp` (альтернативный HTTPS-порт) удобно поднимать **параллельно** с существующим `:443`, не ломая старые подключения во время миграции.

---

## 2. Серверная часть: вход `vless-xhttp-reality` на `:2083` + каскад `Entry → Exit`

Полный шаблон: [`templates/xray-server-xhttp-bridge.example.json`](../templates/xray-server-xhttp-bridge.example.json).

### Генерация ключей на сервере (`Xray 26.x`)
```bash
xray uuid                   # UUID для пользователя 1 (локальный выход Entry)
xray uuid                   # UUID для пользователя 2 (мост в Exit VPS)
xray x25519                 # PrivateKey + Password (PublicKey) — в Xray 26.x вторая строка называется "Password (PublicKey)"
openssl rand -hex 8         # 16-символьный shortId
echo "/api/v2/$(openssl rand -hex 6)"   # нейтральный путь XHTTP
```

### Ключевая логика маршрутизации (`routing.rules`)
Порядок правил критичен:
1. `ip: ["geoip:private", "<ENTRY_SERVER_IP>/32"]` → **`block`**
2. `protocol: ["bittorrent"]` → **`block`**
3. `user: ["exit-bridge"]` → **`relay-exit`** *(строго ДО любых правил YouTube/Google/WARP на Entry-сервере! Тогда 100% трафика этого пользователя, включая Google/Gemini, уйдёт на Exit-сервер и там пойдёт через его локальный WARP и его страну выхода)*
4. Далее — обычные правила сплит-роутинга Entry-сервера (`youtube → direct`, `google → warp-entry`, по умолчанию `direct`) для пользователя `entry-xhttp`.

### Проверка прав и перезапуск
```bash
ufw allow 2083/tcp comment 'Xray VLESS XHTTP REALITY'
chown root:xray /usr/local/etc/xray/config.json
chmod 640 /usr/local/etc/xray/config.json
xray run -test -config /usr/local/etc/xray/config.json
systemctl restart xray
systemctl is-active xray && ss -tln | grep ':2083'
```

### Сквозной тест прямо на сервере (без риска для боевых клиентов)
Запустите временный клиент `xray run -c /tmp/test-client.json` (на `127.0.0.1:2083`, локальный SOCKS `127.0.0.1:18881`, `chmod 600`, удалить сразу после теста):
```bash
curl -s -x socks5h://127.0.0.1:18881 https://ipinfo.io/json
# Для пользователя exit-bridge должен вернуться IP и страна EXIT-сервера!
curl -sL -x socks5h://127.0.0.1:18881 https://one.google.com/ | grep -oE 'country="[A-Z]{2}"' | head -n 3
curl -s -o /dev/null -w "gemini=%{http_code}\n" -x socks5h://127.0.0.1:18881 https://gemini.google.com/app
# Проверка, что собственные IP серверов закрыты:
curl -sk --max-time 3 -x socks5h://127.0.0.1:18881 https://<ENTRY_SERVER_IP>:8443 || echo "BLOCKED OK"
```
После подключения реального клиента проверьте `journalctl -u xray -n 20`: все десятки запросов должны приходить всего с **1–2 исходных TCP-портов** — это прямое подтверждение работы `xmux` (`maxConnections: 2`).

---

## 3. Вариант с 2-м IPv4 на одном сервере (`Ingress ≠ Egress` через `sendThrough`)

Полный шаблон: [`templates/xray-server-dual-ip-sendthrough.example.json`](../templates/xray-server-dual-ip-sendthrough.example.json).

Когда у одного VPS есть два IPv4 — `<NEW_INGRESS_IP>` (чистый, не забаненный) и `<OLD_EXIT_IP>` (старый, пусть даже уже забаненный на вход из РФ):
1. **Маршрутизация ОС:** `default route` на интерфейсе `eth0` **остаётся со `src <OLD_EXIT_IP>`**, чтобы даже системные обновления (`apt`), DNS и WARP не выходили с нового IP.
2. **Вход Xray (`vless-xhttp-reality`):** `"listen": "<NEW_INGRESS_IP>"`, порт `443` или `2083`, отдельный нейтральный поддомен `<NEUTRAL_SUBDOMAIN>` (`DNS only`, отдельный Let's Encrypt `webroot`-сертификат и `server_name` в Nginx для `self-steal` decoy).
3. **Выход Xray (`direct`):** обязательно прописать **`"sendThrough": "<OLD_EXIT_IP>"`**!
4. **Бонус (если у вас есть 2-й VPS в другой стране):** на этот же `<NEW_INGRESS_IP>` можно повесить второго пользователя (`email: "region2-bridge"`), который внутри Xray уходит на второй VPS — тогда **один** доп. IPv4 обслуживает сразу две страны выхода, не светясь наружу ни в одной из них.

---

## 4. Клиентская часть: Happ и AmneziaVPN

### Happ (Android / iOS, проверено на v4.8.0+)
* Поддерживает `VLESS + XHTTP + REALITY + xmux` прямо через ссылку `vless://...` (шаблон: [`templates/client-happ-vless-uri.example.txt`](../templates/client-happ-vless-uri.example.txt)).
* Импорт: `+` → «Вставить из буфера обмена».

### AmneziaVPN (Windows / Android / iOS, проверено на v5.1.1.10+)
* В современных сборках AmneziaVPN встроенный `amnezia_xray.dll` поддерживает `xhttpSettings` и `xmux`.
* **Важно:** сырые ссылки `vless://` в AmneziaVPN (особенно на мобильных) часто падают с **Error 900**. Импортируйте **полный JSON-конфиг** (шаблон: [`templates/client-amnezia-xhttp.example.json`](../templates/client-amnezia-xhttp.example.json)): `+` → «У меня есть данные для подключения» → открыть `.json` файл или вставить JSON текстом.

---

## 5. Типичные грабли на Android (из реальной отладки)

1. **Кнопка «Подключить» в Happ мгновенно сбрасывается без ошибки:**
   * **Причина:** в системных настройках Android (**Настройки → VPN**) у другого приложения (например, `AmneziaVPN`) включён тумблер **«Постоянно включенная VPN»** (`always_on_vpn_app`). Пока он активен, Android за ~16 мс автоматически закрывает системный `com.android.vpndialogs/.ConfirmDialog` для любого другого VPN-приложения.
   * **Диагностика через ADB:** `adb shell settings get secure always_on_vpn_app`
   * **Решение:** отключить «Постоянно включенная VPN» у предыдущего приложения в Настройках → VPN.
2. **Частный DNS (`Private DNS = one.one.one.one`) + сломанный туннель:**
   * Если туннель режется на 16 КБ (например, Cloudflare WS), Android DoT (`:853`) к `1.1.1.1` падает в `PrivateDnsBroken`, и все приложения выдают `Unable to resolve host` раньше, чем успевают показать сетевой таймаут. Для точной диагностики проверяйте трафик по голому IP (`curl https://1.1.1.1/cdn-cgi/trace`).
