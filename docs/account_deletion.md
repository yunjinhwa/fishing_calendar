# 회원 탈퇴 처리 정책

현재 앱은 별도 백엔드나 Cloud Functions 없이 Firebase 클라이언트 SDK로 회원 탈퇴를 처리한다. 이 문서는 첨부 API 명세의 `WITHDRAWN` 논리 삭제 모델과 구분되는 현재 프로토타입 정책을 기록한다.

## 화면 경로

앱을 설치하지 않은 사용자는 웹 양식에서 계정 삭제를 요청할 수 있다. 접수 문서와 실제 탈퇴 처리는 [웹 계정 삭제 요청](web_account_deletion_request.md)을 참고한다.

일반 회원은 `내 정보 → 프로필 설정 → 하단 회원 탈퇴`에서 시작한다. 내 정보 하단의 직접 탈퇴 버튼은 프로필 설정으로 옮겼으며 로그아웃은 기존 내 정보 화면에서 제공한다.

현재 비밀번호와 `탈퇴` 확인 문구를 입력하는 확인창, 구버전 계정의 사전 비밀번호 설정은 [공통 계정 다이얼로그](../lib/presentation/auth/account_management_dialogs.dart)를 사용한다. 확인을 취소하면 프로필 설정으로 돌아오며, 탈퇴 완료 후에는 로그인 선택 화면으로 이동한다. 이동 버튼과 확인창을 재배치한 것으로 기존 [AccountDeletionService](../lib/data/services/account_deletion_service.dart)·서버 삭제·로컬 정리 동작은 바꾸지 않는다.

- 이 기기에서 시작한 탈퇴가 중단되면 내 정보에서 프로필 설정을 열 수 있다. 프로필 화면은 닉네임 편집 대신 중단 경고와 `회원 탈퇴 계속하기`를 제공한다.
- 다른 기기에서 이미 탈퇴한 계정은 내 정보의 `해당 계정은 탈퇴되었습니다` 안내와 로그아웃만 제공한다. 해당 기기에서 탈퇴를 다시 시작하거나 계속하기를 요청하지 않는다.

## 처리 순서

1. 사용자가 현재 비밀번호와 `탈퇴` 확인 문구를 입력한다.
2. Firebase Authentication으로 비밀번호를 재확인한다. 재확인 실패 시 어떤 데이터도 변경하지 않는다.
3. `account_deletion_requests/{uid}`에 불변 삭제 표식을 만든다. Firestore 규칙과 실행 중인 앱의 실시간 구독이 이 표식을 감지해 모든 기기의 일반 기록 생성·수정·동기화를 차단한다. 다른 기기는 비밀번호를 다시 요구하지 않고 해당 UID의 SQLite 기록, Outbox, 동기화 상태, 충돌 데이터, 사진과 계정 캐시를 자동 정리한다.
4. `users/{uid}/records`, `users/{uid}/sync_receipts`, `plan_entitlements/{uid}`를 삭제한다.
5. 재시작 복구용 로컬 cleanup 표식을 저장하고 해당 계정의 로컬 로그인 정보와 세션을 먼저 제거한다. 이어서 SQLite 기록, Outbox, 동기화 상태, 충돌 데이터와 계정 전용 사진 디렉터리를 삭제한다.
6. `user_profiles/{uid}`와 연결된 `nickname_claims`를 함께 삭제한다.
7. Firebase Authentication 계정을 삭제한다.

삭제는 각 단계가 여러 번 실행되어도 같은 결과가 되도록 구성한다. 앱이 중간에 종료되면 로컬 cleanup 표식으로 기기 데이터 정리를 재개한다. 정리 중 오류가 발생해도 앱 시작은 계속하고 표식을 보존해 다음 실행에서 다시 시도한다. 서버 삭제 표식이 있는 계정이 다시 로그인하면 일반 회원 기능을 열지 않고 회원 탈퇴 재개 상태로 진입한다.

기존 세션을 오프라인으로 복원할 때 삭제 표식을 서버에서 확인할 수 없으면 검증된 로컬 계정·요금제 캐시로 먼저 연다. 이때도 실시간 구독은 유지하므로 네트워크가 복구되어 표식이 확인되는 즉시 기능을 잠그고 로컬 정리를 시작한다.

## 보존되는 최소 데이터

탈퇴가 시작되면 `account_deletion_requests/{uid}`에 UID, 스키마 버전, `REQUESTED` 상태, 요청 시각을 기록한다. 운영자가 삭제를 확인하면 문서를 스키마 버전 `2`, `COMPLETED` 상태, 확인 시각(`completedAt`)만 담은 표식으로 교체한다. UID는 문서 ID에만 남긴다.

이 표식은 이미 발급된 인증 토큰으로 기록·프로필이 다시 만들어지는 것을 막는다. 클라이언트는 표식의 상태를 바꾸거나 삭제할 수 없다. 프로필의 가입 정책 확인 이력은 프로필과 함께 삭제한다.

## 관리자 완료 확인과 파기

Firestore 콘솔에서 `account_deletion_requests`의 `REQUESTED` 문서를 확인한다. 앱에서 탈퇴했거나 운영자가 [웹 삭제 요청](web_account_deletion_request.md)을 처리한 UID에 대해 아래 절차를 진행한다. 도구는 Firebase Authentication 계정과 Firestore의 사용자 상위 문서·기록·동기화 영수증·권한·프로필·닉네임 예약이 모두 사라졌는지 확인한다. 앱에서 진행한 탈퇴가 중단된 경우에는 해당 UID의 처리를 완료한 뒤 다시 확인한다.

웹 요청의 재접수를 막는 최신 Firestore 규칙을 먼저 적용한다. 운영 권한으로 로그인한 Google Cloud CLI 환경에서 Node.js 20 이상으로 실행한다. Auth 계정 조회와 Firestore 문서 조회·수정·삭제 권한이 필요하다. 아래 예시는 Google Cloud Shell 기준이다.

```bash
read -r -p 'Firebase Authentication UID: ' ACCOUNT_UID
export GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)"
node tool/account_deletion_retention.mjs verify --project fishingbuild --uid "$ACCOUNT_UID"
node tool/account_deletion_retention.mjs verify --project fishingbuild --uid "$ACCOUNT_UID" --apply
```

`--apply` 없이 실행하면 서버 문서를 바꾸지 않는다. 적용하면 Firestore 서버 시각에 맞춰 최소 표식으로 바꾸고 웹 접수 문서가 있으면 같은 커밋에서 삭제한다. 기존 버전의 `COMPLETED` 표식을 정리하거나 완료 확인을 다시 적용해도 최초 완료 시각을 유지한다.

표식은 완료 확인 시각부터 65분이 지난 뒤 파기할 수 있다. Firebase ID 토큰 수명 60분에 5분의 여유를 둔 기준이다. 삭제된 UID는 관리자 도구로 재사용하지 않는다. [Firebase 세션 관리](https://firebase.google.com/docs/auth/admin/manage-sessions)

```bash
export GOOGLE_OAUTH_ACCESS_TOKEN="$(gcloud auth print-access-token)"
node tool/account_deletion_retention.mjs purge --project fishingbuild --uid "$ACCOUNT_UID"
node tool/account_deletion_retention.mjs purge --project fishingbuild --uid "$ACCOUNT_UID" --apply
unset GOOGLE_OAUTH_ACCESS_TOKEN
```

운영자가 파기 명령을 실행하면 도구가 서버 데이터와 Auth 계정의 삭제 여부를 다시 확인한다. 검증한 문서가 중간에 바뀌면 작업을 중단한다. 이전 절차에서 남은 웹 접수가 있다면 표식과 함께 파기한다.

관리 도구와 규칙은 데모 프로젝트에서 함께 확인할 수 있다.

```powershell
& "$env:APPDATA\npm\firebase.cmd" emulators:exec --only 'auth,firestore' `
  --project demo-fishing-retain 'node tool/account_deletion_retention_emulator_smoke.mjs'
```

## 현재 한계

Firestore 컬렉션 삭제는 클라이언트에서 작은 배치로 수행하므로 전체 작업이 하나의 원자적 트랜잭션은 아니다. 네트워크가 끊기면 일부 삭제가 끝난 상태로 멈출 수 있으며, 사용자는 같은 계정으로 다시 인증해 나머지 작업을 완료해야 한다. 결제 및 운영 백엔드를 도입할 때는 Admin SDK에서 계정 상태 전환, 결제 권한 종료, 데이터 보존 기간, Firebase Auth 삭제를 함께 처리하는 방식으로 교체한다.

표식 파기 후 다른 기기가 연결되면 앱은 Firestore 인증 오류에 대해 Firebase Auth의 계정 상태를 재확인한다. Auth에서 계정이 없다고 확인한 경우 해당 계정의 기기 데이터를 정리한다. 기기에 자격 증명이 이미 사라졌거나 인증 오류만으로 삭제 여부를 확인할 수 없으면 로컬 파일이 남을 수 있다. 해당 계정의 데이터는 다른 계정에서 열거나 동기화할 수 없다. [Firebase Auth 사용자 상태 확인](https://firebase.google.com/docs/auth/flutter/start)

## 배포

앱으로 실제 탈퇴를 시험하기 전에 변경된 Firestore 규칙을 배포한다.

```powershell
npx firebase-tools deploy --only firestore:rules,firestore:indexes --project fishingbuild
```

규칙이 배포되지 않은 환경에서는 기록·동기화 영수증·entitlement의 물리 삭제가 거부되며 탈퇴가 완료되지 않는다.

## 화면 이동 후 실제 기기 확인

테스트 계정으로 확인한다. 실제 기기 조작·최종 빌드·운영 배포는 이번 화면 이동 작업에서 실행하지 않았다.

| 확인 항목 | 절차와 기대 결과 |
|---|---|
| 진입 위치 | 내 정보에서 프로필 설정을 열고 하단의 `회원 탈퇴`를 누른다. 내 정보 자체에는 직접 탈퇴 버튼이 없어야 한다. |
| 취소·재인증 | 확인창을 취소하면 프로필과 계정 정보가 유지되어야 한다. 잘못된 현재 비밀번호로는 어떤 데이터도 변경하지 않아야 한다. |
| 구버전 계정 | 비밀번호를 설정하지 않은 이전 계정은 기존 비밀번호 설정 절차를 먼저 완료한 뒤 탈퇴 확인으로 이어져야 한다. |
| 처리 중 제한 | 닉네임 저장·최신 정보 조회 중에 탈퇴를 중복 요청할 수 없어야 한다. 탈퇴 처리 중에도 확인창의 중복 제출과 뒤로 이동이 차단되어야 한다. |
| 정상 완료 | 기존 서버·로컬 데이터 정리 후 로그인 선택 화면으로 이동해야 한다. 삭제 표식의 최소 정보와 재가입·다른 기기 차단 정책은 이전과 같아야 한다. |
| 중단 복구 | 탈퇴를 시작한 기기의 처리가 중단되면 내 정보 → 프로필 설정이 열려야 한다. 닉네임 편집은 숨기고 중단 경고·`회원 탈퇴 계속하기`로 남은 정리를 재개해야 한다. |
| 다른 기기의 탈퇴 | 동일 계정의 다른 기기가 탈퇴하면 내 정보에 탈퇴 안내와 로그아웃만 표시해야 한다. 프로필 설정이나 탈퇴 계속하기로 재진입하지 않아야 한다. |

프로필의 닉네임 변경·충돌 처리와 규칙 적용은 [프로필 설정 문서](profile_settings.md)를 참고한다.
