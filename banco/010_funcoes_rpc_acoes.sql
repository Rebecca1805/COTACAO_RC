-- =====================================================================
-- MIGRAÇÃO 010 (BE-5): FUNÇÕES RPC PARA AÇÕES DE NEGÓCIO
-- Aditiva e 100% compatível com o piloto Streamlit
-- =====================================================================

BEGIN;

-- =====================================================================
-- 1. FUNÇÃO AUXILIAR: RÉGUA DE FAIXA DE PREÇO POR DISTÂNCIA (Gabarito BE-3)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.calcular_coluna_preco_por_km(p_distancia_km integer)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
    v_dist integer := COALESCE(p_distancia_km, 0);
BEGIN
    IF v_dist < 100 THEN
        RETURN 'preco_entrega';
    ELSIF v_dist < 200 THEN
        RETURN 'preco_100a199km';
    ELSIF v_dist < 300 THEN
        RETURN 'preco_200a299km';
    ELSIF v_dist < 400 THEN
        RETURN 'preco_300a399km';
    ELSIF v_dist <= 500 THEN
        RETURN 'preco_acima400km';
    ELSIF v_dist <= 600 THEN
        RETURN 'preco_acima500km';
    ELSE
        RETURN 'preco_acima600km';
    END IF;
END;
$$;

-- =====================================================================
-- 2. CRIAR COTAÇÃO (Calcula preços e valida regras no servidor)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.criar_cotacao_rpc(
    p_empresa_id uuid,
    p_tabela_preco_id uuid,
    p_forma_recebimento text,
    p_itens jsonb,
    p_cliente_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_papel text;
    v_rep_sessao uuid;
    v_cli_sessao uuid;
    v_cliente record;
    v_tabela record;
    v_cotacao_id text;
    v_prefixo text;
    v_forma text := COALESCE(NULLIF(trim(p_forma_recebimento), ''), 'Entrega');
    v_item jsonb;
    v_prod record;
    v_qtd integer;
    v_preco_unit numeric(10,2);
    v_subtotal numeric(12,2);
    v_total numeric(12,2) := 0;
    v_seq integer := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    SELECT papel, representante_id, cliente_id
      INTO v_papel, v_rep_sessao, v_cli_sessao
    FROM public.perfis_usuario
    WHERE user_id = v_uid
      AND ativo = true;

    IF v_papel IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Perfil de acesso não encontrado.');
    END IF;

    -- Define o cliente alvo conforme o perfil logado
    IF v_papel = 'CLIENTE' THEN
        IF v_cli_sessao IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'mensagem', 'Cadastro de cliente não vinculado.');
        END IF;
        SELECT * INTO v_cliente FROM public.clientes WHERE id = v_cli_sessao;
    ELSIF v_papel IN ('REPRESENTANTE', 'ADMIN') THEN
        IF p_cliente_id IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'mensagem', 'Selecione o cliente para a cotação.');
        END IF;
        SELECT * INTO v_cliente FROM public.clientes WHERE id = p_cliente_id;
        IF v_papel = 'REPRESENTANTE' AND v_cliente.representante_id <> v_rep_sessao THEN
            RETURN jsonb_build_object('ok', false, 'mensagem', 'Cliente não pertence ao seu atendimento.');
        END IF;
    ELSE
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Seu cadastro ainda aguarda validação do representante.');
    END IF;

    IF v_cliente.id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Cliente não encontrado.');
    END IF;

    IF v_cliente.status_cliente <> 'CLIENTE' THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Cadastro pendente de validação pelo representante.');
    END IF;

    -- Valida forma de recebimento e permissão de retirada
    IF v_forma NOT IN ('Entrega', 'Retirada no centro de distribuição') THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Forma de recebimento inválida.');
    END IF;

    IF v_forma = 'Retirada no centro de distribuição' AND COALESCE(v_cliente.permite_retirada, false) = false THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Retirada no centro de distribuição não está habilitada para este cadastro.');
    END IF;

    -- Valida empresa vinculada ao representante do cliente
    IF NOT EXISTS (
        SELECT 1
        FROM public.representante_empresas re
        JOIN public.empresas e ON e.id = re.empresa_id
        WHERE re.representante_id = v_cliente.representante_id
          AND re.empresa_id = p_empresa_id
          AND re.ativo = true
          AND e.ativo = true
    ) THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Empresa inválida ou não vinculada ao representante.');
    END IF;

    -- Valida tabela de preços ativa da empresa
    SELECT id, empresa_id, tipo_preco, ativa
      INTO v_tabela
    FROM public.tabelas_preco
    WHERE id = p_tabela_preco_id
      AND empresa_id = p_empresa_id
      AND ativa = true;

    IF v_tabela.id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Tabela de preços inválida ou inativa.');
    END IF;

    -- Valida lista de itens
    IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' OR jsonb_array_length(p_itens) = 0 THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Adicione pelo menos um produto à cotação.');
    END IF;

    -- Gera ID da cotação no padrão do sistema (4 letras + YYYYMMDDHHMMSS)
    v_prefixo := rpad(
        left(regexp_replace(upper(COALESCE(v_cliente.nome, 'XXXX')), '[^A-Z0-9]', '', 'g'), 4),
        4,
        'X'
    );
    v_cotacao_id := v_prefixo || to_char(now() AT TIME ZONE 'America/Sao_Paulo', 'YYYYMMDDHH24MISS');

    -- Garante unicidade caso duas cotações ocorram no mesmo segundo
    WHILE EXISTS (SELECT 1 FROM public.cotacoes WHERE id = v_cotacao_id) LOOP
        v_seq := v_seq + 1;
        v_cotacao_id := v_prefixo || to_char(now() AT TIME ZONE 'America/Sao_Paulo', 'YYYYMMDDHH24MISS') || '_' || v_seq::text;
    END LOOP;

    -- Insere cabeçalho da cotação (total atualizado logo após processar itens)
    INSERT INTO public.cotacoes (
        id,
        representante_id,
        cliente_id,
        empresa_id,
        tabela_preco_id,
        status,
        forma_recebimento,
        desconto_geral_percentual,
        total_original,
        total_final
    ) VALUES (
        v_cotacao_id,
        v_cliente.representante_id,
        v_cliente.id,
        p_empresa_id,
        p_tabela_preco_id,
        'PENDENTE',
        v_forma,
        0,
        0,
        0
    );

    -- Processa cada item buscando preço real no banco
    FOR v_item IN SELECT * FROM jsonb_array_elements(p_itens)
    LOOP
        v_qtd := COALESCE((v_item->>'quantidade')::integer, 0);
        IF v_qtd <= 0 THEN
            RAISE EXCEPTION 'Quantidade inválida para um dos itens.';
        END IF;

        SELECT *
          INTO v_prod
        FROM public.produtos
        WHERE id = (v_item->>'produto_id')::uuid
          AND representante_id = v_cliente.representante_id
          AND ativo = true
          AND (tabela_preco_id = p_tabela_preco_id OR tabela_preco_id IS NULL);

        IF v_prod.id IS NULL THEN
            RAISE EXCEPTION 'Produto inválido, inativo ou fora da tabela selecionada.';
        END IF;

        -- Regra de preço (UNICO, Retirada ou Faixa por km)
        IF v_tabela.tipo_preco = 'UNICO' THEN
            v_preco_unit := COALESCE(v_prod.preco_unico, 0);
        ELSIF v_forma = 'Retirada no centro de distribuição' THEN
            v_preco_unit := COALESCE(v_prod.preco_retira, 0);
        ELSE
            v_preco_unit := CASE COALESCE(v_cliente.coluna_preco, 'preco_entrega')
                WHEN 'preco_entrega'   THEN COALESCE(v_prod.preco_entrega, 0)
                WHEN 'preco_100a199km' THEN COALESCE(v_prod.preco_100a199km, 0)
                WHEN 'preco_200a299km' THEN COALESCE(v_prod.preco_200a299km, 0)
                WHEN 'preco_300a399km' THEN COALESCE(v_prod.preco_300a399km, 0)
                WHEN 'preco_acima400km' THEN COALESCE(v_prod.preco_acima400km, 0)
                WHEN 'preco_acima500km' THEN COALESCE(v_prod.preco_acima500km, 0)
                WHEN 'preco_acima600km' THEN COALESCE(v_prod.preco_acima600km, 0)
                ELSE COALESCE(v_prod.preco_entrega, 0)
            END;
        END IF;

        v_subtotal := round(v_preco_unit * v_qtd, 2);
        v_total := v_total + v_subtotal;

        INSERT INTO public.cotacao_itens (
            cotacao_id,
            produto_id,
            codigo,
            produto,
            unidade,
            quantidade,
            preco_unitario,
            desconto_percentual,
            subtotal
        ) VALUES (
            v_cotacao_id,
            v_prod.id,
            v_prod.codigo,
            v_prod.produto,
            v_prod.unidade,
            v_qtd,
            v_preco_unit,
            0,
            v_subtotal
        );
    END LOOP;

    UPDATE public.cotacoes
    SET total_original = v_total,
        total_final = v_total
    WHERE id = v_cotacao_id;

    -- Só retorna valores numéricos se o usuário tiver permissão de visualizar preço
    IF v_papel IN ('REPRESENTANTE', 'ADMIN') OR COALESCE(v_cliente.visualiza_preco, false) = true THEN
        RETURN jsonb_build_object(
            'ok', true,
            'mensagem', 'Cotação criada com sucesso!',
            'cotacao_id', v_cotacao_id,
            'mostrar_precos', true,
            'total_final', v_total
        );
    ELSE
        RETURN jsonb_build_object(
            'ok', true,
            'mensagem', 'Cotação enviada com sucesso! Os valores serão informados pelo representante.',
            'cotacao_id', v_cotacao_id,
            'mostrar_precos', false
        );
    END IF;
END;
$$;

-- =====================================================================
-- 3. ATUALIZAR STATUS DA COTAÇÃO (Aprovar / Cancelar / Pendente)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.atualizar_status_cotacao_rpc(
    p_cotacao_id text,
    p_novo_status text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_papel text;
    v_rep_sessao uuid;
    v_status_norm text := upper(trim(coalesce(p_novo_status, '')));
    v_linhas integer := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    IF v_status_norm NOT IN ('PENDENTE', 'APROVADA', 'CANCELADA') THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Status inválido.');
    END IF;

    SELECT papel, representante_id
      INTO v_papel, v_rep_sessao
    FROM public.perfis_usuario
    WHERE user_id = v_uid
      AND ativo = true;

    IF v_papel NOT IN ('REPRESENTANTE', 'ADMIN') THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Sem permissão para alterar status de cotações.');
    END IF;

    UPDATE public.cotacoes
    SET status = v_status_norm
    WHERE id = p_cotacao_id
      AND (v_papel = 'ADMIN' OR representante_id = v_rep_sessao);

    GET DIAGNOSTICS v_linhas = ROW_COUNT;

    IF v_linhas = 0 THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Cotação não encontrada ou sem permissão de acesso.');
    END IF;

    RETURN jsonb_build_object('ok', true, 'mensagem', 'Status atualizado para ' || v_status_norm || '!');
END;
$$;

-- =====================================================================
-- 4. VALIDAR CADASTRO DE CLIENTE / PROSPECT (Representante ou Admin)
-- =====================================================================
CREATE OR REPLACE FUNCTION public.validar_cadastro_cliente_rpc(
    p_cliente_id uuid,
    p_liberar_preco boolean DEFAULT false,
    p_permite_retirada boolean DEFAULT false,
    p_distancia_km integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_papel text;
    v_rep_sessao uuid;
    v_cliente record;
    v_nova_distancia integer;
    v_nova_coluna text;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    SELECT papel, representante_id
      INTO v_papel, v_rep_sessao
    FROM public.perfis_usuario
    WHERE user_id = v_uid
      AND ativo = true;

    IF v_papel NOT IN ('REPRESENTANTE', 'ADMIN') THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Sem permissão para validar cadastros.');
    END IF;

    SELECT *
      INTO v_cliente
    FROM public.clientes
    WHERE id = p_cliente_id
      AND (v_papel = 'ADMIN' OR representante_id = v_rep_sessao);

    IF v_cliente.id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Cliente não encontrado ou sem permissão.');
    END IF;

    v_nova_distancia := COALESCE(p_distancia_km, v_cliente.distancia_km, 0);
    v_nova_coluna := CASE
        WHEN p_distancia_km IS NOT NULL THEN public.calcular_coluna_preco_por_km(p_distancia_km)
        ELSE COALESCE(v_cliente.coluna_preco, public.calcular_coluna_preco_por_km(v_nova_distancia))
    END;

    UPDATE public.clientes
    SET status_cliente = 'CLIENTE',
        validado_em = COALESCE(validado_em, now()),
        visualiza_preco = COALESCE(p_liberar_preco, false),
        permite_retirada = COALESCE(p_permite_retirada, false),
        distancia_km = v_nova_distancia,
        coluna_preco = v_nova_coluna
    WHERE id = v_cliente.id;

    -- Se o cliente já tem login no Auth, promove o perfil para CLIENTE
    IF v_cliente.auth_user_id IS NOT NULL THEN
        UPDATE public.perfis_usuario
        SET papel = 'CLIENTE',
            representante_id = v_cliente.representante_id,
            cliente_id = v_cliente.id,
            updated_at = now()
        WHERE user_id = v_cliente.auth_user_id;
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'mensagem', 'Cadastro validado com sucesso!',
        'coluna_preco', v_nova_coluna
    );
END;
$$;

-- =====================================================================
-- 5. LIBERAR / OCULTAR PREÇO E RETIRADA DO CLIENTE
-- =====================================================================
CREATE OR REPLACE FUNCTION public.atualizar_permissoes_cliente_rpc(
    p_cliente_id uuid,
    p_visualiza_preco boolean DEFAULT NULL,
    p_permite_retirada boolean DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_papel text;
    v_rep_sessao uuid;
    v_linhas integer := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    SELECT papel, representante_id
      INTO v_papel, v_rep_sessao
    FROM public.perfis_usuario
    WHERE user_id = v_uid
      AND ativo = true;

    IF v_papel NOT IN ('REPRESENTANTE', 'ADMIN') THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Sem permissão para alterar configurações do cliente.');
    END IF;

    UPDATE public.clientes
    SET visualiza_preco = COALESCE(p_visualiza_preco, visualiza_preco),
        permite_retirada = COALESCE(p_permite_retirada, permite_retirada)
    WHERE id = p_cliente_id
      AND (v_papel = 'ADMIN' OR representante_id = v_rep_sessao);

    GET DIAGNOSTICS v_linhas = ROW_COUNT;

    IF v_linhas = 0 THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Cliente não encontrado ou sem permissão.');
    END IF;

    RETURN jsonb_build_object('ok', true, 'mensagem', 'Permissões do cliente atualizadas!');
END;
$$;

-- =====================================================================
-- 6. PERMISSÕES DE EXECUÇÃO (Apenas usuários autenticados)
-- =====================================================================
REVOKE ALL ON FUNCTION public.calcular_coluna_preco_por_km(integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.criar_cotacao_rpc(uuid, uuid, text, jsonb, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.atualizar_status_cotacao_rpc(text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.validar_cadastro_cliente_rpc(uuid, boolean, boolean, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.atualizar_permissoes_cliente_rpc(uuid, boolean, boolean) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.calcular_coluna_preco_por_km(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.criar_cotacao_rpc(uuid, uuid, text, jsonb, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.atualizar_status_cotacao_rpc(text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.validar_cadastro_cliente_rpc(uuid, boolean, boolean, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.atualizar_permissoes_cliente_rpc(uuid, boolean, boolean) TO authenticated;

COMMIT;