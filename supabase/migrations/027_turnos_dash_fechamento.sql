-- 027 · Turnos no dashboard e no fechamento
-- 1) public.turno_de: nome do turno de um horário, pela hora do dia no fuso da loja.
--    Início e fim inclusivos no minuto ("10:00"–"16:59"); fim antes do início = passa da meia-noite.
--    Sem turnos na loja ou horário fora de todos: null.
-- 2) Views do dashboard ganham a coluna turno: pedido pela abertura, viagem pela saída,
--    jornada do motoboy pela coleta (agora uma linha por dia + turno; sem turnos, igual a antes).
-- 3) Regra de pagamento com diaria_por_turno: diária e mínimo contam por turno trabalhado
--    (motoboy que coleta no almoço e no jantar recebe duas diárias). Turno do motoboy = hora da coleta.
--    fechamento_resumo continua com uma linha por dia e entregador, com as colunas novas
--    n_turnos (diárias devidas no dia) e turnos (nomes, ex.: "Almoço, Jantar").

create or replace function public.turno_de(p_turnos jsonb, p_ts timestamptz, p_fuso text default 'America/Sao_Paulo')
returns text language sql stable set search_path = public as $$
  select t->>'nome'
  from jsonb_array_elements(case when jsonb_typeof(p_turnos) = 'array' then p_turnos else '[]'::jsonb end)
       with ordinality x(t, i)
  cross join lateral (select to_char(p_ts at time zone coalesce(p_fuso, 'America/Sao_Paulo'), 'HH24:MI') hm) h
  where p_ts is not null and coalesce(t->>'inicio', '') <> '' and coalesce(t->>'fim', '') <> ''
    and case when t->>'inicio' <= t->>'fim' then h.hm between t->>'inicio' and t->>'fim'
             else h.hm >= t->>'inicio' or h.hm <= t->>'fim' end
  order by i limit 1
$$;
grant execute on function public.turno_de(jsonb, timestamptz, text) to authenticated, service_role;

-- 2) views (colunas novas no fim)
create or replace view public.v_dash_pedidos with (security_invoker = true) as
select m.loja_id, m.dia,
  extract(hour from p.aberto_em at time zone l.fuso)::int as hora,
  m.entregador, m.t_ate_despacho_min as t1, m.t_espera_saida_min as t2, m.t_transito_min as t3, m.t_total_min as total,
  m.no_prazo, m.motivo_exclusao, m.excluir_despacho, m.excluir_total,
  m.pedidos_na_viagem as nv, m.posicao as pos, m.km_rota as km, p.valor_total as valor, p.canal, m.viagem_id as viagem,
  public.turno_de(l.turnos, p.aberto_em, l.fuso) as turno
from public.pedido_metricas m
join public.pedidos p using (uid)
join public.lojas l on l.id = m.loja_id;

create or replace view public.v_dash_viagens with (security_invoker = true) as
select v.loja_id, v.id as viagem, v.dia, v.entregador as motoboy,
  extract(hour from v.saida_em at time zone l.fuso)::int as hora_saida,
  v.pedidos, v.tempo_rota_min as rota, v.hiato_depois_min as hiato, v.retorno_ocioso_depois_min as ocioso, v.baixa_suspeita as suspeita,
  public.turno_de(l.turnos, v.saida_em, l.fuso) as turno
from public.viagens v join public.lojas l on l.id = v.loja_id;

create or replace view public.v_jornada with (security_invoker = true) as
with ped as (
  select m.loja_id, m.dia, m.entregador, p.coletado_em, p.entregue_em, p.qtd_pizzas,
         public.turno_de(l.turnos, p.coletado_em, l.fuso) turno
  from public.pedido_metricas m join public.pedidos p using (uid) join public.lojas l on l.id = m.loja_id
  where m.entregador is not null
),
agg as (
  select loja_id, dia, entregador, turno, min(coletado_em) primeira_coleta, max(entregue_em) ultima_entrega,
         count(*) entregas, sum(qtd_pizzas) pizzas
  from ped group by 1,2,3,4
),
via as (
  select v.loja_id, v.dia, v.entregador, public.turno_de(l.turnos, v.saida_em, l.fuso) turno, count(*) viagens,
         sum(least(coalesce(v.tempo_rota_min,0), l.teto_viagem_min)) rota_min_limitada,
         (array_agg(least(coalesce(v.fim_em, v.saida_em), v.saida_em + make_interval(mins => l.teto_viagem_min))
                    order by v.saida_em desc))[1] fim_limitado
  from public.viagens v join public.lojas l on l.id = v.loja_id
  group by 1,2,3,4
)
select a.loja_id, a.dia, a.entregador, a.primeira_coleta, a.ultima_entrega, v.fim_limitado,
  a.entregas, v.viagens, a.pizzas,
  round((extract(epoch from (greatest(v.fim_limitado, a.primeira_coleta) - a.primeira_coleta))/3600)::numeric, 2) as horas_trabalhadas,
  round((v.rota_min_limitada/60)::numeric, 2) as horas_em_rota,
  a.turno
from agg a join via v on v.loja_id = a.loja_id and v.dia = a.dia and v.entregador = a.entregador
                     and v.turno is not distinct from a.turno;

grant select on public.v_dash_pedidos, public.v_dash_viagens, public.v_jornada to authenticated;
revoke select on public.v_dash_pedidos, public.v_dash_viagens, public.v_jornada from anon;

-- 3) diária por turno
alter table public.regras_pagamento add column if not exists diaria_por_turno boolean not null default false;
comment on column public.regras_pagamento.diaria_por_turno is
  'Diária e mínimo por turno trabalhado (turnos da unidade; turno do motoboy = hora da coleta). Sem turnos na unidade, vale por dia.';

drop function if exists public.fechamento_resumo(uuid, date, date);
create function public.fechamento_resumo(p_loja uuid, p_ini date, p_fim date)
returns table (dia date, entregador text, entregas int, km numeric, valor_entregas numeric, diaria numeric,
               ajuste_minimo numeric, extras numeric, descontos numeric, total numeric, alertas int, em_aberto int,
               n_turnos int, turnos text)
language sql stable security definer set search_path = public as $$
  with lj as (select l.turnos, l.fuso,
                     (jsonb_typeof(l.turnos) = 'array' and jsonb_array_length(l.turnos) > 0) tem_turnos
              from public.lojas l where l.id = p_loja),
  -- regra vigente em cada dia
  rgd as (select g.d::date dia,
                 coalesce(rg.diaria_semana[extract(dow from g.d)::int + 1], rg.diaria) rdiaria,
                 coalesce(rg.minimo_semana[extract(dow from g.d)::int + 1], rg.minimo_dia) minimo_dia,
                 coalesce(rg.diaria_por_turno, false) and coalesce((select tem_turnos from lj), false) por_turno
          from generate_series(p_ini, p_fim, interval '1 day') g(d)
          left join lateral (select * from public.regras_pagamento x
                              where x.loja_id = p_loja and x.vigente_desde <= g.d::date
                              order by x.vigente_desde desc limit 1) rg on true),
  e as (select e.dia, e.entregador, e.km, e.valor, e.alerta,
               case when r.por_turno then coalesce(public.turno_de(lj.turnos, coalesce(p.coletado_em, p.entregue_em), lj.fuso), 'Fora de turno') end tk
        from public.fechamento_entregas(p_loja, p_ini, p_fim) e
        join public.pedidos p on p.uid = e.uid
        join rgd r on r.dia = e.dia cross join lj),
  d as (select e.dia, e.entregador, e.tk, count(*)::int entregas, sum(e.km) km, sum(e.valor) valor_entregas,
               count(e.alerta)::int alertas
        from e group by 1, 2, 3),
  t as (select p.dia, min(trim(p.entregador)) entregador,
               case when r.por_turno then coalesce(public.turno_de(lj.turnos, coalesce(p.coletado_em, p.entregue_em), lj.fuso), 'Fora de turno') end tk,
               count(*) filter (where not (p.status in ('delivered', 'closed') and p.entregue_em is not null))::int em_aberto
        from public.pedidos p join rgd r on r.dia = p.dia cross join lj
        where p.loja_id = p_loja and p.dia between p_ini and p_fim
          and p.status not in ('cancelled', 'rejected')
          and coalesce(trim(p.entregador), '') <> ''
          and (p.coletado_em is not null or p.entregue_em is not null)
        group by p.dia, lower(trim(p.entregador)), 3),
  -- uma linha por dia + entregador + turno (sem diária por turno: tk nulo, uma linha por dia)
  bt as (select coalesce(t.dia, d.dia) dia, coalesce(d.entregador, t.entregador) entregador, coalesce(t.tk, d.tk) tk,
                coalesce(d.entregas, 0) entregas, d.km, coalesce(d.valor_entregas, 0) valor_entregas,
                coalesce(d.alertas, 0) alertas, coalesce(t.em_aberto, 0) em_aberto
         from t full join d on d.dia = t.dia and lower(d.entregador) = lower(t.entregador) and d.tk is not distinct from t.tk),
  bv as (select bt.*, coalesce(r.rdiaria, 0) diaria_t,
                case when r.minimo_dia is not null
                     then greatest(r.minimo_dia - (coalesce(r.rdiaria, 0) + bt.valor_entregas), 0) else 0 end ajuste_t
         from bt join rgd r on r.dia = bt.dia),
  base as (select bv.dia, min(bv.entregador) entregador, sum(bv.entregas)::int entregas, sum(bv.km) km,
                  sum(bv.valor_entregas) valor_entregas, sum(bv.alertas)::int alertas, sum(bv.em_aberto)::int em_aberto,
                  sum(bv.diaria_t) diaria, sum(bv.ajuste_t) ajuste_minimo, count(*)::int n_turnos,
                  string_agg(bv.tk, ', ' order by bv.tk) turnos
           from bv group by bv.dia, lower(bv.entregador)),
  l as (select x.dia, x.entregador,
               coalesce(sum(x.valor) filter (where x.tipo = 'extra'), 0) extras,
               coalesce(sum(x.valor) filter (where x.tipo in ('desconto', 'vale')), 0) descontos
        from public.lancamentos_entregador x
        where x.loja_id = p_loja and x.dia between p_ini and p_fim group by 1, 2),
  n as (select coalesce(b.dia, l.dia) dia, coalesce(b.entregador, l.entregador) entregador,
               coalesce(b.entregas, 0) entregas, round(b.km, 1) km, coalesce(b.valor_entregas, 0) valor_entregas,
               coalesce(b.diaria, 0) diaria, coalesce(b.ajuste_minimo, 0) ajuste_minimo,
               coalesce(l.extras, 0) extras, coalesce(l.descontos, 0) descontos,
               coalesce(b.alertas, 0) alertas, coalesce(b.em_aberto, 0) em_aberto,
               coalesce(b.n_turnos, 0) n_turnos, b.turnos
        from base b full join l on l.dia = b.dia and lower(l.entregador) = lower(b.entregador))
  select n.dia, n.entregador, n.entregas, n.km, n.valor_entregas, n.diaria, n.ajuste_minimo, n.extras, n.descontos,
         n.valor_entregas + n.diaria + n.ajuste_minimo + n.extras - n.descontos, n.alertas, n.em_aberto,
         n.n_turnos, n.turnos
  from n order by n.dia, n.entregador;
$$;
revoke all on function public.fechamento_resumo(uuid, date, date) from public, anon;
grant execute on function public.fechamento_resumo(uuid, date, date) to authenticated;
