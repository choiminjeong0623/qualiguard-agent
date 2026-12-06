package com.qualiguard.qms.quality;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 설비 1대의 이상 탐지 상태. Kafka Streams 상태 저장소에 JSON 으로 저장된다.
 * (직렬화가 단순하도록 public 필드만 두고 메서드는 두지 않는다.)
 */
public class EquipmentState {

    /** 지금까지 처리한 shot 수 (설비 카운터가 리셋돼도 계속 증가) */
    public long count;
    /** 최근 처리한 messageId (중복 제거용) */
    public List<String> recentMessageIds = new ArrayList<>();
    public Map<String, SensorState> sensors = new LinkedHashMap<>();

    /** 마지막으로 받은 shot 번호 (shotNo 가 빠진 메시지의 경보 위치를 어림할 때 씀). 아직 없으면 null */
    public Long lastShotNo;

    /** 실시간 판정에 쓴 마지막 shot 의 시각(epoch ms). 이보다 앞선 ts 로 늦게 온 shot 은 판정하지 않는다 */
    public Long lastTsMillis;
    /** 늦게 온 shot 수 (시간 순서에 끼워 다시 판정한 것과 범위 밖이라 순서 무관 규칙만 본 것 모두) */
    public long lateCount;

    /** 검사 결과가 있었던 shot 수 (검사 결과가 없는 shot 은 불량률 집계에서 뺀다) */
    public long inspectedCount;
    /** 기준 구간 불량 수 / 불량률 (기준 구간이 끝나기 전에는 -1) */
    public long baselineNg;
    public double baselineNgRate = -1;
    /** 기준 불량률을 정한 shot 의 시각(epoch ms). 모르면 null (ADR-023) */
    public Long ngBaselineSetAtMillis;
    /** p 관리도용 현재 구간(50 shot)의 불량 여부 */
    public List<Integer> ngWindow = new ArrayList<>();
    /** 최근 50 shot 불량 유형 (에이전트 참고용, 정상은 빈 문자열) */
    public List<String> recentDefects = new ArrayList<>();

    /** 규칙|센서 → 마지막 경보를 낸 count (같은 경보 반복 억제) */
    public Map<String, Long> lastAlertAt = new HashMap<>();

    public static class SensorState {
        /** 기준 구간 누적 */
        public int n;
        public double sum;
        public double sumSq;
        public boolean ready;
        public double mean;
        public double sigma;
        /** 기준선(평균·σ)을 정한 shot 의 시각(epoch ms). 모르면 null. 경보에 함께 남겨 어느 기준선으로 판정했는지 보인다 (ADR-023) */
        public Long baselineSetAtMillis;
        /** 최근 값 (최대 30개) */
        public List<Double> recent = new ArrayList<>();
        /** recent 와 같은 순서의 shot 시각(epoch ms, 모르면 null). 늦게 온 shot 을 시간 순서에 끼워 다시 판정할 때 씀 */
        public List<Long> recentTs = new ArrayList<>();
        /** 진행 중인 부분군 (5개 모이면 판정) */
        public List<Double> subgroup = new ArrayList<>();
        /** 부분군 평균이 연속으로 상한/하한을 벗어난 횟수 */
        public int xbarHighRun;
        public int xbarLowRun;
        /** 부분군 표준편차가 연속으로 상한을 넘은 횟수 */
        public int sHighRun;
        /** 값이 연속으로 비어 있는 shot 수 (센서 끊김 판단) */
        public int missingRun;
    }
}
