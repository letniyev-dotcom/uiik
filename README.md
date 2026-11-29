# letnievpn iOS

Перенос letnievpn с Android: главный экран (кнопка включения, умное
подключение, подписки с серверами, пинги), светлая/тёмная темы.

VPN — настоящий: Packet Tunnel Extension со своим ядром на Swift
(TUN-стек TCP/UDP/DNS/ICMP). Поддерживаемые протоколы серверов:
Shadowsocks (aes-128/256-gcm, chacha20-ietf-poly1305), Trojan (TLS),
VLESS (tcp/ws, TLS или без). VLESS+REALITY, gRPC и VMess в этом ядре
не поддерживаются — такие серверы помечаются в списке и умный режим
их пропускает.

Как на Android: загрузка подписок с заголовками устройства
(x-hwid и др.), умный выбор сервера по настоящей пробе трафика
(generate_204), мониторинг и автопереключение при обрыве,
подъём после перезагрузки в умном режиме (On Demand).

## Сборка

```bash
brew install xcodegen
xcodegen
open letnievpn.xcodeproj
```

Для запуска на устройстве нужен профиль с правом Network Extensions
(packet-tunnel): бесплатный Apple ID через Xcode (Personal Team) подходит.

## Сборка IPA через GitHub Actions

Пуш в `main` или запуск workflow вручную. Артефакт `letnievpn-unsigned-ipa` —
неподписанный IPA; подписывается самостоятельно (AltStore/Sideloadly/Xcode).
При подписании убедитесь, что расширение `letnievpnTunnel.appex` подписано
тем же сертификатом, что и приложение.
