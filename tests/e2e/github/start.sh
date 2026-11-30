#!/bin/sh
# The credentials github.com accepts for an installation token, from the
# secret github_token, then git-http-backend behind fcgiwrap and nginx.
set -eu
token="$(cat /run/secrets/github_token)"
credentials="$(printf 'x-access-token:%s' "${token}" | base64 | tr -d '\n')"
printf 'map $http_authorization $github_auth {\n  "" none;\n  "Basic %s" valid;\n  default invalid;\n}\n' "${credentials}" > /tmp/github-auth.conf
spawn-fcgi -s /tmp/fcgiwrap.sock -M 0600 -- /usr/bin/fcgiwrap
exec nginx -g 'daemon off;'
