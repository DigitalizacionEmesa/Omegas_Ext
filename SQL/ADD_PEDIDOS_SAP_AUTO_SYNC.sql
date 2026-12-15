/*
  Ejecutar en DataLakeSCCZ. Configuración global de la importación automática
  de características SAP. Inicialmente desactivada. OB.PedidosCabecera y
  OB.PedidosLineas siguen alimentándose desde MAPEX; esta tarea no los modifica.
  La hora se interpreta en la zona horaria local del servidor de la aplicación.
  También habilita el origen en el listado de pedidos importados. Los registros
  previos quedan marcados ANTERIOR porque no se conoce su origen con certeza.
*/
IF OBJECT_ID(N'OB.pedidos_exportados', N'U') IS NULL
    THROW 50001, 'No existe OB.pedidos_exportados.', 1;

IF COL_LENGTH(N'OB.pedidos_exportados', N'origen_importacion') IS NULL
BEGIN
    ALTER TABLE OB.pedidos_exportados
    ADD origen_importacion NVARCHAR(20) NOT NULL
        CONSTRAINT DF_pedidos_exportados_origen_importacion
        DEFAULT (N'ANTERIOR') WITH VALUES;
END;

IF OBJECT_ID(N'OB.PedidosSapSyncConfig', N'U') IS NULL
BEGIN
    CREATE TABLE OB.PedidosSapSyncConfig (
        id TINYINT NOT NULL CONSTRAINT PK_PedidosSapSyncConfig PRIMARY KEY,
        enabled BIT NOT NULL CONSTRAINT DF_PedidosSapSyncConfig_Enabled DEFAULT (0),
        hora TIME(0) NOT NULL CONSTRAINT DF_PedidosSapSyncConfig_Hora DEFAULT ('02:00'),
        intervalo_horas TINYINT NOT NULL CONSTRAINT DF_PedidosSapSyncConfig_Intervalo DEFAULT (6),
        updated_at DATETIME2(0) NOT NULL CONSTRAINT DF_PedidosSapSyncConfig_Updated DEFAULT (SYSUTCDATETIME()),
        last_attempt_date DATE NULL,
        last_attempt_slot DATETIME2(0) NULL,
        last_attempt_at DATETIME2(0) NULL,
        last_heartbeat_at DATETIME2(0) NULL,
        last_finished_at DATETIME2(0) NULL,
        last_status NVARCHAR(20) NULL,
        last_message NVARCHAR(1000) NULL,
        last_progress TINYINT NULL,
        last_stage NVARCHAR(300) NULL,
        last_total_orders INT NULL,
        last_remaining_orders INT NULL,
        CONSTRAINT CK_PedidosSapSyncConfig_SingleRow CHECK (id = 1)
    );
END;

IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'intervalo_horas') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD intervalo_horas TINYINT NOT NULL
        CONSTRAINT DF_PedidosSapSyncConfig_Intervalo DEFAULT (6) WITH VALUES;

IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_attempt_slot') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_attempt_slot DATETIME2(0) NULL;

/* Heartbeat para que el planificador libere ejecuciones cuyo proceso murió. */
IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_heartbeat_at') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_heartbeat_at DATETIME2(0) NULL;

IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_progress') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_progress TINYINT NULL;

IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_stage') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_stage NVARCHAR(300) NULL;

IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_total_orders') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_total_orders INT NULL;

IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_remaining_orders') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_remaining_orders INT NULL;

/* Se conserva por compatibilidad con instalaciones anteriores; la autosync
   por FechaEntrega usa OB.PedidosSapSyncOrders como control por pedido. */
IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'last_successful_sap_scan_date') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD last_successful_sap_scan_date DATE NULL;

/* Límite opcional por fecha de entrega MAPEX; NULL = hoy. */
IF COL_LENGTH(N'OB.PedidosSapSyncConfig', N'delivery_until_date') IS NULL
    ALTER TABLE OB.PedidosSapSyncConfig ADD delivery_until_date DATE NULL;

/* Un pedido procesado sin características también debe quedar registrado. */
IF OBJECT_ID(N'OB.PedidosSapSyncOrders', N'U') IS NULL
BEGIN
    CREATE TABLE OB.PedidosSapSyncOrders (
        sales_document_key NVARCHAR(100) NOT NULL
            CONSTRAINT PK_PedidosSapSyncOrders PRIMARY KEY,
        sales_document NVARCHAR(50) NOT NULL,
        delivery_date DATE NOT NULL,
        processed_at DATETIME2(0) NOT NULL
            CONSTRAINT DF_PedidosSapSyncOrders_Processed DEFAULT (SYSUTCDATETIME())
    );
END;

IF NOT EXISTS (SELECT 1 FROM OB.PedidosSapSyncConfig WHERE id = 1)
    INSERT INTO OB.PedidosSapSyncConfig (id, enabled, hora) VALUES (1, 0, '02:00');
