import { useState, useEffect, useCallback } from 'react'
import { supabase } from '../lib/supabaseClient'

const cache     = {}
const listeners = {}

// Perfil do usuário logado: 'admin' | 'operacional' | null (sem acesso) | undefined (não carregado)
let perfil
export const getPerfil = () => perfil
export const isOperacional = () => perfil === 'operacional'

// ── Canais Realtime: singleton por key (shared entre componentes) ──────────
const channels = {}  // key -> { channel, refs, defaultValue }

function acquireChannel(key, defaultValue) {
  if (channels[key]) {
    channels[key].refs++
    return
  }
  const channel = supabase
    .channel(`kv:${key}`)
    .on(
      'postgres_changes',
      { event: '*', schema: 'public', table: 'kv_store', filter: `key=eq.${key}` },
      async (payload) => {
        if (payload.eventType === 'DELETE') {
          cache[key] = defaultValue
          notify(key)
          return
        }
        let v = payload.new?.value
        if (v === undefined) {
          // Realtime pode omitir/truncar o value em linhas grandes — busca do banco
          const { data } = await supabase.from('kv_store').select('value').eq('key', key).single()
          v = data?.value ?? cache[key] ?? defaultValue
        }
        cache[key] = v
        notify(key)
      }
    )
    .subscribe()
  channels[key] = { channel, refs: 1 }
}

function releaseChannel(key) {
  if (!channels[key]) return
  channels[key].refs--
  if (channels[key].refs <= 0) {
    supabase.removeChannel(channels[key].channel)
    delete channels[key]
  }
}

// ──────────────────────────────────────────────────────────────────────────

function notify(key) {
  if (listeners[key]) listeners[key].forEach(fn => fn(cache[key]))
}

async function loadAll() {
  try {
    const { data: p, error: erroPerfil } = await supabase.rpc('meu_perfil')
    if (erroPerfil) { console.error('meu_perfil error:', erroPerfil.message); return }
    perfil = p ?? null
    if (!perfil) return
    const { data, error } = await supabase.from('kv_store').select('*')
    if (error) { console.error('kv_store loadAll error:', error.message); return }
    if (data) data.forEach(row => { cache[row.key] = row.value })
    if (isOperacional()) await recarregarContas()
  } catch (e) {
    console.error('kv_store loadAll exception:', e)
  }
}

// ── Contas a receber do perfil operacional ─────────────────────────────────
// Ele não lê nem grava a chave inteira: o banco devolve só as contas de clientes
// e recebe só o que mudou.
const CONTAS = 'ts_contasReceber'
let gravacoesContas = 0

async function rpcContas(fn, args) {
  const { data, error } = await supabase.rpc(fn, args)
  if (error) throw new Error(error.message)
  return data || []
}

export async function recarregarContas() {
  const lista = await rpcContas('ler_contas_receber')
  if (gravacoesContas === 0) { cache[CONTAS] = lista; notify(CONTAS) }
}

async function gravarContas(value) {
  const prev   = cache[CONTAS] || []
  const antes  = new Map(prev.map(c => [c.id, JSON.stringify(c)]))
  const ids    = new Set(value.map(c => c.id))
  const salvar  = value.filter(c => antes.get(c.id) !== JSON.stringify(c))
  const remover = prev.filter(c => !ids.has(c.id)).map(c => c.id)
  if (!salvar.length && !remover.length) return
  cache[CONTAS] = value
  notify(CONTAS)
  gravacoesContas++
  let erro
  try {
    await rpcContas('gravar_contas_receber', { p_salvar: salvar, p_remover: remover })
  } catch (e) { erro = e } finally { gravacoesContas-- }
  await recarregarContas().catch(e => console.error('recarregarContas:', e.message))
  if (erro) { console.error('gravar_contas_receber:', erro.message); throw erro }
}

export async function baixarRecebimento({ contaId, forma, data, categoriaId, descricao }) {
  cache[CONTAS] = await rpcContas('baixar_recebimento', {
    p_conta: contaId, p_forma: forma, p_data: data, p_categoria: categoriaId, p_descricao: descricao,
  })
  notify(CONTAS)
}

export async function estornarRecebimento(contaId) {
  cache[CONTAS] = await rpcContas('estornar_recebimento', { p_conta: contaId })
  notify(CONTAS)
}

async function dbWrite(key, value) {
  if (key === CONTAS && isOperacional()) return gravarContas(value)
  const prev = cache[key]
  cache[key] = value
  notify(key)
  const { error } = await supabase.from('kv_store').upsert(
    { key, value, updated_at: new Date().toISOString() },
    { onConflict: 'key' }
  )
  if (error) {
    // Reverte o cache otimista e propaga o erro para o chamador tratar
    cache[key] = prev
    notify(key)
    console.error(`kv_store upsert error [${key}]:`, error.message)
    throw new Error(error.message)
  }
}

let loaded = false
let loadPromise = null
function ensureLoaded() {
  if (loaded) return Promise.resolve()
  if (!loadPromise) loadPromise = loadAll().then(() => { loaded = true })
  return loadPromise
}

export function useLocalState(key, defaultValue) {
  const [state, setState] = useState(() => cache[key] ?? defaultValue)

  useEffect(() => {
    // Carrega dados e registra listener React
    ensureLoaded().then(() => setState(cache[key] ?? defaultValue))
    if (!listeners[key]) listeners[key] = new Set()
    listeners[key].add(setState)

    // Subscrição Realtime singleton: só cria canal se ainda não existe para esta key
    acquireChannel(key, defaultValue)

    return () => {
      listeners[key].delete(setState)
      releaseChannel(key)
    }
  }, [key])

  const set = useCallback((value) => {
    setState(prev => {
      const next = typeof value === 'function' ? value(prev) : value
      // erro já é logado e o cache revertido dentro de dbWrite
      dbWrite(key, next).catch(() => {})
      return next
    })
  }, [key])

  return [state, set]
}

// Síncrono — lê do cache (funciona após loadAll)
export function readLocal(key, defaultValue = []) {
  const v = cache[key]
  return v !== undefined ? v : defaultValue
}

export async function writeLocal(key, value) {
  return dbWrite(key, value)
}

export function preloadAll() {
  return ensureLoaded()
}

// Só no logout: durante um reload o perfil precisa continuar valendo
export function limparPerfil() { perfil = undefined }

export function clearCache() {
  Object.keys(cache).forEach(k => delete cache[k])
  loaded = false
  loadPromise = null
}

export async function reloadAll() {
  clearCache()
  await ensureLoaded()
  Object.keys(listeners).forEach(key => {
    if (listeners[key]) listeners[key].forEach(fn => fn(cache[key]))
  })
}
