-- Tests for supabase/remote_config.sql on a plain Postgres. Run it with
-- tool/test_sql.sh, which runs it twice, each time in a new database: with
-- default_grants on, then off. The first part stands in for what a Supabase
-- project already has; it is not part of what users install.

set client_min_messages = warning;
\echo '== default grants:' :default_grants

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

-- Roles belong to the cluster: the second pass finds them already there.
select not exists (select from pg_roles where rolname = 'anon') as create_roles \gset
\if :create_roles
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
\endif

-- What an older Supabase project grants on new objects in public, so the
-- script's revokes are really exercised. New projects grant nothing, so the
-- pass without them exercises the script's own grants.
\if :default_grants
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
\endif

-- =============================================================================
-- Helpers
-- =============================================================================

create schema test;
grant usage on schema test to public;

-- Acts as p_role until the transaction ends.
create function test.act_as(p_role text) returns void language sql as $$
  select set_config('role', p_role, true)
$$;

create function test.expect_error(p_sql text, p_state text) returns void language plpgsql as $$
declare
  v_state text;
begin
  begin
    execute p_sql;
  exception when others then
    v_state := sqlstate;
  end;
  if v_state is distinct from p_state then
    raise exception 'expected % but got % from: %', p_state, coalesce(v_state, 'no error'), p_sql;
  end if;
end
$$;

-- {"platform": {"in": ["android"]}} inside p_levels nested all.
create function test.nested_rule(p_levels integer) returns jsonb language sql as $$
  select (repeat('{"all": [', p_levels) || '{"platform": {"in": ["android"]}}' || repeat(']}', p_levels))::jsonb
$$;

-- The config version now, remembered as p_name (plpgsql: the tables do not
-- exist yet), and read back by marked. Session settings, so that do blocks
-- can use what an earlier statement saw.
create function test.mark(p_name text) returns void language plpgsql as $$
begin
  perform set_config('test.' || p_name, (select version::text from public.remote_config_settings), false);
end
$$;
create function test.marked(p_name text) returns bigint language sql as $$
  select current_setting('test.' || p_name)::bigint
$$;

-- Every row of the three tables, in a fixed order.
create function test.snapshot() returns jsonb language plpgsql as $$
begin
  return jsonb_build_object(
    'parameters', (select jsonb_agg(to_jsonb(p) order by key) from public.remote_config_parameters p),
    'conditions', (select jsonb_agg(to_jsonb(c) order by name) from public.remote_config_conditions c),
    'values', (select jsonb_agg(to_jsonb(v) order by parameter_key, condition_name)
                 from public.remote_config_conditional_values v));
end
$$;

-- =============================================================================
-- The script, twice
-- =============================================================================

\echo '== install the script, then again over what an older install left'
\ir ../remote_config.sql
-- The rule function before p_depth, and the priority constraint before it was
-- deferrable.
create function public.remote_config_rule_matches(p_rule jsonb, p_context jsonb) returns boolean
  language sql as 'select false';
alter table public.remote_config_conditions
  drop constraint remote_config_conditions_priority_key,
  add constraint remote_config_conditions_priority_key unique (priority);
\ir ../remote_config.sql

do $$
begin
  assert (select count(*) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'remote\_config\_%') = 5,
         'five functions, no duplicates';
  assert (select bool_and(relrowsecurity) from pg_class
           where oid in ('public.remote_config_parameters'::regclass,
                         'public.remote_config_conditions'::regclass,
                         'public.remote_config_conditional_values'::regclass,
                         'public.remote_config_settings'::regclass,
                         'public.remote_config_history'::regclass)),
         'RLS on every table';
  assert (select count(*) from pg_policies where tablename like 'remote\_config\_%') = 0,
         'no policies';
  assert (select count(*) from pg_trigger where tgname = 'remote_config_history' and not tgisinternal) = 3,
         'one history trigger on each config table, no duplicates';
  assert public.remote_config_fetch() = '{"values": {}, "version": 0}',
         'no parameters yet: an empty values object, and nothing has changed';
  assert (select count(*) from public.remote_config_settings where history_keep = 100) = 1, 'one settings row, keeping 100';
end
$$;

-- =============================================================================
-- Data
-- =============================================================================

insert into public.remote_config_parameters (key, value_type, default_value, description) values
  ('welcome_text', 'string',  '"Hello"',           'Home screen title'),
  ('max_items',    'number',  '10',                'Items per page'),
  ('new_ui',       'boolean', 'false',             'The redesigned home'),
  ('theme',        'json',    '{"color": "blue"}', 'Colors');

insert into public.remote_config_conditions (name, priority, rule) values
  ('android', 10, '{"platform": {"in": ["android"]}}'),
  ('mobile',   5, '{"any": [{"platform": {"in": ["android"]}}, {"platform": {"in": ["ios"]}}]}'),
  -- An operator this version does not know yet, with the highest priority.
  ('future',  20, '{"app_version": {">=": "2.0.0"}}');

insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
  ('welcome_text', 'android', 'string',  '"Hello, Android"'),
  ('welcome_text', 'mobile',  'string',  '"Hello, mobile"'),
  ('welcome_text', 'future',  'string',  '"Hello, future"'),
  ('max_items',    'mobile',  'number',  '20'),
  ('new_ui',       'future',  'boolean', 'true');

-- =============================================================================
-- Fetch
-- =============================================================================

\echo '== nothing matches: every parameter gets its default'
do $$
declare
  v_defaults jsonb := '{"welcome_text": "Hello", "max_items": 10, "new_ui": false, "theme": {"color": "blue"}}';
begin
  assert public.remote_config_fetch('{"platform": "web"}') -> 'values' = v_defaults, 'web gets the defaults';
  assert public.remote_config_fetch() -> 'values' = v_defaults, 'no context gets the defaults';
  assert public.remote_config_fetch(null) -> 'values' = v_defaults, 'a null context gets the defaults';
  assert public.remote_config_fetch('"android"') -> 'values' = v_defaults, 'a context that is not an object gets the defaults';
  assert public.remote_config_fetch('{"platform": "Android"}') -> 'values' = v_defaults, 'platforms are compared exactly';
end
$$;

\echo '== the highest-priority matching condition with a value wins'
do $$
begin
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values'
           = '{"welcome_text": "Hello, Android", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}',
         'android: its own condition beats mobile, and mobile still gives max_items';
  assert public.remote_config_fetch('{"platform": "ios"}') -> 'values'
           = '{"welcome_text": "Hello, mobile", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}',
         'ios matches mobile only';

  -- A swap: priority is unique at the end of the statement, not row by row.
  update public.remote_config_conditions set priority = case name when 'android' then 5 else 10 end
   where name in ('android', 'mobile');
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, mobile',
         'swapped below mobile, android loses to it';
  update public.remote_config_conditions set priority = case name when 'android' then 10 else 5 end
   where name in ('android', 'mobile');
  perform test.expect_error($q$update public.remote_config_conditions set priority = 5 where name = 'android'$q$, '23505');
end
$$;

\echo '== an unknown operator never matches, even with the highest priority'
do $$
begin
  assert public.remote_config_fetch('{"platform": "android", "app_version": "9.9.9"}') -> 'values' -> 'new_ui' = 'false',
         'new_ui keeps its default';
end
$$;

-- =============================================================================
-- Rules
-- =============================================================================

\echo '== rules: all, any, platform in, and everything else is false'
do $$
declare
  v_ctx     jsonb := '{"platform": "android"}';
  v_android jsonb := '{"platform": {"in": ["android"]}}';
  v_ios     jsonb := '{"platform": {"in": ["ios"]}}';
  v_unknown jsonb := '{"country": {"in": ["BR"]}}';
begin
  assert public.remote_config_rule_matches(v_android, v_ctx), 'platform in';
  assert not public.remote_config_rule_matches(v_ios, v_ctx), 'platform not in';
  assert public.remote_config_rule_matches('{"platform": {"in": ["ios", "android"]}}', v_ctx), 'one of several';

  assert public.remote_config_rule_matches(jsonb_build_object('all', jsonb_build_array(v_android, v_android)), v_ctx),
         'all, every one matches';
  assert not public.remote_config_rule_matches(jsonb_build_object('all', jsonb_build_array(v_android, v_ios)), v_ctx),
         'all, one does not';
  assert public.remote_config_rule_matches(jsonb_build_object('any', jsonb_build_array(v_ios, v_android)), v_ctx),
         'any, one matches';
  assert not public.remote_config_rule_matches(jsonb_build_object('any', jsonb_build_array(v_ios, v_ios)), v_ctx),
         'any, none does';
  assert public.remote_config_rule_matches('{"all": []}', v_ctx), 'an empty all matches';
  assert not public.remote_config_rule_matches('{"any": []}', v_ctx), 'an empty any does not';
  assert public.remote_config_rule_matches(
           jsonb_build_object('all', jsonb_build_array(jsonb_build_object('any', jsonb_build_array(v_ios, v_android)))), v_ctx),
         'nested';

  -- Fails closed.
  assert not public.remote_config_rule_matches(v_unknown, v_ctx), 'an unknown operator';
  assert not public.remote_config_rule_matches(jsonb_build_object('all', jsonb_build_array(v_android, v_unknown)), v_ctx),
         'an unknown operator inside all';
  assert public.remote_config_rule_matches(jsonb_build_object('any', jsonb_build_array(v_unknown, v_android)), v_ctx),
         'an unknown operator inside any is one false branch';
  assert not public.remote_config_rule_matches('{"platform": {"not_in": ["ios"]}}', v_ctx), 'an unknown comparison';
  assert not public.remote_config_rule_matches('{"platform": {"in": ["android"], "x": 1}}', v_ctx), 'an extra comparison';
  assert not public.remote_config_rule_matches('{"platform": {"in": ["android"]}, "x": 1}', v_ctx), 'two operators';
  assert not public.remote_config_rule_matches('{"platform": {"in": "android"}}', v_ctx), 'in a string';
  assert not public.remote_config_rule_matches('{"platform": {"in": {"android": 1}}}', v_ctx), 'in an object';
  assert not public.remote_config_rule_matches('{"platform": ["android"]}', v_ctx), 'platform without in';
  assert not public.remote_config_rule_matches('{"all": {"platform": {"in": ["android"]}}}', v_ctx), 'all of an object';
  assert not public.remote_config_rule_matches('{}', v_ctx), 'an empty object';
  assert not public.remote_config_rule_matches('[]', v_ctx), 'an array';
  assert not public.remote_config_rule_matches('"android"', v_ctx), 'a string';
  assert not public.remote_config_rule_matches('null', v_ctx), 'json null';
  assert not public.remote_config_rule_matches(null, v_ctx), 'sql null';
  assert not public.remote_config_rule_matches(v_android, '{}'), 'no platform in the context';
  assert not public.remote_config_rule_matches(v_android, null), 'no context';
end
$$;

\echo '== a rule nested too deep is false, and fails only its own condition'
do $$
declare
  v_ctx jsonb := '{"platform": "android"}';
begin
  assert public.remote_config_rule_matches(test.nested_rule(32), v_ctx), '32 levels';
  assert not public.remote_config_rule_matches(test.nested_rule(33), v_ctx), '33 levels';
  assert not public.remote_config_rule_matches(test.nested_rule(1000), v_ctx), '1000 levels, no stack overflow';

  insert into public.remote_config_conditions (name, priority, rule) values ('deep', 30, test.nested_rule(1000));
  insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
    values ('welcome_text', 'deep', 'string', '"Hello, deep"');
  assert public.remote_config_fetch(v_ctx) -> 'values' ->> 'welcome_text' = 'Hello, Android',
         'the deep condition is false, the others still match';
  delete from public.remote_config_conditions where name = 'deep';
end
$$;

-- =============================================================================
-- Types
-- =============================================================================

\echo '== a value that does not fit the parameter''s type is refused'
do $$
begin
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'string', '1')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'number', '"1"')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'boolean', 'null')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'json', '"{}"')$q$, '23514');
  perform test.expect_error($q$insert into public.remote_config_parameters (key, value_type, default_value)
                               values ('x', 'date', '"2026-01-01"')$q$, '23514');

  -- A conditional value with the parameter's type, but a value of another.
  perform test.expect_error($q$insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
                               values ('max_items', 'android', 'number', '"20"')$q$, '23514');
  -- A conditional value that claims another type than its parameter's.
  perform test.expect_error($q$insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
                               values ('max_items', 'android', 'string', '"20"')$q$, '23503');
  -- Changing a parameter's type cascades to its conditional values, which no longer fit.
  perform test.expect_error($q$update public.remote_config_parameters
                                  set value_type = 'number', default_value = '0' where key = 'welcome_text'$q$, '23514');
  perform test.expect_error($q$update public.remote_config_conditional_values
                                  set value = 'true' where parameter_key = 'max_items'$q$, '23514');

  insert into public.remote_config_parameters (key, value_type, default_value) values ('banner', 'json', '[1, 2]');
  update public.remote_config_parameters set value_type = 'string', default_value = '"on"' where key = 'banner';
  assert (select default_value from public.remote_config_parameters where key = 'banner') = '"on"',
         'a type change without conditional values goes through';
  delete from public.remote_config_parameters where key = 'banner';
end
$$;

-- =============================================================================
-- History
-- =============================================================================

\echo '== one transaction is one version, with a history row for each changed row'
select test.mark('a') \gset
begin;
insert into public.remote_config_parameters (key, value_type, default_value) values ('h_param', 'string', '"a"');
insert into public.remote_config_conditions (name, priority, rule) values ('h_cond', 77, '{"all": []}');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('h_param', 'h_cond', 'string', '"b"');
commit;
do $$
declare
  v_version bigint := test.marked('a') + 1;
begin
  assert (select version from public.remote_config_settings) = v_version, 'three inserts, one transaction: one version';
  assert (select array_agg(table_name order by id) from public.remote_config_history where version = v_version)
           = array['remote_config_parameters', 'remote_config_conditions', 'remote_config_conditional_values'],
         'a history row for each inserted row, in order';
  assert (select bool_and(operation = 'INSERT' and old_row is null and changed_by = 'postgres' and changed_at is not null)
            from public.remote_config_history where version = v_version),
         'inserts: no old row, the login role as author, a time';
  assert (select new_row from public.remote_config_history where version = v_version and table_name = 'remote_config_conditions')
           = (select to_jsonb(c) from public.remote_config_conditions c where name = 'h_cond'),
         'the new row, as jsonb';
  assert public.remote_config_fetch() -> 'version' = to_jsonb(v_version), 'fetch returns the version';
end
$$;

\echo '== updates and deletes, one version each; an update that changes nothing is none'
select test.mark('a') \gset
update public.remote_config_parameters set default_value = '"a2"', description = 'd' where key = 'h_param';
update public.remote_config_parameters set default_value = '"a2"' where key = 'h_param';
update public.remote_config_conditions set rule = '{"any": []}' where name = 'h_cond';
update public.remote_config_conditional_values set value = '"b2"' where parameter_key = 'h_param';
delete from public.remote_config_parameters where key = 'h_param';
delete from public.remote_config_conditions where name = 'h_cond';
do $$
declare
  v_a bigint := test.marked('a');
begin
  assert (select version from public.remote_config_settings) = v_a + 5, 'five changing transactions, the no-op is none';

  assert (select operation = 'UPDATE' and table_name = 'remote_config_parameters'
                 and old_row -> 'default_value' = '"a"' and new_row -> 'default_value' = '"a2"'
                 and old_row ->> 'description' = '' and new_row ->> 'description' = 'd'
                 and old_row - 'default_value' - 'description' = new_row - 'default_value' - 'description'
            from public.remote_config_history where version = v_a + 1),
         'an update keeps both rows, and changes only what changed';
  assert (select count(*) from public.remote_config_history where version = v_a + 2 and table_name = 'remote_config_conditions') = 1
     and (select count(*) from public.remote_config_history where version = v_a + 3 and table_name = 'remote_config_conditional_values') = 1,
         'one history row for each of the other updates';
  assert (select array_agg(table_name order by table_name) from public.remote_config_history where version = v_a + 4)
           = array['remote_config_conditional_values', 'remote_config_parameters'],
         'deleting a parameter records the conditional value that went with it, in the same version';
  assert (select bool_and(operation = 'DELETE' and new_row is null and old_row is not null)
            from public.remote_config_history where version >= v_a + 4),
         'deletes: the old row and no new one';
  assert (select old_row ->> 'name' from public.remote_config_history where version = v_a + 5) = 'h_cond', 'the deleted condition';
end
$$;

\echo '== a refused change leaves no version and no history'
select test.mark('a') \gset
do $$
begin
  perform test.expect_error($q$insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
                               values ('max_items', 'android', 'string', '"x"')$q$, '23503');
  perform test.expect_error($q$insert into public.remote_config_conditions (name, priority, rule)
                               values ('dup', 10, '{"all": []}')$q$, '23505');
end
$$;
do $$
begin
  assert (select version from public.remote_config_settings) = test.marked('a'), 'the version did not move';
  assert not exists (select from public.remote_config_history where version > test.marked('a')), 'no history rows';
end
$$;

\echo '== fetch returns the version beside the values, and nothing else'
do $$
declare
  v_fetch jsonb := public.remote_config_fetch('{"platform": "android"}');
begin
  assert (select array_agg(k order by k) from jsonb_object_keys(v_fetch) k) = array['values', 'version'], 'values and version';
  assert v_fetch -> 'version' = to_jsonb((select version from public.remote_config_settings)), 'the current version';
end
$$;

-- =============================================================================
-- Rollback
-- =============================================================================

\echo '== rollback restores parameters, conditions and conditional values exactly'
-- A parameter with a conditional value, for the type change below.
insert into public.remote_config_parameters (key, value_type, default_value) values ('mode', 'string', '"a"');
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('mode', 'mobile', 'string', '"b"');
select test.mark('s1'), set_config('test.snap1', test.snapshot()::text, false) as snap1 \gset

-- Parameters: change, add, delete (with its conditional values).
update public.remote_config_parameters set default_value = '"Howdy"', description = 'Changed' where key = 'welcome_text';
insert into public.remote_config_parameters (key, value_type, default_value) values ('extra', 'json', '[1, 2]');
delete from public.remote_config_parameters where key = 'max_items';
-- Conditions: swap two priorities, change a rule, add, delete (with its
-- conditional values), rename (the conditional values follow).
update public.remote_config_conditions set priority = case name when 'android' then 5 else 10 end
 where name in ('android', 'mobile');
update public.remote_config_conditions set rule = '{"all": []}' where name = 'mobile';
insert into public.remote_config_conditions (name, priority, rule) values ('ios', 7, '{"platform": {"in": ["ios"]}}');
delete from public.remote_config_conditions where name = 'future';
update public.remote_config_conditions set name = 'droid' where name = 'android';
-- Conditional values: add, change.
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('welcome_text', 'ios', 'string', '"Hello, iPhone"');
update public.remote_config_conditional_values set value = '"Hello, droid"' where condition_name = 'droid';
-- A parameter changes type with its conditional value, in one transaction.
begin;
delete from public.remote_config_conditional_values where parameter_key = 'mode';
update public.remote_config_parameters set value_type = 'number', default_value = '0' where key = 'mode';
insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
  values ('mode', 'mobile', 'number', '5');
commit;
select test.mark('s2'), set_config('test.snap2', test.snapshot()::text, false) as snap2 \gset

do $$
declare
  v_rows bigint := (select count(*) from public.remote_config_history);
  v_new  bigint;
begin
  assert test.snapshot() <> current_setting('test.snap1')::jsonb, 'the config did change';
  perform test.act_as('service_role');
  v_new := public.remote_config_rollback(test.marked('s1'));
  perform test.act_as('postgres');

  assert test.snapshot() = current_setting('test.snap1')::jsonb, 'every table is as it was at the version';
  assert v_new = test.marked('s2') + 1 and v_new = (select version from public.remote_config_settings),
         'the rollback is a new version';
  assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, Android',
         'and it fetches as it did';
  assert (select count(*) from public.remote_config_history where version <= test.marked('s2')) = v_rows,
         'history is never rewritten';
  assert (select count(*) > 0 and bool_and(changed_by = 'service_role')
            from public.remote_config_history where version = v_new),
         'the rollback is in the history, by whoever called it';
end
$$;

\echo '== rolling back to the version before the rollback undoes it'
do $$
declare
  v_new bigint;
begin
  perform test.act_as('service_role');
  v_new := public.remote_config_rollback(test.marked('s2'));
  perform test.act_as('postgres');

  assert test.snapshot() = current_setting('test.snap2')::jsonb, 'every table is as it was before the rollback';
  assert v_new = test.marked('s2') + 2, 'a version of its own';
  assert (select value_type from public.remote_config_parameters where key = 'mode') = 'number', 'the type change is back';
end
$$;

\echo '== nothing to undo is not a version; versions that do not exist are refused'
select test.mark('a') \gset
do $$
declare
  v_now bigint := test.marked('a');
begin
  perform test.act_as('service_role');
  assert public.remote_config_rollback(v_now) = v_now, 'rolling back to the current version returns it';
  perform test.expect_error(format('select public.remote_config_rollback(%s)', v_now + 1), '22023');
  perform test.expect_error('select public.remote_config_rollback(-1)', '22023');
  perform test.expect_error('select public.remote_config_rollback(null)', '22023');
  perform test.act_as('postgres');
  assert (select version from public.remote_config_settings) = v_now, 'no new version';
end
$$;

\echo '== version 0, before any change, is an empty config, and it comes back'
do $$
declare
  v_before jsonb := test.snapshot();
  v_now    bigint := (select version from public.remote_config_settings);
begin
  perform test.act_as('service_role');
  perform public.remote_config_rollback(0);
  perform test.act_as('postgres');
  assert (select count(*) from public.remote_config_parameters) + (select count(*) from public.remote_config_conditions)
         + (select count(*) from public.remote_config_conditional_values) = 0, 'every table is empty';
  assert public.remote_config_fetch() = jsonb_build_object('values', '{}'::jsonb, 'version', v_now + 1), 'fetch has no values';

  perform test.act_as('service_role');
  perform public.remote_config_rollback(v_now);
  perform test.act_as('postgres');
  assert test.snapshot() = v_before, 'and back';
end
$$;

\echo '== a rollback in a transaction that already changed the config is a version of its own'
select test.mark('a') \gset
begin;
update public.remote_config_parameters set description = 'before the rollback' where key = 'welcome_text';
select public.remote_config_rollback(test.marked('a')) as rolled \gset
commit;
do $$
begin
  assert (select description from public.remote_config_parameters where key = 'welcome_text') = 'Changed',
         'the change before it is undone too, back to what the version had';
  assert (select version from public.remote_config_settings) = test.marked('a') + 2, 'two versions: the change, then the rollback';
end
$$;

\echo '== a later table joins with one trigger, and rollback respects its foreign key'
-- No cascade: deleting a parameter needs its rows here gone first, and the
-- other way round when they come back.
create table public.remote_config_later (
  name          text primary key,
  parameter_key text not null references public.remote_config_parameters (key)
);
create trigger remote_config_history after insert or update or delete
  on public.remote_config_later for each row execute function public.remote_config_record_history();
insert into public.remote_config_parameters (key, value_type, default_value) values ('l_param', 'string', '"a"');
insert into public.remote_config_later values ('l1', 'l_param'), ('l2', 'welcome_text');
select test.mark('l'), set_config('test.snapl', (select jsonb_agg(to_jsonb(l) order by name)::text from public.remote_config_later l), false) as snapl \gset
delete from public.remote_config_later where name = 'l1';
delete from public.remote_config_parameters where key = 'l_param';
update public.remote_config_later set name = 'l2b' where name = 'l2';
insert into public.remote_config_parameters (key, value_type, default_value) values ('l_new', 'string', '"a"');
insert into public.remote_config_later values ('l3', 'l_new');
do $$
begin
  assert (select count(*) from public.remote_config_later) = 2, 'a delete, a rename and an insert later';
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('l'));
  perform test.act_as('postgres');
  assert (select jsonb_agg(to_jsonb(l) order by name) from public.remote_config_later l) = current_setting('test.snapl')::jsonb,
         'the child rows are back, after the parameter they reference';
  assert exists (select from public.remote_config_parameters where key = 'l_param')
     and not exists (select from public.remote_config_parameters where key = 'l_new'), 'and the parameters';
end
$$;
drop table public.remote_config_later;
delete from public.remote_config_parameters where key = 'l_param';

\echo '== back to the first state: the history of a dropped table is skipped'
do $$
begin
  perform test.act_as('service_role');
  perform public.remote_config_rollback(test.marked('s1'));
  perform test.act_as('postgres');
  assert test.snapshot() = current_setting('test.snap1')::jsonb, 'every table is as it was at the version';
end
$$;

-- =============================================================================
-- Retention
-- =============================================================================

\echo '== the history keeps the last history_keep versions'
do $$
begin
  perform test.act_as('service_role');
  update public.remote_config_settings set history_keep = 3;
  perform test.act_as('postgres');
end
$$;
select test.mark('r') \gset
update public.remote_config_parameters set description = 'r1' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r2' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r3' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r4' where key = 'welcome_text';
update public.remote_config_parameters set description = 'r5' where key = 'welcome_text';
do $$
declare
  v_r bigint := test.marked('r');
begin
  assert (select array_agg(distinct version order by version) from public.remote_config_history)
           = array[v_r + 3, v_r + 4, v_r + 5], 'only the last three versions are left';

  perform test.act_as('service_role');
  perform test.expect_error(format('select public.remote_config_rollback(%s)', v_r + 1), '22023');
  -- The oldest version still there is the one before the oldest kept.
  perform public.remote_config_rollback(v_r + 2);
  perform test.act_as('postgres');
  assert (select description from public.remote_config_parameters where key = 'welcome_text') = 'r2',
         'the oldest version kept can be restored';
end
$$;

\echo '== prune on demand applies a lower setting'
select test.mark('r') \gset
update public.remote_config_parameters set description = 'p1' where key = 'welcome_text';
do $$
declare
  v_rows  bigint := (select count(*) from public.remote_config_history);
  v_gone  bigint;
begin
  perform test.act_as('service_role');
  update public.remote_config_settings set history_keep = 1;
  assert (select count(*) from public.remote_config_history) = v_rows, 'lowering the setting alone prunes nothing';
  v_gone := public.remote_config_prune_history();
  assert v_gone > 0 and v_gone = v_rows - (select count(*) from public.remote_config_history), 'prune says how many it deleted';
  assert (select array_agg(distinct version) from public.remote_config_history) = array[test.marked('r') + 1],
         'only the last version is left';
  assert public.remote_config_prune_history() = 0, 'nothing more to prune';
  perform test.expect_error('update public.remote_config_settings set history_keep = 0', '23514');
  update public.remote_config_settings set history_keep = 100;
  perform test.act_as('postgres');
end
$$;

-- =============================================================================
-- Who changed it
-- =============================================================================

\echo '== auth.uid() when there is one, else the role that called'
-- The Supabase function, now: the trigger looks for it each time, so the
-- history above was written without it. An admin function, security definer,
-- like an RPC an app would write.
create schema auth;
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;
create function test.admin_set(p_description text) returns void language sql security definer as $$
  update public.remote_config_parameters set description = p_description where key = 'welcome_text'
$$;
do $$
begin
  perform test.act_as('authenticated');
  perform set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
  perform test.admin_set('by user');
  perform set_config('request.jwt.claim.sub', '', true);
  perform test.admin_set('by role');
  perform test.act_as('postgres');
  assert (select array_agg(changed_by order by id) from (select * from public.remote_config_history order by id desc limit 2) h)
           = array['11111111-1111-1111-1111-111111111111', 'authenticated'],
         'the user, else the role, even through a security definer function';
end
$$;

-- =============================================================================
-- Who may do what
-- =============================================================================

\echo '== anon and authenticated only fetch: the tables and the rule function are closed to them'
do $$
declare
  v_role text;
begin
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role);
    perform test.expect_error($q$select * from public.remote_config_parameters$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_conditions$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_conditional_values$q$, '42501');
    perform test.expect_error($q$insert into public.remote_config_conditions (name, priority, rule)
                                 values ('all', 99, '{"all": []}')$q$, '42501');
    perform test.expect_error($q$update public.remote_config_parameters set default_value = '"x"'$q$, '42501');
    perform test.expect_error($q$delete from public.remote_config_conditional_values$q$, '42501');
    perform test.expect_error($q$select public.remote_config_rule_matches('{}', '{}')$q$, '42501');
    -- The history, the version and what undoes or trims it.
    perform test.expect_error($q$select * from public.remote_config_history$q$, '42501');
    perform test.expect_error($q$select * from public.remote_config_settings$q$, '42501');
    perform test.expect_error($q$update public.remote_config_settings set history_keep = 1$q$, '42501');
    perform test.expect_error($q$delete from public.remote_config_history$q$, '42501');
    perform test.expect_error($q$select nextval('public.remote_config_history_id_seq')$q$, '42501');
    perform test.expect_error($q$select public.remote_config_rollback(0)$q$, '42501');
    perform test.expect_error($q$select public.remote_config_prune_history()$q$, '42501');
    perform test.expect_error($q$select public.remote_config_record_history()$q$, '42501');
    assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, Android',
           format('%s fetches the resolved values', v_role);
    assert public.remote_config_fetch() ->> 'version' is not null, format('%s fetches the version', v_role);
    perform test.act_as('postgres');
  end loop;
end
$$;

\echo '== service_role reads and writes the tables, and fetches'
do $$
begin
  perform test.act_as('service_role');
  perform from public.remote_config_parameters, public.remote_config_conditions, public.remote_config_conditional_values;
  insert into public.remote_config_parameters (key, value_type, default_value) values ('server', 'string', '"a"');
  insert into public.remote_config_conditions (name, priority, rule) values ('server', 99, '{"all": []}');
  insert into public.remote_config_conditional_values (parameter_key, condition_name, value_type, value)
    values ('server', 'server', 'string', '"b"');
  update public.remote_config_parameters set description = 'Server' where key = 'server';
  update public.remote_config_conditions set priority = 98 where name = 'server';
  update public.remote_config_conditional_values set value = '"c"' where condition_name = 'server';
  assert public.remote_config_fetch() -> 'values' ->> 'server' = 'c', 'service_role fetches';
  delete from public.remote_config_conditional_values where condition_name = 'server';
  delete from public.remote_config_conditions where name = 'server';
  delete from public.remote_config_parameters where key = 'server';

  -- The triggers write the history for a role that cannot touch it.
  assert (select bool_and(changed_by = 'service_role') from (select * from public.remote_config_history order by id desc limit 9) h),
         'its nine changes are in the history, by service_role';
  perform from public.remote_config_history, public.remote_config_settings;
  perform test.expect_error($q$insert into public.remote_config_history (version, table_name, operation, changed_by)
                               values (1, 'x', 'INSERT', 'me')$q$, '42501');
  perform test.expect_error($q$update public.remote_config_history set changed_by = 'me'$q$, '42501');
  perform test.expect_error($q$delete from public.remote_config_history$q$, '42501');
  perform test.expect_error($q$update public.remote_config_settings set version = 0$q$, '42501');
  perform test.expect_error($q$insert into public.remote_config_settings (singleton) values (false)$q$, '42501');
  perform test.act_as('postgres');
end
$$;

\echo 'All SQL tests passed.'
