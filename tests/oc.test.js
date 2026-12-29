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
const oc = (url, args, env = {}) => new Promise(ok => {
  const p = spawn(BASH, [OC, ...args], { env: baseEnv({ OC_SERVICE_URL: url, ...env }), windowsHide: true })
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
