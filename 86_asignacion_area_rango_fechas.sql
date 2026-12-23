/* =========================================================================
   86 - Asignacion de personal a areas con rango de fechas

   Una persona puede estar parte del mes en un departamento y parte en otro
   (caso VILLANO OBREGON, junio 2025: DIP del 1 al 15 y DPCM del 16 al 30).

   1. proceso.TMD_ASIGNACION_AREA: fecInicio y fecFin, opcionales y dentro del
      periodo. Sin fechas la asignacion es de todo el mes y sigue siendo unica;
      con fechas puede haber varias que no se crucen, siempre de la Gerencia
      de Operaciones y con departamento.
   2. registro.TMD_PERIODO_EMPLEADO: codDepartamentoBase, el departamento de
      SPRING de quien tiene asignaciones por fechas.
   3. Funciones de los tramos del mes y de las horas de cada tramo. Las horas
      salen del registro por dia; las que solo estan en el registro mensual
      se reparten por los dias de cada tramo.
   4. proceso.VW_GASTO_PERSONAL_REPORTE (version del script 70) sin duplicar
      el gasto de quien tiene varias asignaciones.
   5. proceso.usp_Reporte_CostoLabor (version del script 84): una fila por
      tramo. El gasto se reparte por las horas registradas en cada uno
      (respuesta de Efrain, 22/12) y las horas de referencia del mes se
      comparan con el total de la persona. Sin fechas, nada cambia.
   6. Reportes de horas (version del script 84) por departamento de cada dia.
   7. Listar, Guardar y Replicar la asignacion, y el departamento del
      registro de horas. Replicar no copia las que tienen fechas.

   Requiere los scripts 70, 71, 80, 84 y 85.

   Idempotente.
   ========================================================================= */

USE [COSTO_LABOR];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO

IF COL_LENGTH('registro.TMD_PERIODO_EMPLEADO', 'flgAsignacion') IS NULL
    THROW 50194, 'Falta flgAsignacion en registro.TMD_PERIODO_EMPLEADO: ejecute antes el script 80.', 1;
GO

/* 1. Tabla de asignaciones */

IF COL_LENGTH('proceso.TMD_ASIGNACION_AREA', 'fecInicio') IS NULL
    ALTER TABLE proceso.TMD_ASIGNACION_AREA ADD fecInicio date NULL, fecFin date NULL;
GO

IF OBJECT_ID('proceso.CK_TMD_ASIGNACION_AREA_FECHAS') IS NULL
    ALTER TABLE proceso.TMD_ASIGNACION_AREA ADD CONSTRAINT CK_TMD_ASIGNACION_AREA_FECHAS CHECK (
        (fecInicio IS NULL AND fecFin IS NULL)
        OR (fecInicio IS NOT NULL AND fecFin IS NOT NULL AND codDepartamento IS NOT NULL AND fecInicio <= fecFin
            AND YEAR(fecInicio) = numAnio AND MONTH(fecInicio) = numMes
            AND YEAR(fecFin) = numAnio AND MONTH(fecFin) = numMes));
GO

-- Una por persona y periodo solo si es de todo el mes; los cruces de fechas
-- los valida usp_AsignacionArea_Guardar.
IF EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('proceso.TMD_ASIGNACION_AREA')
           AND name = 'UX_TMD_ASIGNACION_AREA_PERIODO' AND filter_definition NOT LIKE '%fecInicio%')
    DROP INDEX UX_TMD_ASIGNACION_AREA_PERIODO ON proceso.TMD_ASIGNACION_AREA;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('proceso.TMD_ASIGNACION_AREA')
               AND name = 'UX_TMD_ASIGNACION_AREA_PERIODO')
    CREATE UNIQUE NONCLUSTERED INDEX UX_TMD_ASIGNACION_AREA_PERIODO
        ON proceso.TMD_ASIGNACION_AREA (numAnio, numMes, idePersona) WHERE flgEstado = 1 AND fecInicio IS NULL;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('proceso.TMD_ASIGNACION_AREA')
               AND name = 'IX_TMD_ASIGNACION_AREA_FECHAS')
    CREATE NONCLUSTERED INDEX IX_TMD_ASIGNACION_AREA_FECHAS
        ON proceso.TMD_ASIGNACION_AREA (numAnio, numMes, idePersona, fecInicio) INCLUDE (fecFin, codDepartamento)
        WHERE flgEstado = 1;
GO

/* 2. Departamento de SPRING de quien tiene asignaciones por fechas */

IF COL_LENGTH('registro.TMD_PERIODO_EMPLEADO', 'codDepartamentoBase') IS NULL
    ALTER TABLE registro.TMD_PERIODO_EMPLEADO ADD codDepartamentoBase varchar(10) NULL;
GO

/* 3. Tramos del mes. TRAMO 0: los dias que no cubre ninguna asignacion. */

CREATE OR ALTER FUNCTION registro.ufn_TramosAsignacion (@numAnio int, @numMes int)
RETURNS TABLE
AS
RETURN
    SELECT idePersona AS ideEmpleado, ideAsignacionArea AS TRAMO, fecInicio, fecFin, codDepartamento,
           DATEDIFF(DAY, fecInicio, fecFin) + 1 AS DIAS
    FROM proceso.TMD_ASIGNACION_AREA
    WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1 AND fecInicio IS NOT NULL
    UNION ALL
    SELECT idePersona, 0, NULL, NULL, NULL,
           DAY(EOMONTH(DATEFROMPARTS(@numAnio, @numMes, 1))) - SUM(DATEDIFF(DAY, fecInicio, fecFin) + 1)
    FROM proceso.TMD_ASIGNACION_AREA
    WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1 AND fecInicio IS NOT NULL
    GROUP BY idePersona
    HAVING SUM(DATEDIFF(DAY, fecInicio, fecFin) + 1) < DAY(EOMONTH(DATEFROMPARTS(@numAnio, @numMes, 1)));
GO

-- Que parte (FACTOR) de cada registro mensual corresponde a cada tramo. Solo
-- quienes tienen asignaciones por fechas; por registro, los FACTOR suman 1.
CREATE OR ALTER FUNCTION registro.ufn_HorasPorTramo (@numAnio int, @numMes int)
RETURNS TABLE
AS
RETURN
    WITH mes AS (
        SELECT r.ideRegistroHorames, r.ideEmpleado, r.codProyecto, r.numHoras
        FROM registro.TMD_REGISTRO_HORAMES r
        WHERE r.numAnio = @numAnio AND r.numMes = @numMes AND r.flgEstado = 1 AND r.numHoras > 0
          AND EXISTS (SELECT 1 FROM proceso.TMD_ASIGNACION_AREA a
                      WHERE a.numAnio = @numAnio AND a.numMes = @numMes AND a.idePersona = r.ideEmpleado
                        AND a.flgEstado = 1 AND a.fecInicio IS NOT NULL)
    ),
    dia AS (
        SELECT d.ideEmpleado, d.codProyecto, ISNULL(a.ideAsignacionArea, 0) AS TRAMO, a.codDepartamento,
               SUM(CAST(d.numHoras AS float)) AS HORAS
        FROM registro.TMD_REGISTRO_HORADIA d
        LEFT JOIN proceso.TMD_ASIGNACION_AREA a
               ON a.numAnio = d.numAnio AND a.numMes = d.numMes AND a.idePersona = d.ideEmpleado
              AND a.flgEstado = 1 AND d.fecLabor BETWEEN a.fecInicio AND a.fecFin
        WHERE d.numAnio = @numAnio AND d.numMes = @numMes AND d.flgEstado = 1 AND d.numHoras > 0
        GROUP BY d.ideEmpleado, d.codProyecto, ISNULL(a.ideAsignacionArea, 0), a.codDepartamento
    )
    SELECT m.ideRegistroHorames, m.ideEmpleado, m.codProyecto, m.numHoras, d.TRAMO, d.codDepartamento,
           d.HORAS / SUM(d.HORAS) OVER (PARTITION BY m.ideRegistroHorames) AS FACTOR
    FROM mes m
    JOIN dia d ON d.ideEmpleado = m.ideEmpleado AND d.codProyecto = m.codProyecto
    UNION ALL
    SELECT m.ideRegistroHorames, m.ideEmpleado, m.codProyecto, m.numHoras, t.TRAMO, t.codDepartamento,
           CAST(t.DIAS AS float) / DAY(EOMONTH(DATEFROMPARTS(@numAnio, @numMes, 1)))
    FROM mes m
    JOIN registro.ufn_TramosAsignacion(@numAnio, @numMes) t ON t.ideEmpleado = m.ideEmpleado
    WHERE NOT EXISTS (SELECT 1 FROM dia d WHERE d.ideEmpleado = m.ideEmpleado AND d.codProyecto = m.codProyecto);
GO

/* 4. Gasto de personal */

CREATE OR ALTER VIEW proceso.VW_GASTO_PERSONAL_REPORTE
AS
SELECT  g.ideGastoPersonal, g.idePeriodo, g.voucherno, g.txtTipoGasto, g.voucherline,
        g.vendor, g.status, g.txtLocalName, g.localamount, g.idePersona, g.txtNombreCompleto,
        g.account, g.Documento,
        -- Script 70: sin la regla de cese del script 48.
        CAST(COALESCE(a.nomArea, b.AreaBase) AS varchar(200)) AS Area,
        g.Departamento, g.Cargo, g.CostCenter,
        g.CentroCostos, g.period, g.afe,
        g.fecCese, g.Area AS AreaSpring,
        CASE WHEN e.ideProyectoExcluido IS NULL THEN 0 ELSE 1 END AS flgProyectoExcluido,
        CASE WHEN v.ideApExcluido IS NULL THEN 0 ELSE 1 END AS flgApExcluido
FROM proceso.TMD_GASTO_PERSONAL g
INNER JOIN registro.TMC_PERIODO p ON p.idePeriodo = g.idePeriodo
-- Script 86: una fila por persona aunque tenga varias asignaciones por fechas
-- (todas son de la Gerencia de Operaciones), para no duplicar el gasto.
LEFT JOIN (
    SELECT numAnio, numMes, idePersona, MAX(nomArea) AS nomArea
    FROM proceso.TMD_ASIGNACION_AREA
    WHERE flgEstado = 1
    GROUP BY numAnio, numMes, idePersona
) a ON a.numAnio = p.numAnio AND a.numMes = p.numMes AND a.idePersona = g.vendor
-- Area mas frecuente de cada departamento en el periodo, segun SPRING.
LEFT JOIN (
    SELECT idePeriodo, Departamento, Area,
           ROW_NUMBER() OVER (PARTITION BY idePeriodo, Departamento
                              ORDER BY COUNT(DISTINCT vendor) DESC, Area) AS numOrden
    FROM proceso.TMD_GASTO_PERSONAL
    WHERE flgEstado = 1 AND Area <> '' AND Departamento <> ''
    GROUP BY idePeriodo, Departamento, Area
) d ON d.idePeriodo = g.idePeriodo AND d.Departamento = g.Departamento AND d.numOrden = 1
CROSS APPLY (SELECT COALESCE(NULLIF(g.Area, ''), d.Area) AS AreaBase) b
-- El indice unico de la tabla deja una sola fila activa por proyecto y periodo.
LEFT JOIN proceso.TMD_PROYECTO_EXCLUIDO e
       ON e.numAnio = p.numAnio AND e.numMes = p.numMes
      AND e.codProyecto = TRIM(g.afe) AND e.flgEstado = 1
-- Igual para el voucher: una sola fila activa por voucher y periodo.
LEFT JOIN proceso.TMD_AP_EXCLUIDO v
       ON v.numAnio = p.numAnio AND v.numMes = p.numMes
      AND v.codVoucher = TRIM(g.voucherno) AND v.flgEstado = 1
WHERE g.flgEstado = 1
  AND g.status = 'PR'
  AND g.account >= '62110010'
  AND g.account <= '65990070'
  AND g.account NOT IN (
      '63801400', '63801410', '63801420', '63801430', '63801440',
      '63801450', '63801460', '63801470', '63801480', '63801490',
      '63801500', '63801600', '63802070', '63802080', '63802085',
      '63802090', '63802095', '63803000', '63803005', '63803010',
      '63930040')
  AND g.afe IS NOT NULL
  AND g.CostCenter <> '0216';
GO

/* 5. Costo labor */

CREATE OR ALTER PROCEDURE proceso.usp_Reporte_CostoLabor
    @numAnio    int,
    @numMes     int,
    @codReporte varchar(40)
AS
BEGIN
    SET NOCOUNT ON;

    /* ------------------------------------------------ Reporte solicitado */
    DECLARE @reportes TABLE (codReporte sysname PRIMARY KEY, txtOrden nvarchar(400) NOT NULL);
    INSERT INTO @reportes (codReporte, txtOrden) VALUES
        ('BD_REP19_TOTAL',               N'voucherno, voucherline'),
        ('BD_REP19_FILTRADO',            N'voucherno, voucherline'),
        -- Los tipos de gasto agrupados por proyecto van al final.
        ('RESUMEN_GRAL_GASTO_PERSONAL',  N'CASE WHEN txtTipoGasto IN (SELECT nomTipoGasto FROM TIPOS_GASTO_PROYECTO) THEN 1 ELSE 0 END, txtTipoGasto, account'),
        ('GASTOS_PERSONAL',              N'txtNombreCompleto, vendor'),
        ('DETALLE_GASTO_PERSONAL',       N'txtNombreCompleto'),
        ('RESUMEN_GASTO_PERSONAL',       N'GERENCIA'),
        ('RESUMEN_COSTO_LABOR',          N'CORE'),
        ('BD_DISTRIBUCION_COMPENSACION', N'txtCategoria, Proyecto, voucherno'),
        ('DISTRIBUCION_COMPENSACION',    N'FUENTE, PROYECTO'),
        ('HH_POR_PROYECTO',              N'CASE DEPARTAMENTO WHEN ''DGO'' THEN 1 WHEN ''DIP'' THEN 2 WHEN ''DPCM'' THEN 3 WHEN ''RRCC'' THEN 4 WHEN ''GO'' THEN 5 ELSE 6 END, '
                                         + N'CASE NIVEL WHEN ''GERENTE'' THEN 0 WHEN ''JEFE'' THEN 1 WHEN ''ADMINISTRATIVO'' THEN 2 ELSE 3 END, COLABORADOR'),
        ('COEFICIENTES',                 N'CASE DEPARTAMENTO WHEN ''DGO'' THEN 1 WHEN ''DIP'' THEN 2 WHEN ''DPCM'' THEN 3 WHEN ''RRCC'' THEN 4 WHEN ''GO'' THEN 5 ELSE 6 END, '
                                         + N'CASE NIVEL WHEN ''GERENTE'' THEN 0 WHEN ''JEFE'' THEN 1 WHEN ''ADMINISTRATIVO'' THEN 2 ELSE 3 END, COLABORADOR'),
        ('RELACION_GO',                  N'CASE DPTO WHEN ''DGO'' THEN 1 WHEN ''DIP'' THEN 2 WHEN ''DPCM'' THEN 3 WHEN ''RRCC'' THEN 4 WHEN ''GO'' THEN 5 ELSE 6 END, '
                                         + N'DPTO, PERSONAL'),
        -- Script 73: hojas de trabajo del contador, en el orden de su libro.
        ('DISTRIBUCION_MO_CALCULO',      N'CASE FUENTE WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3 WHEN ''TUCARI'' THEN 4 '
                                         + N'WHEN ''TUQUIAR'' THEN 5 WHEN ''PROINVERSION'' THEN 7 WHEN ''SIN DISTRIBUIR'' THEN 8 ELSE 6 END, FUENTE, PROYECTOS'),
        ('DISTRIBUCION_MO_RESUMEN',      N'CASE FUENTE WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3 WHEN ''TUCARI'' THEN 4 '
                                         + N'WHEN ''TUQUIAR'' THEN 5 WHEN ''PROINVERSION'' THEN 7 WHEN ''SIN DISTRIBUIR'' THEN 8 ELSE 6 END, FUENTE, PROYECTOS'),
        ('DISTRIBUCION_GO',              N'CASE FUENTE WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3 WHEN ''TUCARI'' THEN 4 '
                                         + N'WHEN ''TUQUIAR'' THEN 5 WHEN ''PROINVERSION'' THEN 7 WHEN ''SIN DISTRIBUIR'' THEN 8 ELSE 6 END, FUENTE, PROYECTOS'),
        ('TOTAL_COSTO_LABOR',           N'CASE FUENTE WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3 WHEN ''TUCARI'' THEN 4 '
                                         + N'WHEN ''TUQUIAR'' THEN 5 WHEN ''PROINVERSION'' THEN 7 WHEN ''SIN DISTRIBUIR'' THEN 8 ELSE 6 END, PROYECTOS'),
        ('INCONSISTENCIAS',              N'TIPO, COLABORADOR, PROYECTO'),
        -- HU-009, HU-010 y HU-012 (script 41).
        ('GASTO_OPERATIVO_DEPARTAMENTO', N'CASE FUENTE WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3 WHEN ''TUCARI'' THEN 4 '
                                         + N'WHEN ''TUQUIAR'' THEN 5 WHEN ''PROINVERSION'' THEN 7 WHEN ''SIN DISTRIBUIR'' THEN 8 ELSE 6 END, FUENTE, CODIGO'),
        ('INCIDENCIA_GASTO_OPERATIVO',   N'ORDEN'),
        ('RESOLUCION_COSTO_LABOR',       N'CASE FUENTE WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3 WHEN ''TUCARI'' THEN 4 '
                                         + N'WHEN ''TUQUIAR'' THEN 5 WHEN ''PROINVERSION'' THEN 7 WHEN ''SIN DISTRIBUIR'' THEN 8 ELSE 6 END, PROYECTO');

    DECLARE @cte sysname, @orden nvarchar(400);
    SELECT @cte = codReporte, @orden = txtOrden
    FROM @reportes
    WHERE codReporte = UPPER(LTRIM(RTRIM(@codReporte)));

    IF @cte IS NULL
    BEGIN
        DECLARE @mensaje nvarchar(200) = CONCAT(N'El reporte ', ISNULL(@codReporte, N'(vacio)'), N' no existe.');
        THROW 50040, @mensaje, 1;
    END

    IF @cte = 'RELACION_GO' AND DB_ID('BD_SPRING') IS NULL
        THROW 50147, 'La base de datos BD_SPRING no esta disponible: la hoja RELACION_GO lee el documento de SPRING.', 1;

    /* ------------------------------------------------------- Parametros */
    DECLARE @idePeriodo bigint = (SELECT idePeriodo FROM registro.TMC_PERIODO
                                  WHERE numAnio = @numAnio AND numMes = @numMes);

    DECLARE @porcentajes TABLE (codigo varchar(30) PRIMARY KEY, valor decimal(14,4) NULL);
    INSERT INTO @porcentajes (codigo, valor)
    SELECT txtCodigoConfiguracion, TRY_CAST(txtParametro AS decimal(14,4))
    FROM general.TG_CONFIGURACION
    WHERE flgEstado = 1
      AND txtCodigoConfiguracion IN ('DIST_GIP', 'DIST_GO', 'PORC_GG_CORE1', 'PORC_GG_CORE2', 'PORC_COMPENSACION',
                                     'DIST_GO_GESTION_OBRAS', 'DIST_GO_ING_PROYECTOS', 'DIST_GO_POST_CIERRE',
                                     'DIST_GO_REL_COMUNITARIAS', 'PORC_GO_DGO', 'PORC_GO_DIP', 'PORC_GO_DPCM', 'PORC_GO_RRCC');

    DECLARE @porcDistGip      decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'DIST_GIP');
    DECLARE @porcDistGo       decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'DIST_GO');
    DECLARE @porcGerenteCore1 decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_GG_CORE1');
    DECLARE @porcGerenteCore2 decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_GG_CORE2');
    DECLARE @porcCompensacion decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_COMPENSACION');

    -- Areas de apoyo por departamento: la misma distribucion de la HU-002.
    DECLARE @porcEscDgo  decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'DIST_GO_GESTION_OBRAS');
    DECLARE @porcEscDip  decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'DIST_GO_ING_PROYECTOS');
    DECLARE @porcEscDpcm decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'DIST_GO_POST_CIERRE');
    DECLARE @porcEscRrcc decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'DIST_GO_REL_COMUNITARIAS');

    -- Gasto operativo por departamento (HU-009 CA-02).
    DECLARE @porcGoDgo  decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_GO_DGO');
    DECLARE @porcGoDip  decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_GO_DIP');
    DECLARE @porcGoDpcm decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_GO_DPCM');
    DECLARE @porcGoRrcc decimal(14,4) = (SELECT valor FROM @porcentajes WHERE codigo = 'PORC_GO_RRCC');

    DECLARE @horasReferencia decimal(14,4) = (SELECT CAST(numParametro AS decimal(14,4)) FROM general.TG_CONFIGURACION
                                              WHERE txtCodigoConfiguracion = 'HORAS_MES_REFERENCIA' AND flgEstado = 1);

    -- Script 62: con el indicador activo el calculo toma todas las horas
    -- registradas, no solo las que la jefatura dejo CONFORME. Sin
    -- parametrizacion del periodo, o con el indicador nulo, exige validacion.
    -- Script 63: por debajo de este total del mes el trabajador entra al listado.
    DECLARE @horasMinimas decimal(14,4) = ISNULL((SELECT CAST(numParametro AS decimal(14,4))
                                                  FROM general.TG_CONFIGURACION
                                                  WHERE txtCodigoConfiguracion = 'HORAS_MINIMAS_INCONSISTENCIA'
                                                    AND flgEstado = 1), 160);

    DECLARE @flgSinValidacion bit = ISNULL((SELECT TOP (1) CAST(CASE WHEN flgHorasSinValidacion = 1 THEN 1 ELSE 0 END AS bit)
                                            FROM registro.TMC_PARAMETRO
                                            WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1), 0);

    -- Un porcentaje ausente daria montos en cero que parecen correctos.
    IF @porcDistGip IS NULL OR @porcDistGo IS NULL OR @porcGerenteCore1 IS NULL
       OR @porcGerenteCore2 IS NULL OR @porcCompensacion IS NULL
       OR @porcEscDgo IS NULL OR @porcEscDip IS NULL OR @porcEscDpcm IS NULL OR @porcEscRrcc IS NULL
       OR @porcGoDgo IS NULL OR @porcGoDip IS NULL OR @porcGoDpcm IS NULL OR @porcGoRrcc IS NULL
        THROW 50041, 'Faltan porcentajes del costo labor en general.TG_CONFIGURACION (DIST_*, PORC_GG_*, PORC_GO_* o PORC_COMPENSACION).', 1;

    IF ISNULL(@horasReferencia, 0) <= 0
        THROW 50042, 'Falta HORAS_MES_REFERENCIA en general.TG_CONFIGURACION: debe ser mayor a cero.', 1;

    /* --------------------------- Compensacion del periodo (script 68) */
    -- Se lee una sola vez de la vista y se guarda en una tabla temporal, que
    -- la cadena de CTE usa en lugar de la vista. Con el filtro de vouchers
    -- excluidos (script 67) dentro de la consulta unica, SQL Server no llega a
    -- armar el plan (error 8623) o tarda minutos. El sp_executesql de abajo
    -- ve esta tabla porque se ejecuta dentro de este mismo procedimiento.
    SELECT c.period, c.DescripcionLocal, c.Proyecto, ISNULL(c.Monto, 0) AS Monto, c.englishname,
           c.txtCategoria, c.Account, c.voucherno, c.vendor, c.invoice
    INTO #BD_DISTRIBUCION_COMPENSACION
    FROM proceso.VW_DISTRIBUCION_COMPENSACION_REPORTE c
    WHERE c.idePeriodo = @idePeriodo;

    /* ------------------------ Sueldo basico del periodo (script 72) */
    -- El de SPRING guardado al procesar. Un periodo procesado antes del
    -- script 72 no lo tiene: toma el actual de SPRING, si esta disponible.
    -- El ISNULL evita el aviso de nulos en el MAX, que llegaria al backend.
    SELECT g.vendor AS ideEmpleado, NULLIF(MAX(ISNULL(g.numSueldoBasico, -1)), -1) AS numSueldoBasico
    INTO #SUELDO_PERIODO
    FROM proceso.TMD_GASTO_PERSONAL g
    WHERE g.idePeriodo = @idePeriodo AND g.flgEstado = 1 AND g.vendor IS NOT NULL
    GROUP BY g.vendor;

    IF DB_ID('BD_SPRING') IS NOT NULL AND EXISTS (SELECT 1 FROM #SUELDO_PERIODO WHERE numSueldoBasico IS NULL)
        EXEC sp_executesql N'
            UPDATE s
            SET s.numSueldoBasico = em.SueldoActualLocal
            FROM #SUELDO_PERIODO s
            JOIN BD_SPRING.dbo.EmpleadoMast em ON em.Empleado = s.ideEmpleado
            WHERE s.numSueldoBasico IS NULL;';

    /* ------------------- Personal y costo por persona (script 73) */
    -- EMPLEADOS y COSTO_EMPLEADO se calculan una vez, abajo, y la cadena de CTE
    -- los lee de estas tablas. Como CTE se volvian a calcular en cada
    -- referencia, y con las hojas de distribucion la consulta compilaba mucho
    -- mas lento.
    CREATE TABLE #EMPLEADOS (
        ideEmpleado             int           NOT NULL,
        -- Script 86: la asignacion por fechas (ideAsignacionArea); 0, el resto.
        TRAMO                   bigint        NOT NULL,
        nomEmpleado             varchar(250)  NULL,
        Cargo                   varchar(200)  NULL,
        codDepartamento         varchar(10)   NULL,
        codNivel                varchar(20)   NULL,
        codDepartamentoAsignado varchar(10)   NULL,
        Area                    varchar(200)  NULL,
        Departamento            varchar(200)  NULL,
        Documento               varchar(30)   NULL,
        numRemuneracionBasica   decimal(18,2) NULL,
        -- Script 86: parte del gasto de la persona que toca a este tramo.
        FACTOR                  float         NOT NULL DEFAULT (1),
        PRIMARY KEY (ideEmpleado, TRAMO));

    CREATE TABLE #COSTO_EMPLEADO (
        vendor int   NOT NULL PRIMARY KEY,
        COSTO  float NULL);

    /* ---------------- Asignaciones con rango de fechas (script 86) */
    -- Solo de quienes tienen asignaciones por fechas: que parte de las horas de
    -- cada proyecto cae en cada tramo, y las horas y los dias de cada tramo.
    SELECT f.ideEmpleado, f.TRAMO,
           CASE WHEN LEN(f.codProyecto) = 6 THEN CONCAT('000000', f.codProyecto) ELSE f.codProyecto END AS codClave,
           SUM(CAST(f.numHoras AS float) * f.FACTOR) AS HORAS
    INTO #HORAS_TRAMO
    FROM registro.ufn_HorasPorTramo(@numAnio, @numMes) f
    GROUP BY f.ideEmpleado, f.TRAMO,
             CASE WHEN LEN(f.codProyecto) = 6 THEN CONCAT('000000', f.codProyecto) ELSE f.codProyecto END;

    SELECT ideEmpleado, codClave, TRAMO,
           HORAS / SUM(HORAS) OVER (PARTITION BY ideEmpleado, codClave) AS FACTOR
    INTO #FACTOR_HORAS
    FROM #HORAS_TRAMO;

    SELECT t.ideEmpleado, t.TRAMO, t.DIAS, ISNULL(h.HORAS, 0) AS HORAS,
           -- Dias sin asignacion y sin horas de quien si registro en los demas.
           CASE WHEN t.TRAMO = 0 AND ISNULL(h.HORAS, 0) = 0
                     AND SUM(ISNULL(h.HORAS, 0)) OVER (PARTITION BY t.ideEmpleado) > 0
                THEN 1 ELSE 0 END AS flgSinHoras
    INTO #TRAMO_PERIODO
    FROM registro.ufn_TramosAsignacion(@numAnio, @numMes) t
    LEFT JOIN (SELECT ideEmpleado, TRAMO, SUM(HORAS) AS HORAS FROM #HORAS_TRAMO GROUP BY ideEmpleado, TRAMO) h
           ON h.ideEmpleado = t.ideEmpleado AND h.TRAMO = t.TRAMO;

    /* --------------------------------------------- Cadena de CTE comun */
    DECLARE @sql nvarchar(max) = N'
WITH GASTO_PERIODO AS (
    SELECT g.voucherno, g.txtTipoGasto, g.voucherline, g.vendor, g.status, g.txtLocalName,
           ISNULL(g.localamount, 0) AS localamount, g.idePersona, g.txtNombreCompleto, g.account,
           g.Documento, g.Area, g.Departamento, g.Cargo, g.CostCenter, g.CentroCostos, g.period,
           -- La fecha de cese de SPRING no trae hora.
           g.afe AS codProyecto, CAST(g.fecCese AS date) AS FechaCese, g.flgProyectoExcluido,
           g.flgApExcluido, g.AreaSpring,
           -- Proveedor: quien no es empleado (sin registro en EmpleadoMast o sin
           -- puesto en HR_PuestoEmpresa), no quien tiene el area vacia.
           CASE WHEN NULLIF(TRIM(g.Cargo), '''') IS NULL THEN 1 ELSE 0 END AS flgProveedor
    -- Correcciones 27/09: los filtros que antes aplicaba la extraccion.
    FROM proceso.VW_GASTO_PERSONAL_REPORTE g
    WHERE g.idePeriodo = @idePeriodo
),

-- Todas las lineas del periodo, tambien las de proyectos y vouchers
-- excluidos: es la hoja BD_REP19_TOTAL. Script 70: con el area de SPRING,
-- sin asignacion del Contador ni relleno.
BD_REP19_TOTAL AS (
    SELECT voucherno, txtTipoGasto, voucherline, vendor, status, txtLocalName, localamount,
           idePersona, txtNombreCompleto, account, Documento, AreaSpring AS Area, Departamento, Cargo,
           CostCenter, CentroCostos, period, codProyecto, FechaCese
    FROM GASTO_PERIODO
),

-- Lo que entra al costo labor: sin las lineas de proyectos excluidos del
-- periodo (proceso.TMD_PROYECTO_EXCLUIDO). Los cuadros que siguen leen esta.
GASTO_CALCULO AS (
    SELECT *
    FROM GASTO_PERIODO
    WHERE flgProyectoExcluido = 0 AND flgApExcluido = 0
),

-- Las mismas columnas que BD_REP19_TOTAL, pero solo lo que entra al costo
-- labor: asi el usuario ve que vouchers alimentan las hojas que siguen.
BD_REP19_FILTRADO AS (
    SELECT voucherno, txtTipoGasto, voucherline, vendor, status, txtLocalName, localamount,
           idePersona, txtNombreCompleto, account, Documento, Area, Departamento, Cargo,
           CostCenter, CentroCostos, period, codProyecto, FechaCese
    FROM GASTO_CALCULO
),

-- Tipos de gasto vigentes para el periodo, como en el procesamiento: los del
-- periodo o los del ultimo anterior que tenga; sin ninguno anterior, los mas antiguos.
TIPOS_GASTO_PROYECTO AS (
    SELECT t.nomTipoGasto
    FROM proceso.TMC_TIPO_GASTO t
    WHERE t.flgEstado = 1 AND t.codAgrupacion = ''PROYECTO''
      AND t.numAnio * 100 + t.numMes = COALESCE(
          (SELECT MAX(numAnio * 100 + numMes) FROM proceso.TMC_TIPO_GASTO
           WHERE flgEstado = 1 AND numAnio * 100 + numMes <= @numAnio * 100 + @numMes),
          (SELECT MIN(numAnio * 100 + numMes) FROM proceso.TMC_TIPO_GASTO WHERE flgEstado = 1))
),

-- Al final (ver el orden del reporte), los tipos agrupados por proyecto con lo
-- de los proyectos excluidos: no entra al costo labor, pero se muestra.
RESUMEN_GRAL_GASTO_PERSONAL AS (
    SELECT txtTipoGasto, txtLocalName, account, SUM(localamount) AS TOTAL
    FROM (
        SELECT txtTipoGasto, txtLocalName, account, localamount
        FROM GASTO_CALCULO
        UNION ALL
        SELECT txtTipoGasto, txtLocalName, account, localamount
        FROM GASTO_PERIODO
        WHERE flgProyectoExcluido = 1
          AND txtTipoGasto IN (SELECT nomTipoGasto FROM TIPOS_GASTO_PROYECTO)
    ) l
    GROUP BY txtTipoGasto, txtLocalName, account
    -- Script 70: sin las cuentas que suman cero.
    HAVING ROUND(SUM(localamount), 2) <> 0
),

-- Correcciones 27/09: personal de los grupos de gasto no recuperable del
-- periodo (script 33). Su gasto se muestra aparte y no se reparte por proyecto.
GRUPOS_PERSONA AS (
    SELECT gp.idePersona, MAX(g.nomGrupo) AS nomGrupo
    FROM proceso.TMD_GRUPO_NO_RECUPERABLE_PERSONA gp
    JOIN proceso.TMC_GRUPO_NO_RECUPERABLE g
      ON g.ideGrupoNoRecuperable = gp.ideGrupoNoRecuperable AND g.flgEstado = 1
    WHERE g.numAnio = @numAnio AND g.numMes = @numMes AND gp.flgEstado = 1
    GROUP BY gp.idePersona
),

-- Proveedores: su gasto se reparte entre todos como OTROS. Si el contador los
-- puso en un grupo de gasto no recuperable, quedan fuera.
TOTAL_PROVEEDORES AS (
    SELECT CAST(ISNULL(SUM(localamount), 0) AS decimal(14,4)) AS TOTAL
    FROM GASTO_CALCULO
    WHERE txtTipoGasto = ''Gasto de Personal'' AND flgProveedor = 1
      AND vendor NOT IN (SELECT idePersona FROM GRUPOS_PERSONA)
),

TOTAL_SUELDOS_Y_SALARIOS AS (
    SELECT CAST(ISNULL(SUM(localamount), 0) AS decimal(14,4)) AS TOTAL
    FROM GASTO_CALCULO
    WHERE txtTipoGasto = ''Gasto de Personal'' AND account = ''62110010''
),

TOTAL_ASIGNACION_FAMILIAR AS (
    SELECT CAST(ISNULL(SUM(localamount), 0) AS decimal(14,4)) AS TOTAL
    FROM GASTO_CALCULO
    WHERE txtTipoGasto = ''Gasto de Personal'' AND account = ''62200010''
),

-- Siglas de gerencia del Excel del contador, a partir de HR_Division.DescripcionLarga.
GERENCIAS AS (
    -- CAST: sin el, el tipo sale de las siglas (varchar(3)) y una division fuera de la lista se trunca.
    SELECT Area, CAST(Gerencia AS varchar(200)) AS Gerencia
    FROM (VALUES (''GERENCIA DE ADMINISTRACION Y FINANZAS'', ''GAF''),
                 (''GERENCIA GENERAL'',                      ''GG''),
                 (''GERENCIA DE INVERSION PRIVADA'',         ''GIP''),
                 (''GERENCIA LEGAL'',                        ''GL''),
                 (''GERENCIA DE OPERACIONES'',               ''GO''),
                 (''OFICINA DE CONTROL INSTITUCIONAL'',      ''OCI''),
                 -- El contador la suma a la Gerencia General (Excel de enero 2025).
                 (''OFICINA DE PLANEAMIENTO Y MEJORA CONTINUA'', ''GG'')) AS g(Area, Gerencia)
),

-- Mano de obra por trabajador. OTROS reparte el gasto de los proveedores en
-- proporcion a (sueldos + asignacion familiar) de cada uno; el proveedor no
-- tiene fila propia: su gasto ya esta en OTROS.
DETALLE_BASE AS (
    SELECT r.vendor, r.txtNombreCompleto, r.Documento, r.Area, r.Departamento,
        COALESCE(ge.Gerencia, r.Area) AS Gerencia,
        r.Cargo,
        CAST(SUM(CASE WHEN account = ''62110010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS SUELDOS_Y_SALARIOS,
        CAST(SUM(CASE WHEN account = ''62140010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS GRATIFICACIONES,
        CAST(SUM(CASE WHEN account = ''62150010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS VACACIONES,
        CAST(SUM(CASE WHEN account = ''62200010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS ASIGNACION_FAMILIAR,
        CAST(SUM(CASE WHEN account = ''62710010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS REGIMEN_DE_PRESTACIONES_DE_SALUD,
        CAST(SUM(CASE WHEN account = ''62750010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS SEGUROS_PARTICULARES_DE_SALUD_EPS_Y_OTROS_PARTIC,
        CAST(SUM(CASE WHEN account = ''62910010'' THEN localamount ELSE 0 END) AS decimal(14,4)) AS COMPENSACION_POR_TIEMPO_DE_SERVICIO
    FROM GASTO_CALCULO r
    LEFT JOIN GERENCIAS ge ON ge.Area = r.Area
    WHERE r.txtTipoGasto = ''Gasto de Personal'' AND r.flgProveedor = 0
    GROUP BY r.vendor, r.txtNombreCompleto, r.Documento, r.Area, r.Departamento, COALESCE(ge.Gerencia, r.Area), r.Cargo
),

-- Hoja GASTOS_PERSONAL: el gasto de personal por persona y cuenta, antes de
-- repartir el de los proveedores en OTROS. Una columna por cuenta del periodo.
-- Script 70: sin las personas de total cero ni las cuentas en cero para
-- todas ellas (una cuenta de neto cero con montos que se compensan entre
-- personas se queda, para no cambiar el total de cada fila).
CUENTAS_GASTO_PERSONAL AS (
    SELECT account, LEFT(CONCAT(account, '' '', MAX(txtLocalName)), 128) AS CUENTA
    FROM (
        SELECT account, MAX(txtLocalName) AS txtLocalName, SUM(localamount) AS monto
        FROM GASTO_CALCULO
        WHERE txtTipoGasto = ''Gasto de Personal''
        GROUP BY account, vendor, txtNombreCompleto, Documento, Area, Departamento, Cargo
    ) p
    GROUP BY account
    HAVING MAX(ABS(ROUND(monto, 2))) > 0
),

GASTOS_PERSONAL_BASE AS (
    SELECT vendor, txtNombreCompleto, Documento, Area, Departamento, Cargo, CUENTA, localamount
    FROM (
        SELECT r.vendor, r.txtNombreCompleto, r.Documento, r.Area, r.Departamento, r.Cargo,
               c.CUENTA, r.localamount,
               -- Total de la fila del PIVOT.
               SUM(r.localamount) OVER (PARTITION BY r.vendor, r.txtNombreCompleto, r.Documento,
                                                     r.Area, r.Departamento, r.Cargo) AS totalPersona
        FROM GASTO_CALCULO r
        JOIN CUENTAS_GASTO_PERSONAL c ON c.account = r.account
        WHERE r.txtTipoGasto = ''Gasto de Personal''
    ) b
    WHERE ROUND(totalPersona, 2) <> 0
),

DETALLE_GASTO_PERSONAL AS (
    SELECT d.*,
        CAST(ISNULL((d.SUELDOS_Y_SALARIOS + d.ASIGNACION_FAMILIAR) * pr.TOTAL
             / NULLIF(ss.TOTAL + af.TOTAL, 0), 0) AS decimal(14,4)) AS OTROS
    FROM DETALLE_BASE d
    CROSS JOIN TOTAL_PROVEEDORES pr
    CROSS JOIN TOTAL_SUELDOS_Y_SALARIOS ss
    CROSS JOIN TOTAL_ASIGNACION_FAMILIAR af
),

DETALLE_CON_GRUPO AS (
    SELECT d.vendor, d.Gerencia, gp.nomGrupo,
        CAST(d.SUELDOS_Y_SALARIOS + d.GRATIFICACIONES + d.VACACIONES + d.ASIGNACION_FAMILIAR
               + d.REGIMEN_DE_PRESTACIONES_DE_SALUD + d.SEGUROS_PARTICULARES_DE_SALUD_EPS_Y_OTROS_PARTIC
               + d.COMPENSACION_POR_TIEMPO_DE_SERVICIO + d.OTROS AS decimal(14,4)) AS TOTAL
    FROM DETALLE_GASTO_PERSONAL d
    LEFT JOIN GRUPOS_PERSONA gp ON gp.idePersona = d.vendor
),

-- Resumen por gerencia. MONTO es lo recuperable, que es lo que se reparte;
-- TOTAL suma ademas los grupos de gasto no recuperable. El reporte
-- RESUMEN_GASTO_PERSONAL lo muestra con una columna por grupo.
RESUMEN_GERENCIA AS (
    SELECT Gerencia AS GERENCIA,
        CAST(SUM(CASE WHEN nomGrupo IS NULL THEN TOTAL ELSE 0 END) AS decimal(14,4)) AS MONTO,
        CAST(SUM(TOTAL) AS decimal(14,4)) AS TOTAL
    FROM DETALLE_CON_GRUPO
    GROUP BY Gerencia
),

-- El Gerente General titular o el encargado: "GERENTE GENERAL" solo o seguido
-- de un parentesis, como "GERENTE GENERAL (E)". No entra un cargo que solo
-- empieza igual, como "GERENTE GENERAL - GERENTE LEGAL (E)".
TOTAL_GERENTE_GENERAL AS (
    SELECT CAST(ISNULL(SUM(SUELDOS_Y_SALARIOS + GRATIFICACIONES + VACACIONES + ASIGNACION_FAMILIAR
               + REGIMEN_DE_PRESTACIONES_DE_SALUD + SEGUROS_PARTICULARES_DE_SALUD_EPS_Y_OTROS_PARTIC
               + COMPENSACION_POR_TIEMPO_DE_SERVICIO + OTROS), 0) AS decimal(14,4)) AS TOTAL
    FROM DETALLE_GASTO_PERSONAL
    WHERE (TRIM(Cargo) = ''GERENTE GENERAL''
           OR TRIM(Cargo) LIKE ''GERENTE GENERAL (%''
           OR TRIM(Cargo) LIKE ''GERENTE GENERAL(%'')
      AND Gerencia = ''GG''
      AND vendor NOT IN (SELECT idePersona FROM GRUPOS_PERSONA)
),

-- Areas de apoyo sin el Gerente General, que se reparte aparte.
TOTAL_AREAS_APOYO AS (
    SELECT CAST(ISNULL((SELECT SUM(MONTO) FROM RESUMEN_GERENCIA
                        WHERE GERENCIA IN (''GAF'', ''GG'', ''GL'', ''OCI'')), 0)
                - (SELECT TOTAL FROM TOTAL_GERENTE_GENERAL) AS decimal(14,4)) AS TOTAL
),

TOTAL_PRECORES_GG AS (
    SELECT CAST(TOTAL * @porcGerenteCore1 / 100 AS decimal(14,4)) AS PRE_CORE_1,
           CAST(TOTAL * @porcGerenteCore2 / 100 AS decimal(14,4)) AS PRE_CORE_2
    FROM TOTAL_GERENTE_GENERAL
),

TOTAL_PRECORES_APOYO AS (
    SELECT CAST(TOTAL * ISNULL(@porcDistGip, 0) / 100 AS decimal(14,4)) AS PRE_CORE_1,
           CAST(TOTAL * ISNULL(@porcDistGo, 0) / 100 AS decimal(14,4)) AS PRE_CORE_2
    FROM TOTAL_AREAS_APOYO
),

TOTAL_GASTO_OPERATIVO AS (
    SELECT CAST(ISNULL(SUM(localamount), 0) AS decimal(14,4)) AS TOTAL
    FROM GASTO_CALCULO
    WHERE txtTipoGasto = ''Gasto Operativo''
),

BD_DISTRIBUCION_COMPENSACION AS (
    SELECT c.period, c.DescripcionLocal, c.Proyecto, c.Monto, c.englishname,
           c.txtCategoria, c.Account, c.voucherno, c.vendor, c.invoice
    FROM #BD_DISTRIBUCION_COMPENSACION c
),

DISTRIBUCION_COMPENSACION AS (
    SELECT txtCategoria AS FUENTE,
           CONCAT(RIGHT(Proyecto, 6), ''-'', englishname) AS PROYECTO,
           SUM(Monto) AS MONTO,
           CAST(SUM(Monto) * @porcCompensacion / 100 AS decimal(14,4)) AS COMPENSACION
    FROM BD_DISTRIBUCION_COMPENSACION
    GROUP BY txtCategoria, Proyecto, englishname
),

TOTAL_COMPENSACION AS (
    SELECT CAST(ISNULL(SUM(COMPENSACION), 0) AS decimal(14,4)) AS TOTAL
    FROM DISTRIBUCION_COMPENSACION
),

RESUMEN_CORES AS (
    SELECT ''CORE 1'' AS CORE,
        ISNULL((SELECT SUM(MONTO) FROM RESUMEN_GERENCIA WHERE GERENCIA = ''GIP''), 0)
            + (SELECT PRE_CORE_1 FROM TOTAL_PRECORES_GG)
            + (SELECT PRE_CORE_1 FROM TOTAL_PRECORES_APOYO) AS GASTO_PERSONAL,
        (SELECT TOTAL FROM TOTAL_GASTO_OPERATIVO) * ISNULL(@porcDistGip, 0) / 100 AS GASTO_OPERATIVO,
        CAST(0 AS decimal(14,4)) AS COMPENSACION
    UNION ALL
    SELECT ''CORE 2'',
        ISNULL((SELECT SUM(MONTO) FROM RESUMEN_GERENCIA WHERE GERENCIA = ''GO''), 0)
            + (SELECT PRE_CORE_2 FROM TOTAL_PRECORES_GG)
            + (SELECT PRE_CORE_2 FROM TOTAL_PRECORES_APOYO),
        (SELECT TOTAL FROM TOTAL_GASTO_OPERATIVO) * ISNULL(@porcDistGo, 0) / 100,
        (SELECT TOTAL FROM TOTAL_COMPENSACION)
),

RESUMEN_COSTO_LABOR AS (
    SELECT CORE,
           CAST(GASTO_PERSONAL AS decimal(14,4)) AS GASTO_PERSONAL,
           CAST(GASTO_OPERATIVO AS decimal(14,4)) AS GASTO_OPERATIVO,
           CAST(COMPENSACION AS decimal(14,4)) AS COMPENSACION
    FROM RESUMEN_CORES
    -- El periodo sin procesar no debe mostrar dos filas en cero.
    WHERE @idePeriodo IS NOT NULL
),

/* ------------------------------------------------------------------------
   Reparto por proyecto (reportes 8 y 9). Ver la cabecera del script.
   ------------------------------------------------------------------------ */
-- Correcciones 27/09: los colaboradores son los del gasto de personal del
-- periodo, y el cargo define departamento y nivel con proceso.ufn_ClasificarCargo
-- (script 32). Quien no clasifica no entra al HH por proyecto.
PERSONAL_PERIODO AS (
    SELECT vendor AS ideEmpleado, MAX(txtNombreCompleto) AS nomEmpleado,
           MAX(Area) AS Area, MAX(Departamento) AS Departamento, MAX(Cargo) AS Cargo,
           MAX(Documento) AS Documento
    FROM GASTO_CALCULO
    WHERE txtTipoGasto = ''Gasto de Personal'' AND vendor IS NOT NULL
    GROUP BY vendor
    -- Script 74: quien tiene gasto neto cero en el periodo (un cargo y su
    -- extorno) no trabajo ese mes y no entra al HH por proyecto.
    HAVING SUM(localamount) <> 0
),

-- Script 71: lo que el Contador registro para la persona en el periodo.
-- Script 86: una fila por tramo si la asignacion tiene fechas; los dias que
-- ninguna cubre van en el tramo 0, con los datos de SPRING.
ASIGNACION_PERIODO AS (
    SELECT idePersona, CASE WHEN fecInicio IS NULL THEN 0 ELSE ideAsignacionArea END AS TRAMO,
           codDepartamento, codNivel, txtPuesto, numRemuneracionBasica, 0 AS flgSinHoras
    FROM proceso.TMD_ASIGNACION_AREA
    WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1
    UNION ALL
    SELECT ideEmpleado, TRAMO, NULL, NULL, NULL, NULL, flgSinHoras
    FROM #TRAMO_PERIODO
    WHERE TRAMO = 0
),

-- Script 71: el departamento y el nivel de la asignacion mandan; si no los
-- trae, se clasifica con el puesto asignado o, sin el, con el cargo de SPRING.
-- El area ya viene con la de la asignacion (VW_GASTO_PERSONAL_REPORTE).
EMPLEADOS_PERIODO AS (
    SELECT p.ideEmpleado, ISNULL(a.TRAMO, 0) AS TRAMO, p.nomEmpleado, b.Cargo,
           COALESCE(a.codDepartamento, c.codDepartamento) AS codDepartamento,
           COALESCE(a.codNivel, c.codNivel) AS codNivel,
           a.codDepartamento AS codDepartamentoAsignado,
           p.Area, p.Departamento, p.Documento, a.numRemuneracionBasica
    FROM PERSONAL_PERIODO p
    LEFT JOIN ASIGNACION_PERIODO a ON a.idePersona = p.ideEmpleado
    CROSS APPLY (SELECT COALESCE(a.txtPuesto, p.Cargo) AS Cargo) b
    CROSS APPLY proceso.ufn_ClasificarCargo(p.Area, p.Departamento, b.Cargo) c
    WHERE @idePeriodo IS NOT NULL
      AND NOT (ISNULL(a.flgSinHoras, 0) = 1 AND ISNULL(c.codNivel, ''SUBORDINADO'') = ''SUBORDINADO'')
),

-- Script 73: EMPLEADOS_PERIODO se calcula una vez y se guarda en #EMPLEADOS.
EMPLEADOS AS (
    SELECT ideEmpleado, TRAMO, nomEmpleado, Cargo, codDepartamento, codNivel, codDepartamentoAsignado,
           Area, Departamento, Documento, numRemuneracionBasica, FACTOR
    FROM #EMPLEADOS
),

-- Fuente de cada proyecto: la Categorizacion de proyectos (script 37) vigente
-- para el periodo, la misma que usa el procesamiento: la del periodo o la del
-- ultimo anterior que tenga; sin ninguna anterior, la mas antigua. Antes salia
-- de proceso.TMC_PROYECTO_FUENTE, que ya no se usa (decision del 13/10).
CATEGORIZACION_VIGENTE AS (
    SELECT COALESCE(
        (SELECT TOP (1) numAnio * 100 + numMes FROM proceso.TMC_CATEGORIA_PROYECTO
         WHERE flgEstado = 1 AND numAnio * 100 + numMes <= @numAnio * 100 + @numMes
         ORDER BY numAnio DESC, numMes DESC),
        (SELECT TOP (1) numAnio * 100 + numMes FROM proceso.TMC_CATEGORIA_PROYECTO
         WHERE flgEstado = 1
         ORDER BY numAnio, numMes)) AS PERIODO
),

PROYECTO_FUENTE AS (
    SELECT d.codProyecto AS codClave, d.codProyecto, c.codCategoria AS codFuente, d.nomProyecto
    FROM proceso.TMD_CATEGORIA_PROYECTO_DETALLE d
    JOIN proceso.TMC_CATEGORIA_PROYECTO c
      ON c.ideCategoriaProyecto = d.ideCategoriaProyecto AND c.flgEstado = 1
    CROSS JOIN CATEGORIZACION_VIGENTE v
    WHERE d.flgEstado = 1 AND d.numAnio * 100 + d.numMes = v.PERIODO
),

-- Correcciones 27/09: las columnas del HH por proyecto son los proyectos de la
-- distribucion de compensacion, tengan o no horas.
PROYECTOS_COMPENSACION AS (
    SELECT Proyecto AS codClave, MAX(englishname) AS nomProyecto, MAX(txtCategoria) AS FUENTE
    FROM BD_DISTRIBUCION_COMPENSACION
    WHERE Proyecto IS NOT NULL
    GROUP BY Proyecto
),

-- HU-008 CA-02: solo los meses que la jefatura dejo CONFORME. Script 81: de
-- todos los proyectos, esten o no en la distribucion de compensacion.
-- El reparto encadena divisiones: se calcula en float, como el Excel, y se
-- redondea solo al final. Con decimal se truncaban centesimos por proyecto.
HORAS_VALIDADAS AS (
    SELECT r.ideEmpleado, CASE WHEN LEN(r.codProyecto) = 6 THEN CONCAT(''000000'', r.codProyecto) ELSE r.codProyecto END AS codClave, MAX(r.nomProyecto) AS nomProyecto,
           CAST(SUM(r.numHoras) AS float) AS HORAS
    FROM registro.TMD_REGISTRO_HORAMES r
    JOIN registro.VW_REGISTRO_HORAMES_ESTADO v
      ON v.ideEmpleado = r.ideEmpleado AND v.numAnio = r.numAnio AND v.numMes = r.numMes
     AND (@flgSinValidacion = 1 OR v.codEstadoValidacion = ''CONFORME'')
    WHERE r.numAnio = @numAnio AND r.numMes = @numMes AND r.flgEstado = 1 AND r.numHoras > 0
      AND @idePeriodo IS NOT NULL
    GROUP BY r.ideEmpleado, CASE WHEN LEN(r.codProyecto) = 6 THEN CONCAT(''000000'', r.codProyecto) ELSE r.codProyecto END
),

-- Script 81: las columnas del HH por proyecto son los proyectos de la
-- compensacion y los que tienen horas validadas.
PROYECTOS_HH_BASE AS (
    SELECT codClave, nomProyecto, FUENTE FROM PROYECTOS_COMPENSACION
    UNION ALL
    SELECT codClave, MAX(nomProyecto), NULL
    FROM HORAS_VALIDADAS
    WHERE codClave NOT IN (SELECT codClave FROM PROYECTOS_COMPENSACION)
    GROUP BY codClave
),

PROYECTOS_HH AS (
    SELECT pc.codClave,
           -- El codigo corto, como en el Excel; el completo si otro proyecto de la
           -- lista comparte los ultimos seis digitos, para que no se confundan.
           LEFT(CONCAT(CASE WHEN COUNT(*) OVER (PARTITION BY RIGHT(pc.codClave, 6)) > 1
                            THEN pc.codClave ELSE RIGHT(pc.codClave, 6) END,
                       ''-'', COALESCE(pf.nomProyecto, pc.nomProyecto)), 120) AS PROYECTO,
           CASE COALESCE(pf.codFuente, pc.FUENTE) WHEN ''FA'' THEN 1 WHEN ''PAR'' THEN 2 WHEN ''28E'' THEN 3
                WHEN ''TUCARI'' THEN 4 WHEN ''TUQUIAR'' THEN 5 ELSE 6 END AS ORDEN_FUENTE
    FROM PROYECTOS_HH_BASE pc
    LEFT JOIN PROYECTO_FUENTE pf ON pf.codClave = pc.codClave
),

-- Script 86: las horas de cada proyecto en cada tramo. Sin asignacion por
-- fechas, todas en el tramo 0.
HORAS_TRAMO AS (
    SELECT h.ideEmpleado, ISNULL(f.TRAMO, 0) AS TRAMO, h.codClave, h.HORAS * ISNULL(f.FACTOR, 1) AS HORAS
    FROM HORAS_VALIDADAS h
    LEFT JOIN #FACTOR_HORAS f ON f.ideEmpleado = h.ideEmpleado AND f.codClave = h.codClave
),

-- HORAS_PERSONA, las del mes en todos sus tramos: las de referencia se
-- comparan con ellas, no con las de cada tramo.
HORAS_EMPLEADO AS (
    SELECT t.ideEmpleado, t.TRAMO, t.HORAS_EJECUTADAS, p.HORAS_PERSONA
    FROM (SELECT ideEmpleado, TRAMO, SUM(HORAS) AS HORAS_EJECUTADAS
          FROM HORAS_TRAMO GROUP BY ideEmpleado, TRAMO) t
    JOIN (SELECT ideEmpleado, SUM(HORAS) AS HORAS_PERSONA
          FROM HORAS_VALIDADAS GROUP BY ideEmpleado) p ON p.ideEmpleado = t.ideEmpleado
),

COSTO_EMPLEADO_PERIODO AS (
    SELECT vendor,
        CAST(SUM(SUELDOS_Y_SALARIOS + GRATIFICACIONES + VACACIONES + ASIGNACION_FAMILIAR
            + REGIMEN_DE_PRESTACIONES_DE_SALUD + SEGUROS_PARTICULARES_DE_SALUD_EPS_Y_OTROS_PARTIC
            + COMPENSACION_POR_TIEMPO_DE_SERVICIO + OTROS) AS float) AS COSTO
    FROM DETALLE_GASTO_PERSONAL
    -- El gasto no recuperable no se reparte por proyecto.
    WHERE vendor NOT IN (SELECT idePersona FROM GRUPOS_PERSONA)
    GROUP BY vendor
),

-- Script 73: como EMPLEADOS, desde #COSTO_EMPLEADO.
-- Script 86: el gasto de la persona repartido entre sus tramos.
COSTO_EMPLEADO AS (
    SELECT c.vendor, e.TRAMO, c.COSTO * e.FACTOR AS COSTO
    FROM #COSTO_EMPLEADO c
    JOIN #EMPLEADOS e ON e.ideEmpleado = c.vendor
),

-- Excel "HH por proyecto 2", columnas CD a CF y una por proyecto: el
-- subordinado con horas validadas reparte sus horas ajustadas (las
-- ejecutadas, o las de referencia si trabajo menos) con su coeficiente de la
-- hoja 1 (horas del proyecto / horas ejecutadas).
HORAS_AJUSTADAS AS (
    SELECT e.ideEmpleado, e.TRAMO, e.codDepartamento, h.codClave,
        CASE WHEN he.HORAS_PERSONA >= @horasReferencia THEN he.HORAS_PERSONA
             ELSE CAST(@horasReferencia AS float) END * h.HORAS / he.HORAS_PERSONA AS HORAS
    FROM EMPLEADOS e
    JOIN HORAS_EMPLEADO he ON he.ideEmpleado = e.ideEmpleado AND he.TRAMO = e.TRAMO
    JOIN HORAS_TRAMO h ON h.ideEmpleado = e.ideEmpleado AND h.TRAMO = e.TRAMO
    WHERE e.codNivel = ''SUBORDINADO''
),

-- Script 72: remuneracion basica de la asignacion del periodo o, sin ella, el
-- sueldo basico de SPRING del periodo.
SUELDO_BASE AS (
    SELECT e.ideEmpleado, e.TRAMO, CAST(COALESCE(e.numRemuneracionBasica, s.numSueldoBasico) AS float) AS SUELDO
    FROM EMPLEADOS e
    LEFT JOIN #SUELDO_PERIODO s ON s.ideEmpleado = e.ideEmpleado
),

-- Excel "HH por proyecto 2", columnas CI a CL: aporte = horas ejecutadas /
-- horas de referencia x remuneracion; peso = aporte / suma del departamento.
-- Si nadie del departamento tiene remuneracion, pesan solo las horas.
PESO_SUBORDINADO AS (
    SELECT ideEmpleado, TRAMO, codDepartamento, HORAS_EJECUTADAS, SUELDO, APORTE,
        ISNULL(APORTE / NULLIF(SUM(APORTE) OVER (PARTITION BY codDepartamento), 0),
               HORAS_EJECUTADAS / SUM(HORAS_EJECUTADAS) OVER (PARTITION BY codDepartamento)) AS PESO
    FROM (
        SELECT e.ideEmpleado, e.TRAMO, e.codDepartamento, he.HORAS_EJECUTADAS, s.SUELDO,
            he.HORAS_EJECUTADAS / CAST(@horasReferencia AS float)
                * CASE WHEN s.SUELDO > 0 THEN s.SUELDO ELSE 0 END AS APORTE
        FROM EMPLEADOS e
        JOIN HORAS_EMPLEADO he ON he.ideEmpleado = e.ideEmpleado AND he.TRAMO = e.TRAMO
        LEFT JOIN SUELDO_BASE s ON s.ideEmpleado = e.ideEmpleado AND s.TRAMO = e.TRAMO
        WHERE e.codNivel = ''SUBORDINADO'' AND e.codDepartamento IN (''DGO'', ''DIP'', ''DPCM'', ''RRCC'')
    ) a
),

-- Excel: fila del departamento (la del JEFE), la suma de las horas ajustadas
-- de sus subordinados por su peso (SUMPRODUCT con la columna CL).
HORAS_JEFE AS (
    SELECT a.codDepartamento, a.codClave, SUM(a.HORAS * p.PESO) AS HORAS
    FROM HORAS_AJUSTADAS a
    JOIN PESO_SUBORDINADO p ON p.ideEmpleado = a.ideEmpleado AND p.TRAMO = a.TRAMO
    GROUP BY a.codDepartamento, a.codClave
),

-- El coeficiente del jefe es el del departamento: reparte tambien al
-- Gerente General, las areas de apoyo y el gasto operativo de cada uno.
PROPORCION_DEPARTAMENTO AS (
    SELECT codDepartamento, codClave,
        HORAS / NULLIF(SUM(HORAS) OVER (PARTITION BY codDepartamento), 0) AS PROPORCION
    FROM HORAS_JEFE
),

-- Excel "Distribucion MO (Calculo)", fila 88: participacion de cada
-- departamento en el gasto de personal de los cuatro. El gerente va en la fila GO.
COSTO_DEPARTAMENTO AS (
    SELECT e.codDepartamento, SUM(c.COSTO) AS COSTO
    FROM EMPLEADOS e
    JOIN COSTO_EMPLEADO c ON c.vendor = e.ideEmpleado AND c.TRAMO = e.TRAMO
    WHERE e.codDepartamento IN (''DGO'', ''DIP'', ''DPCM'', ''RRCC'') AND e.codNivel <> ''GERENTE''
    GROUP BY e.codDepartamento
),

-- Excel: fila "Total GO", la de cada departamento por esa participacion.
HORAS_GERENCIA AS (
    SELECT j.codClave, SUM(j.HORAS * cd.COSTO / NULLIF(t.COSTO, 0)) AS HORAS
    FROM HORAS_JEFE j
    JOIN COSTO_DEPARTAMENTO cd ON cd.codDepartamento = j.codDepartamento
    CROSS JOIN (SELECT SUM(COSTO) AS COSTO FROM COSTO_DEPARTAMENTO) t
    GROUP BY j.codClave
),

-- Horas de cada colaborador por proyecto, las de la pestania 4. El Excel
-- copia la fila del departamento en la del jefe y los administrativos, y la
-- fila GO en la del gerente y el personal de la gerencia; el subordinado de la
-- gerencia sin horas validadas, que el sistema no distingue del
-- administrativo, tambien la toma.
-- Script 73: GRUPO es el departamento con el que su gasto va a
-- DISTRIBUCION_MO_CALCULO; GO, el gerente y el personal de la gerencia.
HORAS_COLABORADOR AS (
    SELECT ideEmpleado, TRAMO, codClave, HORAS,
           CASE WHEN codDepartamento IN (''DGO'', ''DIP'', ''DPCM'', ''RRCC'') THEN codDepartamento ELSE ''GO'' END AS GRUPO
    FROM HORAS_AJUSTADAS
    UNION ALL
    SELECT e.ideEmpleado, e.TRAMO, j.codClave, j.HORAS, e.codDepartamento
    FROM EMPLEADOS e
    JOIN HORAS_JEFE j ON j.codDepartamento = e.codDepartamento
    WHERE e.codNivel IN (''JEFE'', ''ADMINISTRATIVO'')
    UNION ALL
    SELECT e.ideEmpleado, e.TRAMO, g.codClave, g.HORAS, ''GO''
    FROM EMPLEADOS e
    CROSS JOIN HORAS_GERENCIA g
    WHERE e.codNivel = ''GERENTE''
       OR (e.codDepartamento = ''GO'' AND e.codNivel IN (''JEFE'', ''ADMINISTRATIVO''))
       OR (e.codDepartamento = ''GO'' AND e.codNivel = ''SUBORDINADO''
           AND NOT EXISTS (SELECT 1 FROM HORAS_EMPLEADO he WHERE he.ideEmpleado = e.ideEmpleado AND he.TRAMO = e.TRAMO))
),

-- Coeficiente de cada colaborador: sus horas del proyecto / su total. El
-- subordinado de un departamento sin horas validadas no tiene fila en la
-- pestania 4, pero su gasto se reparte con el coeficiente de su departamento.
PROPORCION_EMPLEADO AS (
    SELECT ideEmpleado, TRAMO, codClave,
           HORAS / NULLIF(SUM(HORAS) OVER (PARTITION BY ideEmpleado, TRAMO), 0) AS PROPORCION, GRUPO
    FROM HORAS_COLABORADOR
    UNION ALL
    SELECT e.ideEmpleado, e.TRAMO, pd.codClave, pd.PROPORCION, e.codDepartamento
    FROM EMPLEADOS e
    JOIN PROPORCION_DEPARTAMENTO pd ON pd.codDepartamento = e.codDepartamento
    WHERE e.codNivel = ''SUBORDINADO''
      AND NOT EXISTS (SELECT 1 FROM HORAS_EMPLEADO he WHERE he.ideEmpleado = e.ideEmpleado AND he.TRAMO = e.TRAMO)
),

-- Script 73: por departamento, para DISTRIBUCION_MO_CALCULO.
MO_OPERACIONES_DEPARTAMENTO AS (
    SELECT pe.codClave, pe.GRUPO AS codDepartamento, SUM(pe.PROPORCION * c.COSTO) AS MONTO
    FROM PROPORCION_EMPLEADO pe
    JOIN COSTO_EMPLEADO c ON c.vendor = pe.ideEmpleado AND c.TRAMO = pe.TRAMO
    GROUP BY pe.codClave, pe.GRUPO
),

MO_OPERACIONES AS (
    SELECT codClave, SUM(MONTO) AS MONTO
    FROM MO_OPERACIONES_DEPARTAMENTO
    GROUP BY codClave
),

-- Excel: columna S de "Distribucion MO (Calculo)", promedio simple de los cuatro departamentos.
MO_GERENTE_GENERAL AS (
    SELECT pd.codClave, SUM(pd.PROPORCION) / 4 * CAST(MAX(gg.PRE_CORE_2) AS float) AS MONTO
    FROM PROPORCION_DEPARTAMENTO pd
    CROSS JOIN TOTAL_PRECORES_GG gg
    GROUP BY pd.codClave
),

PORCENTAJES_DEPARTAMENTO AS (
    SELECT codDepartamento, PORC_APOYO, PORC_OPERATIVO
    FROM (VALUES (''DGO'',  @porcEscDgo,  @porcGoDgo),
                 (''DIP'',  @porcEscDip,  @porcGoDip),
                 (''DPCM'', @porcEscDpcm, @porcGoDpcm),
                 (''RRCC'', @porcEscRrcc, @porcGoRrcc)) AS d(codDepartamento, PORC_APOYO, PORC_OPERATIVO)
),

-- Script 73: por departamento, para DISTRIBUCION_MO_CALCULO.
MO_AREAS_APOYO_DEPARTAMENTO AS (
    SELECT pd.codClave, pd.codDepartamento,
           pd.PROPORCION * CAST(a.TOTAL AS float) * CAST(pc.PORC_APOYO AS float) / 100 AS MONTO
    FROM PROPORCION_DEPARTAMENTO pd
    JOIN PORCENTAJES_DEPARTAMENTO pc ON pc.codDepartamento = pd.codDepartamento
    CROSS JOIN TOTAL_AREAS_APOYO a
),

MO_AREAS_APOYO AS (
    SELECT codClave, SUM(MONTO) AS MONTO
    FROM MO_AREAS_APOYO_DEPARTAMENTO
    GROUP BY codClave
),

GASTO_OPERATIVO_PROYECTO AS (
    SELECT pd.codClave, SUM(pd.PROPORCION * CAST(g.TOTAL AS float) * CAST(pc.PORC_OPERATIVO AS float) / 100) AS MONTO
    FROM PROPORCION_DEPARTAMENTO pd
    JOIN PORCENTAJES_DEPARTAMENTO pc ON pc.codDepartamento = pd.codDepartamento
    CROSS JOIN TOTAL_GASTO_OPERATIVO g
    GROUP BY pd.codClave
),

COMPENSACION_PROYECTO AS (
    SELECT Proyecto AS codClave, MAX(txtCategoria) AS FUENTE, MAX(englishname) AS nomProyecto,
           CAST(SUM(Monto) * @porcCompensacion / 100 AS float) AS MONTO
    FROM BD_DISTRIBUCION_COMPENSACION
    GROUP BY Proyecto
),

COSTO_POR_PROYECTO AS (
    SELECT codClave, SUM(MO) AS MO, SUM(GOP) AS GOP, SUM(COMP) AS COMP
    FROM (
        SELECT codClave, MONTO AS MO, CAST(0 AS float) AS GOP, CAST(0 AS float) AS COMP FROM MO_OPERACIONES
        UNION ALL SELECT codClave, MONTO, 0, 0 FROM MO_GERENTE_GENERAL
        UNION ALL SELECT codClave, MONTO, 0, 0 FROM MO_AREAS_APOYO
        UNION ALL SELECT codClave, 0, MONTO, 0 FROM GASTO_OPERATIVO_PROYECTO
        UNION ALL SELECT codClave, 0, 0, MONTO FROM COMPENSACION_PROYECTO
    ) x
    GROUP BY codClave
),

NOMBRES_HORAS AS (
    SELECT codClave, MAX(nomProyecto) AS nomProyecto
    FROM HORAS_VALIDADAS
    GROUP BY codClave
),

-- Lo del CORE 2 que no llego a ningun proyecto: departamentos sin horas
-- validadas o personal sin departamento. Antes se perdia sin aviso y la mano de
-- obra salia en cero (observacion del 27/09: compensacion igual al total).
SIN_DISTRIBUIR AS (
    SELECT CAST(r.GASTO_PERSONAL - ISNULL(t.MO, 0) AS decimal(14,4)) AS MO,
           CAST(r.GASTO_OPERATIVO - ISNULL(t.GOP, 0) AS decimal(14,4)) AS GOP
    FROM RESUMEN_COSTO_LABOR r
    CROSS JOIN (SELECT SUM(MO) AS MO, SUM(GOP) AS GOP FROM COSTO_POR_PROYECTO) t
    WHERE r.CORE = ''CORE 2''
),

TOTAL_COSTO_LABOR AS (
    SELECT COALESCE(pf.codFuente, cp.FUENTE, ''SIN FUENTE'') AS FUENTE,
           c.codClave AS CODIGO,
           CONCAT(CASE WHEN COUNT(*) OVER (PARTITION BY RIGHT(c.codClave, 6)) > 1
                       THEN c.codClave ELSE RIGHT(c.codClave, 6) END,
                  ''-'', COALESCE(pf.nomProyecto, cp.nomProyecto, nh.nomProyecto)) AS PROYECTOS,
           CAST(c.MO AS decimal(14,4)) AS MANO_DE_OBRA,
           CAST(c.GOP AS decimal(14,4)) AS GASTO_OPERATIVO,
           CAST(c.COMP AS decimal(14,4)) AS COMPENSACION
    FROM COSTO_POR_PROYECTO c
    LEFT JOIN PROYECTO_FUENTE pf ON pf.codClave = c.codClave
    LEFT JOIN COMPENSACION_PROYECTO cp ON cp.codClave = c.codClave
    LEFT JOIN NOMBRES_HORAS nh ON nh.codClave = c.codClave
    WHERE c.MO <> 0 OR c.GOP <> 0 OR c.COMP <> 0
    UNION ALL
    -- Lo de la Linea Core 1: personal GIP y las partes Core 1 del Gerente General y del apoyo.
    SELECT ''PROINVERSION'', NULL, ''PROINVERSION'', GASTO_PERSONAL, GASTO_OPERATIVO, COMPENSACION
    FROM RESUMEN_COSTO_LABOR
    WHERE CORE = ''CORE 1''
    UNION ALL
    SELECT ''SIN DISTRIBUIR'', NULL, ''SIN DISTRIBUIR (FALTAN HORAS VALIDADAS)'', MO, GOP, CAST(0 AS decimal(14,4))
    FROM SIN_DISTRIBUIR
    WHERE ABS(MO) >= 0.01 OR ABS(GOP) >= 0.01
),

/* ------------------------------------------------------------------------
   HU-009: gasto operativo por proyecto y departamento. Cada departamento de
   la Gerencia de Operaciones reparte su porcentaje del gasto operativo con
   la misma proporcion de horas del costo labor; la parte de la GIP (Linea
   Core 1) va a PROINVERSION. Se listan todos los proyectos de la
   distribucion de compensacion, aunque no tengan gasto.
   ------------------------------------------------------------------------ */
GO_DEPARTAMENTO_PROYECTO AS (
    SELECT pd.codClave, pd.codDepartamento,
           pd.PROPORCION * CAST(g.TOTAL AS float) * CAST(pc.PORC_OPERATIVO AS float) / 100 AS MONTO
    FROM PROPORCION_DEPARTAMENTO pd
    JOIN PORCENTAJES_DEPARTAMENTO pc ON pc.codDepartamento = pd.codDepartamento
    CROSS JOIN TOTAL_GASTO_OPERATIVO g
),

GO_PIVOTE AS (
    SELECT codClave,
           SUM(CASE WHEN codDepartamento = ''DGO''  THEN MONTO ELSE 0 END) AS DGO,
           SUM(CASE WHEN codDepartamento = ''DIP''  THEN MONTO ELSE 0 END) AS DIP,
           SUM(CASE WHEN codDepartamento = ''DPCM'' THEN MONTO ELSE 0 END) AS DPCM,
           SUM(CASE WHEN codDepartamento = ''RRCC'' THEN MONTO ELSE 0 END) AS RRCC
    FROM GO_DEPARTAMENTO_PROYECTO
    GROUP BY codClave
),

GO_PROYECTOS AS (
    SELECT codClave FROM PROYECTOS_COMPENSACION
    UNION
    SELECT codClave FROM GO_PIVOTE
),

GASTO_OPERATIVO_DEPARTAMENTO AS (
    SELECT COALESCE(pf.codFuente, cp.FUENTE, ''SIN FUENTE'') AS FUENTE,
           p.codClave AS CODIGO,
           CONCAT(CASE WHEN COUNT(*) OVER (PARTITION BY RIGHT(p.codClave, 6)) > 1
                       THEN p.codClave ELSE RIGHT(p.codClave, 6) END,
                  ''-'', COALESCE(pf.nomProyecto, cp.nomProyecto, nh.nomProyecto)) AS PROYECTOS,
           CAST(ISNULL(v.DGO, 0)  AS decimal(14,4)) AS DGO,
           CAST(ISNULL(v.DIP, 0)  AS decimal(14,4)) AS DIP,
           CAST(ISNULL(v.DPCM, 0) AS decimal(14,4)) AS DPCM,
           CAST(ISNULL(v.RRCC, 0) AS decimal(14,4)) AS RRCC,
           CAST(0 AS decimal(14,4)) AS GIP
    FROM GO_PROYECTOS p
    LEFT JOIN GO_PIVOTE v ON v.codClave = p.codClave
    LEFT JOIN PROYECTO_FUENTE pf ON pf.codClave = p.codClave
    LEFT JOIN PROYECTOS_COMPENSACION cp ON cp.codClave = p.codClave
    LEFT JOIN NOMBRES_HORAS nh ON nh.codClave = p.codClave
    WHERE @idePeriodo IS NOT NULL
    UNION ALL
    SELECT ''PROINVERSION'', NULL, ''PROINVERSION'', 0, 0, 0, 0,
           CAST(g.TOTAL * @porcDistGip / 100 AS decimal(14,4))
    FROM TOTAL_GASTO_OPERATIVO g
    WHERE @idePeriodo IS NOT NULL
    UNION ALL
    -- Lo que cada departamento no pudo repartir por falta de horas validadas.
    -- Cualquier residuo, aun de centimos, para que la matriz cuadre con la incidencia.
    SELECT ''SIN DISTRIBUIR'', NULL, ''SIN DISTRIBUIR (FALTAN HORAS VALIDADAS)'',
           CAST(g.TOTAL * @porcGoDgo  / 100 - ISNULL(t.DGO, 0)  AS decimal(14,4)),
           CAST(g.TOTAL * @porcGoDip  / 100 - ISNULL(t.DIP, 0)  AS decimal(14,4)),
           CAST(g.TOTAL * @porcGoDpcm / 100 - ISNULL(t.DPCM, 0) AS decimal(14,4)),
           CAST(g.TOTAL * @porcGoRrcc / 100 - ISNULL(t.RRCC, 0) AS decimal(14,4)),
           CAST(0 AS decimal(14,4))
    FROM TOTAL_GASTO_OPERATIVO g
    CROSS JOIN (SELECT SUM(DGO) AS DGO, SUM(DIP) AS DIP, SUM(DPCM) AS DPCM, SUM(RRCC) AS RRCC FROM GO_PIVOTE) t
    WHERE @idePeriodo IS NOT NULL
      AND (ABS(g.TOTAL * @porcGoDgo / 100 - ISNULL(t.DGO, 0)) >= 0.00005
           OR ABS(g.TOTAL * @porcGoDip / 100 - ISNULL(t.DIP, 0)) >= 0.00005
           OR ABS(g.TOTAL * @porcGoDpcm / 100 - ISNULL(t.DPCM, 0)) >= 0.00005
           OR ABS(g.TOTAL * @porcGoRrcc / 100 - ISNULL(t.RRCC, 0)) >= 0.00005)
),

/* ------------------------------------------------------------------------
   Script 73: hojas de trabajo del contador. Los montos de los CTE del
   calculo, una columna por departamento y bloque, con los proyectos de la
   categorizacion y de la compensacion, PROINVERSION y SIN DISTRIBUIR.
   ------------------------------------------------------------------------ */
-- La lista de proyectos de las tres hojas, como la hoja "Proyectos" del
-- contador: la categorizacion vigente, aunque no tenga montos, y los de la
-- compensacion sin categorizar. Script 81: tambien los que solo tienen horas.
PROYECTOS_DISTRIBUCION AS (
    SELECT codClave, COALESCE(FUENTE, ''SIN FUENTE'') AS FUENTE,
           CONCAT(CASE WHEN COUNT(*) OVER (PARTITION BY RIGHT(codClave, 6)) > 1
                       THEN codClave ELSE RIGHT(codClave, 6) END,
                  ''-'', nomProyecto) AS PROYECTOS
    FROM (
        SELECT codClave, codFuente AS FUENTE, nomProyecto FROM PROYECTO_FUENTE
        UNION ALL
        SELECT codClave, FUENTE, nomProyecto FROM PROYECTOS_HH_BASE
        WHERE codClave NOT IN (SELECT codClave FROM PROYECTO_FUENTE)
    ) p
),

DISTRIBUCION_MO_DETALLE AS (
    SELECT codClave, CONCAT(''GO_'', codDepartamento) AS COLUMNA, MONTO FROM MO_OPERACIONES_DEPARTAMENTO
    UNION ALL SELECT codClave, CONCAT(''COEF_'', codDepartamento), PROPORCION FROM PROPORCION_DEPARTAMENTO
    UNION ALL SELECT codClave, ''GG_CORE_2'', MONTO FROM MO_GERENTE_GENERAL
    UNION ALL SELECT codClave, CONCAT(''ESC_'', codDepartamento), MONTO FROM MO_AREAS_APOYO_DEPARTAMENTO
),

DISTRIBUCION_MO_PIVOTE AS (
    SELECT codClave,
           SUM(CASE WHEN COLUMNA = ''GO_DGO''    THEN MONTO ELSE 0 END) AS GO_DGO,
           SUM(CASE WHEN COLUMNA = ''GO_DIP''    THEN MONTO ELSE 0 END) AS GO_DIP,
           SUM(CASE WHEN COLUMNA = ''GO_DPCM''   THEN MONTO ELSE 0 END) AS GO_DPCM,
           SUM(CASE WHEN COLUMNA = ''GO_RRCC''   THEN MONTO ELSE 0 END) AS GO_RRCC,
           SUM(CASE WHEN COLUMNA = ''GO_GO''     THEN MONTO ELSE 0 END) AS GO_GO,
           SUM(CASE WHEN COLUMNA = ''COEF_DGO''  THEN MONTO ELSE 0 END) AS COEF_DGO,
           SUM(CASE WHEN COLUMNA = ''COEF_DIP''  THEN MONTO ELSE 0 END) AS COEF_DIP,
           SUM(CASE WHEN COLUMNA = ''COEF_DPCM'' THEN MONTO ELSE 0 END) AS COEF_DPCM,
           SUM(CASE WHEN COLUMNA = ''COEF_RRCC'' THEN MONTO ELSE 0 END) AS COEF_RRCC,
           SUM(CASE WHEN COLUMNA = ''GG_CORE_2'' THEN MONTO ELSE 0 END) AS GG_CORE_2,
           SUM(CASE WHEN COLUMNA = ''ESC_DGO''   THEN MONTO ELSE 0 END) AS ESC_DGO,
           SUM(CASE WHEN COLUMNA = ''ESC_DIP''   THEN MONTO ELSE 0 END) AS ESC_DIP,
           SUM(CASE WHEN COLUMNA = ''ESC_DPCM''  THEN MONTO ELSE 0 END) AS ESC_DPCM,
           SUM(CASE WHEN COLUMNA = ''ESC_RRCC''  THEN MONTO ELSE 0 END) AS ESC_RRCC
    FROM DISTRIBUCION_MO_DETALLE
    GROUP BY codClave
),

-- Lo que no llego a ningun proyecto, por bloque y departamento: el gasto de
-- cada uno menos lo repartido. GO_GO cierra contra el gasto de la gerencia.
DISTRIBUCION_MO_RESIDUO AS (
    SELECT d.codDepartamento,
           ISNULL(cd.COSTO, 0) - ISNULL(mo.MONTO, 0) AS GO,
           CAST(a.TOTAL AS float) * CAST(d.PORC_APOYO AS float) / 100 - ISNULL(esc.MONTO, 0) AS ESC
    FROM PORCENTAJES_DEPARTAMENTO d
    CROSS JOIN TOTAL_AREAS_APOYO a
    LEFT JOIN COSTO_DEPARTAMENTO cd ON cd.codDepartamento = d.codDepartamento
    LEFT JOIN (SELECT codDepartamento, SUM(MONTO) AS MONTO FROM MO_OPERACIONES_DEPARTAMENTO
               GROUP BY codDepartamento) mo ON mo.codDepartamento = d.codDepartamento
    LEFT JOIN (SELECT codDepartamento, SUM(MONTO) AS MONTO FROM MO_AREAS_APOYO_DEPARTAMENTO
               GROUP BY codDepartamento) esc ON esc.codDepartamento = d.codDepartamento
),

DISTRIBUCION_MO_BASE AS (
    SELECT p.FUENTE, p.codClave AS CODIGO, p.PROYECTOS,
           ISNULL(v.GO_DGO, 0) AS GO_DGO, ISNULL(v.GO_DIP, 0) AS GO_DIP, ISNULL(v.GO_DPCM, 0) AS GO_DPCM,
           ISNULL(v.GO_RRCC, 0) AS GO_RRCC, ISNULL(v.GO_GO, 0) AS GO_GO,
           ISNULL(v.COEF_DGO, 0) AS COEF_DGO, ISNULL(v.COEF_DIP, 0) AS COEF_DIP,
           ISNULL(v.COEF_DPCM, 0) AS COEF_DPCM, ISNULL(v.COEF_RRCC, 0) AS COEF_RRCC,
           CAST(0 AS float) AS GG_CORE_1, ISNULL(v.GG_CORE_2, 0) AS GG_CORE_2,
           ISNULL(v.ESC_DGO, 0) AS ESC_DGO, ISNULL(v.ESC_DIP, 0) AS ESC_DIP,
           ISNULL(v.ESC_DPCM, 0) AS ESC_DPCM, ISNULL(v.ESC_RRCC, 0) AS ESC_RRCC,
           CAST(0 AS float) AS ESC_GIP, CAST(0 AS float) AS GIP
    FROM PROYECTOS_DISTRIBUCION p
    LEFT JOIN DISTRIBUCION_MO_PIVOTE v ON v.codClave = p.codClave
    WHERE @idePeriodo IS NOT NULL
    UNION ALL
    -- Linea Core 1: el personal GIP y las partes Core 1 del Gerente General y del apoyo.
    SELECT ''PROINVERSION'', NULL, ''PROINVERSION'', 0, 0, 0, 0, 0, NULL, NULL, NULL, NULL,
           gg.PRE_CORE_1, 0, 0, 0, 0, 0, ap.PRE_CORE_1,
           ISNULL((SELECT SUM(MONTO) FROM RESUMEN_GERENCIA WHERE GERENCIA = ''GIP''), 0)
    FROM TOTAL_PRECORES_GG gg
    CROSS JOIN TOTAL_PRECORES_APOYO ap
    WHERE @idePeriodo IS NOT NULL
    UNION ALL
    SELECT ''SIN DISTRIBUIR'', NULL, ''SIN DISTRIBUIR (FALTAN HORAS VALIDADAS)'',
           r.GO_DGO, r.GO_DIP, r.GO_DPCM, r.GO_RRCC,
           -- El resto del gasto de la gerencia: lo de su personal y cualquier diferencia.
           ISNULL((SELECT SUM(MONTO) FROM RESUMEN_GERENCIA WHERE GERENCIA = ''GO''), 0)
               - ISNULL((SELECT SUM(MONTO) FROM MO_OPERACIONES), 0)
               - r.GO_DGO - r.GO_DIP - r.GO_DPCM - r.GO_RRCC,
           NULL, NULL, NULL, NULL,
           0, CAST(gg.PRE_CORE_2 AS float) - ISNULL((SELECT SUM(MONTO) FROM MO_GERENTE_GENERAL), 0),
           r.ESC_DGO, r.ESC_DIP, r.ESC_DPCM, r.ESC_RRCC, 0, 0
    FROM (SELECT SUM(CASE WHEN codDepartamento = ''DGO''  THEN GO ELSE 0 END) AS GO_DGO,
                 SUM(CASE WHEN codDepartamento = ''DIP''  THEN GO ELSE 0 END) AS GO_DIP,
                 SUM(CASE WHEN codDepartamento = ''DPCM'' THEN GO ELSE 0 END) AS GO_DPCM,
                 SUM(CASE WHEN codDepartamento = ''RRCC'' THEN GO ELSE 0 END) AS GO_RRCC,
                 SUM(CASE WHEN codDepartamento = ''DGO''  THEN ESC ELSE 0 END) AS ESC_DGO,
                 SUM(CASE WHEN codDepartamento = ''DIP''  THEN ESC ELSE 0 END) AS ESC_DIP,
                 SUM(CASE WHEN codDepartamento = ''DPCM'' THEN ESC ELSE 0 END) AS ESC_DPCM,
                 SUM(CASE WHEN codDepartamento = ''RRCC'' THEN ESC ELSE 0 END) AS ESC_RRCC
          FROM DISTRIBUCION_MO_RESIDUO) r
    CROSS JOIN TOTAL_PRECORES_GG gg
    WHERE @idePeriodo IS NOT NULL
),

-- "Distribucion MO (Calculo)": GO por departamento, coeficientes de los
-- jefes (el promedio reparte al Gerente General), Gerente General, areas de
-- apoyo por departamento y GIP.
DISTRIBUCION_MO_CALCULO AS (
    SELECT FUENTE, CODIGO, PROYECTOS,
           CAST(GO_DGO AS decimal(14,4)) AS GO_DGO,
           CAST(GO_DIP AS decimal(14,4)) AS GO_DIP,
           CAST(GO_DPCM AS decimal(14,4)) AS GO_DPCM,
           CAST(GO_RRCC AS decimal(14,4)) AS GO_RRCC,
           CAST(GO_GO AS decimal(14,4)) AS GO_GO,
           CAST(GO_DGO + GO_DIP + GO_DPCM + GO_RRCC + GO_GO AS decimal(14,4)) AS TOTAL_GO,
           CAST(COEF_DGO AS decimal(18,6)) AS COEF_DGO,
           CAST(COEF_DIP AS decimal(18,6)) AS COEF_DIP,
           CAST(COEF_DPCM AS decimal(18,6)) AS COEF_DPCM,
           CAST(COEF_RRCC AS decimal(18,6)) AS COEF_RRCC,
           CAST((COEF_DGO + COEF_DIP + COEF_DPCM + COEF_RRCC) / 4 AS decimal(18,6)) AS COEF_PROMEDIO,
           CAST(GG_CORE_1 AS decimal(14,4)) AS GG_CORE_1,
           CAST(GG_CORE_2 AS decimal(14,4)) AS GG_CORE_2,
           CAST(GG_CORE_1 + GG_CORE_2 AS decimal(14,4)) AS TOTAL_GG,
           CAST(ESC_DGO AS decimal(14,4)) AS ESC_DGO,
           CAST(ESC_DIP AS decimal(14,4)) AS ESC_DIP,
           CAST(ESC_DPCM AS decimal(14,4)) AS ESC_DPCM,
           CAST(ESC_RRCC AS decimal(14,4)) AS ESC_RRCC,
           CAST(ESC_GIP AS decimal(14,4)) AS ESC_GIP,
           CAST(ESC_DGO + ESC_DIP + ESC_DPCM + ESC_RRCC + ESC_GIP AS decimal(14,4)) AS TOTAL_ESC,
           CAST(GIP AS decimal(14,4)) AS GIP
    FROM DISTRIBUCION_MO_BASE
    WHERE FUENTE <> ''SIN DISTRIBUIR''
       OR ABS(GO_DGO) + ABS(GO_DIP) + ABS(GO_DPCM) + ABS(GO_RRCC) + ABS(GO_GO) + ABS(GG_CORE_2)
          + ABS(ESC_DGO) + ABS(ESC_DIP) + ABS(ESC_DPCM) + ABS(ESC_RRCC) >= 0.00005
),

-- "Distribucion MO (Resumen)": la mano de obra de cada proyecto por bloque.
-- Con el total por fila (lo agrega el libro) es la de TOTAL_COSTO_LABOR.
DISTRIBUCION_MO_RESUMEN AS (
    SELECT FUENTE, CODIGO, PROYECTOS,
           TOTAL_GG AS GERENTE_GENERAL, GIP, TOTAL_GO AS GO, TOTAL_ESC AS ESC
    FROM DISTRIBUCION_MO_CALCULO
),

-- "Distribucion GO": el gasto operativo por departamento (HU-009), con la
-- lista de proyectos de las otras dos hojas; PROINVERSION y SIN DISTRIBUIR,
-- los de GASTO_OPERATIVO_DEPARTAMENTO.
DISTRIBUCION_GO AS (
    SELECT p.FUENTE, p.codClave AS CODIGO, p.PROYECTOS,
           CAST(ISNULL(v.DGO, 0)  AS decimal(14,4)) AS DGO,
           CAST(ISNULL(v.DIP, 0)  AS decimal(14,4)) AS DIP,
           CAST(ISNULL(v.DPCM, 0) AS decimal(14,4)) AS DPCM,
           CAST(ISNULL(v.RRCC, 0) AS decimal(14,4)) AS RRCC,
           CAST(0 AS decimal(14,4)) AS GIP
    FROM PROYECTOS_DISTRIBUCION p
    LEFT JOIN GO_PIVOTE v ON v.codClave = p.codClave
    WHERE @idePeriodo IS NOT NULL
    UNION ALL
    SELECT FUENTE, CODIGO, PROYECTOS, DGO, DIP, DPCM, RRCC, GIP
    FROM GASTO_OPERATIVO_DEPARTAMENTO
    WHERE CODIGO IS NULL
),

/* HU-009 CA-02: el gasto operativo del periodo y los porcentajes de incidencia. */
INCIDENCIA_GASTO_OPERATIVO AS (
    SELECT d.ORDEN, d.DEPARTAMENTO, CAST(d.PORCENTAJE / 100 AS decimal(14,6)) AS PORCENTAJE,
           CAST(g.TOTAL * d.PORCENTAJE / 100 AS decimal(14,4)) AS MONTO
    FROM (VALUES (1, ''GIP'',  @porcDistGip),
                 (2, ''DGO'',  @porcGoDgo),
                 (3, ''DIP'',  @porcGoDip),
                 (4, ''DPCM'', @porcGoDpcm),
                 (5, ''RRCC'', @porcGoRrcc)) AS d(ORDEN, DEPARTAMENTO, PORCENTAJE)
    CROSS JOIN TOTAL_GASTO_OPERATIVO g
    WHERE @idePeriodo IS NOT NULL
    UNION ALL
    SELECT 0, ''GASTO OPERATIVO'', NULL, TOTAL
    FROM TOTAL_GASTO_OPERATIVO
    WHERE @idePeriodo IS NOT NULL
),

/* HU-012: costo labor del mes por proyecto con la referencia de gastos de
   capital (la base de la compensacion). El rango de meses lo suma el backend. */
BASE_COMPENSACION AS (
    SELECT Proyecto AS codClave, SUM(Monto) AS MONTO
    FROM BD_DISTRIBUCION_COMPENSACION
    GROUP BY Proyecto
),

RESOLUCION_COSTO_LABOR AS (
    SELECT t.FUENTE, t.CODIGO,
           -- Solo el nombre: el proyecto de resolucion no muestra el codigo.
           STUFF(t.PROYECTOS, 1, CASE WHEN t.CODIGO IS NULL THEN 0 ELSE CHARINDEX(''-'', t.PROYECTOS) END, '''') AS PROYECTO,
           CAST(ISNULL(b.MONTO, 0) AS decimal(14,4)) AS REFERENCIA_GASTOS_CAPITAL,
           t.MANO_DE_OBRA, t.GASTO_OPERATIVO, t.COMPENSACION
    FROM TOTAL_COSTO_LABOR t
    LEFT JOIN BASE_COMPENSACION b ON b.codClave = t.CODIGO
),

-- Pestania 4: horas por colaborador como "HH por proyecto 2" (ajustadas o
-- calculadas); el SELECT final las pivota por proyecto.
HH_BASE AS (
    SELECT e.codDepartamento AS DEPARTAMENTO, e.codNivel AS NIVEL, e.ideEmpleado AS CODIGO,
           e.nomEmpleado AS COLABORADOR, e.Cargo AS PUESTO,
           ph.PROYECTO, ph.ORDEN_FUENTE,
           -- Script 76: el subordinado muestra las horas que registro, no las
           -- ajustadas a las de referencia. El coeficiente no cambia: las
           -- ajustadas son las registradas por un mismo factor.
           -- Script 84: con tres decimales, como el registro.
           CAST(COALESCE(hv.HORAS, h.HORAS) AS decimal(18,3)) AS HORAS,
           h.HORAS AS HORAS_CALCULO
    FROM EMPLEADOS e
    LEFT JOIN HORAS_COLABORADOR h ON h.ideEmpleado = e.ideEmpleado AND h.TRAMO = e.TRAMO
    LEFT JOIN HORAS_TRAMO hv
           ON hv.ideEmpleado = e.ideEmpleado AND hv.TRAMO = e.TRAMO AND hv.codClave = h.codClave AND e.codNivel = ''SUBORDINADO''
    LEFT JOIN PROYECTOS_HH ph ON ph.codClave = h.codClave
),

-- Script 64. El coeficiente de la hoja "HH por proyecto 1" del contador:
-- que parte de las horas del colaborador se fue a cada proyecto. Cada fila
-- suma 1. Se expone para que el usuario vea de donde sale el reparto.
-- Script 73: con seis decimales y sobre las horas sin redondear.
COEF_BASE AS (
    SELECT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO, PROYECTO, ORDEN_FUENTE,
           -- Script 86: por fila del reporte; quien tiene dos areas suma 1 en cada una.
           CAST(HORAS_CALCULO / NULLIF(SUM(HORAS_CALCULO)
                    OVER (PARTITION BY CODIGO, DEPARTAMENTO, NIVEL, PUESTO), 0) AS decimal(18,6)) AS COEFICIENTE
    FROM HH_BASE
),

-- Script 63: horas del mes por trabajador por debajo del minimo, sin
-- proyecto; jefes, administrativos y gerentes quedan fuera porque sus horas
-- se calculan, no se registran. Script 81: ya no se listan las horas en
-- proyectos sin compensacion, porque entran al calculo.
INCONSISTENCIAS AS (
    SELECT CAST(''HORAS INSUFICIENTES'' AS varchar(40)) AS TIPO,
           r.ideEmpleado AS CODIGO, MAX(r.nomEmpleado) AS COLABORADOR,
           CAST(NULL AS varchar(30)) AS PROYECTO, CAST(NULL AS varchar(200)) AS NOMBRE_PROYECTO,
           ISNULL(MAX(v.codEstadoValidacion), ''PENDIENTE'') AS ESTADO,
           CAST(SUM(r.numHoras) AS decimal(18,3)) AS HORAS
    FROM registro.TMD_REGISTRO_HORAMES r
    LEFT JOIN registro.VW_REGISTRO_HORAMES_ESTADO v
           ON v.ideEmpleado = r.ideEmpleado AND v.numAnio = r.numAnio AND v.numMes = r.numMes
    -- Script 86: una fila por persona. Basta un tramo en el que registre horas.
    LEFT JOIN (SELECT ideEmpleado,
                      MAX(CASE WHEN ISNULL(codNivel, ''SUBORDINADO'') NOT IN (''JEFE'', ''ADMINISTRATIVO'', ''GERENTE'')
                               THEN 1 ELSE 0 END) AS flgRegistra
               FROM EMPLEADOS
               GROUP BY ideEmpleado) e ON e.ideEmpleado = r.ideEmpleado
    WHERE r.numAnio = @numAnio AND r.numMes = @numMes AND r.flgEstado = 1 AND r.numHoras > 0
      AND @idePeriodo IS NOT NULL
      AND ISNULL(e.flgRegistra, 1) = 1
    GROUP BY r.ideEmpleado
    HAVING SUM(r.numHoras) <= @horasMinimas

    UNION ALL

    -- Script 72: subordinado con horas y sin remuneracion basica, que pesa cero
    -- en la fila de su departamento.
    SELECT CAST(''SIN REMUNERACION BASICA'' AS varchar(40)) AS TIPO,
           p.ideEmpleado AS CODIGO, e.nomEmpleado AS COLABORADOR,
           CAST(NULL AS varchar(30)) AS PROYECTO, CAST(NULL AS varchar(200)) AS NOMBRE_PROYECTO,
           ISNULL(v.codEstadoValidacion, ''PENDIENTE'') AS ESTADO,
           CAST(p.HORAS_EJECUTADAS AS decimal(18,3)) AS HORAS
    FROM PESO_SUBORDINADO p
    JOIN EMPLEADOS e ON e.ideEmpleado = p.ideEmpleado AND e.TRAMO = p.TRAMO
    LEFT JOIN registro.VW_REGISTRO_HORAMES_ESTADO v
           ON v.ideEmpleado = p.ideEmpleado AND v.numAnio = @numAnio AND v.numMes = @numMes
    WHERE ISNULL(p.SUELDO, 0) <= 0
)
';

    DECLARE @parametros nvarchar(max) = N'@idePeriodo bigint, @numAnio int, @numMes int,
          @porcDistGip decimal(14,4), @porcDistGo decimal(14,4),
          @porcGerenteCore1 decimal(14,4), @porcGerenteCore2 decimal(14,4), @porcCompensacion decimal(14,4),
          @porcEscDgo decimal(14,4), @porcEscDip decimal(14,4), @porcEscDpcm decimal(14,4), @porcEscRrcc decimal(14,4),
          @porcGoDgo decimal(14,4), @porcGoDip decimal(14,4), @porcGoDpcm decimal(14,4), @porcGoRrcc decimal(14,4),
          @horasReferencia decimal(14,4), @flgSinValidacion bit, @horasMinimas decimal(14,4)';

    -- Script 73: las dos tablas de arriba, con la misma cadena de CTE. Sin
    -- ANSI_WARNINGS, para que los MAX de PERSONAL_PERIODO sobre columnas nulas
    -- no manden al backend el aviso de nulos; solo vale en este lote.
    DECLARE @sqlTemporales nvarchar(max) = N'SET ANSI_WARNINGS OFF;' + @sql + N'
INSERT INTO #EMPLEADOS (ideEmpleado, TRAMO, nomEmpleado, Cargo, codDepartamento, codNivel, codDepartamentoAsignado,
                        Area, Departamento, Documento, numRemuneracionBasica)
SELECT ideEmpleado, TRAMO, nomEmpleado, Cargo, codDepartamento, codNivel, codDepartamentoAsignado,
       Area, Departamento, Documento, numRemuneracionBasica
FROM EMPLEADOS_PERIODO;
' + @sql + N'
INSERT INTO #COSTO_EMPLEADO (vendor, COSTO)
SELECT vendor, COSTO
FROM COSTO_EMPLEADO_PERIODO
WHERE vendor IS NOT NULL;';

    EXEC sp_executesql @sqlTemporales, @parametros,
        @idePeriodo = @idePeriodo, @numAnio = @numAnio, @numMes = @numMes,
        @porcDistGip = @porcDistGip, @porcDistGo = @porcDistGo,
        @porcGerenteCore1 = @porcGerenteCore1, @porcGerenteCore2 = @porcGerenteCore2,
        @porcCompensacion = @porcCompensacion,
        @porcEscDgo = @porcEscDgo, @porcEscDip = @porcEscDip, @porcEscDpcm = @porcEscDpcm, @porcEscRrcc = @porcEscRrcc,
        @porcGoDgo = @porcGoDgo, @porcGoDip = @porcGoDip, @porcGoDpcm = @porcGoDpcm, @porcGoRrcc = @porcGoRrcc,
        @horasReferencia = @horasReferencia, @flgSinValidacion = @flgSinValidacion,
        @horasMinimas = @horasMinimas;

    -- Script 86: el gasto de quien tiene asignaciones por fechas se reparte por
    -- las horas registradas en cada tramo. Por los dias, si no registro horas o
    -- si en algun tramo es jefe o administrativo, que no las registran.
    IF EXISTS (SELECT 1 FROM #TRAMO_PERIODO)
        UPDATE e
        SET e.FACTOR = r.FACTOR
        FROM #EMPLEADOS e
        JOIN (SELECT ideEmpleado, TRAMO,
                     CASE WHEN flgPorDias = 1 OR HORAS_PERSONA = 0
                          THEN CAST(DIAS AS float) / DIAS_PERSONA
                          ELSE HORAS / HORAS_PERSONA END AS FACTOR
              FROM (SELECT x.ideEmpleado, x.TRAMO, t.HORAS, t.DIAS,
                           SUM(t.HORAS) OVER (PARTITION BY x.ideEmpleado) AS HORAS_PERSONA,
                           SUM(t.DIAS) OVER (PARTITION BY x.ideEmpleado) AS DIAS_PERSONA,
                           MAX(CASE WHEN ISNULL(x.codNivel, 'SUBORDINADO') <> 'SUBORDINADO' THEN 1 ELSE 0 END)
                               OVER (PARTITION BY x.ideEmpleado) AS flgPorDias
                    FROM #EMPLEADOS x
                    JOIN #TRAMO_PERIODO t ON t.ideEmpleado = x.ideEmpleado AND t.TRAMO = x.TRAMO) b
             ) r ON r.ideEmpleado = e.ideEmpleado AND r.TRAMO = e.TRAMO;

    /* Pestania 4: una columna por proyecto de la distribucion de compensacion
       (correcciones 27/09). La lista sale de la misma cadena de CTE, asi el
       nombre de cada columna coincide con el del PIVOT. */
    DECLARE @columnas nvarchar(max), @columnasSelect nvarchar(max);
    IF @cte IN ('HH_POR_PROYECTO', 'COEFICIENTES')
    BEGIN
        DECLARE @sqlColumnas nvarchar(max) = @sql + N'
SELECT @columnas = STRING_AGG(CAST(QUOTENAME(PROYECTO) AS nvarchar(max)), N'','')
                       WITHIN GROUP (ORDER BY ORDEN_FUENTE, PROYECTO),
       @columnasSelect = STRING_AGG(CAST(N''ISNULL('' + QUOTENAME(PROYECTO) + N'', 0) AS '' + QUOTENAME(PROYECTO) AS nvarchar(max)), N'','')
                       WITHIN GROUP (ORDER BY ORDEN_FUENTE, PROYECTO)
FROM PROYECTOS_HH p;';

        -- EXEC no admite expresiones como argumento: la firma va armada en una variable.
        DECLARE @parametrosColumnas nvarchar(max) =
            @parametros + N', @columnas nvarchar(max) OUTPUT, @columnasSelect nvarchar(max) OUTPUT';

        EXEC sp_executesql @sqlColumnas, @parametrosColumnas,
            @idePeriodo = @idePeriodo, @numAnio = @numAnio, @numMes = @numMes,
            @porcDistGip = @porcDistGip, @porcDistGo = @porcDistGo,
            @porcGerenteCore1 = @porcGerenteCore1, @porcGerenteCore2 = @porcGerenteCore2,
            @porcCompensacion = @porcCompensacion,
            @porcEscDgo = @porcEscDgo, @porcEscDip = @porcEscDip, @porcEscDpcm = @porcEscDpcm, @porcEscRrcc = @porcEscRrcc,
            @porcGoDgo = @porcGoDgo, @porcGoDip = @porcGoDip, @porcGoDpcm = @porcGoDpcm, @porcGoRrcc = @porcGoRrcc,
            @horasReferencia = @horasReferencia, @flgSinValidacion = @flgSinValidacion,
            @horasMinimas = @horasMinimas,
            @columnas = @columnas OUTPUT, @columnasSelect = @columnasSelect OUTPUT;
    END

    /* GASTOS_PERSONAL: una columna por cuenta del gasto de personal del
       periodo ("62110010 SUELDOS Y SALARIOS"), en orden de cuenta. Como en la
       pestania 4, la lista sale de la misma cadena de CTE. */
    DECLARE @cuentas nvarchar(max);
    IF @cte = 'GASTOS_PERSONAL'
    BEGIN
        DECLARE @sqlCuentas nvarchar(max) = @sql + N'
SELECT @cuentas = STRING_AGG(CAST(QUOTENAME(CUENTA) AS nvarchar(max)), N'','') WITHIN GROUP (ORDER BY account)
FROM CUENTAS_GASTO_PERSONAL;';

        DECLARE @parametrosCuentas nvarchar(max) = @parametros + N', @cuentas nvarchar(max) OUTPUT';

        EXEC sp_executesql @sqlCuentas, @parametrosCuentas,
            @idePeriodo = @idePeriodo, @numAnio = @numAnio, @numMes = @numMes,
            @porcDistGip = @porcDistGip, @porcDistGo = @porcDistGo,
            @porcGerenteCore1 = @porcGerenteCore1, @porcGerenteCore2 = @porcGerenteCore2,
            @porcCompensacion = @porcCompensacion,
            @porcEscDgo = @porcEscDgo, @porcEscDip = @porcEscDip, @porcEscDpcm = @porcEscDpcm, @porcEscRrcc = @porcEscRrcc,
            @porcGoDgo = @porcGoDgo, @porcGoDip = @porcGoDip, @porcGoDpcm = @porcGoDpcm, @porcGoRrcc = @porcGoRrcc,
            @horasReferencia = @horasReferencia, @flgSinValidacion = @flgSinValidacion,
            @horasMinimas = @horasMinimas,
            @cuentas = @cuentas OUTPUT;
    END

    /* Resumen por gerencia: una columna por grupo de gasto no recuperable del
       periodo, aunque no tenga monto (correcciones 27/09). */
    DECLARE @grupos nvarchar(max), @gruposSelect nvarchar(max);
    IF @cte = 'RESUMEN_GASTO_PERSONAL'
        SELECT @grupos = STRING_AGG(CAST(QUOTENAME(nomGrupo) AS nvarchar(max)), N',')
                             WITHIN GROUP (ORDER BY nomGrupo),
               @gruposSelect = STRING_AGG(CAST(N'ISNULL(g.' + QUOTENAME(nomGrupo) + N', 0) AS ' + QUOTENAME(nomGrupo) AS nvarchar(max)), N', ')
                             WITHIN GROUP (ORDER BY nomGrupo)
        FROM proceso.TMC_GRUPO_NO_RECUPERABLE
        WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1;

    SET @sql = @sql + N',
HH_POR_PROYECTO AS (
    SELECT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO'
        + CASE WHEN @columnas IS NULL
               -- Sin proyectos en la compensacion: la lista de colaboradores, sin columnas.
               THEN N' FROM (SELECT DISTINCT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO FROM HH_BASE) b'
               ELSE N', ' + @columnasSelect
                    + N' FROM (SELECT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO, PROYECTO, HORAS FROM HH_BASE) b'
                    + N' PIVOT (SUM(HORAS) FOR PROYECTO IN (' + @columnas + N')) pv'
          END
        + N'
),

COEFICIENTES AS (
    SELECT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO'
        + CASE WHEN @columnas IS NULL
               THEN N' FROM (SELECT DISTINCT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO FROM COEF_BASE) b'
               ELSE N', ' + @columnasSelect
                    + N' FROM (SELECT DEPARTAMENTO, NIVEL, CODIGO, COLABORADOR, PUESTO, PROYECTO, COEFICIENTE FROM COEF_BASE) b'
                    + N' PIVOT (SUM(COEFICIENTE) FOR PROYECTO IN (' + @columnas + N')) pv'
          END
        + N'
),

RESUMEN_GASTO_PERSONAL AS (
    SELECT rg.GERENCIA, rg.MONTO, '
        + ISNULL(@gruposSelect + N', ', N'')
        + N'rg.TOTAL
    FROM RESUMEN_GERENCIA rg'
        + CASE WHEN @grupos IS NULL THEN N''
               ELSE N'
    LEFT JOIN (SELECT * FROM (SELECT Gerencia AS _GERENCIA, nomGrupo AS _GRUPO, TOTAL AS _TOTAL
                              FROM DETALLE_CON_GRUPO WHERE nomGrupo IS NOT NULL) d
               PIVOT (SUM(_TOTAL) FOR _GRUPO IN (' + @grupos + N')) pv) g
           -- Personal sin area: gerencia nula, que tambien debe cruzar.
           ON g._GERENCIA = rg.GERENCIA OR (g._GERENCIA IS NULL AND rg.GERENCIA IS NULL)'
          END
        + N'
),

GASTOS_PERSONAL AS (
    SELECT vendor, txtNombreCompleto, Documento, Area, Departamento, Cargo'
        + CASE WHEN @cuentas IS NULL
               -- Sin gasto de personal en el periodo: sin columnas de cuenta.
               THEN N' FROM (SELECT DISTINCT vendor, txtNombreCompleto, Documento, Area, Departamento, Cargo FROM GASTOS_PERSONAL_BASE) b'
               -- La celda sin gasto queda vacia, como en la tabla dinamica del contador.
               ELSE N', ' + @cuentas
                    + N' FROM (SELECT vendor, txtNombreCompleto, Documento, Area, Departamento, Cargo, CUENTA, localamount FROM GASTOS_PERSONAL_BASE) b'
                    + N' PIVOT (SUM(localamount) FOR CUENTA IN (' + @cuentas + N')) pv'
          END
        + N'
)'
        -- Solo se arma si se pide: lee BD_SPRING, que no se necesita para el resto.
        + CASE WHEN @cte <> 'RELACION_GO' THEN N''
               ELSE N',

-- Hoja RelacionGO. Script 71: el mismo personal que HH_POR_PROYECTO, tenga o
-- no horas, con su departamento, nivel y puesto del calculo (los de la
-- asignacion, si la hay). De SPRING, el documento. Script 72: la
-- remuneracion es la del peso en los coeficientes (SUELDO_BASE).
RELACION_GO AS (
    SELECT e.codDepartamento AS DPTO,
           e.ideEmpleado AS CODIGO,
           e.nomEmpleado AS PERSONAL,
           COALESCE(TRIM(pm.Documento), TRIM(e.Documento)) AS DOCUMENTO,
           TRIM(e.Area) AS AREA,
           CASE e.codDepartamentoAsignado
               WHEN ''DGO''  THEN ''GESTION DE OBRAS''
               WHEN ''DIP''  THEN ''INGENIERIA DE PROYECTOS''
               WHEN ''DPCM'' THEN ''POST CIERRE Y MANTENIMIENTO''
               WHEN ''RRCC'' THEN ''RELACIONES COMUNITARIAS''
               WHEN ''GO''   THEN ''GERENCIA DE OPERACIONES''
               ELSE TRIM(e.Departamento)
           END AS DEPARTAMENTO,
           TRIM(e.Cargo) AS PUESTO,
           CASE WHEN e.codNivel = ''SUBORDINADO'' THEN ''OPER.'' ELSE ''ADM.'' END AS TIPO,
           CAST(s.SUELDO AS decimal(14,2)) AS REMUNERACION_BASICA
    FROM EMPLEADOS e
    LEFT JOIN SUELDO_BASE s ON s.ideEmpleado = e.ideEmpleado AND s.TRAMO = e.TRAMO
    LEFT JOIN BD_SPRING.dbo.PersonaMast AS pm ON pm.Persona = e.ideEmpleado
)'
          END
        + N'
';

    -- SQL Server solo evalua los CTE que usa el SELECT final, asi que pedir
    -- un reporte no calcula los demas.
    -- Script 68: FORCE ORDER. La consulta es tan grande que, al compilarla, SQL
    -- Server a veces se queda sin recursos (error 8623) o tarda decenas de
    -- segundos. Con el orden de las uniones fijo compila siempre y mas rapido;
    -- el resultado es el mismo.
    -- Script 70: el detalle sin filas de total cero. Se filtra aqui porque
    -- otros cuadros leen el CTE completo.
    SET @sql = @sql + N'SELECT * FROM ' + QUOTENAME(@cte)
        + CASE WHEN @cte = 'DETALLE_GASTO_PERSONAL'
               THEN N' WHERE ROUND(SUELDOS_Y_SALARIOS + GRATIFICACIONES + VACACIONES + ASIGNACION_FAMILIAR'
                    + N' + REGIMEN_DE_PRESTACIONES_DE_SALUD + SEGUROS_PARTICULARES_DE_SALUD_EPS_Y_OTROS_PARTIC'
                    + N' + COMPENSACION_POR_TIEMPO_DE_SERVICIO + OTROS, 2) <> 0'
               ELSE N'' END
        + N' ORDER BY ' + @orden + N' OPTION (FORCE ORDER);';

    EXEC sp_executesql @sql, @parametros,
        @idePeriodo = @idePeriodo, @numAnio = @numAnio, @numMes = @numMes,
        @porcDistGip = @porcDistGip, @porcDistGo = @porcDistGo,
        @porcGerenteCore1 = @porcGerenteCore1, @porcGerenteCore2 = @porcGerenteCore2,
        @porcCompensacion = @porcCompensacion,
        @porcEscDgo = @porcEscDgo, @porcEscDip = @porcEscDip, @porcEscDpcm = @porcEscDpcm, @porcEscRrcc = @porcEscRrcc,
        @porcGoDgo = @porcGoDgo, @porcGoDip = @porcGoDip, @porcGoDpcm = @porcGoDpcm, @porcGoRrcc = @porcGoRrcc,
        @horasReferencia = @horasReferencia, @flgSinValidacion = @flgSinValidacion,
        @horasMinimas = @horasMinimas;
END
GO

/* 6. Reportes de horas */

CREATE OR ALTER PROCEDURE registro.usp_ReporteHoras_Consolidado
    @numAnio int,
    @numMes  int
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM registro.TMC_PERIODO
                   WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 2)
        THROW 50043, 'El periodo no esta cerrado: solo se reportan periodos cerrados.', 1;

    -- Script 86: con asignaciones por fechas, una fila por departamento.
    WITH registros AS (
        SELECT r.ideEmpleado, r.nomEmpleado, r.numHoras * ISNULL(t.FACTOR, 1) AS numHoras,
               CASE WHEN t.TRAMO IS NULL THEN pe.codDepartamento
                    WHEN t.TRAMO = 0 THEN pe.codDepartamentoBase
                    ELSE t.codDepartamento END AS codDepartamento,
               pe.nomEmpleado AS nomPeriodo
        FROM registro.TMD_REGISTRO_HORAMES r
        LEFT JOIN registro.ufn_HorasPorTramo(@numAnio, @numMes) t ON t.ideRegistroHorames = r.ideRegistroHorames
        OUTER APPLY (SELECT TOP (1) pe.codDepartamento, pe.codDepartamentoBase, pe.nomEmpleado
                     FROM registro.TMD_PERIODO_EMPLEADO pe
                     WHERE pe.ideEmpleado = r.ideEmpleado AND pe.numAnio = @numAnio AND pe.numMes = @numMes
                       AND pe.flgEstado = 1) pe
        WHERE r.numAnio = @numAnio AND r.numMes = @numMes AND r.flgEstado = 1
    )
    SELECT d.codDepartamento, d.nomDepartamento,
           h.ideEmpleado, MAX(COALESCE(h.nomPeriodo, h.nomEmpleado)) AS nomEmpleado,
           -- Script 84: con los tres decimales del registro (script 83).
           CAST(SUM(h.numHoras) AS decimal(10, 3)) AS numHoras
    FROM registros h
    CROSS APPLY registro.ufn_DepartamentoReporte(h.codDepartamento) d
    GROUP BY d.codDepartamento, d.nomDepartamento, d.numOrden, h.ideEmpleado
    HAVING SUM(h.numHoras) > 0
    ORDER BY d.numOrden, nomEmpleado;
END
GO

CREATE OR ALTER PROCEDURE registro.usp_ReporteHoras_DetalleDia
    @numAnio         int,
    @numMes          int,
    @codDepartamento varchar(10) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM registro.TMC_PERIODO
                   WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 2)
        THROW 50043, 'El periodo no esta cerrado: solo se reportan periodos cerrados.', 1;

    SELECT r.fecLabor,
           d.codDepartamento, d.nomDepartamento,
           COALESCE(pe.nomEmpleado, r.nomEmpleado) AS nomEmpleado,
           r.codProyecto, r.nomProyecto,
           a.txtActividad,
           t.txtTarea,
           CAST(COALESCE(t.numHoras, a.numHoras, r.numHoras) AS decimal(10, 3)) AS numHoras,
           COALESCE(NULLIF(t.txtObservaciones, ''), NULLIF(a.txtComentarios, ''), NULLIF(r.txtObservaciones, '')) AS txtComentario
    FROM registro.TMD_REGISTRO_HORADIA r
    LEFT JOIN registro.TMD_REGISTRO_HORADIA_ACT a
           ON a.ideRegistroHoradia = r.ideRegistroHoradia AND a.flgEstado = 1
    LEFT JOIN registro.TMD_REGISTRO_HORADIA_ACTTAREA t
           ON t.ideRegistroHoradiaAct = a.ideRegistroHoradiaAct AND t.flgEstado = 1
    -- Script 86: con asignaciones por fechas, el departamento de cada dia.
    LEFT JOIN registro.ufn_TramosAsignacion(@numAnio, @numMes) tr
           ON tr.ideEmpleado = r.ideEmpleado AND r.fecLabor BETWEEN tr.fecInicio AND tr.fecFin
    LEFT JOIN registro.ufn_TramosAsignacion(@numAnio, @numMes) sd
           ON sd.ideEmpleado = r.ideEmpleado AND sd.TRAMO = 0 AND tr.TRAMO IS NULL
    OUTER APPLY (SELECT TOP (1) pe.codDepartamento, pe.codDepartamentoBase, pe.nomEmpleado
                 FROM registro.TMD_PERIODO_EMPLEADO pe
                 WHERE pe.ideEmpleado = r.ideEmpleado AND pe.numAnio = @numAnio AND pe.numMes = @numMes
                   AND pe.flgEstado = 1) pe
    CROSS APPLY registro.ufn_DepartamentoReporte(
        CASE WHEN tr.TRAMO IS NOT NULL THEN tr.codDepartamento
             WHEN sd.TRAMO IS NOT NULL THEN pe.codDepartamentoBase
             ELSE pe.codDepartamento END) d
    WHERE r.numAnio = @numAnio AND r.numMes = @numMes AND r.flgEstado = 1
      AND (@codDepartamento IS NULL OR d.codDepartamento = @codDepartamento)
    ORDER BY r.fecLabor, d.numOrden, nomEmpleado, r.codProyecto,
             a.ideRegistroHoradiaAct, t.ideRegistroHoradiaActtarea;
END
GO

CREATE OR ALTER PROCEDURE registro.usp_ReporteHoras_DetalleMes
    @numAnio         int,
    @numMes          int,
    @codDepartamento varchar(10) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1 FROM registro.TMC_PERIODO
                   WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 2)
        THROW 50043, 'El periodo no esta cerrado: solo se reportan periodos cerrados.', 1;

    SELECT r.numAnio, r.numMes,
           d.codDepartamento, d.nomDepartamento,
           COALESCE(pe.nomEmpleado, r.nomEmpleado) AS nomEmpleado,
           r.codProyecto, r.nomProyecto,
           a.txtActividad,
           t.txtTarea,
           CAST(COALESCE(t.numHoras, a.numHoras, r.numHoras) * ISNULL(tr.FACTOR, 1) AS decimal(10, 3)) AS numHoras,
           COALESCE(NULLIF(t.txtObservaciones, ''), NULLIF(a.txtComentarios, ''), NULLIF(r.txtObservaciones, '')) AS txtComentario
    FROM registro.TMD_REGISTRO_HORAMES r
    LEFT JOIN registro.TMD_REGISTRO_HORAMES_ACT a
           ON a.ideRegistroHorames = r.ideRegistroHorames AND a.flgEstado = 1
    LEFT JOIN registro.TMD_REGISTRO_HORAMES_ACTTAREA t
           ON t.ideRegistroHoramesAct = a.ideRegistroHoramesAct AND t.flgEstado = 1
    -- Script 86: con asignaciones por fechas, una fila por departamento.
    LEFT JOIN registro.ufn_HorasPorTramo(@numAnio, @numMes) tr ON tr.ideRegistroHorames = r.ideRegistroHorames
    OUTER APPLY (SELECT TOP (1) pe.codDepartamento, pe.codDepartamentoBase, pe.nomEmpleado
                 FROM registro.TMD_PERIODO_EMPLEADO pe
                 WHERE pe.ideEmpleado = r.ideEmpleado AND pe.numAnio = @numAnio AND pe.numMes = @numMes
                   AND pe.flgEstado = 1) pe
    CROSS APPLY registro.ufn_DepartamentoReporte(
        CASE WHEN tr.TRAMO IS NULL THEN pe.codDepartamento
             WHEN tr.TRAMO = 0 THEN pe.codDepartamentoBase
             ELSE tr.codDepartamento END) d
    WHERE r.numAnio = @numAnio AND r.numMes = @numMes AND r.flgEstado = 1
      AND (@codDepartamento IS NULL OR d.codDepartamento = @codDepartamento)
    ORDER BY d.numOrden, nomEmpleado, r.codProyecto,
             a.ideRegistroHoramesAct, t.ideRegistroHoramesActtarea;
END
GO

/* 7. Asignacion de personal y registro de horas */

CREATE OR ALTER PROCEDURE registro.usp_PeriodoEmpleado_CompletarOrganizacion
    @numAnio int,
    @numMes  int
AS
BEGIN
    SET NOCOUNT ON;

    IF DB_ID('BD_SPRING') IS NULL
        RETURN;

    -- Asignaciones vigentes del periodo. Script 86: con varias por fechas, la
    -- ultima; la grilla y la jefatura que valida son una sola por mes.
    SELECT idePersona, nomArea, codDepartamento, codNivel, txtPuesto, flgPorFechas
    INTO #asignacion
    FROM (SELECT idePersona, nomArea, codDepartamento, codNivel, txtPuesto,
                 CASE WHEN fecInicio IS NULL THEN 0 ELSE 1 END AS flgPorFechas,
                 ROW_NUMBER() OVER (PARTITION BY idePersona ORDER BY fecInicio DESC) AS numOrden
          FROM proceso.TMD_ASIGNACION_AREA
          WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1) a
    WHERE numOrden = 1;

    -- Se vuelven a calcular quienes tienen asignacion y quienes la perdieron.
    UPDATE pe
    SET pe.codDepartamento = NULL,
        pe.nomDepartamento = NULL,
        pe.codNivel        = NULL,
        pe.ideEmpleadoJefe = NULL,
        pe.codDepartamentoBase = NULL,
        pe.flgAsignacion   = CASE WHEN a.idePersona IS NULL THEN 0 ELSE 1 END
    FROM registro.TMD_PERIODO_EMPLEADO pe
    LEFT JOIN #asignacion a ON a.idePersona = pe.ideEmpleado
    WHERE pe.numAnio = @numAnio AND pe.numMes = @numMes AND pe.flgEstado = 1
      AND (a.idePersona IS NOT NULL OR pe.flgAsignacion = 1);

    CREATE TABLE #personal (
        ideEmpleado  bigint PRIMARY KEY,
        flgActivo    bit,
        Area         varchar(200),
        Departamento varchar(200),
        Cargo        varchar(200)
    );

    INSERT INTO #personal (ideEmpleado, flgActivo, Area, Departamento, Cargo)
    EXEC sp_executesql N'
        SELECT em.Empleado,
               CASE WHEN em.Estado = ''A'' THEN 1 ELSE 0 END,
               TRIM(hrdiv.DescripcionLarga),
               TRIM(hrdep.Descripcion),
               TRIM(hre.Descripcion)
        FROM BD_SPRING.dbo.EmpleadoMast AS em
        LEFT JOIN BD_SPRING.dbo.HR_PuestoEmpresa AS hre ON hre.CodigoPuesto = em.CodigoCargo
        LEFT JOIN BD_SPRING.dbo.HR_Departamento AS hrdep ON hrdep.Departamento = em.DepartamentoOperacional
        LEFT JOIN BD_SPRING.dbo.HR_Division AS hrdiv ON hrdiv.Division = em.Division;';

    -- Script 80: con la asignacion del periodo, como en el calculo del costo labor.
    SELECT p.ideEmpleado, p.flgActivo,
           COALESCE(a.codDepartamento, c.codDepartamento) AS codDepartamento,
           COALESCE(a.codNivel, c.codNivel) AS codNivel
    INTO #clasificado
    FROM #personal p
    LEFT JOIN #asignacion a ON a.idePersona = p.ideEmpleado
    CROSS APPLY proceso.ufn_ClasificarCargo(COALESCE(a.nomArea, p.Area), p.Departamento,
                                            COALESCE(a.txtPuesto, p.Cargo)) c;

    -- Script 86: el departamento de SPRING, para los dias que no cubre ninguna
    -- asignacion por fechas en los reportes de horas.
    UPDATE pe
    SET pe.codDepartamentoBase =
            COALESCE(c.codDepartamento,
                     CASE WHEN p.Area COLLATE Latin1_General_CI_AI = 'GERENCIA DE INVERSION PRIVADA' THEN 'GIP' END)
    FROM registro.TMD_PERIODO_EMPLEADO pe
    JOIN #asignacion a ON a.idePersona = pe.ideEmpleado AND a.flgPorFechas = 1
    JOIN #personal p ON p.ideEmpleado = pe.ideEmpleado
    OUTER APPLY proceso.ufn_ClasificarCargo(p.Area, p.Departamento, p.Cargo) c
    WHERE pe.numAnio = @numAnio AND pe.numMes = @numMes AND pe.flgEstado = 1;

    -- Por el cargo y no por el area: el encargado de la gerencia puede figurar
    -- en otra (en SPRING, GERENTE DE OPERACIONES (E) - JEFE DE OPMC esta en
    -- Planeamiento y Mejora Continua).
    DECLARE @gerente bigint =
        (SELECT TOP (1) ideEmpleado FROM #personal
         WHERE flgActivo = 1 AND Cargo COLLATE Latin1_General_CI_AI LIKE 'GERENTE DE OPERACIONES%'
         ORDER BY ideEmpleado DESC);

    WITH jefes AS (
        SELECT codDepartamento, MAX(ideEmpleado) AS ideJefe
        FROM #clasificado
        WHERE flgActivo = 1 AND codNivel = 'JEFE'
        GROUP BY codDepartamento
    ),
    organizacion AS (
        SELECT c.ideEmpleado, c.codDepartamento,
               CASE c.codDepartamento
                   WHEN 'DGO'  THEN 'GESTION DE OBRAS'
                   WHEN 'DIP'  THEN 'INGENIERIA DE PROYECTOS'
                   WHEN 'DPCM' THEN 'POST CIERRE Y MANTENIMIENTO'
                   WHEN 'RRCC' THEN 'RELACIONES COMUNITARIAS'
                   ELSE 'GERENCIA DE OPERACIONES'
               END AS nomDepartamento,
               -- El CHECK de la tabla solo admite estos tres niveles.
               CASE WHEN c.codNivel IN ('JEFE', 'ADMINISTRATIVO', 'SUBORDINADO') THEN c.codNivel END AS codNivel,
               CASE
                   WHEN c.codNivel = 'GERENTE' THEN NULL
                   WHEN c.codNivel IN ('SUBORDINADO', 'ADMINISTRATIVO')
                        AND c.codDepartamento IN ('DGO', 'DIP', 'DPCM')
                        THEN COALESCE(j.ideJefe, @gerente)
                   ELSE @gerente
               END AS ideEmpleadoJefe
        FROM #clasificado c
        LEFT JOIN jefes j ON j.codDepartamento = c.codDepartamento
    )
    UPDATE pe
    SET pe.codDepartamento = COALESCE(pe.codDepartamento, o.codDepartamento),
        pe.nomDepartamento = COALESCE(pe.nomDepartamento, o.nomDepartamento),
        pe.codNivel        = COALESCE(pe.codNivel, o.codNivel),
        -- Nadie es su propio jefe.
        pe.ideEmpleadoJefe = COALESCE(pe.ideEmpleadoJefe, NULLIF(o.ideEmpleadoJefe, pe.ideEmpleado))
    FROM registro.TMD_PERIODO_EMPLEADO pe
    JOIN organizacion o ON o.ideEmpleado = pe.ideEmpleado
    WHERE pe.numAnio = @numAnio AND pe.numMes = @numMes AND pe.flgEstado = 1
      AND (pe.codDepartamento IS NULL OR pe.ideEmpleadoJefe IS NULL);

    -- La Gerencia de Inversion Privada no es de la Gerencia de Operaciones
    -- (ufn_ClasificarCargo no la clasifica, y asi debe seguir para el HH por
    -- proyecto), pero los reportes de horas la muestran como departamento
    -- propio (HU-011, HU-013, HU-014). Solo se completa el departamento: la
    -- jefatura y el nivel no cambian.
    UPDATE pe
    SET pe.codDepartamento = 'GIP',
        pe.nomDepartamento = 'GERENCIA DE INVERSION PRIVADA'
    FROM registro.TMD_PERIODO_EMPLEADO pe
    JOIN #personal p ON p.ideEmpleado = pe.ideEmpleado
    LEFT JOIN #asignacion a ON a.idePersona = pe.ideEmpleado
    WHERE pe.numAnio = @numAnio AND pe.numMes = @numMes AND pe.flgEstado = 1
      AND pe.codDepartamento IS NULL
      AND COALESCE(a.nomArea, p.Area) COLLATE Latin1_General_CI_AI = 'GERENCIA DE INVERSION PRIVADA';
END
GO

CREATE OR ALTER PROCEDURE proceso.usp_AsignacionArea_Listar
    @numAnio int,
    @numMes  int
AS
BEGIN
    SET NOCOUNT ON;

    SELECT CAST(CASE WHEN EXISTS (SELECT 1 FROM registro.TMC_PERIODO
                                  WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 2)
                     THEN 1 ELSE 0 END AS bit) AS flgCerrado;

    SELECT a.ideAsignacionArea, a.idePersona, a.nomPersona, a.txtDocumento, a.codArea, a.nomArea, a.txtMotivo,
           a.codDepartamento, a.codNivel, a.txtPuesto, a.numRemuneracionBasica,
           a.fecInicio, a.fecFin
    FROM proceso.TMD_ASIGNACION_AREA a
    WHERE a.numAnio = @numAnio AND a.numMes = @numMes AND a.flgEstado = 1
    ORDER BY a.nomPersona, a.fecInicio;
END
GO

CREATE OR ALTER PROCEDURE proceso.usp_AsignacionArea_Guardar
    @ideAsignacionArea     bigint = NULL,
    @numAnio               int,
    @numMes                int,
    @idePersona            bigint,
    @codArea               varchar(20),
    @txtMotivo             varchar(300),
    @txtUsuario            varchar(100),
    @codDepartamento       varchar(10)   = NULL,
    @codNivel              varchar(20)   = NULL,
    @txtPuesto             varchar(200)  = NULL,
    @numRemuneracionBasica decimal(18,2) = NULL,
    @fecInicio             date          = NULL,
    @fecFin                date          = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @codDepartamento = NULLIF(UPPER(TRIM(@codDepartamento)), '');
    SET @codNivel = NULLIF(UPPER(TRIM(@codNivel)), '');
    SET @txtPuesto = NULLIF(TRIM(@txtPuesto), '');

    IF @ideAsignacionArea IS NOT NULL
    BEGIN
        SELECT @numAnio = numAnio, @numMes = numMes, @idePersona = idePersona
        FROM proceso.TMD_ASIGNACION_AREA
        WHERE ideAsignacionArea = @ideAsignacionArea AND flgEstado = 1;

        IF @@ROWCOUNT = 0
            THROW 50125, 'La asignacion indicada no existe.', 1;
    END

    IF EXISTS (SELECT 1 FROM registro.TMC_PERIODO
               WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 2)
        THROW 50120, 'El periodo esta cerrado: sus asignaciones de personal no se pueden modificar.', 1;

    IF NULLIF(TRIM(@txtMotivo), '') IS NULL
        THROW 50123, 'Indique el motivo de la asignacion.', 1;

    IF @codDepartamento NOT IN ('DGO', 'DIP', 'DPCM', 'RRCC', 'GO')
        THROW 50155, 'El departamento indicado no es valido: DGO, DIP, DPCM, RRCC o GO.', 1;

    IF @codNivel NOT IN ('JEFE', 'ADMINISTRATIVO', 'SUBORDINADO')
        THROW 50156, 'El nivel indicado no es valido: JEFE, ADMINISTRATIVO o SUBORDINADO.', 1;

    IF @numRemuneracionBasica < 0
        THROW 50157, 'La remuneracion basica no puede ser negativa.', 1;

    -- Script 86: rango de fechas opcional, dentro del periodo.
    IF (@fecInicio IS NULL AND @fecFin IS NOT NULL) OR (@fecInicio IS NOT NULL AND @fecFin IS NULL)
       OR @fecInicio > @fecFin
        THROW 50190, 'Indique la fecha de inicio y la de fin de la asignacion; el inicio no puede ser posterior al fin.', 1;

    IF @fecInicio < DATEFROMPARTS(@numAnio, @numMes, 1) OR @fecFin > EOMONTH(DATEFROMPARTS(@numAnio, @numMes, 1))
        THROW 50191, 'Las fechas de la asignacion deben estar dentro del periodo.', 1;

    IF DB_ID('BD_SPRING') IS NULL
        THROW 50121, 'La persona no existe en SPRING (BD_SPRING no esta disponible).', 1;

    DECLARE @nomPersona varchar(150), @txtDocumento varchar(20), @nomArea varchar(200);

    EXEC sp_executesql N'
        SELECT @nombre = LEFT(TRIM(pm.NombreCompleto), 150), @documento = LEFT(TRIM(pm.Documento), 20)
        FROM BD_SPRING.dbo.PersonaMast pm
        WHERE pm.Persona = @persona;',
        N'@persona bigint, @nombre varchar(150) OUTPUT, @documento varchar(20) OUTPUT',
        @persona = @idePersona, @nombre = @nomPersona OUTPUT, @documento = @txtDocumento OUTPUT;

    IF @nomPersona IS NULL
        THROW 50121, 'La persona indicada no existe en SPRING.', 1;

    CREATE TABLE #areas (codArea varchar(20) NOT NULL, nomArea varchar(200) NOT NULL);
    INSERT INTO #areas (codArea, nomArea) EXEC proceso.usp_AreaSpring_Listar;

    SELECT @nomArea = nomArea FROM #areas WHERE codArea = TRIM(@codArea);
    IF @nomArea IS NULL
        THROW 50122, 'El area indicada no existe en SPRING.', 1;

    -- Igual que proceso.ufn_ClasificarCargo: solo esa gerencia entra al HH por proyecto.
    IF (@codDepartamento IS NOT NULL OR @codNivel IS NOT NULL)
       AND @nomArea COLLATE Latin1_General_CI_AI <> 'GERENCIA DE OPERACIONES'
        THROW 50158, 'El departamento y el nivel solo se asignan con el area GERENCIA DE OPERACIONES.', 1;

    -- Script 86: el gasto se reparte por las horas de cada departamento, y solo
    -- Operaciones registra horas.
    IF @fecInicio IS NOT NULL
       AND (@codDepartamento IS NULL OR @nomArea COLLATE Latin1_General_CI_AI <> 'GERENCIA DE OPERACIONES')
        THROW 50192, 'La asignacion por fechas requiere el area GERENCIA DE OPERACIONES y un departamento.', 1;

    BEGIN TRANSACTION;

    -- Dos altas simultaneas de la misma persona se validan una tras otra.
    DECLARE @recurso nvarchar(255) = CONCAT(N'ASIGNACION_AREA_', @numAnio, N'_', @numMes, N'_', @idePersona),
            @bloqueo int;
    EXEC @bloqueo = sp_getapplock @Resource = @recurso, @LockMode = 'Exclusive', @LockTimeout = 10000;
    IF @bloqueo < 0
        THROW 50124, 'Otro usuario esta registrando una asignacion de esta persona. Intente de nuevo.', 1;

    IF EXISTS (SELECT 1 FROM proceso.TMD_ASIGNACION_AREA
               WHERE numAnio = @numAnio AND numMes = @numMes AND idePersona = @idePersona AND flgEstado = 1
                 AND ideAsignacionArea <> ISNULL(@ideAsignacionArea, 0)
                 AND (fecInicio IS NULL OR @fecInicio IS NULL))
        THROW 50124, 'La persona ya tiene una asignacion de area en el periodo. Para registrar mas de una, todas deben tener rango de fechas.', 1;

    IF EXISTS (SELECT 1 FROM proceso.TMD_ASIGNACION_AREA
               WHERE numAnio = @numAnio AND numMes = @numMes AND idePersona = @idePersona AND flgEstado = 1
                 AND ideAsignacionArea <> ISNULL(@ideAsignacionArea, 0)
                 AND fecInicio <= @fecFin AND fecFin >= @fecInicio)
        THROW 50193, 'Las fechas se cruzan con otra asignacion de la persona en el periodo.', 1;

    IF @ideAsignacionArea IS NULL
    BEGIN
        INSERT INTO proceso.TMD_ASIGNACION_AREA
               (numAnio, numMes, idePersona, nomPersona, txtDocumento, codArea, nomArea, txtMotivo,
                codDepartamento, codNivel, txtPuesto, numRemuneracionBasica,
                fecInicio, fecFin, flgEstado, txtUsuarioCreacion)
        VALUES (@numAnio, @numMes, @idePersona, @nomPersona, @txtDocumento, TRIM(@codArea), @nomArea,
                TRIM(@txtMotivo), @codDepartamento, @codNivel, @txtPuesto, @numRemuneracionBasica,
                @fecInicio, @fecFin, 1, @txtUsuario);
        SET @ideAsignacionArea = SCOPE_IDENTITY();
    END
    ELSE
        UPDATE proceso.TMD_ASIGNACION_AREA
        SET codArea = TRIM(@codArea),
            nomArea = @nomArea,
            txtMotivo = TRIM(@txtMotivo),
            codDepartamento = @codDepartamento,
            codNivel = @codNivel,
            txtPuesto = @txtPuesto,
            numRemuneracionBasica = @numRemuneracionBasica,
            fecInicio = @fecInicio,
            fecFin = @fecFin,
            fecActualizacion = GETDATE(),
            txtUsuarioActualizacion = @txtUsuario
        WHERE ideAsignacionArea = @ideAsignacionArea;

    COMMIT TRANSACTION;

    -- Script 80: el registro de horas del periodo toma la asignacion al momento.
    BEGIN TRY
        EXEC registro.usp_PeriodoEmpleado_CompletarOrganizacion @numAnio = @numAnio, @numMes = @numMes;
    END TRY
    BEGIN CATCH
    END CATCH

    SELECT @ideAsignacionArea AS ideAsignacionArea;
END
GO

CREATE OR ALTER PROCEDURE proceso.usp_AsignacionArea_Replicar
    @numAnio    int,
    @numMes     int,
    @txtUsuario varchar(100)
AS
BEGIN
    SET NOCOUNT ON;

    IF EXISTS (SELECT 1 FROM registro.TMC_PERIODO
               WHERE numAnio = @numAnio AND numMes = @numMes AND flgEstado = 2)
        THROW 50120, 'El periodo esta cerrado: sus asignaciones de personal no se pueden modificar.', 1;

    DECLARE @numAnioOrigen int, @numMesOrigen int;

    SELECT TOP (1) @numAnioOrigen = numAnio, @numMesOrigen = numMes
    FROM proceso.TMD_ASIGNACION_AREA
    WHERE flgEstado = 1 AND numAnio * 100 + numMes < @numAnio * 100 + @numMes
    ORDER BY numAnio DESC, numMes DESC;

    IF @numAnioOrigen IS NULL
        THROW 50126, 'No hay un periodo anterior con asignaciones que replicar.', 1;

    INSERT INTO proceso.TMD_ASIGNACION_AREA
           (numAnio, numMes, idePersona, nomPersona, txtDocumento, codArea, nomArea, txtMotivo,
            codDepartamento, codNivel, txtPuesto, numRemuneracionBasica,
            flgEstado, txtUsuarioCreacion)
    SELECT @numAnio, @numMes, o.idePersona, o.nomPersona, o.txtDocumento, o.codArea, o.nomArea, o.txtMotivo,
           o.codDepartamento, o.codNivel, o.txtPuesto, o.numRemuneracionBasica,
           1, @txtUsuario
    FROM proceso.TMD_ASIGNACION_AREA o
    WHERE o.numAnio = @numAnioOrigen AND o.numMes = @numMesOrigen AND o.flgEstado = 1
      -- Script 86: las fechas son del mes de origen; esas no se copian.
      AND o.fecInicio IS NULL
      AND NOT EXISTS (SELECT 1 FROM proceso.TMD_ASIGNACION_AREA d
                      WHERE d.numAnio = @numAnio AND d.numMes = @numMes
                        AND d.idePersona = o.idePersona AND d.flgEstado = 1);
    DECLARE @numCopiadas int = @@ROWCOUNT;

    -- Script 80: el registro de horas del periodo toma la asignacion al momento.
    BEGIN TRY
        EXEC registro.usp_PeriodoEmpleado_CompletarOrganizacion @numAnio = @numAnio, @numMes = @numMes;
    END TRY
    BEGIN CATCH
    END CATCH

    SELECT @numAnioOrigen AS numAnioOrigen, @numMesOrigen AS numMesOrigen, @numCopiadas AS numCopiadas,
           (SELECT COUNT(*) FROM proceso.TMD_ASIGNACION_AREA
            WHERE numAnio = @numAnioOrigen AND numMes = @numMesOrigen AND flgEstado = 1
              AND fecInicio IS NOT NULL) AS numPorFechas;
END
GO
