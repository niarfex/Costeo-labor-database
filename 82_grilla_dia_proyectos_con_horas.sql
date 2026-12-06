/* =========================================================================
   82 - La grilla por dia lista tambien los proyectos que solo tienen horas

   La grilla por dia armaba sus filas solo con registro.TMD_PERIODO_PROYECTO
   (los proyectos que el trabajador agrego al periodo), pero el total del dia
   sale de registro.TMD_REGISTRO_HORADIA. Si un trabajador tenia horas en un
   proyecto sin la fila del periodo, la pantalla mostraba el total sin las
   filas que lo componen: horas que no se podian ver ni editar.

   Paso con tres trabajadores de enero a junio de 2025, cuyas horas se
   cargaron sin esa fila. La grilla por mes ya cubria el caso desde el script
   69: lista tambien los proyectos con horas registradas.

   1. registro.usp_RegistroHoraDia_ListarProyectos devuelve la union de los
      proyectos agregados al periodo y los que tienen horas por dia del
      trabajador. Si un proyecto esta en los dos, gana la fila del periodo.
      Se compara por el codigo de 12 digitos: los periodos antiguos guardan
      algunos con 6.

   2. registro.usp_PeriodoProyecto_Eliminar acepta quitar un proyecto que
      solo tiene horas, sin fila del periodo; antes respondia "El proyecto no
      esta agregado en el periodo". El resto no cambia: da de baja sus horas
      y, si existe, la fila del periodo.

   No se corrigen los datos: guardar horas no depende de la fila del periodo,
   asi que con este cambio esas horas ya se ven y se editan.

   Requiere el script 35.

   Idempotente.
   ========================================================================= */

USE [COSTO_LABOR];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* -------------------------------------------------------------------------
   1. Proyectos de la grilla por dia
   ------------------------------------------------------------------------- */

CREATE OR ALTER PROCEDURE registro.usp_RegistroHoraDia_ListarProyectos
    @numAnio     int,
    @numMes      int,
    @ideEmpleado bigint
AS
BEGIN
    SET NOCOUNT ON;

    WITH proyectos AS (
        SELECT pp.codProyecto, pp.nomProyecto, pp.ideEmpleado, pp.nomEmpleado, 1 AS numPrioridad
        FROM registro.TMD_PERIODO_PROYECTO pp
        WHERE pp.numAnio = @numAnio
          AND pp.numMes  = @numMes
          AND pp.ideEmpleado = @ideEmpleado
          AND pp.flgEstado = 1

        UNION ALL

        SELECT r.codProyecto, r.nomProyecto, r.ideEmpleado, r.nomEmpleado, 2
        FROM registro.TMD_REGISTRO_HORADIA r
        WHERE r.numAnio = @numAnio
          AND r.numMes  = @numMes
          AND r.ideEmpleado = @ideEmpleado
          AND r.flgEstado = 1
    ),
    unicos AS (
        SELECT codProyecto, nomProyecto, ideEmpleado, nomEmpleado,
               ROW_NUMBER() OVER (
                   PARTITION BY CASE WHEN LEN(codProyecto) = 6 THEN CONCAT('000000', codProyecto)
                                     ELSE codProyecto END
                   ORDER BY numPrioridad) AS numOrden
        FROM proyectos
    )
    SELECT codProyecto, nomProyecto, ideEmpleado, nomEmpleado
    FROM unicos
    WHERE numOrden = 1
    ORDER BY codProyecto;
END
GO

/* -------------------------------------------------------------------------
   2. Quitar un proyecto del periodo (version del script 35)
   ------------------------------------------------------------------------- */

CREATE OR ALTER PROCEDURE registro.usp_PeriodoProyecto_Eliminar
    @numAnio     int,
    @numMes      int,
    @ideEmpleado bigint,
    @codProyecto varchar(30),
    @txtUsuario  varchar(30)
AS
BEGIN
    SET NOCOUNT ON;

    SET @codProyecto = TRIM(@codProyecto);

    DECLARE @flgPeriodo int =
        (SELECT flgEstado FROM registro.TMC_PERIODO
         WHERE numAnio = @numAnio AND numMes = @numMes);

    IF @flgPeriodo IS NULL OR @flgPeriodo <> 1
        THROW 50010, 'El periodo no existe o se encuentra cerrado.', 1;

    -- Script 82: tambien se puede quitar un proyecto que solo tiene horas.
    IF NOT EXISTS (SELECT 1 FROM registro.TMD_PERIODO_PROYECTO
                   WHERE numAnio = @numAnio AND numMes = @numMes
                     AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
                     AND flgEstado = 1)
       AND NOT EXISTS (SELECT 1 FROM registro.TMD_REGISTRO_HORADIA
                       WHERE numAnio = @numAnio AND numMes = @numMes
                         AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
                         AND flgEstado = 1)
        THROW 50062, 'El proyecto no esta agregado en el periodo.', 1;

    IF EXISTS (SELECT 1
               FROM registro.TMD_REGISTRO_HORADIA r
               JOIN registro.TMD_REGISTRO_HORADIA_VALIDACION v
                 ON v.ideRegistroHoradia = r.ideRegistroHoradia
               WHERE r.numAnio = @numAnio AND r.numMes = @numMes
                 AND r.ideEmpleado = @ideEmpleado AND r.codProyecto = @codProyecto
                 AND r.flgEstado = 1)
       OR EXISTS (SELECT 1
                  FROM registro.TMD_REGISTRO_HORAMES r
                  JOIN registro.TMD_REGISTRO_HORAMES_VALIDACION v
                    ON v.ideRegistroHorames = r.ideRegistroHorames
                  WHERE r.numAnio = @numAnio AND r.numMes = @numMes
                    AND r.ideEmpleado = @ideEmpleado AND r.codProyecto = @codProyecto
                    AND r.flgEstado = 1)
        THROW 50063, 'La jefatura ya valido horas de este proyecto; no se puede quitar.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        UPDATE t
        SET t.flgEstado               = 0,
            t.fecActualizacion        = GETDATE(),
            t.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORADIA_ACTTAREA t
        JOIN registro.TMD_REGISTRO_HORADIA_ACT a ON a.ideRegistroHoradiaAct = t.ideRegistroHoradiaAct
        JOIN registro.TMD_REGISTRO_HORADIA r ON r.ideRegistroHoradia = a.ideRegistroHoradia
        WHERE r.numAnio = @numAnio AND r.numMes = @numMes
          AND r.ideEmpleado = @ideEmpleado AND r.codProyecto = @codProyecto
          AND r.flgEstado = 1 AND t.flgEstado = 1;

        UPDATE a
        SET a.flgEstado               = 0,
            a.fecActualizacion        = GETDATE(),
            a.txtUsuarioActualizacion = @txtUsuario
        FROM registro.TMD_REGISTRO_HORADIA_ACT a
        JOIN registro.TMD_REGISTRO_HORADIA r ON r.ideRegistroHoradia = a.ideRegistroHoradia
        WHERE r.numAnio = @numAnio AND r.numMes = @numMes
          AND r.ideEmpleado = @ideEmpleado AND r.codProyecto = @codProyecto
          AND r.flgEstado = 1 AND a.flgEstado = 1;

        UPDATE registro.TMD_REGISTRO_HORADIA
        SET flgEstado               = 0,
            fecActualizacion        = GETDATE(),
            txtUsuarioActualizacion = @txtUsuario
        WHERE numAnio = @numAnio AND numMes = @numMes
          AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
          AND flgEstado = 1;

        UPDATE registro.TMD_REGISTRO_HORAMES
        SET flgEstado               = 0,
            fecActualizacion        = GETDATE(),
            txtUsuarioActualizacion = @txtUsuario
        WHERE numAnio = @numAnio AND numMes = @numMes
          AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
          AND flgEstado = 1;

        UPDATE registro.TMD_PERIODO_PROYECTO
        SET flgEstado               = 0,
            fecActualizacion        = GETDATE(),
            txtUsuarioActualizacion = @txtUsuario
        WHERE numAnio = @numAnio AND numMes = @numMes
          AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
          AND flgEstado = 1;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO
