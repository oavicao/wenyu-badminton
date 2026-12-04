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
  tier         text not null default 'none' check (tier in ('none', 'm', 'q', 'h', 'y')),
  tier_exp     date,                                   -- 會員到期日
  tier_request text check (tier_request in ('m', 'q', 'h', 'y')),  -- 客人申請中的方案，後台開通後清空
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
  source       text not null default 'online' check (source in ('online', 'counter', 'member')),
  created_at   timestamptz not null default now(),
  cancelled_at timestamptz
);

-- 舊版資料庫升級：加入半年方案、會員固定場
alter table public.profiles drop constraint if exists profiles_tier_check;
alter table public.profiles add constraint profiles_tier_check check (tier in ('none', 'm', 'q', 'h', 'y'));
alter table public.profiles drop constraint if exists profiles_tier_request_check;
alter table public.profiles add constraint profiles_tier_request_check check (tier_request in ('m', 'q', 'h', 'y'));
alter table public.bookings drop constraint if exists bookings_source_check;
alter table public.bookings add constraint bookings_source_check check (source in ('online', 'counter', 'member'));

-- 會員方案＝每週固定包場（例如每週三 19:00–21:00 場地 3，整個會員期間自動保留）
create table if not exists public.memberships (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles (id) on delete cascade,
  plan        text not null check (plan in ('m', 'q', 'h', 'y')),
  court       smallint not null check (court between 1 and 8),
  start_date  date not null,                 -- 第一次上場日（決定星期幾）
  start_hour  smallint not null check (start_hour between 0 and 23),
  hours       smallint not null check (hours between 1 and 12),   -- 一次最多 12 小時
  weeks       smallint not null,             -- 4 週 × 月數
  end_date    date not null,                 -- 會員到期日
  total       integer not null,
  pay_last5   text,
  status      text not null default 'pending' check (status in ('pending', 'active', 'rejected', 'cancelled')),
  created_at  timestamptz not null default now(),
  decided_at  timestamptz,
  check (start_hour + hours <= 24)
);
create index if not exists memberships_user_idx on public.memberships (user_id, created_at desc);
alter table public.bookings add column if not exists membership_id bigint references public.memberships (id) on delete set null;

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

-- 各方案：可提前預約天數、月數、固定場每小時折抵（要改方案就改這裡，前台 index.html 的 TIERS 也要一起改）
create or replace function public.tier_adv(t text) returns int
language sql immutable as $$ select 365 $$;  -- 所有人都可預約 365 天內（前台 DAYS 也是 365）

create or replace function public.tier_months(t text) returns int
language sql immutable as $$ select case t when 'm' then 1 when 'q' then 3 when 'h' then 6 when 'y' then 12 end $$;

create or replace function public.tier_disc(t text) returns int
language sql immutable as $$ select case t when 'm' then 10 when 'q' then 20 when 'h' then 30 when 'y' then 40 else 0 end $$;

create or replace function public.tier_off(t text) returns numeric
language sql immutable as $$ select 1::numeric $$;  -- 已改成固定場折抵制，臨時預約一律原價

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

-- 預約函式 book_slots 在第 9 節（含 LINE 預約成功通知）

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

-- 舊的「只申請等級」已改成固定包場申請
drop function if exists public.request_tier(text);
drop function if exists public.request_tier(text, text);

-- 試算固定包場：每週同一天同時段，共 4 週 × 月數；回傳金額與已被訂走的日期
create or replace function public.membership_quote(p_plan text, p_court int, p_start date, p_hour int, p_hours int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare w int; per int := 0; i int; d date; conflicts jsonb := '[]'::jsonb;
begin
  if p_plan not in ('m', 'q', 'h', 'y') then raise exception 'BAD_TIER'; end if;
  if p_court not between 1 and 8 or p_hour not between 0 and 23 or p_hours not between 1 and 12 or p_hour + p_hours > 24 then
    raise exception 'BAD_SLOTS'; end if;
  w := 4 * tier_months(p_plan);
  for i in 0 .. p_hours - 1 loop per := per + slot_price(p_start, p_hour + i) - tier_disc(p_plan); end loop;
  for i in 0 .. w - 1 loop
    d := p_start + 7 * i;
    if exists (select 1 from bookings where date = d and court = p_court and status <> 'cancelled'
               and hour between p_hour and p_hour + p_hours - 1) then
      conflicts := conflicts || to_jsonb(d);
    end if;
  end loop;
  return jsonb_build_object('weeks', w, 'per_week', per, 'total', per * w,
    'end_date', (p_start + make_interval(months => tier_months(p_plan)))::date - 1,
    'last_date', p_start + 7 * (w - 1), 'conflicts', conflicts);
end $$;

-- 申請固定包場：先把每週的時段保留起來，等館方對帳開通
create or replace function public.apply_membership(p_plan text, p_court int, p_start date, p_hour int, p_hours int, p_last5 text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare q jsonb; mid bigint; i int; j int; d date;
begin
  if auth.uid() is null or not exists (select 1 from profiles where id = auth.uid()) then raise exception 'NOT_LOGGED_IN'; end if;
  if p_start <= tw_today() or p_start > tw_today() + 28 then raise exception 'OUT_OF_RANGE'; end if;
  if exists (select 1 from memberships where user_id = auth.uid() and status = 'pending') then raise exception 'HAS_PENDING'; end if;
  q := membership_quote(p_plan, p_court, p_start, p_hour, p_hours);
  if jsonb_array_length(q -> 'conflicts') > 0 then raise exception 'SLOT_TAKEN:%', q ->> 'conflicts'; end if;
  insert into memberships (user_id, plan, court, start_date, start_hour, hours, weeks, end_date, total, pay_last5)
  values (auth.uid(), p_plan, p_court, p_start, p_hour, p_hours, (q ->> 'weeks')::int, (q ->> 'end_date')::date, (q ->> 'total')::int,
          nullif(right(regexp_replace(coalesce(p_last5, ''), '[^0-9]', '', 'g'), 5), ''))
  returning id into mid;
  for i in 0 .. (q ->> 'weeks')::int - 1 loop
    d := p_start + 7 * i;
    for j in 0 .. p_hours - 1 loop
      insert into bookings (user_id, date, court, hour, price, source, membership_id)
      values (auth.uid(), d, p_court, p_hour + j, slot_price(d, p_hour + j) - tier_disc(p_plan), 'member', mid);
    end loop;
  end loop;
  update profiles set tier_request = p_plan, pay_last5 = (select pay_last5 from memberships where id = mid) where id = auth.uid();
  return jsonb_build_object('id', mid, 'total', (q ->> 'total')::int, 'weeks', (q ->> 'weeks')::int);
exception when unique_violation then
  raise exception 'SLOT_TAKEN';
end $$;

-- 館方開通：對到帳後，會員等級與到期日一起生效
create or replace function public.approve_membership(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m memberships;
begin
  if not is_admin() then raise exception 'NOT_ADMIN'; end if;
  select * into m from memberships where id = p_id and status = 'pending' for update;
  if m.id is null then raise exception 'NOT_PENDING'; end if;
  update memberships set status = 'active', decided_at = now() where id = p_id;
  update profiles set tier = m.plan, tier_exp = greatest(coalesce(tier_exp, m.end_date), m.end_date),
         tier_request = null, pay_last5 = null where id = m.user_id;
end $$;

-- 館方不通過：釋出保留的場地（不逐筆通知，只發一則「申請未通過」）
create or replace function public.reject_membership(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m memberships;
begin
  if not is_admin() then raise exception 'NOT_ADMIN'; end if;
  select * into m from memberships where id = p_id and status = 'pending' for update;
  if m.id is null then raise exception 'NOT_PENDING'; end if;
  perform set_config('wenyu.silent', '1', true);
  update bookings set status = 'cancelled', cancelled_at = now() where membership_id = p_id and status = 'booked';
  update memberships set status = 'rejected', decided_at = now() where id = p_id;
  update profiles set tier_request = null, pay_last5 = null where id = m.user_id;
end $$;

alter table public.memberships enable row level security;
drop policy if exists "自己的會員方案" on public.memberships;
create policy "自己的會員方案" on public.memberships for select using (user_id = auth.uid() or is_admin());
grant select on public.memberships to authenticated;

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
               bookings_total bigint, bookings_upcoming bigint, spent bigint, last_booking date, membership jsonb)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'NOT_ADMIN'; end if;
  return query
  select p.id, p.email, p.name, p.phone, p.tier, p.tier_exp, p.tier_request, p.pay_last5, p.is_admin, p.note, p.created_at,
         u.last_sign_in_at,
         count(b.id) filter (where b.status <> 'cancelled'),
         count(b.id) filter (where b.status = 'booked' and b.date >= tw_today()),
         coalesce(sum(b.price) filter (where b.status in ('booked', 'done')), 0),
         max(b.date) filter (where b.status <> 'cancelled'),
         (select to_jsonb(m) from memberships m where m.user_id = p.id and m.status in ('pending', 'active') order by m.created_at desc limit 1)
  from profiles p
  left join auth.users u on u.id = p.id
  left join bookings b on b.user_id = p.id
  group by p.id, u.last_sign_in_at
  order by u.last_sign_in_at desc nulls last;
end $$;

-- 權限：這些函式只給登入者（busy_slots 也開放給未登入訪客）
revoke execute on function public.cancel_my_bookings(bigint[]),
  public.membership_quote(text, int, date, int, int), public.apply_membership(text, int, date, int, int, text),
  public.approve_membership(bigint), public.reject_membership(bigint),
  public.update_my_profile(text, text), public.admin_customers() from public, anon;
grant execute on function public.cancel_my_bookings(bigint[]),
  public.membership_quote(text, int, date, int, int), public.apply_membership(text, int, date, int, int, text),
  public.approve_membership(bigint), public.reject_membership(bigint),
  public.update_my_profile(text, text), public.admin_customers() to authenticated;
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
  if new.user_id is null or new.user_id is not distinct from auth.uid() or current_setting('wenyu.silent', true) = '1' then return new; end if;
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
    n := case new.tier when 'm' then '月繳（銀級）' when 'q' then '季繳（金級）' when 'h' then '半年（白金級）' else '一年（黑金級）' end;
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

-- ---------- 9. LINE 串接（綁定 LINE、LINE 登入、LINE 推播通知）----------
-- 會員綁定的 LINE 帳號（由 Edge Function line-auth 寫入，前台不能自己改）
alter table public.profiles add column if not exists line_user_id text;
alter table public.profiles add column if not exists line_name text;
alter table public.profiles add column if not exists line_picture text;
alter table public.profiles add column if not exists line_linked_at timestamptz;
create unique index if not exists profiles_line_user_idx on public.profiles (line_user_id) where line_user_id is not null;
alter table public.notifications add column if not exists line_sent_at timestamptz;
alter table public.profiles add column if not exists exp_reminded date;  -- 已提醒過到期的那個到期日

-- 會員只能讀自己的資料，但 line_user_id 不能從前台改（profiles 本來就沒開 update 權限，改資料都走函式）
-- 解除綁定：用 LINE 註冊的帳號（沒有 Email）不能解除，否則會登不進來
create or replace function public.unlink_line() returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NOT_LOGGED_IN'; end if;
  if exists (select 1 from profiles where id = auth.uid() and coalesce(email, '') like '%@line.we-nyu.com') then raise exception 'LINE_ONLY'; end if;
  update profiles set line_user_id = null, line_name = null, line_picture = null, line_linked_at = null where id = auth.uid();
end $$;
revoke execute on function public.unlink_line() from public, anon;
grant execute on function public.unlink_line() to authenticated;

-- 預約：slots = [{"court":1,"hour":18}, ...]，全部成功或全部失敗
-- 自己線上預約成功：只推 LINE（網站上已經有成功畫面，所以直接標成已讀，不會在會員卡多一則通知）
create or replace function public.book_slots(d date, slots jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare
  me profiles; t text; s jsonb; c int; h int; n int := 0; total int := 0; lines text := '';
begin
  select * into me from profiles where id = auth.uid();
  if me.id is null then raise exception 'NOT_LOGGED_IN'; end if;
  t := tier_now(me);
  if d < tw_today() or d >= tw_today() + tier_adv(t) then raise exception 'OUT_OF_RANGE'; end if;
  if jsonb_array_length(slots) = 0 or jsonb_array_length(slots) > 24 then raise exception 'BAD_SLOTS'; end if;
  for s in select * from jsonb_array_elements(slots) order by (value ->> 'court')::int, (value ->> 'hour')::int loop
    c := (s ->> 'court')::int; h := (s ->> 'hour')::int;
    if (d + make_time(h, 0, 0)) <= tw_now() then raise exception 'PAST_SLOT'; end if;
    insert into bookings (user_id, date, court, hour, price)
    values (me.id, d, c, h, slot_price(d, h));
    n := n + 1; total := total + slot_price(d, h);
    if n <= 6 then lines := lines || E'\n' || slot_label(d, h, c); end if;
  end loop;
  if me.line_user_id is not null then
    insert into notifications (user_id, kind, title, body, read_at)
    values (me.id, 'self_booked', '預約成功（' || n || ' 小時）',
            ltrim(lines, E'\n') || case when n > 6 then E'\n…共 ' || n || ' 小時' else '' end || E'\n合計 NT$' || total || '，到場付款即可。', now());
  end if;
  return n;
exception when unique_violation then
  raise exception 'SLOT_TAKEN';
end $$;
revoke execute on function public.book_slots(date, jsonb) from public, anon;
grant execute on function public.book_slots(date, jsonb) to authenticated;

-- 會員快到期提醒：到期前 7 天發一次（每天由排程呼叫）
create or replace function public.remind_expiring() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with due as (
    update profiles set exp_reminded = tier_exp
     where tier <> 'none' and tier_exp between tw_today() and tw_today() + 7
       and exp_reminded is distinct from tier_exp
    returning id, tier_exp
  )
  insert into notifications (user_id, kind, title, body)
  select id, 'expiring', '會員即將到期', '你的會員將於 ' || to_char(tier_exp, 'YYYY/MM/DD') || ' 到期，續約請到官網「會員方案」申請。'
  from due;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.remind_expiring() from public, anon, authenticated;

-- 新通知 → 交給 Edge Function line-push 推播到會員的 LINE（沒綁 LINE 的不會推）
create extension if not exists pg_net;
create or replace function public.push_line() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from profiles where id = new.user_id and line_user_id is not null) then
    begin
      perform net.http_post(
        url := 'https://tgaowzsonfauoswyhcrc.supabase.co/functions/v1/line-push',
        body := jsonb_build_object('id', new.id),
        headers := jsonb_build_object('Content-Type', 'application/json',
          'Authorization', 'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InRnYW93enNvbmZhdW9zd3loY3JjIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTYyMDkwMTUsImV4cCI6MjExMTc4NTAxNX0.ChpdCiu0WFw3AIu92pe9pb-efxsjzfgHnjB_iRlwFWI'));
    exception when others then null;  -- 推播失敗不影響預約本身
    end;
  end if;
  return new;
end $$;
drop trigger if exists on_notification_push on public.notifications;
create trigger on_notification_push after insert on public.notifications
  for each row execute function public.push_line();

-- 每天早上 9 點（台灣時間＝UTC 01:00）檢查快到期的會員
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname = 'wenyu-remind-expiring';
select cron.schedule('wenyu-remind-expiring', '0 1 * * *', 'select public.remind_expiring()');

-- 後台會員列表加上 LINE 綁定狀態
drop function if exists public.admin_customers();
create or replace function public.admin_customers()
returns table (id uuid, email text, name text, phone text, tier text, tier_exp date, tier_request text, pay_last5 text,
               is_admin boolean, note text, created_at timestamptz, last_sign_in_at timestamptz,
               bookings_total bigint, bookings_upcoming bigint, spent bigint, last_booking date, membership jsonb,
               line_linked boolean, line_name text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'NOT_ADMIN'; end if;
  return query
  select p.id, p.email, p.name, p.phone, p.tier, p.tier_exp, p.tier_request, p.pay_last5, p.is_admin, p.note, p.created_at,
         u.last_sign_in_at,
         count(b.id) filter (where b.status <> 'cancelled'),
         count(b.id) filter (where b.status = 'booked' and b.date >= tw_today()),
         coalesce(sum(b.price) filter (where b.status in ('booked', 'done')), 0),
         max(b.date) filter (where b.status <> 'cancelled'),
         (select to_jsonb(m) from memberships m where m.user_id = p.id and m.status in ('pending', 'active') order by m.created_at desc limit 1),
         p.line_user_id is not null, p.line_name
  from profiles p
  left join auth.users u on u.id = p.id
  left join bookings b on b.user_id = p.id
  group by p.id, u.last_sign_in_at
  order by u.last_sign_in_at desc nulls last;
end $$;
revoke execute on function public.admin_customers() from public, anon;
grant execute on function public.admin_customers() to authenticated;

-- 伺服器端（Edge Function line-auth / line-push）用 service_role 讀寫會員與通知
-- 這個專案的資料表不會自動開權限給 API 角色，所以要明確授權（service_role 只在伺服器上使用，前台拿不到）
grant usage on schema public to service_role;
grant select, update on public.profiles to service_role;
grant select, update on public.notifications to service_role;

-- ---------- 10. 館方刪除會員 ----------
-- 刪除會員帳號：未來的預約先取消（釋出場地、不另外通知），過去的預約紀錄保留做營收統計（變成「已刪除會員」）；
-- 會員方案申請、通知、LINE 綁定跟著帳號一起刪除。不能刪自己，也不能刪館方帳號（要先在資料庫取消館方權限）。
create or replace function public.admin_delete_member(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v profiles; n_cancel int; n_keep int;
begin
  if not is_admin() then raise exception 'NOT_ADMIN'; end if;
  if p_id = auth.uid() then raise exception 'CANNOT_DELETE_SELF'; end if;
  select * into v from profiles where id = p_id;
  if v.id is null then raise exception 'NOT_FOUND'; end if;
  if v.is_admin then raise exception 'CANNOT_DELETE_ADMIN'; end if;
  perform set_config('wenyu.silent', '1', true);
  update bookings set status = 'cancelled', cancelled_at = now()
   where user_id = p_id and status = 'booked' and (date + make_time(hour, 0, 0)) > tw_now();
  get diagnostics n_cancel = row_count;
  -- 保留過去紀錄：把名字和手機記在預約上，刪帳號後後台仍看得出是誰
  update bookings set guest_name = coalesce(guest_name, nullif(v.name, '') || '（已刪除會員）', '已刪除會員'),
                      guest_phone = coalesce(guest_phone, v.phone)
   where user_id = p_id;
  select count(*) into n_keep from bookings where user_id = p_id and status <> 'cancelled';
  delete from auth.users where id = p_id;   -- 會連帶刪除 profiles、memberships、notifications；bookings.user_id 變成空白
  return jsonb_build_object('cancelled', n_cancel, 'kept', n_keep);
end $$;
revoke execute on function public.admin_delete_member(uuid) from public, anon;
grant execute on function public.admin_delete_member(uuid) to authenticated;
