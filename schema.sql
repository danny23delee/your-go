-- Your Go: run once in Supabase > SQL Editor on a new project.

create table public.profiles (
  id uuid primary key references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 24)
);

create table public.groups (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 40),
  invite_code text not null unique default substr(replace(gen_random_uuid()::text, '-', ''), 1, 12),
  tz text not null default 'Europe/Dublin',
  days_per_week int not null default 3 check (days_per_week between 1 and 7),
  created_at timestamptz not null default now()
);

create table public.members (
  group_id uuid not null references public.groups on delete cascade,
  user_id uuid not null references public.profiles on delete cascade,
  position int not null,
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);

create table public.days (
  group_id uuid not null references public.groups on delete cascade,
  day date not null,
  vlogger_id uuid not null references public.profiles on delete cascade,
  posted_at timestamptz,
  primary key (group_id, day)
);

-- The surprise days. Nobody can read this through the app, so no peeking.
create table public.plan (
  group_id uuid not null references public.groups on delete cascade,
  day date not null,
  primary key (group_id, day)
);

create table public.clips (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null,
  day date not null,
  user_id uuid not null references public.profiles on delete cascade,
  key text not null unique,
  seconds numeric not null default 0 check (seconds >= 0),
  created_at timestamptz not null default now(),
  foreign key (group_id, day) references public.days on delete cascade
);

create table public.reactions (
  group_id uuid not null,
  day date not null,
  user_id uuid not null references public.profiles on delete cascade,
  emoji text not null check (char_length(emoji) <= 8),
  primary key (group_id, day, user_id, emoji),
  foreign key (group_id, day) references public.days on delete cascade
);

create table public.comments (
  id uuid primary key default gen_random_uuid(),
  group_id uuid not null,
  day date not null,
  user_id uuid not null references public.profiles on delete cascade,
  body text not null check (char_length(body) between 1 and 500),
  created_at timestamptz not null default now(),
  foreign key (group_id, day) references public.days on delete cascade
);

-- ---------- helpers ----------

create function public.is_member(g uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members where group_id = g and user_id = auth.uid());
$$;

create function public.shares_group(u uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.members a join public.members b using (group_id)
    where a.user_id = auth.uid() and b.user_id = u);
$$;

-- A "day" runs 4am to 4am, so a night out counts as the same day.
create function public.current_day(g uuid) returns date
language sql stable security definer set search_path = '' as $$
  select ((now() at time zone tz) - interval '4 hours')::date from public.groups where id = g;
$$;

-- Others can watch once it is posted, or once the day is over.
create function public.vlog_open(g uuid, d date) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.days
    where group_id = g and day = d
      and (posted_at is not null or day < public.current_day(g)));
$$;

create function public.can_add_clip(g uuid, d date) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.days
    where group_id = g and day = d and vlogger_id = auth.uid()
      and posted_at is null
      and day >= public.current_day(g) - 1);  -- lets an upload that crosses 4am finish
$$;

-- ---------- actions ----------

create function public.create_group(p_name text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare g uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  insert into public.groups (name) values (p_name) returning id into g;
  insert into public.members (group_id, user_id, position) values (g, auth.uid(), 0);
  return g;
end $$;

create function public.join_group(p_code text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare g uuid; n int;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  select id into g from public.groups where invite_code = lower(trim(p_code)) for update;
  if g is null then raise exception 'That invite code does not match a group'; end if;
  select coalesce(max(position) + 1, 0) into n from public.members where group_id = g;
  insert into public.members (group_id, user_id, position)
    values (g, auth.uid(), n) on conflict do nothing;
  return g;
end $$;

-- Returns today. Also draws the surprise days for this week and next (Monday to
-- Sunday), and picks who is up on each one as it arrives. Everyone gets a go
-- before anyone repeats, and nobody gets two goes in a row.
create function public.today(g uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare d date; wk date; n int; pick uuid; since timestamptz; due date; result json;
begin
  if not public.is_member(g) then raise exception 'Not in this group'; end if;
  -- One at a time, so two people opening the app together get the same answer.
  select days_per_week into n from public.groups where id = g for update;
  d := public.current_day(g);

  if (select count(*) from public.members where group_id = g) >= 2 then
    foreach wk in array array[date_trunc('week', d::timestamp)::date,
                              date_trunc('week', d::timestamp)::date + 7] loop
      if not exists (select 1 from public.plan
                     where group_id = g and day between wk and wk + 6) then
        insert into public.plan (group_id, day)
          select g, wk + i from generate_series(0, 6) i
          where wk + i >= d
          order by random() limit n;
      end if;
    end loop;

    select max(joined_at) into since from public.members where group_id = g;
    for due in
      select p.day from public.plan p
      where p.group_id = g and p.day <= d
        and not exists (select 1 from public.days x where x.group_id = g and x.day = p.day)
      order by p.day
    loop
      select m.user_id into pick
      from public.members m
      where m.group_id = g
      order by
        m.user_id is not distinct from
          (select x.vlogger_id from public.days x
           where x.group_id = g and x.day < due order by x.day desc limit 1),
        (select count(*) from public.days x
          where x.group_id = g and x.vlogger_id = m.user_id and x.day >= since::date),
        random()
      limit 1;
      insert into public.days (group_id, day, vlogger_id) values (g, due, pick);
    end loop;
  end if;

  select json_build_object(
    'day', d,
    'deadline', ((d + 1)::timestamp + interval '4 hours') at time zone gr.tz,
    'vlogger_id', x.vlogger_id,
    'posted_at', x.posted_at)
  into result
  from public.groups gr
  left join public.days x on x.group_id = gr.id and x.day = d
  where gr.id = g;
  return result;
end $$;

create function public.post_vlog(g uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare d date := public.current_day(g);
begin
  if not exists (select 1 from public.clips
                 where group_id = g and day = d and user_id = auth.uid()) then
    raise exception 'Add a clip first';
  end if;
  update public.days set posted_at = now()
  where group_id = g and day = d and vlogger_id = auth.uid() and posted_at is null;
  if not found then raise exception 'It is not your go'; end if;
end $$;

-- Called by the video Worker, as the signed-in user, before it accepts a file.
create function public.upload_prefix(g uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
declare d date := public.current_day(g);
begin
  if d is null or not public.can_add_clip(g, d) then
    raise exception 'It is not your go, or you have already posted';
  end if;
  return g || '/' || d || '/' || auth.uid();
end $$;

-- ---------- access rules ----------

alter table public.profiles  enable row level security;
alter table public.groups    enable row level security;
alter table public.members   enable row level security;
alter table public.days      enable row level security;
alter table public.plan      enable row level security;
alter table public.clips     enable row level security;
alter table public.reactions enable row level security;
alter table public.comments  enable row level security;

create policy "read people in my groups" on public.profiles for select to authenticated
  using (id = auth.uid() or public.shares_group(id));
create policy "create my profile" on public.profiles for insert to authenticated
  with check (id = auth.uid());
create policy "edit my profile" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

create policy "read my groups" on public.groups for select to authenticated
  using (public.is_member(id));
create policy "read members" on public.members for select to authenticated
  using (public.is_member(group_id));
create policy "read days" on public.days for select to authenticated
  using (public.is_member(group_id));

create policy "read clips" on public.clips for select to authenticated
  using (public.is_member(group_id) and (user_id = auth.uid() or public.vlog_open(group_id, day)));
create policy "add my clips" on public.clips for insert to authenticated
  with check (user_id = auth.uid() and public.can_add_clip(group_id, day)
    and key like group_id || '/' || day || '/' || auth.uid() || '/%');
create policy "delete my clips" on public.clips for delete to authenticated
  using (user_id = auth.uid());

create policy "read reactions" on public.reactions for select to authenticated
  using (public.is_member(group_id));
create policy "react" on public.reactions for insert to authenticated
  with check (user_id = auth.uid() and public.is_member(group_id) and public.vlog_open(group_id, day));
create policy "unreact" on public.reactions for delete to authenticated
  using (user_id = auth.uid());

create policy "read comments" on public.comments for select to authenticated
  using (public.is_member(group_id));
create policy "comment" on public.comments for insert to authenticated
  with check (user_id = auth.uid() and public.is_member(group_id) and public.vlog_open(group_id, day));
create policy "delete my comments" on public.comments for delete to authenticated
  using (user_id = auth.uid());

revoke all on all tables in schema public from anon, authenticated;
grant usage on schema public to authenticated;
grant select, insert, update on public.profiles to authenticated;
grant select on public.groups, public.members, public.days to authenticated;
grant select, insert, delete on public.clips, public.reactions, public.comments to authenticated;

revoke execute on all functions in schema public from public, anon;
grant execute on all functions in schema public to authenticated;
