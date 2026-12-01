begin;
alter table public.contracts add column weekly_due_day integer not null default 7 check(weekly_due_day between 1 and 7);
create function private.contract_settlement_date(c public.contracts,d date) returns date language sql immutable set search_path='' as $$select case when c.payment_frequency='weekly' then d+((c.weekly_due_day-extract(isodow from d)::integer+7)%7) else d end$$;
revoke all on function private.contract_settlement_date(public.contracts,date) from public,anon;
grant execute on function private.contract_settlement_date(public.contracts,date) to authenticated,service_role;
create function private.guard_dto_weekly() returns trigger language plpgsql security definer set search_path='' as $$begin
 if new.contract_type='DRIVE_TO_OWN' and new.status='active' then
  new.payment_frequency:='weekly';
  if new.operating_days<>array[1,2,3,4,5,6] then raise exception 'Car na ngai : six jours de versement, lundi à samedi, hors dimanche';end if;
 end if;return new;
end $$;
create trigger a_dto_weekly before insert or update of payment_frequency,weekly_due_day,operating_days on public.contracts for each row execute function private.guard_dto_weekly();
revoke all on function private.guard_dto_weekly() from public,anon,authenticated;
-- One settlement function for reminders, payment links and backend context.
do $$declare def text;name text;begin
 foreach name in array array['private.driver_reminder_candidate(uuid,text,date)','private.driver_payment_context(text)'] loop
  def:=pg_get_functiondef(name::regprocedure);
  def:=replace(def,'case when c.payment_frequency=''weekly'' then r.due_on+(7-extract(isodow from r.due_on)::int) else r.due_on end','private.contract_settlement_date(c,r.due_on)');
  def:=replace(def,'(case when c.payment_frequency=''weekly'' then (date_trunc(''week'',r.due_on::timestamp)::date+6) else r.due_on end)','private.contract_settlement_date(c,r.due_on)');
  if name like '%context%' then def:=replace(def,'''payment_frequency'',c.payment_frequency','''payment_frequency'',c.payment_frequency,''weekly_due_day'',c.weekly_due_day');end if;
  if name like '%candidate%' then
   def:=replace(def,'elsif reminder_kind=''weekly'' and expected<=0 then','elsif reminder_kind=''weekly'' and cur<=0 and expected>0 then reason:=''semaine_reglee''; elsif reminder_kind=''weekly'' and expected<=0 then');
   def:=replace(def,'''amount'',cur+old','''amount'',case when reminder_kind=''weekly'' then cur else cur+old end');
  end if;execute def;
 end loop;
 def:=pg_get_functiondef('private.activate_contract(jsonb)'::regprocedure);
 if position('created_by,payment_frequency)' in def)=0 then raise exception 'Activation shape changed';end if;
 def:=replace(def,'created_by,payment_frequency)','created_by,payment_frequency,weekly_due_day)');
 def:=replace(def,'else ''daily'' end)) returning id into result_id;','else ''daily'' end),coalesce((p->>''weekly_due_day'')::integer,7)) returning id into result_id;');execute def;
end $$;
create or replace function private.set_contract_payment_frequency(p jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.contracts;prev public.finance_events;freq text:=p->>'payment_frequency';rid uuid:=(p->>'request_id')::uuid;day integer;
begin
 if not exists(select 1 from public.staff_members where user_id=auth.uid() and active and deleted_at is null and role in('admin','super_admin')) then raise exception 'Modification réservée aux administrateurs';end if;
 if rid is null or freq is distinct from 'weekly' or coalesce(length(btrim(p->>'reason')),0) not between 3 and 1000 then raise exception 'Car na ngai : règlement hebdomadaire, motif et identifiant requis';end if;
 perform pg_advisory_xact_lock(hashtextextended(rid::text,20));select * into prev from public.finance_events where action='contract_frequency_changed' and details->>'request_id'=rid::text;
 if found then if prev.details->'command_payload'<>p or prev.actor_id<>auth.uid() then raise exception 'Requête réutilisée';end if;return jsonb_build_object('payment_frequency',prev.details->>'payment_frequency','weekly_due_day',prev.details->'weekly_due_day');end if;
 select * into c from public.contracts where id=(p->>'contract_id')::uuid for update;
 if not found or c.status<>'active' or c.contract_type<>'DRIVE_TO_OWN' then raise exception 'Contrat Car na ngai actif requis';end if;
 if c.payment_frequency is distinct from p->>'expected_frequency' or (p?'expected_due_day' and c.weekly_due_day is distinct from (p->>'expected_due_day')::integer) then raise exception 'Le rythme a changé. Actualisez le contrat.';end if;
 day:=coalesce((p->>'weekly_due_day')::integer,c.weekly_due_day);if day not between 1 and 7 then raise exception 'Jour de versement invalide';end if;
 if exists(select 1 from public.advance_instalments ai join public.vehicle_advances va on va.id=ai.advance_id where va.driver_contract_id=c.id and ai.due_on+((day-extract(isodow from ai.due_on)::integer+7)%7)>va.recovery_deadline) then raise exception 'Une avance dépasserait sa date limite';end if;
 update public.contracts set payment_frequency='weekly',weekly_due_day=day where id=c.id;
 insert into public.finance_events(actor_id,action,entity_id,details) values(auth.uid(),'contract_frequency_changed',c.id::text,jsonb_build_object('request_id',rid,'previous_frequency',c.payment_frequency,'previous_due_day',c.weekly_due_day,'weekly_due_day',day,'payment_frequency','weekly','command_payload',p));
 insert into public.audit_logs(application_id,actor_id,entity,action,changes) values(c.application_id,auth.uid(),'contract','payment_frequency_changed',p||jsonb_build_object('from',c.payment_frequency,'previous_due_day',c.weekly_due_day));
 return jsonb_build_object('payment_frequency','weekly','weekly_due_day',day);
end $$;
create table public.weekly_account_reconciliations(
 id uuid primary key default gen_random_uuid(),request_id uuid not null unique,contract_id uuid not null references public.contracts(id),actor_id uuid not null references public.staff_members(user_id),
 paid_through date not null,calendar_adjustment numeric not null check(calendar_adjustment>=0),original_payment_id bigint references public.payments(id),reversal_id bigint references public.payments(id),corrected_payment_id bigint references public.payments(id),
 reason text not null,previous_schedule jsonb not null,command_payload jsonb not null,created_at timestamptz not null default now()
);
create index weekly_reconciliation_contract on public.weekly_account_reconciliations(contract_id);
create index weekly_reconciliation_actor on public.weekly_account_reconciliations(actor_id);
create index weekly_reconciliation_original on public.weekly_account_reconciliations(original_payment_id);
create index weekly_reconciliation_reversal on public.weekly_account_reconciliations(reversal_id);
create index weekly_reconciliation_corrected on public.weekly_account_reconciliations(corrected_payment_id);
alter table public.weekly_account_reconciliations enable row level security;
revoke all on public.weekly_account_reconciliations from public,anon,authenticated;
grant select on public.weekly_account_reconciliations to authenticated;
create policy weekly_reconciliation_read on public.weekly_account_reconciliations for select to authenticated using((select private.is_staff()));
create function private.reconcile_weekly_account(p jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.contracts;orig public.payments;prev public.weekly_account_reconciliations;rid uuid:=(p->>'request_id')::uuid;through date:=(p->>'paid_through')::date;rev bigint;corrected bigint;before_rows jsonb;adjustment numeric;reason text:=btrim(p->>'reason');day integer:=(p->>'weekly_due_day')::integer;
begin
 if not private.is_super_admin() then raise exception 'Rapprochement réservé au super administrateur';end if;
 if rid is null or through is null or coalesce(length(reason),0)<10 or day is null or day not between 1 and 7 or (p->>'fully_paid_confirmed')::boolean is distinct from true then raise exception 'Confirmation, date, jour et motif de rapprochement requis';end if;
 perform pg_advisory_xact_lock(hashtextextended(rid::text,21));select * into prev from public.weekly_account_reconciliations where request_id=rid;
 if found then if prev.command_payload<>p or prev.actor_id<>auth.uid() then raise exception 'Requête réutilisée';end if;return jsonb_build_object('id',prev.id,'corrected_payment_id',prev.corrected_payment_id,'calendar_adjustment',prev.calendar_adjustment);end if;
 select * into c from public.contracts where id=(p->>'contract_id')::uuid for update;
 if not found or c.status<>'active' or c.contract_type<>'DRIVE_TO_OWN' or through<c.first_payment_date or through>(now() at time zone 'Africa/Kinshasa')::date or extract(isodow from through)::integer<>day then raise exception 'Contrat ou période invalide';end if;
 if exists(select 1 from public.vehicle_advances where driver_contract_id=c.id) then raise exception 'Avances chauffeur à rapprocher séparément';end if;
 select coalesce(jsonb_agg(to_jsonb(s) order by due_on),'[]') into before_rows from public.repayment_schedules s where contract_id=c.id and due_on<=through;
 select * into orig from public.payments where id=(p->>'payment_id')::bigint and contract_id=c.id for update;
 if not found or orig.entry_kind<>'payment' or orig.amount is distinct from (p->>'expected_amount')::numeric or orig.method<>'Espèces' or orig.paid_on<>through or exists(select 1 from public.payments where reverses_payment_id=orig.id) then raise exception 'Reçu initial différent du reçu vérifié';end if;
 if (p->>'corrected_amount')::numeric is null or (p->>'corrected_amount')::numeric<=0 then raise exception 'Montant reçu confirmé requis';end if;
 rev:=private.reverse_cash_payment(jsonb_build_object('payment_id',orig.id,'reason',reason,'request_id',gen_random_uuid()));
 corrected:=private.confirm_cash_payment(jsonb_build_object('contract_id',c.id,'amount',(p->>'corrected_amount')::numeric,'paid_on',orig.paid_on,'method','Espèces','reference','CORR-'||orig.reference||'-'||orig.id,'reason',reason,'request_id',gen_random_uuid()));
 -- Cancel only the correction reversal alerts, not the confirmed replacement receipt.
 update public.sms_dispatches set status='cancelled',error='Correction de saisie rapprochée : reçu remplacé, historique conservé' where status='pending' and (event_key='payment:'||rev or event_key like 'payment:'||rev||':%');
 select coalesce(sum(greatest(0,s.gml_due+s.lolc_due-coalesce(a.paid,0))),0) into adjustment from public.repayment_schedules s left join lateral(select sum(amount) paid from public.payment_allocations where schedule_id=s.id)a on true where s.contract_id=c.id and s.due_on<=through;
 -- Explicit non-cash calendar reconciliation: never invent an additional cash receipt.
 update public.repayment_schedules s set lolc_due=coalesce(a.lolc_paid,0),gml_due=coalesce(a.paid,0)-coalesce(a.lolc_paid,0) from (select r.id,coalesce(sum(x.amount),0) paid,coalesce(sum(x.lolc_amount),0) lolc_paid from public.repayment_schedules r left join public.payment_allocations x on x.schedule_id=r.id where r.contract_id=c.id and r.due_on<=through group by r.id)a where s.id=a.id;
 update public.contracts set payment_frequency='weekly',weekly_due_day=day where id=c.id;
 insert into public.weekly_account_reconciliations(request_id,contract_id,actor_id,paid_through,calendar_adjustment,original_payment_id,reversal_id,corrected_payment_id,reason,previous_schedule,command_payload) values(rid,c.id,auth.uid(),through,adjustment,orig.id,rev,corrected,reason,before_rows,p) returning * into prev;
 insert into public.finance_events(actor_id,action,entity_id,details) values(auth.uid(),'weekly_account_reconciled',c.id::text,p||jsonb_build_object('calendar_adjustment',adjustment,'corrected_payment_id',corrected,'reversal_id',rev));
 insert into public.audit_logs(application_id,actor_id,entity,action,changes) values(c.application_id,auth.uid(),'contract','weekly_account_reconciled',p||jsonb_build_object('calendar_adjustment',adjustment,'corrected_payment_id',corrected));
 return jsonb_build_object('id',prev.id,'corrected_payment_id',corrected,'calendar_adjustment',adjustment);
end $$;
create function public.reconcile_weekly_account(p jsonb) returns jsonb language sql security invoker set search_path='' as $$select private.reconcile_weekly_account(p)$$;
revoke all on function public.reconcile_weekly_account(jsonb),private.reconcile_weekly_account(jsonb) from public,anon;
grant execute on function public.reconcile_weekly_account(jsonb),private.reconcile_weekly_account(jsonb) to authenticated;
-- Confirmations must read the final recorded split, after allocation has completed.
do $$declare def text;begin
 def:=pg_get_functiondef('private.queue_payment_sms()'::regprocedure);
 def:=replace(def,'begin', $patch$begin
 if exists(select 1 from public.weekly_account_reconciliations where reversal_id=new.id) then return new;end if;
 select x.* into new from public.payments x where x.id=new.id;
$patch$);execute def;
end $$;
drop trigger z_queue_payment_sms on public.payments;
create constraint trigger z_queue_payment_sms after insert on public.payments deferrable initially deferred for each row execute function private.queue_payment_sms();
-- Approved-template verification still happens at dispatch. If unavailable, use SMS.
insert into private.whatsapp_templates(name,parameter_count) values('gml_rappel_versement_hebdomadaire_fr',5) on conflict do nothing;
do $$declare def text;begin
 def:=pg_get_functiondef('private.whatsapp_snapshot(public.sms_dispatches)'::regprocedure);
 def:=replace(def,' if n.kind in(''driver_payment_reminder'',', $branch$ if n.kind='driver_payment_reminder' and split_part(n.event_key,':',4)='weekly' then
  select * into c from public.contracts where id=split_part(n.event_key,':',2)::uuid;
  r:=private.driver_reminder_candidate(c.id,'weekly',split_part(n.event_key,':',3)::date);
  if not coalesce((r->>'eligible')::boolean,false) then return null;end if;
  return jsonb_build_object('template','gml_rappel_versement_hebdomadaire_fr','parameters',jsonb_build_array(r->>'driver_name',to_char((r->>'due_on')::date,'DD/MM/YYYY'),r->>'current_amount',r->>'currency',''),'runtime_kind','payment_link','runtime_position',5);
 end if;
 if n.kind in('driver_payment_reminder',$branch$);execute def;
 def:=pg_get_functiondef('private.prepare_driver_payment_reminder(jsonb,timestamp with time zone)'::regprocedure);
 def:=replace(def,' return j;', $branch$ update private.whatsapp_payloads set parameters=jsonb_set(parameters,'{2}',to_jsonb(j->>'current_amount')) where sms_id=s.id and template_name='gml_rappel_versement_hebdomadaire_fr';
 return j;$branch$);execute def;
end $$;
commit;
