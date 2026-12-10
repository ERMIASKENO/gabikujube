"""Offline tests; no database, cloud identity, psql, or test credentials required."""

import contextlib
import io
import re
import subprocess
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import roles


class SourceParity(unittest.TestCase):
    @staticmethod
    def ddl(source):
        # The source arrays contain no parameters/interpolation; preserve statement boundaries.
        return [re.sub(r'\s+', ' ', s).strip().lower() for s in source]

    def test_user_and_order_ddl_match_repository(self):
        sources = {'users': 'apps/user/src/store.js',
                   'orders': 'apps/order/src/main/java/com/shopsphere/order/JdbcOrderStore.java'}
        for db, path in sources.items():
            with self.subTest(db=db):
                source = (roles.ROOT / path).read_text()
                if db == 'users':
                    body = source.split('export const SCHEMA = [', 1)[1].split('];', 1)[0]
                    stmts = re.findall(r"[`'](CREATE .*?)[`']", body, re.S)
                else:
                    body = source.split(' SCHEMA = List.of(', 1)[1].split(');', 1)[0]
                    stmts = re.findall(r'"+\s*(CREATE .*?)\s*"+', body, re.S)
                text = roles.schema(db, roles.ROOT)[0]
                sql = [s for s in re.sub(r'--[^\n]*', '', text).split(';') if s.strip()]
                self.assertEqual(self.ddl(stmts), self.ddl(sql))

    def test_inventory_runs_repo_ddl_and_insert_only_seed(self):
        root = roles.ROOT / 'apps/inventory/app'
        ddl = roles.literals(root / 'migrate.py', {'DDL'})['DDL']
        seed = roles.literals(root / 'store.py', {'SEED'})['SEED']
        sql = roles.schema('inventory', roles.ROOT)
        self.assertEqual([s + ';' for s in ddl], sql[:len(ddl)])
        self.assertGreaterEqual(len(seed), 39)
        self.assertEqual(set(sql[len(ddl):]), {
            f"INSERT INTO stock(sku,available) VALUES ('{sku}',{qty}) ON CONFLICT (sku) DO NOTHING;"
            for sku, qty in seed.items()})


class Policy(unittest.TestCase):
    def test_inventory_job_is_not_the_runtime_or_owner(self):
        grants = '\n'.join(roles.grants('inventory'))
        self.assertIn('GRANT USAGE ON SEQUENCE public.reservations_id_seq TO ss_inventory_runtime;', grants)
        self.assertIn('GRANT INSERT (order_id, sku, quantity) ON public.reservations TO ss_inventory_runtime;', grants)
        self.assertIn('GRANT UPDATE (available) ON public.stock TO ss_inventory_runtime;', grants)
        reconcile = [s for s in grants.splitlines() if s.endswith(' TO ss_inventory_reconcile;')]
        self.assertEqual(['GRANT SELECT (created_at) ON public.reservations TO ss_inventory_reconcile;'], reconcile)
        self.assertNotIn('ON public.stock TO ss_inventory_migrate', grants)

    def test_only_signin_counters_can_be_deleted(self):
        rendered = [s for db in roles.DATABASES for s in roles.grants(db)]
        self.assertEqual([s for s in rendered if s.startswith('GRANT DELETE')],
                         ['GRANT DELETE ON public.sign_in_attempts TO ss_users_runtime;'])
        self.assertIn('GRANT UPDATE (status, updated_at, idempotency_key) ON public.orders TO ss_orders_runtime;', rendered)
        self.assertFalse(any('GRANT ALL' in s or 'DEFAULT PRIVILEGES' in s for s in rendered))

    def test_bootstrap_refuses_collisions_and_unknown_owners(self):
        for db in roles.DATABASES:
            login, sql = roles.session(db, 'bootstrap', 'migrate')
            self.assertEqual(login, 'shopadmin')
            self.assertLess(sql.index('review PUBLIC'), sql.index('CREATE ROLE'))
            self.assertIn("shobj_description(oid, 'pg_authid')", sql)
            self.assertIn('pg_auth_members WHERE member=roles.oid', sql)
            self.assertIn(f"IN ('shopadmin','ss_{db}_migrate')", sql)
            self.assertIn(f'GRANT ss_{db}_migrate TO shopadmin WITH INHERIT TRUE, SET TRUE;', sql)
            self.assertNotRegex(sql, r'(?i)\b(REVOKE|PASSWORD|DROP|REASSIGN OWNED)\b')
            self.assertTrue(sql.endswith('COMMIT;\n'))

    def test_verify_uses_real_login_and_only_rolls_back(self):
        for db in roles.DATABASES:
            for k in ('migrate', *roles.ACCESS[db]):
                login, sql = roles.session(db, 'verify', k)
                self.assertEqual(login, f'ss_{db}_{k}')
                self.assertIn(f"session_user='{login}'", sql)
                self.assertIn('can connect to another application database', sql)
                self.assertTrue(sql.endswith('ROLLBACK;\n'))
                if k == 'migrate':
                    self.assertIn('ALTER TABLE public.ss_roles_migration_probe', sql)
                else:
                    self.assertIn('EXCEPTION WHEN insufficient_privilege', sql)
                    self.assertNotIn('WHEN OTHERS', sql)
                    self.assertIn('unexpected effective table or column rights', sql)
                    self.assertIn(roles.FORBIDDEN[db, k], sql)
                    self.assertTrue(all('where false' in p.lower() for p in roles.PROBES[db, k]))
                    self.assertNotIn('nextval(', sql.lower())

    def test_migrations_use_legacy_locks_and_separate_logins(self):
        for db, lock in [('users', 7306001), ('orders', 7306002), ('inventory', 7306003)]:
            login, sql = roles.session(db, 'migrate', 'migrate')
            self.assertEqual(login, f'ss_{db}_migrate')
            self.assertIn(f'pg_advisory_xact_lock({lock})', sql)
            self.assertIn('CREATE TABLE IF NOT EXISTS', sql)
            self.assertTrue(sql.endswith('COMMIT;\n'))


class Runner(unittest.TestCase):
    def test_defaults_are_offline_and_prod_is_not_a_choice(self):
        with patch.object(subprocess, 'run') as invoked, contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            roles.main(['bootstrap', 'dev', 'users'])
            for args in (['bootstrap', 'prod', 'users'], ['verify', 'dev', 'postgres'],
                         ['migrate', 'dev', 'orders', '--execute-on', roles.host('staging') + '/orders']):
                with self.assertRaises(SystemExit):
                    roles.main(args)
            invoked.assert_not_called()

    def test_libpq_overrides_cannot_redirect_host_or_disable_tls(self):
        args = {'PGPASSFILE': '/private/fixture', 'PGSSLROOTCERT': '/private/ca', 'PGHOSTADDR': 'ignored',
                'PGOPTIONS': 'ignored', 'PGPASSWORD': 'not-forwarded', 'PGSERVICE': 'ignored', 'PGSSLMODE': 'disable'}
        with patch.object(Path, 'is_file', return_value=True), patch.object(Path, 'is_symlink', return_value=False), patch.object(Path, 'stat', return_value=SimpleNamespace(st_mode=0o100600, st_uid=roles.os.getuid())):
            env = roles.connection('staging', 'users', 'ss_users_runtime', args)
            self.assertEqual(env['PGHOST'], roles.host('staging'))
            self.assertEqual(env['PGSSLMODE'], 'verify-full')
            self.assertEqual(set(env).intersection({'PGHOSTADDR', 'PGOPTIONS', 'PGPASSWORD', 'PGSERVICE'}), set())
        with self.assertRaises(ValueError):
            roles.connection('dev', 'users', 'shopadmin', {})
        with patch.object(Path, 'is_file', return_value=True), patch.object(Path, 'is_symlink', return_value=False), patch.object(Path, 'stat', return_value=SimpleNamespace(st_mode=0o100644, st_uid=roles.os.getuid())):
            with self.assertRaises(ValueError):
                roles.connection('dev', 'users', 'shopadmin', args)

    def test_verifier_stops_at_first_failed_login(self):
        target = roles.host('staging') + '/inventory'
        with patch.object(roles, 'connection', side_effect=lambda e, d, u, env: {'PGUSER': u}), patch.object(subprocess, 'run', side_effect=[None, subprocess.CalledProcessError(3, 'psql')]) as run, contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(subprocess.CalledProcessError):
                roles.main(['verify', 'staging', 'inventory', '--execute-on', target])
            self.assertEqual([c.kwargs['env']['PGUSER'] for c in run.call_args_list], ['ss_inventory_migrate', 'ss_inventory_runtime'])
            for c in run.call_args_list:
                self.assertEqual(c.args[0], ['psql', '-X', '-w', '-q', '-v', 'ON_ERROR_STOP=1'])
                self.assertTrue(c.kwargs['check'])
                self.assertIn('ROLLBACK;', c.kwargs['input'])


if __name__ == '__main__':
    unittest.main()
