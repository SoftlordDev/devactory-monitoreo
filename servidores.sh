#!/usr/bin/env bash
# Los servidores de XDoc en la nube, vistos desde afuera. Ver README.md y servidores.mjs.
#
#   servidores.sh <archivo-de-estado>
#
# ESTE REPOSITORIO Y SUS REGISTROS SON PÚBLICOS: la salida de servidores.mjs se descarta entera (también la de un error,
# que podría citar un dato del secreto) y solo queda uno de estos tres renglones fijos.
set -uo pipefail
cd "$(dirname "$0")"

if [[ -z "$(printf '%s' "${SERVIDORES:-}" | tr -d '[:space:]')" ]]; then
  echo "servidores: sin configurar, nada que hacer"
  exit 0
fi
if node servidores.mjs "${1:?falta el archivo de estado}" >/dev/null 2>&1; then
  echo "servidores: revisado"
else
  echo "servidores: ERROR (sin detalle a propósito: este registro es público)"
  exit 1
fi
