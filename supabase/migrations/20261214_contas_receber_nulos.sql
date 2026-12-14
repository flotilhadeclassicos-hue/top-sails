-- Valores nulos na lista de remoção não podem apagar contas.
BEGIN;

CREATE OR REPLACE FUNCTION public.gravar_contas_receber(p_salvar jsonb, p_remover text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_lista jsonb; v_nova jsonb; v_atual jsonb; v_final jsonb; v_store text;
BEGIN
  IF coalesce(public.meu_perfil(), '') NOT IN ('admin','operacional') THEN RAISE EXCEPTION 'Sem acesso'; END IF;
  p_remover := array_remove(coalesce(p_remover, '{}'), NULL);
  p_salvar  := coalesce(p_salvar, '[]');
  v_lista := public.travar_lista('ts_contasReceber');

  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lista) c WHERE c->>'id' = ANY(p_remover)
             AND (public.conta_eh_comissao(c) OR c->>'status' = 'confirmado')) THEN
    RAISE EXCEPTION 'Conta já recebida não pode ser excluída. Estorne antes.';
  END IF;
  SELECT coalesce(jsonb_agg(c ORDER BY n), '[]') INTO v_lista
    FROM jsonb_array_elements(v_lista) WITH ORDINALITY t(c, n) WHERE (c->>'id' = ANY(p_remover)) IS NOT TRUE;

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
    WHERE (l->>'contaId' = p_conta AND v_conta->'lancIds' ? (l->>'id')) IS NOT TRUE), '[]') WHERE key = v_store;
  UPDATE public.kv_store SET value = (
    SELECT jsonb_agg(CASE WHEN c->>'id' = p_conta THEN c ||
      '{"status":"aberto","formaPagamento":null,"lancIds":[]}'::jsonb ELSE c END ORDER BY n)
    FROM jsonb_array_elements(v_lista) WITH ORDINALITY t(c, n)) WHERE key = 'ts_contasReceber';
  RETURN public.ler_contas_receber();
END $$;

COMMIT;
