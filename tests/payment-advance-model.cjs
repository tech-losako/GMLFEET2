const assert=require('node:assert/strict'),{advance,collection}=require('../payment-calendar.js');
const c={id:'c',payment_frequency:'weekly',first_payment_date:'2026-11-25',first_weekly_due_date:'2026-12-02',weekly_due_day:3,excluded_dates:[]};
const rows=[];for(let d=new Date('2026-11-25T12:00:00Z');rows.length<18;d.setUTCDate(d.getUTCDate()+1)){if(d.getUTCDay()===0)continue;rows.push({id:rows.length+1,contract_id:'c',due_on:d.toISOString().slice(0,10),gml_due:2.5,lolc_due:33});}
function allocated(amount){const result=[];for(const s of rows){const take=Math.min(35.5,amount);if(take>0)result.push({schedule_id:s.id,amount:take});amount=Math.round((amount-take)*100)/100;}return result;}
const summary=(n,date='2026-12-01')=>advance(c,rows,allocated(n),date);
let a=summary(426);assert.equal(a.amount,426);assert.equal(a.fullTerms,2);assert.equal(a.coveredThrough,'2026-12-08');assert.deepEqual(a.next,{date:'2026-12-16',expected:213,paid:0,remaining:213});
a=summary(300);assert.equal(a.amount,300);assert.equal(a.fullTerms,1);assert.equal(a.coveredThrough,'2026-12-01');assert.deepEqual(a.next,{date:'2026-12-09',expected:213,paid:87,remaining:126});
a=summary(213);assert.equal(a.fullTerms,1);assert.equal(a.next.date,'2026-12-09');assert.equal(a.next.remaining,213);
a=summary(100);assert.equal(a.fullTerms,0);assert.equal(a.amount,100);assert.equal(a.next.remaining,113);assert.equal(a.coveredThrough,null);
a=summary(300,'2026-12-03');assert.equal(a.amount,87);assert.equal(a.fullTerms,0);assert.equal(a.arrears,0);assert.equal(a.next.remaining,126);
a=summary(426,'2026-12-09');assert.equal(a.amount,0);assert.equal(a.fullTerms,0);assert.equal(a.next.date,'2026-12-16');
const reversed=[...allocated(426),{schedule_id:1,amount:-35.5}];a=advance(c,rows,reversed,'2026-12-01');assert.equal(a.amount,390.5);assert.equal(a.fullTerms,1);assert.equal(a.coveredThrough,null);assert.equal(a.next.remaining,35.5);
a=advance(c,rows,rows.slice(6,12).map(s=>({schedule_id:s.id,amount:35.5})),'2026-12-03');assert.equal(a.arrears,213);assert.equal(a.amount,213);assert.equal(a.coveredThrough,null);
a=advance(c,rows.map(s=>({...s,lolc_due:0,gml_due:0})),[],'2026-12-01');assert.equal(a.amount,0);assert.equal(a.fullTerms,0);assert.equal(a.coveredThrough,null);
a=summary(639);assert.equal(a.fullTerms,3);assert.equal(a.next,null);assert.equal(a.coveredThrough,'2026-12-15');assert.equal(collection(c,rows,allocated(300),'2026-12-01').total,0);
console.log('PASS full/partial advance amounts, two future weeks, coverage and next due date, signed reversal, due-date boundary, old debt remains visible, no fictitious credit for calendar adjustments, full settlement. Read-only model.');
