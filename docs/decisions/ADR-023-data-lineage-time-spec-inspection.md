# ADR-023. 데이터를 "설명할 수 있게" 남긴다: 작업 시각 순서, 원문 보존, 판정 기준 버전, 검사 회차

- 상태: 채택
- 날짜: 2026-12-07
- 관련: [ADR-017](ADR-017-telemetry-nulls-serial.md) 결측 허용, [ADR-019](ADR-019-late-shot-rejudge-serial-link.md) 늦게 온 shot 재판정

## 배경
LS일렉트릭 현업 담당자의 책 『제조업 취준생을 위한 AI 소양』 4장("데이터가 많다는데 왜 막힐까")과 코드를 비교했다.
책이 강조하는 점은 "값이 있다"가 아니라 "그 값을 나중에 설명할 수 있느냐"다.
작업 시각과 저장 시각, 원본, 적용 기준과 그 버전, 최초 검사와 재검사를 구분해야 한다.
QualiGuard 에는 다음 네 가지가 비어 있었다.

1. 에이전트 조회 프로시저가 "최근 N shot" 을 저장 순서(`shot_id`)로 골랐다. 늦게 도착한 shot 이 추이에서 엉뚱한 자리에 들어갔다.
2. 판정에서 뺀 값(범위 밖·결측)은 DB 에 NULL 로만 남았다. 원문은 Kafka `sensor.raw` 에만 있었고, 72시간 뒤 사라졌다.
3. 검사 규격(`sensor_spec`)은 "지금 값" 한 벌뿐이었다. 규격이 바뀌면 과거 판정이 어느 기준이었는지 알 수 없었다.
4. shot 하나에 검사 결과가 한 칸뿐이었다. 재검사가 생기면 최초 결과를 덮어쓰거나, 검사 횟수와 제품 수가 섞였다.

## 결정

| | 무엇을 | 어디에 |
|---|---|---|
| 1 | 조회의 "최근"·구간 순서는 설비가 찍은 작업 시각(`shot_ts`) 순서, 같은 시각일 때만 `shot_id` | `04_procedures.sql` 3개 프로시저, `MlTriage` |
| 2 | shot 원문 JSON(`raw_payload`)과 수집 시각(`received_at`, 브리지가 Kafka 에 넣은 시각)을 함께 저장 | `26_shot_raw_payload.sql`, `usp_GetShotRaw` |
| 3 | 규격 이력 `sensor_spec_history`(버전·적용 시작/끝·변경자·사유)<br>조회는 `@AsOf` 시점 규격을 쓰고 `spec_version` 을 함께 돌려줌<br>규격 이탈은 shot 마다 그 shot 시각의 규격으로 셈<br>경보에는 SPC 기준선을 정한 시각(`baseline_set_at`)을 남김 | `27_spec_version.sql`, `usp_ChangeSensorSpec` |
| 4 | 검사 1회 = 1행(`inspection_record`, 회차·결과·검사 기준 버전·검사자)<br>제품 1개 = 1행 뷰 `v_shot_inspection`(최초·최종·검사 횟수)<br>불량 요약은 최초 기준 `ng_count` 와 최종 기준 `final_ng_count` 를 나눠 셈 | `28_inspection_round.sql`, `usp_RecordReinspection`, `POST /api/qms/inspections/{messageId}/reinspect` |

시간 칸은 세 개로 나눈다.

| 칸 | 뜻 | 누가 찍나 |
|---|---|---|
| `shot_ts` | 작업 시각 | 설비 |
| `received_at` | 수집 시각 | 브리지(Kafka 레코드 시각) |
| `created_at` | 저장 시각 | DB |

불량률의 분모는 언제나 제품(shot) 수다. 검사 횟수로 나누지 않는다.
SPC 불량률 경보와 기존 `process_shot.inspection_result` 는 최초 검사 기준을 유지한다. 실시간 판정은 재검사를 기다리지 않기 때문이다.

## 하지 않은 것
- **설정값(setpoint)과 설비 가동/정지 신호**: 실제 설비가 무엇을 이력으로 남기는지 모른다. 현장 확인 뒤 메시지 형식부터 정한다.
- **빈 구간의 이유 구분(정지 vs 수집 끊김)**: 위 가동 신호와 heartbeat 가 있어야 가능하다. 지금은 연속 결측을 "센서 끊김" 지표로만 알린다.
- **작업지시 번호**: MES 연계 계획([ADR-018](ADR-018-mes-erp-eai-interface-server.md))과 함께 정한다.
- **미래 시각부터 적용하는 규격 예약**: 지금 규격(`sensor_spec`)과 어긋나므로 받지 않는다.

## 영향
- 에이전트 도구 결과에 `spec_version` 이 붙는다(추이는 첫 행에만).
- 규격이 구간 안에서 바뀌었을 때만 `spec_changed_in_window` 가 붙는다.
- 재검사가 있을 때만 `final_ng_count`·`reinspected` 가 붙는다.
- 재검사가 없으면 모델이 받는 결과는 `spec_version` 한 칸 말고 그대로다.
- 원문 저장으로 `process_shot` 한 행이 약 0.5~1 KB 늘어난다.
- 기존 DB 는 init 스크립트를 다시 돌리면 된다(여러 번 실행해도 안전). 기존 검사 결과는 1회차로 옮겨진다.
- 이 변경 전에 저장한 행은 원문·수집 시각이 NULL 이다.
- 검증:
  - SQL Server 컨테이너 시험 4개 추가: 늦게 온 shot 의 조회 순서, 규격 버전과 그때 기준 판정, 재검사 회차와 최초/최종 불량 수, 원문 JSON 제약. 빈 DB 와 재실행 모두 통과.
  - 단위 시험 3개 추가.
