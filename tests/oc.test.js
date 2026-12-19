// oc.sh contra um servidor falso: wait, send, open e close. node --test tests/oc.test.js
const { describe, test } = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const http = require("node:http")
const net = require("node:net")
const os = require("node:os")
const path = require("node:path")
const { spawn, spawnSync } = require("node:child_process")

const WIN = process.platform === "win32"
const OC = path.resolve(__dirname, "..", "plugin", "skills", "delega-opencode-tui", "scripts", "oc.sh")
const FALSO = path.resolve(__dirname, "fixtures", "opencode")
// No Windows, "bash" solto pode ser o do WSL: usa o que vem com o Git.
const BASH = WIN ? path.resolve(spawnSync("git", ["--exec-path"], { encoding: "utf8" }).stdout.trim(), "../../../bin/bash.exe") : "bash"

const oc = (porta, args, env = {}) => new Promise(ok => {
  const p = spawn(BASH, [OC, ...args], { env: { ...process.env, OC_PORT: String(porta), OC_INTERVALO: "0.2", ...env }, windowsHide: true })
  let saida = ""
  p.stdout.on("data", d => { saida += d }); p.stderr.on("data", d => { saida += d })
  p.on("close", codigo => ok({ codigo, saida }))
})
const servidor = async (t, rotas) => {
  const pedidos = []
  const s = http.createServer((req, res) => {
    pedidos.push(`${req.method} ${req.url}`)
    const r = rotas[req.url]
    if (!r) { res.statusCode = 404; return res.end() }
    r(res, pedidos.filter(p => p.endsWith(req.url)).length)
  })
  await new Promise(ok => s.listen(0, "127.0.0.1", ok))
  t.after(() => { s.closeAllConnections(); s.close() })
  return { porta: s.address().port, pedidos }
}
const portaLivre = () => new Promise(ok => {
  const s = net.createServer().listen(0, "127.0.0.1", () => { const { port } = s.address(); s.close(() => ok(port)) })
})
const json = v => res => res.end(JSON.stringify(v))
const pasta = t => {
  const d = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), "oc-")))
  t.after(() => fs.rmSync(d, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 }))
  return d
}

describe("oc.sh", { concurrency: true }, () => {
test("wait: resposta lenta ou inválida não conta como terminou", async t => {
  const { porta, pedidos } = await servidor(t, { "/session/status": (res, n) => {
    if (n === 1) return setTimeout(() => res.end('{"ses_a":{"type":"busy"}}'), 6000)
    if (n === 2) { res.statusCode = 500; return res.end("erro") }
    if (n === 3) return res.end("<html>")
    res.end(n === 4 ? '{"ses_a":{"type":"retry"}}' : "{}")
  } })
  const r = await oc(porta, ["wait", "ses_a", "60"])
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /livre: ses_a/); assert.equal(pedidos.length, 5)
})

test("wait: servidor que sumiu é erro, não fim; sessão presa dá timeout", async t => {
  const fora = await oc(await portaLivre(), ["wait", "ses_a", "60"], { OC_TENTATIVAS: "2" })
  assert.equal(fora.codigo, 1, fora.saida); assert.doesNotMatch(fora.saida, /livre/)
  const { porta } = await servidor(t, { "/session/status": json({ ses_a: { type: "busy" } }) })
  const presa = await oc(porta, ["wait", "ses_a", "1"])
  assert.equal(presa.codigo, 3, presa.saida)
})

test("send: status lento não gera aviso falso", async t => {
  const tarefa = path.join(pasta(t), "t.md"); fs.writeFileSync(tarefa, "ação")
  const { porta } = await servidor(t, {
    "/tui/select-session": json(true), "/tui/clear-prompt": json(true), "/tui/append-prompt": json(true), "/tui/submit-prompt": json(true),
    "/session/status": res => setTimeout(() => res.end('{"ses_a":{"type":"busy"}}'), 6000),
  })
  const r = await oc(porta, ["send", "ses_a", tarefa, "frase"])
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /ocupada/); assert.doesNotMatch(r.saida, /AVISO/)
})

test("open: porta que responde devagar ou com erro não abre segunda janela", async t => {
  const dir = pasta(t)
  const lento = await servidor(t, { "/path": res => setTimeout(() => res.end(JSON.stringify({ directory: dir })), 4000),
    "/session": json({ id: "ses_novo" }), "/tui/select-session": json(true) })
  const a = await oc(lento.porta, ["open", dir, "01-x"])
  assert.equal(a.codigo, 0, a.saida); assert.match(a.saida, /ses_novo/)
  const outro = await servidor(t, {})
  const b = await oc(outro.porta, ["open", dir, "01-x"])
  assert.equal(b.codigo, 1, b.saida); assert.match(b.saida, /Não abri outra janela/)
})

test("close: recusa sessão ocupada, outra pasta, resposta inválida e janela que não abriu", async t => {
  const dir = pasta(t), outra = pasta(t)
  const casos = [
    [{ "/path": res => res.end("<html>") }, 4, /pasta desconhecida/],
    [{ "/path": json({ directory: dir }), "/session/status": json({ ses_a: { type: "busy" } }) }, 5, /ocupada/],
    [{ "/path": json({ directory: outra }), "/session/status": json({}) }, 4, /outra pasta/],
    [{ "/path": json({ directory: dir }), "/session/status": res => res.end("<html>") }, 1, /não disse se há sessão/],
    [{ "/path": json({ directory: dir }), "/session/status": json({}) }, 1, /não foi aberta pelo/],
  ]
  for (const [rotas, codigo, texto] of casos) {
    const { porta } = await servidor(t, rotas)
    const r = await oc(porta, ["close", dir])
    assert.equal(r.codigo, codigo, r.saida); assert.match(r.saida, texto)
  }
})

test("close: porta já fechada termina bem, mesmo com a pasta já removida", async t => {
  const r = await oc(await portaLivre(), ["close", path.join(pasta(t), "sumiu")])
  assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /já está fechad/)
})

// Janela de verdade, sem terminal gráfico: no Windows, o mesmo "cmd /k title ..." do open, escondido;
// no Linux, o próprio open com um gnome-terminal falso. No macOS o open usa o osascript: sem teste.
const responde = porta => fetch(`http://127.0.0.1:${porta}/path`).then(r => r.ok, () => false)
const fim = x => new Promise(ok => x.exitCode === null && x.signalCode === null ? x.once("exit", ok) : ok())
const matar = x => WIN ? spawnSync("taskkill", ["/PID", String(x.pid), "/T", "/F"], { windowsHide: true }) : process.kill(-x.pid, "SIGKILL")
const aMao = (porta, dir) => WIN
  ? spawn("cmd.exe", ["/d", "/k", `"node "${FALSO}" . --port ${porta} --agent bridge-dev"`], { cwd: dir, windowsVerbatimArguments: true, windowsHide: true })
  : spawn("bash", ["-c", `node "${FALSO}" . --port ${porta} --agent bridge-dev; sleep 600`], { cwd: dir, detached: true })
const pronta = async porta => { for (let i = 0; i < 150 && !await responde(porta); i++) await new Promise(ok => setTimeout(ok, 100)) }

test("close: fecha a janela do open e só ela, com porta vizinha de mesmo prefixo", { skip: process.platform === "darwin" && "abre pelo osascript" }, async t => {
  const dir = pasta(t), casa = pasta(t), bin = pasta(t), abertas = []
  let alvo; do alvo = 2000 + Math.floor(Math.random() * 4500); while (await responde(alvo) || await responde(alvo * 10))
  const env = { HOME: casa, PATH: bin + path.delimiter + process.env.PATH }
  const abrir = async porta => {
    if (WIN) abertas.push(spawn("cmd.exe", ["/d", "/k", `"title opencode ${porta} && node "${FALSO}" . --port ${porta} --agent bridge-dev"`], { cwd: dir, windowsVerbatimArguments: true, windowsHide: true }))
    else { const r = await oc(porta, ["open", dir, "01-x"], env); assert.equal(r.codigo, 0, r.saida) }
    await pronta(porta)
  }
  if (!WIN) {
    fs.copyFileSync(FALSO, path.join(bin, "opencode")); fs.chmodSync(path.join(bin, "opencode"), 0o755)
    // "bash -lc" relê o perfil e pode trocar o PATH: o falso roda com "bash -c".
    fs.writeFileSync(path.join(bin, "gnome-terminal"), '#!/bin/bash\nsetsid bash -c "$4" </dev/null >/dev/null 2>&1 &\necho $! >> "$HOME/pids"\n', { mode: 0o755 })
  }
  try {
    await abrir(alvo); await abrir(alvo * 10)
    const r = await oc(alvo, ["close", dir], env)
    assert.equal(r.codigo, 0, r.saida); assert.match(r.saida, /fechada/)
    assert.equal(await responde(alvo), false); assert.equal(await responde(alvo * 10), true)
    if (WIN) await fim(abertas[0])  // a janela inteira, não só o OpenCode dentro dela
    else {
      const [pid] = fs.readFileSync(path.join(casa, "pids"), "utf8").split("\n")
      assert.notEqual(spawnSync("ps", ["-o", "stat=", "-p", pid], { encoding: "utf8" }).stdout.trim().replace(/^Z.*/, ""), "S", "a janela ficou aberta")
    }
  } finally {
    if (!WIN) await oc(alvo * 10, ["close", dir], env)
    for (const x of abertas) if (x.exitCode === null && x.signalCode === null) { matar(x); await fim(x) }
  }
})

test("close: janela aberta à mão na mesma porta e pasta é recusada", async t => {
  const dir = pasta(t), casa = pasta(t), porta = await portaLivre(), x = aMao(porta, dir)
  // marca velha, de um processo vivo que não tem o OpenCode dentro: não pode valer
  const alheio = spawn(process.execPath, ["-e", "setInterval(() => {}, 1e6)"], { windowsHide: true })
  fs.mkdirSync(path.join(casa, ".cache", "delega-opencode-tui"), { recursive: true })
  fs.writeFileSync(path.join(casa, ".cache", "delega-opencode-tui", `porta-${porta}`), String(alheio.pid))
  try {
    await pronta(porta)
    const r = await oc(porta, ["close", dir], WIN ? {} : { HOME: casa })
    assert.equal(r.codigo, 1, r.saida); assert.match(r.saida, /não foi aberta pelo oc\.sh open/)
    assert.equal(await responde(porta), true)
    assert.equal(alheio.exitCode ?? alheio.signalCode, null, "encerrou um processo alheio")
  } finally { alheio.kill(); matar(x); await fim(x) }
})
})
