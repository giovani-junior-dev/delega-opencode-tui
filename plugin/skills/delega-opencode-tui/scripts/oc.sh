#!/usr/bin/env bash
# oc.sh: fala com o OpenCode v2 (serviço em background + API /api autenticada).
#   oc.sh open <pasta> <título>          cria a sessão com esse nome e o agente bridge-dev e abre a TUI numa janela nova; imprime o id (ses_...)
#   oc.sh check                          serviço responde? mostra a URL e as sessões ativas
#   oc.sh new <título>                   cria sessão nova na pasta atual (ou da última janela) e abre numa janela nova, fechando a janela parada da mesma pasta
#   oc.sh send <sid> <task.md> <frase>   envia frase + pacote para a sessão
#   oc.sh wait <sid> [timeout_s]         bloqueia até a sessão terminar (rode em background)
#   oc.sh report <sid> [out.json]        resume a última rodada: bridge-relatorio, tokens, custo, negadas
#   oc.sh close <pasta>                  fecha a(s) janela(s) desta pasta, só se nenhuma sessão estiver ocupada
# Variáveis: OC_AGENT (padrão bridge-dev), OC_INTERVALO (segundos entre consultas, padrão 2),
#            OC_TENTATIVAS (consultas sem resposta até desistir, padrão 12), OC_OPENCODE (caminho do binário),
#            OC_SERVICE_URL / OC_SERVICE_PASSWORD (opcionais; testes ou serviço remoto).
set -euo pipefail
AGENT="${OC_AGENT:-bridge-dev}"
D="$(cd "$(dirname "$0")" && pwd)"
MARCA_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/delega-opencode-tui"
mkdir -p "$MARCA_DIR" 2>/dev/null || true
B="${OC_SERVICE_URL:-}"; PW="${OC_SERVICE_PASSWORD:-}"
PY=""  # o primeiro que roda de verdade (no Windows, "python3" pode ser o atalho da Microsoft Store e não executa)
for p in python3 python py; do "$p" --version >/dev/null 2>&1 && { PY="$p"; break; }; done
[ -n "$PY" ] || { echo "Python 3 não encontrado no PATH (precisa de python3, python ou py)." >&2; exit 1; }
OP_BIN="${OC_OPENCODE:-}"
if [ -z "$OP_BIN" ]; then OP_BIN="$(command -v opencode 2>/dev/null || true)"; fi
cmd="${1:-}"; shift || true

servico() {  # descobre URL e senha do serviço OpenCode v2
  if [ -z "$B" ]; then
    B="$("${OP_BIN:-opencode}" service status 2>/dev/null | head -1 | tr -d '\r' || true)"
    case "$B" in
      http://*|https://*) ;;
      *) "${OP_BIN:-opencode}" service start >/dev/null 2>&1 || true
         B="$("${OP_BIN:-opencode}" service status 2>/dev/null | head -1 | tr -d '\r' || true)" ;;
    esac
  fi
  case "$B" in http://*|https://*) ;; *) B="" ;; esac
  [ -n "$B" ] || { echo "OpenCode: serviço background indisponível (rode: opencode service start)." >&2; exit 1; }
  B="${B%/}"
  if [ -z "$PW" ]; then
    PW="$("$PY" -I -c "
import json, os
try:
    print(json.load(open(os.path.expanduser('~/.config/opencode/service.json')))['password'], end='')
except Exception:
    pass
" 2>/dev/null || true)"
  fi
  [ -n "$PW" ] || { echo "OpenCode: senha do serviço não encontrada em ~/.config/opencode/service.json." >&2; exit 1; }
}

api() { curl -sS -m "${OC_HTTP_TIMEOUT:-30}" -u "opencode:$PW" "$@"; }

estado() {  # ocupada | livre para a sessão $1; falha se a resposta não for válida
  local raw
  raw="$(api -m 20 "$B/api/session/active" 2>/dev/null)" || return 1
  printf '%s' "$raw" | "$PY" -I -c "
import json,sys
try: d=json.load(sys.stdin)
except ValueError: sys.exit(1)
if not isinstance(d,dict) or not isinstance(d.get('data'),dict): sys.exit(1)
v=d['data'].get(sys.argv[1])
t=v.get('type') if isinstance(v,dict) else None
print('ocupada' if v is not None and t != 'idle' else 'livre')" "$1"
}

rodada_terminou() {  # 0 = a última rodada (último user) chegou ao idle
  local raw
  raw="$(api -m 20 "$B/api/session/$1/message" 2>/dev/null)" || return 2
  printf '%s' "$raw" | "$PY" -I -c "
import json,sys
try: d=json.load(sys.stdin)
except ValueError: sys.exit(2)
msgs=d.get('data') if isinstance(d,dict) else d
if not isinstance(msgs,list) or not msgs: sys.exit(1)
def cr(m): return (m.get('time') or {}).get('created') or 0
users=[m for m in msgs if m.get('type')=='user']
if not users: sys.exit(1)
u=cr(max(users,key=cr))
if any(m.get('type')=='idle' and cr(m)>=u for m in msgs): sys.exit(0)
sys.exit(1)"
}

na_pasta() {  # 0 = o serviço confirma que a sessão $1 está na pasta $2
  local raw
  raw="$(api -f -m 20 "$B/api/session/$1")" || return 1
  printf '%s' "$raw" | "$PY" -I -c "
import json,os,sys
try: d=json.load(sys.stdin)['data']['location']['directory']
except (ValueError,KeyError,TypeError): sys.exit(1)
n=lambda p: os.path.normcase(os.path.realpath(p))
sys.exit(0 if isinstance(d,str) and d and n(d)==n(sys.argv[1]) else 1)" "$2"
}

criar() {  # $1 título, $2 pasta; imprime o id da sessão só depois de confirmar a pasta
  local titulo="$1" dir="$2" body resp sid ag
  body="$("$PY" -I -c 'import json,sys;print(json.dumps({"title":sys.argv[1],"location":{"directory":sys.argv[2]}}))' "$titulo" "$dir")"
  resp="$(api -f -m 20 -X POST -H 'Content-Type: application/json' -d "$body" "$B/api/session")" || return 1
  sid="$(printf '%s' "$resp" | "$PY" -I -c 'import json,sys;print(json.load(sys.stdin)["data"]["id"])')" || return 1
  na_pasta "$sid" "$dir" || { echo "OpenCode: a sessão $sid não ficou na pasta $dir. Parei antes de abrir a janela; nada foi enviado ao modelo." >&2; return 1; }
  ag="$("$PY" -I -c 'import json,sys;print(json.dumps({"agent":sys.argv[1]}))' "$AGENT")"
  api -f -m 20 -X POST -H 'Content-Type: application/json' -d "$ag" "$B/api/session/$sid/agent" >/dev/null || return 1
  printf '%s' "$sid"
}

info_marca() {  # $1 arquivo de marca → linha 1 pid, linha 2 pasta
  "$PY" -I -c "
import sys
try:
    lines=open(sys.argv[1],encoding='utf-8').read().splitlines()
except OSError: sys.exit(1)
if len(lines)<2: sys.exit(1)
print(lines[0]); print(lines[1])" "$1"
}

abrir_janela() {  # $1 pasta, $2 sid. Abre a TUI numa janela nova (já na sessão $2) com a trava ligada.
  local dir="$1" sid="$2" marca="$MARCA_DIR/janela-$2" run bin qdir qbin qmarca
  [ -n "$OP_BIN" ] || { echo "opencode não está no PATH. Instale o OpenCode (https://opencode.ai)." >&2; return 1; }
  bin="$OP_BIN"
  if [ "${bin#/}" = "$bin" ]; then bin="$(command -v "$bin" 2>/dev/null || echo "$bin")"; fi
  printf -v qdir '%q' "$dir"; printf -v qbin '%q' "$bin"; printf -v qmarca '%q' "$marca"
  run="cd $qdir && printf '%s\n%s\n' \"\$BASHPID\" \"\$PWD\" > $qmarca && BRIDGE_GUARD=1 $qbin --session $sid; rm -f $qmarca"
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      local w; w="$(command -v cygpath >/dev/null 2>&1 && cygpath -w "$dir" || echo "$dir")"
      # "set PWD=": o PWD herdado do Git Bash faz o opencode abrir na pasta errada.
      powershell.exe -NoProfile -Command "Start-Process cmd -WorkingDirectory '$w' -ArgumentList '/k \"set PWD=&& set BRIDGE_GUARD=1&& $bin --session $sid\"'" ;;
    Darwin)
      osascript -e "tell application \"Terminal\" to do script \"cd \\\"$dir\\\" && printf '%s\\\\n%s\\\\n' \\\$BASHPID \\\"\\\$PWD\\\" > \\\"$marca\\\" && BRIDGE_GUARD=1 $bin --session $sid\"" \
                -e 'tell application "Terminal" to activate' >/dev/null ;;
    *)
      run="$run; exec bash"
      if command -v gnome-terminal >/dev/null 2>&1; then gnome-terminal -- bash -lc "$run" >/dev/null 2>&1
      elif command -v konsole >/dev/null 2>&1; then konsole -e bash -lc "$run" >/dev/null 2>&1 &
      elif command -v x-terminal-emulator >/dev/null 2>&1; then x-terminal-emulator -e bash -lc "$run" >/dev/null 2>&1 &
      elif command -v ptyxis >/dev/null 2>&1; then ptyxis --new-window -d "$dir" -- bash -lc "$run" >/dev/null 2>&1 &
      else return 1; fi ;;
  esac
}

esperar_janela() {  # $1 sid: espera a TUI subir (marca escrita e processo opencode da sessão vivo)
  local sid="$1" marca="$MARCA_DIR/janela-$1" t0=$SECONDS
  until [ -f "$marca" ] && pgrep -f -- "opencode.*--session $sid" >/dev/null 2>&1; do
    if (( SECONDS - t0 > 30 )); then return 1; fi
    sleep 0.3
  done
  sleep 1.5  # a TUI termina de desenhar
  return 0
}

arvore() {  # o pid $1 e todos os descendentes
  [ -n "$1" ] || return 0
  echo "$1"; local f; for f in $(pgrep -P "$1" 2>/dev/null); do arvore "$f"; done
}

fechar_uma() {  # $1 arquivo de marca: encerra a janela aberta pelo oc.sh e apaga a marca
  local marca="$1" sid pid pids alvo="" p args
  sid="${marca##*/janela-}"
  pid="$(info_marca "$marca" 2>/dev/null | sed -n '1p' || true)"
  p="$pid"
  # sobe até o processo da janela do terminal (ex.: cliente ptyxis) que carrega a marca na linha de comando
  while [ -n "$p" ] && [ "$p" != "1" ] && [ "$p" != "0" ]; do
    args="$(ps -o args= -p "$p" 2>/dev/null || true)"
    if printf '%s' "$args" | grep -q -- "janela-$sid"; then alvo="$p"; fi
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)"
  done
  [ -n "$alvo" ] || alvo="$pid"
  pids="$(arvore "$alvo")"
  if [ -n "$pids" ] && ps -o args= -p "$(echo $pids | tr ' ' ',')" 2>/dev/null | grep -q -- "--session $sid"; then
    kill $pids 2>/dev/null || true
  fi
  rm -f "$marca"
}

case "$cmd" in
  open)
    DIR="$(cd "${1:?pasta do projeto/worktree}" && pwd -P)"; T="${2:?título da sessão}"
    servico
    S="$(criar "$T" "$DIR")" || { echo "OpenCode: não consegui criar a sessão." >&2; exit 1; }
    if ! abrir_janela "$DIR" "$S"; then
      echo "Não achei um terminal para abrir. Rode você mesmo, em outra janela:" >&2
      echo "  cd \"$DIR\" && BRIDGE_GUARD=1 $OP_BIN --session $S" >&2
      echo "e depois use send/wait/report com $S." >&2
      exit 1
    fi
    if ! esperar_janela "$S"; then
      echo "A janela abriu, mas a TUI do OpenCode não subiu em 30 s. Veja a janela." >&2
      exit 1
    fi
    echo "$S"
    ;;
  check)
    servico
    echo "serviço: $B"
    active="$(api -m 20 "$B/api/session/active")" || { echo "OpenCode fora do ar em $B." >&2; exit 1; }
    printf '%s' "$active" | "$PY" -I -c "
import json,sys
try: d=json.load(sys.stdin).get('data',{})
except Exception: print('resposta inválida'); sys.exit(1)
print('sessões ativas:', ', '.join(sorted(d)) if d else 'nenhuma')" || exit 1
    ;;
  new)
    T="${1:?título da sessão}"
    DIR=""
    newest=""
    for m in "$MARCA_DIR"/janela-ses_*; do
      [ -e "$m" ] || continue
      if [ -z "$newest" ] || [ "$m" -nt "$newest" ]; then newest="$m"; fi
    done
    if [ -n "$newest" ]; then DIR="$(info_marca "$newest" 2>/dev/null | sed -n '2p' || true)"; fi
    [ -n "$DIR" ] && [ -d "$DIR" ] || DIR="$(pwd -P)"
    servico
    for m in "$MARCA_DIR"/janela-ses_*; do
      [ -e "$m" ] || continue
      mdir="$(info_marca "$m" 2>/dev/null | sed -n '2p' || true)"
      [ -n "$mdir" ] && [ -d "$mdir" ] || continue
      [ "$(cd "$mdir" && pwd -P)" = "$DIR" ] || continue
      sid="${m##*/janela-}"
      st="$(estado "$sid")" || { echo "OpenCode: não consegui checar a sessão $sid." >&2; exit 1; }
      [ "$st" = livre ] || { echo "Não abri outra: há sessão ocupada ($sid) em $DIR." >&2; exit 5; }
      fechar_uma "$m"
    done
    S="$(criar "$T" "$DIR")" || { echo "OpenCode: não consegui criar a sessão." >&2; exit 1; }
    if ! abrir_janela "$DIR" "$S"; then
      echo "Não achei um terminal para abrir. Rode você mesmo, em outra janela:" >&2
      echo "  cd \"$DIR\" && BRIDGE_GUARD=1 $OP_BIN --session $S" >&2
      exit 1
    fi
    esperar_janela "$S" || { echo "A janela abriu, mas a TUI do OpenCode não subiu em 30 s. Veja a janela." >&2; exit 1; }
    echo "$S"
    ;;
  send)
    S="${1:?sid}"; T="${2:?task.md}"; H="${3:?frase}"
    [ -f "$T" ] || { echo "pacote não encontrado: $T" >&2; exit 1; }
    servico
    J="$(mktemp)"; trap 'rm -f "$J"' EXIT
    "$PY" -I -c "
import json,sys
t=open(sys.argv[1],encoding='utf-8').read()
open(sys.argv[3],'w',encoding='utf-8').write(json.dumps({'text':sys.argv[2]+'\n\n'+t}, ensure_ascii=False))
" "$T" "$H" "$J"
    if ! api -f -m 30 -X POST -H 'Content-Type: application/json' --data-binary @"$J" "$B/api/session/$S/prompt" >/dev/null; then
      echo "OpenCode: falha ao enviar o pacote para $S." >&2; exit 1
    fi
    ok=0
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      sleep "${OC_ENVIO_ESPERA:-0.25}"
      if st="$(estado "$S")" && [ "$st" = ocupada ]; then ok=2; break; fi
      if rodada_terminou "$S"; then ok=1; break; fi
    done
    [ "$ok" != 0 ] || { echo "AVISO: $S não ficou ocupada. Confira a TUI." >&2; exit 2; }
    if [ "$ok" = 2 ]; then echo "enviado: $S ocupada"; else echo "enviado: $S concluída"; fi
    ;;
  wait)
    S="${1:?sid}"; L="${2:-2700}"; t0=$SECONDS; falhas=0
    servico
    while :; do
      if st="$(estado "$S")"; then
        falhas=0
        if [ "$st" = livre ] && rodada_terminou "$S"; then break; fi
      else
        falhas=$((falhas + 1))
        (( falhas < ${OC_TENTATIVAS:-12} )) || { echo "OpenCode sem resposta válida em $B ($falhas consultas seguidas). Não sei se $S terminou: veja a janela." >&2; exit 1; }
      fi
      (( SECONDS - t0 <= L )) || { echo "timeout após ${L}s: $S ainda ocupada" >&2; exit 3; }
      sleep "${OC_INTERVALO:-2}"
    done
    echo "livre: $S após $((SECONDS - t0))s"
    ;;
  report)
    S="${1:?sid}"; O="${2:-}"
    servico
    if ! api -f -m 60 "$B/api/session/$S/message" | "$PY" -I "$D/relatorio.py" ${O:+--out "$O"}; then
      echo "OpenCode: falha ao ler o relatório de $S." >&2; exit 1
    fi
    ;;
  close)
    P="${1:?pasta do projeto/worktree}"
    DIR="$(cd "$P" && pwd -P)"
    servico
    achou=0
    for m in "$MARCA_DIR"/janela-ses_*; do
      [ -e "$m" ] || continue
      mdir="$(info_marca "$m" 2>/dev/null | sed -n '2p' || true)"
      [ -n "$mdir" ] && [ -d "$mdir" ] || continue
      [ "$(cd "$mdir" && pwd -P)" = "$DIR" ] || continue
      achou=1
      sid="${m##*/janela-}"
      st="$(estado "$sid")" || { echo "Não fechei: o OpenCode não disse se há sessão ocupada." >&2; exit 1; }
      [ "$st" = livre ] || { echo "Não fechei: há sessão ocupada ($sid) na pasta $DIR. Espere com oc.sh wait." >&2; exit 5; }
      fechar_uma "$m"
    done
    if [ "$achou" = 0 ]; then echo "janela já fechada"; exit 0; fi
    echo "fechada: $DIR"
    ;;
  *)
    sed -n '2,13p' "$0"; exit 1;;
esac
