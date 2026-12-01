/*
    Añade el origen de importación para identificar los pedidos como SAP o MANUAL.

    Ejecutar conectado a DataLakeSCCZ. Es idempotente: si la columna ya existe,
    no modifica la tabla. Las filas existentes se clasifican como ANTERIOR porque
    la tabla no conserva información fiable sobre su origen histórico.
*/
IF OBJECT_ID(N'OB.pedidos_exportados', N'U') IS NULL
    THROW 50001, 'No existe OB.pedidos_exportados en la base de datos actual.', 1;

IF COL_LENGTH(N'OB.pedidos_exportados', N'origen_importacion') IS NULL
BEGIN
    ALTER TABLE [OB].[pedidos_exportados]
    ADD [origen_importacion] NVARCHAR(20) NOT NULL
        CONSTRAINT [DF_pedidos_exportados_origen_importacion]
        DEFAULT (N'ANTERIOR') WITH VALUES;
END;
