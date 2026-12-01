/* Settlement dates are separate from the daily allocation ledger. */
(function(root){
 'use strict';
 function settlementDate(date,contract,explicit){
  if(contract?.payment_frequency!=='weekly')return date;
  if(explicit)return explicit;
  if(contract.first_weekly_due_date&&contract.first_payment_date){let count=0;const excluded=new Set(contract.excluded_dates||[]);for(let d=new Date(contract.first_payment_date+'T12:00:00Z');d.toISOString().slice(0,10)<=date;d.setUTCDate(d.getUTCDate()+1)){const key=d.toISOString().slice(0,10);if(d.getUTCDay()!==0&&!excluded.has(key))count++;}const term=Math.max(0,Math.floor((count-1)/6)),override=(contract.weekly_due_overrides||[]).find(x=>Number(x.term)===term+1);if(override)return override.due_on;const due=new Date(contract.first_weekly_due_date+'T12:00:00Z');due.setUTCDate(due.getUTCDate()+term*7);return due.toISOString().slice(0,10);}
  const d=new Date(date+'T12:00:00Z');
  d.setUTCDate(d.getUTCDate()+((Number(contract.weekly_due_day||7)-(d.getUTCDay()||7)+7)%7));
  return d.toISOString().slice(0,10);
 }
 function groupedTerms(contract,schedules,allocations){
  const groups=new Map(),paidBySchedule=new Map();
  for(const a of allocations)paidBySchedule.set(a.schedule_id,(paidBySchedule.get(a.schedule_id)||0)+Math.round(Number(a.amount)*100));
  for(const s of schedules.filter(s=>s.contract_id===contract.id).sort((a,b)=>a.due_on.localeCompare(b.due_on))){
   const paid=paidBySchedule.get(s.id)||0;
   const expected=Math.round((Number(s.lolc_due)+Number(s.gml_due))*100),remaining=Math.max(0,expected-paid);
   const day=settlementDate(s.due_on,contract,s.settlement_on);
   if(!groups.has(day))groups.set(day,{date:day,expected:0,paid:0,remaining:0,from:s.due_on,through:s.due_on});
   const g=groups.get(day);g.expected+=expected;g.paid+=Math.min(expected,Math.max(0,paid));g.remaining+=remaining;g.through=s.due_on;
  }
  return [...groups.values()].sort((a,b)=>a.date.localeCompare(b.date));
 }
 function collection(contract,schedules,allocations,date){
  const terms=groupedTerms(contract,schedules,allocations).filter(g=>g.remaining>0).map(g=>({date:g.date,amount:g.remaining/100}));
  const due=terms.filter(t=>t.date<=date),next=terms.find(t=>t.date>date);
  return {terms,due,next,oldest:due[0],today:due.filter(t=>t.date===date).reduce((n,t)=>n+Math.round(t.amount*100),0)/100,arrears:due.filter(t=>t.date<date).reduce((n,t)=>n+Math.round(t.amount*100),0)/100,total:due.reduce((n,t)=>n+Math.round(t.amount*100),0)/100};
 }
 function advance(contract,schedules,allocations,date){
  const terms=groupedTerms(contract,schedules,allocations),future=terms.filter(t=>t.date>date&&t.expected>0);
  let coveredThrough=null,coveredDueDate=null;
  for(const t of terms){if(t.remaining>0)break;if(t.expected>0&&t.paid===t.expected){coveredThrough=t.through;coveredDueDate=t.date;}}
  const next=terms.find(t=>t.date>=date&&t.remaining>0);
  return {amount:future.reduce((n,t)=>n+t.paid,0)/100,fullTerms:future.filter(t=>t.remaining===0&&t.paid===t.expected).length,
   coveredThrough,coveredDueDate,next:next?{date:next.date,expected:next.expected/100,paid:next.paid/100,remaining:next.remaining/100}:null,
   arrears:terms.filter(t=>t.date<date).reduce((n,t)=>n+t.remaining,0)/100};
 }
 function split(contract,schedules,allocations,amount){
  let left=Math.round(Number(amount)*100),lolc=0;
  const paidBySchedule=new Map();
  for(const a of allocations){const p=paidBySchedule.get(a.schedule_id)||{amount:0,lolc:0};p.amount+=Math.round(Number(a.amount)*100);p.lolc+=Math.round(Number(a.lolc_amount)*100);paidBySchedule.set(a.schedule_id,p);}
  for(const s of schedules.filter(s=>s.contract_id===contract.id).sort((a,b)=>a.due_on.localeCompare(b.due_on))){
   const p=paidBySchedule.get(s.id)||{amount:0,lolc:0},paid=p.amount,paidLolc=p.lolc;
   const l=Math.round(Number(s.lolc_due)*100)-paidLolc,remaining=Math.round((Number(s.lolc_due)+Number(s.gml_due))*100)-paid;
   if(remaining<=0||left<=0)continue;
   const take=Math.min(left,remaining);lolc+=take===remaining?l:Math.round(take*l/remaining);left-=take;
  }
  return {lolc:lolc/100,gml:(Math.round(Number(amount)*100)-left-lolc)/100,unallocated:left/100};
 }
 function addMonths(date,months){
  const d=new Date(date+'T12:00:00Z'),day=d.getUTCDate();d.setUTCDate(1);d.setUTCMonth(d.getUTCMonth()+months);
  const last=new Date(Date.UTC(d.getUTCFullYear(),d.getUTCMonth()+1,0)).getUTCDate();d.setUTCDate(Math.min(day,last));return d.toISOString().slice(0,10);
 }
 const api={settlementDate,collection,advance,split,addMonths};
 if(typeof module==='object'&&module.exports)module.exports=api;
 else root.GMFleetPaymentCalendar=api;
})(typeof window==='object'?window:globalThis);
