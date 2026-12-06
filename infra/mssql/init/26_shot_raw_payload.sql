-- =====================================================================
-- shot 원문 보존과 수집 시각 (ADR-023)
--
--   process_shot.raw_payload : 설비가 보낸 메시지 원문(JSON) 그대로.
--                              센서 칸(mold_temp 등)은 판정용 정제값이라 범위 밖 값·결측이 NULL 로 바뀐다.
--                              원문은 지우지 않고 남겨, 나중에 "센서 고장이었나, 실제 이상이었나"를 다시 볼 수 있게 한다.
--                              (Kafka sensor.raw 는 72시간만 보관하므로 DB 에 둔다)
--   process_shot.received_at : 브리지가 메시지를 받아 Kafka 에 넣은 시각(수집 시각).
--                              shot_ts = 설비가 찍은 작업 시각, received_at = 수집 시각, created_at = DB 저장 시각.
-- 이 기능 이전에 저장한 행은 둘 다 NULL 이다. 여러 번 실행해도 안전하다.
-- =====================================================================
USE QUALIGUARD;
GO

IF COL_LENGTH(N'dbo.process_shot', N'raw_payload') IS NULL
    ALTER TABLE dbo.process_shot ADD raw_payload NVARCHAR(MAX) NULL;
GO
IF OBJECT_ID(N'dbo.ck_process_shot_raw_json', N'C') IS NULL
    ALTER TABLE dbo.process_shot ADD CONSTRAINT ck_process_shot_raw_json
        CHECK (raw_payload IS NULL OR ISJSON(raw_payload) = 1);
GO
IF COL_LENGTH(N'dbo.process_shot', N'received_at') IS NULL
    ALTER TABLE dbo.process_shot ADD received_at DATETIMEOFFSET(3) NULL;
GO

-- 원문과 정제값 나란히 보기: 판정에서 뺀 센서가 원래 어떤 값이었는지
--   예) EXEC dbo.usp_GetShotRaw 'IMM-01', 1234;
CREATE OR ALTER PROCEDURE dbo.usp_GetShotRaw
    @EquipmentId VARCHAR(20),
    @ShotNo      BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    SELECT p.message_id, p.shot_no, p.shot_ts, p.received_at, p.created_at,
           DATEDIFF(MILLISECOND, p.shot_ts, p.received_at) AS collect_delay_ms,
           p.arrival_late, p.invalid_sensors, p.inspection_result, p.raw_payload
    FROM dbo.process_shot AS p
    WHERE p.equipment_id = @EquipmentId AND p.shot_no = @ShotNo
    ORDER BY p.shot_ts DESC, p.shot_id DESC;
END;
GO
