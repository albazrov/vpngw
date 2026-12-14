# Перенос VPN, прокси и сторожа на Orange Pi

## 1. Установить Mihomo CLI и службу

Выполняйте команды на Orange Pi от обычного пользователя, который будет управлять профилями и запускать ядро Mihomo. Используйте `sudo` для системных пакетов и операций с systemd. На Orange Pi Zero 3 ожидаются `aarch64` от `uname` и `arm64` от `dpkg`. Для x86-64 соответствующие значения — `x86_64` и `amd64`.

```bash
uname -m
dpkg --print-architecture
sudo apt update
sudo apt install -y pipx python3-venv python3-yaml ca-certificates curl
pipx ensurepath
export PATH="$HOME/.local/bin:$PATH"

pipx install mihomo-cli
mihomo-cli --version
mihomo-cli install
systemctl show mihomo-cli.service -p User -p ExecStart
```

`mihomo-cli install` загружает ядро и базы геоданных, устанавливает службу systemd и запрашивает `sudo`. При ограниченном доступе к GitHub можно передать `--mirror` с адресом доверенного зеркала, одобренного администратором. Запишите версию CLI и путь к рабочему каталогу из `ExecStart`. Ниже предполагается стандартный каталог `~/.local/share/mihomo-cli`. [Mihomo CLI](https://github.com/jakoes-wu/mihomo-cli)

## 2. Получить подписку и подготовить YAML

Администратор выбирает сервис, который поддерживает Mihomo или предоставляет ссылки на совместимые узлы, и выдаёт HTTPS-адрес подписки. Уточните у него формат ответа и требуемый User-Agent, если сервис выбирает формат по клиенту. Ссылка, ответ и YAML содержат учётные данные. Храните их в закрытом каталоге вне репозитория.

В Bash скачайте ответ подписки. Введите URL по запросу, чтобы он не попал в историю команд. Используйте полный HTTPS URL из кабинета провайдера.

```bash
umask 077
profile_dir="$HOME/.config/vpngw/mihomo"
install -d -m 0700 "$profile_dir"
(
    set -e
    read -r -s -p 'HTTPS URL подписки: ' subscription_url
    printf '\n'
    [[ $subscription_url == https://* &&
       $subscription_url != *[[:space:]]* &&
       $subscription_url != *'"'* &&
       $subscription_url != *'\'* ]] || exit 1
    printf 'url = "%s"\n' "$subscription_url" |
        curl --config - --fail --silent --show-error --location \
            --proto '=https' --proto-redir '=https' --max-time 60 \
            --output "$profile_dir/subscription.download"
    mv -- "$profile_dir/subscription.download" "$profile_dir/subscription.raw"
)
```

Продолжайте после успешной загрузки. Выберите ветку по формату ответа.

- **Готовый Clash/Mihomo YAML.** Сохраните ответ командой `install -m 0600 "$profile_dir/subscription.raw" "$profile_dir/airport.yaml"`. Профиль должен содержать непустой список `proxies`. Если провайдер отдаёт только ссылки на `proxy-providers`, запросите экспорт с самими узлами.
- **Base64 со списком ссылок.** Сначала декодируйте ответ, затем локально преобразуйте ссылки в Mihomo YAML. Для VLESS/Reality используйте `subconverter-ng`. [Режим локальной конвертации](https://github.com/Jungley8/subconverter-ng/blob/main/README.en.md)

### Скачать и установить subconverter-ng на Orange Pi

Если `dpkg --print-architecture` выводит `arm64`, выполните этот блок. Он скачает архив и `checksums.txt` из одного релиза, проверит SHA-256 и установит бинарник в `~/.local/bin`. Для установки достаточно обычного пользователя и уже установленного `curl`. [Релиз v0.17.0](https://github.com/Jungley8/subconverter-ng/releases/tag/v0.17.0)

```bash
(
    set -euo pipefail
    test "$(dpkg --print-architecture)" = arm64

    download_dir=$(mktemp -d)
    trap 'rm -rf -- "$download_dir"' EXIT
    cd "$download_dir"

    release_url=https://github.com/Jungley8/subconverter-ng/releases/download/v0.17.0
    archive=subconverter-ng_0.17.0_linux_arm64.tar.gz
    curl -fsSL --retry 3 "$release_url/$archive" -o "$archive"
    curl -fsSL --retry 3 "$release_url/checksums.txt" -o checksums.txt
    awk -v archive="$archive" '$2 == archive' checksums.txt | sha256sum --check -
    tar -xzf "$archive" subconverter-ng
    install -D -m 0755 subconverter-ng "$HOME/.local/bin/subconverter-ng"
    "$HOME/.local/bin/subconverter-ng" convert --help
)
export PATH="$HOME/.local/bin:$PATH"
```

Декодируйте подписку и передайте полученный список конвертеру.

```bash
python3 - "$profile_dir" <<'PY' &&
import base64
import binascii
import sys
from pathlib import Path

directory = Path(sys.argv[1])
encoded = b"".join((directory / "subscription.raw").read_bytes().split())
try:
    decoded = base64.b64decode(
        encoded + b"=" * (-len(encoded) % 4), altchars=b"-_", validate=True
    ).decode("utf-8-sig")
except (binascii.Error, UnicodeError):
    sys.exit("Ответ подписки не является Base64 со списком ссылок.")
links = [line.strip() for line in decoded.splitlines() if line.strip()]
if not links or not all("://" in link for link in links):
    sys.exit("После декодирования не найден список ссылок на узлы.")
(directory / "nodes.txt").write_text("\n".join(links) + "\n", encoding="utf-8")
PY
subconverter-ng convert --url "$profile_dir/nodes.txt" --target clash \
    -o "$profile_dir/airport.yaml"
```

Проверьте синтаксис YAML и наличие узлов, не выводя их адреса и ключи. Если сервер вернул HTML, пустой ответ или конвертер потерял нужный протокол, остановитесь и уточните у администратора формат подписки или запросите готовый YAML.

```bash
python3 - "$profile_dir/airport.yaml" <<'PY'
import sys
from pathlib import Path
import yaml

try:
    profile = yaml.safe_load(Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, UnicodeError, yaml.YAMLError):
    sys.exit("Не удалось прочитать профиль Mihomo YAML.")
nodes = profile.get("proxies") if isinstance(profile, dict) else None
if not isinstance(nodes, list) or not nodes or not all(
    isinstance(node, dict) and all(node.get(key) for key in ("name", "type", "server"))
    for node in nodes
):
    sys.exit("Нужен непустой список proxies с полями name, type и server.")
print(f"Узлов в YAML: {len(nodes)}")
PY
```

## 3. Импортировать профиль и проверить прокси

Для этого узла используйте проверенный локальный файл с `--file`. Ошибка `No usable node` при прямом импорте подписки может означать несовместимый ответ, пустой список или неподдерживаемые узлы. Проверка YAML до импорта позволяет отделить эту ситуацию от недоступности прокси-сервера.

```bash
mihomo-cli profile add airport --file "$profile_dir/airport.yaml"
mihomo-cli profile use airport
mihomo-cli node auto
mihomo-cli --lang en doctor
mihomo-cli status

mihomo_home="$HOME/.local/share/mihomo-cli"
curl --fail --silent --show-error --max-time 15 \
    --unix-socket "$mihomo_home/mihomo.sock" http://localhost/version
curl --fail --silent --show-error --max-time 15 \
    --proxy socks5h://127.0.0.1:7897 https://api.ipify.org
printf '\n'
```

Ожидайте `OK` в `D08 Usable nodes` и `D10 Exit IP`. Сверьте внешний IP с ожидаемым выходом прокси. При сбое `D10` выполните `mihomo-cli node list`, выберите другой узел через `mihomo-cli node use 'ИМЯ_УЗЛА'` и повторите тест. Локальный профиль обновляется повторной загрузкой и конвертацией. Проверяйте новый YAML и узел до вывода прежнего профиля из эксплуатации.

## 4. Настроить маршрутизацию RU и подготовить резерв

На Orange Pi основной TUN обслуживает AdGuard, а DNS на порту 53 — `dnsmasq`. Mihomo используется как локальный SOCKS5-прокси с Unix API. TPROXY на `17897` настраивает `vpngw-failover` на этапе пилота. Оставьте TUN Mihomo выключенным. При ошибке привязки порта проверьте `sudo ss -lntup` и настройки DNS/TUN Mihomo, сохранив работу `dnsmasq`.

`mihomo-cli` использует импортированный YAML как источник узлов и генерирует рабочий `config.yaml`. Для обхода RU внутри Mihomo выберите режим правил командой `mihomo-cli mode rule`, сохраните закрытую копию рабочего файла и откройте конфигурацию.

```bash
cp -p -- "$mihomo_home/config.yaml" "$mihomo_home/config.yaml.before-ru"
chmod 0600 "$mihomo_home/config.yaml" "$mihomo_home/config.yaml.before-ru"
nano "$mihomo_home/config.yaml"
```

В существующей секции `rules` добавьте правила перед завершающим `MATCH,PROXY` и любыми более широкими правилами, которые перехватывают те же назначения. Убедитесь, что используемые геобазы содержат `category-ru` и `RU`. [Порядок правил Mihomo](https://wiki.metacubex.one/en/config/rules/)

```yaml
  - GEOSITE,category-ru,DIRECT
  - GEOIP,RU,DIRECT
```

Проверьте конфигурацию ядром от пользователя службы. Перезапускайте службу после успешной валидации. Затем проверьте список загруженных правил через Unix API и сделайте HTTPS-запрос через SOCKS5 к российскому и зарубежному ресурсу. Проверьте решение `DIRECT` или `PROXY` для обоих запросов по диагностике Mihomo.

```bash
"$mihomo_home/bin/mihomo" -t -d "$mihomo_home" -f "$mihomo_home/config.yaml" &&
    sudo systemctl restart mihomo-cli.service
curl --fail --silent --show-error --max-time 15 \
    --unix-socket "$mihomo_home/mihomo.sock" http://localhost/rules |
    python3 -c 'import json,sys; print([(r["payload"], r["proxy"]) for r in json.load(sys.stdin)["rules"] if r["payload"].lower() in {"category-ru", "ru"}])'
```

Сохраните правила RU в процедуре обновления профиля. Операции, которые снова генерируют `config.yaml`, могут удалить ручные правила. После смены профиля или режима проверьте их, при необходимости внесите повторно, проверьте конфигурацию и перезапустите службу. Оставьте файл доступным только пользователю службы, чтобы CLI мог обновлять конфигурацию.

Перед пилотом проверьте доступность Unix-сокета для сторожа, выход транспорта прокси через таблицу WAN при включённом AdGuard и фактический порт транспорта провайдера. Если сокет отличается от пути по умолчанию в стороже, передайте нужный `--socket` в `ExecStart` и `ExecStopPost` службы `vpngw-failover`. Установщик бота также использует `/home/pi`; при другом пользователе адаптируйте его пути.

## Исходная точка

Рабочий образец — Raspberry Pi, ветка dev, версия шлюза 907dcda. 14 декабря 2026 года в 16:45 МСК на нём были активны mihomo-cli, dnsmasq и vpngw-failover. Сторож показывал рабочий туннель AdGuard и доступный резерв Mihomo. На этом узле LAN использует eth0, туннель — tun0, резервный транспорт Mihomo — UDP/27015, WAN — таблицу 100.

Аудит Orange Pi выполнен через SSH по псевдониму узла по SSTP. Плата Orange Pi Zero 3, Armbian на Debian 13 ARM64, ядро `6.18.26-current-sunxi64`. Параметры, подтверждённые на узле:

| Компонент | Текущее состояние |
| --- | --- |
| LAN и WAN | `end0`; таблица 100 уже содержит рабочий маршрут по умолчанию |
| Основной VPN | Активен AdGuard VPN CLI v1.7.12. HTTPS через `tun0` и `end0` показал разные внешние адреса |
| Маршрутизация | IPv4 forwarding включён. Метка `0x371` использует таблицу 100, правила AdGuard используют таблицу 880. Приоритеты 104–112 в выводе `ip rule` свободны |
| Доступ с Raspberry Pi | SSH-клиент подключается через SSTP. Ответ Orange Pi идёт через WAN-шлюз по `end0` |
| DNS | Активен dnsmasq 2.91 с поддержкой ipset/nftset. Настроены `94.140.14.14` и `94.140.14.15`, домены .ru и Яндекса привязаны к `updateru` |
| Стартер и RU-IP | Журнал cron показывает действующие скрипты в `/usr/local/bin/`; есть `/etc/vpn-gw.conf` и дисковый кэш RU-IP |
| Резерв и сторож | Службы Mihomo и vpngw-failover отсутствуют. Не обнаружены команды `mihomo` и `nft`, порты 7897 и 17897 свободны на момент проверки |
| Ядро | TUN встроен, cgroup v2 смонтирован. nftables, nft socket, TPROXY и ipset собраны модулями |

Снимок с `sudo` в 18:46 МСК подтвердил подключение AdGuard к **BUCHAREST** в режиме TUN. Служба `adguardvpn.service` успешно завершила запуск через `/usr/local/bin/adguardvpn-starter.sh`. Дальше root-cron запускает стартер каждую минуту, проверку bypass каждые 15 минут и принудительное обновление RU-IP в 02:00. В 02:00 обычная и принудительная задачи стартуют одновременно. При переносе использовать актуальный скрипт, где принудительное обновление ждёт освобождения блокировки, и заменить пути в существующих записях cron.

`iptables-save` подтвердил backend nf_tables, метку `0x371` для адресов из `updateru` и MASQUERADE на `end0` для этого набора и на `tun0` для VPN. В выводе `ipset list -name` есть только `updateru`. Число элементов команда не показывает. Отдельная база подсетей `vpngw_ru_feed` ещё не подключена. Перед пилотом проверить полный ruleset после установки утилиты `nft`.

AdGuard сообщил, что не смог настроить системный DNS. На шлюзе работает dnsmasq с собственными upstream. Для пилота сохранить действующую конфигурацию системного DNS и отдельно проверить разрешение имён с клиентского устройства при работающем AdGuard и при переключении на Mihomo.

## Что сверить перед изменением маршрутов

Подключиться с Raspberry Pi по SSH. Следующие команды выполнить на Orange Pi. `sudo -v` запрашивает пароль один раз в текущей сессии.

```bash
sudo -v
sudo /opt/adguardvpn_cli/adguardvpn-cli --version
sudo /opt/adguardvpn_cli/adguardvpn-cli status
sudo systemctl status adguardvpn.service dnsmasq.service --no-pager

uname -smr
cat /etc/os-release
ip -br -4 addr
ip -4 rule show
ip -4 route show table main
ip -4 route show table 100
ip -4 route get "${SSH_CONNECTION%% *}"
cat /proc/sys/net/ipv4/ip_forward
sudo ss -lntup

sudo crontab -l
sudo iptables-save
sudo ipset list -name
if sudo test -x /usr/sbin/nft; then
    sudo /usr/sbin/nft list ruleset
fi
```

Сверить активные и установленные службы с cron и таймерами. Зафиксировать интерфейс, шлюз и маршрут обратно к SSH-клиенту. Проверить внешний IPv4 через основной туннель и WAN. При передаче результатов скрыть секреты, если они присутствуют в расписании.

## Порядок перехода

1. **Сохранить доступ.** Открыть вторую административную сессию либо консоль. Сохранить исходные настройки сети, firewall, VPN, DNS, cron и перечень включённых служб в закрытом каталоге на Orange Pi. Если доступ зависит от действующего VPN, предусмотреть независимый путь управления до теста отказа.
2. **Подготовить основной VPN.** Оставить действующий AdGuard CLI и `tun0`. Сверить root-crontab и `MAIN_SH_DIR`. На Orange Pi задачи используют `/usr/local/bin/`, а текущий проект устанавливает копии в `/usr/local/bin/vpngw/`. При обновлении перенести расписание на новые пути одним изменением, без двух одновременно действующих стартеров.
3. **Согласовать маршрутизацию.** Использовать фактическую LAN-подсеть на `end0`, существующий WAN-шлюз и `tun0`. Установить пакет `nftables` и проверить правила TPROXY в изолированном сетевом пространстве. Выяснить владельцев таблиц 100 и 17897, приоритетов 104–112, метки обхода 0x371 и таблицы nftables vpngw_failover. Таблица 100 должна вести во внешний WAN. Сохранить маршрут к административной сети. Перед переносом правил RU-IP/V2Fly проверить, какой DNS обслуживает LAN, и поддерживает ли он интеграцию dnsmasq/ipset.
4. **Испытать сторож на одном клиенте.** В /etc/vpngw-failover.conf задать FAILOVER_LAN, FAILOVER_TUN, FAILOVER_TRANSPORT_PORT и FAILOVER_CLIENTS с адресом отдельного клиента /32. Сначала запустить наблюдение, затем запустить службу в режиме применения только для пилота. До пилота сделать список upstream DNS настраиваемым в стороже и задать `94.140.14.14,94.140.14.15` для Orange Pi. В текущей версии сторож направляет через WAN только запросы dnsmasq к `8.8.8.8` и `8.8.4.4`, поэтому при отказе AdGuard резерв может остаться без DNS. Менять шлюз/DNS сначала только у пилотного клиента.
5. **Принять работу и расширить охват.** С пилотного клиента проверить DNS, внешний IPv4 и прикладной TCP/UDP. В норме публичный трафик идёт через AdGuard. При управляемом отказе туннеля ожидается Mihomo после примерно 10 секунд непрерывных неудач плюс время проверок. После восстановления — возврат примерно через 25 секунд стабильной работы. Проверить переключение в принудительный прокси и обратно, обход RU в автоматическом режиме, блокировку публичного TCP/UDP при отказе обоих каналов и доступность управления. Проверять новыми соединениями. IPv6 и ICMP требуют отдельной политики. Расширить FAILOVER_CLIENTS и включить автозапуск после успешного пилота и проверки загрузки с консольным доступом.

## Откат

Вернуть пилотному клиенту прежний шлюз и DNS. Остановить и отключить добавленный vpngw-failover.service. Его ExecStopPost удаляет собственные правила, маршруты и созданный им TPROXY. Сверить результат с исходным снимком. Отдельно восстановить изменённые DNS, cron, маршруты обхода и первоначальный VPN-менеджер, отключить только вновь добавленные службы. Проверить доступ с Mac и реальный выход клиента через прежний шлюз.

[Режимы и процедура теста отказа](mihomo-failover.md)
