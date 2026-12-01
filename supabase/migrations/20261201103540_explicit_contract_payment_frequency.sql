begin;
create function private.set_contract_payment_frequency(p jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c public.contracts;prev public.finance_events;freq text:=p->>'payment_frequency';rid uuid:=(p->>'request_id')::uuid;
begin
 if not exists(select 1 from public.staff_members where user_id=auth.uid() and active and deleted_at is null and role in('admin','super_admin')) then raise exception 'Modification réservée aux administrateurs';end if;
 if rid is null or freq is null or freq not in('daily','weekly') or coalesce(length(btrim(p->>'reason')),0) not between 3 and 1000 then raise exception 'Rythme, motif et identifiant de requête requis';end if;
 perform pg_advisory_xact_lock(hashtextextended(rid::text,20));
 select * into prev from public.finance_events where action='contract_frequency_changed' and details->>'request_id'=rid::text;
 if found then if prev.details->'command_payload'<>p or prev.actor_id<>auth.uid() then raise exception 'Requête réutilisée';end if;return jsonb_build_object('payment_frequency',prev.details->>'payment_frequency');end if;
 select * into c from public.contracts where id=(p->>'contract_id')::uuid for update;
 if not found or c.status<>'active' or c.contract_type<>'DRIVE_TO_OWN' then raise exception 'Contrat Car na ngai actif requis';end if;
 if c.payment_frequency is distinct from p->>'expected_frequency' then raise exception 'Le rythme a changé. Actualisez le contrat.';end if;
 if exists(select 1 from public.advance_instalments ai join public.vehicle_advances va on va.id=ai.advance_id where va.driver_contract_id=c.id and (case when freq='weekly' then ai.due_on+(7-extract(isodow from ai.due_on)::integer) else ai.due_on end)>va.recovery_deadline) then raise exception 'Une avance dépasserait sa date limite : rapprocher son échéancier avant modification';end if;
 update public.contracts set payment_frequency=freq where id=c.id;
 insert into public.finance_events(actor_id,action,entity_id,details) values(auth.uid(),'contract_frequency_changed',c.id::text,jsonb_build_object('request_id',rid,'previous_frequency',c.payment_frequency,'payment_frequency',freq,'command_payload',p));
 insert into public.audit_logs(application_id,actor_id,entity,action,changes) values(c.application_id,auth.uid(),'contract','payment_frequency_changed',jsonb_build_object('contract_id',c.id,'from',c.payment_frequency,'to',freq,'reason',p->>'reason','request_id',rid));
 return jsonb_build_object('payment_frequency',freq);
end $$;
create function public.set_contract_payment_frequency(p jsonb) returns jsonb language sql security invoker set search_path='' as $$select private.set_contract_payment_frequency(p)$$;
revoke all on function public.set_contract_payment_frequency(jsonb),private.set_contract_payment_frequency(jsonb) from public,anon;
grant execute on function public.set_contract_payment_frequency(jsonb),private.set_contract_payment_frequency(jsonb) to authenticated;
do $$declare def text;begin
 def:=pg_get_functiondef('private.activate_contract(jsonb)'::regprocedure);
 if position('operating_days,excluded_dates,signed_reference,created_by)' in def)=0 or position('trim(p->>''signed_reference''),auth.uid()) returning id into result_id;' in def)=0 then raise exception 'Activation definition changed: review migration';end if;
 def:=replace(def,'operating_days,excluded_dates,signed_reference,created_by)','operating_days,excluded_dates,signed_reference,created_by,payment_frequency)');
 def:=replace(def,'trim(p->>''signed_reference''),auth.uid()) returning id into result_id;','trim(p->>''signed_reference''),auth.uid(),coalesce(nullif(p->>''payment_frequency'',''''),case when a.program_type=''DRIVE_TO_OWN'' then ''weekly'' else ''daily'' end)) returning id into result_id;');execute def;
end $$;
create function private.guard_managed_frequency() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.payment_frequency<>'daily' and exists(select 1 from public.vehicles where id=new.vehicle_id and owner_application_id is not null) then raise exception 'Véhicule géré : règlement quotidien requis';end if;return new;
end $$;
create trigger a_managed_frequency before insert or update of payment_frequency on public.contracts for each row execute function private.guard_managed_frequency();
revoke all on function private.guard_managed_frequency() from public,anon,authenticated;
commit;
