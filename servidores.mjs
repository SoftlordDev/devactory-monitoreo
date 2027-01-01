// Mira desde afuera los servidores de XDoc en la nube (lo llama servidores.sh, que descarta toda la salida).
//
//   node servidores.mjs <archivo-de-estado>
//
// ESTE REPOSITORIO Y SUS REGISTROS SON PÚBLICOS: acá no se imprime nada. La lista de servidores llega por el secreto
// SERVIDORES y la de clientes la dice cada servidor en un resumen privado que no se guarda en ningún lado.
//
//   SERVIDORES  [{"nombre":"nube","resumen":"https://…/resumen.json","clave":"…","contabo":{"instancia":1,"storage":"…"}}]
//   CONTABO_CLIENT_ID, CONTABO_CLIENT_SECRET, CONTABO_API_USER, CONTABO_API_PASSWORD   (usuario de SOLO LECTURA)
//   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, LLAVE (STOP TODO, la misma de vigilar.sh)
//
// A Contabo solo se le pregunta (GET); el único POST es el que pide el permiso de acceso.
// Solo en las pruebas: TELEGRAM_API, CONTABO_API, CONTABO_AUTH, SERVIDORES_CONECTAR (host:puerto), REINTENTO_SEG,
// ADELANTO_SEG (adelanta la hora).
//
// Sale con 1 ante un error propio (secreto mal escrito, resumen que no es JSON, Telegram que no recibe): el trabajo queda
// en rojo y GitHub avisa por su lado.

import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import crypto from 'node:crypto';

const E = process.env;
const TELEGRAM = E.TELEGRAM_API || 'https://api.telegram.org';
const CONTABO = E.CONTABO_API || 'https://api.contabo.com';
const CONTABO_AUTH = E.CONTABO_AUTH || 'https://auth.contabo.com/auth/realms/contabo/protocol/openid-connect/token';
const REINTENTO = Number(E.REINTENTO_SEG ?? 30) * 1000;
const ADELANTO = Number(E.ADELANTO_SEG || 0);
const ahora = Math.floor(Date.now() / 1000) + ADELANTO;
const RAPIDA_VIEJA = 15 * 60;
const COMPLETA_VIEJA = 40 * 60;
const CADA_CONTABO = 60 * 60;
const TOPE_CONTABO = 20_000;

// Nada puede dejar el trabajo colgado: comparte la cola con la vigilancia de los sitios.
setTimeout(() => process.exit(1), 150_000).unref();

const dormir = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------------------------------------------------------------- pedidos
function pedir(url, { metodo = 'GET', cabeceras = {}, cuerpo, tope = 10_000, conectar = false } = {}) {
  return new Promise((resolver) => {
    let u;
    try { u = new URL(url); } catch { resolver({ codigo: 0 }); return; }
    const op = { method: metodo, headers: { ...cabeceras }, agent: false };
    op.host = u.hostname.replace(/^\[|\]$/g, '');
    op.port = u.port || (u.protocol === 'https:' ? 443 : 80);
    op.path = u.pathname + u.search;
    if (conectar && E.SERVIDORES_CONECTAR) {
      const [h, p] = E.SERVIDORES_CONECTAR.split(':');
      op.headers.host = u.host;
      op.servername = u.hostname;
      op.host = h;
      op.port = Number(p);
    }
    let listo = false;
    const fin = (r) => { if (!listo) { listo = true; clearTimeout(reloj); resolver(r); } };
    const pedido = (u.protocol === 'https:' ? https : http).request(op, (res) => {
      const vence = res.socket.getPeerCertificate ? res.socket.getPeerCertificate()?.valid_to : undefined;
      const partes = [];
      let largo = 0;
      res.on('data', (d) => { largo += d.length; if (largo <= 2_000_000) partes.push(d); });
      res.on('end', () => fin({ codigo: res.statusCode, cabeceras: res.headers, texto: Buffer.concat(partes).toString('utf8'), vence }));
      res.on('error', () => fin({ codigo: 0 }));
    });
    // Un tope para todo el pedido, no solo para los silencios: una respuesta de a gotas tampoco puede colgar.
    const reloj = setTimeout(() => { pedido.destroy(); fin({ codigo: 0 }); }, tope);
    pedido.on('error', () => fin({ codigo: 0 }));
    if (cuerpo) pedido.write(cuerpo);
    pedido.end();
  });
}

// ---------------------------------------------------------------- el estado, cifrado entero
// La caché de Actions de un repositorio público se puede leer desde afuera: hasta la cantidad de fallas y sus horas
// dirían algo. Se cifra todo y se rellena a bloques iguales. Con otra clave (cambió el secreto) empieza de cero.
const llave = () => crypto.createHash('sha256').update('servidores-estado-v1\0' + E.SERVIDORES).digest();
function leerEstado(archivo) {
  try {
    const b = fs.readFileSync(archivo);
    const d = crypto.createDecipheriv('aes-256-gcm', llave(), b.subarray(0, 12));
    d.setAuthTag(b.subarray(12, 28));
    const v = JSON.parse(Buffer.concat([d.update(b.subarray(28)), d.final()]).toString('utf8'));
    return v && typeof v.servidores === 'object' ? v : { servidores: {} };
  } catch {
    return { servidores: {} };
  }
}
function guardarEstado(archivo, estado) {
  let texto = JSON.stringify(estado);
  const largo = Buffer.byteLength(texto);
  texto += ' '.repeat(Math.ceil((largo + 1) / 8192) * 8192 - largo);
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', llave(), iv);
  const datos = Buffer.concat([c.update(texto, 'utf8'), c.final()]);
  fs.writeFileSync(archivo, Buffer.concat([iv, c.getAuthTag(), datos]));
}

// ---------------------------------------------------------------- configuración
function leerServidores() {
  const v = JSON.parse(E.SERVIDORES);
  if (!Array.isArray(v) || !v.length) throw new Error('lista');
  const nombres = new Set();
  for (const s of v) {
    if (!s || !/^[a-z0-9-]{1,40}$/.test(s.nombre) || nombres.has(s.nombre) || typeof s.clave !== 'string' || s.clave.length < 16) throw new Error('forma');
    nombres.add(s.nombre);
    const u = new URL(s.resumen);
    // La clave no viaja sin cifrar.
    if (u.protocol !== 'https:' && !['127.0.0.1', 'localhost', '[::1]'].includes(u.hostname)) throw new Error('https');
  }
  return v;
}

// ---------------------------------------------------------------- el resumen del servidor
async function leerResumen(s) {
  let r;
  for (let intento = 0; intento < 2; intento++) {
    if (intento) await dormir(REINTENTO);
    r = await pedir(s.resumen, { cabeceras: { 'X-XDoc-Vigia': s.clave }, conectar: true });
    if (r.codigo === 200) break;
  }
  if ([401, 403, 404].includes(r.codigo)) return { tipo: 'clave' };
  if (r.codigo !== 200) return { tipo: 'caido', codigo: r.codigo };
  try {
    const d = JSON.parse(r.texto);
    if (d.version !== 1 || !Array.isArray(d.clientes) || !Array.isArray(d.servidor?.problemas)) return { tipo: 'mal' };
    return { tipo: 'ok', datos: d, vence: r.vence };
  } catch {
    return { tipo: 'mal' };
  }
}

// ---------------------------------------------------------------- Contabo, solo lectura
const ESTADOS = { stopped: 'detenido', error: 'con error', rescue: 'en modo rescate', provisioning: 'preparándose', installing: 'instalándose', uninstalled: 'sin sistema instalado', unknown: 'en estado desconocido' };
let permiso;
async function pedirPermiso(tope) {
  const cuerpo = new URLSearchParams({
    grant_type: 'password', client_id: E.CONTABO_CLIENT_ID, client_secret: E.CONTABO_CLIENT_SECRET,
    username: E.CONTABO_API_USER, password: E.CONTABO_API_PASSWORD,
  }).toString();
  const r = await pedir(CONTABO_AUTH, { metodo: 'POST', cabeceras: { 'Content-Type': 'application/x-www-form-urlencoded', 'Content-Length': Buffer.byteLength(cuerpo) }, cuerpo, tope });
  if ([400, 401, 403].includes(r.codigo)) return { rechazado: true };
  try {
    const t = JSON.parse(r.texto).access_token;
    return r.codigo === 200 && t ? { ficha: t } : {};
  } catch {
    return {};
  }
}
// Cada recurso se pide y falla por separado (la etiqueta del usuario puede no alcanzar al storage): se usa lo que contestó,
// lo anotado de lo otro se conserva y el aviso dice qué no se pudo leer. La credencial nunca se muestra.
// Devuelve {hallazgos, frase, sinLeer: claves a conservar, rechazado, sinRespuesta: nombres de lo no leído}.
async function consultarContabo(ids) {
  const limite = Date.now() + TOPE_CONTABO;
  const resta = () => Math.max(1, limite - Date.now());
  permiso ??= pedirPermiso(resta());
  const p = await permiso;
  const res = { hallazgos: {}, frase: '', sinLeer: [], rechazado: [], sinRespuesta: [] };
  const leer = async (que, claves, ruta, usar) => {
    let motivo = p.rechazado ? res.rechazado : res.sinRespuesta;
    if (p.ficha) {
      const r = await pedir(CONTABO + ruta, { cabeceras: { Authorization: `Bearer ${p.ficha}`, 'x-request-id': crypto.randomUUID() }, tope: resta() });
      if ([401, 403].includes(r.codigo)) motivo = res.rechazado;
      else if (r.codigo === 200) {
        try {
          const d = JSON.parse(r.texto).data?.[0];
          if (d) { usar(d); return; }
        } catch { /* cuenta como que no contestó */ }
      }
    }
    res.sinLeer.push(...claves);
    if (!motivo.includes(que)) motivo.push(que);
  };
  const pedidos = [];
  if (ids.instancia) {
    pedidos.push(leer('el estado del servidor', ['contabo/estado', 'contabo/cancelacion'], `/v1/compute/instances/${encodeURIComponent(ids.instancia)}`, (i) => {
      const como = i.status === 'running' ? 'encendido' : ESTADOS[i.status] || String(i.status).slice(0, 40);
      res.frase = `Contabo dice que el servidor figura ${como}.`;
      if (i.status !== 'running') res.hallazgos['contabo/estado'] = `Contabo: el servidor figura ${como}${i.errorMessage ? ` (${String(i.errorMessage).slice(0, 200)})` : ''}. Mirar: panel de Contabo.`;
      if (i.cancelDate) res.hallazgos['contabo/cancelacion'] = `Contabo: el servidor tiene la cancelación programada para el ${String(i.cancelDate).slice(0, 10)}. Mirar: panel de Contabo.`;
    }));
  }
  if (ids.storage) {
    const ruta = `/v1/object-storages/${encodeURIComponent(ids.storage)}`;
    pedidos.push(leer('el storage', ['contabo/storage-cancelacion'], ruta, (a) => {
      if (a.cancelDate) res.hallazgos['contabo/storage-cancelacion'] = `Contabo: el storage tiene la cancelación programada para el ${String(a.cancelDate).slice(0, 10)}. Mirar: panel de Contabo.`;
    }));
    pedidos.push(leer('el storage', ['contabo/storage'], `${ruta}/stats`, (u) => {
      if (u.usedSpacePercentage >= 80) res.hallazgos['contabo/storage'] = `Contabo: el storage está al ${Math.round(u.usedSpacePercentage)} % (avisa desde 80 %). Mirar: panel de Contabo y xdoc-nube estado.`;
    }));
  }
  await Promise.all(pedidos);
  return res;
}

// ---------------------------------------------------------------- clientes y certificados
async function probarCliente(url) {
  let r;
  for (let intento = 0; intento < 2; intento++) {
    if (intento) await dormir(REINTENTO);
    r = await pedir(new URL('salud', url).href, { conectar: true });
    if (r.codigo === 200 || r.cabeceras?.['x-xdoc-estado']) break;
  }
  return { ok: r.codigo === 200, aProposito: Boolean(r.cabeceras?.['x-xdoc-estado']), codigo: r.codigo, vence: r.vence };
}
function certificado(st, host, vence, avisos) {
  const fin = Date.parse(vence || '') / 1000;
  if (!Number.isFinite(fin) || fin - ahora > 14 * 86400) return;
  const tramo = fin - ahora <= 3 * 86400 ? 3 : 14;
  const clave = `${host}:${tramo}:${new Date(ahora * 1000).toISOString().slice(0, 10)}`;
  if (st.certificados.includes(clave)) return;
  const dias = Math.floor((fin - ahora) / 86400);
  avisos.push({ clave, linea: `🟠 CERTIFICADO: ${host} ${fin <= ahora ? 'venció' : `vence en ${dias} días`}` });
}

// ---------------------------------------------------------------- un servidor
const noLeido = (c) => {
  const que = [...c.rechazado, ...c.sinRespuesta.filter((q) => !c.rechazado.includes(q))];
  return que.length ? ` No se pudo leer de Contabo: ${que.join(' ni ')}.` : '';
};
const hora = (t) => new Date(t * 1000).toLocaleString('es-AR', { timeZone: 'America/Argentina/Buenos_Aires', day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit', hour12: false });

async function revisar(s, previo) {
  const st = { problemas: previo?.problemas || {}, silencio: previo?.silencio || 0, contabo: previo?.contabo || 0, certificados: (previo?.certificados || []).slice(-200) };
  const res = { st, lineas: [], altas: [], bajas: [], certificados: [], error: false };
  const resumen = await leerResumen(s);
  // Un resumen que no se entiende es un error propio: no se da nada por resuelto.
  if (resumen.tipo === 'mal') { res.error = true; return res; }
  const datos = resumen.datos;
  if (datos) st.silencio = datos.silencio || 0;
  // Callado a propósito: ni avisa ni toca lo anotado. Con el servidor reiniciándose vale lo último que dijo.
  if (st.silencio > ahora) return res;

  const hay = {};
  const conservar = [];
  const iguales = new Set();
  const soltar = new Set();
  const avisarContabo = Boolean(s.contabo && E.CONTABO_CLIENT_ID && E.CONTABO_CLIENT_SECRET && E.CONTABO_API_USER && E.CONTABO_API_PASSWORD);
  const nuevoCaido = resumen.tipo === 'caido' && !st.problemas.caido?.avisado;
  let contabo = null;
  if (avisarContabo && (nuevoCaido || (resumen.tipo !== 'caido' && ahora - st.contabo >= CADA_CONTABO))) contabo = await consultarContabo(s.contabo);

  if (resumen.tipo === 'caido') {
    let dice = '';
    if (contabo?.frase) dice = ` ${contabo.frase}${noLeido(contabo)}`;
    else if (contabo?.rechazado.length) dice = ' Contabo rechazó la credencial.';
    else if (contabo?.sinRespuesta.length) dice = ' Contabo no contestó.';
    hay.caido = `el servidor no contesta desde afuera (afecta a todos los clientes).${dice} Mirar: panel de Contabo y ssh. Si ya llegó el aviso de nginx desde el servidor, es lo mismo.`;
    conservar.push('');
  } else if (resumen.tipo === 'clave') {
    hay.clave = 'el resumen rechaza la clave (nginx sí contestó). Mirar: xdoc-nube vigia-preparar en el servidor y el secreto SERVIDORES.';
    conservar.push('');
  } else {
    const min = (t) => (t > 0 ? `hace ${Math.floor((ahora - t) / 60)} min` : 'nunca');
    if (ahora - (datos.rapida || 0) > RAPIDA_VIEJA) hay.rapida = `"vigilar" dejó de correr: la última corrida rápida fue ${min(datos.rapida)}. Mirar: cat /etc/cron.d/xdoc-nube; tail /var/log/xdoc-nube-vigilar.log`;
    if (ahora - (datos.completa || 0) > COMPLETA_VIEJA) hay.completa = `la vigilancia de respaldos dejó de correr: la última fue ${min(datos.completa)}. Mirar: tail /var/log/xdoc-nube-vigilar.log; sudo xdoc-nube vigilar`;
    if (datos.telegram_fallo) {
      hay.telegram = 'el servidor no puede avisar por Telegram. Mirar: sudo xdoc-nube vigilar';
      // Uno por problema y con la clave del resumen (el texto cambia con el porcentaje): cada uno sale una vez.
      const todos = [...datos.servidor.problemas.map((p) => ['servidor', p]),
        ...datos.clientes.flatMap((c) => (c.problemas || []).map((p) => [c.codigo, p]))];
      for (const [quien, p] of todos) if (p.firme && !p.avisado) hay[`sin-avisar/${p.clave || `${quien}/${p.texto}`}`] = `Sin avisar: ${quien}: ${p.texto}`;
    }
    // Los que ya no figuran salen sin "volvió": eso lo dice el servidor cuando vuelve a mandar.
    for (const k of Object.keys(st.problemas)) if (k.startsWith('sin-avisar/')) soltar.add(k);
    const servidorRoto = datos.servidor.problemas.some((p) => p.pieza);
    const activos = datos.clientes.filter((c) => ['activo', 'prueba'].includes(c.estado) && !c.ventana);
    const pruebas = await Promise.all(activos.map(async (c) => ({ c, r: await probarCliente(c.url) })));
    const vistos = new Map([[new URL(s.resumen).hostname, resumen.vence]]);
    for (const { c, r } of pruebas) {
      const clave = `cliente/${c.codigo}`;
      // Sin certificado a la vista (no contestó) no se pisa el que ya se vio en ese nombre.
      if (r.vence) vistos.set(new URL(c.url).hostname, r.vence);
      if (r.ok) continue;
      // Lo que el servidor ya informa no se avisa dos veces; y un 503 puesto a propósito no es una caída.
      if (r.aProposito || servidorRoto || (c.problemas || []).some((p) => p.pieza)) { iguales.add(clave); continue; }
      hay[clave] = `${c.codigo}: no contesta en su dirección (respondió ${r.codigo || 'nada'}). Mirar: xdoc-nube estado ${c.codigo}`;
    }
    // El que se dio de baja o quedó suspendido sale sin "volvió".
    for (const k of Object.keys(st.problemas)) if (k.startsWith('cliente/') && !activos.some((c) => `cliente/${c.codigo}` === k)) soltar.add(k);
    for (const [host, vence] of vistos) certificado(st, host, vence, res.certificados);
  }

  // Lo de Contabo: solo se da por resuelto lo que hoy se pudo leer.
  if (!contabo) {
    conservar.push('contabo/');
  } else {
    for (const k of contabo.sinLeer) iguales.add(k);
    // Sin saber si todavía la rechaza, lo de la credencial queda como estaba.
    if (contabo.sinRespuesta.length) iguales.add('contabo/credencial');
    if (contabo.rechazado.length) hay['contabo/credencial'] = `Contabo rechaza la credencial de solo lectura: no se está mirando ${contabo.rechazado.join(' ni ')}.`;
    if (resumen.tipo !== 'caido') {
      for (const [k, texto] of Object.entries(contabo.hallazgos)) hay[k] = texto + noLeido(contabo);
      // Si algo no contestó se vuelve a preguntar en la corrida siguiente.
      if (!contabo.sinRespuesta.length) st.contabo = ahora;
    }
  }

  const quedan = {};
  for (const [k, texto] of Object.entries(hay)) {
    const a = st.problemas[k];
    quedan[k] = { texto, desde: a?.desde || ahora, avisado: a?.avisado || false };
    if (!quedan[k].avisado) res.altas.push({ k, linea: `🔴 ${s.nombre}: ${texto} (desde ${hora(quedan[k].desde)})` });
  }
  for (const [k, a] of Object.entries(st.problemas)) {
    if (quedan[k] || soltar.has(k)) continue;
    if (iguales.has(k) || conservar.some((p) => k.startsWith(p))) { quedan[k] = a; continue; }
    if (a.avisado) {
      quedan[k] = a;
      const texto = a.texto.split(' Mirar:')[0].split(' (afecta')[0];
      res.bajas.push({ k, linea: `🟢 VOLVIÓ: ${s.nombre}: ${texto} (desde ${hora(a.desde)})` });
    }
  }
  st.problemas = quedan;
  return res;
}

// ---------------------------------------------------------------- todo
async function avisar(texto) {
  const cuerpo = new URLSearchParams({ chat_id: E.TELEGRAM_CHAT_ID, text: texto }).toString();
  const r = await pedir(`${TELEGRAM}/bot${E.TELEGRAM_BOT_TOKEN}/sendMessage`, {
    metodo: 'POST', cabeceras: { 'Content-Type': 'application/x-www-form-urlencoded', 'Content-Length': Buffer.byteLength(cuerpo) }, cuerpo, tope: 20_000,
  });
  return r.codigo === 200;
}
function parado() {
  try {
    const v = JSON.parse(E.LLAVE);
    return v?.estado === 'stop-todo' && v.vence > ahora;
  } catch {
    return false;
  }
}

async function principal() {
  const archivo = process.argv[2];
  if (!archivo || !E.TELEGRAM_BOT_TOKEN || !E.TELEGRAM_CHAT_ID) throw new Error('faltan datos');
  const servidores = leerServidores();
  if (parado()) return 0;
  const estado = leerEstado(archivo);
  const resultados = await Promise.all(servidores.map((s) => revisar(s, estado.servidores[s.nombre])));
  // Cada renglón con lo que hay que anotar si sale.
  const todas = resultados.flatMap((r) => [
    ...r.altas.map((a) => ({ linea: a.linea, anotar: () => { r.st.problemas[a.k].avisado = true; } })),
    ...r.certificados.map((c) => ({ linea: c.linea, anotar: () => { r.st.certificados.push(c.clave); } })),
    ...r.bajas.map((b) => ({ linea: b.linea, anotar: () => { delete r.st.problemas[b.k]; } })),
  ]);
  let enviado = true;
  const van = [];
  if (todas.length) {
    // Telegram no acepta más de 4096 letras: lo que no entra no se da por avisado y sale en la corrida siguiente.
    let texto = `XDoc en la nube, visto desde afuera (${hora(ahora)})`;
    for (const t of todas) {
      if (van.length && texto.length + t.linea.length >= 3900) break;
      texto += `\n${t.linea}`;
      van.push(t);
    }
    if (van.length < todas.length) texto += '\n… y más en la corrida siguiente';
    enviado = await avisar(texto.slice(0, 4000));
  }
  // Si el aviso no salió, nada cuenta como avisado ni como resuelto: la corrida siguiente lo repite.
  if (enviado) for (const t of van) t.anotar();
  const nuevo = { servidores: {} };
  resultados.forEach((r, i) => { nuevo.servidores[servidores[i].nombre] = r.st; });
  guardarEstado(archivo, nuevo);
  return enviado && !resultados.some((r) => r.error) ? 0 : 1;
}

principal().then((c) => process.exit(c), () => process.exit(1));
