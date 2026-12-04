#!/bin/bash
# Atualiza a VPS com o que está na main: roda NA VPS, como o usuário robson (com sudo sem senha).
#   ssh -p 22022 robson@<vps> 'bash /var/www/html_cntmonitor/servidor-vps/implantar.sh'
# Faz, nesta ordem: git pull da main; copia as units do systemd e reinicia o encontro se mudaram; garante o trecho do
# changelog no nginx (com backup e `nginx -t`); garante o relay-ip do coturn (com backup); copia agora o instalador da
# última release (sem esperar o timer de 30 min); confere o resultado. Pode rodar quantas vezes quiser: sem mudança, não mexe em nada.
set -euo pipefail

DIR=/var/www/html_cntmonitor
VHOST=/etc/nginx/sites-available/cntoficial.com.br
cd "$DIR"

antes=$(git rev-parse HEAD)
git fetch --quiet origin   # sem --tags: a VPS só precisa da main
git merge --ff-only --quiet origin/main
depois=$(git rev-parse HEAD)
echo "código: ${antes:0:7} -> ${depois:0:7}"
mudou() { [ "$antes" != "$depois" ] && git diff --name-only "$antes" "$depois" | grep -qx "$1"; }

# serviço do ponto de encontro
if mudou servidor-vps/encontro.js; then
  sudo systemctl restart cnt-monitor-encontro
  echo "encontro.js mudou: serviço reiniciado"
fi

# units do systemd
for u in cnt-monitor-baixar.service cnt-monitor-baixar.timer cnt-monitor-encontro.service; do
  if mudou "servidor-vps/$u"; then
    sudo cp "servidor-vps/$u" "/etc/systemd/system/$u"
    recarregar=1
  fi
done
if [ "${recarregar:-0}" = 1 ]; then
  sudo systemctl daemon-reload
  sudo systemctl restart cnt-monitor-baixar.timer cnt-monitor-encontro.service
  echo "units do systemd atualizadas"
fi

# trecho do changelog no vhost da home (o vhost mora fora do repositório)
if ! sudo grep -q 'rewrite ^ /index.html break' "$VHOST"; then
  sudo cp "$VHOST" "$HOME/backups/cntoficial.com.br.pre-changelog-$(date +%Y%m%d%H%M%S)" 2>/dev/null || sudo cp "$VHOST" "/tmp/cntoficial.pre-changelog"
  sudo python3 - "$DIR/servidor-vps/nginx-cntoficial.com.br-monitor.conf" "$VHOST" <<'PY'
import sys
fonte, alvo = sys.argv[1:3]
f = open(fonte, encoding="utf8").read()
ini = f.index("    # changelog público")
fim = f.index("    location = /baixar {")
bloco = f[ini:fim]
v = open(alvo, encoding="utf8").read()
ancora = "    # CNT Monitor: download e encontro"
assert ancora in v, "âncora não encontrada no vhost"
if "    # changelog público" in v:  # versão antiga do trecho: tira antes de pôr a nova
    i = v.index("    # changelog público")
    v = v[:i] + v[v.index(ancora):]
open(alvo, "w", encoding="utf8").write(v.replace(ancora, bloco + ancora, 1))
PY
  if sudo nginx -t 2>/dev/null; then
    sudo systemctl reload nginx
    echo "nginx: changelog adicionado e recarregado"
  else
    echo "ERRO: nginx -t falhou; restaure o backup do vhost" >&2
    exit 1
  fi
fi

# coturn: relay-ip fixo no IP da placa de rede. Sem ele o coturn abre a retransmissão no IP por onde o cliente chegou;
# no TLS (443) o cliente chega pelo nginx em 127.0.0.1, e a retransmissão presa no 127.0.0.1 entregava o endereço
# mas não passava nenhum dado. O arquivo da VPS tem o segredo (fora do git): só esta linha é garantida, com backup.
TURNCONF=""
for c in /etc/turnserver.conf /etc/coturn/turnserver.conf; do
  if sudo test -f "$c"; then TURNCONF=$c; break; fi
done
IP_RELAY=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')
if [ -z "$TURNCONF" ] || [ -z "$IP_RELAY" ]; then
  echo "AVISO: coturn sem relay-ip (arquivo: ${TURNCONF:-não achado}, IP: ${IP_RELAY:-não achado})" >&2
elif ! sudo grep -qx "relay-ip=$IP_RELAY" "$TURNCONF"; then
  sudo cp "$TURNCONF" "$TURNCONF.pre-relay-ip-$(date +%Y%m%d%H%M%S)"
  sudo sed -i '/^relay-ip=/d' "$TURNCONF"
  echo "relay-ip=$IP_RELAY" | sudo tee -a "$TURNCONF" >/dev/null
  sudo systemctl restart coturn
  echo "coturn: relay-ip definido e serviço reiniciado"
fi

# instalador da última release, agora
sudo systemctl start cnt-monitor-baixar.service
echo "instalador: $(cat /var/www/cntmonitor_downloads/ultima.json)"

# conferência
for url in https://cntoficial.com.br/monitor/changelog/ https://cntoficial.com.br/baixar; do
  codigo=$(curl -s -o /dev/null -w '%{http_code}' -H 'User-Agent: implantar' "$url" || true)
  echo "$codigo $url"
done
systemctl is-active cnt-monitor-encontro
systemctl is-active coturn
