/* =========================================================================
   87 - Carga de horas diarias desde Excel

   Planilla de horas de Contabilidad: FECHA, MES, COLABORADOR, DPTO, PROYECTO,
   HH y COMENTARIO, con uno o varios meses por archivo.

   1. registro.TYPE_CARGA_HORADIA_FILA: las filas con horas del archivo.
   2. registro.ufn_NombreComparable: el nombre sin comas ni espacios dobles.
   3. registro.usp_RegistroHoraDia_CargarExcel: valida todas las filas y, solo
      si ninguna tiene error, registra las horas en una transaccion. El
      colaborador debe estar en SPRING, el proyecto activo en el periodo y el
      departamento ser el de SPRING o el de la asignacion de personal a areas
      en la fecha. Si los dias del archivo ya tienen horas, no registra y
      devuelve cuantas son, salvo con @flgReemplazar = 1: el dia queda como en
      el archivo.

   Requiere el script 86.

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

IF COL_LENGTH('proceso.TMD_ASIGNACION_AREA', 'fecInicio') IS NULL
    THROW 50195, 'Falta fecInicio en proceso.TMD_ASIGNACION_AREA: ejecute antes el script 86.', 1;
GO

/* 1. Tipo de tabla */

IF TYPE_ID('registro.TYPE_CARGA_HORADIA_FILA') IS NULL
    CREATE TYPE registro.TYPE_CARGA_HORADIA_FILA AS TABLE (
        numFila         int          NOT NULL PRIMARY KEY,
        fecLabor        date         NOT NULL,
        nomColaborador  varchar(200) NOT NULL,
        codDepartamento varchar(20)  NOT NULL,
        codProyecto     varchar(30)  NOT NULL,
        numHoras        decimal(6,3) NOT NULL,
        txtComentario   varchar(250) NULL
    );
GO

/* 2. Nombre comparable */

CREATE OR ALTER FUNCTION registro.ufn_NombreComparable (@nombre varchar(200))
RETURNS varchar(200)
AS
BEGIN
    -- CHAR(160) es el espacio duro que deja copiar y pegar.
    DECLARE @texto varchar(1000) =
        TRIM(REPLACE(REPLACE(REPLACE(@nombre, ',', ' '), CHAR(160), ' '), CHAR(9), ' '));
    SET @texto = REPLACE(REPLACE(REPLACE(@texto, ' ', '<>'), '><', ''), '<>', ' ');
    RETURN LEFT(@texto, 200);
END
GO

/* 3. Carga */

CREATE OR ALTER PROCEDURE registro.usp_RegistroHoraDia_CargarExcel
    @filas          registro.TYPE_CARGA_HORADIA_FILA READONLY,
    @flgReemplazar  bit = 0,
    @flgSoloValidar bit = 0,
    @txtUsuario     varchar(30)
AS
BEGIN
    SET NOCOUNT ON;
    -- Sin esto y sin el TRY, una validacion que falla se salta y la carga sigue.
    SET XACT_ABORT ON;

    BEGIN TRY

    IF DB_ID('BD_SPRING') IS NULL
        THROW 50200, 'No hay conexion con SPRING para validar a los colaboradores.', 1;

    BEGIN TRANSACTION;

    -- Una carga a la vez: la segunda espera y ve las horas que dejo la primera.
    DECLARE @bloqueo int;
    EXEC @bloqueo = sp_getapplock @Resource = 'registro.usp_RegistroHoraDia_CargarExcel', @LockMode = 'Exclusive',
                                  @LockOwner = 'Transaction', @LockTimeout = 60000;
    IF @bloqueo < 0
        THROW 50201, 'Hay otra carga de horas en curso. Intente en unos minutos.', 1;

    CREATE TABLE #errores (
        numFila  int          NOT NULL,
        codError varchar(30)  NOT NULL,
        txtDato1 varchar(200) NOT NULL DEFAULT (''),
        txtDato2 varchar(200) NOT NULL DEFAULT (''),
        txtDato3 varchar(200) NOT NULL DEFAULT (''),
        txtDato4 varchar(200) NOT NULL DEFAULT ('')
    );

    -- Con otro nombre que el #personal de usp_PeriodoEmpleado_CompletarOrganizacion, que
    -- se llama al final: si aquel se compilaba aqui tomaba esta tabla y fallaba.
    CREATE TABLE #personalCarga (
        ideEmpleado  bigint       NOT NULL PRIMARY KEY,
        nomEmpleado  varchar(200) COLLATE DATABASE_DEFAULT NOT NULL,
        nomComparable varchar(200) COLLATE Latin1_General_CI_AI NULL,
        fecCese      date         NULL,
        Area         varchar(200) COLLATE DATABASE_DEFAULT NULL,
        Departamento varchar(200) COLLATE DATABASE_DEFAULT NULL,
        Cargo        varchar(200) COLLATE DATABASE_DEFAULT NULL
    );

    INSERT INTO #personalCarga (ideEmpleado, nomEmpleado, fecCese, Area, Departamento, Cargo)
    EXEC sp_executesql N'
        SELECT em.Empleado, CAST(TRIM(pm.NombreCompleto) AS varchar(200)), CAST(em.FechaCese AS date),
               TRIM(hrdiv.DescripcionLarga), TRIM(hrdep.Descripcion), TRIM(hre.Descripcion)
        FROM BD_SPRING.dbo.EmpleadoMast AS em
        JOIN BD_SPRING.dbo.PersonaMast AS pm ON pm.Persona = em.Empleado
        LEFT JOIN BD_SPRING.dbo.HR_PuestoEmpresa AS hre ON hre.CodigoPuesto = em.CodigoCargo
        LEFT JOIN BD_SPRING.dbo.HR_Departamento AS hrdep ON hrdep.Departamento = em.DepartamentoOperacional
        LEFT JOIN BD_SPRING.dbo.HR_Division AS hrdiv ON hrdiv.Division = em.Division
        WHERE pm.NombreCompleto IS NOT NULL
          -- EstadoEmpleado 3: fichas sin ingreso ni cese que repiten el nombre de un
          -- trabajador (RAMOS QUISPE, TORREJON VERGARA) y lo dejaban como repetido.
          AND em.EstadoEmpleado <> 3;';

    UPDATE #personalCarga SET nomComparable = registro.ufn_NombreComparable(nomEmpleado);

    CREATE TABLE #proyectos (
        codProyecto varchar(30) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,
        flgActivo   bit NOT NULL
    );

    INSERT INTO #proyectos (codProyecto, flgActivo)
    EXEC sp_executesql N'
        SELECT CAST(TRIM(afe) AS varchar(30)), MAX(CASE WHEN UPPER(TRIM(status)) = ''A'' THEN 1 ELSE 0 END)
        FROM BD_SPRING.dbo.afemst
        WHERE afe IS NOT NULL
        GROUP BY CAST(TRIM(afe) AS varchar(30));';

    CREATE TABLE #filas (
        numFila         int          NOT NULL PRIMARY KEY,
        fecLabor        date         NOT NULL,
        numAnio         int          NOT NULL,
        numMes          int          NOT NULL,
        nomColaborador  varchar(200) COLLATE DATABASE_DEFAULT NOT NULL,
        nomComparable   varchar(200) COLLATE Latin1_General_CI_AI NOT NULL,
        codDepartamento varchar(20)  COLLATE DATABASE_DEFAULT NOT NULL,
        codProyecto     varchar(30)  COLLATE DATABASE_DEFAULT NOT NULL,
        numHoras        decimal(6,3) NOT NULL,
        txtComentario   varchar(250) COLLATE DATABASE_DEFAULT NULL,
        ideEmpleado     bigint       NULL,
        nomEmpleado     varchar(200) COLLATE DATABASE_DEFAULT NULL,
        nomProyecto     varchar(200) COLLATE DATABASE_DEFAULT NULL
    );

    INSERT INTO #filas (numFila, fecLabor, numAnio, numMes, nomColaborador, nomComparable, codDepartamento,
                        codProyecto, numHoras, txtComentario)
    SELECT numFila, fecLabor, YEAR(fecLabor), MONTH(fecLabor), TRIM(nomColaborador),
           registro.ufn_NombreComparable(nomColaborador), UPPER(TRIM(codDepartamento)),
           TRIM(codProyecto), numHoras, NULLIF(TRIM(txtComentario), '')
    FROM @filas;

    /* Periodo y fecha */

    INSERT INTO #errores (numFila, codError, txtDato1)
    SELECT f.numFila, 'PERIODO_CERRADO', RIGHT(CONVERT(varchar(10), f.fecLabor, 103), 7)
    FROM #filas f
    WHERE NOT EXISTS (SELECT 1 FROM registro.TMC_PERIODO p
                      WHERE p.numAnio = f.numAnio AND p.numMes = f.numMes AND p.flgEstado = 1);

    INSERT INTO #errores (numFila, codError, txtDato1)
    SELECT numFila, 'FECHA_FUTURA', CONVERT(varchar(10), fecLabor, 103)
    FROM #filas
    WHERE fecLabor > CAST(GETDATE() AS date);

    /* Colaborador: un solo trabajador de SPRING con ese nombre, no cesado antes del periodo */

    SELECT n.nomComparable, n.numAnio, n.numMes,
           COUNT(p.ideEmpleado) AS numTotal,
           COUNT(v.vigente) AS numVigentes,
           MAX(v.vigente) AS ideEmpleado,
           MAX(p.fecCese) AS fecCese
    INTO #nombres
    FROM (SELECT DISTINCT nomComparable, numAnio, numMes FROM #filas) n
    LEFT JOIN #personalCarga p ON p.nomComparable = n.nomComparable
    OUTER APPLY (SELECT CASE WHEN p.fecCese IS NULL
                               OR n.numAnio * 100 + n.numMes <= YEAR(p.fecCese) * 100 + MONTH(p.fecCese)
                             THEN p.ideEmpleado END AS vigente) v
    GROUP BY n.nomComparable, n.numAnio, n.numMes;

    UPDATE f
    SET f.ideEmpleado = p.ideEmpleado,
        f.nomEmpleado = p.nomEmpleado
    FROM #filas f
    JOIN #nombres n ON n.nomComparable = f.nomComparable AND n.numAnio = f.numAnio AND n.numMes = f.numMes
                   AND n.numVigentes = 1
    JOIN #personalCarga p ON p.ideEmpleado = n.ideEmpleado;

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2)
    SELECT f.numFila,
           CASE WHEN n.numTotal = 0 THEN 'COLABORADOR_NO_EXISTE'
                WHEN n.numVigentes = 0 THEN 'COLABORADOR_CESADO'
                ELSE 'COLABORADOR_REPETIDO' END,
           f.nomColaborador,
           CASE WHEN n.numTotal > 0 AND n.numVigentes = 0 THEN CONVERT(varchar(10), n.fecCese, 103)
                ELSE CAST(n.numVigentes AS varchar(10)) END
    FROM #filas f
    JOIN #nombres n ON n.nomComparable = f.nomComparable AND n.numAnio = f.numAnio AND n.numMes = f.numMes
    WHERE n.numVigentes <> 1;

    /* Proyecto: existe en SPRING y esta activo alli y en el periodo */

    UPDATE f
    SET f.nomProyecto = e.nomProyecto
    FROM #filas f
    JOIN #proyectos p ON p.codProyecto = f.codProyecto AND p.flgActivo = 1
    JOIN proceso.TMD_ESTADO_PROYECTO e ON e.numAnio = f.numAnio AND e.numMes = f.numMes
                                      AND e.codProyecto = f.codProyecto
                                      AND e.flgEstado = 1 AND e.flgActivoCostoLabor = 1;

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2)
    SELECT f.numFila,
           CASE WHEN p.codProyecto IS NULL THEN 'PROYECTO_NO_EXISTE'
                WHEN p.flgActivo = 0 THEN 'PROYECTO_INACTIVO'
                ELSE 'PROYECTO_NO_ACTIVO' END,
           f.codProyecto,
           CASE WHEN p.flgActivo = 1 THEN RIGHT(CONVERT(varchar(10), f.fecLabor, 103), 7) ELSE '' END
    FROM #filas f
    LEFT JOIN #proyectos p ON p.codProyecto = f.codProyecto
    WHERE f.nomProyecto IS NULL;

    /* Departamento de la fecha: el de la asignacion que la cubre o el de SPRING */

    SELECT d.ideEmpleado, d.fecLabor,
           COALESCE(a.codDepartamento, c.codDepartamento,
                    CASE WHEN COALESCE(a.nomArea, p.Area) COLLATE Latin1_General_CI_AI = 'GERENCIA DE INVERSION PRIVADA'
                         THEN 'GIP' END) AS codDepartamento
    INTO #departamentos
    FROM (SELECT DISTINCT ideEmpleado, fecLabor, numAnio, numMes FROM #filas WHERE ideEmpleado IS NOT NULL) d
    JOIN #personalCarga p ON p.ideEmpleado = d.ideEmpleado
    LEFT JOIN proceso.TMD_ASIGNACION_AREA a
           ON a.numAnio = d.numAnio AND a.numMes = d.numMes AND a.idePersona = d.ideEmpleado AND a.flgEstado = 1
          AND (a.fecInicio IS NULL OR d.fecLabor BETWEEN a.fecInicio AND a.fecFin)
    OUTER APPLY proceso.ufn_ClasificarCargo(COALESCE(a.nomArea, p.Area), p.Departamento,
                                            COALESCE(a.txtPuesto, p.Cargo)) c;

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2, txtDato3, txtDato4)
    SELECT f.numFila,
           CASE WHEN d.codDepartamento IS NULL THEN 'SIN_DEPARTAMENTO' ELSE 'DEPARTAMENTO_DISTINTO' END,
           f.nomColaborador, RIGHT(CONVERT(varchar(10), f.fecLabor, 103), 7), f.codDepartamento, ISNULL(d.codDepartamento, '')
    FROM #filas f
    JOIN #departamentos d ON d.ideEmpleado = f.ideEmpleado AND d.fecLabor = f.fecLabor
    WHERE d.codDepartamento IS NULL
       OR d.codDepartamento COLLATE Latin1_General_CI_AI <> f.codDepartamento COLLATE Latin1_General_CI_AI;

    /* Duplicados y tope del dia */

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2, txtDato3, txtDato4)
    SELECT numFila, 'DUPLICADO', nomColaborador, CONVERT(varchar(10), fecLabor, 103), codProyecto,
           CAST(numPrimera AS varchar(10))
    FROM (SELECT numFila, nomColaborador, fecLabor, codProyecto,
                 MIN(numFila) OVER (PARTITION BY nomComparable, fecLabor, codProyecto) AS numPrimera
          FROM #filas) x
    WHERE numFila <> numPrimera;

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2, txtDato3)
    SELECT MIN(numFila), 'MAS_DE_24_HORAS', MIN(nomColaborador), CONVERT(varchar(10), fecLabor, 103),
           CAST(SUM(numHoras) AS varchar(20))
    FROM #filas
    GROUP BY nomComparable, fecLabor
    HAVING SUM(numHoras) > 24;

    /* Lo validado por la jefatura no cambia */

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2)
    SELECT f.numFila, 'DIA_VALIDADO', f.nomColaborador, CONVERT(varchar(10), f.fecLabor, 103)
    FROM #filas f
    JOIN registro.VW_REGISTRO_HORADIA_ESTADO v
      ON v.ideEmpleado = f.ideEmpleado AND v.fecLabor = f.fecLabor AND v.codEstadoValidacion = 'CONFORME';

    INSERT INTO #errores (numFila, codError, txtDato1, txtDato2)
    SELECT f.numFila, 'MES_VALIDADO', f.nomColaborador, RIGHT(CONVERT(varchar(10), f.fecLabor, 103), 7)
    FROM #filas f
    JOIN registro.VW_REGISTRO_HORAMES_ESTADO v
      ON v.ideEmpleado = f.ideEmpleado AND v.numAnio = f.numAnio AND v.numMes = f.numMes
     AND v.codEstadoValidacion = 'CONFORME';

    /* Horas que ya estan registradas en los dias del archivo */

    SELECT DISTINCT ideEmpleado, fecLabor INTO #dias FROM #filas WHERE ideEmpleado IS NOT NULL;
    SELECT DISTINCT ideEmpleado, numAnio, numMes INTO #meses FROM #filas WHERE ideEmpleado IS NOT NULL;

    -- Quien registraba ese mes por mes y no por dia: sus horas del mes se reemplazan enteras.
    SELECT h.ideRegistroHorames, h.ideEmpleado, h.numHoras
    INTO #solomes
    FROM registro.TMD_REGISTRO_HORAMES h
    JOIN #meses m ON m.ideEmpleado = h.ideEmpleado AND m.numAnio = h.numAnio AND m.numMes = h.numMes
    WHERE h.flgEstado = 1
      AND NOT EXISTS (SELECT 1 FROM registro.TMD_REGISTRO_HORADIA r
                      WHERE r.ideEmpleado = h.ideEmpleado AND r.numAnio = h.numAnio AND r.numMes = h.numMes
                        AND r.flgEstado = 1);

    DECLARE @numRegistros int, @numTrabajadores int, @numHoras decimal(12,3), @numCargadas int = 0;

    SELECT @numRegistros = COUNT(*), @numTrabajadores = COUNT(DISTINCT ideEmpleado), @numHoras = ISNULL(SUM(numHoras), 0)
    FROM (SELECT r.ideEmpleado, r.numHoras
          FROM registro.TMD_REGISTRO_HORADIA r
          JOIN #dias d ON d.ideEmpleado = r.ideEmpleado AND d.fecLabor = r.fecLabor
          WHERE r.flgEstado = 1 AND r.numHoras > 0
          UNION ALL
          SELECT ideEmpleado, numHoras FROM #solomes WHERE numHoras > 0) x;

    IF @flgSoloValidar = 0
       AND NOT EXISTS (SELECT 1 FROM #errores)
       AND (@numRegistros = 0 OR @flgReemplazar = 1)
    BEGIN
        -- Los periodos anteriores guardaban el codigo con 6 digitos: si el
        -- trabajador ya tiene asi el proyecto en el mes, se conserva.
        UPDATE f
        SET f.codProyecto = RIGHT(f.codProyecto, 6)
        FROM #filas f
        WHERE LEN(f.codProyecto) = 12 AND LEFT(f.codProyecto, 6) = '000000'
          AND EXISTS (SELECT 1 FROM registro.TMD_PERIODO_PROYECTO p
                      WHERE p.numAnio = f.numAnio AND p.numMes = f.numMes AND p.ideEmpleado = f.ideEmpleado
                        AND p.flgEstado = 1 AND p.codProyecto = RIGHT(f.codProyecto, 6))
          AND NOT EXISTS (SELECT 1 FROM registro.TMD_PERIODO_PROYECTO p
                          WHERE p.numAnio = f.numAnio AND p.numMes = f.numMes AND p.ideEmpleado = f.ideEmpleado
                            AND p.flgEstado = 1 AND p.codProyecto = f.codProyecto);

        UPDATE t
        SET t.flgEstado = 0, t.fecActualizacion = GETDATE(), t.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORAMES_ACTTAREA t
        JOIN registro.TMD_REGISTRO_HORAMES_ACT a ON a.ideRegistroHoramesAct = t.ideRegistroHoramesAct
        JOIN #solomes s ON s.ideRegistroHorames = a.ideRegistroHorames
        WHERE t.flgEstado = 1;

        UPDATE a
        SET a.flgEstado = 0, a.fecActualizacion = GETDATE(), a.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORAMES_ACT a
        JOIN #solomes s ON s.ideRegistroHorames = a.ideRegistroHorames
        WHERE a.flgEstado = 1;

        UPDATE h
        SET h.flgEstado = 0, h.fecActualizacion = GETDATE(), h.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORAMES h
        JOIN #solomes s ON s.ideRegistroHorames = h.ideRegistroHorames;

        -- El detalle por actividad y tarea sumaba las horas anteriores.
        UPDATE t
        SET t.flgEstado = 0, t.fecActualizacion = GETDATE(), t.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORADIA_ACTTAREA t
        JOIN registro.TMD_REGISTRO_HORADIA_ACT a ON a.ideRegistroHoradiaAct = t.ideRegistroHoradiaAct
        JOIN registro.TMD_REGISTRO_HORADIA r ON r.ideRegistroHoradia = a.ideRegistroHoradia AND r.flgEstado = 1
        JOIN #dias d ON d.ideEmpleado = r.ideEmpleado AND d.fecLabor = r.fecLabor
        WHERE t.flgEstado = 1;

        UPDATE a
        SET a.flgEstado = 0, a.fecActualizacion = GETDATE(), a.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORADIA_ACT a
        JOIN registro.TMD_REGISTRO_HORADIA r ON r.ideRegistroHoradia = a.ideRegistroHoradia AND r.flgEstado = 1
        JOIN #dias d ON d.ideEmpleado = r.ideEmpleado AND d.fecLabor = r.fecLabor
        WHERE a.flgEstado = 1;

        UPDATE r
        SET r.flgEstado = 0, r.fecActualizacion = GETDATE(), r.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORADIA r
        JOIN #dias d ON d.ideEmpleado = r.ideEmpleado AND d.fecLabor = r.fecLabor
        WHERE r.flgEstado = 1
          AND NOT EXISTS (SELECT 1 FROM #filas f
                          WHERE f.ideEmpleado = r.ideEmpleado AND f.fecLabor = r.fecLabor
                            AND f.codProyecto = r.codProyecto);

        UPDATE r
        SET r.numHoras = f.numHoras, r.txtObservaciones = f.txtComentario,
            r.fecActualizacion = GETDATE(), r.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORADIA r
        JOIN #filas f ON f.ideEmpleado = r.ideEmpleado AND f.fecLabor = r.fecLabor
                     AND f.codProyecto = r.codProyecto
        WHERE r.flgEstado = 1;

        INSERT INTO registro.TMD_REGISTRO_HORADIA
              (idePeriodo, numAnio, numMes, numDia, codProyecto, nomProyecto, ideEmpleado, nomEmpleado,
               fecLabor, numHoras, txtObservaciones, flgEstado, txtUsuarioCreacion)
        SELECT p.idePeriodo, f.numAnio, f.numMes, DAY(f.fecLabor), f.codProyecto, f.nomProyecto, f.ideEmpleado,
               f.nomEmpleado, f.fecLabor, f.numHoras, f.txtComentario, 1, @txtUsuario
        FROM #filas f
        JOIN registro.TMC_PERIODO p ON p.numAnio = f.numAnio AND p.numMes = f.numMes AND p.flgEstado = 1
        WHERE NOT EXISTS (SELECT 1 FROM registro.TMD_REGISTRO_HORADIA r
                          WHERE r.ideEmpleado = f.ideEmpleado AND r.fecLabor = f.fecLabor
                            AND r.codProyecto = f.codProyecto AND r.flgEstado = 1);

        -- Trabajador y proyectos del periodo, para que la grilla los muestre.
        INSERT INTO registro.TMD_PERIODO_EMPLEADO
              (idePeriodo, numAnio, numMes, ideEmpleado, nomEmpleado, flgEstado, txtUsuarioCreacion)
        SELECT p.idePeriodo, m.numAnio, m.numMes, m.ideEmpleado, e.nomEmpleado, 1, @txtUsuario
        FROM #meses m
        JOIN #personalCarga e ON e.ideEmpleado = m.ideEmpleado
        JOIN registro.TMC_PERIODO p ON p.numAnio = m.numAnio AND p.numMes = m.numMes AND p.flgEstado = 1
        WHERE NOT EXISTS (SELECT 1 FROM registro.TMD_PERIODO_EMPLEADO pe WITH (UPDLOCK, HOLDLOCK)
                          WHERE pe.numAnio = m.numAnio AND pe.numMes = m.numMes
                            AND pe.ideEmpleado = m.ideEmpleado AND pe.flgEstado = 1);

        INSERT INTO registro.TMD_PERIODO_PROYECTO
              (idePeriodo, numAnio, numMes, codProyecto, nomProyecto, ideEmpleado, nomEmpleado,
               flgEstado, txtUsuarioCreacion)
        SELECT p.idePeriodo, f.numAnio, f.numMes, f.codProyecto, MAX(f.nomProyecto), f.ideEmpleado,
               MAX(f.nomEmpleado), 1, @txtUsuario
        FROM #filas f
        JOIN registro.TMC_PERIODO p ON p.numAnio = f.numAnio AND p.numMes = f.numMes AND p.flgEstado = 1
        WHERE NOT EXISTS (SELECT 1 FROM registro.TMD_PERIODO_PROYECTO pp
                          WHERE pp.numAnio = f.numAnio AND pp.numMes = f.numMes AND pp.ideEmpleado = f.ideEmpleado
                            AND pp.codProyecto = f.codProyecto AND pp.flgEstado = 1)
        GROUP BY p.idePeriodo, f.numAnio, f.numMes, f.codProyecto, f.ideEmpleado;

        -- Consolidado mensual, como registro.usp_RegistroHoraMes_Consolidar.
        SELECT r.ideEmpleado, r.numAnio, r.numMes, r.codProyecto, MAX(r.idePeriodo) AS idePeriodo,
               MAX(r.nomProyecto) AS nomProyecto, MAX(r.nomEmpleado) AS nomEmpleado, SUM(r.numHoras) AS numHoras
        INTO #consolidado
        FROM registro.TMD_REGISTRO_HORADIA r
        JOIN #meses m ON m.ideEmpleado = r.ideEmpleado AND m.numAnio = r.numAnio AND m.numMes = r.numMes
        WHERE r.flgEstado = 1
        GROUP BY r.ideEmpleado, r.numAnio, r.numMes, r.codProyecto;

        UPDATE h
        SET h.numHoras = ISNULL(c.numHoras, 0), h.fecActualizacion = GETDATE(),
            h.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORAMES h
        JOIN #meses m ON m.ideEmpleado = h.ideEmpleado AND m.numAnio = h.numAnio AND m.numMes = h.numMes
        LEFT JOIN #consolidado c ON c.ideEmpleado = h.ideEmpleado AND c.numAnio = h.numAnio
                                AND c.numMes = h.numMes AND c.codProyecto = h.codProyecto
        WHERE h.flgEstado = 1 AND h.numHoras <> ISNULL(c.numHoras, 0);

        INSERT INTO registro.TMD_REGISTRO_HORAMES
              (idePeriodo, numAnio, numMes, numHoras, codProyecto, nomProyecto, ideEmpleado, nomEmpleado,
               flgEstado, txtUsuarioCreacion)
        SELECT c.idePeriodo, c.numAnio, c.numMes, c.numHoras, c.codProyecto, c.nomProyecto, c.ideEmpleado,
               c.nomEmpleado, 1, @txtUsuario
        FROM #consolidado c
        WHERE c.numHoras > 0
          AND NOT EXISTS (SELECT 1 FROM registro.TMD_REGISTRO_HORAMES h
                          WHERE h.ideEmpleado = c.ideEmpleado AND h.numAnio = c.numAnio AND h.numMes = c.numMes
                            AND h.codProyecto = c.codProyecto AND h.flgEstado = 1);

        SET @numCargadas = (SELECT COUNT(*) FROM #filas);

    END

    COMMIT TRANSACTION;

    IF @numCargadas > 0
    BEGIN
        -- Como en las otras altas: fuera de la transaccion y sin propagar el error.
        DECLARE @numAnio int, @numMes int;
        DECLARE periodos CURSOR LOCAL FAST_FORWARD FOR SELECT DISTINCT numAnio, numMes FROM #meses;
        OPEN periodos;
        FETCH NEXT FROM periodos INTO @numAnio, @numMes;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                EXEC registro.usp_PeriodoEmpleado_CompletarOrganizacion @numAnio = @numAnio, @numMes = @numMes;
            END TRY
            BEGIN CATCH
            END CATCH
            FETCH NEXT FROM periodos INTO @numAnio, @numMes;
        END
        CLOSE periodos;
        DEALLOCATE periodos;
    END

    -- Un mismo problema en muchas filas sale una vez, con la primera y cuantas son.
    SELECT MIN(numFila) AS numFila, COUNT(*) AS numFilas, codError, txtDato1, txtDato2, txtDato3, txtDato4
    FROM #errores
    GROUP BY codError, txtDato1, txtDato2, txtDato3, txtDato4
    ORDER BY MIN(numFila), codError;

    SELECT @numCargadas AS numCargadas, @numRegistros AS numRegistros, @numTrabajadores AS numTrabajadores,
           @numHoras AS numHoras;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO
