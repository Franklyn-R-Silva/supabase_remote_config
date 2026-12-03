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
           where pronamespace = 'public'::regnamespace and proname like 'remote\_config\_%') = 2,
         'two functions, no duplicates';
  assert (select bool_and(relrowsecurity) from pg_class
           where oid in ('public.remote_config_parameters'::regclass,
                         'public.remote_config_conditions'::regclass,
                         'public.remote_config_conditional_values'::regclass)),
         'RLS on every table';
  assert (select count(*) from pg_policies where tablename like 'remote\_config\_%') = 0,
         'no policies';
  assert public.remote_config_fetch() = '{"values": {}}', 'no parameters yet: an empty values object';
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
  v_defaults jsonb := '{"values": {"welcome_text": "Hello", "max_items": 10, "new_ui": false, "theme": {"color": "blue"}}}';
begin
  assert public.remote_config_fetch('{"platform": "web"}') = v_defaults, 'web gets the defaults';
  assert public.remote_config_fetch() = v_defaults, 'no context gets the defaults';
  assert public.remote_config_fetch(null) = v_defaults, 'a null context gets the defaults';
  assert public.remote_config_fetch('"android"') = v_defaults, 'a context that is not an object gets the defaults';
  assert public.remote_config_fetch('{"platform": "Android"}') = v_defaults, 'platforms are compared exactly';
end
$$;

\echo '== the highest-priority matching condition with a value wins'
do $$
begin
  assert public.remote_config_fetch('{"platform": "android"}')
           = '{"values": {"welcome_text": "Hello, Android", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}}',
         'android: its own condition beats mobile, and mobile still gives max_items';
  assert public.remote_config_fetch('{"platform": "ios"}')
           = '{"values": {"welcome_text": "Hello, mobile", "max_items": 20, "new_ui": false, "theme": {"color": "blue"}}}',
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
    assert public.remote_config_fetch('{"platform": "android"}') -> 'values' ->> 'welcome_text' = 'Hello, Android',
           format('%s fetches the resolved values', v_role);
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
  perform test.act_as('postgres');
end
$$;

\echo 'All SQL tests passed.'
