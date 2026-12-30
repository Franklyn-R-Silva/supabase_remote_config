-- supabase_remote_config: the database side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again changes nothing that is already right. It runs in one
-- transaction: a failure leaves nothing half-installed, and no one can use
-- the new tables before they are locked down.
--
-- Parameters, conditions, conditional values and user lists live in the four
-- config tables below, edited in Supabase Studio. anon and authenticated cannot read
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
--   -- {"values": {"welcome_text": "Hello, iPhone"}, "version": 3, "experiments": [], "next_change_at": null}
--
-- Value types: 'string', 'number', 'boolean' (the jsonb of that type) and
-- 'json' (an object or an array).
--
-- History and rollback: a trigger on each config table writes every changed
-- row (old and new, as jsonb) to remote_config_history, with who changed it
-- (the JWT's sub, else the database role) and when. The config version, which
-- fetch returns, goes up by one for each transaction that changes a config
-- table, so one transaction is one version and a version is never half
-- applied. Concurrent writers take turns: a statement that changes a config
-- table first locks the version row, before any row, so versions follow commit
-- order and two writers cannot deadlock on it.
--
--   select remote_config_rollback(41);    -- service_role only
--
-- restores every config table to how it was after version 41, in one
-- transaction, and returns the new version. The rollback is itself a version
-- (history is never rewritten, so rolling back to the version before it
-- undoes it), and a rollback with nothing to undo returns the current
-- version. history_keep in remote_config_settings (default 100) is how many
-- versions stay in the history, the rest are pruned after each change;
-- remote_config_prune_history() does it on demand, for example after lowering
-- history_keep. A version older than that cannot be restored.
-- Not recorded: truncate (delete instead), and the rows that were there
-- before this script was installed (version 0 is what they were then).
--
-- To record another table, once it exists and has a primary key (create it
-- after the tables it references, and name no schema but public), add both
-- triggers: the first makes writers take turns, the second records:
--   create trigger remote_config_lock before insert or update or delete
--     on public.<table> for each statement execute function public.remote_config_record_history();
--   create trigger remote_config_history after insert or update or delete
--     on public.<table> for each row execute function public.remote_config_record_history();
-- A rollback to a version from before a recorded table gained a column leaves
-- that column out: a row it brings back gets the column's default, and a row
-- it updates in place keeps its value. A generated column is computed again,
-- and an identity column gets its old value back. Timestamps are recorded in
-- UTC, whatever the time zone of the session that changed the row.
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
--                                          (both hold uuids: a user whose id is not one,
--                                          from a third-party provider, is in no list)
--   {"group": {"in": ["branch:9", ...]}}   the signed-in user is in one of these groups, as
--                                          remote_config_user_groups says (see below), case
--                                          ignored
--   {"signed_in": true}                    someone is signed in, an anonymous sign-in
--                                          included (false: nobody is)
--   {"time": {"after": "2026-12-24T00:00:00Z", "before": "2027-01-02T00:00:00Z"}}
--                                          now is at or after "after" and before "before";
--                                          either bound may be left out, not both
--   {"rollout": {"salt": "new_ui", "percent": 10}}
--                                          a stable share of the users: the id (see below) and
--                                          the salt make a bucket from 0 to 9999, and the rule
--                                          matches when the bucket is below percent * 100.
--                                          percent is a number from 0 to 100, the salt a
--                                          non-empty string
--   {"rollout": {"salt": "new_ui", "from": 50, "percent": 100}}
--                                          a slice: from * 100 <= bucket < percent * 100.
--                                          from is optional (0), a number from 0 to percent
--
-- Versions have one to four numbers separated by dots and compare number by
-- number: 2.10.0 is above 2.9.0, and a missing number is 0 (2.3 is 2.3.0).
-- Anything after a "-" or "+" is ignored, so 2.3.0-beta.1 is 2.3.0. "time"
-- bounds are ISO 8601 with an offset (Z, +02:00): a bound without one would
-- depend on each session's time zone.
--
-- A rollout hashes the salt and the id with md5, which never changes between
-- Postgres versions, so a user keeps their bucket for good. The same salt
-- gives the same users every time, and raising percent keeps everyone who was
-- already in. Another salt picks other users. The id is the signed-in user's
-- (the JWT's sub, whatever its shape), else the context's "install_id" string;
-- with neither the rule is false, even at 100.
--
-- Groups: remote_config_user_groups(p_user_id) returns the groups of a user,
-- from the app's own tables. It is the one function here that is the app's to
-- replace. This script creates one that returns no groups when it is missing,
-- and never overwrites it. It takes the JWT's sub, whatever its shape, and it
-- runs with the rights of the owner of remote_config_fetch. An error in it is
-- a warning in the log and a rule that does not match, not a failed fetch; a
-- statement timeout does fail it, so index what the function filters by:
--   create or replace function public.remote_config_user_groups(p_user_id text)
--   returns text[] language sql stable set search_path = ''
--   as $$ select coalesce(array_agg('branch:' || m.branch_id), '{}')
--           from public.members m where m.user_id::text = p_user_id $$;
--   create index on public.members ((user_id::text));
--
-- Experiments: slices of one salt that do not overlap put no one in two
-- groups. An experiment is a parameter with experiment set to true, and one
-- condition per variant, each with its value:
--   {"rollout": {"salt": "checkout", "percent": 50}}               control
--   {"rollout": {"salt": "checkout", "from": 50, "percent": 100}}  treatment
-- fetch returns the keys of these parameters as "experiments". An app that
-- reads one calls remote_config_log_exposures({"<key>": <value>}, install_id),
-- which records that this user (else this install) saw the value, once a day,
-- and remote_config_experiment_results counts them (service_role only). The
-- client sends the install id, so exposures can be forged: they count who saw
-- what for a decision, they prove nothing. Only a value the parameter can have
-- (its default or a conditional value) is kept, and a unit logs at most 100
-- rows a day.
-- Exposures older than exposures_keep_days (remote_config_settings, default
-- 90) are deleted by remote_config_prune_exposures(), service_role only. Where
-- pg_cron exists this script schedules it daily as the job
-- 'remote_config_prune_exposures'; elsewhere call it yourself.
--
-- Who says what: platform, app_version and locale come from the context, which
-- is whatever the client sends, so a user can fake them. user, user_list, group
-- and signed_in read the JWT of the request (its sub), never the context, and
-- time reads the database clock. A rollout reads the JWT for a signed-in
-- user, and the context's install_id for everyone else, so a signed-out
-- client can choose its own bucket. An "in" list holds strings only, and a
-- context value that is not a JSON string never matches.
--
-- A rule that is not in this list, is built wrong, or sits in more than 32
-- nested all/any is false when evaluated, and a check on
-- remote_config_conditions refuses it on insert and update. When this script
-- finds such a rule already in the table, it stops, installs nothing and names
-- the conditions: fix or delete them, then run it again.
--
-- Time windows: now() crossing an "after" or a "before" changes what fetch
-- returns without any table changing, so fetch also returns next_change_at,
-- the nearest such instant after now() among all conditions (ISO 8601, UTC;
-- null when there is none). Apps that listen for updates fetch again then.
-- It says when something changes, never what.
--
-- Live updates: where the realtime schema exists with realtime.messages,
-- realtime.send and realtime.topic (Supabase projects have them), every
-- statement that changes one of these tables sends an empty private broadcast,
-- event 'changed' on topic 'remote_config'. Apps that listen fetch again; no
-- config travels over the socket. Clients can receive on that topic and cannot
-- send on it, so no one can fake the signal.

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

-- Added after the table, so that installs from before experiments get it too.
alter table public.remote_config_parameters add column if not exists experiment boolean not null default false;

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
-- Exposures
-- =============================================================================

-- Who saw which value of an experiment, once a day. No foreign key: deleting
-- a parameter keeps its results. Not a config table: no history and no live
-- updates, since apps write to it.
create table if not exists public.remote_config_exposures (
  id            bigint generated always as identity primary key,
  parameter_key text not null,
  value         jsonb not null,
  -- The signed-in user, else the install id.
  unit          text not null,
  seen_on       date not null default (now() at time zone 'UTC')::date,
  seen_at       timestamptz not null default now()
);

-- Once per unit, value and day. The md5 of the value, not the value: a btree
-- entry cannot hold more than about 2.7 KB, which a json value can. Installs
-- from before this have the key as a constraint on the value itself.
alter table public.remote_config_exposures
  drop constraint if exists remote_config_exposures_parameter_key_value_unit_seen_on_key;
create unique index if not exists remote_config_exposures_once_idx
  on public.remote_config_exposures (parameter_key, md5(value::text), unit, seen_on);

alter table public.remote_config_exposures enable row level security;
-- Apps write through remote_config_log_exposures. service_role reads the
-- results and deletes old rows, and does no more.
revoke all on table public.remote_config_exposures from public, anon, authenticated, service_role;
revoke all on sequence public.remote_config_exposures_id_seq from public, anon, authenticated, service_role;
grant select, delete on table public.remote_config_exposures to service_role;

-- Units and rows (a unit counts once a day) for each value of each
-- experiment. The caller's privileges apply, so it follows the table's.
create or replace view public.remote_config_experiment_results with (security_invoker = true) as
  select parameter_key, value, count(distinct unit) as units, count(*) as exposures
    from public.remote_config_exposures
   group by parameter_key, value;
revoke all on table public.remote_config_experiment_results from public, anon, authenticated;
grant select on table public.remote_config_experiment_results to service_role;

-- Finds one unit's rows of a day, for the cap below.
create index if not exists remote_config_exposures_unit_idx on public.remote_config_exposures (unit, seen_on);

-- Records that this user saw these values: p_exposures is {"<key>": <value>,
-- ...}. Only keys of experiment parameters are kept, and only a value the
-- parameter can have: its default or one of its conditional values. The unit
-- is the signed-in user, else p_install_id; with neither, nothing is logged.
-- A unit counts once per value and day, and at most 100 rows a day: the rest
-- are skipped, not refused. More than 50 keys in a call is refused.
-- shortcut: calls of one unit that run at the same moment can pass the cap
-- together, by at most 50 rows each; there is no lock to take them in turn.
-- The same for 1 and 1.0: the filter below sees them as one value, the unique
-- index (on the text) does not, so only two calls that race can log both.
create or replace function public.remote_config_log_exposures(p_exposures jsonb, p_install_id text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_unit text := coalesce(public.remote_config_user_id(), nullif(p_install_id, ''));
begin
  if jsonb_typeof(p_exposures) is distinct from 'object' then
    raise exception 'exposures must be a JSON object' using errcode = '22023';
  elsif (select count(*) from jsonb_object_keys(p_exposures)) > 50 then
    raise exception 'at most 50 exposures per call' using errcode = '54000';
  end if;

  insert into public.remote_config_exposures (parameter_key, value, unit)
  select e.key, e.value, v_unit
    from jsonb_each(p_exposures) e
    join public.remote_config_parameters p on p.key = e.key and p.experiment
   where v_unit is not null
     and (p.default_value = e.value
          or exists (select from public.remote_config_conditional_values v
                      where v.parameter_key = p.key and v.value = e.value))
     -- Not the rows already logged today: they would use up the limit and insert nothing.
     and not exists (select from public.remote_config_exposures x
                      where x.unit = v_unit and x.parameter_key = e.key and x.value = e.value
                        and x.seen_on = (now() at time zone 'UTC')::date)
   limit greatest(100 - (select count(*) from public.remote_config_exposures x
                          where x.unit = v_unit and x.seen_on = (now() at time zone 'UTC')::date), 0)
  on conflict do nothing;
end;
$$;

-- =============================================================================
-- History tables
-- =============================================================================

-- One row: the config version and the retention setting.
create table if not exists public.remote_config_settings (
  singleton    boolean primary key default true check (singleton),
  version      bigint not null default 0,
  -- The transaction that made `version`: its other changes share it.
  version_txid bigint,
  -- How many versions the history keeps.
  history_keep integer not null default 100 check (history_keep >= 1)
);
insert into public.remote_config_settings default values on conflict do nothing;
-- How many days the exposures are kept, for remote_config_prune_exposures.
alter table public.remote_config_settings
  add column if not exists exposures_keep_days integer not null default 90 check (exposures_keep_days >= 1);

create table if not exists public.remote_config_history (
  id         bigint generated always as identity primary key,
  version    bigint not null,
  table_name text not null,
  operation  text not null check (operation in ('INSERT', 'UPDATE', 'DELETE')),
  old_row    jsonb,
  new_row    jsonb,
  changed_by text not null,
  changed_at timestamptz not null default now()
);
create index if not exists remote_config_history_version_idx on public.remote_config_history (version);

alter table public.remote_config_settings enable row level security;
alter table public.remote_config_history enable row level security;
-- service_role too, then only what it needs: nobody edits the version or the
-- history by hand, so rollback can trust them.
revoke all on table public.remote_config_settings, public.remote_config_history
  from public, anon, authenticated, service_role;
revoke all on sequence public.remote_config_history_id_seq from public, anon, authenticated, service_role;
grant select on table public.remote_config_settings, public.remote_config_history to service_role;
grant update (history_keep, exposures_keep_days) on table public.remote_config_settings to service_role;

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
  elsif v_op not in ('platform', 'app_version', 'locale', 'country', 'user', 'group', 'time', 'rollout')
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
  elsif v_op = 'rollout' then
    -- {"salt": "<text>", "percent": <0 to 100>}, both, and "from": <0 to
    -- percent> if you like. A case, not an and: the cast must not run on a
    -- number that is not one.
    return (select count(*) from jsonb_object_keys(v_arg)) = 2 + (v_arg ? 'from')::integer
       and coalesce(jsonb_typeof(v_arg -> 'salt') = 'string' and v_arg ->> 'salt' <> '', false)
       and case when jsonb_typeof(v_arg -> 'percent') = 'number'
                then (v_arg ->> 'percent')::numeric between 0 and 100 else false end
       and case when not v_arg ? 'from' then true
                when jsonb_typeof(v_arg -> 'from') = 'number' and jsonb_typeof(v_arg -> 'percent') = 'number'
                then (v_arg ->> 'from')::numeric between 0 and (v_arg ->> 'percent')::numeric else false end;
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

-- The signed-in user's id: the "sub" of the request's JWT, as text, or null
-- when nobody is signed in. Read like Supabase's auth.uid() reads it, but not
-- cast to uuid, which raises for the ids of third-party providers (Clerk,
-- Auth0, Firebase) and custom JWTs, and without the auth schema, which plain
-- Postgres has not. Never raises: claims that are not JSON are no one.
create or replace function public.remote_config_user_id()
returns text
language plpgsql
stable
set search_path = ''
as $$
begin
  return coalesce(nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', ''),
                  nullif(current_setting('request.jwt.claim.sub', true), ''));
exception when others then
  return null;
end;
$$;

-- The groups of a user, for the "group" rules: the app replaces it (see the
-- header). Created only when missing, so running this again keeps the app's.
do $$
begin
  if to_regprocedure('public.remote_config_user_groups(text)') is null then
    create function public.remote_config_user_groups(p_user_id text)
    returns text[]
    language sql
    stable
    set search_path = ''
    as $fn$ select '{}'::text[] $fn$;
  end if;
end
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
  v_bucket bigint;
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
                     when 'locale' then 'locale' when 'country' then 'locale'
                     when 'rollout' then 'install_id' end;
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
      v_have := array[lower(public.remote_config_user_id())];
    when 'user_list' then
      -- user_id is a uuid: an id of another shape is in no list. A case, not
      -- a cast, so that the cast never runs on it and the key index applies.
      v_text := public.remote_config_user_id();
      return exists (select from public.remote_config_user_lists
                      where list = v_arg #>> '{}'
                        and user_id = case when v_text ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                                           then v_text::uuid end);
    when 'group' then
      v_text := public.remote_config_user_id();
      if v_text is null then
        return false;
      end if;
      -- The app's code: an error in it must not fail the fetch.
      begin
        v_have := array(select lower(g) from unnest(public.remote_config_user_groups(v_text)) g);
      exception when others then
        raise warning 'remote_config_user_groups failed: %', sqlerrm;
        return false;
      end;
    when 'signed_in' then
      return (public.remote_config_user_id() is not null) = (v_arg = 'true');
    when 'time' then
      -- A missing bound is null here, which is no bound.
      return coalesce(now() >= public.remote_config_parse_time(v_arg ->> 'after'), true)
         and coalesce(now() < public.remote_config_parse_time(v_arg ->> 'before'), true);
    when 'rollout' then
      -- The signed-in user, never the context's word for it; an empty
      -- install_id is no id. null || ... is null, so no id is false.
      v_text := coalesce(public.remote_config_user_id(), nullif(v_text, ''));
      v_bucket := ('x' || left(md5((v_arg ->> 'salt') || ':' || v_text), 8))::bit(32)::bigint % 10000;
      return coalesce(
        v_bucket >= coalesce((v_arg ->> 'from')::numeric, 0) * 100
          and v_bucket < (v_arg ->> 'percent')::numeric * 100,
        false);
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

-- {"values": {key: value, ...}, "version": n, "next_change_at": t,
-- "experiments": [key, ...]} for every parameter: the value of the
-- highest-priority matching condition that has one, else the default ({}
-- without parameters), the config version they belong to, the nearest "time"
-- bound still to come (see the header), and the sorted keys of the parameters
-- that are experiments. The map is wrapped so fields added next to "values"
-- never collide with a parameter key.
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
  select jsonb_build_object(
           'values', coalesce(jsonb_object_agg(p.key, coalesce(
             (select v.value
                from public.remote_config_conditional_values v
                join matched m on m.name = v.condition_name
               where v.parameter_key = p.key
               order by m.priority desc
               limit 1),
             p.default_value)), '{}'),
           'version', (select s.version from public.remote_config_settings s),
           -- "time" bounds sit under any depth of all/any, so look for the key
           -- everywhere (lax mode repeats some hits, which min ignores).
           'next_change_at', (select to_char(min(t) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
                                from (select public.remote_config_parse_time(b #>> '{}') as t
                                        from public.remote_config_conditions c,
                                             jsonb_path_query(c.rule, '$.**."time".*') b) bounds
                               where t > now()),
           'experiments', coalesce(jsonb_agg(p.key order by p.key collate "C") filter (where p.experiment), '[]'))
    from public.remote_config_parameters p;
$$;

-- =============================================================================
-- History and rollback
-- =============================================================================

-- Deletes the history of all but the last history_keep versions and returns
-- how many rows went. Every change runs it, so the history stays small
-- without a scheduler; call it by hand after lowering history_keep.
create or replace function public.remote_config_prune_history()
returns bigint
language sql
security definer
set search_path = ''
as $$
  with gone as (
    delete from public.remote_config_history h
     using public.remote_config_settings s
     where h.version <= s.version - s.history_keep
    returning 1)
  select count(*) from gone
$$;

-- Deletes the exposures seen more than exposures_keep_days days ago (UTC
-- days) and returns how many rows went. Scheduled daily where pg_cron exists
-- (see the end of this script); elsewhere, call it yourself.
create or replace function public.remote_config_prune_exposures()
returns bigint
language sql
security definer
set search_path = ''
as $$
  with gone as (
    delete from public.remote_config_exposures e
     using public.remote_config_settings s
     where e.seen_on < (now() at time zone 'UTC')::date - s.exposures_keep_days
    returning 1)
  select count(*) from gone
$$;

-- The trigger function, for two triggers on each recorded table: a row
-- trigger that writes one history row per changed row, and a statement trigger
-- that locks the version row first. It is security definer so that nobody else
-- needs access to the history, which makes current_user the owner here: the
-- caller is the role setting (what PostgREST sets, kept through security
-- definer calls), else the login role.
-- UTC: to_jsonb writes a timestamptz in the session's time zone, and rollback
-- matches the copies by their text, so one instant must always be one text.
create or replace function public.remote_config_record_history()
returns trigger
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  v_version bigint;
begin
  -- Before the statement locks any row: every writer takes the version row
  -- first, then its rows. The other order (rows, then the version row in the
  -- row trigger) deadlocks two transactions that change the same rows in
  -- another order, and has rollback wait on a writer that waits on it.
  if tg_level = 'STATEMENT' then
    perform from public.remote_config_settings for update;
    return null;
  end if;

  -- An update that changes nothing is not a version: it would make
  -- "undo the last change" undo nothing.
  if tg_op = 'UPDATE' and to_jsonb(old) = to_jsonb(new) then
    return null;
  end if;

  -- The first change of a transaction makes the next version and prunes, the
  -- others share it. The statement trigger holds this row's lock already. Not
  -- an update per changed row: each leaves a dead copy of the settings row that
  -- the next one reads past, so a bulk insert would take quadratic time.
  update public.remote_config_settings
     set version = version + 1, version_txid = txid_current()
   where version_txid is distinct from txid_current()
  returning version into v_version;
  if found then
    perform public.remote_config_prune_history();
  else
    select version into v_version from public.remote_config_settings;
  end if;

  insert into public.remote_config_history (version, table_name, operation, old_row, new_row, changed_by)
  values (v_version, tg_table_name, tg_op, to_jsonb(old), to_jsonb(new),
          coalesce(public.remote_config_user_id(), nullif(current_setting('role'), 'none'), session_user));
  return null;
end;
$$;

create or replace trigger remote_config_lock before insert or update or delete
  on public.remote_config_parameters for each statement execute function public.remote_config_record_history();
create or replace trigger remote_config_lock before insert or update or delete
  on public.remote_config_conditions for each statement execute function public.remote_config_record_history();
create or replace trigger remote_config_lock before insert or update or delete
  on public.remote_config_conditional_values for each statement execute function public.remote_config_record_history();
create or replace trigger remote_config_lock before insert or update or delete
  on public.remote_config_user_lists for each statement execute function public.remote_config_record_history();
create or replace trigger remote_config_history after insert or update or delete
  on public.remote_config_parameters for each row execute function public.remote_config_record_history();
create or replace trigger remote_config_history after insert or update or delete
  on public.remote_config_conditions for each row execute function public.remote_config_record_history();
create or replace trigger remote_config_history after insert or update or delete
  on public.remote_config_conditional_values for each row execute function public.remote_config_record_history();
create or replace trigger remote_config_history after insert or update or delete
  on public.remote_config_user_lists for each row execute function public.remote_config_record_history();

-- Restores the recorded tables to how they were after p_version and returns
-- the new version (the current one if there was nothing to undo).
--
-- The history holds each changed row as an old and a new copy, so the net of
-- the changes after p_version, per table, is the rows to remove (more new
-- than old copies) and the rows to bring back (more old than new). The plan
-- is built first, because changing the tables writes to the history. Then:
--   1. delete the rows to remove, tables that reference others first;
--   2. upsert the rows to bring back, tables that reference others last.
-- A column added since is not in the older copies, and nothing says what the
-- old row had in it. So the copies count and the upsert writes only the
-- columns that every copy has: a row that changed before and after the column
-- came is still one row (its copies match on those columns), and the other
-- columns take their default on insert and stay as they are on update.
-- A generated column is left out too (it is computed again), and an identity
-- "always" column is written on insert only, with its old value.
-- A row that only changed is updated in place, not deleted and reinserted:
-- deleting a parent would cascade to children that did not change. The
-- exception is a table nothing references, where the row is reinserted so
-- that a parameter's type and its conditional values can change back
-- together. Priorities are unique at the end of each statement, so a swap
-- restores in one upsert.
create or replace function public.remote_config_rollback(p_version bigint)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_current bigint;
  v_floor   bigint;
  v_plan    jsonb;
  v_t       record;
begin
  -- Wait for transactions changing the config, and keep them out.
  select version into v_current from public.remote_config_settings for update;
  select coalesce(min(version) - 1, v_current) into v_floor from public.remote_config_history;
  if p_version is null or p_version not between v_floor and v_current then
    raise exception 'version % is not in the history (% to %)', p_version, v_floor, v_current
      using errcode = '22023';
  end if;

  with recursive
  copies as (
    select table_name, old_row as row_data, 1 as n
      from public.remote_config_history where version > p_version and old_row is not null
    union all
    select table_name, new_row, -1
      from public.remote_config_history where version > p_version and new_row is not null
  ),
  -- A table dropped since is left alone.
  changed as (
    select t.table_name, to_regclass(format('public.%I', t.table_name)) as rel
      from (select distinct table_name from copies) t
     where to_regclass(format('public.%I', t.table_name)) is not null
  ),
  -- The columns the table has now and every copy has a value for, less the
  -- generated ones, which are computed again.
  cols as (
    select c.table_name,
           (select array_agg(a.attname::text order by a.attnum)
              from pg_attribute a
             where a.attrelid = c.rel and a.attnum > 0 and not a.attisdropped and a.attgenerated = ''
               and not exists (select from copies x
                                where x.table_name = c.table_name and not x.row_data ? a.attname::text)) as cols
      from changed c
  ),
  net as (
    select u.table_name, u.row_data, sum(u.n) as n
      from (select x.table_name, x.n,
                   (select jsonb_object_agg(k, x.row_data -> k) from unnest(c.cols) k) as row_data
              from copies x join cols c on c.table_name = x.table_name) u
     group by u.table_name, u.row_data
    having sum(u.n) <> 0
  ),
  -- How many foreign keys deep a table is; the cap also ends a cycle.
  depth as (
    select rel, 0 as d from changed
    union all
    select f.conrelid, depth.d + 1
      from depth
      join pg_constraint f on f.contype = 'f' and f.confrelid = depth.rel and f.conrelid <> f.confrelid
     where f.conrelid in (select rel from changed) and depth.d < 8
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'rel', c.rel::text,
           'pk', (select string_agg(quote_ident(a.attname), ', ')
                    from pg_index i
                    join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey)
                   where i.indrelid = c.rel and i.indisprimary),
           'cols', (select string_agg(quote_ident(k), ', ') from cols l, unnest(l.cols) k where l.table_name = c.table_name),
           -- An identity "always" column takes no value in an update.
           'sets', (select string_agg(format('%1$I = excluded.%1$I', a.attname), ', ' order by a.attnum)
                      from cols l, pg_attribute a
                     where l.table_name = c.table_name and a.attrelid = c.rel
                       and a.attname::text = any (l.cols) and a.attidentity <> 'a'),
           'leaf', not exists (select from pg_constraint r where r.contype = 'f' and r.confrelid = c.rel),
           'remove', (select coalesce(jsonb_agg(n.row_data), '[]') from net n
                       where n.table_name = c.table_name and n.n < 0),
           'restore', (select coalesce(jsonb_agg(n.row_data), '[]') from net n
                        where n.table_name = c.table_name and n.n > 0))
         order by (select max(d.d) from depth d where d.rel = c.rel)), '[]')
    into v_plan
    from changed c;

  if jsonb_array_length(v_plan) = 0 then
    return v_current;
  end if;

  -- The rollback is a version of its own, even after changes in this transaction.
  update public.remote_config_settings set version_txid = null;

  for v_t in select e, ord from jsonb_array_elements(v_plan) with ordinality t(e, ord) order by ord desc loop
    execute format(
      'delete from %1$s where (%2$s) in (select %2$s from jsonb_populate_recordset(null::%1$s, $1))
         and ($3 or (%2$s) not in (select %2$s from jsonb_populate_recordset(null::%1$s, $2)))',
      v_t.e ->> 'rel', v_t.e ->> 'pk')
      using v_t.e -> 'remove', v_t.e -> 'restore', (v_t.e ->> 'leaf')::boolean;
  end loop;

  for v_t in select e, ord from jsonb_array_elements(v_plan) with ordinality t(e, ord) order by ord loop
    -- overriding system value: an identity "always" column gets its old value back.
    execute format(
      'insert into %1$s (%4$s) overriding system value select %4$s from jsonb_populate_recordset(null::%1$s, $1)
         on conflict (%2$s) %3$s',
      v_t.e ->> 'rel', v_t.e ->> 'pk', coalesce('do update set ' || (v_t.e ->> 'sets'), 'do nothing'), v_t.e ->> 'cols')
      using v_t.e -> 'restore';
  end loop;

  return (select version from public.remote_config_settings);
end;
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Older Supabase projects grant execute on new functions to anon,
-- authenticated and service_role by default, so revoking from public alone is
-- not enough. service_role too: the grants below give back what it needs, so
-- it has the same in a project with default grants and in one without.
revoke all on function
  public.remote_config_parse_version(text),
  public.remote_config_parse_time(text),
  public.remote_config_rule_valid(jsonb, integer),
  public.remote_config_user_id(),
  public.remote_config_user_groups(text),
  public.remote_config_rule_matches(jsonb, jsonb, integer),
  public.remote_config_fetch(jsonb),
  public.remote_config_log_exposures(jsonb, text),
  public.remote_config_record_history(),
  public.remote_config_prune_history(),
  public.remote_config_prune_exposures(),
  public.remote_config_rollback(bigint)
  from public, anon, authenticated, service_role;

-- service_role by name: it has none after the revoke. It needs the rule
-- check's functions: the check runs with the privileges of whoever writes a
-- condition. It needs no other function that only the database calls (the
-- rule evaluation, the user id and groups, the trigger function).
grant execute on function
  public.remote_config_parse_version(text),
  public.remote_config_parse_time(text),
  public.remote_config_rule_valid(jsonb, integer)
  to service_role;
grant execute on function public.remote_config_fetch(jsonb), public.remote_config_log_exposures(jsonb, text)
  to anon, authenticated, service_role;
-- Only server code may undo or prune.
grant execute on function public.remote_config_prune_history(), public.remote_config_prune_exposures(),
  public.remote_config_rollback(bigint) to service_role;

-- =============================================================================
-- Live updates
-- =============================================================================

-- Only where Supabase Realtime is installed, with what this uses: plain
-- Postgres has no realtime schema, and an older Realtime has the messages
-- table but not realtime.send, which would make every config write fail. Run
-- this script again after enabling it.
do $install$
declare
  v_table text;
begin
  if to_regclass('realtime.messages') is null
     or to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null
     or to_regprocedure('realtime.topic()') is null then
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
  revoke all on function public.remote_config_notify_changed() from public, anon, authenticated, service_role;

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

-- =============================================================================
-- Retention of exposures
-- =============================================================================

-- Only where pg_cron is installed: plain Postgres has no cron schema. Run this
-- script again after enabling it. The job has a fixed name and is replaced,
-- so running the script again never makes a second one.
do $install$
begin
  if to_regclass('cron.job') is null
     or to_regprocedure('cron.schedule(text,text,text)') is null
     or to_regprocedure('cron.unschedule(bigint)') is null then
    return;
  end if;

  perform cron.unschedule(jobid) from cron.job where jobname = 'remote_config_prune_exposures';
  perform cron.schedule('remote_config_prune_exposures', '23 3 * * *', 'select public.remote_config_prune_exposures()');
end
$install$;

commit;
