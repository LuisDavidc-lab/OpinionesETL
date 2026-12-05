/* =====================================================================
   05_DataWarehouse_Facts.sql
   Crea la tabla de hechos FactOpiniones y la tabla DW_Rechazados, y carga
   los hechos desde las tablas Stg_* de OpinionesAnalitica.

   Granularidad: una fila por opinion (encuesta, resena web o comentario social).

   Para cargar SOLO LO NECESARIO, cada ejecucion:
     1. Toma de staging la version mas reciente de cada registro de origen.
     2. Omite lo que ya esta cargado en el fact (no se reprocesa).
     3. Valida (fecha, producto, comentario, nota/estrellas/likes) y envia los
        invalidos a DW_Rechazados con su motivo, sin cargarlos al fact.
     4. Descarta duplicados de contenido (dentro del lote y contra el fact).
     5. Resuelve las claves sustitutas con las dimensiones y registra en DW_LogCarga.
   El script es re-ejecutable: una segunda corrida inserta 0 filas.
   ===================================================================== */
USE DataWarehouse;
GO

/* ---------- Tabla de rechazados ---------- */
IF OBJECT_ID(N'dbo.DW_Rechazados', N'U') IS NULL
CREATE TABLE dbo.DW_Rechazados (
    IdRechazo   INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_DW_Rechazados PRIMARY KEY,
    TipoFuente  NVARCHAR(50)  NOT NULL,
    IdOrigen    NVARCHAR(100) NOT NULL,
    Motivo      NVARCHAR(200) NOT NULL,
    FechaCarga  DATETIME2(0)  NOT NULL CONSTRAINT DF_DW_Rechazados_Fecha DEFAULT (SYSDATETIME())
);
GO

/* ---------- Tabla de hechos ---------- */
IF OBJECT_ID(N'dbo.FactOpiniones', N'U') IS NULL
CREATE TABLE dbo.FactOpiniones (
    SK_Opinion          BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_FactOpiniones PRIMARY KEY,
    SK_Fecha            INT           NOT NULL CONSTRAINT FK_FactOpiniones_Fecha    FOREIGN KEY REFERENCES dbo.DimFecha(SK_Fecha),
    SK_Cliente          INT           NOT NULL CONSTRAINT FK_FactOpiniones_Cliente  FOREIGN KEY REFERENCES dbo.DimCliente(SK_Cliente),
    SK_Producto         INT           NOT NULL CONSTRAINT FK_FactOpiniones_Producto FOREIGN KEY REFERENCES dbo.DimProducto(SK_Producto),
    SK_Fuente           INT           NOT NULL CONSTRAINT FK_FactOpiniones_Fuente   FOREIGN KEY REFERENCES dbo.DimFuente(SK_Fuente),
    IdOrigen            NVARCHAR(100) NOT NULL,          -- clave de negocio: ENC-n, RES-n, SOC-idExterno
    NotaGeneral         TINYINT       NULL,              -- solo encuestas (0-10)
    Estrellas           TINYINT       NULL,              -- solo resenas web (1-5)
    Likes               INT           NULL,              -- solo comentarios sociales
    PuntajeSatisfaccion DECIMAL(4,2)  NULL,              -- escala 0-10 (estrellas x 2); NULL en comentarios sociales
    Clasificacion       NVARCHAR(20)  NOT NULL,          -- Positiva | Neutra | Negativa | Sin clasificar
    CompraVerificada    BIT           NULL,              -- solo resenas web
    LongitudComentario  INT           NOT NULL,
    HashComentario      BINARY(32)    NOT NULL,
    FechaCarga          DATETIME2(0)  NOT NULL CONSTRAINT DF_FactOpiniones_Fecha DEFAULT (SYSDATETIME()),
    CONSTRAINT UQ_FactOpiniones_Origen UNIQUE (SK_Fuente, IdOrigen)
);
GO

/* =====================================================================
   PROCEDIMIENTOS DE CARGA
   ===================================================================== */
CREATE OR ALTER PROCEDURE dbo.usp_CargarFactOpiniones
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM dbo.DimFecha) OR NOT EXISTS (SELECT 1 FROM dbo.DimFuente)
        THROW 50002, N'Carga primero las dimensiones (usp_CargarDimensiones).', 1;

    IF NOT EXISTS (SELECT 1 FROM OpinionesAnalitica.dbo.Stg_Encuestas)
       AND NOT EXISTS (SELECT 1 FROM OpinionesAnalitica.dbo.Stg_ResenasWeb)
       AND NOT EXISTS (SELECT 1 FROM OpinionesAnalitica.dbo.Stg_ComentariosSociales)
        THROW 50003, N'No hay datos en las tablas staging.', 1;

    /* ---- 1. Origen unificado: version mas reciente de cada registro ---- */
    CREATE TABLE #Src (
        TipoFuente   NVARCHAR(50),
        IdOrigen     NVARCHAR(100),
        FechaTxt     NVARCHAR(100),
        ClienteId    NVARCHAR(200),
        ClienteTipo  NVARCHAR(30),
        Producto     NVARCHAR(200),
        NotaTxt      NVARCHAR(50),
        EstrellasTxt NVARCHAR(50),
        LikesTxt     NVARCHAR(50),
        CompraTxt    NVARCHAR(50),
        Comentario   NVARCHAR(MAX)
    );

    INSERT INTO #Src
    SELECT TipoFuente, IdOrigen, FechaTxt, ClienteId, ClienteTipo, Producto,
           NotaTxt, EstrellasTxt, LikesTxt, CompraTxt, Comentario
    FROM (
        SELECT N'Encuesta' AS TipoFuente,
               CONCAT(N'ENC-', NumeroFila) AS IdOrigen,
               Fecha AS FechaTxt,
               CASE WHEN LTRIM(RTRIM(EmailCliente)) LIKE N'%_@_%._%'
                    THEN LOWER(LTRIM(RTRIM(EmailCliente))) END AS ClienteId,
               N'Email' AS ClienteTipo,
               LTRIM(RTRIM(Producto)) AS Producto,
               NotaGeneral AS NotaTxt,
               CAST(NULL AS NVARCHAR(50)) AS EstrellasTxt,
               CAST(NULL AS NVARCHAR(50)) AS LikesTxt,
               CAST(NULL AS NVARCHAR(50)) AS CompraTxt,
               Comentario,
               ROW_NUMBER() OVER (PARTITION BY NumeroFila ORDER BY FechaExtraccion DESC, IdStg DESC) AS rn
        FROM OpinionesAnalitica.dbo.Stg_Encuestas
    ) e WHERE rn = 1;

    INSERT INTO #Src
    SELECT TipoFuente, IdOrigen, FechaTxt, ClienteId, ClienteTipo, Producto,
           NotaTxt, EstrellasTxt, LikesTxt, CompraTxt, Comentario
    FROM (
        SELECT N'ResenaWeb' AS TipoFuente,
               CONCAT(N'RES-', IdResenaOrigen) AS IdOrigen,
               Fecha AS FechaTxt,
               NULLIF(LTRIM(RTRIM(Cliente)), N'') AS ClienteId,
               N'Nombre' AS ClienteTipo,
               LTRIM(RTRIM(Producto)) AS Producto,
               CAST(NULL AS NVARCHAR(50)) AS NotaTxt,
               Estrellas AS EstrellasTxt,
               CAST(NULL AS NVARCHAR(50)) AS LikesTxt,
               CompraVerificada AS CompraTxt,
               Comentario,
               ROW_NUMBER() OVER (PARTITION BY IdResenaOrigen ORDER BY FechaExtraccion DESC, IdStg DESC) AS rn
        FROM OpinionesAnalitica.dbo.Stg_ResenasWeb
    ) r WHERE rn = 1;

    INSERT INTO #Src
    SELECT TipoFuente, IdOrigen, FechaTxt, ClienteId, ClienteTipo, Producto,
           NotaTxt, EstrellasTxt, LikesTxt, CompraTxt, Comentario
    FROM (
        SELECT N'ComentarioSocial' AS TipoFuente,
               CONCAT(N'SOC-', IdExterno) AS IdOrigen,
               Fecha AS FechaTxt,
               NULLIF(LTRIM(RTRIM(UsuarioSocial)), N'') AS ClienteId,
               N'UsuarioSocial' AS ClienteTipo,
               LTRIM(RTRIM(Producto)) AS Producto,
               CAST(NULL AS NVARCHAR(50)) AS NotaTxt,
               CAST(NULL AS NVARCHAR(50)) AS EstrellasTxt,
               Likes AS LikesTxt,
               CAST(NULL AS NVARCHAR(50)) AS CompraTxt,
               Comentario,
               ROW_NUMBER() OVER (PARTITION BY IdExterno ORDER BY FechaExtraccion DESC, IdStg DESC) AS rn
        FROM OpinionesAnalitica.dbo.Stg_ComentariosSociales
    ) c WHERE rn = 1;

    /* ---- 2. Resolver claves de dimensiones y convertir tipos ---- */
    SELECT IDENTITY(INT, 1, 1) AS Id,
           s.TipoFuente,
           s.IdOrigen,
           fu.SK_Fuente,
           TRY_CONVERT(DATE, s.FechaTxt)       AS Fecha,
           df.SK_Fecha,
           ISNULL(dc.SK_Cliente, 0)            AS SK_Cliente,
           CASE WHEN NULLIF(s.Producto, N'') IS NULL THEN 0 ELSE dp.SK_Producto END AS SK_Producto,
           TRY_CAST(s.NotaTxt AS INT)          AS Nota,
           TRY_CAST(s.EstrellasTxt AS INT)     AS Estrellas,
           TRY_CAST(s.LikesTxt AS INT)         AS Likes,
           TRY_CAST(s.CompraTxt AS BIT)        AS CompraVerificada,
           LTRIM(RTRIM(s.Comentario))          AS Comentario,
           CAST(HASHBYTES('SHA2_256', LOWER(LTRIM(RTRIM(s.Comentario)))) AS BINARY(32)) AS HashComentario,
           CAST(NULL AS DECIMAL(4,2))          AS Puntaje,
           CAST(NULL AS NVARCHAR(20))          AS Clasificacion,
           CAST(NULL AS NVARCHAR(200))         AS Motivo
    INTO #Val
    FROM #Src s
    LEFT JOIN dbo.DimFuente  fu ON fu.TipoFuente = s.TipoFuente
    LEFT JOIN dbo.DimFecha   df ON df.Fecha = TRY_CONVERT(DATE, s.FechaTxt)
    LEFT JOIN dbo.DimCliente dc ON dc.Identificador = s.ClienteId AND dc.TipoIdentificador = s.ClienteTipo
    LEFT JOIN dbo.DimProducto dp ON dp.Producto = s.Producto;

    DECLARE @Total INT = (SELECT COUNT(*) FROM #Val);

    /* ---- 3. Omitir lo que ya esta cargado (no se reprocesa) ---- */
    DELETE v
    FROM #Val v
    WHERE EXISTS (SELECT 1 FROM dbo.FactOpiniones f
                  WHERE f.SK_Fuente = v.SK_Fuente AND f.IdOrigen = v.IdOrigen);

    DECLARE @YaCargadas INT = @Total - (SELECT COUNT(*) FROM #Val);

    /* ---- 4. Validaciones: motivo de rechazo ---- */
    UPDATE #Val
    SET Motivo = CASE
        WHEN Fecha IS NULL                      THEN N'Fecha invalida o vacia'
        WHEN SK_Fecha IS NULL                   THEN N'Fecha fuera del calendario de DimFecha'
        WHEN SK_Producto IS NULL                THEN N'Producto no existe en DimProducto'
        WHEN NULLIF(Comentario, N'') IS NULL    THEN N'Comentario vacio'
        WHEN TipoFuente = N'Encuesta'
             AND (Nota IS NULL OR Nota NOT BETWEEN 0 AND 10)       THEN N'Nota general fuera de rango (0-10)'
        WHEN TipoFuente = N'ResenaWeb'
             AND (Estrellas IS NULL OR Estrellas NOT BETWEEN 1 AND 5) THEN N'Estrellas fuera de rango (1-5)'
        WHEN TipoFuente = N'ComentarioSocial'
             AND (Likes IS NULL OR Likes < 0)                      THEN N'Likes invalidos'
        ELSE NULL END;

    /* ---- 5. Duplicados de contenido: dentro del lote ---- */
    UPDATE v
    SET Motivo = N'Opinion duplicada (mismo cliente, producto, fecha y comentario)'
    FROM #Val v
    JOIN (SELECT Id,
                 ROW_NUMBER() OVER (PARTITION BY SK_Fuente, SK_Cliente, SK_Producto, SK_Fecha, HashComentario
                                    ORDER BY Id) AS rn
          FROM #Val WHERE Motivo IS NULL) d ON d.Id = v.Id
    WHERE d.rn > 1;

    /* ---- 5b. Duplicados de contenido: contra lo ya cargado en el fact ---- */
    UPDATE v
    SET Motivo = N'Opinion duplicada (mismo cliente, producto, fecha y comentario)'
    FROM #Val v
    WHERE v.Motivo IS NULL
      AND EXISTS (SELECT 1 FROM dbo.FactOpiniones f
                  WHERE f.SK_Fuente = v.SK_Fuente AND f.SK_Cliente = v.SK_Cliente
                    AND f.SK_Producto = v.SK_Producto AND f.SK_Fecha = v.SK_Fecha
                    AND f.HashComentario = v.HashComentario);

    /* ---- 6. Medidas derivadas (solo filas validas) ---- */
    UPDATE #Val
    SET Puntaje = CASE TipoFuente
                      WHEN N'Encuesta'  THEN CAST(Nota AS DECIMAL(4,2))
                      WHEN N'ResenaWeb' THEN CAST(Estrellas * 2 AS DECIMAL(4,2))
                  END
    WHERE Motivo IS NULL;

    UPDATE #Val
    SET Clasificacion = CASE WHEN Puntaje IS NULL THEN N'Sin clasificar'
                             WHEN Puntaje >= 7    THEN N'Positiva'
                             WHEN Puntaje >= 4    THEN N'Neutra'
                             ELSE N'Negativa' END
    WHERE Motivo IS NULL;

    /* ---- 7. Registrar rechazados (sin repetir los ya registrados) ---- */
    INSERT INTO dbo.DW_Rechazados (TipoFuente, IdOrigen, Motivo)
    SELECT v.TipoFuente, v.IdOrigen, v.Motivo
    FROM #Val v
    WHERE v.Motivo IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.DW_Rechazados r
                      WHERE r.TipoFuente = v.TipoFuente AND r.IdOrigen = v.IdOrigen AND r.Motivo = v.Motivo);
    DECLARE @Rechazadas INT = @@ROWCOUNT;

    /* ---- 8. Cargar el fact con los registros validos y nuevos ---- */
    INSERT INTO dbo.FactOpiniones
        (SK_Fecha, SK_Cliente, SK_Producto, SK_Fuente, IdOrigen, NotaGeneral, Estrellas, Likes,
         PuntajeSatisfaccion, Clasificacion, CompraVerificada, LongitudComentario, HashComentario)
    SELECT SK_Fecha, SK_Cliente, SK_Producto, SK_Fuente, IdOrigen,
           CAST(Nota AS TINYINT), CAST(Estrellas AS TINYINT), Likes,
           Puntaje, Clasificacion, CompraVerificada, LEN(Comentario), HashComentario
    FROM #Val
    WHERE Motivo IS NULL;
    DECLARE @Cargadas INT = @@ROWCOUNT;

    INSERT INTO dbo.DW_LogCarga (Dimension, Insertados) VALUES (N'FactOpiniones', @Cargadas);
    INSERT INTO dbo.DW_LogCarga (Dimension, Insertados) VALUES (N'FactOpiniones_Rechazados', @Rechazadas);

    SELECT @Total AS FilasEnStaging, @YaCargadas AS YaCargadasOmitidas,
           @Cargadas AS CargadasAhora, @Rechazadas AS RechazadasAhora;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_CargarDataWarehouse
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dbo.usp_CargarDimensiones;
    EXEC dbo.usp_CargarFactOpiniones;
END
GO

/* =====================================================================
   EJECUCION Y VERIFICACION (capturas para las evidencias)
   ===================================================================== */
EXEC dbo.usp_CargarDataWarehouse;
GO

-- Conteos
SELECT 'FactOpiniones' AS Tabla, COUNT(*) AS Filas FROM dbo.FactOpiniones
UNION ALL SELECT 'DW_Rechazados', COUNT(*) FROM dbo.DW_Rechazados;

-- Bitacora
SELECT * FROM dbo.DW_LogCarga ORDER BY IdLog;

-- Rechazados por motivo
SELECT TipoFuente, Motivo, COUNT(*) AS Cantidad
FROM dbo.DW_Rechazados GROUP BY TipoFuente, Motivo ORDER BY TipoFuente, Cantidad DESC;

-- Cargados por fuente
SELECT fu.TipoFuente, COUNT(*) AS Cargados
FROM dbo.FactOpiniones f JOIN dbo.DimFuente fu ON fu.SK_Fuente = f.SK_Fuente
GROUP BY fu.TipoFuente;

-- Muestra del fact con sus dimensiones
SELECT TOP 20 f.SK_Opinion, fu.TipoFuente, d.Fecha, c.Identificador AS Cliente, p.Producto,
       f.NotaGeneral, f.Estrellas, f.Likes, f.PuntajeSatisfaccion, f.Clasificacion
FROM dbo.FactOpiniones f
JOIN dbo.DimFuente   fu ON fu.SK_Fuente   = f.SK_Fuente
JOIN dbo.DimFecha    d  ON d.SK_Fecha     = f.SK_Fecha
JOIN dbo.DimCliente  c  ON c.SK_Cliente   = f.SK_Cliente
JOIN dbo.DimProducto p  ON p.SK_Producto  = f.SK_Producto
ORDER BY f.SK_Opinion;

-- Cuadre: staging = cargados + rechazados (si staging tiene una sola carga)
SELECT (SELECT COUNT(*) FROM OpinionesAnalitica.dbo.Stg_Encuestas)
     + (SELECT COUNT(*) FROM OpinionesAnalitica.dbo.Stg_ResenasWeb)
     + (SELECT COUNT(*) FROM OpinionesAnalitica.dbo.Stg_ComentariosSociales) AS TotalStaging,
       (SELECT COUNT(*) FROM dbo.FactOpiniones) AS EnFact,
       (SELECT COUNT(*) FROM dbo.DW_Rechazados) AS Rechazados;
GO
