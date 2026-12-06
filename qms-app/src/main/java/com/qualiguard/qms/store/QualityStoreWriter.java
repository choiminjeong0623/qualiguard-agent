package com.qualiguard.qms.store;

import java.util.LinkedHashMap;
import java.util.Map;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.dao.DuplicateKeyException;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.stereotype.Component;

import com.qualiguard.qms.bridge.KafkaTopics;
import com.qualiguard.qms.quality.Anomaly;
import com.qualiguard.qms.quality.CleanShot;

import io.micrometer.core.instrument.MeterRegistry;
import tools.jackson.databind.ObjectMapper;

/**
 * Kafka → SQL Server 적재.
 *
 * - sensor.clean    → dbo.process_shot   (shot 단위 공정 데이터, 원문 raw_payload·수집 시각 received_at 포함)
 *                   → dbo.inspection_record (최초 검사 1회차, ADR-023)
 * - quality.anomaly → dbo.anomaly_event  (이상 이력, 에이전트가 처리할 대기 목록)
 *
 * 결측 허용(ADR-017): shot_no·inspection_result·센서 칸·serial_no 는 NULL 일 수 있다. serial_no 는 고유하지 않다.
 *
 * 중복 방어: INSERT ... WHERE NOT EXISTS 로 이미 저장된 메시지는 건너뛰고,
 * 테이블의 고유 인덱스(message_id, anomaly_id)가 마지막 안전장치 역할을 한다.
 * Kafka Streams 가 exactly-once 트랜잭션으로 기록하므로 read_committed 로 읽는다(application.yml).
 */
@Component
public class QualityStoreWriter {

    private static final Logger log = LoggerFactory.getLogger(QualityStoreWriter.class);

    private static final String INSERT_SHOT = """
            INSERT INTO dbo.process_shot
                (message_id, line_id, equipment_id, shot_no, shot_ts,
                 mold_temp, barrel_temp, injection_pressure, holding_pressure, cushion, cycle_time, motor_current,
                 inspection_result, defect_type, invalid_sensors, serial_no, arrival_late, late_status, lot_no,
                 raw_payload, received_at)
            SELECT ?, ?, ?, ?, CAST(? AS DATETIMEOFFSET(3)),
                   ?, ?, ?, ?, ?, ?, ?,
                   ?, ?, ?, ?, ?, ?, ?,
                   ?, CAST(? AS DATETIMEOFFSET(3))
            WHERE NOT EXISTS (SELECT 1 FROM dbo.process_shot WHERE message_id = ?)
            """;

    /** 최초 검사(1회차) 기록. shot 저장과 따로 실행해도 같은 결과가 되게 NOT EXISTS 로 막는다 (ADR-023). */
    private static final String INSERT_FIRST_INSPECTION = """
            INSERT INTO dbo.inspection_record
                (message_id, equipment_id, round_no, result, defect_type, criteria_version, inspected_at, inspector)
            SELECT ?, ?, 1, ?, ?, ?, CAST(? AS DATETIMEOFFSET(3)), N'VISION'
            WHERE EXISTS (SELECT 1 FROM dbo.process_shot WHERE message_id = ?)
              AND NOT EXISTS (SELECT 1 FROM dbo.inspection_record WHERE message_id = ? AND round_no = 1)
            """;

    private static final String INSERT_ANOMALY = """
            INSERT INTO dbo.anomaly_event
                (anomaly_id, line_id, equipment_id, shot_no, detected_at, rule_code, rule_name,
                 sensor_key, sensor_name, observed, baseline_mean, baseline_sigma, lower_limit, upper_limit,
                 recent_ng_rate, message, evidence_json, baseline_set_at)
            SELECT ?, ?, ?, ?, CAST(? AS DATETIMEOFFSET(3)), ?, ?,
                   ?, ?, ?, ?, ?, ?, ?,
                   ?, ?, ?, CAST(? AS DATETIMEOFFSET(3))
            WHERE NOT EXISTS (SELECT 1 FROM dbo.anomaly_event WHERE anomaly_id = ?)
            """;

    private final JdbcTemplate jdbc;
    private final ObjectMapper objectMapper;
    private final MeterRegistry meters;

    public QualityStoreWriter(JdbcTemplate jdbc, ObjectMapper objectMapper, MeterRegistry meters) {
        this.jdbc = jdbc;
        this.objectMapper = objectMapper;
        this.meters = meters;
    }

    @KafkaListener(id = "qg-db-shot-writer", topics = KafkaTopics.SENSOR_CLEAN)
    public void onCleanShot(String value) {
        CleanShot s = objectMapper.readValue(value, CleanShot.class);
        Map<String, Double> v = s.values();
        int rows;
        try {
            rows = insertShot(s, v);
        } catch (DuplicateKeyException e) {
            // 같은 메시지가 거의 동시에 두 번 들어와 NOT EXISTS 를 함께 통과한 경우: 고유 인덱스가 막은 것 = 이미 저장됨
            rows = 0;
        }
        count("shot", rows);
        if (s.inspectionResult() != null) {
            insertFirstInspection(s);
        }
    }

    private void insertFirstInspection(CleanShot s) {
        try {
            jdbc.update(INSERT_FIRST_INSPECTION, s.messageId(), s.equipmentId(), s.inspectionResult(), s.defectType(),
                    criteria(s.inspectionCriteria()), s.ts(), s.messageId(), s.messageId());
        } catch (DuplicateKeyException e) {
            // 같은 메시지가 거의 동시에 두 번 들어온 경우: 이미 1회차가 있음
        }
    }

    private int insertShot(CleanShot s, Map<String, Double> v) {
        return jdbc.update(INSERT_SHOT,
                s.messageId(), s.lineId(), s.equipmentId(), s.shotNo(), s.ts(),
                v.get("moldTemp"), v.get("barrelTemp"), v.get("injectionPressure"), v.get("holdingPressure"),
                v.get("cushion"), v.get("cycleTime"), v.get("motorCurrent"),
                s.inspectionResult(), s.defectType(),
                s.invalidSensors() == null || s.invalidSensors().isEmpty() ? null : String.join(",", s.invalidSensors()),
                serial(s.serialNo()), s.lateArrival(), s.lateStatus(), lot(s.lotNo()),
                s.rawPayload(), s.receivedAt(),
                s.messageId());
    }

    @KafkaListener(id = "qg-db-anomaly-writer", topics = KafkaTopics.QUALITY_ANOMALY)
    public void onAnomaly(String value) {
        Anomaly a = objectMapper.readValue(value, Anomaly.class);

        // 에이전트가 원인 추정에 쓸 근거는 JSON 한 덩어리로 보관한다
        Map<String, Object> evidence = new LinkedHashMap<>();
        evidence.put("recentValues", a.recentValues());
        evidence.put("sensorZScores", a.sensorZScores());
        evidence.put("recentDefectTypes", a.recentDefectTypes());
        if (a.shotNoEstimated()) {
            evidence.put("shotNoEstimated", true);   // 그 메시지에 shotNo 가 없어 직전 shot 번호를 씀
        }
        if (a.lateRejudged()) {
            evidence.put("lateRejudged", true);      // 늦게 도착한 shot 을 시간 순서에 끼워 다시 판정해서 난 경보 (ADR-019)
        }

        int rows = jdbc.update(INSERT_ANOMALY,
                a.anomalyId(), a.lineId(), a.equipmentId(), a.shotNo(), a.ts(), a.rule(), a.ruleName(),
                a.sensor(), a.sensorName(), a.observed(), a.baselineMean(), a.baselineSigma(),
                a.lowerLimit(), a.upperLimit(), a.recentNgRate(), a.message(),
                objectMapper.writeValueAsString(evidence), a.baselineSetAt(),
                a.anomalyId());
        count("anomaly", rows);
        if (rows > 0) {
            log.info("[DB 적재] 이상 이력 저장: {} {} {}", a.equipmentId(), a.rule(), a.sensorName());
        }
    }

    /** 검사 기준 버전 칸(30자)보다 긴 값은 잘라 저장한다. 빈 문자열은 NULL 로 본다. */
    static String criteria(String version) {
        if (version == null || version.isBlank()) {
            return null;
        }
        return version.length() <= 30 ? version : version.substring(0, 30);
    }

    /** lot_no 칸(40자)보다 긴 로트 번호는 잘라 저장한다. 빈 문자열은 NULL 로 본다. */
    static String lot(String lotNo) {
        if (lotNo == null || lotNo.isBlank()) {
            return null;
        }
        return lotNo.length() <= 40 ? lotNo : lotNo.substring(0, 40);
    }

    /** serial_no 칸(40자)보다 긴 시리얼은 잘라 저장한다 (적재가 막혀 같은 메시지를 계속 다시 읽지 않도록). */
    static String serial(String serialNo) {
        if (serialNo == null || serialNo.length() <= 40) {
            return serialNo;
        }
        log.warn("시리얼 번호가 40자를 넘어 잘라 저장: {}", serialNo);
        return serialNo.substring(0, 40);
    }

    private void count(String type, int rows) {
        meters.counter("qg.store.records", "type", type, "result", rows > 0 ? "saved" : "duplicate").increment();
    }
}
