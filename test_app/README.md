# BLE Test App

BLE Communicator의 AIDL 서비스(docs/protocol.md 11절)를 써서, 페어링된 상대 폰에 설치된 **같은 앱**과 텍스트를 주고받는 테스트 앱입니다.

## 빌드와 설치

```bash
cd test_app
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

- `local.properties`에 `sdk.dir`이 필요합니다(Android Studio로 열면 만들어집니다).
- AIDL은 `ble_api/`를 `:ble-api` 프로젝트로 포함해서 빌드합니다. 다른 앱은 GitHub Packages에 배포된 `com.rouddy.bluetooth_communicator:ble-api`를 씁니다([ble_api/README.md](../ble_api/README.md)).
- bind하기 전에 `BleApi.checkCommunicator`로 호환성을 확인하고, 호환되지 않으면 상태 줄 아래에 무엇을 업데이트해야 하는지 표시합니다(로그 `Communicator: …`).
- 상대 앱의 인증서 해시가 같아야 하므로, 두 폰에 같은 키(같은 컴퓨터의 debug 키 등)로 빌드한 APK를 설치합니다.

## 사용법

1. 두 폰에 BLE Communicator와 이 앱을 설치합니다.
2. BLE Communicator에서 상대 기기와 연결(앱 페어링)합니다.
3. 이 앱을 열면 같은 앱과 서명을 가진 상대 기기가 목록에 나옵니다. A-B와 A-C가 연결되어 있으면 A의 목록에 B, C가 각각 표시됩니다.
4. 기기를 누르면 그 기기와의 메시지 화면이 열립니다. 메시지 내역은 기기별로 구분되고, `기기 목록으로` 또는 시스템 뒤로 가기로 목록에 돌아갑니다.

- Communicator API v3 이상이 필요합니다. 이전 버전이면 업데이트 안내를 표시합니다.
- 연결이 끊기면 대화 화면을 유지하면서 재연결 대기 상태를 표시하고 전송을 막습니다. 재연결 시 새 CAPS를 확인한 후 전송을 다시 허용합니다.
- 상대 앱이 삭제되거나 수신할 수 없다고 확인되면 해당 기기가 목록에서 빠집니다. 그 기기의 대화 화면이 열려 있으면 알림을 표시하고 목록으로 돌아갑니다. 다른 기기와의 대화는 유지됩니다.
- 오프라인에서 삭제한 경우에는 다시 연결해 새 CAPS를 받은 뒤 같은 처리를 합니다. 단순 연결 끊김을 앱 삭제로 표시하지 않습니다.

- 보낸 메시지에는 결과(`전달됨`, `받을 앱 없음`, `보내지 못함(시간 초과)` 등)가 표시됩니다.
- 앱이 열려 있으면 등록한 listener로, 닫혀 있으면 `ReceiveService`로 받습니다. 닫혀 있는 동안 받은 메시지는 앱을 열면 보입니다.
- AIDL API v2부터 `send()`는 메시지의 msgId를 돌려주고, 상대가 그 메시지에 답장하면 `onMessage`의 `replyTo`가 그 값입니다. 로그의 `request`가 그 msgId입니다.
- 이 앱을 설치하면 BLE Communicator 설정 화면의 **연동된 앱**에 나오고, 삭제하면 목록에서 빠집니다.
- 스크립트용: `adb shell "am start -n com.rouddy.bluetooth_communicator.testapp/.MainActivity --es text '보낼 내용'"`은 연결된 첫 기기로 보냅니다. 결과는 `adb logcat -s TestApp`에 남습니다.
- 특정 기기를 지정하려면 `--es peerId '<상대 peerId>'`도 넘깁니다. 지정한 기기가 준비될 때까지 기다리며 다른 기기로 보내지 않습니다.
- 기존 버전의 발신 내역에는 peerId가 없어 새 기기별 대화에 섞어 표시하지 않습니다. 수신 내역은 기존 id의 peerId를 이용해 계속 표시합니다.
