-- Perfis de acesso: admin (tudo) e operacional (clientes, pedidos, ordens e
-- contas a receber de clientes, sem despesas, salários nem comissões North Sails).
-- Quem não tem perfil não acessa nada.
BEGIN;

CREATE TABLE IF NOT EXISTS public.perfis_acesso (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  perfil  text NOT NULL CHECK (perfil IN ('admin', 'operacional'))
);
ALTER TABLE public.perfis_acesso ENABLE ROW LEVEL SECURITY;  -- sem políticas: só o servidor lê e grava
REVOKE ALL ON public.perfis_acesso FROM anon, authenticated;
GRANT ALL ON public.perfis_acesso TO service_role;

-- Usuários que já existem: o e-mail abaixo vira operacional; os demais, admin.
DO $$
DECLARE v_email text := lower('__EMAIL_DO_JOAO__');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM auth.users WHERE lower(email) = v_email) THEN
    RAISE EXCEPTION 'Usuário % não encontrado: nada foi alterado', v_email;
  END IF;
  INSERT INTO public.perfis_acesso (user_id, perfil)
  SELECT id, CASE WHEN lower(email) = v_email THEN 'operacional' ELSE 'admin' END FROM auth.users
  ON CONFLICT (user_id) DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION public.meu_perfil() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT perfil FROM public.perfis_acesso WHERE user_id = auth.uid()
$$;

-- Remove TODAS as políticas antigas (inclusive a allow_all, que liberava sem login).
DO $$
DECLARE p record;
BEGIN
  FOR p IN SELECT policyname FROM pg_policies WHERE schemaname = 'public' AND tablename = 'kv_store' LOOP
    EXECUTE format('DROP POLICY %I ON public.kv_store', p.policyname);
  END LOOP;
END $$;
ALTER TABLE public.kv_store ENABLE ROW LEVEL SECURITY;

CREATE POLICY admin_tudo ON public.kv_store FOR ALL TO authenticated
  USING ((SELECT public.meu_perfil()) = 'admin')
  WITH CHECK ((SELECT public.meu_perfil()) = 'admin');

CREATE POLICY operacional_leitura ON public.kv_store FOR SELECT TO authenticated
  USING ((SELECT public.meu_perfil()) = 'operacional' AND key IN
    ('ts_clientes','ts_pedidos','ts_ordens','ts_categorias','ts_empresa','ts_template_pedido','ts_produtos'));
CREATE POLICY operacional_insere ON public.kv_store FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.meu_perfil()) = 'operacional' AND key IN ('ts_clientes','ts_pedidos','ts_ordens'));
CREATE POLICY operacional_altera ON public.kv_store FOR UPDATE TO authenticated
  USING ((SELECT public.meu_perfil()) = 'operacional' AND key IN ('ts_clientes','ts_pedidos','ts_ordens'))
  WITH CHECK ((SELECT public.meu_perfil()) = 'operacional' AND key IN ('ts_clientes','ts_pedidos','ts_ordens'));

-- ── Contas a receber: o operacional só passa por estas funções ──────────────
CREATE OR REPLACE FUNCTION public.conta_eh_comissao(c jsonb) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT (c->>'importId') IS NOT NULL OR (c->>'northSailsRef') IS NOT NULL
$$;

CREATE OR REPLACE FUNCTION public.ler_contas_receber() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF coalesce(public.meu_perfil(), '') NOT IN ('admin','operacional') THEN RAISE EXCEPTION 'Sem acesso'; END IF;
  RETURN coalesce((
    SELECT jsonb_agg(c ORDER BY n) FROM public.kv_store k, jsonb_array_elements(k.value) WITH ORDINALITY AS t(c, n)
    WHERE k.key = 'ts_contasReceber' AND NOT public.conta_eh_comissao(c)), '[]'::jsonb);
END $$;

-- Trava a linha e devolve a lista completa (uso interno).
CREATE OR REPLACE FUNCTION public.travar_lista(p_key text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v jsonb;
BEGIN
  INSERT INTO public.kv_store (key, value) VALUES (p_key, '[]') ON CONFLICT (key) DO NOTHING;
  SELECT value INTO v FROM public.kv_store WHERE key = p_key FOR UPDATE;
  IF jsonb_typeof(v) <> 'array' THEN RAISE EXCEPTION 'Dados inválidos em %', p_key; END IF;
  RETURN v;
END $$;

-- Recebe só o que mudou, para não sobrescrever alterações de outros usuários.
-- Status, baixa e lançamentos nunca vêm do navegador.
CREATE OR REPLACE FUNCTION public.gravar_contas_receber(p_salvar jsonb, p_remover text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_lista jsonb; v_nova jsonb; v_atual jsonb; v_final jsonb; v_store text;
BEGIN
  IF coalesce(public.meu_perfil(), '') NOT IN ('admin','operacional') THEN RAISE EXCEPTION 'Sem acesso'; END IF;
  v_lista := public.travar_lista('ts_contasReceber');

  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lista) c WHERE c->>'id' = ANY(p_remover)
             AND (public.conta_eh_comissao(c) OR c->>'status' = 'confirmado')) THEN
    RAISE EXCEPTION 'Conta já recebida não pode ser excluída. Estorne antes.';
  END IF;
  SELECT coalesce(jsonb_agg(c ORDER BY n), '[]') INTO v_lista
    FROM jsonb_array_elements(v_lista) WITH ORDINALITY t(c, n) WHERE NOT (c->>'id' = ANY(p_remover));

  FOR v_nova IN SELECT * FROM jsonb_array_elements(p_salvar) LOOP
    IF coalesce(v_nova->>'id', '') = '' THEN RAISE EXCEPTION 'Conta sem identificador'; END IF;
    SELECT c INTO v_atual FROM jsonb_array_elements(v_lista) c WHERE c->>'id' = v_nova->>'id';
    v_nova := v_nova - 'importId' - 'northSailsRef';

    IF v_atual IS NULL THEN
      v_lista := v_lista || jsonb_build_array(v_nova ||
        '{"status":"aberto","lancIds":[],"formaPagamento":null,"baixaCruzadaId":null}'::jsonb);
      CONTINUE;
    END IF;
    IF public.conta_eh_comissao(v_atual) THEN RAISE EXCEPTION 'Sem acesso a esta conta'; END IF;

    IF v_atual->>'status' = 'confirmado' THEN
      -- Conta recebida: só a categoria muda, e acompanha os lançamentos da baixa.
      v_final := v_atual || jsonb_build_object('categoriaId', v_nova->'categoriaId');
      IF v_final->'categoriaId' IS DISTINCT FROM v_atual->'categoriaId' THEN
        FOREACH v_store IN ARRAY ARRAY['ts_caixinha','ts_financeiro','ts_offBook'] LOOP
          PERFORM public.travar_lista(v_store);
          UPDATE public.kv_store k SET value = (
            SELECT jsonb_agg(CASE WHEN l->>'contaId' = v_atual->>'id' AND v_atual->'lancIds' ? (l->>'id')
                                   AND l->'categoriaId' = v_atual->'categoriaId'
                             THEN l || jsonb_build_object('categoriaId', v_final->'categoriaId') ELSE l END ORDER BY n)
            FROM jsonb_array_elements(k.value) WITH ORDINALITY t(l, n))
          WHERE k.key = v_store AND EXISTS (
            SELECT 1 FROM jsonb_array_elements(k.value) l
            WHERE l->>'contaId' = v_atual->>'id' AND v_atual->'lancIds' ? (l->>'id'));
        END LOOP;
      END IF;
    ELSE
      v_final := v_nova || jsonb_build_object('status', v_atual->'status', 'lancIds', v_atual->'lancIds',
        'formaPagamento', v_atual->'formaPagamento', 'baixaCruzadaId', v_atual->'baixaCruzadaId');
    END IF;
    SELECT jsonb_agg(CASE WHEN c->>'id' = v_final->>'id' THEN v_final ELSE c END ORDER BY n) INTO v_lista
      FROM jsonb_array_elements(v_lista) WITH ORDINALITY t(c, n);
  END LOOP;

  UPDATE public.kv_store SET value = v_lista WHERE key = 'ts_contasReceber';
  RETURN public.ler_contas_receber();
END $$;

CREATE OR REPLACE FUNCTION public.baixar_recebimento(
  p_conta text, p_forma text, p_data date, p_categoria text, p_descricao text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_lista jsonb; v_conta jsonb; v_store text; v_lanc text := gen_random_uuid()::text;
BEGIN
  IF coalesce(public.meu_perfil(), '') NOT IN ('admin','operacional') THEN RAISE EXCEPTION 'Sem acesso'; END IF;
  v_store := CASE p_forma WHEN 'pix' THEN 'ts_financeiro' WHEN 'dinheiro' THEN 'ts_caixinha' END;
  IF v_store IS NULL THEN RAISE EXCEPTION 'Forma de recebimento não permitida'; END IF;
  IF p_data IS NULL THEN RAISE EXCEPTION 'Informe a data do recebimento'; END IF;

  v_lista := public.travar_lista('ts_contasReceber');
  SELECT c INTO v_conta FROM jsonb_array_elements(v_lista) c WHERE c->>'id' = p_conta;
  IF v_conta IS NULL OR public.conta_eh_comissao(v_conta) THEN RAISE EXCEPTION 'Conta não encontrada'; END IF;
  IF v_conta->>'status' IS DISTINCT FROM 'aberto' THEN RAISE EXCEPTION 'Esta conta já foi baixada'; END IF;

  PERFORM public.travar_lista(v_store);
  UPDATE public.kv_store SET value = value || jsonb_build_array(jsonb_build_object(
    'id', v_lanc, 'descricao', p_descricao, 'categoriaId', p_categoria, 'parteId', null, 'valor', v_conta->'valor',
    'tipo', 'receita', 'data', p_data::text, 'baixaCruzadaId', null, 'contaId', p_conta)) WHERE key = v_store;
  UPDATE public.kv_store SET value = (
    SELECT jsonb_agg(CASE WHEN c->>'id' = p_conta THEN c || jsonb_build_object(
      'status', 'confirmado', 'formaPagamento', p_forma, 'lancIds', jsonb_build_array(v_lanc)) ELSE c END ORDER BY n)
    FROM jsonb_array_elements(v_lista) WITH ORDINALITY t(c, n)) WHERE key = 'ts_contasReceber';
  RETURN public.ler_contas_receber();
END $$;

CREATE OR REPLACE FUNCTION public.estornar_recebimento(p_conta text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_lista jsonb; v_conta jsonb; v_store text; v_fin jsonb; v_qtd int;
BEGIN
  IF coalesce(public.meu_perfil(), '') NOT IN ('admin','operacional') THEN RAISE EXCEPTION 'Sem acesso'; END IF;
  v_lista := public.travar_lista('ts_contasReceber');
  SELECT c INTO v_conta FROM jsonb_array_elements(v_lista) c WHERE c->>'id' = p_conta;
  IF v_conta IS NULL OR public.conta_eh_comissao(v_conta) THEN RAISE EXCEPTION 'Conta não encontrada'; END IF;
  IF v_conta->>'status' IS DISTINCT FROM 'confirmado' THEN RAISE EXCEPTION 'Esta conta não está baixada'; END IF;
  v_store := CASE v_conta->>'formaPagamento' WHEN 'pix' THEN 'ts_financeiro' WHEN 'dinheiro' THEN 'ts_caixinha' END;
  IF v_store IS NULL THEN RAISE EXCEPTION 'Pagamento cruzado só pode ser estornado por um administrador'; END IF;

  v_fin := public.travar_lista(v_store);
  SELECT count(*) INTO v_qtd FROM jsonb_array_elements(v_fin) l
    WHERE l->>'contaId' = p_conta AND v_conta->'lancIds' ? (l->>'id');
  IF v_qtd = 0 OR v_qtd <> jsonb_array_length(v_conta->'lancIds') THEN
    RAISE EXCEPTION 'Lançamento da baixa não encontrado. Peça o estorno a um administrador.';
  END IF;
  UPDATE public.kv_store SET value = coalesce((
    SELECT jsonb_agg(l ORDER BY n) FROM jsonb_array_elements(v_fin) WITH ORDINALITY t(l, n)
    WHERE NOT (l->>'contaId' = p_conta AND v_conta->'lancIds' ? (l->>'id'))), '[]') WHERE key = v_store;
  UPDATE public.kv_store SET value = (
    SELECT jsonb_agg(CASE WHEN c->>'id' = p_conta THEN c ||
      '{"status":"aberto","formaPagamento":null,"lancIds":[]}'::jsonb ELSE c END ORDER BY n)
    FROM jsonb_array_elements(v_lista) WITH ORDINALITY t(c, n)) WHERE key = 'ts_contasReceber';
  RETURN public.ler_contas_receber();
END $$;

REVOKE EXECUTE ON FUNCTION public.travar_lista(text), public.conta_eh_comissao(jsonb), public.meu_perfil(),
  public.ler_contas_receber(), public.gravar_contas_receber(jsonb, text[]),
  public.baixar_recebimento(text, text, date, text, text), public.estornar_recebimento(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.meu_perfil(), public.ler_contas_receber(), public.gravar_contas_receber(jsonb, text[]),
  public.baixar_recebimento(text, text, date, text, text), public.estornar_recebimento(text) TO authenticated;

COMMIT;
