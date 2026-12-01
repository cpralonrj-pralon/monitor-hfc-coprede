# Monitor HFC — COp Rede (Headend TX/RX × Incidentes SGO)

Aplicação web online e rotina automatizada de sincronização em PowerShell para monitoramento óptico de **Headend TX/RX** correlacionado em tempo real com os **Incidentes SGO** pelo campo `node`, utilizando **Supabase** como backend em nuvem.

---

## 🌐 Arquitetura

1. **Coleta & Sincronização (Rede Interna → Supabase a cada 5 min):**
   - [`Sync-OnlineSupabase.ps1`](Sync-OnlineSupabase.ps1) consulta os endpoints internos (`headend_tx_rx.json` e `realtime_dashboard_data_share.php`) e sincroniza as tabelas `headend_tx_rx`, `sgo_incidentes` e `sync_status` no Supabase usando a *Secret Key* (armazenada apenas localmente em `config_online.json`, ignorado no `.gitignore`).
2. **Visualização Online (Qualquer Dispositivo):**
   - [`index.html`](index.html) conecta-se diretamente ao Supabase em modo somente leitura via *Publishable Key* + Row Level Security (RLS), podendo ser publicado diretamente no **GitHub Pages**, **Vercel**, **Netlify** ou **Cloudflare Pages**.

---

## 📊 Recursos do Painel

- **🔗 Correlação Headend × SGO por `node`:**
  - Modo inteligente (Exato + Prefixo/Segmento RX + TX associado) ou estrito (Apenas Exato).
  - Sub-visões: **Incidentes SGO × Headend**, **🚨 Headend Crítico SEM Ticket SGO (Proativo)** e **Consolidado por Node**.
  - Exclusão automática de registros contendo `#PROBLEMA DE SEGURANÇA PUBLICA#` (e variações) no `sumario`.
  - Filtro de **seleção múltipla de Grupos** com busca interna e contagem.
- **📡 Headend TX/RX Completo:** KPIs clicáveis, gráficos por Cluster/Cidade, Top CMTS, resumo óptico RX/TX (dBm) e cálculo de desvio `Δ (Potência − Média)`.
- **🎫 Incidentes SGO Completo:** Listagem completa enriquecida com o status óptico correlacionado no Headend.
- **⬇️ Exportação CSV:** Exporta a visão/aba filtrada atual pronta para Excel (UTF-8 com BOM e separador `;`).

---

## 📁 Arquivos do Projeto

| Arquivo | Descrição |
| :--- | :--- |
| `index.html` | Aplicação web principal (pronta para GitHub Pages / Vercel / Netlify) |
| `headend-dashboard.html` | Cópia local usada pelo proxy da rede interna |
| `supabase_online_schema.sql` | Script SQL DDL das tabelas, índices, permissões e políticas RLS |
| `Sync-OnlineSupabase.ps1` | Rotina PowerShell de sincronização Headend TX/RX + SGO → Supabase |
| `Atualizar-Banco-Supabase-5min.bat` | Atalho para manter a sincronização rodando a cada 5 min com contagem regressiva |
| `Instalar-Agendador-Online.ps1` | Registra a tarefa agendada no Windows (`Sync-Headend-SGO-Online`, a cada 5 min) |
| `Start-HeadendDashboard.ps1` / `Abrir-Dashboard-Headend.bat` | Servidor local + proxy CORS opcional para acesso direto na rede interna |
| `config_online.example.json` | Modelo de configuração (copie para `config_online.json` e informe a *Secret Key*) |

---

## 🚀 Como Configurar Localmente (Coletor)

1. Execute [`supabase_online_schema.sql`](supabase_online_schema.sql) no **SQL Editor** do Supabase.
2. Copie `config_online.example.json` para `config_online.json` e preencha `Supabase.SecretKey`.
3. Para sincronizar continuamente na tela a cada 5 minutos:
   - Dê um duplo clique em `Atualizar-Banco-Supabase-5min.bat`
4. Ou registre em segundo plano no Agendador de Tarefas do Windows:
   ```powershell
   .\Instalar-Agendador-Online.ps1
   ```
