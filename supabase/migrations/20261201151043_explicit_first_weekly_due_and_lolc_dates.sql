begin;
alter table public.contracts add column first_weekly_due_date date,add column weekly_due_overrides jsonb not null default '[]'::jsonb check(jsonb_typeof(weekly_due_overrides)='array'),add column weekly_restart_due_date date;
alter table public.repayment_schedules add column settlement_on date;
create index repayment_settlement_idx on public.repayment_schedules(contract_id,settlement_on);
create or replace function private.guard_dto_weekly() returns trigger language plpgsql security definer set search_path='' as $$begin
 if new.contract_type='DRIVE_TO_OWN' and new.status='active' then
  new.payment_frequency:='weekly';if new.operating_days<>array[1,2,3,4,5,6] then raise exception 'Car na ngai : six jours de versement, lundi à samedi, hors dimanche';end if;
  new.first_weekly_due_date:=coalesce(new.first_weekly_due_date,new.first_payment_date+7);
  if new.first_weekly_due_date<new.first_payment_date then raise exception 'La première échéance hebdomadaire doit suivre le début des charges';end if;
  new.weekly_due_day:=extract(isodow from new.first_weekly_due_date)::integer;
 end if;return new;
end $$;
drop trigger a_dto_weekly on public.contracts;
create trigger a_dto_weekly before insert or update of payment_frequency,weekly_due_day,operating_days,first_weekly_due_date on public.contracts for each row execute function private.guard_dto_weekly();
create function private.assign_weekly_dates(cid uuid) returns void language plpgsql security definer set search_path='' as $$
declare c public.contracts;baseline date;future_first date;begin
 select * into c from public.contracts where id=cid;if c.contract_type<>'DRIVE_TO_OWN' or c.first_weekly_due_date is null then return;end if;
 if exists(select 1 from jsonb_array_elements(c.weekly_due_overrides) x where coalesce((x->>'term')::integer,0)<1 or x->>'due_on' is null) or (select count(*) from jsonb_array_elements(c.weekly_due_overrides))<>(select count(distinct x->>'term') from jsonb_array_elements(c.weekly_due_overrides)x) then raise exception 'Dates LOLC : numéros d’échéance uniques et dates requis';end if;
 if exists(select 1 from jsonb_array_elements(c.weekly_due_overrides)x where (x->>'term')::integer>(select (count(*)+5)/6 from public.repayment_schedules where contract_id=c.id)) then raise exception 'Numéro d’échéance LOLC hors calendrier';end if;
 with ranked as(select id,((row_number() over(order by due_on)-1)/6)::integer term from public.repayment_schedules where contract_id=c.id)
 update public.repayment_schedules s set settlement_on=coalesce((select (x->>'due_on')::date from jsonb_array_elements(c.weekly_due_overrides)x where (x->>'term')::integer=r.term+1),c.first_weekly_due_date+r.term*7) from ranked r where s.id=r.id;
 select max(paid_through) into baseline from public.weekly_account_reconciliations where contract_id=c.id;
 if baseline is not null then
  future_first:=c.weekly_restart_due_date;if future_first is null then raise exception 'Première échéance après rapprochement requise';end if;
  with ranked as(select id,((row_number() over(order by due_on)-1)/6)::integer term from public.repayment_schedules where contract_id=c.id and due_on>baseline)
  update public.repayment_schedules s set settlement_on=future_first+r.term*7 from ranked r where s.id=r.id;
 end if;
 if exists(select 1 from public.repayment_schedules where contract_id=c.id and settlement_on<due_on) then raise exception 'Une échéance précède la fin de ses six jours : vérifiez les dates du plan';end if;
 if exists(select 1 from(select due_on,settlement_on,lag(settlement_on) over(order by due_on) prev from public.repayment_schedules where contract_id=c.id)x where settlement_on<prev) then raise exception 'Les dates d’échéance doivent rester dans l’ordre du plan';end if;
end $$;
revoke all on function private.assign_weekly_dates(uuid) from public,anon,authenticated;
create or replace function private.contract_settlement_date(c public.contracts,d date) returns date language sql stable set search_path='' as $$select case when c.payment_frequency<>'weekly' then d else coalesce((select s.settlement_on from public.repayment_schedules s where s.contract_id=c.id and s.due_on=d),d+((c.weekly_due_day-extract(isodow from d)::integer+7)%7)) end$$;
create function private.set_weekly_payment_calendar(p jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.contracts;prev public.finance_events;rid uuid:=(p->>'request_id')::uuid;first_due date:=(p->>'first_weekly_due_date')::date;before_dates jsonb;result jsonb;
begin
 if not exists(select 1 from public.staff_members where user_id=auth.uid() and active and deleted_at is null and role in('admin','super_admin')) then raise exception 'Modification réservée aux administrateurs';end if;
 if rid is null or first_due is null or coalesce(length(btrim(p->>'reason')),0)<3 then raise exception 'Première échéance, motif et identifiant requis';end if;
 perform pg_advisory_xact_lock(hashtextextended(rid::text,22));select * into prev from public.finance_events where action='weekly_payment_calendar_set' and details->>'request_id'=rid::text;
 if found then if prev.details->'command_payload'<>p or prev.actor_id<>auth.uid() then raise exception 'Requête réutilisée';end if;return prev.details->'result';end if;
 select * into c from public.contracts where id=(p->>'contract_id')::uuid for update;
 if not found or c.status<>'active' or c.contract_type<>'DRIVE_TO_OWN' then raise exception 'Contrat Car na ngai actif requis';end if;
 if p?'expected_first_weekly_due_date' and c.first_weekly_due_date is distinct from (p->>'expected_first_weekly_due_date')::date then raise exception 'Calendrier modifié : actualisez';end if;
 if jsonb_typeof(coalesce(p->'overrides','[]'::jsonb))<>'array' then raise exception 'Dates du plan invalides';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'daily_date',due_on,'settlement_on',settlement_on) order by due_on),'[]') into before_dates from public.repayment_schedules where contract_id=c.id;
 update public.contracts set first_weekly_due_date=first_due,payment_frequency='weekly',weekly_due_overrides=coalesce(p->'overrides','[]'::jsonb),weekly_restart_due_date=coalesce((p->>'restart_due_date')::date,c.weekly_restart_due_date) where id=c.id;
 perform private.assign_weekly_dates(c.id);
 if exists(select 1 from public.advance_instalments ai join public.vehicle_advances va on va.id=ai.advance_id join public.repayment_schedules s on s.id=ai.schedule_id where va.driver_contract_id=c.id and s.settlement_on>va.recovery_deadline) then raise exception 'Une avance dépasserait sa date limite';end if;
 result:=jsonb_build_object('first_weekly_due_date',first_due,'terms',(select count(distinct settlement_on) from public.repayment_schedules where contract_id=c.id));
 insert into public.finance_events(actor_id,action,entity_id,details) values(auth.uid(),'weekly_payment_calendar_set',c.id::text,jsonb_build_object('request_id',rid,'command_payload',p,'previous_dates',before_dates,'result',result));
 insert into public.audit_logs(application_id,actor_id,entity,action,changes) values(c.application_id,auth.uid(),'contract','weekly_calendar_set',p||jsonb_build_object('previous_first_weekly_due_date',c.first_weekly_due_date));return result;
end $$;
create function public.set_weekly_payment_calendar(p jsonb) returns jsonb language sql security invoker set search_path='' as $$select private.set_weekly_payment_calendar(p)$$;
revoke all on function public.set_weekly_payment_calendar(jsonb),private.set_weekly_payment_calendar(jsonb) from public,anon;
grant execute on function public.set_weekly_payment_calendar(jsonb),private.set_weekly_payment_calendar(jsonb) to authenticated;
-- Activation saves the separate bank due date and groups six daily entries per instalment.
do $$declare def text;begin
 def:=pg_get_functiondef('private.activate_contract(jsonb)'::regprocedure);
 if position('payment_frequency,weekly_due_day)' in def)=0 then raise exception 'Activation shape changed';end if;
 def:=replace(def,'payment_frequency,weekly_due_day)','payment_frequency,weekly_due_day,first_weekly_due_date)');
 def:=replace(def,'coalesce((p->>''weekly_due_day'')::integer,7)) returning id into result_id;','coalesce((p->>''weekly_due_day'')::integer,7),(p->>''first_weekly_due_date'')::date) returning id into result_id;');
 def:=replace(def,'get diagnostics row_count=row_count;','get diagnostics row_count=row_count;perform private.assign_weekly_dates(result_id);');execute def;
 def:=pg_get_functiondef('private.driver_payment_context(text)'::regprocedure);
 def:=replace(def,'''due_on'',r.due_on,','''due_on'',r.due_on,''settlement_on'',private.contract_settlement_date(c,r.due_on),');
 def:=replace(def,'''first_payment_date'',c.first_payment_date,','''first_payment_date'',c.first_payment_date,''first_weekly_due_date'',c.first_weekly_due_date,');execute def;
 if to_regprocedure('private.queue_contract_sms()') is not null then
 def:=pg_get_functiondef('private.queue_contract_sms()'::regprocedure);def:=replace(def,'to_char(new.first_payment_date,','to_char(coalesce(new.first_weekly_due_date,new.first_payment_date),');execute def;
 end if;
 if to_regprocedure('private.whatsapp_snapshot(public.sms_dispatches)') is not null then
 def:=pg_get_functiondef('private.whatsapp_snapshot(public.sms_dispatches)'::regprocedure);
 def:=replace(def,'case when c.payment_frequency=''weekly'' then c.first_payment_date+(7-extract(isodow from c.first_payment_date)::int) else c.first_payment_date end','coalesce(c.first_weekly_due_date,c.first_payment_date)');execute def;
 end if;
 -- Date corrections shift the due-date metadata with the corrected start, preserving payment data.
 if to_regprocedure('private.correct_contract_start_date(jsonb)') is not null then
 def:=pg_get_functiondef('private.correct_contract_start_date(jsonb)'::regprocedure);
 def:=replace(def,'update public.contracts set start_date=new_start,first_payment_date=new_first,end_date=new_end,date_revision=date_revision+1 where id=c.id;', $patch$update public.repayment_schedules set settlement_on=settlement_on+(new_first-c.first_payment_date) where contract_id=c.id and settlement_on is not null;
 update public.contracts set start_date=new_start,first_payment_date=new_first,end_date=new_end,date_revision=date_revision+1,first_weekly_due_date=first_weekly_due_date+(new_first-c.first_payment_date),weekly_restart_due_date=weekly_restart_due_date+(new_first-c.first_payment_date),weekly_due_overrides=(select coalesce(jsonb_agg(x||jsonb_build_object('due_on',(x->>'due_on')::date+(new_first-c.first_payment_date))),'[]') from jsonb_array_elements(weekly_due_overrides)x) where id=c.id;$patch$);execute def;
 end if;
end $$;
commit;
