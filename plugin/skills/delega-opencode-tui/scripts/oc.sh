#!/usr/bin/env bash
# oc.sh: fala com a TUI do OpenCode aberta com --port (padrão 4096).
#   oc.sh open <pasta> <título>          abre a TUI numa janela nova (se não estiver aberta), já com uma sessão
#                                        de nome <título> selecionada na tela; imprime o id (ses_...)
#   oc.sh check                          servidor responde? mostra a pasta e as sessões ocupadas
#   oc.sh new <título>                   cria sessão, mostra na TUI e imprime o id
#   oc.sh send <sid> <task.md> <frase>   mostra a sessão na TUI, cola frase + pacote e envia
#   oc.sh wait <sid> [timeout_s]         bloqueia até a sessão terminar (rode em background)
#   oc.sh report <sid> [out.json]        resume a última resposta: bridge-relatorio, tokens, custo, negadas
#   oc.sh close <pasta>                  fecha a janela desta porta, só se for desta pasta e sem sessão ocupada
# Variáveis: OC_PORT (padrão 4096), OC_AGENT (padrão bridge-dev), OC_MODEL (provider/model, opcional),
#            OC_INTERVALO (segundos entre consultas, padrão 10), OC_TENTATIVAS (consultas sem resposta até desistir, padrão 12).
set -euo pipefail
PORT="${OC_PORT:-4096}"; AGENT="${OC_AGENT:-bridge-dev}"
B="http://127.0.0.1:$PORT"
D="$(cd "$(dirname "$0")" && pwd)"
MARCA="$HOME/.cache/delega-opencode-tui/porta-$PORT"  # macOS e Linux: pid do shell da janela que o open abriu
PY=""  # o primeiro que roda de verdade (no Windows, "python3" pode ser o atalho da Microsoft Store, que não executa)
for p in python3 python py; do "$p" --version >/dev/null 2>&1 && { PY="$p"; break; }; done
[ -n "$PY" ] || { echo "Python 3 não encontrado no PATH (precisa de python3, python ou py)."; exit 1; }
cmd="${1:-}"; shift || true

no_ar() { curl -sf -m 20 "$B/path" >/dev/null 2>&1; }  # 0 = responde; 7 = porta fechada; outro = lento ou não é o OpenCode

estado() {  # ocupada | livre, da sessão $1 (sem $1: de qualquer uma). Falha sem resposta válida: silêncio não é "livre".
  curl -sf -m 20 "$B/session/status" 2>/dev/null | "$PY" -I -c "
import json,sys
try: d=json.load(sys.stdin)
except ValueError: sys.exit(1)
if not isinstance(d,dict): sys.exit(1)
v=[d[s] for s in (sys.argv[1:] or d) if s in d]
print('ocupada' if any(not isinstance(x,dict) or x.get('type')!='idle' for x in v) else 'livre')" "$@"
}

nativo() { command -v cygpath >/dev/null 2>&1 && cygpath -w "$1" || echo "$1"; }

mesma_pasta() {  # o OpenCode nesta porta está aberto em $1?
  curl -s -m 20 "$B/path" | "$PY" -I -c "
import json,os,sys
try: d=json.load(sys.stdin); s=d.get('directory') or d.get('worktree') or ''
except (ValueError,AttributeError): print('pasta desconhecida'); sys.exit(1)
n=lambda p: os.path.normcase(os.path.normpath(p))
print(s); sys.exit(0 if n(s)==n(sys.argv[1]) else 1)" "$(nativo "$1")"
}

mostrar() {  # põe a sessão na tela da TUI
  curl -sf -m 5 -X POST "$B/tui/select-session" -H "Content-Type: application/json" -d "{\"sessionID\":\"$1\"}" >/dev/null \
    || echo "AVISO: não consegui mostrar $1 na TUI (servidor sem TUI?)" >&2
}

criar() {
  "$PY" -I -c "import json,sys;print(json.dumps({'title':sys.argv[1]}))" "$1" \
    | curl -sf -m 10 -X POST "$B/session" -H "Content-Type: application/json" --data-binary @- \
    | "$PY" -I -c "import json,sys;print(json.load(sys.stdin)['id'])"
}

abrir_janela() {  # $1 = pasta. Abre a TUI numa janela de terminal nova, com a trava ligada.
  local dir="$1" extra="" run
  [ -n "${OC_MODEL:-}" ] && extra=" -m $OC_MODEL"
  run="mkdir -p '${MARCA%/*}'; cd '$dir' && echo \$\$ > '$MARCA' && BRIDGE_GUARD=1 opencode . --port $PORT --agent $AGENT$extra; rm -f '$MARCA'"
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      # Start-Process abre um console novo mesmo quando o Git Bash não tem janela própria.
      local w; w="$(nativo "$dir")"
      # "set PWD=": o PWD herdado do Git Bash faz o "opencode ." abrir na pasta errada.
      powershell.exe -NoProfile -Command "Start-Process cmd -WorkingDirectory '$w' -ArgumentList '/k \"title opencode $PORT && set PWD=&& set BRIDGE_GUARD=1&& opencode . --port $PORT --agent $AGENT$extra\"'" ;;
    Darwin)
      osascript -e "tell application \"Terminal\" to do script \"$run\"" \
                -e 'tell application "Terminal" to activate' >/dev/null ;;
    *)
      run="$run; exec bash"
      if command -v gnome-terminal >/dev/null 2>&1; then gnome-terminal -- bash -lc "$run"
      elif command -v konsole >/dev/null 2>&1; then konsole -e bash -lc "$run" &
      elif command -v x-terminal-emulator >/dev/null 2>&1; then x-terminal-emulator -e bash -lc "$run" &
      else return 1; fi ;;
  esac
}

arvore() {  # o pid $1 e todos os descendentes
  [ -n "$1" ] || return 0
  echo "$1"; local f; for f in $(pgrep -P "$1"); do arvore "$f"; done
}

fechar_janela() {  # encerra a janela que o open abriu nesta porta; falha se não achar nenhuma
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      powershell.exe -NoProfile -Command "
        \$j = @(Get-CimInstance Win32_Process | Where-Object { \$_.Name -eq 'cmd.exe' -and \$_.CommandLine -match 'title opencode $PORT ' })
        if (-not \$j) { exit 1 }
        \$j | ForEach-Object { taskkill.exe /PID \$_.ProcessId /T /F 2>&1 | Out-Null }; exit 0" ;;
    *)
      local pids
      pids="$(arvore "$(cat "$MARCA" 2>/dev/null)")"
      # a marca só vale se o OpenCode desta porta estiver mesmo dentro daquela janela
      [ -n "$pids" ] && ps -o args= -p "$(echo $pids | tr ' ' ',')" | grep -q -- "opencode.* --port $PORT " || return 1
      kill $pids 2>/dev/null || true; rm -f "$MARCA" ;;
  esac
}

case "$cmd" in
  open)
    DIR="$(cd "${1:?pasta do projeto/worktree}" && pwd -P)"; T="${2:?título da sessão}"
    r=0; no_ar || r=$?
    if [ "$r" != 0 ] && [ "$r" != 7 ]; then
      echo "A porta $PORT está em uso, mas não respondeu como OpenCode (lento, travado ou outro programa). Não abri outra janela."
      echo "Tente de novo ou use outra porta: OC_PORT=$((PORT + 1))."; exit 1
    fi
    if [ "$r" = 7 ]; then
      command -v opencode >/dev/null || { echo "opencode não está no PATH. Instale: npm i -g opencode-ai"; exit 1; }
      abrir_janela "$DIR" || {
        echo "Não achei um terminal para abrir. Rode você mesmo, em outra janela:"
        echo "  cd \"$DIR\" && BRIDGE_GUARD=1 opencode . --port $PORT --agent $AGENT"
        echo "e depois: oc.sh new \"$T\""; exit 1; }
      t0=$SECONDS; until no_ar || (( SECONDS - t0 > 60 )); do sleep 1; done
      no_ar || { echo "A janela abriu, mas o OpenCode não respondeu em $B em 60 s. Veja a janela."; exit 1; }
      sleep 2  # a TUI termina de desenhar antes de aceitar comandos
    fi
    if ! outra="$(mesma_pasta "$DIR")"; then
      echo "A porta $PORT já tem um OpenCode aberto em outra pasta ($outra). Não mexi nele."
      echo "Use outra porta: OC_PORT=$((PORT + 1)) oc.sh open \"$DIR\" \"$T\" (e o mesmo OC_PORT nos outros comandos)."
      exit 4
    fi
    S="$(criar "$T")"; mostrar "$S"
    echo "$S"
    ;;
  check)
    no_ar || { echo "OpenCode fora do ar em $B. Use: oc.sh open <pasta> <título>"; exit 1; }
    curl -s -m 20 "$B/path" | "$PY" -I -c "import json,sys;d=json.load(sys.stdin);print('dir:',d.get('directory') or d.get('worktree') or d)"
    echo "status: $(curl -s -m 20 "$B/session/status")"
    ;;
  new)
    S="$(criar "${1:?título}")"; mostrar "$S"; echo "$S"
    ;;
  send)
    S="${1:?sid}"; T="${2:?task.md}"; H="${3:?frase}"
    J="$(mktemp)"; trap 'rm -f "$J"' EXIT
    "$PY" -I -c "
import json,sys
t=open(sys.argv[1],encoding='utf-8').read()
open(sys.argv[3],'w',encoding='utf-8').write(json.dumps({'text':sys.argv[2]+'\n\n'+t}))
" "$T" "$H" "$J"
    mostrar "$S"
    curl -sf -m 5 -X POST "$B/tui/clear-prompt" >/dev/null
    curl -sf -m 10 -X POST "$B/tui/append-prompt" -H "Content-Type: application/json; charset=utf-8" --data-binary @"$J" >/dev/null
    curl -sf -m 5 -X POST "$B/tui/submit-prompt" >/dev/null
    sleep 5
    st="$(estado "$S")" || st="sem resposta do servidor"
    [ "$st" = ocupada ] || { echo "AVISO: $S não ficou ocupada ($st). Confira a TUI."; exit 2; }
    echo "enviado: $S ocupada"
    ;;
  wait)
    S="${1:?sid}"; L="${2:-2700}"; t0=$SECONDS; falhas=0
    while :; do
      if st="$(estado "$S")"; then
        falhas=0; [ "$st" = livre ] && break
      else
        falhas=$((falhas + 1))
        (( falhas < ${OC_TENTATIVAS:-12} )) || { echo "OpenCode sem resposta válida em $B ($falhas consultas seguidas). Não sei se $S terminou: veja a janela."; exit 1; }
      fi
      (( SECONDS - t0 <= L )) || { echo "timeout após ${L}s: $S ainda ocupada"; exit 3; }
      sleep "${OC_INTERVALO:-10}"
    done
    echo "livre: $S após $((SECONDS - t0))s"
    ;;
  report)
    S="${1:?sid}"; O="${2:-}"
    curl -sf -m 20 "$B/session/$S/message" | "$PY" -I "$D/relatorio.py" ${O:+--out "$O"}
    ;;
  close)
    P="${1:?pasta do projeto/worktree}"
    r=0; no_ar || r=$?
    [ "$r" != 7 ] || { echo "a porta $PORT já está fechada"; exit 0; }
    DIR="$(cd "$P" && pwd -P)"
    [ "$r" = 0 ] || { echo "Não fechei: a porta $PORT não respondeu como OpenCode."; exit 1; }
    outra="$(mesma_pasta "$DIR")" || { echo "Não fechei: a porta $PORT é de outra pasta ($outra)."; exit 4; }
    st="$(estado)" || { echo "Não fechei: o OpenCode não disse se há sessão ocupada."; exit 1; }
    [ "$st" = livre ] || { echo "Não fechei: há sessão ocupada na porta $PORT. Espere com oc.sh wait."; exit 5; }
    fechar_janela || { echo "Não fechei: a janela da porta $PORT não foi aberta pelo oc.sh open. Feche à mão."; exit 1; }
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      r=0; no_ar || r=$?
      [ "$r" != 7 ] || { echo "fechada: porta $PORT"; exit 0; }
      sleep 1
    done
    echo "Mandei fechar, mas a porta $PORT ainda responde. Veja a janela."; exit 1
    ;;
  *)
    sed -n '2,13p' "$0"; exit 1;;
esac
