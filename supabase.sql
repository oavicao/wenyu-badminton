-- =====================================================================
-- 文羽羽球館：Supabase 資料庫設定
-- 使用方式：Supabase 專案 → SQL Editor → New query → 整份貼上 → Run
-- 可以重複執行（會略過已存在的東西、更新函式）
-- =====================================================================

-- ---------- 1. 資料表 ----------

-- 客人／會員資料（每個登入過的帳號一筆）
create table if not exists public.profiles (
  id           uuid primary key references auth.users (id) on delete cascade,
  email        text,
  name         text not null default '',
  phone        text not null default '',
  tier         text not null default 'none' check (tier in ('none', 'm', 'q', 'y')),
  tier_exp     date,                                   -- 會員到期日
  tier_request text check (tier_request in ('m', 'q', 'y')),  -- 客人申請中的方案，後台開通後清空
  is_admin     boolean not null default false,         -- 可進後台的館方人員
  note         text not null default '',               -- 館方備註
  created_at   timestamptz not null default now()
);
alter table public.profiles add column if not exists pay_last5 text;  -- 客人申請時填的轉帳帳號末五碼

-- 場地預約（每一筆＝一面場的一個小時）
create table if not exists public.bookings (
  id           bigint generated always as identity primary key,
  user_id      uuid references public.profiles (id) on delete set null,
  guest_name   text,                                   -- 櫃檯代客登記（非會員）用
  guest_phone  text,
  date         date not null,
  court        smallint not null check (court between 1 and 8),
  hour         smallint not null check (hour between 0 and 23),
  price        integer not null check (price >= 0),
  status       text not null default 'booked' check (status in ('booked', 'done', 'noshow', 'cancelled')),
  source       text not null default 'online' check (source in ('online', 'counter')),
  created_at   timestamptz not null default now(),
  cancelled_at timestamptz
);

-- 同一面場、同一個小時只能有一筆有效預約（取消的不算）→ 防止重複預約
create unique index if not exists bookings_one_per_slot
  on public.bookings (date, court, hour) where status <> 'cancelled';
create index if not exists bookings_user_idx on public.bookings (user_id, date);

-- ---------- 2. 共用函式 ----------

-- 台灣時間的「現在」與「今天」
create or replace function public.tw_now() returns timestamp
language sql stable as $$ select (now() at time zone 'Asia/Taipei') $$;

create or replace function public.tw_today() returns date
language sql stable as $$ select (now() at time zone 'Asia/Taipei')::date $$;

-- 目前登入者是不是館方
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from profiles where id = auth.uid()), false)
$$;

-- 有效等級（過期就當非會員）
create or replace function public.tier_now(p profiles) returns text
language sql stable as $$
  select case when p.tier <> 'none' and p.tier_exp >= tw_today() then p.tier else 'none' end
$$;

-- 各等級可提前預約天數與折扣（要改方案就改這裡，前台 index.html 的 TIERS 也要一起改）
create or replace function public.tier_adv(t text) returns int
language sql immutable as $$ select case t when 'm' then 7 when 'q' then 14 when 'y' then 21 else 3 end $$;

create or replace function public.tier_off(t text) returns numeric
language sql immutable as $$ select case t when 'm' then 0.9 when 'q' then 0.85 when 'y' then 0.8 else 1 end $$;

-- 原價（每面場每小時）：平日 08–18 點 370、18–22 點 450、22–08 點 300；週六日 08–22 點 450、22–08 點 350
create or replace function public.slot_price(d date, h int) returns int
language sql immutable as $$
  select case
    when extract(isodow from d) in (6, 7) then case when h < 8 or h >= 22 then 350 else 450 end
    when h < 8 or h >= 22 then 300
    when h >= 18 then 450
    else 370 end
$$;

-- ---------- 3. 新帳號自動建立會員資料 ----------
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, email, name, phone, is_admin)
  values (new.id, new.email,
          coalesce(nullif(new.raw_user_meta_data ->> 'name', ''), new.raw_user_meta_data ->> 'full_name', ''),  -- Google／Apple 會給 full_name
          coalesce(new.raw_user_meta_data ->> 'phone', ''),
          lower(coalesce(new.email, '')) in ('plmokn2312660@gmail.com', 'ycaxiom@gmail.com'))  -- 館方管理員帳號
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- 4. 權限（RLS）----------
alter table public.profiles enable row level security;
alter table public.bookings enable row level security;

drop policy if exists "自己或館方可讀會員資料" on public.profiles;
create policy "自己或館方可讀會員資料" on public.profiles
  for select using (id = auth.uid() or is_admin());

drop policy if exists "館方可改會員資料" on public.profiles;
create policy "館方可改會員資料" on public.profiles
  for update using (is_admin()) with check (is_admin());

drop policy if exists "自己或館方可讀預約" on public.bookings;
create policy "自己或館方可讀預約" on public.bookings
  for select using (user_id = auth.uid() or is_admin());

drop policy if exists "館方可新增預約" on public.bookings;
create policy "館方可新增預約" on public.bookings
  for insert with check (is_admin());

drop policy if exists "館方可改預約" on public.bookings;
create policy "館方可改預約" on public.bookings
  for update using (is_admin()) with check (is_admin());

-- 客人不能直接寫資料表，只能透過下面的函式（價格、時間、等級都由資料庫檢查）

-- 資料表存取權（專案若沒開「自動開放新資料表給 API」也能用；實際能讀寫哪些資料仍由上面的 RLS 決定）
grant usage on schema public to anon, authenticated;
grant select, update on public.profiles to authenticated;
grant select, insert, update on public.bookings to authenticated;

-- ---------- 5. 給前台用的函式 ----------

-- 某天哪些場地時段已被預約（不透露是誰），未登入也能看
create or replace function public.busy_slots(d date)
returns table (court smallint, hour smallint, mine boolean)
language sql stable security definer set search_path = public as $$
  select b.court, b.hour, coalesce(b.user_id = auth.uid(), false)
  from bookings b where b.date = d and b.status <> 'cancelled'
$$;

-- 預約：slots = [{"court":1,"hour":18}, ...]，全部成功或全部失敗
create or replace function public.book_slots(d date, slots jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare
  me profiles; t text; s jsonb; c int; h int; n int := 0;
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null then raise exception 'NOT_LOGGED_IN'; end if;
  t := tier_now(me);
  if d < tw_today() or d >= tw_today() + tier_adv(t) then raise exception 'OUT_OF_RANGE'; end if;
  if jsonb_array_length(slots) = 0 or jsonb_array_length(slots) > 24 then raise exception 'BAD_SLOTS'; end if;
  for s in select * from jsonb_array_elements(slots) loop
    c := (s ->> 'court')::int; h := (s ->> 'hour')::int;
    if (d + make_time(h, 0, 0)) <= tw_now() then raise exception 'PAST_SLOT'; end if;
    insert into bookings (user_id, date, court, hour, price)
    values (me.id, d, c, h, round(slot_price(d, h) * tier_off(t)));
    n := n + 1;
  end loop;
  return n;
exception when unique_violation then
  raise exception 'SLOT_TAKEN';
end $$;

-- 取消自己的預約（開打前 24 小時以上）
create or replace function public.cancel_my_bookings(ids bigint[])
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if exists (select 1 from bookings where id = any(ids) and user_id = auth.uid()
             and (date + make_time(hour, 0, 0)) - tw_now() < interval '24 hours') then
    raise exception 'TOO_LATE';
  end if;
  update bookings set status = 'cancelled', cancelled_at = now()
   where id = any(ids) and user_id = auth.uid() and status = 'booked';
  get diagnostics n = row_count;
  return n;
end $$;

-- 客人申請會員方案（轉帳後填末五碼，館方在後台對帳開通）
drop function if exists public.request_tier(text);
create or replace function public.request_tier(t text, last5 text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if t not in ('m', 'q', 'y') then raise exception 'BAD_TIER'; end if;
  update profiles set tier_request = t,
         pay_last5 = nullif(right(regexp_replace(coalesce(last5, ''), '[^0-9]', '', 'g'), 5), '')
   where id = auth.uid();
end $$;

-- 客人修改自己的姓名與電話
create or replace function public.update_my_profile(p_name text, p_phone text)
returns void language plpgsql security definer set search_path = public as $$
begin
  update profiles set name = left(trim(p_name), 40), phone = left(trim(p_phone), 20) where id = auth.uid();
end $$;

-- ---------- 6. 給後台用的函式 ----------

-- 所有客人＋最後登入時間＋預約統計
drop function if exists public.admin_customers();
create or replace function public.admin_customers()
returns table (id uuid, email text, name text, phone text, tier text, tier_exp date, tier_request text, pay_last5 text,
               is_admin boolean, note text, created_at timestamptz, last_sign_in_at timestamptz,
               bookings_total bigint, bookings_upcoming bigint, spent bigint, last_booking date)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'NOT_ADMIN'; end if;
  return query
  select p.id, p.email, p.name, p.phone, p.tier, p.tier_exp, p.tier_request, p.pay_last5, p.is_admin, p.note, p.created_at,
         u.last_sign_in_at,
         count(b.id) filter (where b.status <> 'cancelled'),
         count(b.id) filter (where b.status = 'booked' and b.date >= tw_today()),
         coalesce(sum(b.price) filter (where b.status in ('booked', 'done')), 0),
         max(b.date) filter (where b.status <> 'cancelled')
  from profiles p
  left join auth.users u on u.id = p.id
  left join bookings b on b.user_id = p.id
  group by p.id, u.last_sign_in_at
  order by u.last_sign_in_at desc nulls last;
end $$;

-- 權限：這些函式只給登入者（busy_slots 也開放給未登入訪客）
revoke execute on function public.book_slots(date, jsonb), public.cancel_my_bookings(bigint[]),
  public.request_tier(text, text), public.update_my_profile(text, text), public.admin_customers() from public, anon;
grant execute on function public.book_slots(date, jsonb), public.cancel_my_bookings(bigint[]),
  public.request_tier(text, text), public.update_my_profile(text, text), public.admin_customers() to authenticated;
grant execute on function public.busy_slots(date) to anon, authenticated;

-- ---------- 7. 會員通知（館方取消預約、代訂、開通會員時自動通知）----------
create table if not exists public.notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  kind       text not null default 'info',
  title      text not null,
  body       text not null default '',
  created_at timestamptz not null default now(),
  read_at    timestamptz
);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);
alter table public.notifications enable row level security;
drop policy if exists "自己可讀通知" on public.notifications;
create policy "自己可讀通知" on public.notifications for select using (user_id = auth.uid() or is_admin());
grant select on public.notifications to authenticated;

-- 「12/03（週四）00:00–01:00・場地 8」
create or replace function public.slot_label(d date, h int, c int) returns text
language sql immutable as $$
  select to_char(d, 'MM/DD') || '（週' || (array['日','一','二','三','四','五','六'])[extract(dow from d)::int + 1] || '）'
         || lpad(h::text, 2, '0') || ':00–' || lpad((h + 1)::text, 2, '0') || ':00・場地 ' || c
$$;

-- 預約被別人（館方）取消、或館方幫會員代訂 → 通知會員；客人自己取消不通知
create or replace function public.notify_booking() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.user_id is null or new.user_id is not distinct from auth.uid() then return new; end if;
  if tg_op = 'UPDATE' and new.status = 'cancelled' and old.status <> 'cancelled' then
    insert into notifications (user_id, kind, title, body)
    values (new.user_id, 'cancel', '館方已取消你的預約', slot_label(new.date, new.hour, new.court) || '。如有疑問請聯絡櫃檯。');
  elsif tg_op = 'INSERT' and new.status = 'booked' then
    insert into notifications (user_id, kind, title, body)
    values (new.user_id, 'booked', '館方已幫你預約場地', slot_label(new.date, new.hour, new.court) || '・NT$' || new.price || '，到場付款即可。');
  end if;
  return new;
end $$;
drop trigger if exists on_booking_notify on public.bookings;
create trigger on_booking_notify after insert or update of status on public.bookings
  for each row execute function public.notify_booking();

-- 館方開通、續約、調整會員 → 通知會員
create or replace function public.notify_tier() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text;
begin
  if new.id is not distinct from auth.uid() then return new; end if;
  if (new.tier, new.tier_exp) is distinct from (old.tier, old.tier_exp) and new.tier <> 'none' and new.tier_exp >= tw_today() then
    n := case new.tier when 'm' then '月繳（銀級）' when 'q' then '季繳（金級）' else '年繳（黑金級）' end;
    insert into notifications (user_id, kind, title, body)
    values (new.id, 'tier', '會員已開通：' || n, '有效至 ' || to_char(new.tier_exp, 'YYYY/MM/DD') || '，打開會員卡就能看到新等級。');
  elsif old.tier_request is not null and new.tier_request is null and new.tier = old.tier and new.tier_exp is not distinct from old.tier_exp then
    insert into notifications (user_id, kind, title, body)
    values (new.id, 'reject', '會員申請未通過', '館方沒有對到這筆轉帳，請聯絡櫃檯確認。');
  end if;
  return new;
end $$;
drop trigger if exists on_tier_notify on public.profiles;
create trigger on_tier_notify after update on public.profiles
  for each row execute function public.notify_tier();

-- 把自己的通知標成已讀
create or replace function public.read_notifications() returns void
language sql security definer set search_path = public as $$
  update notifications set read_at = now() where user_id = auth.uid() and read_at is null
$$;
revoke execute on function public.read_notifications() from public, anon;
grant execute on function public.read_notifications() to authenticated;

-- ---------- 8. 設定第一位館方管理員 ----------
-- 先用前台註冊一個帳號，再把下面的 email 換掉、單獨執行這一行：
-- update public.profiles set is_admin = true where email = 'owner@example.com';
update public.profiles set is_admin = true where lower(email) in ('plmokn2312660@gmail.com', 'ycaxiom@gmail.com');
