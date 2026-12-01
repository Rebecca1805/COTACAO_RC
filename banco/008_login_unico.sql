-- =====================================================================
-- MIGRAÇÃO 008 (SEG-8): LOGIN ÚNICO COM SUPABASE AUTH
-- Aditiva e 100% compatível com o piloto Streamlit
-- =====================================================================

-- 1. Adiciona apenas auth_user_id na tabela clientes (email já existe desde o 000)
ALTER TABLE public.clientes
    ADD COLUMN IF NOT EXISTS auth_user_id uuid UNIQUE REFERENCES auth.users(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_clientes_auth_user_id ON public.clientes(auth_user_id);

-- 2. Tabela central de perfis ligada ao Supabase Auth
CREATE TABLE IF NOT EXISTS public.perfis_usuario (
    user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    papel text NOT NULL CHECK (papel IN ('ADMIN', 'REPRESENTANTE', 'CLIENTE', 'PROSPECT')),
    representante_id uuid REFERENCES public.representantes(id) ON DELETE SET NULL,
    cliente_id uuid REFERENCES public.clientes(id) ON DELETE SET NULL,
    ativo boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- Mantém o padrão SEG-0 (RLS ligado desde a criação)
ALTER TABLE public.perfis_usuario ENABLE ROW LEVEL SECURITY;

-- 3. Backfill: migra representantes já existentes no Auth para perfis_usuario
INSERT INTO public.perfis_usuario (user_id, papel, representante_id, ativo)
SELECT r.id, 'REPRESENTANTE', r.id, true
FROM public.representantes r
INNER JOIN auth.users u ON u.id = r.id
ON CONFLICT (user_id) DO UPDATE
SET papel = 'REPRESENTANTE',
    representante_id = EXCLUDED.representante_id,
    updated_at = now();

-- 4. Gatilho automático quando um novo usuário é criado no Supabase Auth
-- Nunca lê papel de raw_user_meta_data: o papel padrão é definido exclusivamente no SQL
CREATE OR REPLACE FUNCTION public.handle_novo_usuario_auth()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_papel text;
    v_rep_id uuid;
    v_cli_id uuid;
    v_status_cli text;
BEGIN
    -- Caso 1: Já existe na tabela representantes (criado pela administradora)
    SELECT id INTO v_rep_id
    FROM public.representantes
    WHERE id = NEW.id;

    IF v_rep_id IS NOT NULL THEN
        INSERT INTO public.perfis_usuario (user_id, papel, representante_id, ativo)
        VALUES (NEW.id, 'REPRESENTANTE', v_rep_id, true)
        ON CONFLICT (user_id) DO NOTHING;
        RETURN NEW;
    END IF;

    -- Caso 2: Já está vinculado na tabela clientes
    SELECT id, representante_id, status_cliente
      INTO v_cli_id, v_rep_id, v_status_cli
    FROM public.clientes
    WHERE auth_user_id = NEW.id
    LIMIT 1;

    IF v_cli_id IS NOT NULL THEN
        v_papel := CASE WHEN v_status_cli = 'CLIENTE' THEN 'CLIENTE' ELSE 'PROSPECT' END;
        INSERT INTO public.perfis_usuario (user_id, papel, representante_id, cliente_id, ativo)
        VALUES (NEW.id, v_papel, v_rep_id, v_cli_id, true)
        ON CONFLICT (user_id) DO NOTHING;
        RETURN NEW;
    END IF;

    -- Caso 3: Autocadastro novo pelo React (nasce sempre como PROSPECT até validação)
    INSERT INTO public.perfis_usuario (user_id, papel, ativo)
    VALUES (NEW.id, 'PROSPECT', true)
    ON CONFLICT (user_id) DO NOTHING;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
    AFTER INSERT ON auth.users
    FOR EACH ROW
    EXECUTE FUNCTION public.handle_novo_usuario_auth();

-- 5. Função segura para o cliente logado vincular seu CNPJ ao cadastro validado
CREATE OR REPLACE FUNCTION public.vincular_cliente_auth(p_cnpj text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_email text;
    v_email_confirmado timestamptz;
    v_cnpj_limpo text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
    v_cliente record;
    v_linhas_afetadas integer := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Usuário não autenticado.');
    END IF;

    SELECT email, email_confirmed_at
      INTO v_email, v_email_confirmado
    FROM auth.users
    WHERE id = v_uid;

    IF v_email_confirmado IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Confirme seu e-mail antes de vincular o cadastro.');
    END IF;

    IF length(v_cnpj_limpo) <> 14 THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Informe um CNPJ válido com 14 dígitos.');
    END IF;

    SELECT id, representante_id, status_cliente, auth_user_id, email
      INTO v_cliente
    FROM public.clientes
    WHERE regexp_replace(coalesce(cnpj, ''), '\D', '', 'g') = v_cnpj_limpo
    LIMIT 1;

    -- Mensagem neutra (decisão O6: não revela existência nem dono do CNPJ)
    IF v_cliente.id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Não foi possível concluir o vínculo. Fale com seu representante.');
    END IF;

    -- Se o representante já cadastrou um e-mail para o cliente, exige que seja o mesmo do login
    IF v_cliente.email IS NOT NULL
       AND trim(v_cliente.email) <> ''
       AND lower(trim(v_cliente.email)) <> lower(trim(coalesce(v_email, ''))) THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'O e-mail informado não confere com o cadastro. Fale com seu representante.');
    END IF;

    -- Bloqueia se já houver outro usuário Auth vinculado (proteção SEG-1)
    IF v_cliente.auth_user_id IS NOT NULL AND v_cliente.auth_user_id <> v_uid THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Este cadastro já está vinculado a outro acesso. Fale com seu representante.');
    END IF;

    -- Bloqueia promoção para CLIENTE se o representante ainda não validou
    IF v_cliente.status_cliente <> 'CLIENTE' THEN
        RETURN jsonb_build_object('ok', false, 'mensagem', 'Seu cadastro ainda aguarda validação do representante.');
    END IF;

    -- Realiza o vínculo com trava atômica (auth_user_id IS NULL) contra cliques simultâneos
    IF v_cliente.auth_user_id IS NULL THEN
        UPDATE public.clientes
        SET auth_user_id = v_uid,
            email = COALESCE(NULLIF(trim(email), ''), v_email)
        WHERE id = v_cliente.id
          AND auth_user_id IS NULL;

        GET DIAGNOSTICS v_linhas_afetadas = ROW_COUNT;

        IF v_linhas_afetadas = 0 THEN
            RETURN jsonb_build_object('ok', false, 'mensagem', 'Este cadastro já foi vinculado. Fale com seu representante.');
        END IF;
    END IF;

    INSERT INTO public.perfis_usuario (user_id, papel, representante_id, cliente_id, ativo)
    VALUES (v_uid, 'CLIENTE', v_cliente.representante_id, v_cliente.id, true)
    ON CONFLICT (user_id) DO UPDATE
    SET papel = 'CLIENTE',
        representante_id = EXCLUDED.representante_id,
        cliente_id = EXCLUDED.cliente_id,
        updated_at = now();

    RETURN jsonb_build_object('ok', true, 'mensagem', 'Cadastro vinculado com sucesso!');
END;
$$;

REVOKE ALL ON FUNCTION public.vincular_cliente_auth(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.vincular_cliente_auth(text) FROM anon;
GRANT EXECUTE ON FUNCTION public.vincular_cliente_auth(text) TO authenticated;