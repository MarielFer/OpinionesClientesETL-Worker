SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO
USE OpinionesClientesDW;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

PRINT '=============================================';
PRINT ' CARGA DE TABLAS DE HECHOS - DATA WAREHOUSE';
PRINT '=============================================';

BEGIN TRY

    ------------------------------------------------------------
    -- 1. EXTRAER Y UNIFICAR LOS REGISTROS DE LAS TRES FUENTES
    ------------------------------------------------------------

    CREATE TABLE #Origen
    (
        TablaOrigen       VARCHAR(20)   NOT NULL,
        IdRegistroOrigen  VARCHAR(10)   NOT NULL,
        IdFuenteOrigen    VARCHAR(10)   NULL,
        IdClienteOrigen   INT           NULL,
        IdProductoOrigen  INT           NOT NULL,
        Fecha             DATE          NOT NULL,
        Canal             NVARCHAR(50)  NOT NULL,
        Plataforma        NVARCHAR(100) NULL,
        IdClasificacion   TINYINT       NOT NULL,
        Comentario        NVARCHAR(MAX) NOT NULL,
        Puntaje           TINYINT       NULL
    );

    INSERT INTO #Origen
    SELECT
        'Opiniones',
        CONVERT(VARCHAR(10), IdOpinion),
        IdFuente,
        IdCliente,
        IdProducto,
        Fecha,
        N'Encuesta interna',
        N'No aplica',
        IdClasificacion,
        Comentario,
        PuntajeSatisfaccion
    FROM OpinionesClientesDB.dbo.Opiniones;

    INSERT INTO #Origen
    SELECT
        'ComentariosSociales',
        IdComentario,
        IdFuente,
        IdCliente,
        IdProducto,
        Fecha,
        N'Red social',
        Plataforma,
        IdClasificacion,
        Comentario,
        NULL
    FROM OpinionesClientesDB.dbo.ComentariosSociales;

    INSERT INTO #Origen
    SELECT
        'ResenasWeb',
        IdResena,
        IdFuente,
        IdCliente,
        IdProducto,
        Fecha,
        N'Reseña web',
        N'No aplica',
        IdClasificacion,
        Comentario,
        Rating
    FROM OpinionesClientesDB.dbo.ResenasWeb;

    PRINT 'Registros extraidos de las fuentes:';
    SELECT COUNT(*) AS TotalRegistrosOrigen FROM #Origen;

    ------------------------------------------------------------
    -- 2. VALIDAR QUE EXISTAN LAS DIMENSIONES NECESARIAS
    ------------------------------------------------------------

    IF EXISTS
    (
        SELECT 1
        FROM #Origen o
        LEFT JOIN dbo.DimFecha f
            ON f.Fecha = o.Fecha
        LEFT JOIN dbo.DimProducto p
            ON p.IdProductoOrigen = o.IdProductoOrigen
        LEFT JOIN dbo.DimClasificacion cl
            ON cl.IdClasificacion = o.IdClasificacion
        LEFT JOIN dbo.DimCanal ca
            ON ca.Canal = o.Canal
           AND ca.Plataforma = o.Plataforma
        LEFT JOIN dbo.DimCliente c
            ON c.IdClienteOrigen = o.IdClienteOrigen
        WHERE
            f.IdFecha IS NULL
            OR p.IdProductoDW IS NULL
            OR cl.IdClasificacion IS NULL
            OR ca.IdCanal IS NULL
            OR
            (
                o.IdClienteOrigen IS NOT NULL
                AND c.IdClienteDW IS NULL
            )
    )
    BEGIN
        THROW 50001,
            'Existen registros sin correspondencia en las dimensiones. No se realizo la carga.',
            1;
    END;

    PRINT 'Validacion de dimensiones completada correctamente.';

    ------------------------------------------------------------
    -- 3. PREPARAR LOS REGISTROS CON SUS CLAVES DIMENSIONALES
    ------------------------------------------------------------

    SELECT
        o.TablaOrigen,
        o.IdRegistroOrigen,
        o.IdFuenteOrigen,
        f.IdFecha,
        p.IdProductoDW,
        ISNULL(c.IdClienteDW, 0) AS IdClienteDW,
        ca.IdCanal,
        cl.IdClasificacion,
        o.Comentario,
        o.Puntaje,
        CAST(CASE WHEN o.IdClasificacion = 1 THEN 1 ELSE 0 END AS TINYINT)
            AS EsPositiva,
        CAST(CASE WHEN o.IdClasificacion = 2 THEN 1 ELSE 0 END AS TINYINT)
            AS EsNegativa,
        CAST(CASE WHEN o.IdClasificacion = 3 THEN 1 ELSE 0 END AS TINYINT)
            AS EsNeutra
    INTO #Candidatos
    FROM #Origen o
    INNER JOIN dbo.DimFecha f
        ON f.Fecha = o.Fecha
    INNER JOIN dbo.DimProducto p
        ON p.IdProductoOrigen = o.IdProductoOrigen
    LEFT JOIN dbo.DimCliente c
        ON c.IdClienteOrigen = o.IdClienteOrigen
    INNER JOIN dbo.DimCanal ca
        ON ca.Canal = o.Canal
       AND ca.Plataforma = o.Plataforma
    INNER JOIN dbo.DimClasificacion cl
        ON cl.IdClasificacion = o.IdClasificacion;

    ------------------------------------------------------------
    -- 4. INICIAR LA CARGA TRANSACCIONAL DE LOS HECHOS
    ------------------------------------------------------------

    BEGIN TRANSACTION;

    INSERT INTO dbo.FactOpinion
    (
        IdFecha,
        IdProductoDW,
        IdClienteDW,
        IdCanal,
        IdClasificacion,
        TablaOrigen,
        IdRegistroOrigen,
        IdFuenteOrigen,
        Comentario,
        Puntaje
    )
    SELECT
        c.IdFecha,
        c.IdProductoDW,
        c.IdClienteDW,
        c.IdCanal,
        c.IdClasificacion,
        c.TablaOrigen,
        c.IdRegistroOrigen,
        c.IdFuenteOrigen,
        c.Comentario,
        c.Puntaje
    FROM #Candidatos c
    WHERE NOT EXISTS
    (
        SELECT 1
        FROM dbo.FactOpinion fo
        WHERE fo.TablaOrigen = c.TablaOrigen
          AND fo.IdRegistroOrigen = c.IdRegistroOrigen
    );

    DECLARE @HechosInsertados INT = @@ROWCOUNT;

    PRINT 'Registros nuevos insertados en FactOpinion:';
    SELECT @HechosInsertados AS HechosInsertados;

    ------------------------------------------------------------
    -- 5. NORMALIZAR LOS COMENTARIOS PARA BUSCAR PALABRAS CLAVE
    ------------------------------------------------------------

    ALTER TABLE #Candidatos
    ADD ComentarioNormalizado NVARCHAR(MAX) NULL;

    UPDATE #Candidatos
    SET ComentarioNormalizado = LOWER(Comentario);

    DECLARE @Signos NVARCHAR(100) =
        N'.,;:!?¿¡()[]{}-/\|_''"“”‘’';

    DECLARE @Posicion INT = 1;

    WHILE @Posicion <= LEN(@Signos)
    BEGIN
        UPDATE #Candidatos
        SET ComentarioNormalizado =
            REPLACE(
                ComentarioNormalizado,
                SUBSTRING(@Signos, @Posicion, 1),
                N' '
            );

        SET @Posicion = @Posicion + 1;
    END;

    UPDATE #Candidatos
    SET ComentarioNormalizado =
        REPLACE(
            REPLACE(
                REPLACE(ComentarioNormalizado, CHAR(9), N' '),
                CHAR(10), N' '
            ),
            CHAR(13), N' '
        );

    WHILE EXISTS
    (
        SELECT 1
        FROM #Candidatos
        WHERE ComentarioNormalizado LIKE N'%  %'
    )
    BEGIN
        UPDATE #Candidatos
        SET ComentarioNormalizado =
            REPLACE(ComentarioNormalizado, N'  ', N' ');
    END;

    ------------------------------------------------------------
    -- 6. CARGAR LAS RELACIONES ENTRE OPINIONES Y PALABRAS CLAVE
    ------------------------------------------------------------

    INSERT INTO dbo.FactOpinionPalabra
    (
        IdOpinionDW,
        IdPalabra
    )
    SELECT DISTINCT
        fo.IdOpinionDW,
        pk.IdPalabra
    FROM #Candidatos c
    INNER JOIN dbo.FactOpinion fo
        ON fo.TablaOrigen = c.TablaOrigen
       AND fo.IdRegistroOrigen = c.IdRegistroOrigen
    INNER JOIN dbo.DimPalabraClave pk
        ON
        (
            N' ' + LTRIM(RTRIM(c.ComentarioNormalizado)) + N' '
        ) COLLATE Latin1_General_CI_AI
        LIKE
        (
            N'% ' + LTRIM(RTRIM(pk.Palabra)) + N' %'
        ) COLLATE Latin1_General_CI_AI
    WHERE NOT EXISTS
    (
        SELECT 1
        FROM dbo.FactOpinionPalabra fp
        WHERE fp.IdOpinionDW = fo.IdOpinionDW
          AND fp.IdPalabra = pk.IdPalabra
    );

    DECLARE @RelacionesInsertadas INT = @@ROWCOUNT;

    PRINT 'Relaciones nuevas insertadas en FactOpinionPalabra:';
    SELECT @RelacionesInsertadas AS RelacionesInsertadas;

    ------------------------------------------------------------
    -- 7. CONFIRMAR LA TRANSACCION
    ------------------------------------------------------------

    COMMIT TRANSACTION;

    PRINT '=============================================';
    PRINT ' CARGA DE HECHOS COMPLETADA CORRECTAMENTE';
    PRINT '=============================================';

    SELECT
        (SELECT COUNT(*) FROM dbo.FactOpinion)
            AS TotalFactOpinion,
        (SELECT COUNT(*) FROM dbo.FactOpinionPalabra)
            AS TotalFactOpinionPalabra;

    SELECT
        TablaOrigen,
        COUNT(*) AS TotalRegistros
    FROM dbo.FactOpinion
    GROUP BY TablaOrigen
    ORDER BY TablaOrigen;

END TRY
BEGIN CATCH

    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION;

    PRINT 'ERROR DURANTE LA CARGA DE HECHOS:';
    PRINT ERROR_MESSAGE();

    THROW;

END CATCH;
GO


