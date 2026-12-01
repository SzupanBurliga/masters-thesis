#!/bin/bash
# Skrypt startowy GCE (szablon Terraform; role=${role}). Uruchamiany przy KAŻDYM starcie maszyny.
# Pierwszy start: instalacja (Docker + compose, Go, k6, narzędzia), strażnik bezczynności, potem wyłączenie maszyny,
# żeby po `terraform apply` nic nie naliczało się za CPU do pierwszego gcp_run.sh. Kolejne starty: tylko log.
# Wersje przypięte jak lokalnie (results/meta/env_local.txt; go.mod wymaga Go 1.26).
set -euxo pipefail
ROLE=${role}
ZONE=${zone}
PEER=${peer}
MARK=/var/lib/thesis-provisioned
echo "$ROLE" > /etc/thesis-role

if [ ! -f "$MARK" ]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y ca-certificates curl git jq make sysstat python3-venv tmux chrony rsync

  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
  # użytkownicy tworzeni przez gcloud compute ssh dostają grupę docker (google-guest-agent: groups w instance_configs.cfg)
  mkdir -p /etc/default
  printf '[Accounts]\ngroups = adm,dip,docker,lxd,plugdev,video,google-sudoers\n' > /etc/default/instance_configs.cfg.template
  cp /etc/default/instance_configs.cfg.template /etc/default/instance_configs.cfg
  systemctl restart google-guest-agent || true

  GO_VERSION=1.26.0
  K6_VERSION=v2.3.0
  curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" | tar -C /usr/local -xz
  echo 'export PATH=$PATH:/usr/local/go/bin:$HOME/go/bin' > /etc/profile.d/go.sh
  ln -sf /usr/local/go/bin/go /usr/local/bin/go
  curl -fsSL "https://github.com/grafana/k6/releases/download/$K6_VERSION/k6-$K6_VERSION-linux-amd64.tar.gz" \
    | tar -xz --strip-components=1 -C /usr/local/bin "k6-$K6_VERSION-linux-amd64/k6"
  command -v gcloud || snap install google-cloud-cli --classic

  # ---- strażnik bezczynności (cron co 5 min): wyłącza maszynę, która nic nie robi ----
  # serwer: generator nie działa (2 kolejne sprawdzenia) -> poweroff (np. przerwanie spot generatora);
  # generator: > 30 min od startu, brak kontrolera (tmux "bench") i brak sesji SSH (2 kolejne sprawdzenia) -> poweroff.
  cat > /usr/local/sbin/thesis_guard.sh <<GUARD
#!/bin/bash
ROLE=\$(cat /etc/thesis-role); CNT=/run/thesis-guard.count
up=\$(cut -d. -f1 /proc/uptime)
idle=0
if [ "\$ROLE" = server ]; then
  st=\$(gcloud compute instances describe $PEER --zone $ZONE --format='value(status)' 2>/dev/null)
  case "\$st" in TERMINATED|STOPPING|SUSPENDED|SUSPENDING) [ "\$up" -gt 600 ] && idle=1 ;; esac
else
  if [ "\$up" -gt 1800 ] && ! pgrep -f remote_run.sh >/dev/null && [ "\$(who | wc -l)" -eq 0 ]; then idle=1; fi
fi
if [ "\$idle" = 1 ]; then n=\$(( \$(cat \$CNT 2>/dev/null || echo 0) + 1 )); echo \$n > \$CNT; else echo 0 > \$CNT; fi
if [ "\$(cat \$CNT)" -ge 2 ]; then logger "thesis_guard: bezczynność (\$ROLE) — wyłączam"; poweroff; fi
GUARD
  chmod 755 /usr/local/sbin/thesis_guard.sh
  echo '*/5 * * * * root /usr/local/sbin/thesis_guard.sh' > /etc/cron.d/thesis-guard

  touch "$MARK"
  logger "thesis: instalacja zakończona ($ROLE) — wyłączam do pierwszego gcp_run.sh"
  poweroff
fi
logger "thesis: start ($ROLE)"
