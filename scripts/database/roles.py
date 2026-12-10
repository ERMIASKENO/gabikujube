"""Offline plan or explicitly targeted PostgreSQL 16 role rollout. See docs/DATABASE-ROLES.md."""

import argparse
import ast
import os
import re
import stat
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# A tuple of columns grants column privileges only. None grants the table privilege.
ACCESS = {
    'users': {'runtime': {
        'accounts': {'SELECT': ('id', 'email', 'name', 'password_hash'),
                     'INSERT': ('id', 'email', 'name', 'password_hash')},
        'sign_in_attempts': {'SELECT': ('account_key', 'attempts', 'expires_at'),
                             'INSERT': ('account_key', 'attempts', 'expires_at'),
                             'UPDATE': ('attempts', 'expires_at'), 'DELETE': None}}},
    'inventory': {'runtime': {
        'stock': {'SELECT': ('sku', 'available'), 'UPDATE': ('available',)},
        'reservations': {'INSERT': ('order_id', 'sku', 'quantity')}},
        'reconcile': {'reservations': {'SELECT': ('created_at',)}}},
    'orders': {'runtime': {'orders': {
        'SELECT': ('order_id', 'user_id', 'status', 'total_cents', 'items', 'idempotency_key'),
        'INSERT': ('order_id', 'user_id', 'status', 'total_cents', 'items', 'idempotency_key'),
        'UPDATE': ('status', 'updated_at', 'idempotency_key')}}},
}
DATABASES = tuple(ACCESS)
ACTIONS = ('bootstrap', 'migrate', 'verify')
SCHEMA_FILES = {'users': 'users.sql', 'orders': 'orders.sql'}


def name(db, kind):
    return f'ss_{db}_{kind}'


def require(condition, message):
    return (f'DO $guard$ BEGIN IF ({condition}) IS NOT TRUE THEN '
            f"RAISE EXCEPTION '{message}'; END IF; END $guard$;")


def role_checks(db, kind):
    r = name(db, kind)
    marker = f'shopsphere/v1/{db}/{kind}'
    return require(f"SELECT rolcanlogin AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR "
                   f"rolreplication OR rolbypassrls) AND shobj_description(oid, 'pg_authid') = '{marker}' "
                   f"AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=roles.oid) "
                   f"FROM pg_roles roles WHERE rolname='{r}'", f'unexpected role or membership: {r}')


def fence(db, login):
    # Before creating even passwordless logins, require explicit DBA-reviewed PUBLIC isolation.
    return [require(f"current_database()='{db}' AND session_user='{login}' AND current_user=session_user "
                    "AND current_setting('server_version_num')::int BETWEEN 160000 AND 169999",
                    'wrong database, authenticated login or major version'),
            require("NOT EXISTS (SELECT FROM pg_database d CROSS JOIN LATERAL "
                    "aclexplode(coalesce(d.datacl,acldefault('d',d.datdba))) a "
                    "WHERE d.datname IN ('inventory','users','orders') AND a.grantee=0 "
                    "AND a.privilege_type IN ('CONNECT','TEMPORARY','CREATE'))",
                    'review PUBLIC database access on all three app databases first'),
            require("NOT EXISTS (SELECT FROM pg_namespace n CROSS JOIN LATERAL "
                    "aclexplode(coalesce(n.nspacl,acldefault('n',n.nspowner))) a "
                    "WHERE a.grantee=0 AND a.privilege_type='CREATE')", 'PUBLIC schema CREATE is unsafe')]


def bootstrap(db):
    mig = name(db, 'migrate')
    sql = []
    for kind in ('migrate', *ACCESS[db]):
        r = name(db, kind)
        sql += [f"DO $role$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='{r}') THEN "
                f'CREATE ROLE {r} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS; '
                f"COMMENT ON ROLE {r} IS 'shopsphere/v1/{db}/{kind}'; END IF; END $role$;",
                role_checks(db, kind), f'GRANT CONNECT ON DATABASE {db} TO {r};',
                f'GRANT USAGE ON SCHEMA public TO {r};',
                f'ALTER ROLE {r} IN DATABASE {db} SET search_path = public;']
    # shopadmin must retain access through rollback; never grant a workload the admin role.
    sql += [f'GRANT {mig} TO shopadmin WITH INHERIT TRUE, SET TRUE;',
            f'GRANT CREATE ON SCHEMA public TO {mig};']
    for table in sorted(ACCESS[db]['runtime']):
        sql += [f"DO $own$ DECLARE obj regclass := to_regclass('public.{table}'); BEGIN "
                f"IF obj IS NOT NULL THEN IF NOT EXISTS (SELECT FROM pg_class WHERE oid=obj "
                f"AND relkind='r' AND pg_get_userbyid(relowner) IN ('shopadmin','{mig}')) THEN "
                f"RAISE EXCEPTION 'unexpected relation or owner: {table}'; END IF; "
                f'ALTER TABLE public.{table} OWNER TO {mig}; END IF; END $own$;']
    return sql


def literals(path, names):
    result = {}
    for stmt in ast.parse(path.read_text()).body:
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1:
            target = stmt.targets[0]
            if isinstance(target, ast.Name) and target.id in names:
                result[target.id] = ast.literal_eval(stmt.value)
    return result


def schema(db, root):
    if db in SCHEMA_FILES:
        return [(Path(__file__).parent / SCHEMA_FILES[db]).read_text()]
    app = root / 'apps/inventory/app'
    ddl = literals(app / 'migrate.py', {'DDL'})['DDL']
    seed = literals(app / 'store.py', {'SEED'})['SEED']
    if not seed or not all(re.fullmatch(r'sku-[0-9]+', k) and type(v) is int and v >= 0 for k, v in seed.items()):
        raise ValueError('unexpected inventory seed format')
    return [s + ';' for s in ddl] + [
        f"INSERT INTO stock(sku,available) VALUES ('{k}',{v}) ON CONFLICT (sku) DO NOTHING;" for k, v in seed.items()]


def seqcheck():
    return require("pg_get_serial_sequence('public.reservations','id')='public.reservations_id_seq'",
                   'unexpected reservations sequence ownership')


def grants(db):
    sql = []
    for kind, tables in ACCESS[db].items():
        for table, rights in tables.items():
            for right, cols in rights.items():
                target = right + (f' ({", ".join(cols)})' if cols else '')
                sql.append(f'GRANT {target} ON public.{table} TO {name(db, kind)};')
    if db == 'inventory':
        sql += [seqcheck(), 'GRANT USAGE ON SEQUENCE public.reservations_id_seq TO ss_inventory_runtime;']
    return sql


def denied(statement):
    return (f'DO $deny$ BEGIN BEGIN {statement}; EXCEPTION WHEN insufficient_privilege THEN RETURN; END; '
            "RAISE EXCEPTION 'unexpected success of denied operation'; END $deny$;")


PROBES = {
    ('users', 'runtime'): (
        'SELECT id,email,name,password_hash FROM accounts WHERE false',
        'INSERT INTO accounts(id,email,name,password_hash) SELECT NULL::uuid,NULL,NULL,NULL WHERE false ON CONFLICT DO NOTHING',
        'INSERT INTO sign_in_attempts(account_key,attempts,expires_at) SELECT NULL,1,now() WHERE false ON CONFLICT (account_key) DO UPDATE SET attempts=sign_in_attempts.attempts+1,expires_at=excluded.expires_at RETURNING attempts,expires_at',
        'DELETE FROM sign_in_attempts WHERE false AND expires_at <= now()'),
    ('inventory', 'runtime'): (
        'SELECT available FROM stock WHERE false AND sku IS NOT NULL',
        'UPDATE stock SET available=available-1 WHERE false AND available>=1 AND sku IS NOT NULL',
        'INSERT INTO reservations(order_id,sku,quantity) SELECT NULL,NULL,1 WHERE false'),
    ('inventory', 'reconcile'): ('SELECT count(*) FROM reservations WHERE false AND created_at<now()',),
    ('orders', 'runtime'): (
        'INSERT INTO orders(order_id,user_id,status,total_cents,items,idempotency_key) SELECT NULL,NULL,NULL,0,NULL::jsonb,NULL WHERE false ON CONFLICT (idempotency_key) DO NOTHING',
        'SELECT order_id,user_id,status,total_cents,items FROM orders WHERE false AND idempotency_key IS NOT NULL',
        'UPDATE orders SET status=NULL,updated_at=now(),idempotency_key=NULL WHERE false AND order_id IS NOT NULL'),
}
FORBIDDEN = {('users', 'runtime'): 'DELETE FROM accounts WHERE false',
             ('orders', 'runtime'): 'DELETE FROM orders WHERE false',
             ('inventory', 'runtime'): 'DELETE FROM stock WHERE false',
             ('inventory', 'reconcile'): 'DELETE FROM reservations WHERE false'}


def verify(db, kind):
    sql = [require("NOT EXISTS (SELECT FROM pg_database WHERE datname IN ('inventory','users','orders') "
                   "AND datname<>current_database() AND has_database_privilege(current_user,oid,'CONNECT'))",
                   'can connect to another application database'),
           require("NOT has_database_privilege(current_user,current_database(),'CREATE,TEMP')", 'can create schemas or temporary objects')]
    if kind == 'migrate':
        sql += [require(f"SELECT relowner=current_user::regrole FROM pg_class WHERE oid='public.{t}'::regclass",
                        f'migrator does not own {t}') for t in ACCESS[db]['runtime']]
        return sql + ['CREATE TABLE public.ss_roles_migration_probe (id integer);',
                      'ALTER TABLE public.ss_roles_migration_probe ADD COLUMN checked boolean;']
    sql += [require("NOT EXISTS (SELECT FROM pg_namespace WHERE has_schema_privilege(current_user,oid,'CREATE'))",
                    'can create objects in a schema'),
            denied('CREATE TABLE public.ss_roles_ddl_probe (id integer)'), denied(FORBIDDEN[db, kind])]
    # Check effective ACLs, including PUBLIC, grant options, column-only grants and unknown future tables.
    expected = ACCESS[db][kind]
    rows = [(t, c, p) for t, rights in expected.items() for p, cols in rights.items() for c in (cols or ('*',))]
    vals = ','.join(f"('{t}','{c}','{p}')" for t, c, p in rows)
    sql += [require(f"NOT EXISTS (WITH policy(t,c,p) AS (VALUES {vals}) SELECT FROM pg_class r "
                    "JOIN pg_namespace n ON n.oid=r.relnamespace CROSS JOIN "
                    "unnest(ARRAY['SELECT','INSERT','UPDATE','REFERENCES','DELETE','TRUNCATE','TRIGGER']) priv(p) "
                    "WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND r.relkind IN ('r','p','v','m','f') AND ("
                    "(has_table_privilege(r.oid,priv.p) AND NOT EXISTS (SELECT FROM policy e WHERE n.nspname='public' AND e.t=r.relname AND e.c='*' AND e.p=priv.p)) "
                    "OR has_table_privilege(r.oid,priv.p||' WITH GRANT OPTION') OR EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid=r.oid "
                    "AND a.attnum>0 AND NOT a.attisdropped AND CASE WHEN priv.p IN ('SELECT','INSERT','UPDATE','REFERENCES') THEN "
                    "(has_column_privilege(r.oid,a.attnum,priv.p) AND NOT EXISTS (SELECT FROM policy e WHERE n.nspname='public' AND e.t=r.relname AND e.c IN (a.attname,'*') AND e.p=priv.p)) "
                    "OR has_column_privilege(r.oid,a.attnum,priv.p||' WITH GRANT OPTION') ELSE false END)))",
                    'unexpected effective table or column rights')]
    allowed_seq = "n.nspname='public' AND c.relname='reservations_id_seq' AND p='USAGE'" if (db, kind) == ('inventory', 'runtime') else 'false'
    sql += [require("NOT EXISTS (SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
                    "CROSS JOIN unnest(ARRAY['USAGE','SELECT','UPDATE']) priv(p) WHERE c.relkind='S' AND n.nspname !~ '^pg_' "
                    f"AND ((has_sequence_privilege(c.oid,p) <> ({allowed_seq})) OR has_sequence_privilege(c.oid,p||' WITH GRANT OPTION')))",
                    'unexpected effective sequence rights')]
    if db == 'inventory':
        sql.append(seqcheck())
    return sql + [s + ';' for s in PROBES[db, kind]]


def session(db, action, kind, root=ROOT):
    login = 'shopadmin' if action == 'bootstrap' else name(db, kind)
    sql = ['BEGIN;', "SET LOCAL lock_timeout='3s';", "SET LOCAL statement_timeout='30s';", 'SET LOCAL search_path=pg_catalog,public;']
    sql += fence(db, login)
    # Match the existing startup locks. Use public as the creation namespace; pg_catalog is implicitly searched first.
    lock = {'users': 7306001, 'orders': 7306002, 'inventory': 7306003}[db]
    sql += [f'SELECT pg_advisory_xact_lock({lock});', 'SET LOCAL search_path=public;']
    if action == 'bootstrap':
        sql += bootstrap(db)
    elif action == 'migrate':
        sql += [role_checks(db, k) for k in ('migrate', *ACCESS[db])]
        sql += schema(db, root) + grants(db)
    else:
        sql += [role_checks(db, kind), *verify(db, kind)]
    return login, '\n'.join(sql + ['ROLLBACK;' if action == 'verify' else 'COMMIT;', ''])


def connection(env, db, login, environ):
    rootcert = Path(environ.get('PGSSLROOTCERT', ''))
    passwd = Path(environ.get('PGPASSFILE', ''))
    if not rootcert.is_absolute() or not rootcert.is_file():
        raise ValueError('PGSSLROOTCERT must point to a trusted absolute CA bundle path')
    if (not passwd.is_absolute() or passwd.is_symlink() or not passwd.is_file()
            or passwd.stat().st_uid != os.getuid() or stat.S_IMODE(passwd.stat().st_mode) != 0o600):
        raise ValueError('PGPASSFILE must be an absolute, owner-only 0600 regular file')
    return {'PATH': environ.get('PATH', os.defpath), 'PGHOST': host(env), 'PGPORT': '5432',
            'PGDATABASE': db, 'PGUSER': login, 'PGPASSFILE': str(passwd), 'PGSSLMODE': 'verify-full',
            'PGSSLROOTCERT': str(rootcert), 'PGGSSENCMODE': 'disable', 'PGCONNECT_TIMEOUT': '5',
            'PGAPPNAME': 'shopsphere-role-rollout', 'LC_ALL': 'C'}


def host(env):
    return f'psql-shopsphere-{env}.postgres.database.azure.com'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=ACTIONS)
    parser.add_argument('environment', choices=('dev', 'staging'))
    parser.add_argument('database', choices=DATABASES)
    parser.add_argument('--execute-on', metavar='FQDN/DATABASE', help='otherwise only render SQL offline')
    a = parser.parse_args(argv)
    target = host(a.environment) + '/' + a.database
    if a.execute_on is not None and a.execute_on != target:
        parser.error('confirmation must match the exact permitted FQDN/database')
    kinds = ('migrate', *ACCESS[a.database]) if a.action == 'verify' else ('migrate',)
    for kind in kinds:
        login, sql = session(a.database, a.action, kind)
        if a.execute_on is None:
            print(f'-- {target} as {login}\n{sql}')
            continue
        subprocess.run(['psql', '-X', '-w', '-q', '-v', 'ON_ERROR_STOP=1'], input=sql, text=True,
                       env=connection(a.environment, a.database, login, os.environ), check=True,
                       stdout=subprocess.DEVNULL)
        print(f'{a.action} passed: {target} as {login}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as err:
        sys.exit(f'role rollout stopped: {err}')
