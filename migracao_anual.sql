\encoding UTF8
\set ON_ERROR_STOP on

-- ==============================================================================
-- SCRIPT DE MIGRACAO ANUAL: STAGING -> PUBLIC (MODO ESTRITO + DRY-RUN PADRAO)
-- Nao cria OCs nem disciplinas: exige que ambas ja existam via migracao_oc.sql
-- Dry-run (padrao): psql "STRING" -f migracao_anual.sql
-- Gravar em prod:   psql "STRING" -v dry_run=false -f migracao_anual.sql
-- ==============================================================================

\if :{?dry_run}
\else
    \set dry_run true
\endif

ANALYZE public.staging_resultado, public.staging_notas, public.staging_sistec;

BEGIN;
SELECT set_config('migracao.dry_run', :'dry_run', true) AS dry_run_configurado;

DO $$
DECLARE
    v_dry_run            BOOLEAN := COALESCE(
        NULLIF(current_setting('migracao.dry_run', true), '')::boolean,
        TRUE
    );

    v_re_sujeira         TEXT :=
        E'[\r\n\t]| {2,}|' || chr(160) || '|' || chr(65533)
        || '|' || chr(65279) || '|' || chr(8203) || '|' || chr(8204) || '|' || chr(8205)
        || '|' || chr(195) || '[' || chr(160) || '-' || chr(191)
        || chr(8364) || chr(8218) || chr(402) || chr(8225) || chr(8240)
        || chr(352) || chr(338) || chr(381) || chr(8216) || chr(8217)
        || chr(8220) || chr(8221) || chr(8226) || chr(8211) || chr(8212)
        || chr(353) || chr(339) || chr(382) || chr(376) || ']'
        || '|' || chr(194) || '[' || chr(160) || '-' || chr(191) || ']';

    v_err_count          INT;
    v_err_detalhe        TEXT;
    v_estudantes_ins     INT;
    v_estudantes_upd     INT;
    v_turmas_ins         INT;
    v_matriculas_ins     INT;
    v_notas_ins          INT;

    v_stg_res_total      INT;
    v_stg_not_total      INT;
    v_stg_sistec_total   INT;
    v_stg_sistec_sem_cd  INT;
    v_stg_sistec_validos INT;
    v_mat_conferidas     INT;
    v_not_conferidas     INT;
    v_mat_puladas        INT;
    v_not_puladas        INT;
    v_mat_div            INT;
    v_not_div            INT;
    v_sistec_conferidos  INT;
BEGIN
    SET LOCAL lock_timeout = '10s';
    SET LOCAL statement_timeout = '5min';

    IF NOT pg_try_advisory_xact_lock(hashtext('migracao_escolar_public')) THEN
        RAISE EXCEPTION '[ABORTADO] Outra execucao de migracao ja esta em andamento. Aguarde a conclusao antes de tentar novamente.';
    END IF;

    RAISE NOTICE '==========================================================';
    RAISE NOTICE ' INICIANDO MIGRACAO STAGING -> PUBLIC (DRY-RUN = %)', v_dry_run;
    RAISE NOTICE '==========================================================';

    -- ==========================================================================
    -- 0. PRE-VALIDACOES (aborta antes de tocar nas tabelas de producao)
    -- ==========================================================================

    -- 0.1 Staging resultado vazia
    SELECT COUNT(*) INTO v_stg_res_total FROM public.staging_resultado;
    IF v_stg_res_total = 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_resultado esta vazia.';
    END IF;

    -- 0.2 Campos obrigatorios vazios na staging_resultado
    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_resultado
    WHERE ano IS NULL
       OR NULLIF(TRIM(turma), '') IS NULL
       OR NULLIF(TRIM(oc), '') IS NULL
       OR NULLIF(TRIM(estudante), '') IS NULL;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_resultado possui % linha(s) com ano, turma, oc ou estudante vazios.', v_err_count;
    END IF;

    -- 0.3 Campos obrigatorios vazios na staging_notas
    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_notas
    WHERE ano IS NULL
       OR NULLIF(TRIM(turma), '') IS NULL
       OR NULLIF(TRIM(estudante), '') IS NULL
       OR NULLIF(TRIM(disciplina), '') IS NULL;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_notas possui % linha(s) com ano, turma, estudante ou disciplina vazios.', v_err_count;
    END IF;

    -- 0.3.1 Sujeira, BOM, invisiveis ou encoding corrompido
    --       (observacoes e apenas revisada na auditoria C20 para evitar falso positivo)
    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_resultado
    WHERE estudante ~ v_re_sujeira
       OR turma     ~ v_re_sujeira
       OR oc        ~ v_re_sujeira
       OR COALESCE(res_final, '')  ~ v_re_sujeira
       OR COALESCE(ch_anual, '')   ~ v_re_sujeira
       OR COALESCE(tot_faltas, '') ~ v_re_sujeira;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_resultado possui % linha(s) com sujeira, BOM, invisiveis ou encoding corrompido (inclui res_final/ch_anual/tot_faltas).', v_err_count;
    END IF;

    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_notas
    WHERE estudante  ~ v_re_sujeira
       OR turma      ~ v_re_sujeira
       OR disciplina ~ v_re_sujeira
       OR COALESCE(nota, '') ~ v_re_sujeira
       OR COALESCE(ch, '')   ~ v_re_sujeira;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_notas possui % linha(s) com sujeira, BOM, invisiveis ou encoding corrompido (inclui nota/ch).', v_err_count;
    END IF;

    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_sistec
    WHERE COALESCE(estudante, '') ~ v_re_sujeira
       OR COALESCE(cd_sistec, '') ~ v_re_sujeira
       OR COALESCE(ciclo, '')     ~ v_re_sujeira
       OR COALESCE(curso, '')     ~ v_re_sujeira;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_sistec possui % linha(s) com sujeira, BOM, invisiveis ou encoding corrompido.', v_err_count;
    END IF;

    -- 0.3.2 Faixas numericas e padrao inteiro de nota (espelha C16 bloqueante)
    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_notas
    WHERE (CASE WHEN TRIM(nota) ~ '^-?[0-9]+([.,][0-9]+)?$'
                THEN REPLACE(TRIM(nota), ',', '.')::numeric END) NOT BETWEEN 0 AND 100
       OR TRIM(nota) ~ '^-?[0-9]+[.,][0-9]+$'
       OR (falta IS NOT NULL AND falta < 0);

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_notas possui % linha(s) com nota fora de 0..100, nota decimal ou falta negativa (veja quadro [10] da auditoria).', v_err_count;
    END IF;

    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_resultado
    WHERE (porc_faltas IS NOT NULL AND (porc_faltas < 0 OR porc_faltas > 100))
       OR (dias_letivos IS NOT NULL AND (dias_letivos <= 0 OR dias_letivos > 366))
       OR (CASE WHEN TRIM(tot_faltas) ~ '^-?[0-9]+([.,][0-9]+)?$'
                THEN REPLACE(TRIM(tot_faltas), ',', '.')::numeric END) < 0;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_resultado possui % linha(s) com porc_faltas fora de 0..100, dias_letivos invalido ou tot_faltas negativo (veja quadro [10] da auditoria).', v_err_count;
    END IF;

    -- 0.4 Duplicidade interna na staging_resultado (mesmo aluno + turma + ano)
    SELECT COUNT(*) INTO v_err_count FROM (
        SELECT ano, TRIM(turma), TRIM(estudante)
        FROM public.staging_resultado
        GROUP BY ano, TRIM(turma), TRIM(estudante)
        HAVING COUNT(*) > 1
    ) t;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_resultado possui % chave(s) (ano, turma, estudante) duplicada(s).', v_err_count;
    END IF;

    -- 0.5 Duplicidade interna na staging_notas (mesmo aluno + turma + ano + disciplina)
    SELECT COUNT(*) INTO v_err_count FROM (
        SELECT ano, TRIM(turma), TRIM(estudante), TRIM(disciplina)
        FROM public.staging_notas
        GROUP BY ano, TRIM(turma), TRIM(estudante), TRIM(disciplina)
        HAVING COUNT(*) > 1
    ) t;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_notas possui % chave(s) (ano, turma, estudante, disciplina) duplicada(s).', v_err_count;
    END IF;

    -- 0.6 Notas orfas (sem correspondencia na staging_resultado)
    SELECT COUNT(*) INTO v_err_count
    FROM public.staging_notas n
    LEFT JOIN public.staging_resultado r
      ON r.ano = n.ano
     AND TRIM(r.turma) = TRIM(n.turma)
     AND TRIM(r.estudante) = TRIM(n.estudante)
    WHERE r.estudante IS NULL;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] staging_notas possui % linha(s) sem correspondencia em staging_resultado.', v_err_count;
    END IF;

    -- 0.7 Validacao rigorosa na staging_sistec (quando populada na Fase 2)
    SELECT COUNT(*) INTO v_stg_sistec_total FROM public.staging_sistec;
    v_stg_sistec_validos := 0;

    IF v_stg_sistec_total > 0 THEN
        SELECT COUNT(*) INTO v_err_count
        FROM public.staging_sistec
        WHERE NULLIF(TRIM(estudante), '') IS NULL;

        IF v_err_count > 0 THEN
            RAISE EXCEPTION '[ABORTADO] staging_sistec possui % linha(s) com campo estudante vazio.', v_err_count;
        END IF;

        SELECT COUNT(*) INTO v_stg_sistec_sem_cd
        FROM public.staging_sistec
        WHERE NULLIF(TRIM(cd_sistec), '') IS NULL;

        IF v_stg_sistec_sem_cd > 0 THEN
            RAISE NOTICE '[AVISO] % linha(s) em staging_sistec estao sem cd_sistec e serao ignoradas.', v_stg_sistec_sem_cd;
        END IF;

        SELECT COUNT(*) INTO v_stg_sistec_validos
        FROM public.staging_sistec
        WHERE NULLIF(TRIM(cd_sistec), '') IS NOT NULL;

        SELECT COUNT(*) INTO v_err_count FROM (
            SELECT TRIM(estudante)
            FROM public.staging_sistec
            WHERE NULLIF(TRIM(estudante), '') IS NOT NULL
            GROUP BY TRIM(estudante)
            HAVING COUNT(*) > 1
        ) t;

        IF v_err_count > 0 THEN
            RAISE EXCEPTION '[ABORTADO] staging_sistec possui % estudante(s) duplicado(s).', v_err_count;
        END IF;

        SELECT COUNT(*) INTO v_err_count FROM (
            SELECT NULLIF(TRIM(cd_sistec), '') AS cd
            FROM public.staging_sistec
            WHERE NULLIF(TRIM(cd_sistec), '') IS NOT NULL
            GROUP BY NULLIF(TRIM(cd_sistec), '')
            HAVING COUNT(*) > 1
        ) t;

        IF v_err_count > 0 THEN
            RAISE EXCEPTION '[ABORTADO] staging_sistec possui % cd_sistec duplicado(s).', v_err_count;
        END IF;

        SELECT COUNT(*), LEFT(STRING_AGG(item, '; ' ORDER BY item), 400)
        INTO v_err_count, v_err_detalhe
        FROM (
            SELECT NULLIF(TRIM(s.cd_sistec), '') || ' (staging: ' || TRIM(s.estudante) || ' vs prod: ' || e.nome || ')' AS item
            FROM public.staging_sistec s
            JOIN public.estudantes e
              ON NULLIF(TRIM(e.cd_sistec), '') = NULLIF(TRIM(s.cd_sistec), '')
            WHERE e.nome <> TRIM(s.estudante)
        ) t;

        IF v_err_count > 0 THEN
            RAISE EXCEPTION '[ABORTADO] staging_sistec possui % cd_sistec ja associado a outro estudante em producao: %', v_err_count, v_err_detalhe;
        END IF;

        SELECT COUNT(*), LEFT(STRING_AGG(e.nome || ' (prod=' || e.cd_sistec || ', stg=' || TRIM(s.cd_sistec) || ')', '; ' ORDER BY e.nome), 400)
        INTO v_err_count, v_err_detalhe
        FROM public.staging_sistec s
        JOIN public.estudantes e ON e.nome = TRIM(s.estudante)
        WHERE NULLIF(TRIM(s.cd_sistec), '') IS NOT NULL
          AND NULLIF(TRIM(e.cd_sistec), '') IS NOT NULL
          AND NULLIF(TRIM(e.cd_sistec), '') <> NULLIF(TRIM(s.cd_sistec), '');

        IF v_err_count > 0 THEN
            RAISE EXCEPTION '[ABORTADO] staging_sistec tenta atribuir outro cd_sistec a % estudante(s) que ja possui(em) codigo em producao: %', v_err_count, v_err_detalhe;
        END IF;

        SELECT COUNT(*), LEFT(STRING_AGG(TRIM(s.estudante), ', ' ORDER BY TRIM(s.estudante)), 400)
        INTO v_err_count, v_err_detalhe
        FROM public.staging_sistec s
        WHERE NULLIF(TRIM(s.cd_sistec), '') IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM public.staging_resultado r WHERE TRIM(r.estudante) = TRIM(s.estudante))
          AND NOT EXISTS (SELECT 1 FROM public.estudantes e WHERE e.nome = TRIM(s.estudante));

        IF v_err_count > 0 THEN
            RAISE EXCEPTION '[ABORTADO] % estudante(s) com cd_sistec em staging_sistec nao encontrado(s) em staging_resultado nem em public.estudantes: %', v_err_count, v_err_detalhe;
        END IF;
    END IF;

    -- 0.8 Todas as OCs da staging_resultado devem ja existir em public.ocs
    SELECT COUNT(*), LEFT(STRING_AGG(oc_faltante, ', ' ORDER BY oc_faltante), 400)
    INTO v_err_count, v_err_detalhe
    FROM (
        SELECT DISTINCT TRIM(r.oc) AS oc_faltante
        FROM public.staging_resultado r
        WHERE NOT EXISTS (
            SELECT 1 FROM public.ocs o WHERE o.codigo = TRIM(r.oc)
        )
    ) t;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] % OC(s) da staging_resultado nao cadastrada(s) em public.ocs (importe via staging_oc primeiro): %', v_err_count, v_err_detalhe;
    END IF;

    -- 0.9 Todas as disciplinas da staging_notas devem ja existir em public.disciplinas para sua OC
    SELECT COUNT(*), LEFT(STRING_AGG(item, '; ' ORDER BY item), 400)
    INTO v_err_count, v_err_detalhe
    FROM (
        SELECT DISTINCT TRIM(r.oc) || ' -> ' || TRIM(n.disciplina) AS item
        FROM public.staging_notas n
        JOIN public.staging_resultado r
          ON r.ano             = n.ano
         AND TRIM(r.turma)     = TRIM(n.turma)
         AND TRIM(r.estudante) = TRIM(n.estudante)
        JOIN public.ocs o ON o.codigo = TRIM(r.oc)
        WHERE NOT EXISTS (
            SELECT 1
            FROM public.disciplinas d
            WHERE d.oc_id = o.id
              AND d.nome  = TRIM(n.disciplina)
        )
    ) t;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] % disciplina(s) da staging_notas nao cadastrada(s) em public.disciplinas para a respectiva OC: %', v_err_count, v_err_detalhe;
    END IF;

    -- 0.10 Garantir que producao nao tem duplicidade em turmas (ano, nome, oc_id) nem disciplinas (oc_id, nome)
    SELECT COUNT(*) INTO v_err_count FROM (
        SELECT ano, nome, oc_id
        FROM public.turmas
        GROUP BY ano, nome, oc_id
        HAVING COUNT(*) > 1
    ) t;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] public.turmas ja possui % duplicata(s) em (ano, nome, oc_id).', v_err_count;
    END IF;

    SELECT COUNT(*) INTO v_err_count FROM (
        SELECT oc_id, nome
        FROM public.disciplinas
        GROUP BY oc_id, nome
        HAVING COUNT(*) > 1
    ) t;

    IF v_err_count > 0 THEN
        RAISE EXCEPTION '[ABORTADO] public.disciplinas ja possui % duplicata(s) em (oc_id, nome).', v_err_count;
    END IF;

    RAISE NOTICE '[ETAPA 0] Pre-validacoes aprovadas (OCs, disciplinas e faixas confirmadas).';

    -- ==========================================================================
    -- 1. IMPORTAR ESTUDANTES NOVOS
    -- ==========================================================================
    INSERT INTO public.estudantes (nome, cd_sistec, ciclo_sistec, curso_sistec)
    SELECT DISTINCT
        TRIM(r.estudante)               AS nome,
        NULLIF(TRIM(s.cd_sistec), '')   AS cd_sistec,
        NULLIF(TRIM(s.ciclo), '')       AS ciclo_sistec,
        NULLIF(TRIM(s.curso), '')       AS curso_sistec
    FROM public.staging_resultado r
    LEFT JOIN public.staging_sistec s
      ON TRIM(s.estudante) = TRIM(r.estudante)
     AND NULLIF(TRIM(s.cd_sistec), '') IS NOT NULL
    WHERE NOT EXISTS (
        SELECT 1 FROM public.estudantes e WHERE e.nome = TRIM(r.estudante)
    );

    GET DIAGNOSTICS v_estudantes_ins = ROW_COUNT;
    RAISE NOTICE '[ETAPA 1] Estudantes: % registro(s) novo(s) inserido(s).', v_estudantes_ins;

    -- ==========================================================================
    -- 1.1 ATUALIZAR ESTUDANTES EXISTENTES (preencher SISTEC/ciclo/curso ausentes)
    --     (Preserva cd_sistec, ciclo_sistec e curso_sistec ja preenchidos)
    -- ==========================================================================
    UPDATE public.estudantes e
    SET
        cd_sistec    = COALESCE(NULLIF(TRIM(e.cd_sistec), ''),    NULLIF(TRIM(s.cd_sistec), '')),
        ciclo_sistec = COALESCE(NULLIF(TRIM(e.ciclo_sistec), ''), NULLIF(TRIM(s.ciclo), '')),
        curso_sistec = COALESCE(NULLIF(TRIM(e.curso_sistec), ''), NULLIF(TRIM(s.curso), ''))
    FROM public.staging_sistec s
    WHERE e.nome = TRIM(s.estudante)
      AND NULLIF(TRIM(s.cd_sistec), '') IS NOT NULL
      AND (
          NULLIF(TRIM(e.cd_sistec), '') IS NULL
          OR (
              NULLIF(TRIM(e.cd_sistec), '') = NULLIF(TRIM(s.cd_sistec), '')
              AND (
                  (NULLIF(TRIM(e.ciclo_sistec), '') IS NULL AND NULLIF(TRIM(s.ciclo), '') IS NOT NULL)
                  OR (NULLIF(TRIM(e.curso_sistec), '') IS NULL AND NULLIF(TRIM(s.curso), '') IS NOT NULL)
              )
          )
      );

    GET DIAGNOSTICS v_estudantes_upd = ROW_COUNT;
    RAISE NOTICE '[ETAPA 1.1] Estudantes: % registro(s) existente(s) atualizado(s) com SISTEC.', v_estudantes_upd;

    -- ==========================================================================
    -- 2. IMPORTAR TURMAS (chave natural: ano + nome + oc_id)
    -- ==========================================================================
    INSERT INTO public.turmas (ano, nome, oc_id)
    SELECT DISTINCT
        r.ano,
        TRIM(r.turma),
        o.id
    FROM public.staging_resultado r
    JOIN public.ocs o ON o.codigo = TRIM(r.oc)
    WHERE NOT EXISTS (
        SELECT 1
        FROM public.turmas t
        WHERE t.ano   = r.ano
          AND t.nome  = TRIM(r.turma)
          AND t.oc_id = o.id
    );

    GET DIAGNOSTICS v_turmas_ins = ROW_COUNT;
    RAISE NOTICE '[ETAPA 2] Turmas: % registro(s) novo(s) inserido(s).', v_turmas_ins;

    -- ==========================================================================
    -- 3. IMPORTAR MATRICULAS (chave natural: estudante_id + turma_id com oc_id)
    -- ==========================================================================
    INSERT INTO public.matriculas (
        estudante_id, turma_id, ch_anual, dias_letivos,
        tot_faltas, porc_faltas, res_final, observacoes
    )
    SELECT
        e.id,
        t.id,
        NULLIF(TRIM(r.ch_anual), ''),
        r.dias_letivos,
        NULLIF(TRIM(r.tot_faltas), ''),
        r.porc_faltas,
        NULLIF(TRIM(r.res_final), ''),
        NULLIF(TRIM(r.observacoes), '')
    FROM public.staging_resultado r
    JOIN public.ocs o        ON o.codigo = TRIM(r.oc)
    JOIN public.estudantes e ON e.nome   = TRIM(r.estudante)
    JOIN public.turmas t     ON t.ano    = r.ano
                            AND t.nome   = TRIM(r.turma)
                            AND t.oc_id  = o.id
    WHERE NOT EXISTS (
        SELECT 1
        FROM public.matriculas m
        WHERE m.estudante_id = e.id
          AND m.turma_id     = t.id
    );

    GET DIAGNOSTICS v_matriculas_ins = ROW_COUNT;
    RAISE NOTICE '[ETAPA 3] Matriculas: % registro(s) novo(s) inserido(s).', v_matriculas_ins;

    -- ==========================================================================
    -- 4. IMPORTAR NOTAS (usando apenas disciplinas ja cadastradas em producao)
    -- ==========================================================================
    INSERT INTO public.notas (matricula_id, disciplina_id, nota, ch, falta)
    SELECT
        m.id,
        d.id,
        NULLIF(TRIM(n.nota), ''),
        NULLIF(TRIM(n.ch), ''),
        n.falta
    FROM public.staging_notas n
    JOIN public.staging_resultado r
      ON r.ano             = n.ano
     AND TRIM(r.turma)     = TRIM(n.turma)
     AND TRIM(r.estudante) = TRIM(n.estudante)
    JOIN public.ocs o         ON o.codigo       = TRIM(r.oc)
    JOIN public.estudantes e  ON e.nome         = TRIM(n.estudante)
    JOIN public.turmas t      ON t.ano          = r.ano
                             AND t.nome         = TRIM(r.turma)
                             AND t.oc_id        = o.id
    JOIN public.matriculas m  ON m.estudante_id = e.id
                             AND m.turma_id     = t.id
    JOIN public.disciplinas d ON d.nome         = TRIM(n.disciplina)
                             AND d.oc_id        = t.oc_id
    WHERE NOT EXISTS (
        SELECT 1
        FROM public.notas nt
        WHERE nt.matricula_id  = m.id
          AND nt.disciplina_id = d.id
    );

    GET DIAGNOSTICS v_notas_ins = ROW_COUNT;
    RAISE NOTICE '[ETAPA 4] Notas: % registro(s) novo(s) inserido(s).', v_notas_ins;

    -- ==========================================================================
    -- 5. RECONCILIACAO POS-CARGA (garante que nenhum registro foi perdido)
    -- ==========================================================================
    SELECT COUNT(*) INTO v_stg_not_total FROM public.staging_notas;

    SELECT
        COUNT(*),
        COUNT(*) FILTER (
            WHERE COALESCE(NULLIF(TRIM(r.res_final), ''), '')   <> COALESCE(NULLIF(TRIM(m.res_final), ''), '')
               OR COALESCE(r.porc_faltas, -1)                   <> COALESCE(m.porc_faltas, -1)
               OR COALESCE(NULLIF(TRIM(r.tot_faltas), ''), '')  <> COALESCE(NULLIF(TRIM(m.tot_faltas), ''), '')
               OR COALESCE(NULLIF(TRIM(r.ch_anual), ''), '')    <> COALESCE(NULLIF(TRIM(m.ch_anual), ''), '')
               OR COALESCE(r.dias_letivos, -1)                  <> COALESCE(m.dias_letivos, -1)
               OR COALESCE(NULLIF(TRIM(r.observacoes), ''), '') <> COALESCE(NULLIF(TRIM(m.observacoes), ''), '')
        )
    INTO v_mat_conferidas, v_mat_div
    FROM public.staging_resultado r
    JOIN public.ocs o        ON o.codigo       = TRIM(r.oc)
    JOIN public.estudantes e ON e.nome         = TRIM(r.estudante)
    JOIN public.turmas t     ON t.ano          = r.ano
                            AND t.nome         = TRIM(r.turma)
                            AND t.oc_id        = o.id
    JOIN public.matriculas m ON m.estudante_id = e.id
                            AND m.turma_id     = t.id;

    SELECT
        COUNT(*),
        COUNT(*) FILTER (
            WHERE COALESCE(NULLIF(TRIM(n.nota), ''), '') <> COALESCE(NULLIF(TRIM(nt.nota), ''), '')
               OR COALESCE(NULLIF(TRIM(n.ch), ''), '')   <> COALESCE(NULLIF(TRIM(nt.ch), ''), '')
               OR COALESCE(n.falta, -1)                  <> COALESCE(nt.falta, -1)
        )
    INTO v_not_conferidas, v_not_div
    FROM public.staging_notas n
    JOIN public.staging_resultado r
      ON r.ano             = n.ano
     AND TRIM(r.turma)     = TRIM(n.turma)
     AND TRIM(r.estudante) = TRIM(n.estudante)
    JOIN public.ocs o         ON o.codigo       = TRIM(r.oc)
    JOIN public.estudantes e  ON e.nome         = TRIM(n.estudante)
    JOIN public.turmas t      ON t.ano          = r.ano
                             AND t.nome         = TRIM(r.turma)
                             AND t.oc_id        = o.id
    JOIN public.matriculas m  ON m.estudante_id = e.id
                             AND m.turma_id     = t.id
    JOIN public.disciplinas d ON d.nome         = TRIM(n.disciplina)
                             AND d.oc_id        = t.oc_id
    JOIN public.notas nt      ON nt.matricula_id  = m.id
                             AND nt.disciplina_id = d.id;

    RAISE NOTICE '[ETAPA 5] Conferencia Matriculas: % de % presentes em producao.', v_mat_conferidas, v_stg_res_total;
    RAISE NOTICE '[ETAPA 5] Conferencia Notas:      % de % presentes em producao.', v_not_conferidas, v_stg_not_total;

    v_mat_puladas := v_stg_res_total - v_matriculas_ins;
    v_not_puladas := v_stg_not_total - v_notas_ins;

    IF v_mat_puladas > 0 THEN
        RAISE NOTICE '[AVISO] % matricula(s) ja existia(m) em producao e foi(ram) pulada(s) sem sobrescrever (% com valor divergente).',
                     v_mat_puladas, v_mat_div;
    END IF;

    IF v_not_puladas > 0 THEN
        RAISE NOTICE '[AVISO] % nota(s) ja existia(m) em producao e foi(ram) pulada(s) sem sobrescrever (% com valor divergente).',
                     v_not_puladas, v_not_div;
    END IF;

    IF v_mat_conferidas <> v_stg_res_total THEN
        RAISE EXCEPTION '[ABORTADO] Divergencia na reconciliacao de matriculas (% conferidas vs % na staging).', v_mat_conferidas, v_stg_res_total;
    END IF;

    IF v_not_conferidas <> v_stg_not_total THEN
        RAISE EXCEPTION '[ABORTADO] Divergencia na reconciliacao de notas (% conferidas vs % na staging).', v_not_conferidas, v_stg_not_total;
    END IF;

    IF v_stg_sistec_validos > 0 THEN
        SELECT COUNT(*) INTO v_sistec_conferidos
        FROM public.staging_sistec s
        JOIN public.estudantes e ON e.nome = TRIM(s.estudante)
        WHERE NULLIF(TRIM(s.cd_sistec), '') IS NOT NULL
          AND NULLIF(TRIM(e.cd_sistec), '') = NULLIF(TRIM(s.cd_sistec), '');

        RAISE NOTICE '[ETAPA 5] Conferencia SISTEC:     % de % presentes e confirmados em producao.',
                     v_sistec_conferidos, v_stg_sistec_validos;

        IF v_sistec_conferidos <> v_stg_sistec_validos THEN
            RAISE EXCEPTION '[ABORTADO] Divergencia na reconciliacao SISTEC (% conferidos vs % validos na staging).',
                            v_sistec_conferidos, v_stg_sistec_validos;
        END IF;
    END IF;

    -- ==========================================================================
    -- 6. CONTROLE DE DRY-RUN
    -- ==========================================================================
    IF v_dry_run THEN
        RAISE EXCEPTION 'DRY-RUN CONCLUIDO COM SUCESSO - ROLLBACK EXECUTADO (NENHUM DADO FOI ALTERADO).';
    END IF;

    RAISE NOTICE '==========================================================';
    RAISE NOTICE ' MIGRACAO CONCLUIDA E CONFIRMADA COM SUCESSO!             ';
    RAISE NOTICE '==========================================================';
END $$;

COMMIT;
