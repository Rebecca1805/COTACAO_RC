-- =====================================================================
-- MIGRAÇÃO 011 (BE-6): IMPORTAÇÃO TRANSACIONAL DE PRODUTOS E CLIENTES
-- Aditiva e 100% compatível com o piloto Streamlit
-- =====================================================================

BEGIN;

-- =====================================================================
-- 0. AJUSTE ADITIVO PARA DECISÃO O7 (Sinalizar item descontinuado)
-- =====================================================================
ALTER TABLE public.cotacao_itens
    ADD COLUMN IF NOT EXISTS item_descontinuado boolean NOT NULL DEFAULT false;

-- =====================================================================
-- 1. FUNÇÃO AUXILIAR: CONVERSÃO E VALIDAÇÃO DE PREÇO BRASILEIRO
-- Aceita '1234,56', '1.234,56', 'R$ 50,00' ou vazio (vira 0).
-- Rejeita textos como 'consultar', '-', 'N/A' para apontar linha/coluna.
-- =====================================================================
CREATE OR REPLACE FUNCTION public.parse_preco_br_rpc(p_valor text)
RETURNS numeric
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
    v_limpo text;
    v_num numeric;
BEGIN
    IF p_valor IS NULL THEN
        RETURN 0;
    END IF;

    v_limpo := trim(p_valor);
    IF v_limpo = '' OR lower(v_limpo) IN ('nan', 'none', 'null') THEN
        RETURN 0;
    END IF;

    -- Remove símbolo R$ e espaços
    v_limpo := trim(regexp_replace(v_limpo, 'R\$', '', 'gi'));
    v_limpo := replace(v_limpo, ' ', '');

    IF v_limpo = '' THEN
        RAISE EXCEPTION 'PRECO_INVALIDO';
    END IF;

    -- Padrão brasileiro com milhar e vírgula decimal (ex: 1.234,56)
    IF position(',' in v_limpo) > 0 AND position('.' in v_limpo) > 0 THEN
        v_limpo := replace(v_limpo, '.', '');
        v_limpo := replace(v_limpo, ',', '.');
    ELSIF position(',' in v_limpo) > 0 THEN
        v_limpo := replace(v_limpo, ',', '.');
    END IF;

    -- Garante formato numérico válido e não negativo
    IF v_limpo !~ '^[0-9]+(\.[0-9]+)?$' THEN
        RAISE EXCEPTION 'PRECO_INVALIDO';
    END IF;

    v_num := round(v_limpo::numeric, 2);
    IF v_num < 0 THEN
        RAISE EXCEPTION 'PRECO_INVALIDO';
    END IF;

    RETURN v_num;
END;
$$;

-- =====================================================================
-- 2. RPC: IMPORTAÇÃO TRANSACIONAL DE PRODUTOS (TUDO OU NADA)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.importar_produtos_rpc(
    p_itens jsonb,
    p_tabela_preco_id uuid DEFAULT NULL,
    p_confirmar_desativacao_em_massa boolean DEFAULT false,
    p_dry_run boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_papel text;
    v_rep_id uuid;
    v_empresa_id uuid;
    v_elem jsonb;
    v_idx integer := 0;
    v_linha integer;
    v_codigo text;
    v_produto text;
    v_unidade text;
    v_erros jsonb := '[]'::jsonb;
    v_codigos_vistos text[] := ARRAY[]::text[];
    v_col_campo text;
    v_col_nome text;
    v_val_txt text;
    v_preco_tmp numeric;

    -- Preços validados da linha
    v_p_retira numeric;
    v_p_entrega numeric;
    v_p_100 numeric;
    v_p_200 numeric;
    v_p_300 numeric;
    v_p_400 numeric;
    v_p_500 numeric;
    v_p_600 numeric;
    v_p_unico numeric;

    -- Contadores e impactos
    v_total_ativos_antes integer := 0;
    v_novos integer := 0;
    v_atualizados integer := 0;
    v_desativados integer := 0;
    v_cotacoes_recalculadas integer := 0;
    v_cotacoes_pendentes_afetadas jsonb := '[]'::jsonb;
    v_cot record;
    v_item record;
    v_novo_preco_base numeric;
    v_novo_subtotal numeric;
    v_soma_subtotais numeric;
    v_teve_recalculo boolean;
    v_coluna_cliente text;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    SELECT papel, representante_id
      INTO v_papel, v_rep_id
    FROM public.perfis_usuario
    WHERE user_id = v_uid
      AND ativo = true;

    IF v_papel NOT IN ('REPRESENTANTE', 'ADMIN') OR v_rep_id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Apenas representantes autenticados podem importar tabelas de preços.');
    END IF;

    IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' OR jsonb_array_length(p_itens) = 0 THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'A planilha enviada não possui linhas de produtos.');
    END IF;

    -- Se uma tabela_preco_id foi informada, valida vínculo com o representante
    IF p_tabela_preco_id IS NOT NULL THEN
        SELECT tp.empresa_id
          INTO v_empresa_id
        FROM public.tabelas_preco tp
        JOIN public.representante_empresas re ON re.empresa_id = tp.empresa_id
        WHERE tp.id = p_tabela_preco_id
          AND tp.ativa = true
          AND re.representante_id = v_rep_id
          AND re.ativo = true;

        IF v_empresa_id IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'mensagem', 'Tabela de preços inválida ou não vinculada ao seu perfil.');
        END IF;
    END IF;

    -- CORREÇÃO: limpa tabela temporária caso a função seja chamada mais de uma vez na mesma sessão
    DROP TABLE IF EXISTS pg_temp.tmp_import_produtos;

    -- Tabela temporária na transação (descartada automaticamente ao final)
    CREATE TEMP TABLE tmp_import_produtos (
        linha integer,
        codigo text PRIMARY KEY,
        produto text,
        unidade text,
        preco_retira numeric(10,2),
        preco_entrega numeric(10,2),
        preco_100a199km numeric(10,2),
        preco_200a299km numeric(10,2),
        preco_300a399km numeric(10,2),
        preco_acima400km numeric(10,2),
        preco_acima500km numeric(10,2),
        preco_acima600km numeric(10,2),
        preco_unico numeric(10,2)
    ) ON COMMIT DROP;

    -- =================================================================
    -- FASE 1: VALIDAÇÃO COMPLETA (NENHUMA ESCRITA NO BANCO REAL AINDA)
    -- =================================================================
    FOR v_elem IN SELECT * FROM jsonb_array_elements(p_itens)
    LOOP
        v_idx := v_idx + 1;
        v_linha := COALESCE((v_elem->>'linha')::integer, v_idx + 1);
        v_codigo := trim(COALESCE(v_elem->>'codigo', ''));
        v_produto := trim(COALESCE(v_elem->>'produto', ''));
        v_unidade := NULLIF(trim(COALESCE(v_elem->>'unidade', '')), '');

        IF v_codigo = '' OR lower(v_codigo) IN ('nan', 'none', 'null') THEN
            v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                'linha', v_linha,
                'coluna', 'Código',
                'valor', COALESCE(v_elem->>'codigo', ''),
                'mensagem', 'Código do produto obrigatório.'
            ));
        ELSIF v_codigo = ANY(v_codigos_vistos) THEN
            v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                'linha', v_linha,
                'coluna', 'Código',
                'valor', v_codigo,
                'mensagem', 'Código duplicado dentro da mesma planilha.'
            ));
        ELSE
            v_codigos_vistos := array_append(v_codigos_vistos, v_codigo);
        END IF;

        IF v_produto = '' OR lower(v_produto) IN ('nan', 'none', 'null') THEN
            v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                'linha', v_linha,
                'coluna', 'Produto',
                'valor', COALESCE(v_elem->>'produto', ''),
                'mensagem', 'Descrição do produto obrigatória.'
            ));
        END IF;

        -- Valida todas as colunas de preço com identificação exata da coluna
        FOR v_col_campo, v_col_nome IN
            SELECT * FROM (VALUES
                ('preco_retira',    'Retira'),
                ('preco_entrega',   'Entrega (0 a 99 km)'),
                ('preco_100a199km', '100 a 199 km'),
                ('preco_200a299km', '200 a 299 km'),
                ('preco_300a399km', '300 a 399 km'),
                ('preco_acima400km','400 a 500 km'),
                ('preco_acima500km','501 a 600 km'),
                ('preco_acima600km','Acima de 600 km'),
                ('preco_unico',     'Preço Único')
            ) AS cols(campo, nome)
        LOOP
            v_val_txt := v_elem->>v_col_campo;
            BEGIN
                v_preco_tmp := public.parse_preco_br_rpc(v_val_txt);
            EXCEPTION WHEN OTHERS THEN
                v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                    'linha', v_linha,
                    'coluna', v_col_nome,
                    'valor', COALESCE(v_val_txt, ''),
                    'mensagem', 'Valor inválido para preço. Use o formato 1234,56 ou deixe em branco.'
                ));
            END;
        END LOOP;

        -- Se a linha não teve erro, guarda na tabela temporária
        IF jsonb_array_length(v_erros) = 0 THEN
            v_p_retira  := public.parse_preco_br_rpc(v_elem->>'preco_retira');
            v_p_entrega := public.parse_preco_br_rpc(v_elem->>'preco_entrega');
            v_p_100     := public.parse_preco_br_rpc(v_elem->>'preco_100a199km');
            v_p_200     := public.parse_preco_br_rpc(v_elem->>'preco_200a299km');
            v_p_300     := public.parse_preco_br_rpc(v_elem->>'preco_300a399km');
            v_p_400     := public.parse_preco_br_rpc(v_elem->>'preco_acima400km');
            v_p_500     := public.parse_preco_br_rpc(v_elem->>'preco_acima500km');
            v_p_600     := public.parse_preco_br_rpc(v_elem->>'preco_acima600km');
            v_p_unico   := public.parse_preco_br_rpc(v_elem->>'preco_unico');

            INSERT INTO tmp_import_produtos VALUES (
                v_linha, v_codigo, v_produto, v_unidade,
                v_p_retira, v_p_entrega, v_p_100, v_p_200, v_p_300,
                v_p_400, v_p_500, v_p_600, v_p_unico
            );
        END IF;
    END LOOP;

    -- Se houve qualquer erro em qualquer linha, aborta tudo (transacional)
    IF jsonb_array_length(v_erros) > 0 THEN
        RETURN jsonb_build_object(
            'ok', false,
            'mensagem', format('Importação cancelada: encontramos %s erro(s) na planilha. Nenhuma alteração foi salva.', jsonb_array_length(v_erros)),
            'erros', v_erros
        );
    END IF;

    -- =================================================================
    -- FASE 2: CÁLCULO DE IMPACTO (NOVOS, ATUALIZADOS, DESATIVADOS)
    -- =================================================================
    SELECT count(*)
      INTO v_total_ativos_antes
    FROM public.produtos
    WHERE representante_id = v_rep_id
      AND ativo = true
      AND (p_tabela_preco_id IS NULL OR tabela_preco_id = p_tabela_preco_id OR tabela_preco_id IS NULL);

    SELECT count(*)
      INTO v_novos
    FROM tmp_import_produtos t
    WHERE NOT EXISTS (
        SELECT 1 FROM public.produtos p
        WHERE p.representante_id = v_rep_id
          AND p.codigo = t.codigo
    );

    SELECT count(*)
      INTO v_atualizados
    FROM tmp_import_produtos t
    WHERE EXISTS (
        SELECT 1 FROM public.produtos p
        WHERE p.representante_id = v_rep_id
          AND p.codigo = t.codigo
    );

    SELECT count(*)
      INTO v_desativados
    FROM public.produtos p
    WHERE p.representante_id = v_rep_id
      AND p.ativo = true
      AND (p_tabela_preco_id IS NULL OR p.tabela_preco_id = p_tabela_preco_id OR p.tabela_preco_id IS NULL)
      AND NOT EXISTS (
          SELECT 1 FROM tmp_import_produtos t WHERE t.codigo = p.codigo
      );

    -- Trava de segurança: mais de 50% do catálogo seria desativado
    IF v_total_ativos_antes > 0
       AND (v_desativados::numeric / v_total_ativos_antes::numeric) > 0.5
       AND NOT COALESCE(p_confirmar_desativacao_em_massa, false) THEN
        RETURN jsonb_build_object(
            'ok', false,
            'requer_confirmacao', true,
            'mensagem', format('Atenção: %s de %s produtos ativos serão desativados (mais de 50%% do catálogo). Confirme para prosseguir.', v_desativados, v_total_ativos_antes),
            'resumo', jsonb_build_object(
                'novos', v_novos,
                'atualizados', v_atualizados,
                'desativados', v_desativados
            )
        );
    END IF;

    -- Modo prévia (dry_run): retorna o resumo sem gravar no banco
    IF COALESCE(p_dry_run, false) THEN
        RETURN jsonb_build_object(
            'ok', true,
            'dry_run', true,
            'mensagem', 'Planilha validada com sucesso! Pronta para importar.',
            'resumo', jsonb_build_object(
                'novos', v_novos,
                'atualizados', v_atualizados,
                'desativados', v_desativados
            )
        );
    END IF;

    -- =================================================================
    -- FASE 3: GRAVAÇÃO TRANSACIONAL NO CATÁLOGO
    -- =================================================================
    -- 3.1 Atualiza produtos já existentes (reativando se estavam inativos)
    UPDATE public.produtos p
    SET produto = t.produto,
        unidade = t.unidade,
        preco_retira = t.preco_retira,
        preco_entrega = t.preco_entrega,
        preco_100a199km = t.preco_100a199km,
        preco_200a299km = t.preco_200a299km,
        preco_300a399km = t.preco_300a399km,
        preco_acima400km = t.preco_acima400km,
        preco_acima500km = t.preco_acima500km,
        preco_acima600km = t.preco_acima600km,
        preco_unico = t.preco_unico,
        tabela_preco_id = COALESCE(p_tabela_preco_id, p.tabela_preco_id),
        ativo = true,
        updated_at = now()
    FROM tmp_import_produtos t
    WHERE p.representante_id = v_rep_id
      AND p.codigo = t.codigo;

    -- 3.2 Insere produtos novos
    INSERT INTO public.produtos (
        representante_id,
        tabela_preco_id,
        codigo,
        produto,
        unidade,
        preco_retira,
        preco_entrega,
        preco_100a199km,
        preco_200a299km,
        preco_300a399km,
        preco_acima400km,
        preco_acima500km,
        preco_acima600km,
        preco_unico,
        ativo,
        updated_at
    )
    SELECT
        v_rep_id,
        p_tabela_preco_id,
        t.codigo,
        t.produto,
        t.unidade,
        t.preco_retira,
        t.preco_entrega,
        t.preco_100a199km,
        t.preco_200a299km,
        t.preco_300a399km,
        t.preco_acima400km,
        t.preco_acima500km,
        t.preco_acima600km,
        t.preco_unico,
        true,
        now()
    FROM tmp_import_produtos t
    WHERE NOT EXISTS (
        SELECT 1 FROM public.produtos p
        WHERE p.representante_id = v_rep_id
          AND p.codigo = t.codigo
    );

    -- 3.3 Inativa itens fora da planilha (nunca apaga para preservar histórico)
    UPDATE public.produtos p
    SET ativo = false,
        updated_at = now()
    WHERE p.representante_id = v_rep_id
      AND p.ativo = true
      AND (p_tabela_preco_id IS NULL OR p.tabela_preco_id = p_tabela_preco_id OR p.tabela_preco_id IS NULL)
      AND NOT EXISTS (
          SELECT 1 FROM tmp_import_produtos t WHERE t.codigo = p.codigo
      );

    -- =================================================================
    -- FASE 4: RECÁLCULO DE COTAÇÕES PENDENTES E ALERTA O7
    -- =================================================================
    FOR v_cot IN
        SELECT c.id, c.forma_recebimento, c.desconto_geral_percentual,
               COALESCE(cl.coluna_preco, 'preco_entrega') AS coluna_preco_cliente,
               tp.tipo_preco
        FROM public.cotacoes c
        LEFT JOIN public.clientes cl ON cl.id = c.cliente_id
        LEFT JOIN public.tabelas_preco tp ON tp.id = c.tabela_preco_id
        WHERE c.representante_id = v_rep_id
          AND c.status = 'PENDENTE'
    LOOP
        v_soma_subtotais := 0;
        v_teve_recalculo := false;

        FOR v_item IN
            SELECT ci.*, p.ativo AS prod_ativo, p.produto AS prod_nome_novo, p.unidade AS prod_un_nova,
                   p.preco_retira, p.preco_entrega, p.preco_100a199km, p.preco_200a299km,
                   p.preco_300a399km, p.preco_acima400km, p.preco_acima500km, p.preco_acima600km,
                   p.preco_unico
            FROM public.cotacao_itens ci
            LEFT JOIN public.produtos p ON p.id = ci.produto_id
            WHERE ci.cotacao_id = v_cot.id
        LOOP
            IF v_item.prod_ativo IS FALSE THEN
                -- Decisão O7: sinaliza o item descontinuado sem remover da cotação pendente
                UPDATE public.cotacao_itens
                SET item_descontinuado = true
                WHERE id = v_item.id;

                v_cotacoes_pendentes_afetadas := v_cotacoes_pendentes_afetadas || jsonb_build_array(
                    jsonb_build_object(
                        'cotacao_id', v_cot.id,
                        'codigo', v_item.codigo,
                        'produto', v_item.produto
                    )
                );
                v_soma_subtotais := v_soma_subtotais + COALESCE(v_item.subtotal, 0);
            ELSIF v_item.prod_ativo IS TRUE THEN
                IF COALESCE(v_cot.tipo_preco, 'FAIXA') = 'UNICO' THEN
                    v_novo_preco_base := COALESCE(v_item.preco_unico, 0);
                ELSIF v_cot.forma_recebimento = 'Retirada no centro de distribuição' THEN
                    v_novo_preco_base := COALESCE(v_item.preco_retira, 0);
                ELSE
                    v_coluna_cliente := COALESCE(v_cot.coluna_preco_cliente, 'preco_entrega');
                    v_novo_preco_base := CASE v_coluna_cliente
                        WHEN 'preco_entrega'    THEN COALESCE(v_item.preco_entrega, 0)
                        WHEN 'preco_100a199km'  THEN COALESCE(v_item.preco_100a199km, 0)
                        WHEN 'preco_200a299km'  THEN COALESCE(v_item.preco_200a299km, 0)
                        WHEN 'preco_300a399km'  THEN COALESCE(v_item.preco_300a399km, 0)
                        WHEN 'preco_acima400km' THEN COALESCE(v_item.preco_acima400km, 0)
                        WHEN 'preco_acima500km' THEN COALESCE(v_item.preco_acima500km, 0)
                        WHEN 'preco_acima600km' THEN COALESCE(v_item.preco_acima600km, 0)
                        ELSE COALESCE(v_item.preco_entrega, 0)
                    END;
                END IF;

                v_novo_subtotal := round(
                    (v_novo_preco_base * COALESCE(v_item.quantidade, 0))
                    * (1 - COALESCE(v_item.desconto_percentual, 0) / 100.0),
                    2
                );

                UPDATE public.cotacao_itens
                SET preco_unitario = v_novo_preco_base,
                    subtotal = v_novo_subtotal,
                    produto = COALESCE(v_item.prod_nome_novo, v_item.produto),
                    unidade = COALESCE(v_item.prod_un_nova, v_item.unidade),
                    item_descontinuado = false
                WHERE id = v_item.id;

                v_soma_subtotais := v_soma_subtotais + v_novo_subtotal;
                v_teve_recalculo := true;
            ELSE
                v_soma_subtotais := v_soma_subtotais + COALESCE(v_item.subtotal, 0);
            END IF;
        END LOOP;

        IF v_teve_recalculo THEN
            UPDATE public.cotacoes
            SET total_original = v_soma_subtotais,
                total_final = round(v_soma_subtotais * (1 - COALESCE(v_cot.desconto_geral_percentual, 0) / 100.0), 2)
            WHERE id = v_cot.id;

            v_cotacoes_recalculadas := v_cotacoes_recalculadas + 1;
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'ok', true,
        'mensagem', format(
            'Tabela sincronizada! %s novo(s), %s atualizado(s), %s desativado(s).',
            v_novos, v_atualizados, v_desativados
        ),
        'resumo', jsonb_build_object(
            'novos', v_novos,
            'atualizados', v_atualizados,
            'desativados', v_desativados,
            'cotacoes_recalculadas', v_cotacoes_recalculadas,
            'itens_descontinuados_em_pendentes', v_cotacoes_pendentes_afetadas
        )
    );
END;
$$;

-- =====================================================================
-- 3. RPC: IMPORTAÇÃO TRANSACIONAL DE CLIENTES (TUDO OU NADA)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.importar_clientes_rpc(
    p_clientes jsonb,
    p_dry_run boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_papel text;
    v_rep_id uuid;
    v_elem jsonb;
    v_idx integer := 0;
    v_linha integer;
    v_nome text;
    v_cnpj text;
    v_tel text;
    v_cidade text;
    v_dist_txt text;
    v_dist integer;
    v_col_preco text;
    v_visu_txt text;
    v_visu boolean;
    v_ret_txt text;
    v_ret boolean;
    v_erros jsonb := '[]'::jsonb;
    v_cnpjs_vistos text[] := ARRAY[]::text[];
    v_tels_vistos text[] := ARRAY[]::text[];
    v_cliente_existente_id uuid;
    v_rep_dono_cnpj uuid;
    v_novos integer := 0;
    v_atualizados integer := 0;
    v_row record;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    SELECT papel, representante_id
      INTO v_papel, v_rep_id
    FROM public.perfis_usuario
    WHERE user_id = v_uid
      AND ativo = true;

    IF v_papel NOT IN ('REPRESENTANTE', 'ADMIN') OR v_rep_id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Apenas representantes autenticados podem importar clientes.');
    END IF;

    IF p_clientes IS NULL OR jsonb_typeof(p_clientes) <> 'array' OR jsonb_array_length(p_clientes) = 0 THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'A planilha enviada não possui linhas de clientes.');
    END IF;

    -- CORREÇÃO: limpa tabela temporária caso a função seja chamada mais de uma vez na mesma sessão
    DROP TABLE IF EXISTS pg_temp.tmp_import_clientes;

    CREATE TEMP TABLE tmp_import_clientes (
        linha integer,
        cliente_existente_id uuid,
        nome text,
        cnpj text,
        telefone text,
        cidade text,
        distancia_km integer,
        coluna_preco text,
        visualiza_preco boolean,
        permite_retirada boolean
    ) ON COMMIT DROP;

    -- =================================================================
    -- FASE 1: VALIDAÇÃO COMPLETA POR LINHA E COLUNA
    -- =================================================================
    FOR v_elem IN SELECT * FROM jsonb_array_elements(p_clientes)
    LOOP
        v_idx := v_idx + 1;
        v_linha := COALESCE((v_elem->>'linha')::integer, v_idx + 1);
        v_nome := upper(trim(COALESCE(v_elem->>'nome', '')));
        v_cnpj := regexp_replace(COALESCE(v_elem->>'cnpj', ''), '\D', '', 'g');
        v_tel  := regexp_replace(COALESCE(v_elem->>'telefone', ''), '\D', '', 'g');
        v_cidade := trim(COALESCE(v_elem->>'cidade', ''));

        -- 1. Valida Nome
        IF v_nome = '' OR lower(v_nome) IN ('nan', 'none', 'null') THEN
            v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                'linha', v_linha,
                'coluna', 'NOME',
                'valor', COALESCE(v_elem->>'nome', ''),
                'mensagem', 'Nome do cliente é obrigatório.'
            ));
        END IF;

        -- 2. Exige ao menos CNPJ ou Telefone
        IF v_cnpj = '' AND v_tel = '' THEN
            v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                'linha', v_linha,
                'coluna', 'CNPJ / TELEFONE',
                'valor', '',
                'mensagem', 'Informe pelo menos o CNPJ (14 dígitos) ou o Telefone com DDD.'
            ));
        END IF;

        -- 3. Valida formato e duplicidade de CNPJ
        IF v_cnpj <> '' THEN
            IF length(v_cnpj) <> 14 THEN
                v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                    'linha', v_linha,
                    'coluna', 'CNPJ',
                    'valor', COALESCE(v_elem->>'cnpj', ''),
                    'mensagem', 'CNPJ inválido: deve conter exatamente 14 dígitos.'
                ));
            ELSIF v_cnpj = ANY(v_cnpjs_vistos) THEN
                v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                    'linha', v_linha,
                    'coluna', 'CNPJ',
                    'valor', v_cnpj,
                    'mensagem', 'CNPJ duplicado dentro da mesma planilha.'
                ));
            ELSE
                v_cnpjs_vistos := array_append(v_cnpjs_vistos, v_cnpj);

                -- Regra BD-5 / O6: CNPJ não pode repetir entre representantes
                SELECT representante_id
                  INTO v_rep_dono_cnpj
                FROM public.clientes
                WHERE cnpj = v_cnpj
                LIMIT 1;

                IF v_rep_dono_cnpj IS NOT NULL AND v_rep_dono_cnpj <> v_rep_id THEN
                    v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                        'linha', v_linha,
                        'coluna', 'CNPJ',
                        'valor', v_cnpj,
                        'mensagem', 'Não foi possível importar este CNPJ. Fale com a administração.'
                    ));
                END IF;
            END IF;
        END IF;

        -- 4. Valida formato e duplicidade de Telefone
        IF v_tel <> '' THEN
            IF length(v_tel) < 10 OR length(v_tel) > 13 THEN
                v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                    'linha', v_linha,
                    'coluna', 'TELEFONE',
                    'valor', COALESCE(v_elem->>'telefone', ''),
                    'mensagem', 'Telefone inválido: informe DDD + número (10 ou 11 dígitos).'
                ));
            ELSIF v_tel = ANY(v_tels_vistos) THEN
                v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                    'linha', v_linha,
                    'coluna', 'TELEFONE',
                    'valor', v_tel,
                    'mensagem', 'Telefone duplicado dentro da mesma planilha.'
                ));
            ELSE
                v_tels_vistos := array_append(v_tels_vistos, v_tel);
            END IF;
        END IF;

        -- 5. Valida Distância (km)
        v_dist_txt := trim(COALESCE(v_elem->>'distancia', ''));
        IF v_dist_txt = '' OR lower(v_dist_txt) IN ('nan', 'none', 'null') THEN
            v_dist := 0;
        ELSE
            v_dist_txt := regexp_replace(v_dist_txt, '\s*km\s*$', '', 'i');
            IF v_dist_txt !~ '^[0-9]+$' THEN
                v_erros := v_erros || jsonb_build_array(jsonb_build_object(
                    'linha', v_linha,
                    'coluna', 'DISTANCIA',
                    'valor', COALESCE(v_elem->>'distancia', ''),
                    'mensagem', 'Distância inválida: informe um número inteiro em km (ex: 120).'
                ));
                v_dist := 0;
            ELSE
                v_dist := v_dist_txt::integer;
            END IF;
        END IF;

        -- 6. Flags opcionais (Visualiza Preço = true por padrão; Retirada = false por padrão)
        v_visu_txt := lower(trim(COALESCE(v_elem->>'visualiza_preco', '')));
        v_visu := NOT (v_visu_txt IN ('não', 'nao', 'n', 'false', '0', 'block'));

        v_ret_txt := lower(trim(COALESCE(v_elem->>'permite_retirada', '')));
        v_ret := (v_ret_txt IN ('sim', 's', 'true', '1', 'yes', 'liberado'));

        -- 7. Verifica se já existe cadastro deste representante (por CNPJ ou Telefone)
        v_cliente_existente_id := NULL;
        IF v_cnpj <> '' THEN
            SELECT id INTO v_cliente_existente_id
            FROM public.clientes
            WHERE representante_id = v_rep_id AND cnpj = v_cnpj
            LIMIT 1;
        END IF;

        IF v_cliente_existente_id IS NULL AND v_tel <> '' THEN
            SELECT id INTO v_cliente_existente_id
            FROM public.clientes
            WHERE representante_id = v_rep_id AND telefone = v_tel
            LIMIT 1;
        END IF;

        IF v_cliente_existente_id IS NULL THEN
            v_novos := v_novos + 1;
        ELSE
            v_atualizados := v_atualizados + 1;
        END IF;

        v_col_preco := public.calcular_coluna_preco_por_km(v_dist);

        INSERT INTO tmp_import_clientes VALUES (
            v_linha,
            v_cliente_existente_id,
            v_nome,
            NULLIF(v_cnpj, ''),
            NULLIF(v_tel, ''),
            v_cidade,
            v_dist,
            v_col_preco,
            v_visu,
            v_ret
        );
    END LOOP;

    -- Aborta tudo se houver qualquer erro
    IF jsonb_array_length(v_erros) > 0 THEN
        RETURN jsonb_build_object(
            'ok', false,
            'mensagem', format('Importação cancelada: encontramos %s erro(s) na planilha de clientes. Nenhuma alteração foi salva.', jsonb_array_length(v_erros)),
            'erros', v_erros
        );
    END IF;

    IF COALESCE(p_dry_run, false) THEN
        RETURN jsonb_build_object(
            'ok', true,
            'dry_run', true,
            'mensagem', 'Planilha de clientes validada com sucesso! Pronta para importar.',
            'resumo', jsonb_build_object(
                'novos', v_novos,
                'atualizados', v_atualizados,
                'desativados', 0
            )
        );
    END IF;

    -- =================================================================
    -- FASE 2: GRAVAÇÃO TRANSACIONAL (INSERE NOVOS E ATUALIZA EXISTENTES)
    -- =================================================================
    FOR v_row IN SELECT * FROM tmp_import_clientes ORDER BY linha
    LOOP
        IF v_row.cliente_existente_id IS NOT NULL THEN
            UPDATE public.clientes
            SET nome = v_row.nome,
                cnpj = COALESCE(v_row.cnpj, cnpj),
                telefone = COALESCE(v_row.telefone, telefone),
                cidade = v_row.cidade,
                distancia_km = v_row.distancia_km,
                coluna_preco = v_row.coluna_preco,
                visualiza_preco = v_row.visualiza_preco,
                permite_retirada = v_row.permite_retirada,
                status_cliente = 'CLIENTE'
            WHERE id = v_row.cliente_existente_id
              AND representante_id = v_rep_id;
        ELSE
            INSERT INTO public.clientes (
                representante_id,
                nome,
                cnpj,
                telefone,
                cidade,
                distancia_km,
                coluna_preco,
                visualiza_preco,
                permite_retirada,
                status_cliente,
                senha_hash
            ) VALUES (
                v_rep_id,
                v_row.nome,
                v_row.cnpj,
                v_row.telefone,
                v_row.cidade,
                v_row.distancia_km,
                v_row.coluna_preco,
                v_row.visualiza_preco,
                v_row.permite_retirada,
                'CLIENTE',
                NULL
            );
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'ok', true,
        'mensagem', format(
            'Clientes importados com sucesso! %s novo(s), %s atualizado(s).',
            v_novos, v_atualizados
        ),
        'resumo', jsonb_build_object(
            'novos', v_novos,
            'atualizados', v_atualizados,
            'desativados', 0
        )
    );
END;
$$;

-- =====================================================================
-- 4. PERMISSÕES DE EXECUÇÃO (Apenas usuários autenticados)
-- =====================================================================
REVOKE ALL ON FUNCTION public.parse_preco_br_rpc(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.importar_produtos_rpc(jsonb, uuid, boolean, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.importar_clientes_rpc(jsonb, boolean) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.parse_preco_br_rpc(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.importar_produtos_rpc(jsonb, uuid, boolean, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.importar_clientes_rpc(jsonb, boolean) TO authenticated;

COMMIT;