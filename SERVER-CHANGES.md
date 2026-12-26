# Что AWG Proxy меняет на сервере

Разбор версии 0.1.0 по [точке входа](awgproxy.sh) и модулям проекта. В примерах сервер имеет адрес `192.168.10.2/24` на `ens18`, шлюз `192.168.10.1`, удалённый узел AWG `203.0.113.8:51820`. Это условные значения. Команды внутри скриптов выполняются от root. Фрагменты ниже показывают отдельные этапы, запускать их подряд вручную опасно.

**При удалённой настройке сохраните доступ к консоли.** Скрипт меняет маршруты самого сервера, включает пересылку IPv4 и управляет системными экземплярами Unbound и Dante. При отключении опций он останавливает даже ранее настроенные службы. Пятиминутный откат восстанавливает только часть состояния.

## 1. Как выбрать команду и оценить последствия

Команда `sudo awgproxy change` открывает меню. Можно сразу указать раздел. В таблице перечислены прямые действия скрипта. Зависимости systemd могут дополнительно остановить или запустить связанные службы.

| Команда после `sudo awgproxy` | Что записывается помимо основного конфига | Что применяется сразу |
|---|---|---|
| `install` без конфигурации | Профиль AWG, пакеты, полный комплект файлов | sysctl, автозапуск, маршруты, firewall, туннель, DNS и SOCKS5 |
| `install` при наличии конфига | До выбора раздела ничего | Открывается меню изменений |
| `change lan` | Полный комплект | Как при первой установке, без установки пакетов и импорта профиля |
| `change awg` | Профиль AWG и полный комплект | Как для LAN, с новым профилем |
| `change networks` | Полный комплект | Перезапуск маршрутов и firewall, применение обеих служб DNS и SOCKS5 |
| `change dns` | При включении только конфиг и дополнение systemd для Unbound | Только Unbound, без проверки и загрузки nftables |
| `change socks` | Firewall, файлы маршрутизации SOCKS5, при включении также Dante и его DNS | Остановка Dante, применение firewall и правил выбора таблицы, запуск или отключение Dante |
| `change services` | Полный комплект | Как для SOCKS5, затем управление Unbound и Dante. Раздел доступен из командной строки |
| `change geoip` | При включении кэш стран, затем полный комплект | Снятие прежних маршрутов стран, загрузка firewall, обновление правил выбора таблицы и добавление маршрутов. Нет прямого перезапуска AWG, DNS или Dante |

Полный комплект формирует [render_runtime_files](lib/render.sh). В него входят сценарии в `/usr/local/lib/awgproxy/`, юниты и дополнения systemd, правила nftables, файл sysctl и конфигурации включённых служб. **Перезапись файла и применение настроек происходят отдельно.** Например, при смене GeoIP файл sysctl записывается, но команда `sysctl --system` не вызывается. Ручные правки генерируемых файлов могут исчезнуть при следующем изменении другого раздела.

## 2. Установка программы и пакетов

### Запуск из репозитория

```bash
sudo bash install.sh
```

[install.sh](install.sh) проверяет root и `ID=ubuntu` в `/etc/os-release`. Если рядом есть `awgproxy.sh` и каталог `lib`, использует их. Иначе при отсутствии curl выполняет `apt-get update` и `apt-get install -y curl ca-certificates`, затем скачивает и распаковывает архив во временный каталог `/tmp/awgproxy-install.XXXXXX`.

```bash
curl --fail --location --silent --show-error \
  "https://github.com/${REPO}/archive/refs/heads/${BRANCH}.tar.gz" -o "$archive"
tar -xzf "$archive" -C "$tmp_dir"
install -d -m 0755 /opt/awgproxy /opt/awgproxy/lib
install -m 0755 "$source_dir/awgproxy.sh" /opt/awgproxy/awgproxy.sh
install -m 0644 "$source_dir"/lib/*.sh /opt/awgproxy/lib/
install -m 0644 "$source_dir/version" /opt/awgproxy/version
ln -sfn /opt/awgproxy/awgproxy.sh /usr/local/sbin/awgproxy
exec /usr/local/sbin/awgproxy install
```

В `/opt/awgproxy/update-source` (0644) сохраняются две строки — репозиторий и ветка. По умолчанию это `alletov/awg-proxy` и `main`. Их задают через `AWGPROXY_REPO` и `AWGPROXY_BRANCH`. Повторный запуск установщика заменяет файлы программы и ссылку ещё до входа в меню. Отказ в мастере эти изменения не отменяет.

### Первая настройка

После подтверждения мастер сохраняет параметры, подготавливает профиль AWG и только затем запускает [install_packages](lib/actions.sh). Проверка версии допускает Ubuntu 22.04 и 24.04. Переменная `AWGPROXY_UNSUPPORTED_OS=1` пропускает проверку версии. Если установка пакетов прервётся, конфиг уже может существовать и повторный `awgproxy install` откроет меню.

```bash
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl dnsutils nftables unbound dante-server \
  software-properties-common python3-launchpadlib gnupg2 "linux-headers-$(uname -r)"
if ! apt-cache show amneziawg >/dev/null 2>&1; then
  add-apt-repository -y ppa:amnezia/ppa
  apt-get update
fi
apt-get install -y amneziawg
modprobe amneziawg
```

Скрипт проверяет наличие `awg` и `awg-quick`. Unbound и Dante устанавливаются даже при выключенных опциях. Добавленный PPA, пакеты и загруженный модуль сохраняются при сетевом откате.

## 3. Параметры LAN и профиль туннеля

[Мастер](lib/config.sh) записывает `/etc/awgproxy/awgproxy.conf` в виде экранированных присваиваний Bash. [Загрузчик](lib/common.sh) читает его через `source`. Ниже пример значений в читаемой записи, без дополнительного экранирования запятых.

```bash
LAN_IF=ens18
LAN_ADDRESS_MODE=static
LAN_IP=192.168.10.2
LAN_PREFIX=192.168.10.0/24
LAN_GW=192.168.10.1
AWG_IF=awg0
AWG_ENDPOINT_RAW=203.0.113.8:51820
AWG_ENDPOINT_IP=203.0.113.8
AWG_MTU=1280
TCP_MSS=1240
PRIVATE_ROUTES=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16
VPN_CLIENT_NETWORKS=192.168.10.0/24
SERVICE_CLIENT_NETWORKS=192.168.10.0/25
ENABLE_DNS=1
ENABLE_SOCKS=1
SOCKS_ROUTING_MODE=tunnel
GEOIP_COUNTRIES=''
GEOIP_DATA=''
```

Оба конфига, основной и AWG, заменяются через временный файл в целевом каталоге и `mv -f` с правами файла 0600. Каталоги сначала создаются с 0700, затем функция `atomic_install` вызывает для родителя `install -d -m 0755`. Закрытый ключ находится в профиле AWG и его резервных копиях.

### Адрес вручную или автоматически

[Определение сети](lib/detect.sh) при первой установке использует маршрут к 1.1.1.1. Нужны поля `dev`, `src`, `via` и первый подключённый префикс.

```bash
ip -4 route get 1.1.1.1
ip -4 route show dev ens18 proto kernel scope link
ip -4 route get 192.168.10.1 oif ens18
ip -o -4 addr show dev ens18 scope global primary
```

- **static** сохраняет введённый IPv4 для привязки служб и правил. Скрипт не назначает адрес интерфейсу, не правит Netplan и не настраивает DHCP. `LAN_PREFIX` проверяется и сохраняется, отдельный маршрут из него не создаётся.
- **auto** выбран при первой установке по умолчанию. В файле остаётся `LAN_IP=''`. При обычной загрузке настроек требуется ровно один основной глобальный IPv4. Сценарий `lan-bindings.sh` при старте делает до 30 попыток с интервалом в секунду и заново формирует firewall и конфиги включённых служб. Постоянного наблюдения за DHCP нет. После смены адреса можно выполнить `sudo awgproxy restart`. Шлюз и префикс остаются сохранёнными.

### Импорт AmneziaWG

По умолчанию источник при установке — `/root/awg0.conf`, при `change awg` — действующий `/etc/amnezia/amneziawg/awg0.conf`. Мастер ищет `PrivateKey`, маршрут `0.0.0.0/0` в `AllowedIPs` и первый `Endpoint`. Для имени берёт первый IPv4 из `getent ahostsv4`. MTU допускается от 576 до 9000, MSS от 536 до MTU минус один. Исходные предложения — 1280 и 1240.

Пример преобразования при записи в `/etc/amnezia/amneziawg/awg0.conf` при выбранном MTU 1280.

```diff
 [Interface]
 PrivateKey = <скрыто>
 Address = 10.77.0.2/32
-DNS = 9.9.9.9
-MTU = 1420
-I2 =
+MTU = 1280
 [Peer]
 AllowedIPs = 0.0.0.0/0
 Endpoint = 203.0.113.8:51820
```

Удаляются все строки `DNS =`, пустые `I2`–`I5` и дубликаты MTU. Если MTU отсутствует, строка вставляется перед первым `[Peer]` либо в конец файла. Остальные строки сохраняются, включая команды `PostUp` и `PostDown`, если они были в профиле. Их дополнительные действия зависят от предоставленного файла. Туннелем управляет `awg-quick@awg0`.

## 4. Маршруты, пересылка и firewall

При первой установке и изменении LAN или AWG скрипт пишет в `/etc/sysctl.d/90-awgproxy-forwarding.conf` строку `net.ipv4.ip_forward = 1`. Затем `sysctl --system` повторно применяет системные настройки из всех обрабатываемых файлов sysctl. Сервер получает возможность пересылать IPv4 между интерфейсами. Клиентам нужно направить трафик на этот сервер. Скрипт не меняет их шлюз и DNS.

### Три списка сетей

| Переменная | Как используется | Начальное предложение |
|---|---|---|
| `VPN_CLIENT_NETWORKS` | Адреса источников, которым разрешён транзит через AWG и исключения GeoIP с NAT | 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 |
| `SERVICE_CLIENT_NETWORKS` | Источники запросов к DNS и SOCKS5, одновременно в nftables и правилах самих служб | Выбранный список VPN при первой настройке |
| `PRIVATE_ROUTES` | Сети назначения, до которых сервер направляет пакеты через LAN-шлюз | Те же три частных диапазона |

В примере из раздела 3 клиент `192.168.10.150` входит в /24, но за пределами /25. Ему разрешён транзит в awg0, новые подключения к `192.168.10.2:53` и `:1080` блокируются. Клиент `192.168.10.20` входит в оба списка. Изменение списка VPN не синхронизирует автоматически ранее сохранённый список служб.

### Маршруты через LAN

При старте `/usr/local/lib/awgproxy/routes.sh up` повторно разрешает имя Endpoint, очищает маршруты с протоколом 186 и устанавливает исключения. Для примера выше это эквивалентно следующим командам.

```bash
ip -4 route flush proto 186
ip -4 route replace 203.0.113.8/32 via 192.168.10.1 dev ens18 proto 186 metric 50
ip -4 route replace 10.0.0.0/8 via 192.168.10.1 dev ens18 proto 186 metric 50
ip -4 route replace 172.16.0.0/12 via 192.168.10.1 dev ens18 proto 186 metric 50
ip -4 route replace 192.168.0.0/16 via 192.168.10.1 dev ens18 proto 186 metric 50
```

Маршрут /32 сохраняет путь к удалённому узлу вне туннеля. Для подключённой сети /24 остаётся более специфичный маршрут. Далее добавляются исключения GeoIP. При `routes.sh down` снимаются маршруты GeoIP и снова выполняется очистка протокола 186. **Очистка затрагивает и чужие маршруты с этим номером в основной таблице.** При смене DNS-записи Endpoint проверка может обращаться к старому `AWG_ENDPOINT_IP`, сохранённому мастером.

### Загрузка nftables

Скрипт пишет `/etc/awgproxy/nftables.conf`. Помощник `/usr/local/lib/awgproxy/firewall-apply.sh` создаёт временный пакет команд. Для существующих таблиц добавляет `delete table inet awgproxy_filter` и `delete table ip awgproxy_nat`, затем содержимое файла. Режим `check` запускает `nft -c -f "$batch"`, обычный режим — `nft -f "$batch"`. При штатном применении остальные таблицы сохраняются, счётчики пересозданных таблиц сбрасываются. Файл `/etc/nftables.conf` скрипт не редактирует.

Фрагмент правил с подставленными параметрами из раздела 3. Строки сгруппированы по цепочкам, это не полный файл для загрузки.

```nft
# inet awgproxy_filter / input
ct state established,related counter accept
iifname "lo" ip daddr 192.168.10.2 tcp dport 1080 counter accept
iifname "ens18" ip daddr 192.168.10.2 ip saddr @service_clients tcp dport { 53, 1080 } counter accept
iifname "ens18" ip daddr 192.168.10.2 ip saddr @service_clients udp dport 53 counter accept
ip daddr 192.168.10.2 tcp dport { 53, 1080 } counter drop
ip daddr 192.168.10.2 udp dport 53 counter drop

# inet awgproxy_filter / forward
ct state established,related counter accept
iifname "ens18" oifname "awg0" ip saddr @vpn_clients counter accept
iifname "ens18" oifname "awg0" counter drop
iifname "awg0" oifname "ens18" counter drop

# inet awgproxy_filter / mangle_forward
oifname "awg0" tcp flags syn tcp option maxseg size set 1240
iifname "awg0" tcp flags syn tcp option maxseg size set 1240

# ip awgproxy_nat / postrouting
oifname "awg0" ip saddr @vpn_clients counter masquerade
```

- Цепочки имеют политику `accept`. Правила портов 53 и 1080 для LAN-адреса существуют даже при выключенных службах. Исключение для подключения через loopback к LAN-адресу на 1080 появляется только при включённом SOCKS5. Другие таблицы firewall могут дополнительно ограничивать доступ.
- Ответы существующих соединений пропускаются первыми. Новые соединения из AWG в LAN блокируются. Для разрешённых источников при выходе через awg0 подменяется адрес отправителя. В пересылаемых TCP SYN в обоих направлениях устанавливается заданный MSS.
- Общей блокировки выхода через LAN при падении туннеля нет. Маршруты и NAT проекта рассчитаны на IPv4. Часть правил таблицы `inet` без условия `ip` может затронуть и IPv6.

## 5. DNS и SOCKS5

Обе опции при первой настройке по умолчанию выключены. При включении мастер проверяет занятость порта через `ss -H -lntup "sport = :53"` или аналогично для 1080. Проверяются LAN-адрес и привязки ко всем адресам, собственный процесс службы допускается.

### Unbound

При `ENABLE_DNS=1` файл `/etc/unbound/unbound.conf.d/awgproxy.conf` заменяется следующим содержимым для сети из примера.

```yaml
server:
  interface: 127.0.0.1
  interface: 192.168.10.2
  port: 53
  do-ip4: yes
  do-ip6: no
  hide-identity: yes
  hide-version: yes
  access-control: 127.0.0.0/8 allow
  access-control: 192.168.10.0/25 allow
```

Для каждой разрешённой сети добавляется отдельный `access-control`. В `/etc/systemd/system/unbound.service.d/awgproxy.conf` записываются `Requires=` и `After=` для `awgproxy-firewall.service`. Команды `systemctl enable unbound` и `systemctl restart unbound` включают автозапуск и применяют настройки. При значении 0 выполняется `systemctl disable --now unbound`. Файлы остаются. Системный DNS сервера автоматически на Unbound не переключается.

### Dante

При `ENABLE_SOCKS=1` скрипт целиком перезаписывает `/etc/danted.conf`. Пример для режима `tunnel` по умолчанию.

```text
logoutput: syslog
internal: 192.168.10.2 port = 1080
external: awg0
clientmethod: none
socksmethod: none
user.privileged: proxy
user.notprivileged: nobody
client pass { from: 192.168.10.0/25 to: 0.0.0.0/0 }
socks pass { from: 192.168.10.0/25 to: 0.0.0.0/0 command: connect }
```

Пароль не запрашивается. Каждая сеть служб получает пару правил для подключения клиента и команды CONNECT. Для `SOCKS_ROUTING_MODE=routes` вместо единственной строки `external: awg0` записывается блок выбора выхода по маршруту к назначению.

```text
external.protocol: ipv4
external: awg0
external: 192.168.10.2
external.rotation: route
```

Оба режима требуют работающего AWG. В `/etc/systemd/system/danted.service.d/` создаются четыре файла.

| Файл | Содержимое и действие |
|---|---|
| `awgproxy-routing.conf` | Требует запуска `awgproxy-socks-routing.service` до Dante |
| `awgproxy.conf` | Требует `awg-quick@awg0.service`, задаёт `ExecStartPre=/usr/local/lib/awgproxy/dante-ready.sh` и изолирует DNS службы |
| `resolv.conf` | Две строки `nameserver 1.1.1.1` и `nameserver 9.9.9.9` |
| `nsswitch.conf` | Копия системного файла с заменой строк `hosts:` на `hosts: files dns` |

```ini
BindReadOnlyPaths=/etc/systemd/system/danted.service.d/resolv.conf:/etc/resolv.conf
BindReadOnlyPaths=/etc/systemd/system/danted.service.d/nsswitch.conf:/etc/nsswitch.conf
InaccessiblePaths=-/run/nscd
```

Подмена файлов действует внутри службы Dante. Локальный Unbound ей не требуется. Цепочка `socks_dns` отклоняет TCP/UDP-запросы на порт 53 к этим двум адресам вне awg0 от пользователей `proxy` и `nobody`. Ограничение касается и других процессов с этими UID. Если маршрут ведёт через LAN, правило отклоняет запрос и само его не перенаправляет.

При изменении SOCKS5 или обеих служб скрипт проверяет включённый Dante через `danted -V -f /etc/danted.conf`, выполняет `systemctl stop danted`, загружает firewall и обновляет правила маршрутизации. Для включения выполняет `systemctl enable danted` и `systemctl restart danted`. Перед стартом до 60 попыток с паузой в секунду проверяют наличие LAN-адреса, состояние awg0 (UNKNOWN или UP) и рукопожатие не старше 180 секунд. При отключении выполняется `systemctl disable --now danted`. Старые конфиги и дополнения systemd остаются.

## 6. GeoIP через LAN

`sudo awgproxy change geoip` принимает, например, `RU,KZ`. [Модуль GeoIP](lib/geoip.sh) удаляет пробелы, переводит коды в верхний регистр, сортирует и убирает повторы. Enter сохраняет предложенный список и при подтверждении обновляет данные. Для отключения введите `-`. При первой установке отдельного вопроса о странах нет.

1. После подтверждения для каждой страны скачивается файл IPv4, с секундной паузой между странами. Пример для RU приведён ниже.
2. Python проверяет CIDR, отклоняет пустые файлы, непубличные и запрещённые диапазоны, ограничивает общее число уникальных сетей до объединения величиной 150 000. Сети объединяются через `ipaddress.collapse_addresses`.
3. SHA-256 результата записывается в `GEOIP_DATA`. Файл `/var/lib/awgproxy/geoip/<SHA-256>.cidr` имеет права 0600. Загрузка завершается до создания копии настроек. При последующем чтении проверяется контрольная сумма. При старте используется локальный кэш. Автоматического обновления и очистки старых файлов нет.

```bash
curl -q -4 --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --connect-timeout 10 --max-time 30 --max-filesize 2097152 \
  https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone -o "$work/ru.zone"
```

Скрипт добавляет сети в наборы `geoip_lan` обеих таблиц nftables. Для пересылки с ens18 обратно на ens18 к этим сетям разрешены источники из `vpn_clients` с masquerade, прочие новые соединения к этим сетям отбрасываются. Исходящие ICMP Redirect на LAN блокируются. В основную таблицу через `ip -4 -batch -` передаются строки следующего вида, где `$prefix` — сеть из кэша.

```bash
ip -4 route add "$prefix" via 192.168.10.1 dev ens18 table main proto 242 metric 24500
```

| Сценарий при включённом GeoIP | Путь к выбранным сетям |
|---|---|
| Обычный трафик сервера и разрешённый транзит | Через LAN-шлюз по маршрутам стран |
| Dante в режиме `routes` | Для CONNECT используется маршрут сервера, включая обход через LAN |
| Dante в режиме `tunnel` | Для локальных пакетов с адресом источника awg0 выбирается отдельная таблица туннеля |

Последнее правило действует на все подходящие локальные пакеты. Нужны единственная отдельная таблица с default через awg0 и свободный приоритет 10500. Пример при адресе awg0 `10.77.0.2`, номер таблицы определяется динамически.

```bash
ip -4 -N -o route show table all default dev awg0
ip -4 rule show pref 10500
ip -4 rule add priority 10500 iif lo from 10.77.0.2/32 table "$table"
```

Пары адресов и таблиц записываются в `/run/awgproxy-geoip-tunnel.rules`. При смене режима или отключении функции прежние правила удаляются через `ip -4 rule del` с теми же параметрами. При наличии метки `/run/awgproxy-geoip.routes` выполняется `ip -4 route flush table main proto 242` и метка удаляется. Если после очистки протокол занят, добавление прерывается. При отключении GeoIP также исчезают наборы и связанные правила firewall.

## 7. Порядок запуска и перезапуска

После генерации файлов скрипт проверяет пакет nftables (кроме раздела DNS) и выполняет `systemctl daemon-reload`. При первой установке, изменении LAN или AWG после постановки таймера выполняется следующий блок.

```bash
sysctl --system >/dev/null
systemctl enable awgproxy-routes awgproxy-firewall awg-quick@awg0
systemctl stop awg-quick@awg0 2>/dev/null || true
systemctl restart awgproxy-lan-bindings
systemctl restart awgproxy-routes awgproxy-firewall
systemctl start awg-quick@awg0
```

Затем применяются настройки Unbound и Dante. Создаваемые файлы относительно `/etc/systemd/system/` определяют и поведение после перезагрузки.

| Файл | Действие |
|---|---|
| `awgproxy-lan-bindings.service` | После network-online.target запускает lan-bindings.sh. В статическом режиме сценарий сразу завершается |
| `awgproxy-firewall.service` | Требует привязок LAN, выполняет firewall-apply.sh после nftables.service и до AWG. Отдельной очистки при остановке нет |
| `awgproxy-routes.service` | После сети и firewall запускает routes.sh up, при остановке routes.sh down |
| `awgproxy-routes.service.d/awgproxy-networkd.conf` | Связывает перезапуск с systemd-networkd через PartOf и задаёт предварительный запуск routes-wait-lan.sh |
| `awg-quick@awg0.service.d/awgproxy.conf` | Требует маршрутов и firewall, запускается после них и systemd-networkd, содержит PartOf=systemd-networkd.service |
| `awgproxy-socks-routing.service` | Связан с awg-quick@awg0 через Requires, After и PartOf. Вызывает socks-routing.sh up или down для правил приоритета 10500 |

Если systemd-networkd активен и управляет интерфейсом, проверка перед стартом маршрутов использует `networkctl` и `/lib/systemd/systemd-networkd-wait-online --interface=ens18:routable --ipv4 --timeout=30`. Для состояний unmanaged и linger ожидание пропускается.

- `sudo awgproxy sync-route-unit` проверяет наличие основного юнита маршрутов, перезаписывает routes-wait-lan.sh и дополнение awgproxy-networkd.conf, выполняет daemon-reload без рестарта.
- `sudo awgproxy restart` выполняет эту синхронизацию, в режиме auto перезапускает привязки LAN, затем вызывает `systemctl restart awgproxy-routes awgproxy-firewall awg-quick@awg0`, перезапускает включённые Unbound и Dante и запускает проверку. Копии и таймера отката нет.
- `sudo awgproxy reboot` требует успешной полной проверки и двух подтверждений — доступа к консоли и самой перезагрузки. Затем вызывает `systemctl reboot`.

## 8. Резервирование и границы отката

Команда `sudo awgproxy backup` создаёт каталог `/var/backups/awgproxy/<время UTC>` с правами 0700. Время имеет формат `20261227T120000Z`. Для существующих конфигов выполняется копирование с сохранением атрибутов.

```bash
ip -4 route show table all > "$dir/routes.txt"
ip rule > "$dir/rules.txt"
nft list ruleset > "$dir/nftables.rules"
cp -a /etc/awgproxy/awgproxy.conf "$dir/awgproxy.conf"
cp -a /etc/amnezia/amneziawg/awg0.conf "$dir/awg0.conf"
```

**Копия может содержать закрытый ключ.** Самостоятельный вызов backup не запускает откат.

| Операция | Когда создаётся копия | Когда включается таймер |
|---|---|---|
| Первая установка | После записи обоих конфигов и установки пакетов | После генерации файлов, проверки nftables и daemon-reload |
| LAN, AWG, сети | До записи новых настроек | После генерации, проверки nftables и daemon-reload |
| DNS, SOCKS5, services, GeoIP | До записи настроек, для GeoIP после загрузки данных | До сохранения нового конфига |

Ошибки до запуска таймера могут оставить уже записанные изменения. Для запуска скрипт создаёт метку `ARMED`, записывает имя юнита в `ROLLBACK_UNIT` и планирует задание.

```bash
systemd-run --unit="$unit" --on-active=5m \
  /usr/local/lib/awgproxy/rollback.sh "$backup" "$section"
```

После успешной проверки при наличии `SSH_CONNECTION` нужно подтвердить работоспособность второй SSH-сессии. Исключения — отдельные разделы dns и socks. При успехе скрипт удаляет ARMED и останавливает таймер, оставляя копию. При отказе или неуспешной проверке таймер остаётся активным. Отсчёт начинается с запуска systemd-run, включая время применения и ожидания ответа.

### Что произойдёт через пять минут при наличии ARMED

- **DNS, SOCKS5, services, GeoIP.** Скрипт возвращает сохранённый awgproxy.conf. Для DNS повторно применяет прежнее состояние Unbound, для SOCKS5 пересоздаёт firewall и маршрутизацию, применяет прежнее состояние Dante. Для services выполняет обе процедуры. Для GeoIP снимает текущие маршруты стран, восстанавливает firewall, правила выбора таблицы и маршруты из старого кэша. Конфиги включённых служб генерируются заново.
- **Первая установка, LAN, AWG, сети.** Скрипт останавливает awg-quick@awg0. Если nftables.rules непустой, выполняет **`nft flush ruleset` и `nft -f "$backup/nftables.rules"`**. Это касается всех таблиц сервера, включая изменения других программ после создания копии. Затем пытается вернуть два конфига и вызывает routes.sh down и up. Явного запуска туннеля после этого нет.

Дампы routes.txt и rules.txt служат для анализа. Скрипт не воспроизводит их целиком, не возвращает прежние файлы systemd, sysctl и произвольные конфиги служб. При первой установке в копии уже лежит импортированный профиль. Состояние таймера и записи отката можно посмотреть так.

```bash
sudo systemctl list-timers --all 'awgproxy-rollback-*'
sudo journalctl -t awgproxy --no-pager
```

## 9. Проверка результата и обслуживание

`sudo awgproxy check` проверяет активность туннеля, последнее рукопожатие за 180 секунд, маршрут к сохранённому Endpoint, прямую достижимость шлюза, выход через AWG вне исключений, forwarding, наличие двух таблиц firewall и сокеты включённых служб. Для GeoIP сверяет число маршрутов с кэшем, проверяет первый адрес первой сети, при необходимости маршрут с каждого адреса awg0 и наличие наборов nftables. Это выборочная проверка. Успешный ответ DNS и соединение через прокси она не проверяет.

После `change dns` проверяются только Unbound и оба сокета TCP/UDP на LAN либо неактивность отключённой службы. После `change socks` проверяется неактивность отключённого Dante либо до десяти раз проверяются служба и TCP-порт. Прочие разделы используют полную проверку.

Команды для просмотра фактического состояния без изменения настроек в сети из примера.

```bash
sudo awgproxy config
sudo awgproxy check
sudo systemctl cat awg-quick@awg0 awgproxy-routes awgproxy-firewall
sudo awg show awg0 latest-handshakes
ip -4 route get 203.0.113.8
ip -4 route show table main proto 186
ip -4 route show table main proto 242
ip -4 rule show pref 10500
sysctl net.ipv4.ip_forward
sudo nft list table inet awgproxy_filter
sudo nft list table ip awgproxy_nat
sudo ss -lntup 'sport = :53 or sport = :1080'
sudo journalctl -b -u awg-quick@awg0 -u awgproxy-routes -u unbound -u danted --no-pager
```

С разрешённого клиента при включённых службах можно отдельно проверить DNS и CONNECT с разрешением имени на стороне прокси. Эти запросы оператор выполняет самостоятельно.

```bash
dig @192.168.10.2 example.org A
dig +tcp @192.168.10.2 example.org A
curl -q --noproxy '' --proxy socks5h://192.168.10.2:1080 --max-time 15 https://api.ipify.org
```

| Команда после `sudo awgproxy` | Дополнительные действия |
|---|---|
| `menu` или без аргументов | При доступном конфиге показывает статус при каждом выводе главного меню |
| `status` | При активном туннеле обращается к api.ipify.org через `curl -q -4 --noproxy '*' --interface awg0 --max-time 5 -fsS https://api.ipify.org` |
| `config`, `version`, `help` | Вывод параметров без закрытого ключа, версии или справки |
| `stats` | Показывает uptime, возраст рукопожатия, `awg show awg0 transfer` и счётчики nftables |
| `diagnose` | Выводит адреса, основную таблицу маршрутов, ip rule, сокеты и состояния служб |
| `report` | Создаёт `/var/lib/awgproxy/reports/report-<время UTC>.txt` с правами 0600. Содержит адреса, сведения о пирах, процессах, маршрутах и firewall. Перед передачей проверьте содержимое |

### Обновление программы

`sudo awgproxy update` работает из `/opt/awgproxy`. [Модуль обновления](lib/update.sh) читает update-source, блокирует параллельный запуск через `flock -n` на .update.lock, скачивает архив ветки GitHub по HTTPS во временный каталог внутри /opt/awgproxy. Проверяет структуру, обязательные модули, формат версии и синтаксис Bash через `bash -n`. Изменения определяются через `cmp -s`.

После подтверждения прежние версии изменяемых файлов сохраняются в `/var/backups/awgproxy/scripts-before-update.XXXXXXXX`. Скрипт заменяет модули и version через `mv -T`, последним публикует awgproxy.sh. При прерывании на этапе замены обработчик EXIT пытается вернуть копии и убрать новые файлы. Обновление само по себе не перегенерирует конфигурации, не устанавливает пакеты и не перезапускает службы.
