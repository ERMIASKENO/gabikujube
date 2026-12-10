"""Optional integration rehearsal in a new, networkless local container, never a supplied DB."""

import argparse
import re
import subprocess
import time

import roles


DOCKER = ['docker', '--host', 'unix:///var/run/docker.sock']


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--disposable-local-container', action='store_true', required=True)
    p.parse_args()
    cid = subprocess.check_output([*DOCKER, 'run', '--detach', '--rm', '--pull=never', '--network=none',
                                   '--mount', 'type=tmpfs,destination=/var/lib/postgresql/data',
                                   '-e', 'POSTGRES_HOST_AUTH_METHOD=trust', 'postgres:16'], text=True).strip()
    if not re.fullmatch('[a-f0-9]{64}', cid):
        raise RuntimeError('unexpected container id')

    def sql(db, user, script, error=None):
        cmd = [*DOCKER, 'exec', '-i', cid, 'psql', '-Xqw', '-v', 'ON_ERROR_STOP=1', '-U', user, '-d', db]
        got = subprocess.run(cmd, input=script, text=True, capture_output=True)
        if (error is None and got.returncode) or (error is not None and (not got.returncode or error not in got.stderr)):
            raise RuntimeError(f'{db}/{user}: {got.stderr or "expected rejection"}')
        return got.stdout

    def apply(db, action, kind):
        who, script = roles.session(db, action, kind)
        sql(db, who, script)

    try:
        for _ in range(60):
            if subprocess.run([*DOCKER, 'exec', cid, 'pg_isready', '-h', '127.0.0.1', '-U', 'postgres'],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                break
            time.sleep(1)
        else:
            raise RuntimeError('disposable PostgreSQL failed to start')
        sql('postgres', 'postgres', 'CREATE ROLE shopadmin LOGIN CREATEROLE CREATEDB;')
        for db in roles.DATABASES:
            sql('postgres', 'postgres', f'CREATE DATABASE {db} OWNER shopadmin;')
            sql(db, 'shopadmin', f'REVOKE ALL ON DATABASE {db} FROM PUBLIC;')
        for db in roles.DATABASES:
            # Reproduce the existing admin-owned objects, not just a greenfield schema.
            sql(db, 'shopadmin', '\n'.join(roles.schema(db, roles.ROOT)))
            if db == 'inventory':
                sql(db, 'shopadmin', "UPDATE stock SET available=2 WHERE sku='sku-1001';")
            for _ in range(2):
                apply(db, 'bootstrap', 'migrate')
                apply(db, 'migrate', 'migrate')
            for kind in ('migrate', *roles.ACCESS[db]):
                apply(db, 'verify', kind)
                for other in set(roles.DATABASES) - {db}:
                    sql(other, roles.name(db, kind), 'SELECT 1;', 'permission denied for database')
            # Legacy startup still works after adoption, with the original admin instead of a runtime role.
            sql(db, 'shopadmin', '\n'.join(roles.schema(db, roles.ROOT)))
        out = sql('inventory', 'ss_inventory_runtime', "SELECT available FROM stock WHERE sku='sku-1001';")
        if not re.search(r'^\s*2\s*$', out, re.M):
            raise AssertionError('migration reset live stock')
        sql('inventory', 'ss_inventory_migrate', 'GRANT INSERT ON stock TO ss_inventory_runtime;')
        who, probe = roles.session('inventory', 'verify', 'runtime')
        sql('inventory', who, probe, 'unexpected effective table or column rights')
        print('PostgreSQL 16 rehearsal passed')
    finally:
        subprocess.run([*DOCKER, 'rm', '-f', cid], check=True, stdout=subprocess.DEVNULL)


if __name__ == '__main__':
    main()
