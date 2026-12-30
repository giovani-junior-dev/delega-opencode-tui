// oc.sh contra o serviço v2 falso (API /api autenticada). node --test tests/oc.test.js
const { describe, test } = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const http = require("node:http")
const os = require("node:os")
const path = require("node:path")
const { spawn, spawnSync } = require("node:child_process")

const WIN = process.platform === "win32"
const OC = path.resolve(__dirname, "..", "plugin", "skills", "delega-opencode-tui", "scripts", "oc.sh")
const BASH = WIN ? path.resolve(spawnSync("git", ["--exec-path"], { encoding: "utf8" }).stdout.trim(), "../../../bin/bash.exe") : "bash"

const baseEnv = (env = {}) => {
  const e = { ...process.env, OC_SERVICE_PASSWORD: "teste", OC_INTERVALO: "0.05", OC_TENTATIVAS: "2",
    OC_ENVIO_ESPERA: "0.01", OC_HTTP_TIMEOUT: "5", ...env }
  delete e.XDG_CACHE_HOME
  return e
}
const oc = (url, args, env = {}, cwd) => new Promise(ok => {
  const p = spawn(BASH, [OC, ...args], { env: baseEnv({ OC_SERVICE_URL: url, ...env }), cwd, windowsHide: true })
  let saida = ""
  p.stdout.on("data", d => { saida += d }); p.stderr.on("data", d => { saida += d })
  p.on("close", codigo => ok({ codigo, saida }))
})
const servidor = async (t, fn) => {
  const pedidos = []
  const s = http.createServer((req, res) => {
    let body = ""
    req.on("data", d => { body += d })
    req.on("end", () => {
      pedidos.push({ method: req.method, url: req.url, body })
      fn(req, res, { body, pedidos })
      if (!res.writableEnded && !res.headersSent) { res.statusCode = 404; res.end("not found") }
    })
  })
  await new Promise(ok => s.listen(0, "127.0.0.1", ok))
  t.after(() => { s.closeAllConnections(); s.close() })
  return { url: `http://127.0.0.1:${s.address().port}`, pedidos }
}
const json = v => (req, res) => res.end(JSON.stringify(v))
const pasta = t => {
  const d = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), "oc-")))
  t.after(() => fs.rmSync(d, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }))
  return d
}
const dorminhoco = t => {
  const x = spawn(process.execPath, ["-e", "setInterval(() => {}, 1e6)", "--session", "ses_a"], { windowsHide: true })
  t.after(() => { try { x.kill() } catch {} })
  return x
}

describe("oc.sh", { concurrency: true }, () => {
test("wait: espera a sessão sair do active e chegar ao idle", async t => {
  let ativos = 0, msgs = 0
  const { url, pedidos } = await servidor(t, (req, res) => {
    if (req.method === "GET" && req.url === "/api/session/active") {
      ativos++
      res.end(JSON.stringify({ data: ativos < 3 ? { ses_a: { type: "running" } } : {} }))
    } else if (req.method === "GET" && req.url === "/api/session/ses_a/message") {
      msgs++
      res.end(JSON.stringify({ data: msgs < 2 ? [{ type: "user", time: { created: 1 } }]
        : [{ type: "idle", time: { created: 9 } }, { type: "user", time: { created: 1 } }] }))
    }
  })
  const r = await oc(url, ["wait", "ses_a", "60"])
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /livre: ses_a após \d+s/); assert.equal(ativos, 4); assert.equal(msgs, 2)
  assert.ok(pedidos.some(p => p.url === "/api/session/ses_a/message"))
})

test("wait: resposta inválida não conta como terminou; sessão presa dá timeout", async t => {
  const ruim = await servidor(t, (req, res) => {
    if (req.url === "/api/session/active") { res.statusCode = 500; res.end("erro") }
  })
  const fora = await oc(ruim.url, ["wait", "ses_a", "60"])
  assert.equal(fora.codigo, 1, fora.saida); assert.match(fora.saida, /sem resposta válida/); assert.doesNotMatch(fora.saida, /livre/)

  const presa = await servidor(t, (req, res) => {
    if (req.url === "/api/session/active") res.end(JSON.stringify({ data: { ses_a: { type: "running" } } }))
  })
  const r = await oc(presa.url, ["wait", "ses_a", "1"], { OC_INTERVALO: "0.2" })
  assert.equal(r.codigo, 3, r.saida); assert.match(r.saida, /timeout/)
})

test("send: posta o pacote em JSON UTF-8, vê a sessão ocupada e não gera AVISO", async t => {
  const tarefa = path.join(pasta(t), "t.md"); fs.writeFileSync(tarefa, "ação")
  const { url, pedidos } = await servidor(t, (req, res, { body }) => {
    if (req.method === "POST" && req.url === "/api/session/ses_a/prompt") {
      const j = JSON.parse(body)
      assert.match(j.text, /^frase\n\nação$/); res.end(JSON.stringify({ data: { id: "msg_1", type: "user" } }))
    } else if (req.method === "GET" && req.url === "/api/session/active") {
      res.end(JSON.stringify({ data: { ses_a: { type: "running" } } }))
    }
  })
  const r = await oc(url, ["send", "ses_a", tarefa, "frase"])
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /enviado: ses_a ocupada/); assert.doesNotMatch(r.saida, /AVISO/)
  assert.ok(pedidos.some(p => p.method === "POST" && p.url === "/api/session/ses_a/prompt"))
})

test("send: AVISO quando a sessão não fica ocupada nem termina", async t => {
  const tarefa = path.join(pasta(t), "t.md"); fs.writeFileSync(tarefa, "x")
  const { url } = await servidor(t, (req, res) => {
    if (req.method === "POST" && req.url === "/api/session/ses_a/prompt") res.end(JSON.stringify({ data: { id: "msg_1" } }))
    else if (req.url === "/api/session/active") res.end(JSON.stringify({ data: {} }))
    else if (req.url === "/api/session/ses_a/message") res.end(JSON.stringify({ data: [{ type: "user", time: { created: 1 } }] }))
  })
  const r = await oc(url, ["send", "ses_a", tarefa, "frase"])
  assert.equal(r.codigo, 2, r.saida); assert.match(r.saida, /AVISO/)
})

test("report: lê o formato v2 e resume a rodada", async t => {
  const bloco = "```json bridge-relatorio\n" + JSON.stringify({ status: "done", req: { "REQ-1": "a.js:1" } }) + "\n```"
  const payload = { data: [
    { type: "idle", time: { created: 30 }, outcome: "succeeded" },
    { type: "assistant", time: { created: 20 }, model: { providerID: "opencode-go", id: "glm" }, tokens: { input: 7, output: 3, reasoning: 1, cache: { read: 2 } }, cost: 0.1,
      content: [{ type: "text", text: bloco }] },
    { type: "user", time: { created: 10 }, text: "r1" },
  ] }
  const { url } = await servidor(t, (req, res) => { if (req.url === "/api/session/ses_a/message") res.end(JSON.stringify(payload)) })
  const r = await oc(url, ["report", "ses_a"])
  assert.equal(r.codigo, 0, r.saida)
  const out = JSON.parse(r.saida)
  assert.equal(out.motivo, "done"); assert.equal(out.modelo, "opencode-go/glm"); assert.equal(out.tokens.input, 7)
})

test("check: confirma o serviço e mostra sessões ativas", async t => {
  const { url } = await servidor(t, (req, res) => {
    if (req.url === "/api/session/active") res.end(JSON.stringify({ data: { ses_a: { type: "running" } } }))
  })
  const r = await oc(url, ["check"])
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /serviço: http/); assert.match(r.saida, /ses_a/)
})

// Como o OpenCode 2.6.6: a pasta só vale em location.directory; sem ela, a sessão nasce em outro lugar (a pasta do serviço).
const servico = (t, casa, { pastaDe = b => b.location?.directory ?? casa, semLeitura = false } = {}) => {
  const sessoes = {}
  return servidor(t, (req, res, { body }) => {
    const [, id, acao] = req.url.match(/^\/api\/session\/(ses_[a-z]+)(\/agent)?$/) ?? []
    if (req.method === "POST" && req.url === "/api/session") {
      sessoes.ses_nova = { id: "ses_nova", location: { directory: pastaDe(JSON.parse(body)) } }
      res.end(JSON.stringify({ data: { id: "ses_nova" } }))
    } else if (req.method === "GET" && req.url === "/api/session/active") res.end(JSON.stringify({ data: {} }))
    else if (id && acao && req.method === "POST") res.end("{}")
    else if (id && !acao && req.method === "GET" && !semLeitura) res.end(JSON.stringify({ data: sessoes[id] }))
  }).then(s => ({ ...s, sessoes }))
}
// Terminal e OpenCode falsos: a "janela" só registra a pasta em que abriu e fica viva até o close.
const terminal = t => {
  const casa = pasta(t), bin = pasta(t)
  fs.writeFileSync(path.join(bin, "gnome-terminal"), '#!/bin/bash\nsetsid bash -c "$4" </dev/null >/dev/null 2>&1 &\n', { mode: 0o755 })
  fs.writeFileSync(path.join(bin, "opencode"), '#!/bin/bash\npwd >> "$HOME/janelas"\nsleep 60\n', { mode: 0o755 })
  const env = { HOME: casa, PATH: bin + path.delimiter + process.env.PATH, OC_OPENCODE: path.join(bin, "opencode") }
  return { casa, env, janelas: () => fs.existsSync(path.join(casa, "janelas")) ? fs.readFileSync(path.join(casa, "janelas"), "utf8").trim().split("\n") : [] }
}
const soLinux = { skip: process.platform !== "linux" && "usa um gnome-terminal falso" }

for (const cmd of ["open", "new"]) test(`${cmd}: a sessão nasce na pasta pedida, com espaço e acento`, soLinux, async t => {
  const { casa, env, janelas } = terminal(t), dir = path.join(pasta(t), "minha ação")
  fs.mkdirSync(dir)
  const { url, sessoes } = await servico(t, casa)
  const r = await oc(url, cmd === "open" ? ["open", dir, "01-x"] : ["new", "01-x"], env, dir)
  try {
    assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /^ses_nova$/m)
    assert.equal(sessoes.ses_nova.location.directory, dir); assert.deepEqual(janelas(), [dir])
  } finally { await oc(url, ["close", dir], env) }
})

test("open e new: pasta errada ou sem confirmação para com erro, sem janela e sem pacote", soLinux, async t => {
  for (const opcoes of [{ pastaDe: () => os.homedir() }, { pastaDe: () => undefined }, { semLeitura: true }]) {
    for (const cmd of ["open", "new"]) {
      const { casa, env, janelas } = terminal(t), dir = pasta(t)
      const { url, pedidos } = await servico(t, casa, opcoes)
      const r = await oc(url, cmd === "open" ? ["open", dir, "01-x"] : ["new", "01-x"], env, dir)
      await oc(url, ["close", dir], env)
      assert.equal(r.codigo, 1, r.saida); assert.match(r.saida, /pasta/); assert.doesNotMatch(r.saida, /^ses_nova$/m)
      assert.deepEqual(janelas(), []); assert.ok(!pedidos.some(p => p.url.endsWith("/prompt")))
    }
  }
})

// Git Bash simulado: sem pgrep nem ps e com um PowerShell falso; com cr, o Python termina a linha com \r\n.
// "janela" escolhe o que o Windows faria: abre, recusa, fecha sozinha, trava sem OpenCode ou não deixa consultar.
const windows = (t, janela = "abre", cr = false) => {
  const casa = pasta(t), bin = pasta(t), log = path.join(casa, "powershell.log")
  const script = (nome, corpo) => fs.writeFileSync(path.join(bin, nome), `#!/bin/bash\n${corpo}\n`, { mode: 0o755 })
  const python = spawnSync("bash", ["-c", "command -v python3"], { encoding: "utf8" }).stdout.trim()
  script("uname", "echo MINGW64_NT-10.0-26100")
  script("cygpath", `p="$2"; [ "$1" = -w ] && p="\${p//\\//\\\\}"; echo "C:$p"`)
  script("pgrep", "exit 127"); script("ps", "exit 127")
  if (cr) script("python3", `set -o pipefail; "${python}" "$@" | sed 's/$/\\r/'`)
  script("opencode", "exit 0")
  script("powershell.exe", `echo "$OC_ACAO|$OC_PASTA|$OC_BIN|$OC_SID|$OC_JANELA" >> "${log}"
case "$OC_ACAO" in
  abrir) ${janela === "recusa" ? 'echo "Acesso negado" >&2; exit 1' : 'printf "4242\\r\\n"'} ;;
  esperar) exit ${{ abre: 0, "fecha sozinha": 2, trava: 3, "sem consulta": 4 }[janela] ?? 0} ;;
  viva) exit ${{ "fechada à mão": 10, "sem consulta": 4, "PowerShell quebrado": 1 }[janela] ?? 0} ;;
  fechar) exit ${{ "não fecha": 5, "sem consulta": 4, "PowerShell quebrado": 1 }[janela] ?? 0} ;;
esac`)
  const env = { HOME: casa, PATH: bin + path.delimiter + process.env.PATH }
  const marca = (sid, dir) => {
    const m = path.join(casa, ".cache", "delega-opencode-tui", `janela-${sid}`)
    fs.mkdirSync(path.dirname(m), { recursive: true }); fs.writeFileSync(m, `4242\n${dir}\n`)
    return m
  }
  return { casa, bin, env, script, marca, chamadas: () => fs.existsSync(log) ? fs.readFileSync(log, "utf8").trim().split("\n").map(l => l.split("|")) : [] }
}

for (const cmd of ["open", "new"]) test(`Windows, ${cmd}: abre sem depender da marca da janela nem do pgrep`, soLinux, async t => {
  const { casa, bin, env, chamadas } = windows(t, "abre", cmd === "new"), dir = path.join(pasta(t), "minha ação")
  fs.mkdirSync(dir)
  const { url, sessoes } = await servico(t, casa)
  const r = await oc(url, cmd === "open" ? ["open", dir, "01-x"] : ["new", "01-x"], env, dir)
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /^ses_nova$/m)
  assert.equal(sessoes.ses_nova.location.directory, `C:${dir}`)
  const [abrir, esperar] = chamadas()
  assert.deepEqual(abrir.slice(0, 4), ["abrir", `C:${dir.replaceAll("/", "\\")}`, `C:${bin.replaceAll("/", "\\")}\\opencode`, "ses_nova"])
  assert.deepEqual([esperar[0], esperar[3], esperar[4]], ["esperar", "ses_nova", "4242"])

  const f = await oc(url, ["close", dir], env)
  assert.equal(f.codigo, 0, f.saida); assert.match(f.saida, /fechada/)
  assert.deepEqual(chamadas().at(-1).filter(Boolean), ["fechar", "ses_nova", "4242"])
  assert.match((await oc(url, ["close", dir], env)).saida, /janela já fechada/)
})

test("Windows: OC_OPENCODE vai para o PowerShell como caminho do Windows", soLinux, async t => {
  const { casa, env, chamadas } = windows(t), dir = pasta(t), { url } = await servico(t, casa)
  const r = await oc(url, ["open", dir, "01-x"], { ...env, OC_OPENCODE: "/c/meus programas/opencode.exe" })
  assert.equal(r.codigo, 0, r.saida); assert.equal(chamadas()[0][2], 'C:\\c\\meus programas\\opencode.exe')
})

for (const [janela, motivo, acao] of [
  ["recusa", /Acesso negado/, /Rode você mesmo/],
  ["fecha sozinha", /fechou/, /opencode --version/],
  ["trava", /não subiu em 30 s/, /mensagem na janela.*oc\.sh close/s],
  ["sem consulta", /não deixou consultar/, /Get-CimInstance/],
]) test(`Windows, janela que ${janela}: diz o motivo e o que fazer, sem dar a sessão como aberta`, soLinux, async t => {
  const { casa, env } = windows(t, janela), dir = pasta(t), { url, pedidos } = await servico(t, casa)
  const r = await oc(url, ["open", dir, "01-x"], env)
  assert.equal(r.codigo, 1, r.saida); assert.match(r.saida, motivo); assert.match(r.saida, acao); assert.doesNotMatch(r.saida, /^ses_nova$/m)
  assert.ok(!pedidos.some(p => p.url.endsWith("/prompt")))
})

test("Windows, new: janela fechada à mão não puxa a sessão nova para a pasta antiga", soLinux, async t => {
  const { casa, env, marca } = windows(t, "fechada à mão"), antiga = pasta(t), atual = pasta(t), { url, sessoes } = await servico(t, casa)
  marca("ses_a", antiga)
  const r = await oc(url, ["new", "01-x"], env, atual)
  assert.equal(r.codigo, 0, r.saida); assert.equal(sessoes.ses_nova.location.directory, `C:${atual}`)
})

for (const janela of ["não fecha", "sem consulta", "PowerShell quebrado"]) for (const cmd of ["close", "new"])
test(`Windows, ${cmd}, janela que ${janela}: para com erro, guarda a marca e não abre outra`, soLinux, async t => {
  const { casa, env, marca } = windows(t, janela), dir = pasta(t), { url, sessoes } = await servico(t, casa), m = marca("ses_a", dir)
  const r = await oc(url, cmd === "close" ? ["close", dir] : ["new", "01-x"], env, dir)
  assert.equal(r.codigo, 1, r.saida); assert.match(r.saida, /feche a janela/i); assert.doesNotMatch(r.saida, /^fechada/m)
  assert.ok(fs.existsSync(m)); assert.equal(sessoes.ses_nova, undefined)
})

test("Windows: funciona quando só o launcher py existe", soLinux, async t => {
  const { casa, env, script } = windows(t), dir = pasta(t), { url } = await servico(t, casa)
  const real = spawnSync("bash", ["-c", "command -v python3"], { encoding: "utf8" }).stdout.trim()
  script("python3", "exit 127"); script("python", "exit 127"); script("py", `exec "${real}" "$@"`)
  const r = await oc(url, ["open", dir, "01-x"], { ...env, FUNCNEST: "20" })  // FUNCNEST corta uma recursão
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /^ses_nova$/m)
})

for (const cmd of ["open", "new"]) test(`Windows, ${cmd}: o comando para abrir à mão funciona com espaço e $ no caminho`, soLinux, async t => {
  const { casa, bin, env, script } = windows(t, "recusa"), dir = path.join(pasta(t), "minha loja $2026"), { url } = await servico(t, casa)
  fs.mkdirSync(dir); fs.mkdirSync(path.join(bin, "meus $Apps")); script("meus $Apps/opencode", 'echo "$PWD|$*"')
  const r = await oc(url, cmd === "open" ? ["open", dir, "01-x"] : ["new", "01-x"], { ...env, OC_OPENCODE: path.join(bin, "meus $Apps", "opencode") }, dir)
  assert.equal(r.codigo, 1, r.saida)
  const linha = r.saida.split("\n").find(l => l.startsWith("  cd "))
  assert.equal(spawnSync("bash", ["-c", linha], { encoding: "utf8" }).stdout.trim(), `${dir}|--session ses_nova`)
})

test("Windows, open: sem poder gravar a marca, para antes de abrir a janela", soLinux, async t => {
  const { casa, env, chamadas } = windows(t), dir = pasta(t), { url } = await servico(t, casa)
  fs.writeFileSync(path.join(casa, ".cache"), "")  // ocupa o lugar da pasta do cache
  const r = await oc(url, ["open", dir, "01-x"], env)
  assert.equal(r.codigo, 1, r.saida); assert.match(r.saida, /Não consigo gravar em/); assert.deepEqual(chamadas(), [])
})

test("open: recusa id de sessão com caractere de comando", soLinux, async t => {
  const { env, chamadas } = windows(t), dir = pasta(t), sid = "ses_a&calc"
  const { url } = await servidor(t, (req, res) => res.end(JSON.stringify({ data: { id: sid, location: { directory: `C:${dir}` } } })))
  const r = await oc(url, ["open", dir, "01-x"], env)
  assert.equal(r.codigo, 1, r.saida); assert.match(r.saida, /id de sessão inválido/); assert.deepEqual(chamadas(), [])
})

// Os trechos de PowerShell rodam no pwsh de verdade; só os comandos que existem apenas no Windows são simulados.
const semPwsh = { skip: (process.platform !== "linux" && "simula o Windows") || (spawnSync("pwsh", ["-v"]).status !== 0 && "precisa do pwsh") }
const ps = (t, acao, dados, simulado) => {
  const funcao = fs.readFileSync(OC, "utf8").match(/^win\(\) \{[\s\S]*?^\}/m)[0], bin = pasta(t)
  fs.writeFileSync(path.join(bin, "powershell.exe"), `#!/bin/bash\nexec pwsh -NoProfile -NonInteractive -Command "$SIMULADO
\${@: -1}"\n`, { mode: 0o755 })
  const vars = Object.entries({ OC_JANELA: "999999", OC_SID: "ses_a", ...dados }).map(([k, v]) => `${k}=${v}`)
  const r = spawnSync("bash", ["-c", `${funcao}\nwin "$@"`, "x", acao, ...vars], { encoding: "utf8",
    env: { ...process.env, PATH: bin + path.delimiter + process.env.PATH, NoDefaultCurrentDirectoryInExePath: "", ComSpec: "C:\\Windows\\cmd.exe", SIMULADO: simulado } })
  return { codigo: r.status, saida: r.stdout + r.stderr }
}
const PROCESSO = (nome, linha) => `function Get-CimInstance { [pscustomobject]@{ Name = '${nome}'; CommandLine = ${linha} } };`
const CMD = PROCESSO("cmd.exe", "'cmd /k opencode --session ses_a'")

test("PowerShell, abrir: usa o executável achado no PATH, nunca um homônimo da pasta do projeto", semPwsh, t => {
  const bin = path.join(pasta(t), "meus programas"), projeto = pasta(t); fs.mkdirSync(bin)
  for (const f of [path.join(bin, "opencode"), path.join(bin, "opencode.cmd"), path.join(projeto, "opencode.exe")]) fs.writeFileSync(f, "")
  const simulado = "function Start-Process { param($FilePath,$WorkingDirectory,$ArgumentList,[switch]$PassThru) [Console]::Error.WriteLine($FilePath + '|' + $ArgumentList + '|' + $env:NoDefaultCurrentDirectoryInExePath); [pscustomobject]@{Id=4242} };"
  const r = ps(t, "abrir", { OC_PASTA: projeto, OC_BIN: path.join(bin, "opencode") }, simulado)
  assert.equal(r.codigo, 0, r.saida)
  assert.ok(r.saida.includes(`C:\\Windows\\cmd.exe|/k "set PWD=&& set BRIDGE_GUARD=1&& "${bin}/opencode.cmd" --session ses_a"|1`), r.saida)
  const f = ps(t, "abrir", { OC_PASTA: projeto, OC_BIN: path.join(bin, "nada") }, simulado)
  assert.equal(f.codigo, 1, f.saida); assert.match(f.saida, /Não achei o executável.*nada/); assert.doesNotMatch(f.saida, /4242/)
})

for (const [nome, simulado, viva, fechar] of [
  ["encerra", CMD + "function taskkill.exe { $global:LASTEXITCODE = 0 }; function Get-Process {};", 0, 0],
  ["acesso negado", CMD + "function taskkill.exe { $global:LASTEXITCODE = 1 }; function Get-Process { 1 };", 0, 5],
  ["consulta falhou", "function Get-CimInstance { throw 'negado' };", 4, 4],
  ["linha de comando oculta", PROCESSO("cmd.exe", "$null"), 4, 4],
  ["processo ausente", "function Get-CimInstance {};", 10, 10],
  ["número reaproveitado", PROCESSO("notepad.exe", "$null"), 10, 10],
]) test(`PowerShell, viva e fechar: ${nome}`, semPwsh, t => {
  const v = ps(t, "viva", {}, simulado); assert.equal(v.codigo, viva, v.saida)
  const f = ps(t, "fechar", {}, simulado); assert.equal(f.codigo, fechar, f.saida)
})

test("Windows, wait e send: o \\r do Python não esconde o fim da rodada", soLinux, async t => {
  const { env } = windows(t, "abre", true), tarefa = path.join(pasta(t), "t.md"); fs.writeFileSync(tarefa, "ação")
  const { url } = await servidor(t, (req, res) => {
    if (req.url === "/api/session/active") res.end(JSON.stringify({ data: {} }))
    else if (req.url.endsWith("/prompt")) res.end("{}")
    else if (req.url === "/api/session/ses_a/message") res.end(JSON.stringify({ data: [{ type: "idle", time: { created: 9 } }, { type: "user", time: { created: 1 } }] }))
  })
  const e = await oc(url, ["send", "ses_a", tarefa, "frase"], env); assert.equal(e.codigo, 0, e.saida)
  const r = await oc(url, ["wait", "ses_a", "3"], env); assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /livre: ses_a/)
})

test("close: recusa sessão ocupada, ignora outra pasta e fecha a janela da pasta", async t => {
  const dir = pasta(t), outra = pasta(t), casa = pasta(t)
  const cache = path.join(casa, ".cache", "delega-opencode-tui")
  fs.mkdirSync(cache, { recursive: true })

  const ocupado = await servidor(t, (req, res) => {
    if (req.url === "/api/session/active") res.end(JSON.stringify({ data: { ses_a: { type: "running" } } }))
  })
  const x1 = dorminhoco(t)
  fs.writeFileSync(path.join(cache, "janela-ses_a"), `${x1.pid}\n${dir}\n`)
  const r1 = await oc(ocupado.url, ["close", dir], { HOME: casa })
  assert.equal(r1.codigo, 5, r1.saida); assert.match(r1.saida, /ocupada/); assert.ok(fs.existsSync(path.join(cache, "janela-ses_a")))

  const livre = await servidor(t, (req, res) => { if (req.url === "/api/session/active") res.end(JSON.stringify({ data: {} })) })
  const r2 = await oc(livre.url, ["close", outra], { HOME: casa })
  assert.equal(r2.codigo, 0, r2.saida); assert.match(r2.saida, /janela já fechada/); assert.ok(fs.existsSync(path.join(cache, "janela-ses_a")))

  const r3 = await oc(livre.url, ["close", dir], { HOME: casa })
  assert.equal(r3.codigo, 0, r3.saida); assert.match(r3.saida, /fechada/); assert.equal(fs.existsSync(path.join(cache, "janela-ses_a")), false)
  await new Promise(ok => {
    if (x1.exitCode !== null || x1.signalCode !== null) return ok()
    x1.once("exit", ok); setTimeout(ok, 2000)
  })
})
})
