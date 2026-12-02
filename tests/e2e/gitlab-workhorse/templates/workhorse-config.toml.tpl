shutdown_timeout = "10s"

[redis]
URL = "tcp://redis:6379"
Password = "{% file.Read "/etc/gitlab-secrets/redis_password" | strings.TrimSpace %}"

[image_resizer]
  max_scaler_procs = 100
  max_filesize = 250000

[[listeners]]
network = "tcp"
addr = "0.0.0.0:8181"
