-- =====================================================================
-- 검사 회차 분리: 최초 검사와 재검사 (ADR-023)
--
-- 지금까지 shot 하나에 검사 결과가 한 칸(process_shot.inspection_result)뿐이라, 재검사가 생기면
-- 덮어쓰거나 행을 하나 더 만들어야 했다. 덮어쓰면 최초 결과가 사라지고, 행을 늘리면 "검사 횟수"가 "제품 수"로 섞인다.
--
--   inspection_record : 검사 1회 = 1행. round_no 1 = 최초 검사(설비 검사기), 2 이상 = 재검사.
--                       criteria_version = 그 검사에서 OK/NG 를 판정한 검사 기준 버전.
--   process_shot.inspection_result 는 그대로 "최초 검사 결과"다 (기존 조회·SPC 불량률은 최초 검사 기준).
--   v_shot_inspection : shot(=제품) 1개당 1행. 최초 결과, 최종 결과(마지막 회차), 검사 횟수.
--   불량률 분모는 언제나 제품(shot) 수다. 검사 횟수로 나누지 않는다.
-- 여러 번 실행해도 안전하다.
-- =====================================================================
USE QUALIGUARD;
GO

IF OBJECT_ID(N'dbo.inspection_record', N'U') IS NULL
CREATE TABLE dbo.inspection_record (
    inspection_id     BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT pk_inspection_record PRIMARY KEY,
    message_id        VARCHAR(36)       NOT NULL CONSTRAINT fk_inspection_shot REFERENCES dbo.process_shot (message_id),
    equipment_id      VARCHAR(20)       NOT NULL,
    round_no          TINYINT           NOT NULL CONSTRAINT ck_inspection_round CHECK (round_no >= 1),
    result            CHAR(2)           NOT NULL CONSTRAINT ck_inspection_result CHECK (result IN ('OK', 'NG')),
    defect_type       VARCHAR(20)       NULL,
    criteria_version  VARCHAR(30)       NULL,      -- 검사 기준 버전 (메시지·검사자가 알려 준 값, 모르면 NULL)
    inspected_at      DATETIMEOFFSET(3) NOT NULL,  -- 검사한 시각 (최초 검사는 shot 시각)
    inspector         NVARCHAR(50)      NOT NULL,  -- 'VISION'(설비 검사기) 또는 재검사한 사람
    note              NVARCHAR(300)     NULL,
    created_at        DATETIMEOFFSET(3) NOT NULL CONSTRAINT df_inspection_created DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT uq_inspection_round UNIQUE (message_id, round_no)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'ix_inspection_equipment' AND object_id = OBJECT_ID(N'dbo.inspection_record'))
    CREATE INDEX ix_inspection_equipment ON dbo.inspection_record (equipment_id, inspected_at);
GO

-- 이미 저장된 shot 의 검사 결과를 1회차(최초 검사)로 옮긴다 (없는 것만)
INSERT INTO dbo.inspection_record (message_id, equipment_id, round_no, result, defect_type, inspected_at, inspector)
SELECT p.message_id, p.equipment_id, 1, p.inspection_result, p.defect_type, p.shot_ts, N'VISION'
FROM dbo.process_shot AS p
WHERE p.inspection_result IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.inspection_record AS i WHERE i.message_id = p.message_id AND i.round_no = 1);
GO

-- 제품(shot) 1개당 1행: 최초·최종 결과와 검사 횟수
CREATE OR ALTER VIEW dbo.v_shot_inspection AS
SELECT p.message_id, p.equipment_id, p.shot_no, p.shot_ts, p.lot_no,
       p.inspection_result                                    AS first_result,
       COALESCE(f.result, p.inspection_result)                AS final_result,
       COALESCE(f.defect_type, p.defect_type)                 AS final_defect_type,
       f.criteria_version                                     AS final_criteria_version,
       COALESCE(f.round_no, CASE WHEN p.inspection_result IS NULL THEN 0 ELSE 1 END) AS inspections
FROM dbo.process_shot AS p
OUTER APPLY (SELECT TOP 1 i.result, i.defect_type, i.criteria_version, i.round_no
             FROM dbo.inspection_record AS i
             WHERE i.message_id = p.message_id
             ORDER BY i.round_no DESC) AS f;
GO

-- ---------------------------------------------------------------------
-- usp_RecordReinspection: 재검사 결과 기록. 다음 회차 번호를 붙여 쌓는다 (이전 회차는 고치지 않는다).
--   예) EXEC dbo.usp_RecordReinspection 'msg-…', 'OK', NULL, 'INSP-2', N'품질팀 김OO', N'게이지 재측정';
-- ---------------------------------------------------------------------
CREATE OR ALTER PROCEDURE dbo.usp_RecordReinspection
    @MessageId        VARCHAR(36),
    @Result           CHAR(2),
    @DefectType       VARCHAR(20)   = NULL,
    @CriteriaVersion  VARCHAR(30)   = NULL,
    @Inspector        NVARCHAR(50),
    @Note             NVARCHAR(300) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @Result NOT IN ('OK', 'NG')
        THROW 50002, N'검사 결과는 OK 또는 NG 여야 합니다.', 1;
    IF @Result = 'OK'
        SET @DefectType = NULL;

    BEGIN TRANSACTION;
        DECLARE @eq VARCHAR(20);
        SELECT @eq = equipment_id FROM dbo.process_shot WHERE message_id = @MessageId;
        IF @eq IS NULL
            THROW 50404, N'shot 을 찾을 수 없습니다.', 1;

        DECLARE @next INT = 1 + COALESCE((SELECT MAX(round_no) FROM dbo.inspection_record WITH (UPDLOCK, HOLDLOCK)
                                          WHERE message_id = @MessageId), 0);
        IF @next > 255
            THROW 50409, N'재검사 횟수가 너무 많습니다.', 1;

        INSERT INTO dbo.inspection_record (message_id, equipment_id, round_no, result, defect_type, criteria_version,
                                           inspected_at, inspector, note)
        VALUES (@MessageId, @eq, @next, @Result, @DefectType, @CriteriaVersion, SYSDATETIMEOFFSET(), @Inspector, @Note);
    COMMIT;

    SELECT * FROM dbo.v_shot_inspection WHERE message_id = @MessageId;
END;
GO
