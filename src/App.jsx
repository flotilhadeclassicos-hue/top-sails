import { useState, useEffect } from 'react'
import Login from './components/Login'
import Layout from './components/layout/Layout'
import Dashboard from './pages/Dashboard'
import Cadastros from './pages/Cadastros'
import Ordens from './pages/Ordens'
import Pedidos from './pages/Pedidos'
import Financeiro from './pages/financeiro/Financeiro'
import GestaoFinanceira from './pages/GestaoFinanceira'
import GestaoContas from './pages/GestaoContas'
import VendasNorthSails from './pages/VendasNorthSails'
import Relatorios from './pages/Relatorios'
import Backup from './pages/Backup'
import { writeLocal, readLocal, reloadAll, clearCache, preloadAll, getPerfil, isOperacional, recarregarContas, limparPerfil } from './hooks/useLocalState'
import { supabase } from './lib/supabaseClient'
import { uuid } from './utils/helpers'
import { PAGINAS_OPERACIONAL } from './lib/paginas'

async function initDefaults() {
  try {
    await preloadAll() // garante que o cache está carregado antes de ler
    if (getPerfil() !== 'admin') return
    const cats = readLocal('ts_categorias', [])
    if (cats.length === 0) {
      await writeLocal('ts_categorias', [
        { id: uuid(), nome: 'Manutenção',        tipo: 'ambos'   },
        { id: uuid(), nome: 'Reparo',            tipo: 'receita' },
        { id: uuid(), nome: 'Vistoria',          tipo: 'receita' },
        { id: uuid(), nome: 'Material',          tipo: 'despesa' },
        { id: uuid(), nome: 'Serviço Terceiro',  tipo: 'despesa' },
        { id: uuid(), nome: 'Acerto de Contas',  tipo: 'ambos'   },
        { id: uuid(), nome: 'Parte Relacionada', tipo: 'ambos'   },
      ])
    }
  } catch (e) {
    console.error('initDefaults falhou:', e)
  }
}

export default function App() {
  const [user, setUser]       = useState(null)
  const [loading, setLoading] = useState(true)
  const [page, setPage]       = useState('dashboard')
  const [perfil, setPerfil]   = useState() // undefined = carregando | 'erro' | null = sem acesso

  useEffect(() => {
    let sub

    async function init() {
      try {
        const { data: { session } } = await supabase.auth.getSession()
        setUser(session?.user ?? null)
      } catch (e) {
        console.error('Supabase getSession error:', e)
      } finally {
        setLoading(false)
      }

      try {
        const { data: { subscription } } = supabase.auth.onAuthStateChange(async (event, session) => {
          if (event === 'SIGNED_IN')  { setUser(session.user); reloadAll().then(() => setPerfil(getPerfil() === undefined ? 'erro' : getPerfil())).catch(console.error) }
          if (event === 'SIGNED_OUT') { setUser(null); setPerfil(undefined); limparPerfil(); clearCache(); setPage('dashboard') }
        })
        sub = subscription
      } catch (e) {
        console.error('Supabase onAuthStateChange error:', e)
      }
    }

    init()
    return () => sub?.unsubscribe()
  }, [])

  useEffect(() => {
    if (!user) return
    initDefaults().then(() => setPerfil(getPerfil() === undefined ? 'erro' : getPerfil()))
  }, [user])

  // O operacional não recebe Contas a Receber em tempo real: atualiza ao trocar de tela
  useEffect(() => {
    if (perfil === 'operacional') recarregarContas().catch(console.error)
  }, [page, perfil])

  const logout = () => supabase.auth.signOut()

  if (loading || (user && perfil === undefined)) {
    return (
      <div style={{ display:'flex', alignItems:'center', justifyContent:'center', minHeight:'100vh', background:'#F4F6F8', flexDirection:'column', gap:'12px' }}>
        <span style={{ fontSize:'28px' }}>⚓</span>
        <span style={{ fontSize:'13px', color:'#54698D', fontWeight:500 }}>Carregando TOP SAIL...</span>
      </div>
    )
  }

  if (!user) return <Login />

  if (perfil === null || perfil === 'erro') {
    return (
      <div style={{ display:'flex', alignItems:'center', justifyContent:'center', minHeight:'100vh', background:'#F4F6F8', flexDirection:'column', gap:'12px', fontSize:'13px', color:'#54698D' }}>
        <span>{perfil === 'erro' ? 'Não foi possível carregar seu acesso. Verifique a conexão.' : 'Seu usuário não tem acesso liberado. Fale com o administrador.'}</span>
        <span style={{ display:'flex', gap:'8px' }}>
          {perfil === 'erro' && <button onClick={() => window.location.reload()} className="erp-btn erp-btn-primary">Tentar de novo</button>}
          <button onClick={logout} className="erp-btn erp-btn-secondary">Sair</button>
        </span>
      </div>
    )
  }

  const paginaAtual = isOperacional() && !PAGINAS_OPERACIONAL.includes(page) ? 'pedidos' : page

  const pages = {
    dashboard:        <Dashboard />,
    cadastros:        <Cadastros />,
    ordens:           <Ordens />,
    pedidos:          <Pedidos />,
    financeiro:       <Financeiro />,
    gestaoFinanceira: <GestaoFinanceira />,
    gestaoContas:     <GestaoContas />,
    vendasNS:         <VendasNorthSails />,
    relatorios:       <Relatorios />,
    backup:           <Backup user={user} />,
  }

  return (
    <Layout currentPage={paginaAtual} onNavigate={setPage} onLogout={logout} user={user}>
      {pages[paginaAtual]}
    </Layout>
  )
}
