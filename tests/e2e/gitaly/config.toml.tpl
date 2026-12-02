# Adapted from development/compose/mnt/shared/gitaly-config/config.toml of
# gitlab-org/build/CNG; rendered by /scripts/set-config at the start. Without a
# [cgroups] section the repository cgroups stay off, so no init runs as root.
bin_dir = "/usr/local/bin"
runtime_dir = "/home/git"
listen_addr = "0.0.0.0:8075"

[[storage]]
name = "default"
path = "/home/git/repositories"

[auth]
token = "{% file.Read "/etc/gitlab-secrets/gitaly_token" | strings.TrimSpace %}"

[logging]
format = "json"
level = "info"
dir = "/var/log/gitaly"

[gitlab]
secret_file = "/etc/gitlab-secrets/gitlab_shell_secret"
url = "http://webservice:8080/"

[hooks]
custom_hooks_dir = "/home/git/custom_hooks"
