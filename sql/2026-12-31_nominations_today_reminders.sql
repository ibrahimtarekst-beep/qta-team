-- مهامي اليوم + نموذج الترشيح + التذكير الصباحي
-- شغّله مرة واحدة من Supabase → SQL Editor → New query → الصق الملف → Run
-- آمن للتكرار: لا يحذف ولا يغيّر أي بيانات موجودة.

create table if not exists public.nominations(
 id bigserial primary key,
 t text unique not null,
 contact_id text not null,
 created_by text not null,
 created_at timestamptz not null default now(),
 submitted_at timestamptz,
 submits int not null default 0,
 coord_name text not null default '', coord_title text not null default '', coord_phone text not null default '', coord_email text not null default '',
 items jsonb not null default '[]'::jsonb,
 note text not null default ''
);
create index if not exists nominations_cid on public.nominations(contact_id);
alter table public.nominations enable row level security;
revoke all on public.nominations from anon, authenticated;

create or replace function public.can_see_(m public.members, c public.contacts) returns boolean language sql stable as $$
 select (m.role<>'member' or c.owner=m.name) and (m.role='member' or public.sec_owner_(c.sector_id) is null or public.sec_owner_(c.sector_id)=m.email) $$;

create or replace function public.app_nom_link(p_token text, p_id text) returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $f$
declare m public.members; c public.contacts; v text; begin
 m := public.auth_(p_token);
 if m.role not in ('admin','manager','member') then raise exception 'صلاحيتك اطلاع فقط'; end if;
 select * into c from public.contacts where id=p_id; if not found or not public.can_see_(m,c) then raise exception 'العميل غير موجود'; end if;
 select t into v from public.nominations where contact_id=c.id order by created_at desc limit 1;
 if v is null then v := encode(gen_random_bytes(12),'hex'); insert into public.nominations(t,contact_id,created_by) values(v,c.id,m.name);
  insert into public.audit_log(who,action,contact,contact_id,detail) values(m.name,'تعديل',c.name||' - '||c.company,c.id,'إنشاء رابط نموذج الترشيح'); end if;
 return jsonb_build_object('t',v);
end $f$;

create or replace function public.app_nom_info(p_token text, p_id text) returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $f$
declare m public.members; c public.contacts; n public.nominations; begin
 m := public.auth_(p_token);
 select * into c from public.contacts where id=p_id; if not found or not public.can_see_(m,c) then raise exception 'العميل غير موجود'; end if;
 select * into n from public.nominations where contact_id=c.id order by created_at desc limit 1;
 if not found then return null; end if;
 return jsonb_build_object('t',n.t,'submittedAt',n.submitted_at,'coord',jsonb_build_object('name',n.coord_name,'title',n.coord_title,'phone',n.coord_phone,'email',n.coord_email),'items',n.items,'note',n.note);
end $f$;

create or replace function public.app_nom_get(p_t text) returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $f$
declare n public.nominations; c public.contacts; begin
 select * into n from public.nominations where t=p_t; if not found then raise exception 'الرابط غير صالح'; end if;
 select * into c from public.contacts where id=n.contact_id; if not found then raise exception 'الرابط غير صالح'; end if;
 return jsonb_build_object('company',c.company,'sector',(select name from public.sectors where id=c.sector_id),
  'programs',(select coalesce(jsonb_agg(jsonb_build_object('title',title,'level',level,'hours',hours,'days',days,'mode',mode) order by seq,code),'[]'::jsonb) from public.programs where sector_id=c.sector_id),
  'submitted',n.submitted_at is not null,
  'coord',jsonb_build_object('name',n.coord_name,'title',n.coord_title,'phone',n.coord_phone,'email',n.coord_email),'items',n.items,'note',n.note);
end $f$;

create or replace function public.app_nom_submit(p_t text, p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $f$
declare n public.nominations; c public.contacts; it jsonb; tr jsonb; clean jsonb := '[]'::jsonb; ppl jsonb;
 total int := 0; k int; first boolean; oe text; msg text; old_st text; allowed text[];
begin
 select * into n from public.nominations where t=p_t for update; if not found then raise exception 'الرابط غير صالح'; end if;
 if n.submits >= 30 then raise exception 'تم تجاوز عدد مرات التعديل، تواصل مع منسق الأكاديمية'; end if;
 select * into c from public.contacts where id=n.contact_id for update; if not found then raise exception 'الرابط غير صالح'; end if;
 select array_agg(title) into allowed from public.programs where sector_id=c.sector_id;
 if btrim(coalesce(p->>'coordName',''))='' or btrim(coalesce(p->>'coordPhone',''))='' then raise exception 'اكتب اسم المنسق ورقم جواله'; end if;
 if coalesce((p->>'confirm')::boolean,false) is not true then raise exception 'أكّد انطباق الشروط على المرشحين'; end if;
 if jsonb_typeof(p->'items')<>'array' or jsonb_array_length(p->'items')=0 or jsonb_array_length(p->'items')>20 then raise exception 'اختر برنامجاً واحداً على الأقل'; end if;
 for it in select * from jsonb_array_elements(p->'items') loop
  if not (btrim(coalesce(it->>'program','')) = any(coalesce(allowed,'{}'))) then raise exception 'برنامج غير معروف'; end if;
  ppl := '[]'::jsonb; k := 0;
  if jsonb_typeof(it->'trainees')='array' then
   for tr in select * from jsonb_array_elements(it->'trainees') loop
    if btrim(coalesce(tr->>'name',''))<>'' then k := k+1; ppl := ppl || jsonb_build_array(jsonb_build_object('name',left(btrim(tr->>'name'),120),'title',left(btrim(coalesce(tr->>'title','')),120),'phone',left(btrim(coalesce(tr->>'phone','')),30))); end if;
   end loop;
  end if;
  k := greatest(k, least(500,greatest(0,coalesce(nullif(regexp_replace(coalesce(it->>'count',''),'\D','','g'),'')::int,0))));
  if k=0 then raise exception 'اكتب عدد أو أسماء المرشحين لبرنامج: %', it->>'program'; end if;
  total := total+k;
  clean := clean || jsonb_build_array(jsonb_build_object('program',btrim(it->>'program'),'count',k,'trainees',ppl));
 end loop;
 if total>1000 then raise exception 'العدد أكبر من المسموح، تواصل مع منسق الأكاديمية'; end if;
 first := n.submitted_at is null;
 update public.nominations set submitted_at=now(), submits=submits+1, coord_name=left(btrim(p->>'coordName'),120), coord_title=left(btrim(coalesce(p->>'coordTitle','')),120),
  coord_phone=left(btrim(p->>'coordPhone'),30), coord_email=left(btrim(coalesce(p->>'coordEmail','')),120), items=clean, note=left(btrim(coalesce(p->>'note','')),500) where id=n.id;
 delete from public.contact_programs where contact_id=c.id;
 insert into public.contact_programs(contact_id,program,trainees) select c.id, x->>'program', (x->>'count')::int from jsonb_array_elements(clean) x on conflict (contact_id,program) do update set trainees=excluded.trainees;
 old_st := c.status;
 update public.contacts set status='تم التسجيل', program=(clean->0->>'program'), trainees=total::text,
  updated_at=to_char(now() at time zone 'utc','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), updated_by='نموذج الترشيح' where id=c.id;
 insert into public.audit_log(who,action,contact,contact_id,detail) values('نموذج الترشيح','تعديل',c.name||' - '||c.company,c.id,
  (case when first then 'استلام الترشيح' else 'تحديث الترشيح' end)||': '||total||' مرشح في '||jsonb_array_length(clean)||' برنامج'||case when old_st<>'تم التسجيل' then ' · الحالة: '||old_st||' ← تم التسجيل' else '' end);
 msg := '🎉 '||case when first then 'وصل ترشيح جديد' else 'تحديث على ترشيح' end||' من '||c.company||E'\n'||total||' مرشح في '||jsonb_array_length(clean)||' برنامج. المنسق: '||left(btrim(p->>'coordName'),120)||' ('||left(btrim(p->>'coordPhone'),30)||E').\nالتفاصيل في بطاقة العميل ← زر «تواصل».';
 select email into oe from public.members where name=c.owner limit 1;
 if oe is not null then insert into public.chat_messages(conv,sender,body) values(public.chat_conv_('platform@qta-team.local',oe),'platform@qta-team.local',msg); end if;
 insert into public.chat_messages(conv,sender,body) values(public.chat_conv_('platform@qta-team.local','ibrahimtarekst@gmail.com'),'platform@qta-team.local','📋 للإدارة — '||msg||' (المسؤول: '||c.owner||')');
 return jsonb_build_object('ok',true,'total',total);
end $f$;

create or replace function public.app_today(p_token text) returns jsonb
language plpgsql security definer set search_path to 'public','extensions' as $f$
declare m public.members; d date := (now() at time zone 'Asia/Riyadh')::date; begin
 m := public.auth_(p_token);
 return (select coalesce(jsonb_object_agg(x.name, jsonb_build_object(
   'logs',(select count(*) from public.contact_log l where l.who=x.name and (l.at at time zone 'Asia/Riyadh')::date=d),
   'calls',(select count(*) from public.contact_log l where l.who=x.name and l.channel='اتصال' and (l.at at time zone 'Asia/Riyadh')::date=d),
   'cc',(select count(*) from public.contact_log l where l.who=x.name and l.cc and (l.at at time zone 'Asia/Riyadh')::date=d),
   'touched',(select count(distinct a.contact_id) from public.audit_log a where a.who=x.name and (a.at at time zone 'Asia/Riyadh')::date=d),
   'newOut',(select count(distinct a.contact_id) from public.audit_log a where a.who=x.name and (a.at at time zone 'Asia/Riyadh')::date=d and a.detail like '%الحالة: لم يتم التواصل ←%'))),'{}'::jsonb)
  from public.members x where x.role='member' and x.status='active' and (m.role<>'member' or x.name=m.name));
end $f$;

create or replace function public.morning_reminders_() returns int
language plpgsql security definer set search_path to 'public','extensions' as $f$
declare d date := (now() at time zone 'Asia/Riyadh')::date; dt text := to_char((now() at time zone 'Asia/Riyadh')::date,'YYYY-MM-DD'); r record; body text; sent int := 0;
 od int; td int; hot int; alt int; nofu int; fresh int; lst text;
begin
 if extract(dow from d) in (5,6) then return 0; end if;
 for r in select email,name from public.members where role='member' and status='active' loop
  if exists(select 1 from public.chat_messages where conv=public.chat_conv_('platform@qta-team.local',r.email) and sender='platform@qta-team.local' and (at at time zone 'Asia/Riyadh')::date=d and body like '%مهامك اليوم%') then continue; end if;
  select count(*) filter (where follow_up<>'' and follow_up<dt and status not in ('تم التسجيل','غير مهتم','بيانات غير مكتملة')),
         count(*) filter (where follow_up=dt and status not in ('تم التسجيل','غير مهتم','بيانات غير مكتملة')),
         count(*) filter (where status in ('مهتم','اجتماع محدد')),
         count(*) filter (where notes like '%مطلوب بديل%' and notes not like '%الإدارة: أُضيف بديل%' and notes not like '%الإدارة: البديل%'),
         count(*) filter (where follow_up='' and status not in ('لم يتم التواصل','تم التسجيل','غير مهتم','بيانات غير مكتملة')),
         count(*) filter (where status='لم يتم التواصل')
    into od,td,hot,alt,nofu,fresh from public.contacts where owner=r.name;
  select string_agg(company, '، ') into lst from (select company from public.contacts where owner=r.name and follow_up<>'' and follow_up<=dt and status not in ('تم التسجيل','غير مهتم','بيانات غير مكتملة') order by follow_up, company limit 5) q;
  body := 'صباح الخير '||r.name||E' ☀️\nمهامك اليوم:\n'||
   '• متابعات اليوم: '||td||case when od>0 then ' + متأخرة: '||od else '' end||E'\n'||
   case when lst is not null then '  ابدأ بـ: '||lst||E'\n' else '' end||
   '• عملاء مهتمون/اجتماعات: '||hot||E' (حوّلهم لترشيح برابط النموذج)\n'||
   case when nofu>0 then '• بدون موعد متابعة: '||nofu||E'\n' else '' end||
   case when alt>0 then '• بانتظار بديل من الإدارة: '||alt||E'\n' else '' end||
   '• هدف اليوم: 5 جهات جديدة بالإجراء الكامل (متبقي '||fresh||E' بدون تواصل)\n'||
   'افتح «مهامي اليوم» في المنصة وابدأ بزر «تواصل». بالتوفيق 💪';
  insert into public.chat_messages(conv,sender,body) values(public.chat_conv_('platform@qta-team.local',r.email),'platform@qta-team.local',left(body,1000));
  sent := sent+1;
 end loop;
 return sent;
end $f$;

revoke all on function public.app_nom_link(text,text), public.app_nom_info(text,text), public.app_nom_get(text), public.app_nom_submit(text,jsonb), public.app_today(text), public.morning_reminders_(), public.can_see_(public.members, public.contacts) from public;
grant execute on function public.app_nom_link(text,text), public.app_nom_info(text,text), public.app_nom_get(text), public.app_nom_submit(text,jsonb), public.app_today(text) to anon;

-- التذكير الصباحي: 7:45 بتوقيت الرياض، من الأحد إلى الخميس
select cron.schedule('morning-reminders','45 4 * * 0-4','select public.morning_reminders_()');
