-- =====================================================================
-- 판정 기준 버전 관리 (ADR-023)
--
-- 1) 검사 규격(sensor_spec) 이력: sensor_spec_history
--    sensor_spec 은 "지금 규격" 한 벌뿐이라, 규격이 바뀌면 과거 판정이 어느 기준이었는지 알 수 없었다.
--    이제 바뀔 때마다 버전(spec_version)과 적용 시작 시각(valid_from)을 이력에 쌓는다.
--    조회 프로시저(04)는 @AsOf 시점에 유효했던 규격을 이력에서 골라 쓴다 → 지난 경보를 다시 분석해도 그때 기준으로 본다.
--    규격 변경은 반드시 usp_ChangeSensorSpec 으로 한다 (sensor_spec 을 직접 UPDATE 하지 않는다).
--
-- 2) SPC 기준선 시각: anomaly_event.baseline_set_at
--    관리 한계(평균 ± kσ)는 설비별 처음 100 shot 으로 정한다. 경보에는 그때 쓴 평균·σ·한계가 이미 남는데,
--    그 기준선이 "언제 정해졌는지"를 함께 남겨, 기준선이 다시 잡힌 뒤의 경보와 섞이지 않게 한다.
-- 여러 번 실행해도 안전하다.
-- =====================================================================
USE QUALIGUARD;
GO

IF OBJECT_ID(N'dbo.sensor_spec_history', N'U') IS NULL
CREATE TABLE dbo.sensor_spec_history (
    equipment_id  VARCHAR(20)       NOT NULL,
    sensor_key    VARCHAR(30)       NOT NULL,
    spec_version  INT               NOT NULL,
    lsl           DECIMAL(9, 3)     NOT NULL,
    target        DECIMAL(9, 3)     NOT NULL,
    usl           DECIMAL(9, 3)     NOT NULL,
    valid_from    DATETIMEOFFSET(3) NOT NULL,          -- 이 시각부터 적용
    valid_to      DATETIMEOFFSET(3) NULL,              -- 다음 버전 시작 시각 (NULL = 지금 적용 중)
    changed_by    NVARCHAR(50)      NOT NULL,
    reason        NVARCHAR(300)     NULL,
    created_at    DATETIMEOFFSET(3) NOT NULL CONSTRAINT df_spec_history_created DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT pk_sensor_spec_history PRIMARY KEY (equipment_id, sensor_key, spec_version),
    CONSTRAINT fk_spec_history_spec FOREIGN KEY (equipment_id, sensor_key)
        REFERENCES dbo.sensor_spec (equipment_id, sensor_key),
    CONSTRAINT ck_spec_history_range CHECK (lsl < target AND target < usl)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'ix_spec_history_valid' AND object_id = OBJECT_ID(N'dbo.sensor_spec_history'))
    CREATE INDEX ix_spec_history_valid ON dbo.sensor_spec_history (equipment_id, sensor_key, valid_from DESC);
GO

-- 지금 규격을 1번 버전으로 등록 (이력이 없는 센서만). 처음부터 쓰던 규격이라 적용 시작은 아주 이른 시각으로 둔다.
INSERT INTO dbo.sensor_spec_history (equipment_id, sensor_key, spec_version, lsl, target, usl, valid_from, changed_by, reason)
SELECT s.equipment_id, s.sensor_key, 1, s.lsl, s.target, s.usl, '2000-01-01T00:00:00+09:00', N'SYSTEM', N'최초 규격'
FROM dbo.sensor_spec AS s
WHERE NOT EXISTS (SELECT 1 FROM dbo.sensor_spec_history AS h
                  WHERE h.equipment_id = s.equipment_id AND h.sensor_key = s.sensor_key);
GO

-- ---------------------------------------------------------------------
-- usp_ChangeSensorSpec: 규격 변경. 이전 버전을 닫고(valid_to) 새 버전을 쌓고, sensor_spec(지금 규격)도 바꾼다.
--   @ValidFrom 을 비우면 지금부터. 이전 버전 시작보다 앞선 시각과 미래 시각은 받지 않는다 (과거를 고쳐 쓰지 않음).
--   예) EXEC dbo.usp_ChangeSensorSpec 'IMM-01', 'barrelTemp', 222, 230, 238, N'품질팀 김OO', N'고객 요구 규격 강화';
-- ---------------------------------------------------------------------
CREATE OR ALTER PROCEDURE dbo.usp_ChangeSensorSpec
    @EquipmentId VARCHAR(20),
    @SensorKey   VARCHAR(30),
    @Lsl         DECIMAL(9, 3),
    @Target      DECIMAL(9, 3),
    @Usl         DECIMAL(9, 3),
    @Actor       NVARCHAR(50),
    @Reason      NVARCHAR(300)     = NULL,
    @ValidFrom   DATETIMEOFFSET(3) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF NOT (@Lsl < @Target AND @Target < @Usl)
        THROW 50002, N'규격은 하한 < 목표 < 상한 이어야 합니다.', 1;
    SET @ValidFrom = COALESCE(@ValidFrom, SYSDATETIMEOFFSET());
    IF @ValidFrom > SYSDATETIMEOFFSET()
        THROW 50002, N'미래 시각부터 적용하는 규격은 아직 받지 않습니다 (지금 규격 sensor_spec 이 어긋나므로).', 1;

    BEGIN TRANSACTION;
        DECLARE @cur INT, @curFrom DATETIMEOFFSET(3);
        SELECT TOP 1 @cur = spec_version, @curFrom = valid_from
        FROM dbo.sensor_spec_history WITH (UPDLOCK, HOLDLOCK)
        WHERE equipment_id = @EquipmentId AND sensor_key = @SensorKey
        ORDER BY spec_version DESC;
        IF @cur IS NULL
            THROW 50404, N'등록되지 않은 설비 또는 센서입니다.', 1;
        IF @ValidFrom <= @curFrom
            THROW 50409, N'적용 시작 시각은 지금 버전의 시작 시각보다 뒤여야 합니다.', 1;

        UPDATE dbo.sensor_spec_history SET valid_to = @ValidFrom
        WHERE equipment_id = @EquipmentId AND sensor_key = @SensorKey AND spec_version = @cur;

        INSERT INTO dbo.sensor_spec_history (equipment_id, sensor_key, spec_version, lsl, target, usl, valid_from, changed_by, reason)
        VALUES (@EquipmentId, @SensorKey, @cur + 1, @Lsl, @Target, @Usl, @ValidFrom, @Actor, @Reason);

        UPDATE dbo.sensor_spec SET lsl = @Lsl, target = @Target, usl = @Usl
        WHERE equipment_id = @EquipmentId AND sensor_key = @SensorKey;
    COMMIT;

    SELECT @EquipmentId AS equipment_id, @SensorKey AS sensor_key, @cur + 1 AS spec_version, @ValidFrom AS valid_from;
END;
GO

-- SPC 기준선이 정해진 시각 (경보마다)
IF COL_LENGTH(N'dbo.anomaly_event', N'baseline_set_at') IS NULL
    ALTER TABLE dbo.anomaly_event ADD baseline_set_at DATETIMEOFFSET(3) NULL;
GO
