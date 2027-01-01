#!/usr/bin/env bash
# Prueba local de servidores.sh con un servidor, un Contabo y un Telegram de juguete. No toca nada real.
#
#   bash probar-servidores.sh            necesita node y openssl
set -uo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'kill "$pid" 2>/dev/null; rm -rf "$tmp"' EXIT
# Para node en Windows: la ruta con letra de unidad.
ruta=$(cd "$tmp" && { pwd -W 2>/dev/null || pwd; })

# Un certificado que vence en 10 dias y otro en 2, para los avisos de certificado.
for d in 10 2; do
    MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:2048 -nodes -days $d -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
        -keyout "$ruta/k$d.pem" -out "$ruta/c$d.pem" 2>/dev/null || { echo 'no se pudo crear el certificado'; exit 1; }
done
cat "$tmp/c10.pem" "$tmp/c2.pem" >"$tmp/ca.pem"

cat >"$tmp/servidor.mjs" <<'JS'
// El escenario esta en un archivo que la prueba cambia; cada pedido queda anotado.
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
const dir = process.argv[2];
const escenario = () => JSON.parse(fs.readFileSync(`${dir}/escenario.json`, 'utf8'));
function atender(req, res) {
  let cuerpo = '';
  req.on('data', (c) => { cuerpo += c; });
  req.on('end', () => {
    const e = escenario();
    const ruta = req.url;
    fs.appendFileSync(`${dir}/pedidos.log`, `${req.method} ${ruta}\n`);
    const json = (codigo, v, cab = {}) => { res.writeHead(codigo, { 'Content-Type': 'application/json', ...cab }); res.end(typeof v === 'string' ? v : JSON.stringify(v)); };
    if (ruta.startsWith('/bot')) {
      if (e.telegram !== 200) return json(e.telegram, {});
      fs.appendFileSync(`${dir}/mensajes.txt`, 'MENSAJE\n' + new URLSearchParams(cuerpo).get('text') + '\n');
      return json(200, { ok: true });
    }
    if (ruta === '/resumen.json') {
      if (e.resumen !== 200) return json(e.resumen, {});
      if (req.headers['x-xdoc-vigia'] !== e.clave) return json(404, {});
      if (e.basura) return json(200, '<html>no soy el resumen de ensayo-a</html>');
      const t = Math.floor(Date.now() / 1000) + (e.adelanto || 0);
      const base = `http://127.0.0.1:${e.puerto}`;
      return json(200, {
        version: 1, rapida: t - (e.rapida_hace || 0), completa: t - (e.completa_hace || 0), silencio: e.silencio ? t + e.silencio : 0,
        telegram_fallo: Boolean(e.telegram_fallo), servidor: { problemas: e.servidor || [] },
        clientes: (e.clientes || []).map((c) => ({ codigo: c.codigo, url: `${base}/c/${c.codigo}/`, estado: c.estado || 'activo', ventana: Boolean(c.ventana), problemas: c.problemas || [] })),
      });
    }
    const salud = ruta.match(/^\/c\/([a-z0-9-]+)\/salud$/);
    if (salud) {
      const c = (e.clientes || []).find((x) => x.codigo === salud[1]);
      return json(c?.codigo_http || 200, {}, c?.mantenimiento ? { 'X-XDoc-Estado': 'mantenimiento' } : {});
    }
    if (ruta === '/permiso') {
      if (e.contabo === 'rechaza') return json(401, {});
      if (e.contabo === 'caido') return json(500, {});
      return json(200, { access_token: 'ficha-de-juguete' });
    }
    if (e.contabo === 'caido') return json(500, {});
    if (!req.headers['x-request-id'] || req.headers.authorization !== 'Bearer ficha-de-juguete') return json(401, {});
    if (ruta === '/v1/compute/instances/123') return json(200, { data: [{ status: e.estado || 'running', cancelDate: e.cancelado || '', errorMessage: e.error || '' }] });
    if (ruta.startsWith('/v1/object-storages') && e.storage_codigo) return json(e.storage_codigo, {});
    if (ruta === '/v1/object-storages/alm-1') return json(200, { data: [{ status: 'READY', totalPurchasedSpaceTB: 1 }] });
    if (ruta === '/v1/object-storages/alm-1/stats') return json(200, { data: [{ usedSpacePercentage: e.storage || 10 }] });
    return json(404, {});
  });
}
const a = http.createServer(atender);
const s10 = https.createServer({ key: fs.readFileSync(`${dir}/k10.pem`), cert: fs.readFileSync(`${dir}/c10.pem`) }, atender);
const s2 = https.createServer({ key: fs.readFileSync(`${dir}/k2.pem`), cert: fs.readFileSync(`${dir}/c2.pem`) }, atender);
a.listen(0, '127.0.0.1', () => s10.listen(0, '127.0.0.1', () => s2.listen(0, '127.0.0.1', () =>
  console.log(`${a.address().port} ${s10.address().port} ${s2.address().port}`))));
JS
: >"$tmp/mensajes.txt"; : >"$tmp/pedidos.log"; : >"$tmp/salidas.log"
node "$ruta/servidor.mjs" "$ruta" >"$tmp/puertos.txt" &
pid=$!
for _ in $(seq 1 100); do [[ -s "$tmp/puertos.txt" ]] && break; sleep 0.1; done
read -r puerto seguro10 seguro2 <"$tmp/puertos.txt"

export TELEGRAM_API="http://127.0.0.1:$puerto" TELEGRAM_BOT_TOKEN=token-de-juguete TELEGRAM_CHAT_ID=1
export CONTABO_API="http://127.0.0.1:$puerto" CONTABO_AUTH="http://127.0.0.1:$puerto/permiso"
export CONTABO_CLIENT_ID=cliente-de-juguete CONTABO_CLIENT_SECRET=secreto-de-juguete CONTABO_API_USER=usuario-de-juguete CONTABO_API_PASSWORD=clave-de-contabo-de-juguete
export REINTENTO_SEG=0 NODE_EXTRA_CA_CERTS="$ruta/ca.pem"
CLAVE=clave-del-resumen-de-juguete-0123456789
secreto() {   # <url del resumen> [nombre]
    printf '[{"nombre":"%s","resumen":"%s","clave":"%s","contabo":{"instancia":123,"storage":"alm-1"}}]' "${2:-nube-de-juguete}" "$1" "$CLAVE"
}
export SERVIDORES
SERVIDORES=$(secreto "http://127.0.0.1:$puerto/resumen.json")

fallos=0
chequear() { local d="$1"; shift; if "$@"; then echo "  ok   $d"; else echo "  MAL  $d"; fallos=$((fallos + 1)); fi; }
DOS_CLIENTES='[{"codigo":"ensayo-a"},{"codigo":"ensayo-b"}]'
# escenario [JSON que pisa lo de base]
escenario() {
    node -e 'const b = {puerto: Number(process.argv[1]), clave: process.argv[2], resumen: 200, telegram: 200, contabo: "sano", clientes: JSON.parse(process.argv[3])};
      require("fs").writeFileSync(process.argv[5], JSON.stringify(Object.assign(b, JSON.parse(process.argv[4]))));' \
        "$puerto" "$CLAVE" "$DOS_CLIENTES" "${1:-{\}}" "$ruta/escenario.json"
}
ADELANTO=0
correr() {
    : >"$tmp/mensajes.txt"; : >"$tmp/pedidos.log"
    SALIDA=$(ADELANTO_SEG=$ADELANTO bash servidores.sh "$ruta/estado.bin" 2>&1); CODIGO=$?
    printf '%s\n' "$SALIDA" >>"$tmp/salidas.log"
}
de_nuevo() { rm -f "$tmp/estado.bin"; ADELANTO=0; }
mensajes() { grep -c '^MENSAJE' "$tmp/mensajes.txt" || true; }
renglones() { grep -cE '^(🔴|🟠|🟢)' "$tmp/mensajes.txt" || true; }
dice() { grep -qF -- "$1" "$tmp/mensajes.txt"; }
no_dice() { ! dice "$1"; }

echo "1. sin configurar y mal configurado"
escenario
SALIDA=$(SERVIDORES='' bash servidores.sh "$ruta/estado.bin" 2>&1); CODIGO=$?
chequear "sin el secreto termina bien y sin hacer nada" [ "$CODIGO-$SALIDA" = "0-servidores: sin configurar, nada que hacer" ]
chequear "y no crea estado ni pide nada" [ ! -e "$tmp/estado.bin" -a ! -s "$tmp/pedidos.log" ]
for malo in 'no es json ensayo-a' '[]' '[{"nombre":"x"}]' "$(secreto 'http://estado.ejemplo.invalid/resumen.json')"; do
    SALIDA=$(SERVIDORES="$malo" bash servidores.sh "$ruta/estado.bin" 2>&1); CODIGO=$?
    printf '%s\n' "$SALIDA" >>"$tmp/salidas.log"
    chequear "secreto mal escrito: rojo y texto fijo" [ "$CODIGO-$SALIDA" = "1-servidores: ERROR (sin detalle a propósito: este registro es público)" ]
done

echo "2. todo sano"
de_nuevo; escenario; correr
chequear "termina bien, sin avisar" [ "$CODIGO-$(mensajes)" = 0-0 ]
chequear "un solo renglón en el registro" [ "$SALIDA" = "servidores: revisado" ]
chequear "miró los dos clientes" [ "$(grep -c '/salud' "$tmp/pedidos.log")" = 2 ]
chequear "el estado no deja leer nombres" bash -c "! grep -a -q -e ensayo -e nube-de -e juguete -e contabo '$tmp/estado.bin'"
chequear "y mide siempre igual (bloques)" [ "$(( ($(wc -c <"$tmp/estado.bin") - 28) % 8192 ))" = 0 ]

echo "3. el servidor no contesta"
de_nuevo; escenario; correr
escenario '{"resumen":503,"estado":"stopped"}'; correr
chequear "un solo mensaje y un solo renglón" [ "$(mensajes)-$(renglones)" = 1-1 ]
chequear "dice que no contesta y lo que ve Contabo" dice 'no contesta desde afuera'
chequear "con el estado de Contabo" dice 'Contabo dice que el servidor figura detenido'
chequear "ningún aviso por cliente" no_dice 'ensayo-'
chequear "ni se miran los clientes" bash -c "! grep -q /salud '$tmp/pedidos.log'"
chequear "probó dos veces antes de avisar" [ "$(grep -c '/resumen.json' "$tmp/pedidos.log")" = 2 ]
correr; chequear "no repite" [ "$(mensajes)" = 0 ]
chequear "ni le vuelve a preguntar a Contabo" bash -c "! grep -q /v1/ '$tmp/pedidos.log'"
escenario; correr; chequear "al volver, un aviso de vuelta" dice '🟢 VOLVIÓ: nube-de-juguete: el servidor no contesta'
chequear "uno solo" [ "$(renglones)" = 1 ]

echo "4. Contabo caído: el aviso sale igual"
de_nuevo; escenario; correr
escenario '{"resumen":503,"contabo":"caido"}'; correr
chequear "avisa" dice 'no contesta desde afuera'
chequear "sin el dato de Contabo, y lo dice" dice 'Contabo no contestó'

echo "5. la clave rechazada se distingue de un servidor caído"
de_nuevo; escenario '{"clave":"otra-clave-que-no-es-la-nuestra"}'; correr
chequear "avisa que rechaza la clave" dice 'rechaza la clave'
chequear "y no que no contesta" no_dice 'no contesta desde afuera'

echo "6. un resumen que no se entiende deja el trabajo en rojo"
de_nuevo; escenario '{"basura":true}'; correr
chequear "rojo, texto fijo y sin datos" [ "$CODIGO-$SALIDA" = "1-servidores: ERROR (sin detalle a propósito: este registro es público)" ]
chequear "sin avisos falsos" [ "$(mensajes)" = 0 ]

echo "7. latido: vigilar dejó de correr"
de_nuevo; escenario '{"rapida_hace":840}'; correr; chequear "14 minutos: todavía no" [ "$(mensajes)" = 0 ]
escenario '{"rapida_hace":960}'; correr; chequear "16 minutos: avisa" dice 'dejó de correr: la última corrida rápida fue hace 16 min'
escenario; correr; chequear "vuelve" dice '🟢 VOLVIÓ'
de_nuevo; escenario '{"completa_hace":2340}'; correr; chequear "solo la completa, 39 minutos: no" [ "$(mensajes)" = 0 ]
escenario '{"completa_hace":2460}'; correr; chequear "solo la completa, 41: avisa" dice 'vigilancia de respaldos dejó de correr'
chequear "y no dice lo de la rápida" no_dice 'corrida rápida'

echo "8. clientes"
de_nuevo; escenario '{"clientes":[{"codigo":"ensayo-a","codigo_http":502},{"codigo":"ensayo-b"}]}'; correr
chequear "avisa el que no contesta, con su código" dice 'ensayo-a: no contesta en su dirección (respondió 502)'
chequear "y no el otro" no_dice 'ensayo-b:'
chequear "dice qué mirar y desde cuándo" bash -c "grep -q 'Mirar: xdoc-nube estado ensayo-a (desde ' '$tmp/mensajes.txt'"
escenario; correr; chequear "avisa al volver" dice '🟢 VOLVIÓ: nube-de-juguete: ensayo-a: no contesta'
for caso in '"problemas":[{"texto":"la API no esta corriendo","firme":false,"avisado":false,"pieza":true}]' '"mantenimiento":true' '"estado":"suspendido"' '"estado":"alta"' '"ventana":true'; do
    de_nuevo; escenario "{\"clientes\":[{\"codigo\":\"ensayo-a\",\"codigo_http\":503,$caso}]}"; correr
    chequear "no avisa con $(cut -c1-24 <<<"$caso")" [ "$(mensajes)" = 0 ]
done
de_nuevo; escenario '{"servidor":[{"texto":"nginx no contesta","firme":true,"avisado":true,"pieza":true}],"clientes":[{"codigo":"ensayo-a","codigo_http":502}]}'; correr
chequear "con nginx ya informado desde adentro, no avisa cada cliente" [ "$(mensajes)" = 0 ]
de_nuevo; escenario '{"clientes":[{"codigo":"ensayo-a","codigo_http":502},{"codigo":"ensayo-b"}]}'; correr
escenario '{"clientes":[{"codigo":"ensayo-b"}]}'; correr
chequear "la baja saca al cliente sin decir que volvió" [ "$(mensajes)" = 0 ]

echo "9. silencio y STOP TODO"
de_nuevo; escenario '{"silencio":1800,"clientes":[{"codigo":"ensayo-a","codigo_http":502}]}'; correr
chequear "en silencio no avisa" [ "$CODIGO-$(mensajes)" = 0-0 ]
escenario '{"resumen":503}'; correr; chequear "y el servidor reiniciándose tampoco" [ "$(mensajes)" = 0 ]
ADELANTO=1900; correr; chequear "vencido el silencio, avisa" dice 'no contesta desde afuera'
de_nuevo; escenario; correr; cp "$tmp/estado.bin" "$tmp/antes.bin"
escenario '{"resumen":503}'
LLAVE="{\"estado\":\"stop-todo\",\"vence\":$(($(date +%s) + 600))}" correr
chequear "STOP TODO: no avisa, no pide nada y no toca el estado" bash -c "[ '$(mensajes)' = 0 ] && [ ! -s '$tmp/pedidos.log' ] && cmp -s '$tmp/estado.bin' '$tmp/antes.bin'"
LLAVE="{\"estado\":\"stop-todo\",\"vence\":$(($(date +%s) - 60))}" correr
chequear "vencida, vigila" dice 'no contesta desde afuera'

echo "10. Telegram"
de_nuevo; escenario '{"resumen":503,"telegram":500}'; correr
chequear "si no recibe, el trabajo queda en rojo" [ "$CODIGO" = 1 ]
escenario '{"resumen":503}'; correr; chequear "la siguiente lo manda" [ "$CODIGO-$(mensajes)" = 0-1 ]
correr; chequear "y no lo repite" [ "$(mensajes)" = 0 ]
de_nuevo; escenario '{"telegram_fallo":true,"servidor":[{"texto":"el disco esta al 91 %","firme":true,"avisado":false,"pieza":false}]}'; correr
chequear "lo que el servidor no pudo mandar lo manda GitHub" dice 'Sin avisar: servidor: el disco esta al 91 %'
DISCO='{"clave":"servidor/disco","texto":"el disco esta al 91 %","firme":true,"avisado":false,"pieza":false}'
SQL='{"clave":"ensayo-a/sql","texto":"el contenedor de SQL no esta corriendo","firme":true,"avisado":false,"pieza":true}'
de_nuevo; escenario "{\"telegram_fallo\":true,\"servidor\":[$DISCO]}"; correr
chequear "sin Telegram en el servidor: el primero sale" dice 'Sin avisar: servidor: el disco esta al 91 %'
dos="{\"telegram_fallo\":true,\"servidor\":[$DISCO],\"clientes\":[{\"codigo\":\"ensayo-a\",\"codigo_http\":503,\"problemas\":[$SQL]}]}"
escenario "$dos"; correr
chequear "el segundo problema también sale" dice 'Sin avisar: ensayo-a: el contenedor de SQL no esta corriendo'
chequear "y solo él" [ "$(mensajes)-$(renglones)" = 1-1 ]
correr; chequear "una corrida más no repite" [ "$(mensajes)" = 0 ]
escenario "${dos/91 %/93 %}"; correr; chequear "si solo cambia el porcentaje, tampoco" [ "$(mensajes)" = 0 ]
escenario; correr
chequear "vuelto Telegram: un solo «volvió», el de Telegram" [ "$(renglones)-$(grep -c 'VOLVIÓ: nube-de-juguete: el servidor no puede avisar' "$tmp/mensajes.txt")" = 1-1 ]
de_nuevo; MUCHOS=$(node -e 'console.log(JSON.stringify({telegram_fallo: true, servidor: Array.from({length: 40}, (_, i) => ({clave: `servidor/p${i}`, texto: `problema ${i} ${"x".repeat(100)}`, firme: true, avisado: false}))}))')
escenario "$MUCHOS"; correr; cp "$tmp/mensajes.txt" "$tmp/juntos.txt"
correr; cat "$tmp/mensajes.txt" >>"$tmp/juntos.txt"
chequear "lo que no entra en un mensaje sale en el siguiente, una vez" [ "$(grep -c 'Sin avisar' "$tmp/juntos.txt")-$(grep -o 'problema [0-9]* ' "$tmp/juntos.txt" | sort -u | wc -l | tr -d ' ')" = 40-40 ]

echo "11. Contabo cada hora"
de_nuevo; escenario; correr
chequear "la primera corrida pregunta" [ "$(grep -c '^GET /v1/' "$tmp/pedidos.log")" = 3 ]
correr; chequear "la siguiente no" bash -c "! grep -q /v1/ '$tmp/pedidos.log'"
de_nuevo; escenario '{"estado":"error","error":"falla de disco","cancelado":"2027-03-01","storage":85}'; correr
chequear "estado de error" dice 'figura con error (falla de disco)'
chequear "cancelación programada" dice 'cancelación programada para el 2027-03-01'
chequear "storage al 80 %" dice 'el storage está al 85 %'
chequear "un mensaje con los tres" [ "$(mensajes)-$(renglones)" = 1-3 ]
escenario; escenario '{"adelanto":600}'; ADELANTO=600; correr; chequear "antes de la hora no se da por resuelto" [ "$(mensajes)" = 0 ]
escenario '{"adelanto":3700}'; ADELANTO=3700; correr; chequear "a la hora, los tres resueltos" [ "$(grep -c VOLVI "$tmp/mensajes.txt")" = 3 ]
for codigo in 403 500; do
    de_nuevo; escenario; correr
    escenario "{\"resumen\":503,\"estado\":\"stopped\",\"storage_codigo\":$codigo}"; correr
    chequear "$codigo solo en el storage: el servidor caído igual dice su estado" dice 'Contabo dice que el servidor figura detenido'
    chequear "$codigo: y qué no se pudo leer" dice 'No se pudo leer de Contabo: el storage'
    de_nuevo; escenario "{\"estado\":\"error\",\"cancelado\":\"2027-03-01\",\"storage_codigo\":$codigo}"; correr
    chequear "$codigo: en la consulta por hora sale el estado de error" dice 'figura con error'
    chequear "$codigo: y la cancelación" dice 'cancelación programada para el 2027-03-01'
    chequear "$codigo: diciendo que el storage no se leyó" dice 'No se pudo leer de Contabo: el storage'
    de_nuevo; escenario '{"storage":85}'; correr
    escenario "{\"storage_codigo\":$codigo,\"adelanto\":3700}"; ADELANTO=3700; correr
    chequear "$codigo: el storage que no se leyó no se da por resuelto" no_dice 'VOLVIÓ'
    ADELANTO=0
done
de_nuevo; escenario '{"storage_codigo":403}'; correr; chequear "403 en el storage sin otra novedad: avisa qué no se mira" dice 'no se está mirando el storage.'
escenario '{"storage_codigo":403,"adelanto":3700}'; ADELANTO=3700; correr; chequear "una sola vez" [ "$(mensajes)" = 0 ]
ADELANTO=0
de_nuevo; escenario '{"contabo":"rechaza"}'; correr; chequear "credencial rechazada: avisa" dice 'rechaza la credencial'
escenario '{"contabo":"rechaza","adelanto":3700}'; ADELANTO=3700; correr; chequear "una sola vez" [ "$(mensajes)" = 0 ]
ADELANTO=0

echo "12. certificados"
de_nuevo; escenario; SERVIDORES=$(secreto "https://127.0.0.1:$seguro10/resumen.json") correr
chequear "a 10 días avisa" dice 'CERTIFICADO: 127.0.0.1 vence en 9 días'
SERVIDORES=$(secreto "https://127.0.0.1:$seguro10/resumen.json") correr
chequear "el mismo día no repite" [ "$(mensajes)" = 0 ]
SERVIDORES=$(secreto "https://127.0.0.1:$seguro2/resumen.json")
de_nuevo; correr; chequear "a 2 días avisa" dice 'vence en 1 días'
SERVIDORES=$(secreto "http://127.0.0.1:$puerto/resumen.json")

echo "13. otra clave del estado: empieza de cero, sin «volvió» falsos"
de_nuevo; escenario '{"resumen":503}'; correr
escenario; SERVIDORES=$(secreto "http://127.0.0.1:$puerto/resumen.json" otro-nombre) correr
chequear "termina bien y callado" [ "$CODIGO-$(mensajes)" = 0-0 ]

echo "14. solo lectura y nada a la vista"
de_nuevo; : >"$tmp/todos.log"
for e in '{}' '{"resumen":503,"estado":"stopped"}' '{}' '{"clientes":[{"codigo":"ensayo-a","codigo_http":502}]}'; do escenario "$e"; correr; cat "$tmp/pedidos.log" >>"$tmp/todos.log"; done
chequear "a Contabo solo GET, salvo el permiso" [ "$(grep -E ' /(v1/|permiso)' "$tmp/todos.log" | grep -v -e '^GET /v1/' -e '^POST /permiso$' | wc -l)" = 0 ]
chequear "el guion no tiene otro método" bash -c "! grep -qE \"'(PUT|DELETE|PATCH)'\" servidores.mjs && [ \$(grep -c \"metodo: 'POST'\" servidores.mjs) = 2 ]"
chequear "los registros: solo los tres renglones fijos" [ "$(grep -vE '^servidores: (revisado|sin configurar, nada que hacer|ERROR \(sin detalle a propósito: este registro es público\))$' "$tmp/salidas.log" | wc -l)" = 0 ]
for dato in ensayo- nube-de-juguete 127.0.0.1 "$CLAVE" secreto-de-juguete clave-de-contabo usuario-de-juguete token-de-juguete; do
    chequear "«${dato:0:12}…» no está en los registros ni en el estado" bash -c "! grep -a -qF -- '$dato' '$tmp/salidas.log' '$tmp/estado.bin'"
done
chequear "en el repositorio no hay direcciones ni claves de la nube" bash -c "! git grep -qiE 'xdocmanager|estado\.[a-z0-9-]+\.(net|com)|[0-9a-f]{64}' -- . ':!probar-servidores.sh' ':!servidores.mjs'"

echo
if [[ $fallos -eq 0 ]]; then echo "Todo bien."; else echo "$fallos fallo(s)."; exit 1; fi
