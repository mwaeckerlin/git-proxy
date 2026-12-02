#!/bin/sh
# Makes the secrets of the GitLab components in /secrets, once per volume:
# the passwords of PostgreSQL and Redis, the token of Gitaly, the secrets of
# GitLab Shell and Workhorse, and the secrets.yml of Rails. Every component
# reads them as a user of its own, so the files are readable by all.
set -eu
umask 022
cd /secrets
[ -f secrets.yml ] && exit 0
openssl rand -hex 32 > postgres_password
openssl rand -hex 32 > redis_password
openssl rand -hex 32 > gitaly_token
openssl rand -hex 32 > gitlab_shell_secret
# Rails and Workhorse decode it from base64 and need 32 bytes
openssl rand -base64 32 > gitlab_workhorse_secret
REDIS_PASSWORD=$(cat redis_password)
# the stack is new on every run, so Redis keeps nothing on disk
printf 'bind 0.0.0.0\nport 6379\nsave ""\nappendonly no\nrequirepass %s\n' "${REDIS_PASSWORD}" > redis.conf
openssl genrsa -traditional -out openid_connect_signing_key.pem 2048
SIGNING_KEY=$(sed 's/^/    /' openid_connect_signing_key.pem)
rm openid_connect_signing_key.pem
SECRET_KEY_BASE=$(openssl rand -hex 64)
OTP_KEY_BASE=$(openssl rand -hex 64)
DB_KEY_BASE=$(openssl rand -hex 64)
ENCRYPTED_SETTINGS_KEY_BASE=$(openssl rand -hex 64)
PRIMARY_KEY=$(openssl rand -hex 16)
DETERMINISTIC_KEY=$(openssl rand -hex 16)
DERIVATION_SALT=$(openssl rand -hex 16)
cat > secrets.next << EOF
production:
  secret_key_base: "${SECRET_KEY_BASE}"
  otp_key_base: "${OTP_KEY_BASE}"
  db_key_base: "${DB_KEY_BASE}"
  encrypted_settings_key_base: "${ENCRYPTED_SETTINGS_KEY_BASE}"
  openid_connect_signing_key: |
${SIGNING_KEY}
  active_record_encryption_primary_key:
    - "${PRIMARY_KEY}"
  active_record_encryption_deterministic_key:
    - "${DETERMINISTIC_KEY}"
  active_record_encryption_key_derivation_salt: "${DERIVATION_SALT}"
EOF
# secrets.yml is written last, so a start that broke off makes everything again
mv secrets.next secrets.yml
