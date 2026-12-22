#!/bin/sh
set -eu

: "${MRSK_BIN:?MRSK_BIN is required}"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

export HOME="$tmp/home"
export PSQL_LOG="$tmp/psql.log"
export PSQL_VERSIONS="$tmp/versions"
export PSQL_DATABASES="$tmp/databases"
unset DATABASE_URL
project="$tmp/example_project"
mkdir -p "$HOME/.mrsk" "$tmp/bin" "$project/main"

cat > "$tmp/bin/psql" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >> "$PSQL_LOG"
case "$*" in *_broken*|*busy*TEMPLATE*) echo 'ERROR:  source database is being accessed by other users' >&2; exit 1 ;; esac
case "$*" in *"SELECT version FROM schema_migrations"*) cat "$PSQL_VERSIONS" ;; esac
case "$*" in *"FROM pg_database"*) cat "$PSQL_DATABASES" ;; esac
EOF
chmod +x "$tmp/bin/psql"
cat > "$tmp/bin/pg_dump" <<'EOF'
#!/bin/sh
printf 'pg_dump %s\n' "$*" >> "$PSQL_LOG"
EOF
cat > "$tmp/bin/pg_restore" <<'EOF'
#!/bin/sh
printf 'pg_restore %s\n' "$*" >> "$PSQL_LOG"
case "$*" in *restorefail*) exit 1 ;; esac
EOF
chmod +x "$tmp/bin/pg_dump" "$tmp/bin/pg_restore"
ln -s "$MRSK_BIN" "$tmp/bin/mrsk"
PATH="$tmp/bin:$PATH"
export PATH

git -C "$project/main" init -q -b main
git -C "$project/main" config user.name Test
git -C "$project/main" config user.email test@example.com
printf '.env\n.env.test\ntmp/\n' > "$project/main/.gitignore"
printf 'KEY=value\nDATABASE_URL=postgresql://postgres:postgres@localhost:5400/app_development\n' \
    > "$project/main/.env"
mkdir -p "$project/main/bin" "$project/main/db/migrate"
cat > "$project/main/bin/rails" <<'EOF'
#!/bin/sh
echo "rails $@"
EOF
chmod +x "$project/main/bin/rails"
touch "$project/main/db/migrate/20260801000000_base.rb"
git -C "$project/main" add .gitignore bin/rails db/migrate
git -C "$project/main" commit -qm initial
git -C "$project/main" branch base
touch "$project/main/db/migrate/20260802000000_extra.rb"
git -C "$project/main" add db/migrate
git -C "$project/main" commit -qm extra
git -C "$project/main" branch feature/mig
git -C "$project/main" reset -q --hard base

cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$project/main"
main_branch: main
copy_files:
  - .env
EOF

"$MRSK_BIN" new --database feature/db
test -d "$project/feature-db"
grep -q '^DATABASE_URL=postgresql://postgres:postgres@localhost:5400/app_development_feature_db$' \
    "$project/feature-db/.env"
grep -q '^KEY=value$' "$project/feature-db/.env"
grep -q '^postgresql://postgres:postgres@localhost:5400/postgres$' "$PSQL_LOG"
grep -q 'CREATE DATABASE "app_development_feature_db" TEMPLATE "app_development"' "$PSQL_LOG"

test ! -e "$project/feature-db/tmp/mrsk-migrate.pid"

"$MRSK_BIN" new feature/plain
grep -q '^DATABASE_URL=postgresql://postgres:postgres@localhost:5400/app_development$' \
    "$project/feature-plain/.env"

"$MRSK_BIN" new -d feature/mig
test -d "$project/feature-mig"
i=0
while [ ! -f "$project/feature-mig/tmp/mrsk-migrate.status" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
done
test "$(cat "$project/feature-mig/tmp/mrsk-migrate.status")" = 0
grep -q 'rails db:migrate' "$project/feature-mig/tmp/mrsk-migrate.log"
"$MRSK_BIN" list > "$tmp/migrate-list.out"
grep 'feature-mig' "$tmp/migrate-list.out" | grep -q '\[migrated\]'
if grep 'feature-db' "$tmp/migrate-list.out" | grep -q 'migrat'; then
    echo "unexpected migration marker for feature-db" >&2
    exit 1
fi
"$MRSK_BIN" remove feature/mig
grep -q 'DROP DATABASE IF EXISTS "app_development_feature_mig"' "$PSQL_LOG"

"$MRSK_BIN" list > "$tmp/list.out"
grep 'feature-db' "$tmp/list.out" | grep -q '\[database: app_development_feature_db\]'
grep -q 'feature-plain' "$tmp/list.out"
if grep 'feature-plain' "$tmp/list.out" | grep -q 'database:'; then
    echo "unexpected database marker for feature-plain" >&2
    exit 1
fi

"$MRSK_BIN" remove feature/db
test ! -e "$project/feature-db"
grep -q 'DROP DATABASE IF EXISTS "app_development_feature_db"' "$PSQL_LOG"

"$MRSK_BIN" remove feature/plain
test ! -e "$project/feature-plain"
if grep -q 'feature_plain' "$PSQL_LOG"; then
    echo "unexpected psql call for feature-plain" >&2
    exit 1
fi

if "$MRSK_BIN" new -d feature/broken 2>"$tmp/broken.out"; then
    echo "expected failed database creation to fail" >&2
    exit 1
fi
grep -q 'being accessed by other users' "$tmp/broken.out"
grep -q 'rolled back' "$tmp/broken.out"
test ! -e "$project/feature-broken"
if git -C "$project/main" show-ref --verify --quiet refs/heads/feature/broken; then
    echo "expected new branch to be rolled back" >&2
    exit 1
fi

"$MRSK_BIN" new -d feature/busy 2>"$tmp/busy.out"
grep -q 'copying app_development with pg_dump instead' "$tmp/busy.out"
grep -q '^CREATE DATABASE "app_development_feature_busy"$' "$PSQL_LOG"
grep -q '^pg_dump -Fc -f .* postgresql://postgres:postgres@localhost:5400/app_development$' "$PSQL_LOG"
grep -q '^pg_restore --no-owner -d postgresql://postgres:postgres@localhost:5400/app_development_feature_busy ' "$PSQL_LOG"
grep -q 'app_development_feature_busy$' "$project/feature-busy/.env"
"$MRSK_BIN" remove feature/busy

if "$MRSK_BIN" new -d busy/restorefail 2>/dev/null; then
    echo "expected failed pg_restore to fail" >&2
    exit 1
fi
grep -q 'DROP DATABASE IF EXISTS "app_development_busy_restorefail"' "$PSQL_LOG"
test ! -e "$project/busy-restorefail"

chmod 0444 "$project/main/.env"
if "$MRSK_BIN" new -d feature/readonly 2>"$tmp/readonly.out"; then
    echo "expected failed .env write to fail" >&2
    exit 1
fi
chmod 0644 "$project/main/.env"
grep -q 'cannot write' "$tmp/readonly.out"
grep -q 'DROP DATABASE IF EXISTS "app_development_feature_readonly"' "$PSQL_LOG"
test ! -e "$project/feature-readonly"

git -C "$project/main" branch kept/broken
if "$MRSK_BIN" new -d kept/broken 2>/dev/null; then
    echo "expected failed database creation to fail" >&2
    exit 1
fi
test ! -e "$project/kept-broken"
git -C "$project/main" show-ref --verify --quiet refs/heads/kept/broken
git -C "$project/main" branch -D -q kept/broken

"$MRSK_BIN" 123 -d
test -d "$project/123"
grep -q 'CREATE DATABASE "app_development_123" TEMPLATE "app_development"' "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql://postgres:postgres@localhost:5400/app_development_123$' \
    "$project/123/.env"

creates_before=$(grep -c 'CREATE DATABASE' "$PSQL_LOG")
"$MRSK_BIN" 123 -d
creates_after=$(grep -c 'CREATE DATABASE' "$PSQL_LOG")
test "$creates_before" = "$creates_after"

"$MRSK_BIN" 124
if grep -q 'app_development_124' "$PSQL_LOG"; then
    echo "unexpected database for plain shortcut" >&2
    exit 1
fi
"$MRSK_BIN" -d 124
grep -q 'CREATE DATABASE "app_development_124" TEMPLATE "app_development"' "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql://postgres:postgres@localhost:5400/app_development_124$' \
    "$project/124/.env"

"$MRSK_BIN" remove 123
grep -q 'DROP DATABASE IF EXISTS "app_development_123"' "$PSQL_LOG"
"$MRSK_BIN" remove 124
grep -q 'DROP DATABASE IF EXISTS "app_development_124"' "$PSQL_LOG"

HOME="$HOME" PROJECT="$project" zsh -c '
    eval "$(command mrsk shell-init)"
    cd "$HOME"
    mrsk 200 -d
    test "$PWD" = "$PROJECT/200"
    cd "$HOME"
    mrsk 200
    test "$PWD" = "$PROJECT/200"
'
grep -q 'CREATE DATABASE "app_development_200" TEMPLATE "app_development"' "$PSQL_LOG"
"$MRSK_BIN" remove 200

"$MRSK_BIN" new bump/version
touch "$project/bump-version/db/migrate/20260803000000_mine.rb"
git -C "$project/bump-version" add db/migrate
git -C "$project/bump-version" commit -qm mine
touch "$project/main/db/migrate/20261231235959_teammate.rb"
git -C "$project/main" add db/migrate
git -C "$project/main" commit -qm teammate
git -C "$project/bump-version" rebase -q main
(cd "$project/bump-version" && "$MRSK_BIN" bump-migration-version)
test ! -e "$project/bump-version/db/migrate/20260803000000_mine.rb"
version=$(ls "$project/bump-version/db/migrate" | sed -n 's/_mine\.rb$//p')
test "$version" -gt 20261231235959
grep -q "UPDATE schema_migrations SET version = '$version' WHERE version = '20260803000000'" "$PSQL_LOG"
git -C "$project/bump-version" status --porcelain |
    grep -q "^R  db/migrate/20260803000000_mine.rb -> db/migrate/${version}_mine.rb"
if (cd "$project/main" && "$MRSK_BIN" bump-migration-version) 2>"$tmp/bump.out"; then
    echo "expected bump-migration-version to fail without branch migrations" >&2
    exit 1
fi
grep -q "no migrations added on this branch" "$tmp/bump.out"
"$MRSK_BIN" remove --force bump/version

i=1
while [ "$i" -le 21 ]; do
    touch "$project/main/db/migrate/202609010000$(printf %02d "$i")_fill_missing_port_codes.rb"
    i=$((i + 1))
done
git -C "$project/main" add db/migrate
git -C "$project/main" commit -qm ports --author='Test Contributor <test.author@example.com>'
touch "$project/main/db/migrate/20270101000000_uncommitted.rb"
printf '20250101000000\n20260801000000\n20260901000001\n' > "$PSQL_VERSIONS"
(cd "$project/main/db" && "$MRSK_BIN" dbst) > "$tmp/dbst.out"
test "$(wc -l < "$tmp/dbst.out" | tr -d ' ')" = 24
test "$(sed -n 1p "$tmp/dbst.out")" = 'Database: app_development (PostgreSQL)'
sed -n 3p "$tmp/dbst.out" | grep -q '^ Status   Migration ID    Migration Name *  Committer$'
grep -q '^---*$' "$tmp/dbst.out"
grep -Eq '^  down    20260901000021  Fill missing port codes +test\.author$' "$tmp/dbst.out"
grep -Eq '^  down    20261231235959  Teammate +test$' "$tmp/dbst.out"
grep -Eq '^  down    20270101000000  Uncommitted *$' "$tmp/dbst.out"
if grep -q '20260901000002' "$tmp/dbst.out"; then
    echo "expected dbst to show only the last 20 migrations" >&2
    exit 1
fi
(cd "$project/main" && "$MRSK_BIN" dbst --full) > "$tmp/dbst-full.out"
test "$(wc -l < "$tmp/dbst-full.out" | tr -d ' ')" = 29
grep -Eq '^   up     20250101000000  \*+ NO FILE \*+ *$' "$tmp/dbst-full.out"
grep -Eq '^   up     20260801000000  Base +test$' "$tmp/dbst-full.out"
grep -Eq '^   up     20260901000001  Fill missing port codes +test\.author$' "$tmp/dbst-full.out"
rm "$project/main/db/migrate/20270101000000_uncommitted.rb"
git -C "$project/main" worktree add -q "$project/dbst-wt"
cp "$project/main/.env" "$project/dbst-wt/.env"
printf 'ActiveRecord::Schema[7.2].define(version: 2026_12_31_235959) do\nend\n' \
    > "$project/dbst-wt/db/schema.rb"
touch "$project/dbst-wt/db/migrate/20270201000000_branch_only.rb"
git -C "$project/dbst-wt" add db/migrate
git -C "$project/dbst-wt" commit -qm branch
git -C "$project/dbst-wt" branch -q --set-upstream-to=main
(cd "$project/dbst-wt/db" && "$MRSK_BIN" dbst) > "$tmp/dbst-wt.out"
grep -Eq '^  down    2026_12_31_235959  Teammate +test$' "$tmp/dbst-wt.out"
yellow=$(printf '\033[33m')
reset=$(printf '\033[0m')
grep -qF "  down    ${yellow}2027_02_01_000000${reset}  Branch only " "$tmp/dbst-wt.out"
test "$(grep -cF "$yellow" "$tmp/dbst-wt.out")" = 1
cat > "$project/main/bin/rails" <<'EOF'
#!/bin/sh
echo "rails $@ in $(pwd)"
ls db/migrate | grep -q branch_only && echo "branch_only present"
exit 0
EOF
(cd "$project/main" && "$MRSK_BIN" migration down --version=2027_02_01_000000) \
    > "$tmp/migration.out" 2>&1
grep -qx "rails db:migrate:down VERSION=20270201000000 in $project/main" "$tmp/migration.out"
grep -q 'branch_only present' "$tmp/migration.out"
# git lists worktrees by physical path (/private/var/... on macOS).
grep -q "using $(cd "$project" && pwd -P)/dbst-wt/db/migrate/20270201000000_branch_only.rb" \
    "$tmp/migration.out"
test ! -e "$project/main/db/migrate/20270201000000_branch_only.rb"
(cd "$project/main" && "$MRSK_BIN" migration up --version=20260801000000) > "$tmp/migration.out"
grep -qx "rails db:migrate:up VERSION=20260801000000 in $project/main" "$tmp/migration.out"
(cd "$project/main" && "$MRSK_BIN" migration up) > "$tmp/migration.out"
grep -qx "rails db:migrate in $project/main" "$tmp/migration.out"
printf '20270201000000\n' > "$PSQL_VERSIONS"
(cd "$project/main" && "$MRSK_BIN" migration down) > "$tmp/migration.out" 2>&1
grep -qx "rails db:migrate:down VERSION=20270201000000 in $project/main" "$tmp/migration.out"
grep -q 'ORDER BY length(version) DESC, version DESC LIMIT 1' "$PSQL_LOG"
if (cd "$project/main" && "$MRSK_BIN" migration down --version=20990101000000) \
    2>"$tmp/migration.out"; then
    echo "expected migration down to fail for a missing version" >&2
    exit 1
fi
grep -q 'no migration 20990101000000 in any worktree' "$tmp/migration.out"
git -C "$project/main" checkout -q bin/rails
git -C "$project/main" worktree remove --force "$project/dbst-wt"
git init -q "$tmp/other"
for dir in "$HOME" "$tmp/other"; do
    if (cd "$dir" && "$MRSK_BIN" dbst) 2>"$tmp/dbst-outside.out"; then
        echo "expected dbst to fail outside the project" >&2
        exit 1
    fi
    grep -q 'dbst must run inside a checkout of' "$tmp/dbst-outside.out"
done

printf 'KEY=value\n' > "$project/main/.env"
if "$MRSK_BIN" new -d lookup/none 2>"$tmp/none.out"; then
    echo "expected new -d to fail without a database" >&2
    exit 1
fi
grep -q 'needs a development database name in DATABASE_URL' "$tmp/none.out"
test ! -e "$project/lookup-none"

DATABASE_URL=postgresql://env@localhost/env_development "$MRSK_BIN" new -d lookup/env
grep -q 'CREATE DATABASE "env_development_lookup_env" TEMPLATE "env_development"' "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql://env@localhost/env_development_lookup_env$' \
    "$project/lookup-env/.env"
DATABASE_URL=postgresql://env@localhost/env_development "$MRSK_BIN" remove lookup/env
grep -q 'DROP DATABASE IF EXISTS "env_development_lookup_env"' "$PSQL_LOG"

printf 'DATABASE_URL="postgresql://dev@localhost/quoted_development"\n' > "$project/main/.env"
"$MRSK_BIN" new -d lookup/quoted
grep -q 'CREATE DATABASE "quoted_development_lookup_quoted" TEMPLATE "quoted_development"' \
    "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql://dev@localhost/quoted_development_lookup_quoted$' \
    "$project/lookup-quoted/.env"
"$MRSK_BIN" remove lookup/quoted
grep -q 'DROP DATABASE IF EXISTS "quoted_development_lookup_quoted"' "$PSQL_LOG"

printf 'DATABASE_URL=postgresql://dev@localhost/commented_development # main copy\n' > "$project/main/.env"
"$MRSK_BIN" new -d lookup/commented
grep -q 'CREATE DATABASE "commented_development_lookup_commented" TEMPLATE "commented_development"' \
    "$PSQL_LOG"
"$MRSK_BIN" remove lookup/commented

printf 'DATABASE_URL="postgresql://dev@localhost/quoted_commented" # main copy\n' > "$project/main/.env"
"$MRSK_BIN" new -d lookup/quoted-commented
grep -q 'CREATE DATABASE "quoted_commented_lookup_quoted_commented" TEMPLATE "quoted_commented"' \
    "$PSQL_LOG"
"$MRSK_BIN" remove lookup/quoted-commented

printf 'export DATABASE_URL=postgresql://dev@localhost/exported_development\n' > "$project/main/.env"
"$MRSK_BIN" new -d lookup/exported
grep -q 'CREATE DATABASE "exported_development_lookup_exported" TEMPLATE "exported_development"' \
    "$PSQL_LOG"
test "$(cat "$project/lookup-exported/.env")" = \
    'export DATABASE_URL=postgresql://dev@localhost/exported_development_lookup_exported'
"$MRSK_BIN" remove lookup/exported
grep -q 'DROP DATABASE IF EXISTS "exported_development_lookup_exported"' "$PSQL_LOG"

printf '  DATABASE_URL = postgresql://dev@localhost/spaced_development\n' > "$project/main/.env"
"$MRSK_BIN" new -d lookup/spaced
grep -q 'CREATE DATABASE "spaced_development_lookup_spaced" TEMPLATE "spaced_development"' \
    "$PSQL_LOG"
test "$(cat "$project/lookup-spaced/.env")" = \
    '  DATABASE_URL = postgresql://dev@localhost/spaced_development_lookup_spaced'
"$MRSK_BIN" remove lookup/spaced
printf 'KEY=value\n' > "$project/main/.env"

mkdir -p "$project/main/config"
cat > "$project/main/config/database.yml" <<'EOF'
default: &default
  adapter: postgresql
  username: dev
  password: p@ss/w0rd
  host: localhost # local server
  port: 5433

development: &dev
  <<: *default
  database: "yml_development" # main copy
  host: <%= ENV["DB_HOST"] %>

test:
  <<: *default
  database: yml_test

cache:
  <<: *default
  database: yml_development_cache
EOF
"$MRSK_BIN" new -d lookup/yml
grep -q '^postgresql://dev:p%40ss%2Fw0rd@localhost:5433/postgres$' "$PSQL_LOG"
grep -q 'CREATE DATABASE "yml_development_lookup_yml" TEMPLATE "yml_development"' "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql://dev:p%40ss%2Fw0rd@localhost:5433/yml_development_lookup_yml$' \
    "$project/lookup-yml/.env"
"$MRSK_BIN" remove lookup/yml
grep -q 'DROP DATABASE IF EXISTS "yml_development_lookup_yml"' "$PSQL_LOG"

printf 'KEY=value' > "$project/main/.env"
"$MRSK_BIN" new -d lookup/no-newline
grep -q '^KEY=value$' "$project/lookup-no-newline/.env"
grep -q '^DATABASE_URL=postgresql://dev:p%40ss%2Fw0rd@localhost:5433/yml_development_lookup_no_newline$' \
    "$project/lookup-no-newline/.env"
"$MRSK_BIN" remove lookup/no-newline
printf 'KEY=value\n' > "$project/main/.env"

"$MRSK_BIN" new lookup/kept
"$MRSK_BIN" new lookup/gone
"$MRSK_BIN" new lookup/kept-with-a-branch-name-long-enough-for-postgres-to-cut
rm -rf "$project/lookup-gone"
# PostgreSQL stores database names cut to 63 bytes.
long=yml_development_lookup_kept_with_a_branch_name_long_enough_for_postgres_to_cut
printf '%s\n' yml_development yml_test yml_development_cache other_development_x \
    yml_development_lookup_kept yml_development_lookup_gone yml_development_old \
    "$(printf '%.63s' "$long")" > "$PSQL_DATABASES"
drops=$(grep -c 'DROP DATABASE' "$PSQL_LOG")
"$MRSK_BIN" prune > "$tmp/prune.out" 2> "$tmp/prune.err"
test "$(cat "$tmp/prune.out")" = "$(printf 'yml_development_lookup_gone\nyml_development_old')"
grep -q "prune --force" "$tmp/prune.err"
test "$(grep -c 'DROP DATABASE' "$PSQL_LOG")" = "$drops"
"$MRSK_BIN" prune --force
test "$(grep -c 'DROP DATABASE' "$PSQL_LOG")" = "$((drops + 2))"
grep -q 'DROP DATABASE IF EXISTS "yml_development_lookup_gone"' "$PSQL_LOG"
grep -q 'DROP DATABASE IF EXISTS "yml_development_old"' "$PSQL_LOG"
"$MRSK_BIN" remove lookup/kept
"$MRSK_BIN" remove lookup/kept-with-a-branch-name-long-enough-for-postgres-to-cut

cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$project/main"
main_branch: main
databases:
  - development
  - test
EOF
"$MRSK_BIN" new -d both/dbs
grep -q 'CREATE DATABASE "yml_development_both_dbs" TEMPLATE "yml_development"' "$PSQL_LOG"
grep -q 'CREATE DATABASE "yml_test_both_dbs" TEMPLATE "yml_test"' "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql://dev:p%40ss%2Fw0rd@localhost:5433/yml_test_both_dbs$' \
    "$project/both-dbs/.env.test"
"$MRSK_BIN" list | grep 'both-dbs' |
    grep -q '\[database: yml_development_both_dbs\] \[database: yml_test_both_dbs\]'
printf '%s\n' yml_development yml_test yml_test_both_dbs yml_test_old > "$PSQL_DATABASES"
test "$("$MRSK_BIN" prune 2>/dev/null)" = yml_test_old
"$MRSK_BIN" remove both/dbs
grep -q 'DROP DATABASE IF EXISTS "yml_development_both_dbs"' "$PSQL_LOG"
grep -q 'DROP DATABASE IF EXISTS "yml_test_both_dbs"' "$PSQL_LOG"

printf 'DATABASE_URL=postgresql://dev@localhost/app_broken\n' > "$project/main/.env.test"
if "$MRSK_BIN" new -d both/fail 2>"$tmp/both-fail.out"; then
    echo "expected failed test database copy to fail" >&2
    exit 1
fi
grep -q 'CREATE DATABASE "app_broken_both_fail" TEMPLATE "app_broken"' "$PSQL_LOG"
grep -q 'DROP DATABASE IF EXISTS "yml_development_both_fail"' "$PSQL_LOG"
grep -q 'rolled back' "$tmp/both-fail.out"
test ! -e "$project/both-fail"
rm "$project/main/.env.test"

cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$project/main"
main_branch: main
databases:
  - staging
EOF
if "$MRSK_BIN" list 2>"$tmp/databases.out"; then
    echo "expected unknown databases entry to fail" >&2
    exit 1
fi
grep -q "databases can list development and test, not 'staging'" "$tmp/databases.out"

mono="$tmp/mono"
mkdir -p "$mono/main/front-end" "$mono/main/back-end/config" "$mono/main/back-end/db/migrate" \
    "$mono/main/back-end/bin"
git -C "$mono/main" init -q -b main
git -C "$mono/main" config user.name Test
git -C "$mono/main" config user.email test@example.com
printf '.env\ntmp/\n' > "$mono/main/.gitignore"
touch "$mono/main/front-end/package.json"
printf 'development:\n  host: /var/run/postgresql\n  database: mono_development\n' \
    > "$mono/main/back-end/config/database.yml"
cp "$project/main/bin/rails" "$mono/main/back-end/bin/rails"
touch "$mono/main/back-end/db/migrate/20260801000000_base.rb"
git -C "$mono/main" add .
git -C "$mono/main" commit -qm initial
touch "$mono/main/back-end/db/migrate/20260802000000_extra.rb"
git -C "$mono/main" add .
git -C "$mono/main" commit -qm extra
git -C "$mono/main" branch mono/mig
git -C "$mono/main" reset -q --hard HEAD~1
cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$mono/main"
main_branch: main
EOF

"$MRSK_BIN" new -d mono/mig
grep -q '^postgresql:///postgres?host=%2Fvar%2Frun%2Fpostgresql$' "$PSQL_LOG"
grep -q 'CREATE DATABASE "mono_development_mono_mig" TEMPLATE "mono_development"' "$PSQL_LOG"
grep -q '^DATABASE_URL=postgresql:///mono_development_mono_mig?host=%2Fvar%2Frun%2Fpostgresql$' \
    "$mono/mono-mig/back-end/.env"
test ! -e "$mono/mono-mig/.env"
i=0
while [ ! -f "$mono/mono-mig/back-end/tmp/mrsk-migrate.status" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
done
grep -q 'rails db:migrate' "$mono/mono-mig/back-end/tmp/mrsk-migrate.log"
"$MRSK_BIN" list | grep 'mono-mig' | grep '\[database: mono_development_mono_mig\]' |
    grep -q '\[migrated\]'
"$MRSK_BIN" remove mono/mig
grep -q 'DROP DATABASE IF EXISTS "mono_development_mono_mig"' "$PSQL_LOG"

"$MRSK_BIN" new mono/bump
touch "$mono/mono-bump/back-end/db/migrate/20260803000000_mine.rb"
git -C "$mono/mono-bump" add back-end/db/migrate
git -C "$mono/mono-bump" commit -qm mine
(cd "$mono/mono-bump/front-end" && "$MRSK_BIN" bump-migration-version)
test ! -e "$mono/mono-bump/back-end/db/migrate/20260803000000_mine.rb"
"$MRSK_BIN" remove --force mono/bump

mkdir -p "$mono/main/config"
printf 'development:\n  database: root_development\n' > "$mono/main/config/database.yml"
cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$mono/main"
main_branch: main
rails_root: back-end
EOF
"$MRSK_BIN" new -d mono/pinned
grep -q 'CREATE DATABASE "mono_development_mono_pinned" TEMPLATE "mono_development"' "$PSQL_LOG"
"$MRSK_BIN" remove mono/pinned

cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$mono/main"
main_branch: main
rails_root: ../elsewhere
EOF
if "$MRSK_BIN" list 2>"$tmp/rails-root.out"; then
    echo "expected invalid rails_root to fail" >&2
    exit 1
fi
grep -q "invalid rails_root '../elsewhere'" "$tmp/rails-root.out"

# SQLite: a real sqlite3, a Rails 8 style database.yml, and an app two folders deep.
unset DATABASE_URL
lite="$tmp/lite"
app="$lite/main/apps/shop"
mkdir -p "$app/config" "$app/db/migrate" "$app/storage" "$app/bin" "$lite/main/config" "$lite/main/storage"
git -C "$lite/main" init -q -b main
git -C "$lite/main" config user.name Test
git -C "$lite/main" config user.email test@example.com
printf '.env\n.env.test\ntmp/\n*.sqlite3*\n' > "$lite/main/.gitignore"
cat > "$lite/main/config/database.yml" <<'EOF'
default: &default
  adapter: sqlite3
  max_connections: <%= ENV.fetch("RAILS_MAX_THREADS") { 5 } %>
  timeout: 5000

development:
  primary:
    <<: *default
    database: storage/development.sqlite3
  cache:
    <<: *default
    database: storage/development_cache.sqlite3

test:
  <<: *default
  database: storage/test.sqlite3
EOF
sed 's/development.sqlite3/shop dev.sqlite3/' "$lite/main/config/database.yml" > "$app/config/database.yml"
mkdir -p "$lite/main/db/migrate"
touch "$lite/main/db/migrate/20260801000000_base.rb" "$app/db/migrate/20260801000001_shop.rb"
git -C "$lite/main" add .
git -C "$lite/main" commit -qm initial
cat > "$HOME/.mrsk/config.yml" <<EOF
project_root: "$lite/main"
main_branch: main
databases:
  - development
  - test
EOF
printf '.headers on\n.mode box\n' > "$HOME/.sqliterc"
applied() {
    sqlite3 -init /dev/null "$1" "CREATE TABLE IF NOT EXISTS schema_migrations (version varchar PRIMARY KEY);
        INSERT INTO schema_migrations VALUES ('$2');" 2>/dev/null
}

if (cd "$lite/main" && "$MRSK_BIN" dbst) > "$tmp/lite.out" 2> "$tmp/lite.err"; then
    echo "expected dbst to fail without the SQLite file" >&2
    exit 1
fi
grep -qx 'Database: storage/development.sqlite3 (SQLite)' "$tmp/lite.out"
grep -q 'main/storage/development.sqlite3 does not exist' "$tmp/lite.err"
test ! -e "$lite/main/storage/development.sqlite3"

applied "$lite/main/storage/development.sqlite3" 20260801000000
applied "$lite/main/storage/test.sqlite3" 20260801000000
applied "$app/storage/shop dev.sqlite3" 20260801000001
for dir in "$lite/main" "$lite/main/db/migrate"; do
    (cd "$dir" && "$MRSK_BIN" dbst) > "$tmp/lite.out"
    test "$(sed -n 1p "$tmp/lite.out")" = 'Database: storage/development.sqlite3 (SQLite)'
    grep -Eq '^   up     20260801000000  Base +test$' "$tmp/lite.out"
done
for dir in "$app" "$app/db"; do
    (cd "$dir" && "$MRSK_BIN" dbst) > "$tmp/lite.out"
    test "$(sed -n 1p "$tmp/lite.out")" = 'Database: storage/shop dev.sqlite3 (SQLite)'
    grep -Eq '^   up     20260801000001  Shop +test$' "$tmp/lite.out"
done

# Rails reads sqlite3:x relative to the app, sqlite3:/x and sqlite3:///x as absolute.
applied "$lite/ab s.sqlite3" 20260801000000
for url in "sqlite3:$lite/ab%20s.sqlite3" "sqlite3://$lite/ab%20s.sqlite3?timeout=1" \
    'sqlite:storage/development.sqlite3'; do
    (cd "$lite/main" && DATABASE_URL="$url" "$MRSK_BIN" dbst) > "$tmp/lite.out"
    grep -Eq '^   up     20260801000000  Base +test$' "$tmp/lite.out"
done
(cd "$lite/main" && DATABASE_URL=postgresql://dev@localhost/env_development "$MRSK_BIN" dbst) |
    grep -qx 'Database: env_development (PostgreSQL)'
if DATABASE_URL="sqlite3:$lite/ab%20s.sqlite3" "$MRSK_BIN" new -d lite/shared 2> "$tmp/lite.err"; then
    echo "expected a shared SQLite path to fail" >&2
    exit 1
fi
grep -q 'make the path relative to the Rails root' "$tmp/lite.err"
test ! -e "$lite/lite-shared"
test -s "$lite/ab s.sqlite3"

: > "$PSQL_LOG"
"$MRSK_BIN" new -d lite/copy
for name in development test; do
    test "$(sqlite3 -init /dev/null "$lite/lite-copy/storage/$name.sqlite3" \
        'SELECT version FROM schema_migrations' 2>/dev/null)" = 20260801000000
done
test ! -e "$lite/lite-copy/.env"
"$MRSK_BIN" list > "$tmp/lite.out"
grep 'lite-copy' "$tmp/lite.out" | grep -q '\[database: storage/development.sqlite3\] \[database: storage/test.sqlite3\]'
if grep '/main ' "$tmp/lite.out" | grep -q 'database:'; then
    echo "unexpected database marker for the main checkout" >&2
    exit 1
fi
touch "$lite/lite-copy/db/migrate/20260803000000_mine.rb"
applied "$lite/lite-copy/storage/development.sqlite3" 20260803000000
(cd "$lite/lite-copy" && "$MRSK_BIN" bump-migration-version)
version=$(ls "$lite/lite-copy/db/migrate" | sed -n 's/_mine\.rb$//p')
(cd "$lite/lite-copy" && "$MRSK_BIN" dbst) | grep -Eq "^   up     $version  Mine"
test "$(cd "$lite/main" && "$MRSK_BIN" dbst | wc -l | tr -d ' ')" = 5
"$MRSK_BIN" prune --force
"$MRSK_BIN" remove --force lite/copy
test ! -e "$lite/lite-copy"
test -s "$lite/main/storage/development.sqlite3"

"$MRSK_BIN" 300
"$MRSK_BIN" 300 -d
applied "$lite/300/storage/development.sqlite3" 20260805000000
"$MRSK_BIN" 300 -d
(cd "$lite/300" && "$MRSK_BIN" dbst) | grep -q 20260805000000
"$MRSK_BIN" remove 300

# A failed copy must not leave an empty file that the next run takes for the database.
"$MRSK_BIN" 301
mv "$lite/main/storage/development.sqlite3" "$lite/kept.sqlite3"
printf 'this is not a database, only text that is long enough to be read as one' \
    > "$lite/main/storage/development.sqlite3"
if "$MRSK_BIN" 301 -d 2>/dev/null; then
    echo "expected a failed SQLite copy to fail" >&2
    exit 1
fi
test ! -e "$lite/301/storage/development.sqlite3"
mv "$lite/kept.sqlite3" "$lite/main/storage/development.sqlite3"
"$MRSK_BIN" 301 -d
test -s "$lite/301/storage/development.sqlite3"

# bump-migration-version leaves a SQLite file outside the checkout alone.
touch "$lite/301/db/migrate/20260804000000_mine.rb"
applied "$lite/ab s.sqlite3" 20260804000000
applied "$lite/301/storage/development.sqlite3" 20260804000000
(cd "$lite/301" && DATABASE_URL="sqlite3:$lite/ab%20s.sqlite3" "$MRSK_BIN" bump-migration-version)
for file in "$lite/ab s.sqlite3" "$lite/301/storage/development.sqlite3"; do
    sqlite3 -init /dev/null "$file" 'SELECT version FROM schema_migrations' 2>/dev/null |
        grep -qx 20260804000000
done
"$MRSK_BIN" remove --force 301

# The first database decides the adapter, through chained merges; an ERB adapter falls back to
# the file name; each process has its own :memory: database.
yml="$lite/main/config/database.yml"
cat > "$yml" <<'EOF'
base: &base
  adapter: postgresql
default: &default
  <<: *base
development:
  primary: # main
    <<: *default
    database: app_development
  cache:
    adapter: sqlite3
    database: storage/cache.sqlite3
EOF
(cd "$lite/main" && "$MRSK_BIN" dbst) | grep -qx 'Database: app_development (PostgreSQL)'
cat > "$yml" <<'EOF'
default: &default
  adapter: <%= ENV.fetch("DB_ADAPTER", "sqlite3") %>
development:
  pragmas:
    cache_size: 2000
  <<: *default
  database: storage/development.sqlite3
test:
  adapter: sqlite3
  database: ":memory:"
EOF
(cd "$lite/main" && "$MRSK_BIN" dbst) | grep -qx 'Database: storage/development.sqlite3 (SQLite)'
git -C "$lite/main" commit -qam memory
: > "$PSQL_LOG"
"$MRSK_BIN" new -d lite/memory
test -s "$lite/lite-memory/storage/development.sqlite3"
"$MRSK_BIN" remove lite/memory
test ! -s "$PSQL_LOG"

echo "database e2e passed"
