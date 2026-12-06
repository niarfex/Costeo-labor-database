/* =========================================================================
   83 - Las horas se registran con hasta tres decimales

   Pedido de los usuarios (06/12), confirmado por el analista: registro y
   visualizacion de horas con tres decimales, por dia y por mes. Hasta ahora
   la base las guardaba como decimal(5,2) y redondeaba en silencio cualquier
   tercer decimal.

   Pasan a decimal(6,3): mismo rango entero (hasta 999), un decimal mas. Es
   un ensanchamiento, asi que las horas ya registradas no cambian.

     1. Se quitan los dos indices de la grilla, que incluyen numHoras: una
        columna indexada no se puede alterar.
     2. numHoras pasa a decimal(6,3) en las seis tablas del registro de horas
        (dia y mes, con sus actividades y tareas).
     3. Se vuelven a crear los indices, con la misma definicion de los
        scripts 12 y 20.
     4. Los cuatro tipos tabla del modal se recrean con decimal(6,3). Un tipo
        no se puede alterar ni borrar mientras un procedimiento lo use, asi
        que antes se quitan los dos procedimientos de guardado.
     5. Se vuelven a crear los procedimientos que manejan horas con la misma
        logica de su ultima version, cambiando solo decimal(5,2) por
        decimal(6,3):
          usp_RegistroHoraDia_Guardar    (script 18)
          usp_RegistroHoraMes_Guardar    (script 21)
          usp_RegistroHoraMes_Consolidar (script 15)

   Los trimestres de la distribucion GIP tambien son decimal(5,2), pero son
   porcentajes, no horas: no cambian.

   Idempotente: cada paso revisa si ya se hizo. Si el script se corta, se
   vuelve a ejecutar.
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

/* -------------------------------------------------------------------------
   1. Indices que incluyen numHoras
   ------------------------------------------------------------------------- */

IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORADIA'), 'numHoras', 'Scale') <> 3
   AND EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'IX_TMD_REGISTRO_HORADIA_GRILLA'
                 AND object_id = OBJECT_ID('registro.TMD_REGISTRO_HORADIA'))
    DROP INDEX IX_TMD_REGISTRO_HORADIA_GRILLA ON registro.TMD_REGISTRO_HORADIA;
GO

IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORAMES'), 'numHoras', 'Scale') <> 3
   AND EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'IX_TMD_REGISTRO_HORAMES_GRILLA'
                 AND object_id = OBJECT_ID('registro.TMD_REGISTRO_HORAMES'))
    DROP INDEX IX_TMD_REGISTRO_HORAMES_GRILLA ON registro.TMD_REGISTRO_HORAMES;
GO

/* -------------------------------------------------------------------------
   2. Columnas
   ------------------------------------------------------------------------- */

IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORADIA'), 'numHoras', 'Scale') <> 3
    ALTER TABLE registro.TMD_REGISTRO_HORADIA ALTER COLUMN numHoras decimal(6,3) NOT NULL;
IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORADIA_ACT'), 'numHoras', 'Scale') <> 3
    ALTER TABLE registro.TMD_REGISTRO_HORADIA_ACT ALTER COLUMN numHoras decimal(6,3) NOT NULL;
IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORADIA_ACTTAREA'), 'numHoras', 'Scale') <> 3
    ALTER TABLE registro.TMD_REGISTRO_HORADIA_ACTTAREA ALTER COLUMN numHoras decimal(6,3) NOT NULL;
IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORAMES'), 'numHoras', 'Scale') <> 3
    ALTER TABLE registro.TMD_REGISTRO_HORAMES ALTER COLUMN numHoras decimal(6,3) NOT NULL;
IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORAMES_ACT'), 'numHoras', 'Scale') <> 3
    ALTER TABLE registro.TMD_REGISTRO_HORAMES_ACT ALTER COLUMN numHoras decimal(6,3) NOT NULL;
IF COLUMNPROPERTY(OBJECT_ID('registro.TMD_REGISTRO_HORAMES_ACTTAREA'), 'numHoras', 'Scale') <> 3
    ALTER TABLE registro.TMD_REGISTRO_HORAMES_ACTTAREA ALTER COLUMN numHoras decimal(6,3) NOT NULL;
GO

/* -------------------------------------------------------------------------
   3. Indices de nuevo (scripts 12 y 20)
   ------------------------------------------------------------------------- */

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'IX_TMD_REGISTRO_HORADIA_GRILLA'
                 AND object_id = OBJECT_ID('registro.TMD_REGISTRO_HORADIA'))
    CREATE NONCLUSTERED INDEX IX_TMD_REGISTRO_HORADIA_GRILLA
        ON registro.TMD_REGISTRO_HORADIA (numAnio ASC, numMes ASC, ideEmpleado ASC, flgEstado ASC)
        INCLUDE (codProyecto, nomProyecto, numDia, fecLabor, numHoras);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'IX_TMD_REGISTRO_HORAMES_GRILLA'
                 AND object_id = OBJECT_ID('registro.TMD_REGISTRO_HORAMES'))
    CREATE NONCLUSTERED INDEX IX_TMD_REGISTRO_HORAMES_GRILLA
        ON registro.TMD_REGISTRO_HORAMES (numAnio ASC, numMes ASC, ideEmpleado ASC, flgEstado ASC)
        INCLUDE (codProyecto, nomProyecto, numHoras);
GO

/* -------------------------------------------------------------------------
   4. Tipos tabla del modal

   Solo si alguno sigue con dos decimales; en ese caso primero se quitan los
   dos procedimientos que los reciben, y el paso 5 los vuelve a crear.
   ------------------------------------------------------------------------- */

DECLARE @tiposPendientes bit = CASE WHEN EXISTS (
    SELECT 1
    FROM sys.table_types tt
    JOIN sys.columns c ON c.object_id = tt.type_table_object_id
    WHERE SCHEMA_NAME(tt.schema_id) = 'registro'
      AND tt.name IN ('TYPE_REGISTRO_HORADIA_ACT', 'TYPE_REGISTRO_HORADIA_ACTTAREA',
                      'TYPE_REGISTRO_HORAMES_ACT', 'TYPE_REGISTRO_HORAMES_ACTTAREA')
      AND c.name = 'numHoras' AND c.scale <> 3) THEN 1 ELSE 0 END;

IF @tiposPendientes = 1
BEGIN
    DROP PROCEDURE IF EXISTS registro.usp_RegistroHoraDia_Guardar;
    DROP PROCEDURE IF EXISTS registro.usp_RegistroHoraMes_Guardar;

    DROP TYPE IF EXISTS registro.TYPE_REGISTRO_HORADIA_ACTTAREA;
    DROP TYPE IF EXISTS registro.TYPE_REGISTRO_HORADIA_ACT;
    DROP TYPE IF EXISTS registro.TYPE_REGISTRO_HORAMES_ACTTAREA;
    DROP TYPE IF EXISTS registro.TYPE_REGISTRO_HORAMES_ACT;
END
GO

IF TYPE_ID('registro.TYPE_REGISTRO_HORADIA_ACT') IS NULL
    CREATE TYPE registro.TYPE_REGISTRO_HORADIA_ACT AS TABLE (
        numLinea         int           NOT NULL,   -- correlativo dentro del envio
        txtActividad     varchar(500)  NULL,
        txtComentarios   varchar(250)  NULL,
        txtObservaciones varchar(250)  NULL,
        numHoras         decimal(6,3)  NOT NULL,
        txtJsonAtributos nvarchar(max) NULL
    );
GO

IF TYPE_ID('registro.TYPE_REGISTRO_HORADIA_ACTTAREA') IS NULL
    CREATE TYPE registro.TYPE_REGISTRO_HORADIA_ACTTAREA AS TABLE (
        numLineaAct      int           NOT NULL,   -- apunta a numLinea del tipo anterior
        txtTarea         varchar(500)  NULL,
        txtObservaciones varchar(250)  NULL,
        numHoras         decimal(6,3)  NOT NULL,
        txtJsonAtributos nvarchar(max) NULL
    );
GO

IF TYPE_ID('registro.TYPE_REGISTRO_HORAMES_ACT') IS NULL
    CREATE TYPE registro.TYPE_REGISTRO_HORAMES_ACT AS TABLE (
        numLinea         int           NOT NULL,   -- correlativo dentro del envio
        txtActividad     varchar(500)  NULL,
        txtComentarios   varchar(250)  NULL,
        txtObservaciones varchar(250)  NULL,
        numHoras         decimal(6,3)  NOT NULL,
        txtJsonAtributos nvarchar(max) NULL
    );
GO

IF TYPE_ID('registro.TYPE_REGISTRO_HORAMES_ACTTAREA') IS NULL
    CREATE TYPE registro.TYPE_REGISTRO_HORAMES_ACTTAREA AS TABLE (
        numLineaAct      int           NOT NULL,   -- apunta a numLinea del tipo anterior
        txtTarea         varchar(500)  NULL,
        txtObservaciones varchar(250)  NULL,
        numHoras         decimal(6,3)  NOT NULL,
        txtJsonAtributos nvarchar(max) NULL
    );
GO

/* -------------------------------------------------------------------------
   5. Procedimientos que manejan horas (ultima version de cada uno, con
      decimal(6,3) en lugar de decimal(5,2))
   ------------------------------------------------------------------------- */

CREATE OR ALTER PROCEDURE registro.usp_RegistroHoraDia_Guardar
    @ideEmpleado      bigint,
    @nomEmpleado      varchar(200),
    @codProyecto      varchar(30),
    @nomProyecto      varchar(200),
    @fecLabor         date,
    @numHoras         decimal(6,3) = 0,
    @txtObservaciones varchar(250) = NULL,
    @txtJsonAtributos nvarchar(max) = NULL,
    @txtUsuario       varchar(30),
    @actividades      registro.TYPE_REGISTRO_HORADIA_ACT      READONLY,
    @tareas           registro.TYPE_REGISTRO_HORADIA_ACTTAREA READONLY
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @numAnio int = YEAR(@fecLabor),
            @numMes  int = MONTH(@fecLabor),
            @numDia  int = DAY(@fecLabor);

    DECLARE @idePeriodo bigint,
            @flgPeriodo int;

    SELECT @idePeriodo = idePeriodo, @flgPeriodo = flgEstado
    FROM registro.TMC_PERIODO
    WHERE numAnio = @numAnio AND numMes = @numMes;

    -- CA-01: solo se registra sobre un periodo activo
    IF @idePeriodo IS NULL OR @flgPeriodo <> 1
        THROW 50010, 'El periodo no existe o se encuentra cerrado.', 1;

    -- CA-01: los dias futuros permanecen bloqueados
    IF @fecLabor > CAST(GETDATE() AS DATE)
        THROW 50011, 'No se pueden registrar horas de una fecha futura.', 1;

    -- CA-05: una vez que la jefatura da conformidad, el dia queda bloqueado
    IF EXISTS (SELECT 1
               FROM registro.VW_REGISTRO_HORADIA_ESTADO
               WHERE ideEmpleado = @ideEmpleado AND fecLabor = @fecLabor
                 AND codEstadoValidacion = 'CONFORME')
        THROW 50012, 'El dia ya fue validado por la jefatura y no admite cambios.', 1;

    -- Un dia no supera las 24 horas sumando todos los proyectos del trabajador.
    DECLARE @numHorasDia decimal(38, 2) =
        CASE
            WHEN EXISTS (SELECT 1 FROM @tareas)      THEN (SELECT SUM(numHoras) FROM @tareas)
            WHEN EXISTS (SELECT 1 FROM @actividades) THEN (SELECT SUM(numHoras) FROM @actividades)
            ELSE @numHoras
        END
        + ISNULL((SELECT SUM(r.numHoras)
                  FROM registro.TMD_REGISTRO_HORADIA r
                  WHERE r.ideEmpleado = @ideEmpleado
                    AND r.fecLabor    = @fecLabor
                    AND r.codProyecto <> @codProyecto
                    AND r.flgEstado   = 1), 0);

    IF @numHorasDia > 24
        THROW 50016, 'Las horas del dia no pueden superar 24 sumando todos los proyectos.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ideRegistroHoradia bigint =
            (SELECT ideRegistroHoradia FROM registro.TMD_REGISTRO_HORADIA
             WHERE ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
               AND fecLabor = @fecLabor AND flgEstado = 1);

        -- Total consolidado de la cabecera segun el nivel de detalle recibido
        DECLARE @numHorasTotal decimal(6,3) =
            CASE
                WHEN EXISTS (SELECT 1 FROM @tareas)      THEN (SELECT SUM(numHoras) FROM @tareas)
                WHEN EXISTS (SELECT 1 FROM @actividades) THEN (SELECT SUM(numHoras) FROM @actividades)
                ELSE @numHoras
            END;

        IF @ideRegistroHoradia IS NULL
        BEGIN
            INSERT INTO registro.TMD_REGISTRO_HORADIA
                  (idePeriodo, numAnio, numMes, numDia, codProyecto, nomProyecto,
                   ideEmpleado, nomEmpleado, fecLabor, numHoras, txtObservaciones,
                   txtJsonAtributos, flgEstado, txtUsuarioCreacion)
            VALUES (@idePeriodo, @numAnio, @numMes, @numDia, @codProyecto, @nomProyecto,
                   @ideEmpleado, @nomEmpleado, @fecLabor, @numHorasTotal, @txtObservaciones,
                   @txtJsonAtributos, 1, @txtUsuario);

            SET @ideRegistroHoradia = SCOPE_IDENTITY();
        END
        ELSE
        BEGIN
            UPDATE registro.TMD_REGISTRO_HORADIA
            SET numHoras                = @numHorasTotal,
                txtObservaciones        = @txtObservaciones,
                txtJsonAtributos        = @txtJsonAtributos,
                fecActualizacion        = GETDATE(),
                txtUsuarioActualizacion = @txtUsuario
            WHERE ideRegistroHoradia = @ideRegistroHoradia;

            -- El detalle previo se da de baja logica antes de reinsertar
            UPDATE t
            SET t.flgEstado               = 0,
                t.fecActualizacion        = GETDATE(),
                t.txtUsuarioActualizacion = @txtUsuario
            FROM registro.TMD_REGISTRO_HORADIA_ACTTAREA t
            JOIN registro.TMD_REGISTRO_HORADIA_ACT a ON a.ideRegistroHoradiaAct = t.ideRegistroHoradiaAct
            WHERE a.ideRegistroHoradia = @ideRegistroHoradia AND t.flgEstado = 1;

            UPDATE registro.TMD_REGISTRO_HORADIA_ACT
            SET flgEstado               = 0,
                fecActualizacion        = GETDATE(),
                txtUsuarioActualizacion = @txtUsuario
            WHERE ideRegistroHoradia = @ideRegistroHoradia AND flgEstado = 1;
        END

        -- Actividades: hay que conservar numLinea para poder colgarles las
        -- tareas. Un INSERT ... OUTPUT no puede leer columnas del origen, por
        -- eso se usa MERGE, que si expone la fila de origen en el OUTPUT.
        DECLARE @mapa TABLE (numLinea int PRIMARY KEY, ideRegistroHoradiaAct bigint);

        MERGE registro.TMD_REGISTRO_HORADIA_ACT AS destino
        USING @actividades AS origen
           ON 1 = 0   -- nunca coincide: siempre inserta
        WHEN NOT MATCHED THEN
            INSERT (ideRegistroHoradia, txtActividad, txtComentarios, txtObservaciones,
                    numHoras, txtJsonAtributos, flgEstado, txtUsuarioCreacion)
            VALUES (@ideRegistroHoradia, origen.txtActividad, origen.txtComentarios,
                    origen.txtObservaciones,
                    CASE WHEN EXISTS (SELECT 1 FROM @tareas t WHERE t.numLineaAct = origen.numLinea)
                         THEN (SELECT SUM(t.numHoras) FROM @tareas t WHERE t.numLineaAct = origen.numLinea)
                         ELSE origen.numHoras END,
                    origen.txtJsonAtributos, 1, @txtUsuario)
        OUTPUT origen.numLinea, inserted.ideRegistroHoradiaAct
            INTO @mapa (numLinea, ideRegistroHoradiaAct);

        INSERT INTO registro.TMD_REGISTRO_HORADIA_ACTTAREA
              (ideRegistroHoradiaAct, txtTarea, txtObservaciones, numHoras,
               txtJsonAtributos, flgEstado, txtUsuarioCreacion)
        SELECT m.ideRegistroHoradiaAct, t.txtTarea, t.txtObservaciones, t.numHoras,
               t.txtJsonAtributos, 1, @txtUsuario
        FROM @tareas t
        JOIN @mapa m ON m.numLinea = t.numLineaAct;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    -- CA-04: el consolidado mensual se recalcula en cada guardado
    EXEC registro.usp_RegistroHoraMes_Consolidar @numAnio, @numMes, @ideEmpleado, @codProyecto, @txtUsuario;

    SELECT @ideRegistroHoradia AS ideRegistroHoradia;
END
GO

CREATE OR ALTER PROCEDURE registro.usp_RegistroHoraMes_Guardar
    @ideEmpleado      bigint,
    @nomEmpleado      varchar(200),
    @codProyecto      varchar(30),
    @nomProyecto      varchar(200),
    @numAnio          int,
    @numMes           int,
    @numHoras         decimal(6,3) = 0,
    @txtObservaciones varchar(250) = NULL,
    @txtJsonAtributos nvarchar(max) = NULL,
    @txtUsuario       varchar(100),
    @actividades      registro.TYPE_REGISTRO_HORAMES_ACT      READONLY,
    @tareas           registro.TYPE_REGISTRO_HORAMES_ACTTAREA READONLY
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @idePeriodo bigint,
            @flgPeriodo int;

    SELECT @idePeriodo = idePeriodo, @flgPeriodo = flgEstado
    FROM registro.TMC_PERIODO
    WHERE numAnio = @numAnio AND numMes = @numMes;

    -- CA-01: solo se registra sobre un periodo activo
    IF @idePeriodo IS NULL OR @flgPeriodo <> 1
        THROW 50020, 'El periodo no existe o se encuentra cerrado.', 1;

    -- CA-01: no se registra en periodos posteriores al mes en curso
    IF DATEFROMPARTS(@numAnio, @numMes, 1) > DATEFROMPARTS(YEAR(GETDATE()), MONTH(GETDATE()), 1)
        THROW 50021, 'No se pueden registrar horas en un periodo futuro.', 1;

    -- CA-05: una vez que la jefatura da conformidad, el mes queda bloqueado
    IF EXISTS (SELECT 1
               FROM registro.VW_REGISTRO_HORAMES_ESTADO
               WHERE ideEmpleado = @ideEmpleado AND numAnio = @numAnio AND numMes = @numMes
                 AND codEstadoValidacion = 'CONFORME')
        THROW 50022, 'El registro ya fue validado por la jefatura y no admite cambios.', 1;

    -- Un trabajador que ya registra por dia en el mes pertenece a la HU-005: su
    -- usp_RegistroHoraMes_Consolidar recalcula numHoras desde las horas diarias
    -- y pisaria lo que se guarde aqui. La modalidad se fija por trabajador y
    -- mes, no por proyecto: basta un dia cargado en cualquiera de ellos.
    IF EXISTS (SELECT 1 FROM registro.TMD_REGISTRO_HORADIA
               WHERE ideEmpleado = @ideEmpleado
                 AND numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1)
        THROW 50027, 'El trabajador ya registra sus horas por dia en este mes; se consolidan desde esa pantalla.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ideRegistroHorames bigint =
            (SELECT ideRegistroHorames FROM registro.TMD_REGISTRO_HORAMES
             WHERE ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
               AND numAnio = @numAnio AND numMes = @numMes AND flgEstado = 1);

        -- CA-04: la cabecera guarda el total consolidado del nivel de detalle recibido
        DECLARE @numHorasTotal decimal(6,3) =
            CASE
                WHEN EXISTS (SELECT 1 FROM @tareas)      THEN (SELECT SUM(numHoras) FROM @tareas)
                WHEN EXISTS (SELECT 1 FROM @actividades) THEN (SELECT SUM(numHoras) FROM @actividades)
                ELSE @numHoras
            END;

        IF @ideRegistroHorames IS NULL
        BEGIN
            INSERT INTO registro.TMD_REGISTRO_HORAMES
                  (idePeriodo, numAnio, numMes, numHoras, codProyecto, nomProyecto,
                   ideEmpleado, nomEmpleado, txtObservaciones, txtJsonAtributos,
                   flgEstado, txtUsuarioCreacion)
            VALUES (@idePeriodo, @numAnio, @numMes, @numHorasTotal, @codProyecto, @nomProyecto,
                   @ideEmpleado, @nomEmpleado, @txtObservaciones, @txtJsonAtributos,
                   1, @txtUsuario);

            SET @ideRegistroHorames = SCOPE_IDENTITY();
        END
        ELSE
        BEGIN
            UPDATE registro.TMD_REGISTRO_HORAMES
            SET numHoras                = @numHorasTotal,
                txtObservaciones        = @txtObservaciones,
                txtJsonAtributos        = @txtJsonAtributos,
                fecActualizacion        = GETDATE(),
                txtUsuarioActualizacion = @txtUsuario
            WHERE ideRegistroHorames = @ideRegistroHorames;

            -- El detalle previo se da de baja logica antes de reinsertar
            UPDATE t
            SET t.flgEstado               = 0,
                t.fecActualizacion        = GETDATE(),
                t.txtUsuarioActualizacion = @txtUsuario
            FROM registro.TMD_REGISTRO_HORAMES_ACTTAREA t
            JOIN registro.TMD_REGISTRO_HORAMES_ACT a ON a.ideRegistroHoramesAct = t.ideRegistroHoramesAct
            WHERE a.ideRegistroHorames = @ideRegistroHorames AND t.flgEstado = 1;

            UPDATE registro.TMD_REGISTRO_HORAMES_ACT
            SET flgEstado               = 0,
                fecActualizacion        = GETDATE(),
                txtUsuarioActualizacion = @txtUsuario
            WHERE ideRegistroHorames = @ideRegistroHorames AND flgEstado = 1;
        END

        -- Actividades: hay que conservar numLinea para poder colgarles las
        -- tareas. Un INSERT ... OUTPUT no puede leer columnas del origen, por
        -- eso se usa MERGE, que si expone la fila de origen en el OUTPUT.
        DECLARE @mapa TABLE (numLinea int PRIMARY KEY, ideRegistroHoramesAct bigint);

        MERGE registro.TMD_REGISTRO_HORAMES_ACT AS destino
        USING @actividades AS origen
           ON 1 = 0   -- nunca coincide: siempre inserta
        WHEN NOT MATCHED THEN
            INSERT (ideRegistroHorames, txtActividad, txtComentarios, txtObservaciones,
                    numHoras, txtJsonAtributos, flgEstado, txtUsuarioCreacion)
            VALUES (@ideRegistroHorames, origen.txtActividad, origen.txtComentarios,
                    origen.txtObservaciones,
                    CASE WHEN EXISTS (SELECT 1 FROM @tareas t WHERE t.numLineaAct = origen.numLinea)
                         THEN (SELECT SUM(t.numHoras) FROM @tareas t WHERE t.numLineaAct = origen.numLinea)
                         ELSE origen.numHoras END,
                    origen.txtJsonAtributos, 1, @txtUsuario)
        OUTPUT origen.numLinea, inserted.ideRegistroHoramesAct
            INTO @mapa (numLinea, ideRegistroHoramesAct);

        INSERT INTO registro.TMD_REGISTRO_HORAMES_ACTTAREA
              (ideRegistroHoramesAct, txtTarea, txtObservaciones, numHoras,
               txtJsonAtributos, flgEstado, txtUsuarioCreacion)
        SELECT m.ideRegistroHoramesAct, t.txtTarea, t.txtObservaciones, t.numHoras,
               t.txtJsonAtributos, 1, @txtUsuario
        FROM @tareas t
        JOIN @mapa m ON m.numLinea = t.numLineaAct;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    SELECT @ideRegistroHorames AS ideRegistroHorames;
END
GO

CREATE OR ALTER PROCEDURE registro.usp_RegistroHoraMes_Consolidar
    @numAnio     int,
    @numMes      int,
    @ideEmpleado bigint,
    @codProyecto varchar(30),
    @txtUsuario  varchar(30)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @idePeriodo  bigint,
            @nomProyecto varchar(200),
            @nomEmpleado varchar(200),
            @numHoras    decimal(6,3);

    SELECT  @idePeriodo  = MAX(idePeriodo),
            @nomProyecto = MAX(nomProyecto),
            @nomEmpleado = MAX(nomEmpleado),
            @numHoras    = SUM(numHoras)
    FROM registro.TMD_REGISTRO_HORADIA
    WHERE numAnio = @numAnio AND numMes = @numMes
      AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
      AND flgEstado = 1;

    SET @numHoras = ISNULL(@numHoras, 0);

    UPDATE registro.TMD_REGISTRO_HORAMES
    SET numHoras                = @numHoras,
        fecActualizacion        = GETDATE(),
        txtUsuarioActualizacion = @txtUsuario
    WHERE numAnio = @numAnio AND numMes = @numMes
      AND ideEmpleado = @ideEmpleado AND codProyecto = @codProyecto
      AND flgEstado = 1;

    IF @@ROWCOUNT = 0 AND @numHoras > 0
        INSERT INTO registro.TMD_REGISTRO_HORAMES
              (idePeriodo, numAnio, numMes, numHoras, codProyecto, nomProyecto,
               ideEmpleado, nomEmpleado, flgEstado, txtUsuarioCreacion)
        VALUES (@idePeriodo, @numAnio, @numMes, @numHoras, @codProyecto, @nomProyecto,
               @ideEmpleado, @nomEmpleado, 1, @txtUsuario);
END
GO
