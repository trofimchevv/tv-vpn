# TV VPN

Пульт управления VPN-туннелем и режимом «интернет для телевизора» для Windows.
Написано на PowerShell + WPF (XAML), без сторонних NuGet-пакетов и без установки
тяжёлых зависимостей.

> **В репозитории нет никаких личных данных.** Здесь только код.
> Серверы, подписки, ключи, логины, SSID и пароли — вы настраиваете сами.
> Никаких «зашитых» токенов, чужих конфигураций и логов в репозитории нет.

---

## Что умеет

- **VPN-режим** — запуск/остановка внешнего SOCKS5-клиента (Happ или любой
  другой на `127.0.0.1:10808`) и контроль состояния туннеля.
- **TV VPN** — разворачивает точку доступа Windows, поднимает TUN-прокси
  (sing-box) и пропускает интернет на телевизор.
- **Восстановление сети** — если туннель «упал», скрипты возвращают систему в
  рабочее состояние, не ломая обычный интернет.
- **GUI** на WPF: кнопка питания, статусы, темы оформления, настройки хотспота.
- **Диагностика** — `Diagnose-TV-VPN.ps1` проверяет порты, процессы, правила
  firewall и состояние точки доступа.

---

## Что нужно подготовить (важно, прочитайте целиком)

Репозиторий — это только «пульт». Чтобы он заработал, нужны компоненты,
которые вы ставите и настраиваете сами.

### 1. Система

| Требование | Зачем |
|---|---|
| Windows 10/11 x64 | проверено на Windows 11 24H2 |
| PowerShell 5.1 | встроен в Windows |
| .NET Framework 4.8 | встроен, нужен для WPF-интерфейса |
| Права администратора | firewall, ICS (общий доступ), автозапуск, точка доступа |

### 2. VPN-клиент

TV VPN не содержит собственного VPN-протокола. Он управляет внешним клиентом,
который поднимает локальный **SOCKS5-прокси на порту `10808`**.

- **Happ** — клиент, под который рассчитана интеграция (пути установки ищутся в
  `C:\Program Files\FlyFrogLLC\Happ\Happ.exe` и `%LOCALAPPDATA%\Happ\Happ.exe`).
  Скачайте официальную версию с сайта разработчика.
- Либо **любой другой клиент**, поднимающий SOCKS5 на `127.0.0.1:10808`
  (xray, sing-box, v2ray и т.п.). Тогда правьте `$HappCandidates` в
  `src\TV-VPN.ps1`.

**Серверы/подписку вы добавляете в клиент сами.** В репозитории их нет и быть
не может.

### 3. sing-box (для TV-режима)

Нужен бинарник `sing-box-tv.exe` (сборка sing-box для Windows x64).
Скачайте релиз с GitHub: <https://github.com/SagerNet/sing-box/releases>
и положите файл в `%LOCALAPPDATA%\vpn\sing-box-tv.exe`.

### 4. tun2proxy (опционально)

Для режима `src\tv-gateway.ps1` нужен `tun2proxy-bin.exe`
(<https://github.com/tun2proxy/tun2proxy/releases>).
Положите его в `%LOCALAPPDATA%\vpn\tun2proxy-bin.exe`.

### 5. LG TV (только если нужен TV-режим)

- Телевизор LG на webOS с включённым режимом разработчика и доступом по SSH
  (ключ `webos_rsa` кладётся в `~\.ssh\lg_webos`).
- **Node.js 18+** для скриптов `src\tv-*.js`.
- Пакет `ssh2`: `npm install ssh2` (или `npm install -g ssh2`).
- Подробная инструкция: [`docs/LG-TV-SETUP.md`](docs/LG-TV-SETUP.md).

### 6. Свои настройки

- `settings.json` — SSID и пароль вашей точки доступа (создаётся установщиком
  из `examples\settings.example.json`, **обязательно поменяйте пароль**).
- `config.json` — конфигурация sing-box. В репозитории её нет: соберите из
  своих ссылок через `src\build-config.ps1` или положите вручную.

---

## Чего в репозитории нет

Чтобы не было сюрпризов — этих файлов здесь **нет и не будет**:

- подписок, ссылок на серверы, `vless://`/`vmess://`/`trojan://`;
- токенов, UUID, приватных ключей, паролей;
- готовых `config.json`, `tv-tun.json`, `settings.json` с реальными данными;
- логов, состояния (`vpn-state.json`), `install-info.json`;
- бинарников (`sing-box.zip`, `dnsproxy.zip`, `payload*.zip`, `*.exe`);
- личных путей и имён пользователя.

Всё это добавляется локально и перечислено в `.gitignore`.

---

## Структура

```
tv-vpn/
├─ src/                     исполняемые скрипты (копируются в %LOCALAPPDATA%\vpn)
│  ├─ TV-VPN.ps1            движок TV-режима
│  ├─ TV-VPN-GUI.ps1        WPF-интерфейс TV VPN
│  ├─ VPNControl.ps1        интерфейс TV VPN
│  ├─ vpn-toggle.ps1        включение/выключение туннеля
│  ├─ watchdog*.ps1         контроль и авто-восстановление
│  ├─ boot.ps1              запуск службы при входе
│  ├─ build-config.ps1      сборка config.json из ваших ссылок
│  ├─ Diagnose-TV-VPN.ps1    диагностика
│  ├─ TV-VPN-*.ps1        настройка/сброс TV-режима
│  ├─ *hotspot*.ps1         точка доступа Windows
│  ├─ happ-connect.ps1      драйвер клиента Happ
│  ├─ tv-*.js               настройка LG webOS по SSH
│  └─ *.vbs / *.bat         ярлыки запуска без окна консоли
├─ assets/                  иконки и логотип
├─ setup/                   установка и удаление
│  ├─ Install-TV-VPN.ps1     установка из этого репозитория
│  ├─ uninstall.ps1         удаление
│  └─ rebuild-icons.ps1     пересборка .ico
├─ examples/                шаблоны настроек
├─ docs/                    подробные инструкции
├─ LICENSE                  MIT
└─ README.md
```

---

## Быстрый старт

Можно клонировать репозиторий или скачать готовый архив со страницы
[Releases](https://github.com/trofimchevv/tv-vpn/releases).

```powershell
git clone https://github.com/trofimchevv/tv-vpn.git
cd tv-vpn

# 1) Установить в %LOCALAPPDATA%\vpn и создать ярлыки
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Install-TV-VPN.ps1

# 2) Положить sing-box-tv.exe в %LOCALAPPDATA%\vpn
# 3) Отредактировать %LOCALAPPDATA%\vpn\settings.json (SSID и пароль)
# 4) Запустить
wscript.exe "%LOCALAPPDATA%\vpn\TV-VPN-GUI.vbs"
```

Установщик:

- копирует `src\*` и `assets\*` в `%LOCALAPPDATA%\vpn`;
- создаёт `settings.json` из шаблона, если его ещё нет;
- добавляет ярлыки «TV VPN» (телевизор) и «VPN» на рабочий стол;
- по желанию прописывает автозапуск службы при входе в систему.

Флаги: `-TargetDir <путь>`, `-NoShortcuts`, `-NoAutostart`.

---

## Настройка

### `settings.json`

```json
{
  "profileName": "TV VPN",
  "ssid": "TV VPN",
  "password": "ChangeMe-1234",
  "stars": "anim"
}
```

| Поле | Значение |
|---|---|
| `profileName` | имя профиля точки доступа |
| `ssid` | имя Wi-Fi сети для телевизора |
| `password` | пароль Wi-Fi (минимум 8 символов) |
| `stars` | тема фона: `stars`, `forest`, `ocean`, `aurora`, `embers`, `rain` |

### `config.json`

Конфигурация sing-box. В репозитории её нет. Варианты:

1. Собрать из своих ссылок: `src\build-config.ps1` (поддерживает
   `vless://`, `vmess://`, `trojan://`, `ss://`).
2. Положить готовый файл вручную.

Формат — стандартный конфиг sing-box (inbounds/outbounds/route).

---

## Режим TV

1. Включите мобильную точку доступа Windows (TV VPN делает это сам).
2. Подключите телевизор к этой сети.
3. TV VPN поднимает TUN-прокси и направляет трафик телевизора в туннель.

Адрес шлюза точки доступа Windows — `192.168.137.1` (стандарт ICS).
Если у вас нестандартная схема, поправьте параметры `-HotspotIp` / `-LanCidr`
в соответствующих скриптах.

Подробности и настройка LG TV: [`docs/LG-TV-SETUP.md`](docs/LG-TV-SETUP.md).

---

## Обновление

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup\Install-TV-VPN.ps1
```

`Install-TV-VPN.ps1` не перезаписывает `settings.json` и `config.json`, поэтому
ваши настройки сохранятся.

## Удаление

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\vpn\uninstall.ps1"
```

---

## Диагностика

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\vpn\Diagnose-TV-VPN.ps1"
```

Частые проблемы:

| Симптом | Причина / решение |
|---|---|
| `Happ.exe not found` | клиент не установлен или лежит в другом месте — поправьте `$HappCandidates` |
| Порт `10808` занят | другой прокси-клиент уже запущен; закройте его |
| Нет интернета на ТВ | проверьте, что `sing-box-tv.exe` на месте и порт `1080` слушается |
| Не создаётся хотспот | нужен адаптер Wi-Fi и права администратора |
| Пустые иконки ярлыков | пересоберите кэш: `ie4uinit.exe -show` |

---

## Безопасность

- Скрипты не отправляют данные наружу и не содержат телеметрии.
- Все секреты (пароли, ключи, подписки) хранятся только локально и
  перечислены в `.gitignore`.
- Перед публикацией своих изменений проверяйте, что не закоммитили
  `settings.json`, `config.json` и логи.

---

## Лицензия

MIT — см. [`LICENSE`](LICENSE).

Автор: [@trofimchevv](https://github.com/trofimchevv)
