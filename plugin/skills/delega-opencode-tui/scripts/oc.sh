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
py() { command "$PY" -X utf8 -I "$@" | tr -d '\r'; }  # no Windows, o Python termina a linha com \r\n e lê a entrada em cp1252
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) WINDOWS=1 ;; *) WINDOWS="" ;; esac
JANELA_PADRAO="A janela abriu, mas a TUI do OpenCode não subiu em 30 s. Veja a janela."
SEM_JANELA="Não achei um terminal para abrir. Rode você mesmo, em outra janela:"
if [ -n "$WINDOWS" ]; then SEM_JANELA="O Windows não abriu a janela; o motivo está acima. Rode você mesmo, em outro Git Bash:"; fi
MOTIVO="$JANELA_PADRAO"  # o que dizer quando a janela não sobe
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
    PW="$(py -c "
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
  printf '%s' "$raw" | py -c "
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
  printf '%s' "$raw" | py -c "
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
  printf '%s' "$raw" | py -c "
import json,os,sys
try: d=json.load(sys.stdin)['data']['location']['directory']
except (ValueError,KeyError,TypeError): sys.exit(1)
n=lambda p: os.path.normcase(os.path.realpath(p))
sys.exit(0 if isinstance(d,str) and d and n(d)==n(sys.argv[1]) else 1)" "$2"
}

criar() {  # $1 título, $2 pasta; imprime o id da sessão só depois de confirmar a pasta
  local titulo="$1" dir="$2" body resp sid ag
  if [ -n "$WINDOWS" ]; then dir="$(cygpath -m "$dir")" || return 1; fi
  body="$(py -c 'import json,sys;print(json.dumps({"title":sys.argv[1],"location":{"directory":sys.argv[2]}}))' "$titulo" "$dir")"
  resp="$(api -f -m 20 -X POST -H 'Content-Type: application/json' -d "$body" "$B/api/session")" || return 1
  sid="$(printf '%s' "$resp" | py -c 'import json,sys;print(json.load(sys.stdin)["data"]["id"])')" || return 1
  # o id entra em linha de comando, URL e nome de arquivo
  case "$sid" in ses_*[!A-Za-z0-9_-]*|ses_) sid="" ;; ses_*) ;; *) sid="" ;; esac
  [ -n "$sid" ] || { echo "OpenCode: o serviço devolveu um id de sessão inválido. Parei antes de abrir a janela." >&2; return 1; }
  na_pasta "$sid" "$dir" || { echo "OpenCode: a sessão $sid não ficou na pasta $dir. Parei antes de abrir a janela; nada foi enviado ao modelo." >&2; return 1; }
  ag="$(py -c 'import json,sys;print(json.dumps({"agent":sys.argv[1]}))' "$AGENT")"
  api -f -m 20 -X POST -H 'Content-Type: application/json' -d "$ag" "$B/api/session/$sid/agent" >/dev/null || return 1
  printf '%s' "$sid"
}

info_marca() {  # $1 arquivo de marca → linha 1 pid, linha 2 pasta
  py -c "
import sys
try:
    lines=open(sys.argv[1],encoding='utf-8').read().splitlines()
except OSError: sys.exit(1)
if len(lines)<2: sys.exit(1)
print(lines[0]); print(lines[1])" "$1"
}

win() {  # $1 ação, o resto VAR=valor para o PowerShell. O script vai pronto; os dados, por variável: sem aspas para escapar.
  local acao="$1" script; shift
  case "$acao" in
    abrir) script='
      [Console]::OutputEncoding = [Text.Encoding]::UTF8
      try {
        # O cmd procura primeiro na pasta atual, que é a do projeto: caminho completo e busca na pasta desligada.
        $env:NoDefaultCurrentDirectoryInExePath = "1"
        $b = $env:OC_BIN
        if (-not [IO.Path]::GetExtension($b)) { $b = ".exe", ".cmd", ".bat" | ForEach-Object { $env:OC_BIN + $_ } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1 }
        if (-not $b -or -not (Test-Path -LiteralPath $b)) { throw ("Não achei o executável do OpenCode em " + $env:OC_BIN + " (.exe, .cmd ou .bat). Reinstale o OpenCode ou aponte OC_OPENCODE para ele.") }
        $q = [string][char]34
        # "set PWD=": o PWD herdado do Git Bash faz o opencode abrir na pasta errada.
        $c = "/k " + $q + "set PWD=&& set BRIDGE_GUARD=1&& " + $q + $b + $q + " --session " + $env:OC_SID + $q
        $p = Start-Process $env:ComSpec -WorkingDirectory $env:OC_PASTA -ArgumentList $c -PassThru -ErrorAction Stop
        [Console]::Out.Write($p.Id)
      } catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }' ;;
    # 0 subiu · 2 a janela fechou · 3 aberta sem o OpenCode · 4 o Windows não deixou consultar
    esperar) script='
      $fim = (Get-Date).AddSeconds(30); $vistos = 0
      do {
        if (-not (Get-Process -Id $env:OC_JANELA -ErrorAction SilentlyContinue)) { exit 2 }
        try { $filhos = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId=" + $env:OC_JANELA) -ErrorAction Stop) } catch { exit 4 }
        if (@($filhos | Where-Object { $_.CommandLine -like ("*" + $env:OC_SID + "*") }).Count) { $vistos++ } else { $vistos = 0 }
        if ($vistos -ge 3) { exit 0 }
        Start-Sleep -Milliseconds 500
      } while ((Get-Date) -lt $fim)
      exit 3' ;;
    # 0 viva ou encerrada · 10 já não existe (1 é erro do próprio PowerShell) · 4 o Windows não deixou consultar · 5 não encerrou
    # Confere a sessão na linha de comando: o Windows reaproveita o número do processo.
    viva|fechar) script='
      try { $j = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $env:OC_JANELA) -ErrorAction Stop } catch { exit 4 }
      if (-not $j -or $j.Name -ne "cmd.exe") { exit 10 }
      if (-not $j.CommandLine) { exit 4 }
      if ($j.CommandLine -notlike ("*" + $env:OC_SID + "*")) { exit 10 }
      if ($env:OC_ACAO -eq "viva") { exit 0 }
      taskkill.exe /PID $env:OC_JANELA /T /F | Out-Null
      foreach ($n in 1..10) {
        if (-not (Get-Process -Id $env:OC_JANELA -ErrorAction SilentlyContinue)) { exit 0 }
        Start-Sleep -Milliseconds 200
      }
      exit 5' ;;
  esac
  env OC_ACAO="$acao" "$@" powershell.exe -NoProfile -NonInteractive -Command "$script"
}

comando_manual() {  # $1 pasta, $2 sid: a linha que a pessoa cola no terminal
  printf '  cd %q && BRIDGE_GUARD=1 %q --session %s\n' "$1" "${OP_BIN:-opencode}" "$2"
}

abrir_no_windows() {  # $1 pasta, $2 sid, $3 marca, $4 caminho completo do opencode. Quem escreve a marca é este script, não a janela.
  local id
  case "$4" in /*|[A-Za-z]:*) ;; *) echo "O caminho do OpenCode não é completo ($4). Aponte OC_OPENCODE para o executável." >&2; return 1 ;; esac
  # antes de abrir: sem a marca, a janela ficaria aberta e fora do alcance do close
  { : > "$3.teste" && rm -f "$3.teste"; } 2>/dev/null || { echo "Não consigo gravar em $MARCA_DIR, onde guardo quais janelas abri. Libere a escrita nessa pasta." >&2; return 1; }
  id="$(win abrir OC_PASTA="$(cygpath -w "$1")" OC_BIN="$(cygpath -w "$4")" OC_SID="$2" | tr -d '\r\n')" || return 1
  case "$id" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n%s\n' "$id" "$1" > "$3"
}

esperar_no_windows() {  # $1 sid, $2 marca. Em caso de falha, MOTIVO diz o que houve e o que fazer.
  local id dir rc=0
  id="$(info_marca "$2" | sed -n '1p')"; dir="$(info_marca "$2" | sed -n '2p')"
  win esperar OC_JANELA="$id" OC_SID="$1" >/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    2) rm -f "$2"
       MOTIVO="A janela abriu e fechou antes de o OpenCode subir. Rode 'opencode --version' no Prompt de Comando do Windows: se falhar lá, reinstale o OpenCode ou aponte OC_OPENCODE para o executável." ;;
    3) MOTIVO="$JANELA_PADRAO Leia a mensagem na janela (comando não encontrado, falta de login ou erro de config), corrija, feche com: oc.sh close \"$dir\" e abra de novo." ;;
    *) MOTIVO="A janela abriu, mas o Windows não deixou consultar os processos (código $rc), então não sei se o OpenCode subiu. No PowerShell, rode 'Get-CimInstance Win32_Process' e veja o erro. Se a TUI estiver aberta na janela, feche-a antes de tentar de novo." ;;
  esac
  return 1
}

janela_viva() {  # $1 marca. 0 viva, 10 fechada, outro: não deu para saber. Fora do Windows a própria janela apaga a marca ao fechar.
  [ -n "$WINDOWS" ] || return 0
  win viva OC_JANELA="$(info_marca "$1" | sed -n '1p')" OC_SID="${1##*/janela-}" >/dev/null 2>&1
}

abrir_janela() {  # $1 pasta, $2 sid. Abre a TUI numa janela nova (já na sessão $2) com a trava ligada.
  local dir="$1" sid="$2" marca="$MARCA_DIR/janela-$2" run bin qdir qbin qmarca
  [ -n "$OP_BIN" ] || { echo "opencode não está no PATH. Instale o OpenCode (https://opencode.ai)." >&2; return 1; }
  bin="$OP_BIN"
  if [ "${bin#/}" = "$bin" ]; then bin="$(command -v "$bin" 2>/dev/null || echo "$bin")"; fi
  if [ -n "$WINDOWS" ]; then abrir_no_windows "$dir" "$sid" "$marca" "$bin"; return; fi
  printf -v qdir '%q' "$dir"; printf -v qbin '%q' "$bin"; printf -v qmarca '%q' "$marca"
  run="cd $qdir && printf '%s\n%s\n' \"\$BASHPID\" \"\$PWD\" > $qmarca && BRIDGE_GUARD=1 $qbin --session $sid; rm -f $qmarca"
  case "$(uname -s)" in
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
  if [ -n "$WINDOWS" ]; then esperar_no_windows "$sid" "$marca"; return; fi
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

sem_controle() {  # $1 marca, $2 código do win: a janela pode estar aberta, então a marca fica
  local porque="não deixou consultar a janela"; if [ "$2" = 5 ]; then porque="não encerrou a janela"; fi
  echo "O Windows $porque da sessão ${1##*/janela-} (código $2). Feche a janela você mesmo, apague $1 e repita." >&2
}

fechar_uma() {  # $1 arquivo de marca: encerra a janela aberta pelo oc.sh e apaga a marca
  local marca="$1" sid pid pids alvo="" p args rc=0
  sid="${marca##*/janela-}"
  pid="$(info_marca "$marca" 2>/dev/null | sed -n '1p' || true)"
  if [ -n "$WINDOWS" ]; then
    win fechar OC_JANELA="$pid" OC_SID="$sid" >/dev/null 2>&1 || rc=$?
    case "$rc" in 0|10) ;; *) sem_controle "$marca" "$rc"; return 1 ;; esac
    rm -f "$marca"; return
  fi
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
      echo "$SEM_JANELA" >&2
      comando_manual "$DIR" "$S" >&2
      echo "e depois use send/wait/report com $S." >&2
      exit 1
    fi
    if ! esperar_janela "$S"; then
      echo "$MOTIVO" >&2
      exit 1
    fi
    echo "$S"
    ;;
  check)
    servico
    echo "serviço: $B"
    active="$(api -m 20 "$B/api/session/active")" || { echo "OpenCode fora do ar em $B." >&2; exit 1; }
    printf '%s' "$active" | py -c "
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
      rc=0; janela_viva "$m" || rc=$?
      if [ "$rc" = 10 ]; then rm -f "$m"; continue; fi
      [ "$rc" = 0 ] || { sem_controle "$m" "$rc"; exit 1; }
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
      echo "$SEM_JANELA" >&2
      comando_manual "$DIR" "$S" >&2
      exit 1
    fi
    esperar_janela "$S" || { echo "$MOTIVO" >&2; exit 1; }
    echo "$S"
    ;;
  send)
    S="${1:?sid}"; T="${2:?task.md}"; H="${3:?frase}"
    [ -f "$T" ] || { echo "pacote não encontrado: $T" >&2; exit 1; }
    servico
    J="$(mktemp)"; trap 'rm -f "$J"' EXIT
    py -c "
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
    if ! api -f -m 60 "$B/api/session/$S/message" | py "$D/relatorio.py" ${O:+--out "$O"}; then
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
