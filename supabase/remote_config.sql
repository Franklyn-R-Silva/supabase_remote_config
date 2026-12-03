-- supabase_remote_config: the database side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again changes nothing that is already right. It runs in one
-- transaction: a failure leaves nothing half-installed, and no one can use
-- the new tables before they are locked down.
--
-- Parameters, conditions, conditional values and user lists live in the four
-- tables below, edited in Supabase Studio. anon and authenticated cannot read
-- or write them: the app calls remote_config_fetch(context), which evaluates
-- the conditions here and returns only the resolved values, so targeting rules
-- never reach the device. service_role (server code with the secret key) can
-- read and write them, and fetch.
--
-- How to use:
--   insert into remote_config_parameters (key, value_type, default_value, description)
--   values ('welcome_text', 'string', '"Hello"', 'Home screen title');
--   insert into remote_config_conditions (name, priority, rule)
--   values ('ios', 10, '{"platform": {"in": ["ios"]}}');
--   insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
--   values ('welcome_text', 'ios', 'string', '"Hello, iPhone"');
--
--   select remote_config_fetch('{"platform": "ios"}');
--   -- {"values": {"welcome_text": "Hello, iPhone"}}
--
-- Value types: 'string', 'number', 'boolean' (the jsonb of that type) and
-- 'json' (an object or an array).
--
-- A rule is a jsonb object with exactly one key:
--   {"all": [rule, ...]}                   every rule matches (an empty list matches)
--   {"any": [rule, ...]}                   at least one rule matches
--   {"platform": {"in": ["ios", ...]}}     the context's "platform" is one of the strings
--   {"app_version": {">=": "2.3.0"}}       the context's "app_version" compared with a
--                                          version; one of =, !=, <, <=, >, >=
--   {"locale": {"in": ["pt-BR", "en"]}}    the context's "locale", or its language, is one of
--                                          the tags: "en" matches "en-US", case ignored
--   {"country": {"in": ["BR"]}}            the region of the context's "locale" ("pt-BR" is
--                                          BR), case ignored
--   {"user": {"in": ["<uuid>", ...]}}      the signed-in user is one of these ids
--   {"user_list": "beta_testers"}          the signed-in user is in that list of
--                                          remote_config_user_lists
--   {"signed_in": true}                    someone is signed in, an anonymous sign-in
--                                          included (false: nobody is)
--   {"time": {"after": "2026-12-24T00:00:00Z", "before": "2027-01-02T00:00:00Z"}}
--                                          now is at or after "after" and before "before";
--                                          either bound may be left out, not both
--
-- Versions have one to four numbers separated by dots and compare number by
-- number: 2.10.0 is above 2.9.0, and a missing number is 0 (2.3 is 2.3.0).
-- Anything after a "-" or "+" is ignored, so 2.3.0-beta.1 is 2.3.0. "time"
-- bounds are ISO 8601 with an offset (Z, +02:00): a bound without one would
-- depend on each session's time zone.
--
-- Who says what: platform, app_version and locale come from the context, which
-- is whatever the client sends, so a user can fake them. user, user_list and
-- signed_in read the JWT of the request (auth.uid()), never the context, and
-- time reads the database clock. An "in" list holds strings only, and a
-- context value that is not a JSON string never matches.
--
-- A rule that is not in this list, is built wrong, or sits in more than 32
-- nested all/any is false when evaluated, and a check on
-- remote_config_conditions refuses it on insert and update. When this script
-- finds such a rule already in the table, it stops, installs nothing and names
-- the conditions: fix or delete them, then run it again.
--
-- Live updates: where the realtime schema exists (Supabase projects have it),
-- every statement that changes one of these tables sends an empty private
-- broadcast, event 'changed' on topic 'remote_config'. Apps that listen fetch
-- again; no config travels over the socket. Clients can receive on that topic
-- and cannot send on it, so no one can fake the signal.

begin;

-- =============================================================================
-- Tables
-- =============================================================================

create table if not exists public.remote_config_parameters (
  key           text primary key,
  value_type    text not null check (value_type in ('string', 'number', 'boolean', 'json')),
  default_value jsonb not null,
  description   text not null default '',
  -- The target of the conditional values' foreign key.
  unique (key, value_type),
  check (jsonb_typeof(default_value) = value_type
         or (value_type = 'json' and jsonb_typeof(default_value) in ('object', 'array')))
);

-- Higher priority wins when several conditions match. Unique, so the order is
-- never a tie, and checked at the end of each statement, not row by row, so
-- one update can shift or swap priorities.
create table if not exists public.remote_config_conditions (
  name     text primary key,
  priority integer not null unique deferrable initially immediate,
  rule     jsonb not null
);

-- Installs from before it was deferrable keep their constraint above.
do $$
begin
  if exists (select from pg_constraint
              where conrelid = 'public.remote_config_conditions'::regclass
                and conname = 'remote_config_conditions_priority_key'
                and not condeferrable) then
    alter table public.remote_config_conditions
      drop constraint remote_config_conditions_priority_key,
      add constraint remote_config_conditions_priority_key unique (priority) deferrable initially immediate;
  end if;
end
$$;

-- value_type repeats the parameter's type so a plain check can see it. The
-- foreign key keeps the two equal, and cascades a type change of the
-- parameter here, where the check then refuses it if a value no longer fits.
create table if not exists public.remote_config_conditional_values (
  parameter_key  text not null,
  condition_name text not null
                 references public.remote_config_conditions (name) on update cascade on delete cascade,
  value_type     text not null,
  value          jsonb not null,
  primary key (parameter_key, condition_name),
  foreign key (parameter_key, value_type)
    references public.remote_config_parameters (key, value_type) on update cascade on delete cascade,
  check (jsonb_typeof(value) = value_type
         or (value_type = 'json' and jsonb_typeof(value) in ('object', 'array')))
);

-- Who is in each list the "user_list" rules name. No foreign key to
-- auth.users: this script does not depend on the auth schema's tables.
create table if not exists public.remote_config_user_lists (
  list    text not null,
  user_id uuid not null,
  primary key (list, user_id)
);

-- No policies on purpose: only remote_config_fetch reads these tables.
alter table public.remote_config_parameters enable row level security;
alter table public.remote_config_conditions enable row level security;
alter table public.remote_config_conditional_values enable row level security;
alter table public.remote_config_user_lists enable row level security;
revoke all on table public.remote_config_parameters from public, anon, authenticated;
revoke all on table public.remote_config_conditions from public, anon, authenticated;
revoke all on table public.remote_config_conditional_values from public, anon, authenticated;
revoke all on table public.remote_config_user_lists from public, anon, authenticated;
-- Newer Supabase projects grant nothing on new tables by default.
grant select, insert, update, delete
  on table public.remote_config_parameters, public.remote_config_conditions,
           public.remote_config_conditional_values, public.remote_config_user_lists
  to service_role;

-- =============================================================================
-- Rules
-- =============================================================================

-- Four numbers from a version ("2.3" is {2,3,0,0}), or null if it is not one
-- (see the header). Equal length, so arrays compare number by number.
create or replace function public.remote_config_parse_version(p_version text)
returns integer[]
language sql
immutable
set search_path = ''
as $$
  select case when p_version ~ '^[0-9]{1,9}(\.[0-9]{1,9}){0,3}([-+].*)?$'
              then (string_to_array(substring(p_version from '^[0-9.]+'), '.')::integer[] || array[0, 0, 0, 0])[1:4]
         end
$$;

-- The instant of an ISO 8601 timestamp with an offset, or null if it is not one.
create or replace function public.remote_config_parse_time(p_time text)
returns timestamptz
language plpgsql
immutable
set search_path = ''
as $$
begin
  if p_time ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]+)?)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$' then
    return p_time::timestamptz;
  end if;
  return null;
exception when others then
  return null; -- right shape, no such date: 2026-02-30
end;
$$;

-- Whether p_rule is built the way the header says, all the way down. p_depth
-- counts the all/any around p_rule; callers leave it out. Checks the rule
-- only: the context and the clock are for remote_config_rule_matches. It is
-- the check on remote_config_conditions.rule, and the one thing that knows
-- what shape each operator takes.
create or replace function public.remote_config_rule_valid(p_rule jsonb, p_depth integer default 0)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_op  text;
  v_arg jsonb;
begin
  -- Before any recursion: a deep enough rule would exceed the stack depth.
  if p_depth > 32
     or jsonb_typeof(p_rule) is distinct from 'object'
     or (select count(*) from jsonb_object_keys(p_rule)) <> 1 then
    return false;
  end if;
  select key, value into v_op, v_arg from jsonb_each(p_rule);

  if v_op in ('all', 'any') then
    if jsonb_typeof(v_arg) is distinct from 'array' then
      return false;
    end if;
    return coalesce((select bool_and(public.remote_config_rule_valid(r, p_depth + 1))
                       from jsonb_array_elements(v_arg) r), true);
  elsif v_op = 'user_list' then
    return jsonb_typeof(v_arg) = 'string';
  elsif v_op = 'signed_in' then
    return jsonb_typeof(v_arg) = 'boolean';
  elsif v_op not in ('platform', 'app_version', 'locale', 'country', 'user', 'time')
        or jsonb_typeof(v_arg) is distinct from 'object' then
    return false;
  end if;

  if v_op = 'app_version' then
    -- {"<operator>": "<version>"}
    return (select count(*) from jsonb_object_keys(v_arg)) = 1
       and not exists (select from jsonb_each(v_arg)
                        where key not in ('=', '!=', '<', '<=', '>', '>=')
                           or jsonb_typeof(value) <> 'string'
                           or public.remote_config_parse_version(value #>> '{}') is null);
  elsif v_op = 'time' then
    -- {"after": "<time>", "before": "<time>"}, at least one
    return v_arg <> '{}'
       and not exists (select from jsonb_each(v_arg)
                        where key not in ('after', 'before')
                           or jsonb_typeof(value) <> 'string'
                           or public.remote_config_parse_time(value #>> '{}') is null);
  end if;

  -- {"in": ["<string>", ...]}; ids are uuids.
  if v_arg is distinct from jsonb_build_object('in', v_arg -> 'in')
     or jsonb_typeof(v_arg -> 'in') is distinct from 'array' then
    return false;
  end if;
  return not exists (select from jsonb_array_elements(v_arg -> 'in') e
                      where jsonb_typeof(e) <> 'string'
                         or (v_op = 'user'
                             and e #>> '{}' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'));
end;
$$;

-- Fails closed: a rule that remote_config_rule_valid refuses, or a context
-- that lacks what the rule asks for, is false. p_depth counts the all/any
-- around p_rule; callers leave it out. Stable, not immutable: it reads the
-- clock and the JWT.
--
-- Installs from before p_depth have a (jsonb, jsonb) version, which would
-- make every two-argument call ambiguous.
drop function if exists public.remote_config_rule_matches(jsonb, jsonb);
create or replace function public.remote_config_rule_matches(p_rule jsonb, p_context jsonb, p_depth integer default 0)
returns boolean
language plpgsql
stable
set search_path = ''
as $$
declare
  v_op   text;
  v_arg  jsonb;
  v_key  text;       -- the context key the operator reads, if it reads one
  v_text text;       -- the context's value there, if it is a JSON string
  v_have text[];     -- what to look for in an "in" list, lowercase
  v_ver  integer[];
  v_want integer[];
  v_cmp  text;
begin
  -- Before any recursion: a deep enough rule would exceed the stack depth.
  if p_depth > 32
     or jsonb_typeof(p_rule) is distinct from 'object'
     or (select count(*) from jsonb_object_keys(p_rule)) <> 1 then
    return false;
  end if;
  select key, value into v_op, v_arg from jsonb_each(p_rule);

  if v_op in ('all', 'any') then
    if jsonb_typeof(v_arg) is distinct from 'array' then
      return false;
    end if;
    return (select case v_op when 'all' then coalesce(bool_and(m), true) else coalesce(bool_or(m), false) end
              from (select public.remote_config_rule_matches(r, p_context, p_depth + 1) as m
                      from jsonb_array_elements(v_arg) r) s);
  end if;

  -- From here the rule is one test. Its shape is checked once, there; this
  -- only compares it with the context, the JWT and the clock.
  if not public.remote_config_rule_valid(p_rule) then
    return false;
  end if;

  v_key := case v_op when 'platform' then 'platform' when 'app_version' then 'app_version'
                     when 'locale' then 'locale' when 'country' then 'locale' end;
  v_text := case when jsonb_typeof(p_context -> v_key) = 'string' then p_context ->> v_key end;

  -- A null in any of these is a miss: nothing equals it.
  case v_op
    when 'platform' then
      return coalesce((v_arg -> 'in') ? v_text, false);
    when 'locale' then
      v_have := array[lower(v_text), lower(split_part(v_text, '-', 1))];
    when 'country' then
      -- The region of a language tag: pt-BR, zh-Hant-TW.
      v_have := array[lower(substring(v_text from '^[A-Za-z]{2,3}-(?:[A-Za-z]{4}-)?([A-Za-z]{2})(?:-|$)'))];
    when 'user' then
      v_have := array[auth.uid()::text];
    when 'user_list' then
      return exists (select from public.remote_config_user_lists
                      where list = v_arg #>> '{}' and user_id = auth.uid());
    when 'signed_in' then
      return (auth.uid() is not null) = (v_arg = 'true');
    when 'time' then
      -- A missing bound is null here, which is no bound.
      return coalesce(now() >= public.remote_config_parse_time(v_arg ->> 'after'), true)
         and coalesce(now() < public.remote_config_parse_time(v_arg ->> 'before'), true);
    when 'app_version' then
      v_ver := public.remote_config_parse_version(v_text);
      select key, public.remote_config_parse_version(value #>> '{}') into v_cmp, v_want from jsonb_each(v_arg);
      return coalesce(case v_cmp
                        when '=' then v_ver = v_want
                        when '!=' then v_ver <> v_want
                        when '<' then v_ver < v_want
                        when '<=' then v_ver <= v_want
                        when '>' then v_ver > v_want
                        when '>=' then v_ver >= v_want
                      end, false);
    else
      return false;
  end case;

  return exists (select from jsonb_array_elements_text(v_arg -> 'in') e where lower(e) = any (v_have));
end;
$$;

-- A rule this version cannot evaluate is refused on insert and update. Old
-- installs may hold some: stop and name them, since once this rolls back the
-- function above is gone and cannot find them.
do $$
declare
  v_bad text;
begin
  select string_agg(name, ', ' order by name) into v_bad
    from public.remote_config_conditions
   where not public.remote_config_rule_valid(rule);
  if v_bad is not null then
    raise exception 'remote_config_conditions has rules this version refuses: %', v_bad
      using hint = 'Fix or delete these conditions, then run this script again.';
  end if;
end
$$;

alter table public.remote_config_conditions
  drop constraint if exists remote_config_conditions_rule_valid,
  add constraint remote_config_conditions_rule_valid check (public.remote_config_rule_valid(rule));

-- =============================================================================
-- Fetch
-- =============================================================================

-- {"values": {key: value, ...}} for every parameter: the value of the
-- highest-priority matching condition that has one, else the default
-- ({"values": {}} without parameters). The map is wrapped so fields added
-- next to "values" later never collide with a parameter key.
create or replace function public.remote_config_fetch(p_context jsonb default '{}')
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  -- Materialized: each condition is evaluated once, not once per parameter.
  with matched as materialized (
    select c.name, c.priority
      from public.remote_config_conditions c
     where public.remote_config_rule_matches(c.rule, p_context)
  )
  select jsonb_build_object('values', coalesce(jsonb_object_agg(p.key, coalesce(
           (select v.value
              from public.remote_config_conditional_values v
              join matched m on m.name = v.condition_name
             where v.parameter_key = p.key
             order by m.priority desc
             limit 1),
           p.default_value)), '{}'))
    from public.remote_config_parameters p;
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Supabase grants execute on new functions to anon and authenticated by
-- default, so revoking from public alone is not enough.
revoke all on function
  public.remote_config_parse_version(text),
  public.remote_config_parse_time(text),
  public.remote_config_rule_valid(jsonb, integer),
  public.remote_config_rule_matches(jsonb, jsonb, integer),
  public.remote_config_fetch(jsonb)
  from public, anon, authenticated;

-- service_role by name too: without default grants, the revoke from public
-- takes away its only one. It also needs the rule check's functions: the
-- check runs with the privileges of whoever writes a condition.
grant execute on function
  public.remote_config_parse_version(text),
  public.remote_config_parse_time(text),
  public.remote_config_rule_valid(jsonb, integer)
  to service_role;
grant execute on function public.remote_config_fetch(jsonb) to anon, authenticated, service_role;

-- =============================================================================
-- Live updates
-- =============================================================================

-- Only where Supabase Realtime is installed: plain Postgres has no realtime
-- schema. Run this script again after enabling it.
do $install$
declare
  v_table text;
begin
  if to_regclass('realtime.messages') is null then
    return;
  end if;

  -- security definer, so the signal does not depend on what the writer may do
  -- in the realtime schema. Statement level: a bulk edit sends one message.
  create or replace function public.remote_config_notify_changed()
  returns trigger
  language plpgsql
  security definer
  set search_path = ''
  as $fn$
  begin
    perform realtime.send('{}'::jsonb, 'changed', 'remote_config', true);
    return null;
  end;
  $fn$;
  revoke all on function public.remote_config_notify_changed() from public, anon, authenticated;

  -- Never a table that apps write to, such as assignments or exposures: each
  -- of their rows would make every device fetch again.
  foreach v_table in array array['remote_config_parameters', 'remote_config_conditions',
                                 'remote_config_conditional_values', 'remote_config_user_lists'] loop
    if to_regclass('public.' || v_table) is not null then
      execute format('drop trigger if exists remote_config_changed on public.%I', v_table);
      execute format('create trigger remote_config_changed
                        after insert or update or delete or truncate on public.%I
                        for each statement execute function public.remote_config_notify_changed()', v_table);
    end if;
  end loop;

  -- Realtime Authorization: a private channel joins only if a policy lets
  -- the role select on its topic. No insert policy, so clients cannot send.
  drop policy if exists "remote_config: clients receive changes" on realtime.messages;
  create policy "remote_config: clients receive changes"
    on realtime.messages for select to anon, authenticated
    using ((select realtime.topic()) = 'remote_config' and realtime.messages.extension = 'broadcast');
end
$install$;

commit;
