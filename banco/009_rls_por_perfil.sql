-- =====================================================================
-- MIGRAÇÃO 009 (SEG-9): REGRAS DE ACESSO POR PERFIL (RLS)
-- Aditiva e 100% compatível com o piloto Streamlit (que usa service_role)
-- =====================================================================

BEGIN;

-- =====================================================================
-- 1. FUNÇÕES AUXILIARES DE SESSÃO (evitam recursão infinita nas políticas)
-- =====================================================================

CREATE OR REPLACE FUNCTION public.meu_papel()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT papel
    FROM public.perfis_usuario
    WHERE user_id = auth.uid()
      AND ativo = true
    LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.meu_representante_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT representante_id
    FROM public.perfis_usuario
    WHERE user_id = auth.uid()
      AND ativo = true
    LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.meu_cliente_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT cliente_id
    FROM public.perfis_usuario
    WHERE user_id = auth.uid()
      AND ativo = true
    LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.meu_papel() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.meu_representante_id() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.meu_cliente_id() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.meu_papel() TO authenticated;
GRANT EXECUTE ON FUNCTION public.meu_representante_id() TO authenticated;
GRANT EXECUTE ON FUNCTION public.meu_cliente_id() TO authenticated;

-- =====================================================================
-- 2. POLÍTICAS: PERFIS_USUARIO
-- =====================================================================
ALTER TABLE public.perfis_usuario ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "perfis_select_proprio_ou_admin" ON public.perfis_usuario;
CREATE POLICY "perfis_select_proprio_ou_admin"
ON public.perfis_usuario
FOR SELECT
TO authenticated
USING (
    user_id = auth.uid()
    OR public.meu_papel() = 'ADMIN'
);

DROP POLICY IF EXISTS "perfis_admin_all" ON public.perfis_usuario;
CREATE POLICY "perfis_admin_all"
ON public.perfis_usuario
FOR ALL
TO authenticated
USING (public.meu_papel() = 'ADMIN')
WITH CHECK (public.meu_papel() = 'ADMIN');

-- =====================================================================
-- 3. POLÍTICAS: REPRESENTANTES
-- =====================================================================
ALTER TABLE public.representantes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "representantes_select" ON public.representantes;
CREATE POLICY "representantes_select"
ON public.representantes
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR id = auth.uid()
    OR id = public.meu_representante_id()
);

DROP POLICY IF EXISTS "representantes_update_proprio_ou_admin" ON public.representantes;
CREATE POLICY "representantes_update_proprio_ou_admin"
ON public.representantes
FOR UPDATE
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR id = auth.uid()
)
WITH CHECK (
    public.meu_papel() = 'ADMIN'
    OR id = auth.uid()
);

DROP POLICY IF EXISTS "representantes_admin_insert_delete" ON public.representantes;
CREATE POLICY "representantes_admin_insert_delete"
ON public.representantes
FOR ALL
TO authenticated
USING (public.meu_papel() = 'ADMIN')
WITH CHECK (public.meu_papel() = 'ADMIN');

-- =====================================================================
-- 4. POLÍTICAS: EMPRESAS E VÍNCULOS (REPRESENTANTE_EMPRESAS)
-- =====================================================================
ALTER TABLE public.empresas ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "empresas_select" ON public.empresas;
CREATE POLICY "empresas_select"
ON public.empresas
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        ativo = true
        AND EXISTS (
            SELECT 1
            FROM public.representante_empresas re
            WHERE re.empresa_id = empresas.id
              AND re.representante_id = public.meu_representante_id()
              AND re.ativo = true
        )
    )
);

DROP POLICY IF EXISTS "empresas_admin_all" ON public.empresas;
CREATE POLICY "empresas_admin_all"
ON public.empresas
FOR ALL
TO authenticated
USING (public.meu_papel() = 'ADMIN')
WITH CHECK (public.meu_papel() = 'ADMIN');

ALTER TABLE public.representante_empresas ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "rep_empresas_select" ON public.representante_empresas;
CREATE POLICY "rep_empresas_select"
ON public.representante_empresas
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR representante_id = public.meu_representante_id()
);

DROP POLICY IF EXISTS "rep_empresas_admin_all" ON public.representante_empresas;
CREATE POLICY "rep_empresas_admin_all"
ON public.representante_empresas
FOR ALL
TO authenticated
USING (public.meu_papel() = 'ADMIN')
WITH CHECK (public.meu_papel() = 'ADMIN');

-- =====================================================================
-- 5. POLÍTICAS: TABELAS_PRECO
-- =====================================================================
ALTER TABLE public.tabelas_preco ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "tabelas_preco_select" ON public.tabelas_preco;
CREATE POLICY "tabelas_preco_select"
ON public.tabelas_preco
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR EXISTS (
        SELECT 1
        FROM public.representante_empresas re
        WHERE re.empresa_id = tabelas_preco.empresa_id
          AND re.representante_id = public.meu_representante_id()
          AND re.ativo = true
    )
);

DROP POLICY IF EXISTS "tabelas_preco_rep_ou_admin_write" ON public.tabelas_preco;
CREATE POLICY "tabelas_preco_rep_ou_admin_write"
ON public.tabelas_preco
FOR ALL
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND EXISTS (
            SELECT 1
            FROM public.representante_empresas re
            WHERE re.empresa_id = tabelas_preco.empresa_id
              AND re.representante_id = public.meu_representante_id()
              AND re.ativo = true
        )
    )
)
WITH CHECK (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND EXISTS (
            SELECT 1
            FROM public.representante_empresas re
            WHERE re.empresa_id = tabelas_preco.empresa_id
              AND re.representante_id = public.meu_representante_id()
              AND re.ativo = true
        )
    )
);

-- =====================================================================
-- 6. POLÍTICAS: PRODUTOS
-- Cliente só consulta preços diretamente se visualiza_preco = true
-- =====================================================================
ALTER TABLE public.produtos ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "produtos_select" ON public.produtos;
CREATE POLICY "produtos_select"
ON public.produtos
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
    OR (
        public.meu_papel() = 'CLIENTE'
        AND ativo = true
        AND representante_id = public.meu_representante_id()
        AND EXISTS (
            SELECT 1
            FROM public.clientes c
            WHERE c.id = public.meu_cliente_id()
              AND c.visualiza_preco = true
        )
    )
);

DROP POLICY IF EXISTS "produtos_rep_ou_admin_write" ON public.produtos;
CREATE POLICY "produtos_rep_ou_admin_write"
ON public.produtos
FOR ALL
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
)
WITH CHECK (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
);

-- =====================================================================
-- 7. POLÍTICAS: CLIENTES
-- =====================================================================
ALTER TABLE public.clientes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "clientes_select" ON public.clientes;
CREATE POLICY "clientes_select"
ON public.clientes
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
    OR auth_user_id = auth.uid()
);

DROP POLICY IF EXISTS "clientes_rep_ou_admin_write" ON public.clientes;
CREATE POLICY "clientes_rep_ou_admin_write"
ON public.clientes
FOR ALL
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
)
WITH CHECK (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
);

-- =====================================================================
-- 8. POLÍTICAS: COTACOES E COTACAO_ITENS
-- =====================================================================
ALTER TABLE public.cotacoes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "cotacoes_select" ON public.cotacoes;
CREATE POLICY "cotacoes_select"
ON public.cotacoes
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
    OR (
        public.meu_papel() = 'CLIENTE'
        AND cliente_id = public.meu_cliente_id()
    )
);

DROP POLICY IF EXISTS "cotacoes_rep_ou_admin_write" ON public.cotacoes;
CREATE POLICY "cotacoes_rep_ou_admin_write"
ON public.cotacoes
FOR ALL
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
)
WITH CHECK (
    public.meu_papel() = 'ADMIN'
    OR (
        public.meu_papel() = 'REPRESENTANTE'
        AND representante_id = public.meu_representante_id()
    )
);

ALTER TABLE public.cotacao_itens ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "cotacao_itens_select" ON public.cotacao_itens;
CREATE POLICY "cotacao_itens_select"
ON public.cotacao_itens
FOR SELECT
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR EXISTS (
        SELECT 1
        FROM public.cotacoes cot
        WHERE cot.id = cotacao_itens.cotacao_id
          AND (
              (public.meu_papel() = 'REPRESENTANTE' AND cot.representante_id = public.meu_representante_id())
              OR (public.meu_papel() = 'CLIENTE' AND cot.cliente_id = public.meu_cliente_id())
          )
    )
);

DROP POLICY IF EXISTS "cotacao_itens_rep_ou_admin_write" ON public.cotacao_itens;
CREATE POLICY "cotacao_itens_rep_ou_admin_write"
ON public.cotacao_itens
FOR ALL
TO authenticated
USING (
    public.meu_papel() = 'ADMIN'
    OR EXISTS (
        SELECT 1
        FROM public.cotacoes cot
        WHERE cot.id = cotacao_itens.cotacao_id
          AND public.meu_papel() = 'REPRESENTANTE'
          AND cot.representante_id = public.meu_representante_id()
    )
)
WITH CHECK (
    public.meu_papel() = 'ADMIN'
    OR EXISTS (
        SELECT 1
        FROM public.cotacoes cot
        WHERE cot.id = cotacao_itens.cotacao_id
          AND public.meu_papel() = 'REPRESENTANTE'
          AND cot.representante_id = public.meu_representante_id()
    )
);

-- =====================================================================
-- 9. TENTATIVAS_LOGIN: permanece bloqueada (sem políticas)
-- =====================================================================
ALTER TABLE public.tentativas_login ENABLE ROW LEVEL SECURITY;

COMMIT;