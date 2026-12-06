package com.qualiguard.qms.inspection;

import java.util.List;
import java.util.Map;

import org.springframework.dao.DataAccessException;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.core.Authentication;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import com.qualiguard.qms.security.AppUser;

/**
 * 검사 회차 API (ADR-023). 최초 검사는 설비 검사기 결과가 자동으로 1회차로 들어가고,
 * 사람이 다시 검사한 결과는 여기서 다음 회차로 쌓는다. 이전 회차는 고치지 않는다.
 *
 *   GET  /api/qms/inspections/{messageId}            그 shot 의 모든 회차와 최초·최종 결과
 *   POST /api/qms/inspections/{messageId}/reinspect  {result: OK|NG, defectType, criteriaVersion, note}
 * /api/qms/** 라서 조회는 REVIEWER·VIEWER, 기록은 REVIEWER 만 (SecurityConfig).
 */
@RestController
@RequestMapping("/api/qms/inspections")
public class InspectionController {

    private final JdbcTemplate jdbc;

    public InspectionController(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    public record ReinspectRequest(String result, String defectType, String criteriaVersion, String note) {
    }

    @GetMapping("/{messageId}")
    public ResponseEntity<Map<String, Object>> get(@PathVariable String messageId) {
        List<Map<String, Object>> summary = jdbc.queryForList(
                "SELECT * FROM dbo.v_shot_inspection WHERE message_id = ?", messageId);
        if (summary.isEmpty()) {
            return ResponseEntity.status(404).body(Map.of("error", "shot 을 찾을 수 없습니다"));
        }
        List<Map<String, Object>> rounds = jdbc.queryForList("""
                SELECT round_no, result, defect_type, criteria_version, inspected_at, inspector, note
                FROM dbo.inspection_record WHERE message_id = ? ORDER BY round_no
                """, messageId);
        return ResponseEntity.ok(Map.of("shot", summary.get(0), "rounds", rounds));
    }

    @PostMapping("/{messageId}/reinspect")
    public ResponseEntity<Map<String, Object>> reinspect(@PathVariable String messageId,
            @RequestBody ReinspectRequest req, Authentication auth) {
        String result = req.result() == null ? "" : req.result().trim().toUpperCase();
        if (!result.equals("OK") && !result.equals("NG")) {
            return ResponseEntity.badRequest().body(Map.of("error", "result 는 OK 또는 NG 여야 합니다"));
        }
        try {
            List<Map<String, Object>> rows = jdbc.queryForList(
                    "EXEC dbo.usp_RecordReinspection ?, ?, ?, ?, ?, ?",
                    messageId, result, blankToNull(req.defectType()), blankToNull(req.criteriaVersion()),
                    actor(auth), blankToNull(req.note()));
            return ResponseEntity.ok(rows.isEmpty() ? Map.of() : rows.get(0));
        } catch (DataAccessException e) {
            String msg = e.getMostSpecificCause().getMessage();
            int status = msg != null && msg.contains("찾을 수 없습니다") ? 404 : 409;
            return ResponseEntity.status(status).body(Map.of("error", msg == null ? "기록 실패" : msg));
        }
    }

    private static String blankToNull(String s) {
        return s == null || s.isBlank() ? null : s.trim();
    }

    private static String actor(Authentication auth) {
        if (auth == null) {
            return "unknown";
        }
        return auth.getPrincipal() instanceof AppUser u ? u.getDisplayName() : auth.getName();
    }
}
