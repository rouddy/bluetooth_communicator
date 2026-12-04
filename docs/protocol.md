# BLE 메시지 프로토콜 v1

> 상태: **Android와 iOS에 구현했습니다**(14절의 1–6단계, Android는 7단계도). 내장 기능 `/clipboard`, `/file`, `/control/media`, `/tcp`(10절)도 있습니다. `/control/media`는 Android만 조작당하고, iOS는 조작하는 쪽만 합니다. `/tcp`(같은 Wi-Fi에 있으면 TCP로 보내기)는 Android끼리만 합니다. 관련 TODO: 23번.
> 구현하면서 기기에서 확인한 내용을 반영해 원래 설계에서 바뀐 곳이 있습니다. 4절(조각 최대 512바이트), 9절(연결된 링크가 살아 있는지 확인), 10절(`/ping`), 12절(확정된 채널 계약)입니다.

## 1. 목표와 범위

지금의 텍스트 채팅은 이 프로토콜을 만들고 검증하기 위한 수단입니다. 실제로 만들려는 기능은 두 가지입니다.

1. **원격 조작**: 상대 폰의 음악 재생, 정지 같은 간단한 조작
2. **앱 간 통신 중계**: 다른 Android 앱이 AIDL로 이 앱을 거쳐 상대 폰에 있는 **같은 앱**과 데이터를 주고받음

범위에서 뺀 것
- **Wi-Fi 테더링**: 일반 앱은 켜고 끌 수 없습니다. `TetheringManager`는 시스템 API이고 `TETHER_PRIVILEGED`가 필요합니다. 일반 앱이 쓸 수 있는 `startLocalOnlyHotspot`은 인터넷을 공유하지 않습니다. iOS도 개인용 핫스팟을 앱에서 제어할 수 없습니다.
- **대용량 전송**: GATT 처리량은 초당 수 KB에서 수십 KB 정도입니다. 파일은 `/file`(10절)로 보낼 수 있지만 큰 파일은 오래 걸립니다. 두 Android 폰이 같은 Wi-Fi에 있으면 `/tcp`(10절)가 frame을 TCP로 보내서 초당 MB 단위가 됩니다. 그 밖의 경우에 더 빨라야 하면 L2CAP CoC(Android 10+, iOS 11+)로 Frame 계층만 바꿉니다.
- **iOS의 앱 간 통신**: iOS에는 AIDL에 해당하는 수단이 없습니다. iOS는 원격 조작을 하는 쪽과 `/debug/chat`만 지원합니다.
- **오래 보관했다가 전달(store-and-forward)**: v1의 TTL은 최대 60초입니다.

설계 원칙
- 프로토콜은 네이티브(Android `BluetoothBackgroundService`, iOS `IOSBleBackgroundManager`)에 구현합니다. 명령 실행과 AIDL은 Flutter가 실행 중이 아니어도 동작해야 하기 때문입니다. Dart는 UI와 디버그용 클라이언트입니다.
- 정수는 모두 little-endian입니다.
- 블루투스 bond는 계속 필요합니다. bond가 있어야 주소가 고정되고(RPA 해석) 링크가 암호화됩니다. 그 위에 앱 수준 인증을 얹습니다(6절).

## 2. 용어

| 용어 | 뜻 |
|---|---|
| deviceId | 링크 수준 주소. Android는 MAC, iOS는 `CBPeripheral`/`CBCentral`의 identifier. 연결할 때만 씁니다 |
| peerId | 앱을 설치할 때 한 번 만드는 16바이트 UUID. 공개 값입니다 |
| K | peer 쌍마다 앱 페어링으로 만드는 32바이트 비밀 키 |
| 링크 | 한 역할로 맺은 GATT 연결 하나. 두 폰 사이에는 하나만 둡니다(9절) |
| C / P | 그 링크의 central / peripheral |
| 세션 | 링크 하나 위에서 인증을 마친 상태와 그 세션 키 |
| low / high | 두 peerId를 바이트 순서로 비교했을 때 작은 쪽 / 큰 쪽. 두 링크가 동시에 생겼을 때 하나를 고르는 데만 씁니다(9절) |

표기: `‖`는 이어 붙이기, `H`는 SHA-256, `HMAC(k, m)`은 HMAC-SHA256입니다. 따옴표 안의 문자열은 ASCII 바이트입니다.

## 3. 계층 구조

```
payload    /control/media, /debug/chat, <패키지명>/...
Envelope   DATA, ACK, CAPS, UNPAIR             ← SEALED record 안에만 있음
Record     핸드셰이크(평문): HELLO, AUTH, PAIR_*, REJECT
           SEALED(AES-GCM): Envelope 하나
Frame      record를 ATT 패킷 크기로 나누고 다시 합침
GATT       message characteristic (central은 write, peripheral은 notify)
           또는 TCP 연결 (`/tcp`, 10절: 두 폰이 같은 Wi-Fi에 있을 때. record 하나가 frame 하나)
```

평문으로 오가는 것은 핸드셰이크 record뿐이고, 그 뒤의 모든 메시지는 SEALED record로 감쌉니다.

## 4. Frame

ATT 패킷(write 하나 또는 notification 하나)마다 프레임 하나가 실립니다.

| byte | 내용 |
|---|---|
| 0 | bit7 `S`(첫 조각), bit6 `E`(마지막 조각), bit0–5 `tid`(전송 번호 0–63) |
| 1–4 | record 전체 길이 u32. `S=1, E=0`일 때만 있습니다 |
| 나머지 | 조각 데이터 |

- 조각 하나의 최대 크기(헤더 포함)는 그 링크의 ATT MTU − 3이고, **512바이트를 넘지 않습니다.** ATT attribute 값은 최대 512바이트라서, MTU가 517이어도 514바이트 write는 거절됩니다(Android, invalid attribute value length).

  | 링크 | MTU를 얻는 곳 |
  |---|---|
  | Android client | `onMtuChanged` (`requestMtu(517)` 결과) |
  | Android server | `BluetoothGattServerCallback.onMtuChanged`. 오지 않으면 같은 기기의 client 쪽 MTU, 그것도 없으면 23. MTU는 연결(ACL)마다 하나라 두 역할이 같이 씁니다. 이미 연결된 상태에서 구독한 central은 MTU를 다시 협상하지 않아서 server에는 `onMtuChanged`가 오지 않습니다 |
  | iOS central | `maximumWriteValueLength(for: .withoutResponse)`. `.withResponse`는 MTU와 상관없이 512(long write 한도)를 돌려주므로 쓰지 않습니다 |
  | iOS peripheral | `CBCentral.maximumUpdateValueLength` |

- record가 한 조각에 들어가면 `S=1, E=1`이고 길이 필드가 없습니다. 오버헤드는 1바이트입니다.
- 보내는 쪽은 링크마다 `tid` 0–63을 돌려 쓰고, 끝나지 않은 tid는 다시 쓰지 않습니다. 받는 쪽은 (링크, tid)마다 버퍼를 둡니다.
- 서로 다른 tid의 조각은 섞여 올 수 있고, 받는 쪽은 이것을 반드시 처리해야 합니다. 같은 tid 안에서는 순서대로 옵니다. 그래서 큰 record를 보내는 중에도 ACK이나 명령을 끼워 보낼 수 있습니다.
- 한 record의 조각은 모두 같은 링크로 보냅니다. 링크가 끊기면 그 링크의 미완성 버퍼를 모두 버립니다.
- 링크에 TCP 연결(10절 `/tcp`)이 있어도 한 record는 한 운반 수단(GATT 또는 TCP)으로만 보냅니다. TCP에는 ATT 값의 한도가 없으므로 record 하나를 frame 하나(`S=1, E=1`)에 담습니다. 받는 쪽은 운반 수단마다 버퍼를 따로 둡니다.
- 받는 쪽은 이런 경우 그 tid의 버퍼를 버립니다.
  - `S` 없이 시작한 조각이 옴
  - 진행 중인 tid에 `S`가 다시 옴. 이전 버퍼를 버리고 새로 시작합니다
  - 누적 길이가 선언한 길이나 `maxMessageSize`를 넘음
  - `E`가 왔는데 길이가 선언한 값과 다름
- 전송 방식: central은 지금처럼 write with response를 `GattOperationQueue`로 하나씩 보내고, peripheral은 notification을 씁니다. 모든 조각이 MTU − 3 이하이므로 long write(prepared write)는 더 이상 쓰지 않습니다.
- `maxMessageSize`는 다시 합친 record의 최대 크기입니다. v1은 65,536바이트이고 HELLO로 교환합니다. 보내려는 record가 상대 값을 넘으면 보내지 않고 로컬에서 `TOO_LARGE`로 실패시킵니다.
- MTU 협상을 못 해서 조각이 20바이트면 짧은 명령도 3조각이 됩니다(10절의 media 명령이 약 45바이트).
- Android ↔ Android(MTU 517)에서 측정한 값: 3,000바이트 메시지가 ACK까지 약 0.5초입니다.

## 5. Record

모든 record는 `u8 version`, `u8 type`으로 시작합니다. v1의 version은 1입니다.

| type | 이름 | 형태 | body |
|---|---|---|---|
| 0x01 | HELLO | 평문 | TLV (6.2) |
| 0x02 | AUTH | 평문 | `mac[32]` |
| 0x03 | PAIR_REQUEST | 평문 | 없음 |
| 0x04 | PAIR_COMMIT | 평문 | `commit[32]` |
| 0x05 | PAIR_KEY | 평문 | `pk[65]` (P-256, X9.62 uncompressed) |
| 0x06 | PAIR_CONFIRM | 평문 | `mac[32]` |
| 0x07 | REJECT | 평문 | `u8 reason` (6.5) |
| 0x10 | SEALED | 암호 | 아래 표 |

**TLV**: `u8 tag`, `u16 len`, `value[len]`를 반복합니다. 모르는 tag는 건너뜁니다. HELLO와 CAPS가 씁니다.

**SEALED**

| off | size | field |
|---|---|---|
| 0 | 1 | version |
| 1 | 1 | type = 0x10 |
| 2 | 4 | counter u32 |
| 6 | n | 암호문 (Envelope, 7절) |
| 6+n | 16 | GCM tag |

- 암호는 AES-256-GCM이고, 키는 세션의 방향별 키입니다(6.4).
- nonce(12바이트)는 `counter(u32 LE) ‖ 0x00 × 8`이고, AAD는 0–5번 바이트입니다.
- counter는 세션·방향마다 0부터 1씩 늘립니다. 한계에 닿으면 C가 링크를 닫습니다.
- 받는 쪽은 최근 64개짜리 재전송 윈도우를 둡니다(가장 큰 counter와 비트맵). 이미 받은 counter나 윈도우보다 오래된 counter는 버립니다. 조각이 섞여 오므로 record가 완성되는 순서는 counter 순서와 다를 수 있습니다.

## 6. 핸드셰이크

### 왜 앱 수준 인증이 필요한가

블루투스 bond는 **기기**를 인증할 뿐 **앱**을 인증하지 않습니다. 한 폰의 여러 앱이 같은 상대에 연결하면 링크(ATT bearer) 하나를 공유합니다. 그래서 상대 GATT server는 어느 앱이 write했는지 구분하지 못하고, 같은 characteristic을 구독한 다른 앱도 notification을 받을 수 있습니다. 따라서 이렇게 합니다.

- 연결할 때 한 번만 확인해서는 부족하고, **메시지마다** 인증하고 암호화합니다(SEALED).
- 비밀 키 K는 처음 한 번 ECDH로 만들고, 그 뒤에는 절대 전송하지 않습니다.
- 공개 식별자(peerId)와 비밀(K)은 분리합니다.

### 6.1 순서

핸드셰이크의 순서는 링크에서의 역할로 정해집니다. C는 그 링크의 central, P는 peripheral입니다.

```
C → P  HELLO_c                    C가 CCCD 구독을 마치면 보냄
P → C  HELLO_p                    같은 peer와 이미 링크가 있으면 대신 REJECT(ALREADY_CONNECTED) (9절)
C → P  AUTH_c                     C에 P의 K가 있을 때
       또는 PAIR_REQUEST          사용자가 연결 버튼으로 시작한 링크이고, K가 없거나 다시 페어링이 필요할 때 (6.3)
       또는 REJECT(UNKNOWN_PEER)  둘 다 아닐 때
P → C  AUTH_p                     AUTH_c가 맞으면. 이것으로 세션이 맺어짐
       또는 PAIR_COMMIT …         PAIR_REQUEST를 받았을 때 (6.3)
       또는 REJECT                K가 없거나(UNKNOWN_PEER) mac이 틀렸을 때(BAD_MAC)
```

- 상대의 핸드셰이크 record를 기다리는 동안에는 다른 record를 보내지 않습니다.
- P는 AUTH_c를 검증하고 AUTH_p를 보내면 세션이 맺어지고, C는 AUTH_p를 검증하면 세션이 맺어집니다. Dart의 `connected` 이벤트는 이 시점에 보냅니다.
- REJECT를 보내거나 받으면 그 링크의 핸드셰이크는 끝납니다. **링크는 C가 닫습니다.** iOS peripheral은 central과의 연결을 끊을 수 없기 때문입니다.

### 6.2 HELLO

| tag | 이름 | 값 | |
|---|---|---|---|
| 0x01 | peerId | 16바이트 | 필수 |
| 0x02 | nonce | 16바이트 | 필수. 링크마다 새로 만든 난수 |
| 0x03 | name | UTF-8, 64바이트 이하 | 표시 이름 |
| 0x04 | platform | u8 | 1 Android, 2 iOS |
| 0x05 | appVersion | UTF-8 | |
| 0x06 | maxMessageSize | u32 | |
| 0x07 | nonceC | 16바이트 | HELLO_p만. 답하는 HELLO_c의 nonce |

- HELLO의 version은 보내는 쪽이 지원하는 가장 높은 버전입니다. 양쪽은 둘 중 낮은 버전으로 동작하고, 공통 버전이 없으면 REJECT(UNSUPPORTED_VERSION)입니다.
- name: Android는 `Settings.Global.DEVICE_NAME`을 씁니다. iOS는 16부터 별도 entitlement 없이는 `UIDevice.name`이 "iPhone"만 돌려주므로, 앱 설정에서 이름을 받습니다(기본값 "iPhone").
- `T_hello = H(HELLO_c ‖ HELLO_p)`. 각 HELLO는 다시 합친 record 바이트 전체입니다.
- C는 nonceC가 자기가 보낸 HELLO_c의 nonce와 다른 HELLO_p를 버립니다. C가 같은 연결에서 핸드셰이크를 다시 시작하면(상대가 GATT server를 다시 등록해서 다시 구독하는 경우) 앞선 HELLO_c에 대한 답도 오는데, 그것으로 T_hello를 계산하면 AUTH가 BAD_MAC으로 실패하기 때문입니다(기기에서 확인함). nonceC가 없는 HELLO_p는 예전처럼 받습니다.
- HELLO는 평문이지만 T_hello가 AUTH와 세션 키에 들어갑니다. 그래서 내용을 바꿔치기하면 AUTH가 실패합니다. nonce가 링크마다 새로 만들어지므로, 다른 링크에서 엿본 AUTH도 통하지 않습니다.

### 6.3 앱 페어링

**페어링은 P가 시작합니다.** C가 PAIR_REQUEST로 요청하면 P가 PAIR_COMMIT으로 키 교환을 시작합니다. P-256 ECDH로 K를 만들고, 양쪽 화면에 같은 확인 코드를 띄워 사용자 승인을 받습니다. 이 승인이 **peer별 사용자 승인**입니다.

```
[OS 페어링 (숫자 비교)]                       ← 지금과 같음
C ⇄ P  HELLO_c, HELLO_p
C → P  PAIR_REQUEST
P → C  PAIR_COMMIT  c = H("rbc-commit-v1" ‖ pk_P)
C → P  PAIR_KEY     pk_C
P → C  PAIR_KEY     pk_P                      ← C가 c와 맞는지 확인
       양쪽: K 계산, 확인 코드 표시, 사용자 승인 대기 (60초)
C ⇄ P  PAIR_CONFIRM (각자 승인한 뒤)
       양쪽: 내가 승인했고 상대 CONFIRM이 맞으면 K 저장
C → P  AUTH_c,  P → C  AUTH_p                 (6.4)
```

- 커밋을 먼저 보내는 이유는, 중간에 끼어든 쪽이 상대 공개키를 본 뒤에 확인 코드가 우연히 같아지는 키를 고를 수 없게 하기 위해서입니다(블루투스 숫자 비교와 같은 방식).
- 계산식
  - `T_pair = H(T_hello ‖ pk_P ‖ pk_C)`
  - `Z` = ECDH 결과(x 좌표 32바이트)
  - `K = HKDF-SHA256(IKM = Z, salt = T_pair, info = "rbc-pair-key-v1", L = 32)`
  - 확인 코드 = (`H("rbc-code-v1" ‖ T_pair)` 앞 4바이트의 u32) mod 1,000,000, 앞에 0을 채운 6자리
  - PAIR_CONFIRM의 mac = `HMAC(K, "rbc-confirm-v1" ‖ 보내는 쪽 peerId ‖ T_pair)`
- **승인 화면은 누군가 연결 버튼을 눌렀을 때만 뜹니다.** 그 이유는 두 가지입니다.
  - C는 사용자가 연결 버튼으로 시작한 링크(`connectDevice{pair: true}`)에서만 PAIR_REQUEST를 보냅니다.
  - 자동 재연결은 K가 있는 peer에만 합니다.

  그래서 거절했거나 삭제한 기기가 승인 화면을 반복해서 띄우지 않고, 차단 목록이 필요 없습니다.
- C 쪽 화면은 사용자가 직접 연결을 눌렀으니 예상한 화면이고, P 쪽 승인이 상대 기기 사용자의 동의입니다. 두 화면 모두 코드를 보여 주고, 양쪽이 모두 승인해야 합니다.
- P가 PAIR_REQUEST를 받으면
  - 승인 화면을 띄울 수 없으면 REJECT(CANNOT_PROMPT)를 보냅니다. iOS 앱이 백그라운드에 있을 때가 그렇습니다(iOS에는 아직 알림 흐름이 없음). Android는 백그라운드면 알림으로 승인 화면을 엽니다.
  - 이미 K가 있는 peer면 "다시 페어링" 문구로 묻습니다. 상대가 이 기기를 삭제했다가 다시 연결하는 경우입니다.
- 어느 쪽이든 거절하면 REJECT(USER_REJECTED), 60초가 지나면 REJECT(TIMEOUT)를 보냅니다.

### 6.4 AUTH와 세션 키

- `AUTH.mac = HMAC(K, "rbc-auth-v1" ‖ 보내는 쪽 peerId ‖ T_hello)`
- 세션 키: `k(X→Y) = HMAC(K, "rbc-session-v1" ‖ peerId_X ‖ peerId_Y ‖ T_hello)`. X가 Y에게 보내는 SEALED에 씁니다.
- 방향마다 키가 다르므로, 한 방향의 record를 반대 방향으로 되돌려 보낼 수 없습니다.
- K는 언제나 HMAC 키로만 씁니다. 그래서 Android Keystore에 꺼낼 수 없는 HMAC 키로 넣어 둘 수 있습니다(6.6). 세션 키는 메모리에만 둡니다.

### 6.5 REJECT와 실패 처리

| reason | 이름 | 보내는 때 |
|---|---|---|
| 1 | UNKNOWN_PEER | 상대 peerId의 K가 없음 |
| 2 | BAD_MAC | AUTH 검증 실패 |
| 3 | ALREADY_CONNECTED | 같은 peer와 다른 링크가 있음 (9절) |
| 4 | USER_REJECTED | 사용자가 페어링을 거절함 |
| 5 | TIMEOUT | 승인을 60초 동안 기다림 |
| 6 | CANNOT_PROMPT | 승인 화면을 띄울 수 없음 |
| 7 | COMMIT_MISMATCH | 받은 공개키가 커밋과 다름 |
| 8 | UNSUPPORTED_VERSION | 공통 버전이 없음 |

| 상황 | 처리 |
|---|---|
| 링크를 쓸 수 있게 된 뒤 10초 안에 HELLO나 AUTH가 끝나지 않음(승인 대기 중이 아닐 때) | C가 링크를 닫고 오류 이벤트를 보냅니다 |
| C가 UNKNOWN_PEER를 받음(P가 이 기기를 삭제함) | K는 유지합니다. 인증되지 않은 메시지라 이것만으로 지우지 않습니다. "다시 페어링 필요"로 표시하고 자동 재연결 대상에서 뺍니다. 사용자가 연결을 누르면 AUTH 대신 PAIR_REQUEST를 보냅니다 |
| C가 사용자 요청 없이 연결했는데 HELLO_p의 peerId를 모름(상대가 앱을 다시 설치함) | REJECT(UNKNOWN_PEER)를 보내고, 위와 같이 표시합니다 |
| BAD_MAC을 보내거나 받음 | 경고를 띄우고 자동 재연결 대상에서 뺍니다. 공격일 수 있으므로 자동으로 다시 페어링하지 않습니다 |
| USER_REJECTED, TIMEOUT, CANNOT_PROMPT | 양쪽 모두 "페어링 실패"를 표시합니다. C는 자동 재연결하지 않습니다 |
| ALREADY_CONNECTED | 9절 |
| 세션 중에 HELLO를 받음(상대 앱이 다시 시작됨) | 세션을 버리고 핸드셰이크를 처음부터 다시 합니다. C가 HELLO_p를 받으면 HELLO_c부터 다시 보냅니다 |
| P의 앱이 다시 시작됐는데 연결과 구독은 남음(iOS 상태 복원) | C는 세션이 살아 있다고 보고 HELLO_c를 보내지 않습니다. 그래서 P가 그 링크에서 nonceC 없는 HELLO_p를 먼저 보내고(`requestHandshake`), C는 위 줄처럼 다시 시작합니다 |
| SEALED 복호화 실패 | 그 record만 버립니다. 연속 5번이면 C가 링크를 닫습니다 |
| 세션 전에 SEALED가 옴, 세션 뒤에 다른 핸드셰이크 record가 옴 | 버립니다 |

### 6.6 키 저장과 수명

저장
- **Android**: peerId와 peer 정보(이름, deviceId, 상태)는 별도의 prefs 파일(예: `ble_identity`)에 둡니다. K는 Android Keystore에 HMAC-SHA256 키로 넣습니다(`KeyProtection`, `PURPOSE_SIGN`, 꺼낼 수 없음). 백그라운드와 잠금 상태에서도 써야 하므로 사용자 인증 조건은 걸지 않습니다.
- **iOS**: peerId와 K는 Keychain에 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`로 둡니다. 잠긴 상태의 백그라운드 재연결에서도 읽을 수 있고, 다른 기기로 옮겨지지 않습니다.
- **백업 제외**: 백업을 복원하면 같은 peerId를 쓰는 폰이 두 대가 됩니다. Android는 지금 백업 설정이 없어서 Auto Backup이 prefs를 백업하므로, `android:dataExtractionRules`로 이 파일을 제외합니다. iOS는 위의 `ThisDeviceOnly`로 해결됩니다.
- **iOS 재설치**: Keychain은 앱을 지워도 남습니다. Android와 동작을 맞추기 위해, 첫 실행(UserDefaults 표시가 없을 때)에 이 앱의 Keychain 항목을 지웁니다.

수명

| 상황 | 처리 |
|---|---|
| 앱 재설치, 데이터 삭제 | 새 peerId가 생기므로 상대에게는 새 기기입니다. 같은 deviceId의 예전 항목은 재페어링에 성공하면 교체하고, 목록에는 "다시 설치된 것 같습니다"를 안내할 수 있습니다 |
| OS 페어링만 해제됨 (20번 `bondLost`) | 다시 bond하면 K로 AUTH가 통과하므로 앱 승인을 다시 받지 않습니다 |
| 앱에서 기기 삭제 | 연결 중이면 UNPAIR를 보내고, K를 지우고, 자동 재연결 대상에서 뺍니다 |
| 삭제한 기기가 C로 다시 연결해 옴 | K가 없으므로 AUTH_c에 REJECT(UNKNOWN_PEER)로 답합니다. 승인 화면은 뜨지 않고, 상대는 자동 재연결을 멈춥니다 |
| UNPAIR를 받음 | K를 지우고, "상대가 연결을 해제함"으로 표시하고, 자동 재연결 대상에서 뺍니다. 링크는 C가 닫습니다 |

## 7. Envelope

SEALED record의 평문입니다.

| off | size | field |
|---|---|---|
| 0 | 1 | type |
| 1 | 1 | flags: bit0 `ACK_REQ`, bit1 `REPLY`. 나머지는 0으로 보내고, 받을 때는 무시합니다 |
| 2 | 4 | msgId u32 |
| 6 | … | body |

| type | 이름 | body |
|---|---|---|
| 0x01 | DATA | `u8 pathLen`, `path`, `u32 replyTo`(`REPLY`일 때만), payload(나머지 전부) |
| 0x02 | ACK | `u32 refMsgId`, `u8 status`. msgId와 flags는 0 |
| 0x03 | CAPS | TLV 목록 (아래) |
| 0x04 | UNPAIR | 없음. `ACK_REQ`를 붙입니다 |

**ACK status**

| 값 | 이름 | 뜻 |
|---|---|---|
| 0 | OK | 받는 쪽이 대상(Dart, 내장 기능, AIDL 앱)에 넘겼음 |
| 1 | NO_RECEIVER | 그 path를 받을 앱이 없음 |
| 2 | UNSUPPORTED | 모르는 내장 path나 envelope type |
| 3 | TOO_LARGE | |
| 4 | BUSY | 받는 쪽 대기열이 가득 참 |
| 5 | DENIED | 허용되지 않음 (서명이 다른 앱 등, 8절) |
| 6 | MALFORMED | |
| 255 | ERROR | |

ACK는 "도착했다"는 뜻입니다. 실행 결과는 따로 `REPLY` DATA로 보냅니다. 그래야 몇 초 걸리는 명령도 도착 여부는 바로 알 수 있습니다.

**CAPS**: 이 기기가 받을 수 있는 대상의 전체 목록입니다.
- tag 0x01: 내장 path(UTF-8). 예: `/control/media`
- tag 0x02: 앱. `u8 pkgLen`, `packageName`, `certSha256[32]`
- 세션이 맺어지면 보내고, 목록이 바뀔 때마다(AIDL 앱 등록·해제, 앱 설치·삭제) 다시 보냅니다. 받는 쪽은 통째로 바꿉니다. msgId가 마지막으로 적용한 값보다 작은 CAPS는 무시합니다.
- 암호화된 뒤에 보내므로, 설치된 앱 목록은 승인한 peer에게만 보입니다.

**UNPAIR**: 보낸 쪽은 ACK를 받거나 3초가 지나면 K를 지웁니다. 링크는 C가 닫습니다.

## 8. Path와 라우팅

- path는 UTF-8로 255바이트 이하입니다.
- `/`로 시작하는 path는 이 앱의 내장 기능입니다. 지금 정의된 것은 `/ping`, `/clipboard`, `/file`, `/control/media`, `/tcp`입니다.
- 그 밖의 path는 `<packageName>/<임의 문자열>`입니다. 첫 `/` 앞이 패키지명입니다.
- **앱 식별자**는 (패키지명, 서명 인증서 SHA-256)입니다. 패키지명만으로 판단하면, 서명이 다른 같은 이름의 앱을 사이드로드해서 데이터를 받을 수 있습니다.

보내는 쪽
- AIDL 호출자의 path는 호출자 자신의 패키지명으로 시작해야 합니다. 아니면 즉시 `DENIED`입니다. 그래서 외부 앱은 `/control/*`를 보낼 수 없습니다.
- 상대 CAPS에 같은 앱 식별자(내장 path면 그 path)가 없으면 보내지 않고 `NO_RECEIVER`로 실패시킵니다. `REPLY`는 상대의 요청에 대한 답이므로 확인하지 않습니다.

받는 쪽
- `/`로 시작하는 path는 내장 handler로 넘깁니다. handler가 없으면 `UNSUPPORTED`입니다.
- 앱 path는 세 가지를 모두 확인합니다. (1) 보낸 쪽 CAPS에 그 패키지가 선언돼 있고, (2) 선언된 인증서 해시가 이 폰에 설치된 같은 패키지의 인증서 해시와 같고, (3) 그 앱이 받을 수 있어야 합니다(11절). (1)이나 (2)가 아니면 `DENIED`, (3)이 아니면 `NO_RECEIVER`입니다.
- 결과적으로 앱은 **상대 폰의 같은 앱하고만** 통신할 수 있습니다.

## 9. 전달 규칙

- **msgId**: u32입니다. 보내는 쪽이 모든 peer에 걸쳐 1씩 늘리고 저장해서, 프로세스가 재시작돼도 이어집니다. 1부터 시작하고, 0은 "없음"입니다.
- **ACK_REQ**: `/debug/chat`, `/control` 요청, 내장 기능의 요청(`/clipboard`, `/file`), 앱 DATA, UNPAIR에는 붙입니다. `REPLY`에는 붙이지 않습니다.
- **중복 제거**: 받는 쪽은 peer별로 최근 2분 동안 받은 `ACK_REQ` DATA의 (msgId → status)를 기억합니다. 같은 msgId가 다시 오면 대상에 다시 넘기지 않고, 기억해 둔 status로 ACK만 다시 보냅니다.
- **재전송**: 한 링크 안에서는 GATT가 순서와 전달을 보장하므로 재전송하지 않습니다. ACK를 받기 전에 세션이 끊기면, 다시 연결된 세션으로 같은 msgId를 원래 순서대로 다시 보냅니다.
- **TTL**: 보내는 쪽이 메시지마다 정합니다. 기본값은 `/control` 10초, 그 밖에는 30초이고, 최대 60초입니다. TTL은 상대에게 보내지 않습니다(두 폰의 시계가 다름). 기다리는 동안 peer가 연결되지 않아도 TTL까지는 기다립니다.
- **ACK 대기**: 마지막 조각을 보낸 뒤 10초 안에 ACK가 없으면 실패로 처리합니다.
- **보낸 쪽이 받는 결과**: ACK status(0–255) 또는 로컬 결과입니다. 로컬 결과는 두 가지입니다.
  - `EXPIRED_NOT_SENT`(1000): 보내지 못함. 다시 시도해도 안전합니다
  - `EXPIRED_UNCONFIRMED`(1001): 보냈지만 ACK를 받지 못함. 상대가 받았을 수도 있습니다
- **순서**: peer별로 보낸 순서대로 나갑니다. 우선순위는 핸드셰이크 > ACK > `/control` > 그 밖의 DATA > 파일 조각(`/file`의 CHUNK, 10절) 순이고, 우선순위가 높은 record는 낮은 record의 조각 사이에 끼어들 수 있습니다. 같은 우선순위 안에서는 순서를 지킵니다. 그래서 파일을 보내는 중에도 다른 메시지가 파일 뒤에서 기다리지 않습니다.
  - `/ping`은 ACK와 같은 우선순위입니다. 순서와 상관이 없고, TCP로 바꾸는 동안에도 기다리지 않아야 하기 때문입니다(10절 `/tcp`).
  - ACK가 계속 기다리고 있으면 그 뒤의 명령과 메시지가 나가지 못합니다. 그래서 ACK 프레임 다음에 기다리는 `/control`이나 DATA가 있으면 그것이 한 프레임 먼저 갑니다(파일 조각은 그대로 맨 뒤). 파일을 받는 central이 그랬습니다. 상대의 notification으로 링크가 혼잡하면 central의 write가 느려져서 언제나 ACK가 기다리고 있었고, 그동안 보낸 메시지는 TTL이 지나 보내지 못했습니다(기기에서 확인함).
- **작은 프레임에서 파일 조각 미루기**: 링크가 기본 ATT MTU(23, 프레임 20바이트)로 올라왔으면, 파일 조각은 링크가 생긴 뒤 최대 3초까지 보내기 시작하지 않고 MTU가 커지기를 기다립니다(커지면 바로 보냄). 20바이트로 자르면 16 KiB 조각 하나가 820프레임인데, Android는 그만큼의 notification이 쌓이면 ATT 채널이 혼잡해지고, 혼잡한 동안에는 상대 write에 대한 응답을 버립니다. 상대(iPhone)는 응답을 30초 기다린 뒤 연결을 끊었습니다(기기에서 확인함). 다른 우선순위의 record는 기다리지 않습니다.
- **흐름 제어**: peer별로 ACK를 기다리는 DATA는 최대 4개입니다. AIDL 앱별 대기열은 32개이고, 넘으면 로컬에서 `BUSY`입니다.
- **전달 의미**: 보통은 한 번 전달됩니다. 다만 받는 쪽 프로세스가 재시작돼 중복 기록이 사라진 사이에 재전송이 오면 두 번 전달될 수 있습니다(at-least-once). 그래서 원격 조작은 TOGGLE보다 PLAY와 PAUSE처럼 여러 번 실행해도 결과가 같은 op를 쓰고, 앱은 (peerId, msgId)로 중복을 거릅니다.

**peer당 링크 하나 (24번)**

두 폰 사이에는 링크를 하나만 둡니다. 이미 C와 P로 연결된 기기가 반대 역할로 새로 연결하려고 하면, HELLO에서 같은 peerId가 확인되는 순간 새 연결을 실패시킵니다. 그래서 모든 record(ACK 포함)는 그 peer의 유일한 링크로 오갑니다.

- 어느 쪽이든 같은 peerId의 링크가 둘이 된 것을 알게 되면 아래 규칙으로 남길 링크를 정합니다. P는 HELLO_c를 받았을 때, C는 HELLO_p를 받았을 때 알게 됩니다. 양쪽이 같은 규칙을 쓰므로 같은 결론이 납니다.
  1. 세션이 맺어진 링크를 남깁니다. 먼저 연결된 쪽이 이깁니다. **단, 그 링크가 살아 있을 때만입니다.** 새 링크의 핸드셰이크를 잠시 멈추고 기존 링크로 `/ping`(10절)을 보내서, 3초 안에 ACK가 오면 기존 링크를 남기고 새 링크를 실패시킵니다. 그 사이 기존 링크로 상대의 다른 SEALED record가 와도 ACK로 칩니다. 상대가 먼저 넣어 둔 데이터(파일 조각) 뒤에서 ACK가 몇 초씩 기다릴 수 있고(기기에서 확인함), 앱이 다시 시작된 상대는 그 세션 키로 아무것도 봉인할 수 없기 때문입니다. ACK가 없으면 기존 링크를 버리고(C면 닫고, P면 쓰지 않음) 새 링크로 계속합니다.
  2. 둘 다 아직 핸드셰이크 중이면 low가 C인 링크를 남깁니다. 서로 동시에 자동 재연결한 경우입니다.
- 1의 확인이 필요한 이유: Galaxy 폰은 시스템 서비스가 두 폰 사이의 Bluetooth 연결을 계속 붙잡고 있어서, 상대 앱이 종료돼도 이쪽에는 연결이 끊겼다는 알림이 오지 않습니다. 그러면 죽은 세션이 맺어진 링크로 남아 있고, 다시 시작한 상대 앱의 새 링크를 계속 거절하게 됩니다(기기에서 확인함).
- 세션이 맺어진 링크로 상대에게서 60초 동안 아무것도 오지 않으면 `/ping`을 보내고, 10초 안에 답(위와 같이 ACK나 다른 SEALED record)이 없으면 그 링크를 버립니다. 1의 확인은 두 번째 링크가 생겨야만 일어나므로, 상대가 다시 연결해 오지 않으면(central을 끈 채 다시 시작) 죽은 링크가 이쪽의 재연결을 계속 막았기 때문입니다.
- 지는 링크는 언제나 아직 핸드셰이크 중이므로(두 번째 링크가 HELLO를 받은 시점에 정하므로), 세션이 맺어진 링크를 P가 말없이 버리는 일은 없습니다. P에서 핸드셰이크가 10초 안에 끝나지 않은 링크는 그 peer의 링크로 세지 않습니다. 그래야 C가 말없이 포기한 링크가 재연결을 막지 않습니다.
- 지는 링크의 P는 HELLO_p 대신 REJECT(ALREADY_CONNECTED)를 보내고, 지는 링크의 C는 링크를 닫습니다.
- ALREADY_CONNECTED로 끝난 C는 그 peer와 다른 링크가 있는 동안 재연결하지 않습니다. 남은 링크가 끊기면 다시 양쪽 모두 재연결 대상이 됩니다.
- Android는 두 역할에서 deviceId(MAC)가 같습니다. 그래서 이미 server 쪽으로 연결된 기기에는 처음부터 `connectGatt`를 하지 않습니다. 하지만 플랫폼이 섞이면 deviceId를 비교할 수 없으므로, 최종 판단은 peerId로 합니다.
- Android에서 지는 링크의 C가 GATT client 연결까지 끊으면, 그 폰에 연결을 붙잡는 앱이 없어져 몇 초 뒤 Bluetooth 연결 전체가 끊기고 남은 링크도 같이 끊깁니다(GATT server 연결은 붙잡는 것으로 치지 않음). 그래서 프로토콜 링크만 닫고 client 연결은 남은 링크가 끝날 때까지 쓰지 않은 채로 둡니다.
- 세션이 맺어진 시점이 양쪽에서 조금 엇갈리면, 드물게 두 링크가 모두 끊길 수 있습니다. 그때는 자동 재연결로 다시 하나가 맺어집니다.

## 10. 내장 기능

### `/ping`

- 링크가 살아 있는지 확인합니다(9절). payload는 비어 있고 `ACK_REQ`를 붙입니다. 받는 쪽 엔진이 대상에 넘기지 않고 바로 ACK `OK`를 보냅니다.
- 보내는 쪽은 어떤 status의 ACK든 살아 있다는 뜻으로 받습니다. 그래서 `/ping`을 모르는 구현이 `UNSUPPORTED`로 답해도 됩니다. CAPS에는 넣지 않습니다.

### `/clipboard`

상대 기기의 클립보드 텍스트를 가져옵니다.

- 요청: `ACK_REQ`를 붙인 DATA, payload는 `u8 op`입니다. v1에는 0(GET_TEXT)만 있고, 모르는 op에는 ACK `UNSUPPORTED`로 답합니다. ACK `OK`는 "요청을 받았다"는 뜻이고 텍스트는 아직 아닙니다.
- 답: 같은 path의 `REPLY` DATA, payload는 `u8 result`이고, `OK`일 때만 뒤에 UTF-8 텍스트가 붙습니다.

  | result | 이름 | 뜻 |
  |---|---|---|
  | 0 | OK | 텍스트가 뒤따름 |
  | 1 | EMPTY | 클립보드가 비어 있음 |
  | 2 | WAITING | 지금은 읽을 수 없어서 그 기기의 사용자에게 물었음. 답이 하나 더 옴 |
  | 3 | UNAVAILABLE | 지금은 읽을 수 없고 물을 수도 없음 |
  | 4 | DENIED | 그 기기에서 클립보드 공유를 꺼 두었거나, 사용자가 읽기를 허용하지 않음 |
  | 5 | TOO_LARGE | 텍스트가 60,000바이트를 넘음 |
  | 6 | NOT_TEXT | 텍스트가 아닌 내용(이미지 등) |

- 텍스트는 60,000바이트까지입니다. envelope와 SEALED를 더해도 `maxMessageSize`(65,536)에 들어갑니다.
- 운영체제 제한: Android 10+와 iOS는 앱이 화면에 보이고 포커스를 가졌을 때만 클립보드를 읽게 합니다.
  - Android: 앱에 포커스가 있으면 바로 읽어서 답합니다. 아니면 "눌러서 보내기" 알림을 띄우고 `WAITING`으로 답한 뒤, 사용자가 알림을 눌러 앱에 포커스가 오면 읽어서 다시 답합니다(60초 안에).
  - iOS: 앱이 활성 상태면 읽습니다. 다른 앱이 넣은 내용이면 iOS가 "붙여넣기 허용"을 묻습니다. 활성 상태가 아니면 요청한 기기 이름을 담은 로컬 알림을 띄우고 `WAITING`으로 답합니다. 알림이나 아이콘으로 앱을 열어 활성화하면 읽어서 다시 답합니다. 각 요청은 55초까지 기다리고, 만료되거나 알림을 띄울 수 없으면 `UNAVAILABLE`입니다. 만료·응답·공유 해제·페어링 해제 시 알림을 지웁니다. iOS가 앱을 일시 정지해 타이머 실행이 늦어져도 활성화 시 만료 여부를 다시 확인해 오래된 요청에는 클립보드를 보내지 않습니다.
- 요청한 쪽은 마지막 답을 60초까지 기다리고, `OK`면 받은 텍스트를 자기 클립보드에 넣습니다.
- 두 플랫폼 모두 CAPS에 `/clipboard`를 넣습니다. 앱 설정에서 공유를 꺼도 CAPS에는 남기고 `DENIED`로 답합니다. 그래야 요청한 쪽이 "지원하지 않음"과 "허용하지 않음"을 구분합니다.
- `REPLY`는 상대가 보낸 요청에 대한 답이므로, 보낼 때 상대 CAPS를 확인하지 않습니다(8절의 보내는 쪽 확인은 요청에만 적용).

### `/file`

연결된 기기에 파일 하나를 보냅니다. 받는 쪽 사용자가 승인해야 전송이 시작됩니다.

- 보내는 쪽의 요청은 모두 `ACK_REQ`를 붙인 DATA이고, payload는 `u8 op`로 시작합니다. 모르는 op에는 ACK `UNSUPPORTED`, 형식이 틀리면 `MALFORMED`로 답합니다.

  | op | 이름 | 뒤따르는 내용 |
  |---|---|---|
  | 0 | OFFER | `u64 size`, `u8 nameLen`, name(UTF-8, 1–255바이트), `u8 mimeLen`, mime(0–255바이트, 비면 모름) |
  | 1 | CHUNK | `u32 transferId`, `u64 offset`, 데이터(나머지 전부, 1바이트 이상) |
  | 2 | CANCEL | `u32 transferId` |

- **transferId**는 그 전송을 시작한 OFFER의 msgId입니다. 받는 쪽은 (보낸 peer, transferId)로 전송을 구분합니다.
- OFFER의 ACK `OK`는 "사용자에게 물었다"는 뜻입니다. 같은 peer에서 온 끝나지 않은 전송이 이미 4개면 `BUSY`입니다. OFFER의 필드 뒤에 붙은 바이트는 무시합니다(나중에 필드를 더할 자리).
- 받는 쪽의 답은 OFFER에 대한 `REPLY` DATA이고, payload는 `u8 result`입니다. 모르는 result는 실패로 봅니다.

  | result | 이름 | 뜻 |
  |---|---|---|
  | 0 | ACCEPTED | 사용자가 승인함. 조각을 보내도 됨 |
  | 1 | DECLINED | 사용자가 거절함 |
  | 2 | CANCELED | 받는 중에 사용자가 취소함 |
  | 3 | FAILED | 받지 못함(저장 공간 부족, 쓰기 오류, 순서가 틀린 조각, 조각이 끊김) |
  | 4 | TIMEOUT | 사용자가 120초 동안 답하지 않음 |

- **조각**: ACCEPTED를 받은 쪽은 파일을 앞에서부터 16 KiB(16,384바이트)씩 CHUNK로 보내고, ACK를 기다리는 조각을 최대 3개 둡니다. 9절의 peer당 4개 중 하나는 다른 메시지 몫입니다. 조각의 TTL은 60초이고, 가장 낮은 우선순위로 나갑니다(9절).
- 받는 쪽은 조각을 파일에 쓴 뒤에 ACK `OK`를 보냅니다.
  - offset부터 끝까지가 이미 받은 범위면(재전송) 쓰지 않고 `OK`입니다.
  - offset이 받은 끝과 다르거나 size를 넘으면 `MALFORMED`로 답하고 FAILED를 보냅니다.
  - 승인하지 않았거나 이미 끝난 전송의 조각에는 `DENIED`입니다. 보내는 쪽은 이것을 상대가 취소한 것으로 봅니다(CANCELED보다 먼저 올 수 있음).
- 마지막 조각의 ACK는 파일을 닫은 뒤에 보냅니다. 그래서 보내는 쪽은 모든 조각의 ACK `OK`로 끝난 것을 압니다. 무결성은 조각마다 SEALED(AES-GCM), offset 확인, 전체 크기로 확인하고 해시는 따로 두지 않습니다.
- **끊김**: 잠깐 끊기면 엔진이 TTL 안에서 같은 msgId로 다시 보내므로(9절) 전송이 이어집니다. 조각이 TTL 안에 확인되지 않으면 보내는 쪽이 실패로 끝내고 CANCEL을 보냅니다. 받는 쪽은 조각이 90초(조각 TTL보다 길게) 동안 오지 않으면 실패로 끝내고 FAILED를 보냅니다. 이어받기는 v1에 없습니다.
- **취소**: 보내는 쪽은 CANCEL로, 받는 쪽은 CANCELED로 알립니다. 승인 전의 OFFER를 받는 쪽이 취소하는 것은 거절(DECLINED)입니다.
- **시간 제한**: 받는 쪽 사용자는 120초 안에 답해야 합니다(지나면 TIMEOUT). 보내는 쪽은 답이 오가는 시간까지 130초를 기다리고, 그래도 없으면 실패로 끝내고 CANCEL을 보냅니다.
- **이름**: 보내는 쪽은 255바이트가 넘는 이름을 줄입니다. 마지막 `.`부터의 확장자가 16바이트 이하면 확장자는 남기고 그 앞을 글자 단위로 자릅니다. 받는 쪽은 저장하기 전에 `/ \ : * ? " < > |`와 제어 문자를 `_`로 바꾸고, 앞의 `.`와 공백, 뒤의 공백을 지웁니다(남는 것이 없으면 `file`). mime은 `type/subtype` 꼴(영숫자와 `!#$&^_.+-`)이 아니면 `application/octet-stream`으로 봅니다.
- **받은 파일**: 앱의 캐시 디렉터리(`received/`)에 저장하고, 사용자가 "저장"(Android 문서 선택기, iOS 파일 앱)이나 "앱으로 보내기"(공유 시트)로 내보냅니다. 하루가 지난 파일은 앱이 지웁니다.
- **알림**: 앱이 화면에 없을 때 OFFER가 오면 알림을 띄우고, 승인은 앱 화면에서 합니다. 받기가 끝났을 때 앱이 화면에 없어도 알림을 띄웁니다.
- 두 플랫폼 모두 CAPS에 `/file`을 넣습니다. 상대 CAPS에 없으면 보내지 않고 `NO_RECEIVER`로 끝납니다(상대 앱이 예전 버전).
- 속도(Galaxy Z Fold5 ↔ Jump3에서 잼): central이 보낼 때(write with response) 200 KB에 약 30초(약 6.5 KB/s), peripheral이 보낼 때(notification) 300 KB에 약 24초(약 12 KB/s)입니다. 1 MB면 1.5–2.5분쯤 걸립니다.

```
A → B  DATA  #20  /file  ACK_REQ     [00 | size 40000 | "사진.jpg" | "image/jpeg"]  OFFER
B → A  ACK   ref=#20 OK                                     B의 사용자에게 물음
B → A  DATA  #5   /file  REPLY(#20)  [00]                   ACCEPTED
A → B  DATA  #21  /file  ACK_REQ     [01 | 20 | 0     | 16,384바이트]
A → B  DATA  #22  /file  ACK_REQ     [01 | 20 | 16384 | 16,384바이트]
A → B  DATA  #23  /file  ACK_REQ     [01 | 20 | 32768 | 7,232바이트]
B → A  ACK   ref=#21, #22, #23 OK                           #23의 ACK는 파일을 닫은 뒤
```

### `/debug/chat` (없앰)

- 채팅 UI와 함께 없앴습니다. 텍스트를 주고받는 시험은 AIDL 테스트 앱(`test_app/`)이 합니다.

### `/control/media`

요청 payload는 `u8 op`입니다.

| op | 동작 | Android 키 코드 |
|---|---|---|
| 0 | GET_STATE | – |
| 1 | PLAY | `KEYCODE_MEDIA_PLAY` |
| 2 | PAUSE | `KEYCODE_MEDIA_PAUSE` |
| 3 | PLAY_PAUSE | `KEYCODE_MEDIA_PLAY_PAUSE` |
| 4 | STOP | `KEYCODE_MEDIA_STOP` |
| 5 | NEXT | `KEYCODE_MEDIA_NEXT` |
| 6 | PREVIOUS | `KEYCODE_MEDIA_PREVIOUS` |

응답은 같은 path의 `REPLY` DATA이고, payload는 `u8 result`(0 OK, 1 FAILED, 2 UNSUPPORTED_OP), `u8 state`(0 모름, 1 재생 중, 2 재생 중 아님)입니다.

```
A → B  DATA  #41  /control/media  ACK_REQ     [01]     PLAY
B → A  ACK   ref=#41 OK
B → A  DATA  #7   /control/media  REPLY(#41)  [00 01]  성공, 재생 중
```

- Android: `AudioManager.dispatchMediaKeyEvent`로 키를 보냅니다(DOWN, UP). 지금 활성인 미디어 세션이 받고, 별도 권한은 필요 없습니다. 상태는 `isMusicActive()`로 읽습니다. 키를 보낸 직후에는 상태가 아직 바뀌지 않았을 수 있어서, 600 ms 기다렸다가 답합니다(15절). 활성 세션이 없으면 키가 아무것도 바꾸지 못할 수 있고, 그때 답은 OK와 "재생 중 아님"입니다.
- 보내는 쪽은 상대의 CAPS에 이 path가 없으면 보내지 않습니다(iPhone, 이전 버전 앱). 답을 10초(TTL) 기다립니다.
- iOS: 다른 앱의 재생을 제어할 수 없어서 CAPS에 넣지 않습니다. 조작하는 쪽 역할만 합니다.
- 허용 범위: peer 승인(6.3)을 받은 상대만 조작할 수 있습니다.

### `/tcp`

두 폰이 같은 Wi-Fi에 있으면 세션의 frame을 GATT 대신 TCP 연결로 보냅니다. 핸드셰이크와 세션은 Bluetooth에 그대로 두고, TCP는 그 세션의 record를 나르기만 합니다. GATT 링크가 끊기면 세션과 함께 TCP도 끝납니다. Android만 CAPS에 넣습니다(iOS는 아직 없음).

- 속도: Galaxy Z Fold5 → Galaxy Jump3, 같은 공유기에서 5 MB 파일이 3.1초(약 1.6 MB/s)였습니다. 같은 두 폰의 GATT로는 초당 4–30 KB입니다.

요청 payload는 `u8 op`로 시작하고, `ACK_REQ`를 붙입니다.

| op | 이름 | 보내는 쪽 | 나머지 |
|---|---|---|---|
| 0 | WIFI | 양쪽 | `u8 on`: Wi-Fi에 연결돼 있고 IPv4 주소가 있으면 1 |
| 1 | OFFER | C | `u16 port`, `token[16]`, `u8 count`, 주소마다 `u8 len`(4 또는 16)과 주소 |

OFFER의 답은 P가 연결하지 못했을 때만 보내는 `REPLY` DATA이고, payload는 `u8 result`(1 FAILED, 2 NO_WIFI)입니다. 성공은 C가 연결을 받아서 압니다.

```
C ⇄ P  WIFI on                      세션이 맺어질 때, 그리고 Wi-Fi가 바뀔 때마다
C      임의 포트로 listen            둘 다 Wi-Fi에 있으면
C → P  OFFER  192.168.1.193:41441, token
P → C  TCP 연결, opening(token)      P의 Wi-Fi 네트워크로
C → P  0x01                         token이 맞으면. listen은 닫음
C ⇄ P  /ping을 Bluetooth로 보내고 ACK를 받으면 새 record부터 TCP로 (아래)
```

순서
1. 세션이 맺어지면 양쪽이 WIFI를 보내고, Wi-Fi 상태(네트워크나 주소)가 바뀔 때마다 다시 보냅니다. 전달되지 않으면 5초 뒤에 다시 보냅니다. 상대 CAPS에 `/tcp`가 없으면 `NO_RECEIVER`로 끝나고, 그 세션에서는 더 하지 않습니다.
2. C는 자기와 상대가 모두 Wi-Fi에 있으면 자기 Wi-Fi 주소의 임의 포트(0번으로 bind)로 listen하고 OFFER를 보냅니다. token은 OFFER마다 새로 만든 16바이트 난수입니다. SEALED로만 오가므로 승인한 peer만 압니다.
3. P는 Wi-Fi 네트워크를 지정해서 연결합니다(기본 네트워크가 모바일 데이터일 수 있음). 주소마다 3초를 기다립니다. C는 opening의 token이 맞으면 `0x01`로 답하고 listen을 닫습니다. 맞지 않는 연결은 닫고 계속 기다립니다. 10초 안에 연결이 없으면 그 OFFER는 실패입니다.
4. 실패하면(P의 REPLY, 연결 없음, OFFER가 전달되지 않음) C는 2초, 10초, 30초, 1분, 2분, 5분 뒤에 다시 시도하고, 그 뒤로는 어느 쪽이든 Wi-Fi가 바뀔 때까지 기다립니다. 연결되면 이 횟수는 처음으로 돌아갑니다.
5. WIFI를 받으면 그 peer와의 TCP는 닫습니다. off면 상대가 Wi-Fi를 떠난 것이고, on이 다시 오면 주소가 바뀌었을 수 있기 때문입니다. on이면 C가 다시 OFFER를 보냅니다.

TCP stream
- opening(P → C): `"RBCT"`, `u8 version`(1), `token[16]`. 답(C → P): `u8 0x01`.
- 그 뒤로는 양쪽이 `u32 length`와 frame(4절)을 보냅니다. length 0은 keepalive입니다. 2초 동안 보낼 것이 없으면 keepalive를 보내고, 6초 동안 아무것도 받지 못하면 연결이 끊긴 것으로 봅니다. 상대가 Wi-Fi 범위를 벗어나면 TCP는 오류 없이 멈추기 때문입니다.
- frame 하나에는 record 하나가 통째로 들어갑니다(4절). length는 `MAX_MESSAGE_SIZE` + 5를 넘지 않습니다.

TCP로 바꾸기
- 연결되면 엔진은 새로 시작하는 record부터 TCP로 보냅니다. Bluetooth로 보내던 record는 Bluetooth로 끝냅니다.
- 다만 곧바로 바꾸지 않습니다. Android peripheral은 notification을 stack 대기열에 넣으면 보냈다고 알려 주므로, 대기열에 남은 record보다 TCP로 보낸 record가 먼저 도착할 수 있습니다. 파일을 보내는 중에 바꾸자 다음 조각이 앞 조각보다 먼저 도착해서 받는 쪽이 MALFORMED로 실패했습니다(기기에서 확인함). 그래서 Bluetooth로 보내던 record가 끝나면 Bluetooth로 `/ping`을 하나 보내고, 그 ACK가 오면 TCP로 바꿉니다. ACK는 상대가 그때까지 Bluetooth로 보낸 것을 모두 받았다는 뜻입니다.
- 그동안 새 record는 기다리고, 순서와 상관없는 ACK와 `/ping`만 갑니다. Bluetooth로 보냈어도 같은 대기열 뒤에서 기다렸을 것이므로 더 늦어지지는 않습니다. 보통은 0.1–0.2초, 파일 조각이 대기열에 있으면 1–2초 걸렸습니다. 15초 안에 ACK가 없으면 그냥 바꿉니다.
- TCP로 받은 record는 SEALED만 처리하고 핸드셰이크 record는 버립니다. 같은 Wi-Fi의 누구든 연결해서 HELLO를 보낼 수 있기 때문입니다(token을 모르면 opening에서 끊기지만, 한 번 더 막음).

Bluetooth로 돌아오기
- 연결이 끊기거나(읽기·쓰기 오류, keepalive 시간 초과), 어느 쪽이든 Wi-Fi를 떠나거나, 세션이 끝나면 TCP를 닫습니다.
- 아직 쓰지 않은 record는 같은 바이트로 Bluetooth로 보냅니다. TCP가 실제로 전달했다면 상대의 재전송 윈도우가 두 번째를 버립니다(같은 counter).
- 쓴 뒤 ACK를 받지 못한 메시지는 다시 보냅니다. 상대의 중복 제거(9절)가 두 번 전달되지 않게 합니다. TCP가 삼킨 ACK는 상대가 자기 메시지를 다시 보낼 때 다시 옵니다. 기다리던 `/ping`도 다시 보내고(그렇지 않으면 링크가 죽은 것으로 판단함), CAPS도 다시 보냅니다.
- 파일 전송은 끊기지 않습니다. Fold5에서 5 MB를 보내는 중에 Wi-Fi를 끄면 Bluetooth로 이어 보냈고, Wi-Fi가 다시 연결되자 TCP로 바꿔서 끝냈습니다(체크섬 일치, 양쪽 역할 모두).

Galaxy에서 본 것
- Wi-Fi를 끄거나 켜면 Galaxy의 GATT 데이터베이스가 바뀌어서(시스템 서비스가 자기 GATT 서비스를 등록하거나 지움) 상대 central에 Service Changed가 옵니다. central은 이때 핸드셰이크를 다시 하므로(상대 앱이 GATT server를 다시 등록한 경우를 위한 것) 세션이 다시 맺어집니다. 메시지는 다음 세션으로 다시 보내므로 파일 전송은 이어지지만, Wi-Fi가 바뀔 때마다 세션이 한 번씩 다시 맺어집니다(15절).

## 11. AIDL

- 별도의 bound service를 export합니다(이름 미정, action `com.rouddy.bluetooth_communicator.action.BIND`). 지금의 `BluetoothBackgroundService`는 `exported=false`이고 `onBind`가 null을 돌려줍니다.
- 권한은 걸지 않습니다. 어떤 앱이든 쓸 수 있게 하기 위해서이고, 커스텀 권한은 클라이언트 앱이 이 앱보다 먼저 설치되면 부여되지 않는 문제도 있습니다.
- **호출자 확인**: `Binder.getCallingUid()`를 씁니다. 클라이언트가 넘긴 패키지명이 그 UID의 것인지 `getPackagesForUid`로 확인합니다. 인증서 해시는 `getPackageInfo(pkg, GET_SIGNING_CERTIFICATES).signingInfo.apkContentsSigners`의 SHA-256입니다. 서명자가 여럿이면 각 해시를 정렬해 이어 붙인 것의 SHA-256을 씁니다.

```aidl
interface IBleCommunicator {
    int getApiVersion() = 0;
    List<PeerInfo> getPeers() = 1;
    // replyTo가 0이면 일반 메시지. 반환값은 이 메시지의 msgId(API v2)
    long send(String peerId, String path, in byte[] data, long replyTo,
              long ttlMillis, IBleSendCallback callback) = 2;
    void registerListener(IBleListener listener) = 3;
    void unregisterListener(IBleListener listener) = 4;
    List<PeerInfo> getPeerStates() = 5; // API v3: 앱 가용성 확인용 전체 기기 목록
}

oneway interface IBleListener {
    void onMessage(String peerId, String path, in byte[] data, long msgId, long replyTo) = 0;
    void onPeersChanged() = 1;
}

oneway interface IBleSendCallback {
    void onResult(long requestId, int status) = 0;   // 9절의 결과 코드
}

parcelable PeerInfo {
    String peerId; String name; boolean connected;
    int appState; boolean appStateCurrent; // API v3, 끝에 추가
}
```

- `send()`는 메시지의 msgId를 돌려줍니다(API v2. v1은 로컬 요청 id였음). msgId는 바인더 스레드에서 바로 정하므로, 앱은 상대의 답장(`replyTo`가 그 msgId인 메시지)보다 먼저 받습니다. 그래서 요청과 답장을 짝지을 수 있습니다. 곧바로 실패하는 요청(`DENIED` 등)도 id를 받고, `onResult`는 언제나 한 번 옵니다.
- `getPeers()`는 마지막 CAPS에 호출자와 같은 앱 식별자가 있는 peer만 돌려줍니다. 이 앱 목록은 연결 끊김과 Communicator 재시작 후에도 보존합니다.
- API v3의 `getPeerStates()`는 페어링 기기 전체를 돌려주며, `appState`는 호출자에 대한 `APP_UNKNOWN`(0), `APP_AVAILABLE`(1), `APP_UNAVAILABLE`(2)입니다. `appStateCurrent`는 현재 연결의 CAPS로 확인한 값인지 나타냅니다. 재연결 시 이전 CAPS를 지우고 새 CAPS까지 요청 전송을 기다립니다. 새 CAPS가 없는 동안 이전 가용성은 캐시에서 표시하되 `appStateCurrent=false`이므로 연결 끊김을 삭제로 오인하지 않습니다.
- 연결 중 앱 삭제는 CAPS 갱신으로, 오프라인에서의 삭제는 다음 연결의 CAPS로 확인합니다. `onPeersChanged()` 후 성공한 `getPeerStates()` 결과를 `BlePeerTracker.update()`에 넘기면 목록을 갱신하고, 선택한 앱이 없어졌을 때 알림 후 목록으로 복귀할 수 있습니다. CAPS 부재는 삭제 외에도 수신 중지·서명 변경일 수 있으므로 삭제를 단정하지 않습니다. 이 UI 처리는 각 클라이언트 앱이 구현합니다([ble_api/README.md](../ble_api/README.md)).
- 앱은 자기 패키지의 path만 받으므로, listener에는 path 필터가 없습니다.
- **수신 경로**: 등록된 listener가 있으면 `onMessage`로 넘기고 ACK `OK`를 보냅니다. listener가 없으면, 클라이언트 앱이 action `com.rouddy.bluetooth_communicator.action.RECEIVE`로 선언한 service(`IBleListener`를 돌려줌)에 bind해서 넘깁니다(Wear OS의 `WearableListenerService` 방식). 둘 다 없으면 `NO_RECEIVER`입니다.
- Android 11+ 패키지 가시성 때문에 이 앱의 manifest에 그 action의 `<queries>`가 필요합니다.
- CAPS의 앱 목록은 listener가 등록된 앱과 RECEIVE service를 선언한 앱입니다. 등록·해제와 `PACKAGE_ADDED`/`PACKAGE_REMOVED` 때 갱신합니다.
- **등록된 앱 목록**: listener를 등록했거나 RECEIVE service를 선언한 앱을 (패키지명, 인증서 해시, 이름, 등록·마지막 사용 시각)으로 저장해 두고 설정 화면에 보여 줍니다. 같은 패키지명이라도 인증서가 다르면 새로 등록한 것으로 봅니다. 앱을 삭제하면 목록에서 지웁니다: 프로세스가 떠 있을 때는 동적 receiver(`PACKAGE_REMOVED`, 업데이트 제외), 떠 있지 않을 때는 manifest receiver(`PACKAGE_FULLY_REMOVED`, Android 8 이후에도 manifest로 받을 수 있는 예외 broadcast), 둘 다 놓친 것은 시작할 때 설치 여부를 확인해서 지웁니다. Android 11 패키지 가시성 때문에 RECEIVE service가 없는 앱은 부팅 후 한 번 bind하기 전에는 보이지 않으므로, 재부팅 뒤에는 목록에서 빠졌다가 다음 listener 등록 때 다시 들어옵니다.
- 데이터 크기는 상대 `maxMessageSize`에서 헤더 크기를 뺀 값까지입니다(64KiB 수준이라 Binder 한도와는 상관없음).
- 앱 개발자에게 알릴 것: 드물게 같은 메시지가 두 번 올 수 있으니 (peerId, msgId)로 거릅니다. `EXPIRED_UNCONFIRMED`는 상대가 받았을 수도 있다는 뜻입니다.

### 배포와 호환성 (ble-api)

- AIDL 파일은 `ble_api/`의 라이브러리(`com.rouddy.bluetooth_communicator:ble-api`, GitHub Packages)로 배포합니다. 앱은 파일을 복사하지 않고 이 라이브러리를 씁니다. Communicator도 같은 소스로 빌드합니다.
- **인터페이스 규칙**: 메서드는 transaction id(`= n`)를 명시하고 바꾸지 않습니다. 특히 `getApiVersion()`은 항상 0입니다. 새 메서드와 parcelable 필드는 끝에만 추가합니다. 인터페이스가 바뀌면 `API_VERSION`을 올립니다.
- **해시와 동결**: 빌드가 AIDL 파일들의 SHA-256(경로순, 주석과 서식 제외)을 계산합니다. 배포한 버전의 해시는 `ble_api/frozen-api.properties`에 남깁니다. 동결된 버전의 AIDL이 바뀌면 모든 빌드가 실패하고, release 빌드는 동결되지 않은 버전도 거부합니다.
- **meta-data**: 라이브러리의 manifest가 `com.rouddy.bluetooth_communicator.api.VERSION`(=`API_VERSION`), `.MIN_COMPATIBLE_VERSION`(이 버전이 아직 함께 동작하는 가장 오래된 버전), `.HASH`를 사용하는 앱과 Communicator의 manifest에 넣습니다. 서로 bind하지 않고 PackageManager로 읽으므로, AIDL이 어긋난 상태에서도 확인할 수 있습니다.
- **판정**(`BleApi`, `BleCompatibility`): 버전이 같으면 해시가 같아야 합니다(다르면 `AIDL_MISMATCH`). 버전이 다르면 더 새로운 쪽의 `MIN_COMPATIBLE_VERSION` 이상이어야 합니다. Communicator가 모자라면 `COMMUNICATOR_UPDATE_REQUIRED`, 앱이 모자라면 `LIBRARY_UPDATE_REQUIRED`입니다. meta-data가 없는 쪽은 ble-api 이전 빌드(또는 AIDL 복사본)로 보고 업데이트가 필요하다고 판정합니다. 상대가 없으면 `NOT_INSTALLED`입니다.
- 앱은 bind하기 전(그리고 `onBindingDied` 뒤) `BleApi.checkCommunicator`로, Communicator는 `apps` 이벤트를 만들 때 `BleApi.checkApp`으로 확인합니다. 결과는 예외가 아니라 값이고, bind를 막을지는 앱이 정합니다.

## 12. 플랫폼 채널 변경

구현한 계약은 `CLAUDE.md`의 Platform channel contract에 있습니다. 요약하면 이렇습니다.

- `sendMessage`, `message`, `messageSent`, `messageFailed`는 채팅 UI와 함께 없앴습니다.
- `connected{deviceId, peerId, name}`: 세션이 맺어졌을 때 보냅니다.
- `connectDevice{pair: true}`: OS 페어링을 허용하는 것에 더해, 그 링크에서 PAIR_REQUEST를 보내도 된다는 뜻입니다(6.3).
- 새 이벤트: `peers{peers}`(앱 페어링한 peer 전체 목록, 네이티브가 관리), `pairingRequest{deviceId, peerId, name, code, repair}`(양쪽 모두), `pairingResult{deviceId, peerId, result}`, `peerRejected{deviceId, reason, byPeer}`(REJECT reason, 6.5), `peerUnpaired{deviceId}`
- 새 메서드: `respondPairing{deviceId, accept}`, `removeDevice{deviceId}`(지금의 `disconnectDevice`를 대신하고, UNPAIR를 보내고 K를 지움)
- `setDeviceName{name}`(iOS): 기본값은 `UIDevice.current.name`("iPhone")
- 파일 전송(10절의 `/file`): 메서드 `sendFile`, `respondFile`, `cancelFile`, `dismissFile`, `exportFile`, 이벤트 `fileTransfer`
- 미디어 조작(10절의 `/control/media`): 메서드 `controlMedia{deviceId, op}`(op는 `getState`, `play`, `pause`, `playPause`, `stop`, `next`, `previous`), 이벤트 `mediaControl{deviceId, op, result, state?, status?}`

## 13. 보안 범위

막는 것
- 같은 BLE 링크를 공유하는 다른 앱(상대 폰이나 이 폰)이 메시지를 엿보거나, 끼워 넣거나, 다시 보내는 것
- 다른 앱이 이 앱인 척하는 것(K가 없음)
- 앱 페어링 중 중간자 공격(확인 코드와 커밋)
- 서명이 다른, 같은 패키지명의 앱이 데이터를 받는 것

막지 못하는 것
- 루팅 등으로 앱 저장소나 Keystore가 노출된 폰
- 사용자가 코드를 비교하지 않고 승인하는 것
- 크기와 시간을 이용한 트래픽 분석. 평문 HELLO의 이름과 peerId 노출(BLE 광고 이름은 원래 공개됨)
- `/tcp`: 같은 Wi-Fi에 있는 사람은 TCP로 오가는 크기와 시간을 보고, 연결을 막거나 끊을 수 있습니다(그러면 Bluetooth로 돌아감). 내용은 SEALED라 보거나 바꿀 수 없고, token을 모르면 연결을 열 수 없습니다
- 서비스 거부
  - 인증되지 않은 REJECT
  - 같은 링크를 쓰는 다른 앱이 끼워 넣은 쓰레기 데이터나 HELLO. 세션이 끊기거나 다시 시작됩니다
  - 위조한 PAIR_REQUEST. P 쪽에 승인 화면이 반복해서 뜰 수 있습니다. 문제가 되면 거절 직후 잠시 같은 peer의 요청을 무시하는 정도로 충분합니다
- 승인한 peer의 앱이 악의적인 경우. 같은 앱끼리만 통신하므로 피해 범위는 그 앱으로 한정됩니다

## 14. 구현 순서

단계마다 기기에서 확인할 수 있게 나눕니다.

1. ✅ (Android) **코덱과 암호 함수**: Frame 분할·재조립, record와 envelope 인코딩, TLV, HMAC/HKDF/AES-GCM/ECDH 래퍼를 BLE 코드와 분리된 순수 클래스로 만듭니다(`android/.../protocol/`). Kotlin은 JVM 테스트(RFC 4231/5869 벡터 포함)로 검증합니다. Swift는 `RunnerTests`로 검증하고, 두 구현이 같은 테스트 벡터 파일(예: `test_vectors/protocol_v1.json`)을 쓰게 합니다(iOS를 구현할 때).
2. ✅ (Android) **Frame + HELLO + peer당 링크 하나**. 채팅은 옮기지 않고 없앴습니다.
3. ✅ (Android) **앱 페어링 + AUTH**: PAIR_REQUEST, 승인 화면, 확인 코드, 키 저장(Keystore), REJECT 처리
4. ✅ (Android) **SEALED**
5. ✅ (Android) **ACK, 중복 제거, 재전송, TTL, 흐름 제어**
6. ✅ **CAPS** + `/control/media`: Android는 조작당하는 쪽과 조작하는 쪽, iOS는 조작하는 쪽만 합니다.
7. ✅ (Android) **AIDL 서비스**와 테스트 앱(`test_app/`)

2–5단계는 따로 나누지 않고 함께 구현했습니다. 상태 기계(`ProtocolEngine`)는 BLE와 분리돼 있어서, 두 엔진을 메모리 안의 네트워크로 이은 JVM 테스트로 대부분의 흐름을 기기 없이 확인합니다.

호환성: 지금 빌드와는 호환되지 않으므로, 2단계에서 message characteristic UUID를 바꾸는 것을 권합니다. 그러면 예전 빌드와 새 빌드가 섞여 있을 때 엉뚱한 데이터를 해석하는 대신 그냥 연결되지 않습니다.

## 15. 미정 / 구현하면서 확인할 것

- ~~미디어 키를 보낸 뒤 `isMusicActive()`에 반영되기까지 걸리는 시간~~ Fold5의 VLC에서는 600 ms 뒤에 읽으면 바뀐 상태가 나왔습니다. 그래서 키를 누른 뒤 600 ms 기다렸다가 답합니다(GET_STATE는 바로 답함)
- ~~iOS에서 같은 기기가 central일 때와 peripheral일 때 identifier가 같은지~~ 같습니다(S23을 `CBPeripheral`로 볼 때와 `CBCentral`로 볼 때 같은 UUID). 그래서 iOS에서도 deviceId로 두 번째 연결을 미리 막을 수 있습니다(9절). 아직 하지 않았고, peerId로 정합니다
- iOS 승인 화면: 지금은 포그라운드일 때만 가능합니다. 알림 흐름이 생기면 백그라운드에서도 받을 수 있습니다
- 서명 키 교체(APK Signature Scheme v3 rotation): v1은 현재 서명자만 비교합니다. 한쪽만 업데이트되면 두 폰의 해시가 달라져 `DENIED`가 됩니다
- ~~Keystore HMAC 키 가져오기(`KeyProtection`)가 대상 기기(Samsung 등)에서 문제 없는지~~ Galaxy Z Fold5, S23(Android 17)에서 문제 없음. 실패하면 앱 prefs에 저장하고 로그를 남깁니다
- 시간 제한, 윈도우, 대기열 크기 같은 숫자: 기기에서 측정한 뒤 조정합니다
- `/file`: 조각 크기와 ACK를 기다리는 조각 수(16 KiB × 3)를 바꾸면 빨라지는지. 지금 값으로 잰 속도는 10절에 있습니다. central 쪽이 느린 것은 조각마다 write 응답을 기다리기 때문으로 보입니다
- `/tcp`: Wi-Fi가 바뀔 때마다 Galaxy의 Service Changed로 세션이 다시 맺어짐(10절). Service Changed 뒤에 우리 서비스와 characteristic이 그대로면 핸드셰이크를 다시 하지 않아도 되는지
- `/tcp`: GATT 링크가 끊겨도(Bluetooth 범위를 벗어나도) Wi-Fi로 세션을 이어 갈지. 지금은 세션이 GATT 링크에 묶여 있음
- `/tcp`를 iOS에도 둘지(Network framework). 지금 iOS는 CAPS에 넣지 않아서 Android가 제안하지 않음
- store-and-forward가 필요한지
- peer별로 "원격 조작"과 "앱 간 통신"을 따로 허용하는 토글이 필요한지
