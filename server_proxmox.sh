#!/bin/bash
#
# ==============================================================================
#  Dashboard NOC para nodo Proxmox (modo texto / TUI)
# ==============================================================================
#
#  Qué hace:
#    Pinta en una sola pantalla, actualizándose cada pocos segundos, el estado
#    del host físico, de Proxmox VE, del almacenamiento/discos y de las
#    máquinas virtuales/contenedores (y, si el nodo pertenece a un clúster,
#    también el estado de los demás nodos).
#
#  Principio de diseño para no saturar el sistema:
#    No todo se consulta al mismo ritmo. Se distingue entre:
#      - Datos "calientes" (CPU, RAM, swap, load average): cambian todo el
#        rato y son baratos de leer (/proc). Se consultan cada REFRESH s.
#      - Datos "templados" (storages, guests, nodos de clúster, red): cambian
#        con menor frecuencia y su consulta es más cara (llamadas a `pvesm`,
#        `pvesh`/API de Proxmox). Se consultan cada X segundos, no cada ciclo.
#      - Datos "fríos" (versión de kernel/SO, versión de Proxmox, SMART de
#        discos): casi no cambian durante la vida del proceso y su consulta
#        es la más cara de todas (SMART golpea directamente los discos). Se
#        consultan solo una vez al arranque, con un refresco opcional muy
#        espaciado por si el dashboard queda corriendo días.
#
#  Comportamiento de pantalla:
#    - Se usa pantalla alternativa (smcup/rmcup) para no ensuciar el scrollback
#      del terminal: al salir, todo vuelve exactamente a como estaba.
#    - Dentro de la propia pantalla alterna, el redibujado es por
#      posicionamiento absoluto de cursor (fila;columna), SIN saltos de línea
#      finales. Esto es clave: imprimir un "\n" estando en la última fila de
#      una terminal reducida provoca scroll interno y descuadra todo el
#      dashboard (la cabecera "se pierde" aunque estemos en pantalla alterna).
#    - Se calcula un presupuesto de filas según el alto real de la terminal
#      (LINES): la cabecera y la línea de estado SIEMPRE se dibujan; el resto
#      de secciones se recortan si no caben, para que reducir la ventana
#      nunca oculte la parte superior del dashboard.
#
# ==============================================================================
#
# ------------------------------------------------------------------------------
# CONFIGURACIÓN (constantes de sistema / originales, en inglés por convención)
# ------------------------------------------------------------------------------
TITLE="TU TITULO DE SERVIDOR O EL NOMNRE DEL TUYO"

# Ritmo de refresco de las métricas "calientes" del host (segundos)
REFRESH=2

# Ritmo (en segundos) de las secciones "templadas". Se convierten a "cada
# cuántos ciclos" más abajo, en función de REFRESH.
STORAGE_REFRESH_SECONDS=15   # pvesm status
GUEST_REFRESH_SECONDS=6      # VMs / CT via pvesh
NODE_REFRESH_SECONDS=10      # nodos del clúster via pvesh
NET_REFRESH_SECONDS=6        # interfaces de red (va junto a guests)

# Ritmo (en segundos) de las secciones "frías" que sí se quiere refrescar de
# vez en cuando por si el dashboard queda corriendo mucho tiempo. Un valor
# alto a propósito: son datos que casi nunca cambian en caliente.
SMART_REFRESH_SECONDS=900     # 15 min: SMART es lo más costoso, tocar poco
VERSION_REFRESH_SECONDS=3600  # 1 h: versión de SO/kernel/Proxmox

WARN_PCT=75
CRIT_PCT=90

# --- PALETA DE COLORES (constantes originales, en inglés) ---
# IMPORTANTE: C_GREEN / C_YELLOW / C_RED son la jerarquía vital de barras de
# progreso y estados (OK/WARN/CRIT). NO se tocan ni se reemplazan por el
# degradado cyberpunk: eso es lo primero que debe leerse de un vistazo.
C_RESET=$'\033[0m'
C_BOLD=$'\033[1m'
C_DIM=$'\033[2m'
C_GREEN=$'\033[92m'
C_YELLOW=$'\033[93m'
C_RED=$'\033[91m'
C_TITLE=$'\033[96m'
C_CYAN=$'\033[94m'
C_WHITE=$'\033[97m'
C_LABEL=$'\033[37m'
C_GRAY=$'\033[90m'

# --- DEGRADADO "NOC CYBERPUNK" para bordes y títulos de las tarjetas ---
# Solo decorativo (marcos de cajas, títulos de sección). Va de azules fríos
# arriba del tablero a verdes brillantes abajo, imitando un panel de control.
# La cabecera principal (imprimir_cabecera) NO usa nada de esto: se deja tal
# cual porque ya "está perfecta".
C_BLUE=$'\033[38;5;39m'        # azul brillante  -> caja RESUMEN
C_ROYAL=$'\033[38;5;69m'       # azul rey        -> caja NODO/HOST
C_SKY=$'\033[38;5;51m'         # cian puro       -> caja NODOS DEL CLUSTER
C_TEAL=$'\033[38;5;44m'        # cian-verdoso    -> caja STORAGE/SMART
C_LGREEN=$'\033[38;5;120m'     # verde claro     -> caja GUESTS
C_NEON=$'\033[38;5;46m'        # verde fuerte    -> caja INTERFACES DE RED

# ------------------------------------------------------------------------------
# LIMPIEZA / SALIDA
# ------------------------------------------------------------------------------
# Restaura el terminal a su estado normal (cursor visible, autowrap, pantalla
# principal) pase lo que pase: Ctrl+C, kill, o fin normal del script.
limpiar_salida() {
  tput sgr0 2>/dev/null
  tput cnorm 2>/dev/null
  tput smam 2>/dev/null
  tput rmcup 2>/dev/null
  printf '\033[H\033[J'
  exit
}
trap limpiar_salida INT TERM EXIT HUP

# ------------------------------------------------------------------------------
# UTILIDADES DE FORMATO
# ------------------------------------------------------------------------------
a_entero() { awk -v v="$1" 'BEGIN { print int(v+0) }'; }

# Convierte bytes a una cadena legible (B/K/M/G)
bytes_legibles() {
  awk -v b="$1" 'BEGIN {
    if (b < 1024) printf "%dB", b;
    else if (b < 1048576) printf "%.1fK", b/1024;
    else if (b < 1073741824) printf "%.1fM", b/1048576;
    else printf "%.1fG", b/1073741824;
  }'
}

# Dibuja una barra de progreso tipo [████░░░░] 42%
barra_progreso() {
  local valor="${1:-0}"
  local ancho="${2:-14}"
  local llenos=0 vacios=0 color="$C_GREEN"

  [[ "$valor" =~ ^[0-9]+$ ]] || valor=0
  (( valor < 0 )) && valor=0
  (( valor > 100 )) && valor=100

  llenos=$(( valor * ancho / 100 ))
  vacios=$(( ancho - llenos ))

  if (( valor >= CRIT_PCT )); then color="$C_RED"
  elif (( valor >= WARN_PCT )); then color="$C_YELLOW"; fi

  printf "%b[" "$color"
  printf "%${llenos}s" "" | tr ' ' '█'
  printf "%b" "$C_GRAY"
  printf "%${vacios}s" "" | tr ' ' '░'
  printf "%b] %3d%%%b" "$color" "$valor" "$C_RESET"
}

# Etiqueta OK / WARN / CRIT según umbrales (por defecto los globales)
etiqueta_estado() {
  local valor="${1:-0}" warn="${2:-$WARN_PCT}" crit="${3:-$CRIT_PCT}"
  [[ "$valor" =~ ^[0-9]+$ ]] || valor=0
  if (( valor >= crit )); then printf "%b%bCRIT%b" "$C_RED" "$C_BOLD" "$C_RESET"
  elif (( valor >= warn )); then printf "%b%bWARN%b" "$C_YELLOW" "$C_BOLD" "$C_RESET"
  else printf "%b%b OK %b" "$C_GREEN" "$C_BOLD" "$C_RESET"; fi
}

# Etiqueta de estado de una VM/CT (running/stopped/paused/...)
etiqueta_estado_vm() {
  local estado="$1"
  case "$estado" in
    running) printf "%b%bRUN%b" "$C_GREEN" "$C_BOLD" "$C_RESET" ;;
    stopped) printf "%b%bOFF%b" "$C_RED" "$C_BOLD" "$C_RESET" ;;
    paused|suspended) printf "%b%bPAU%b" "$C_YELLOW" "$C_BOLD" "$C_RESET" ;;
    *) printf "%b%b%s%b" "$C_GRAY" "$C_BOLD" "${estado^^}" "$C_RESET" ;;
  esac
}

# Etiqueta de estado de un nodo del clúster (online/offline/unknown)
etiqueta_estado_nodo() {
  local estado="$1"
  case "$estado" in
    online) printf "%b%bON %b" "$C_GREEN" "$C_BOLD" "$C_RESET" ;;
    offline) printf "%b%bOFF%b" "$C_RED" "$C_BOLD" "$C_RESET" ;;
    *) printf "%b%bN/D%b" "$C_YELLOW" "$C_BOLD" "$C_RESET" ;;
  esac
}

# Etiqueta de salud SMART resumida
etiqueta_salud_smart() {
  local estado="$1"
  case "$estado" in
    PASSED|OK) printf "%b%bOK%b" "$C_GREEN" "$C_BOLD" "$C_RESET" ;;
    UNKNOWN|N/A) printf "%b%bUNKN%b" "$C_YELLOW" "$C_BOLD" "$C_RESET" ;;
    *) printf "%b%bALRT%b" "$C_RED" "$C_BOLD" "$C_RESET" ;;
  esac
}

# ------------------------------------------------------------------------------
# RENDERIZADO (posicionamiento absoluto, sin saltos de línea finales)
# ------------------------------------------------------------------------------
# Dibuja el marco de la cabecera (líneas 1-3), respetando el ancho real de la
# terminal (COLS) para que nunca "explote" en ventanas estrechas.
imprimir_cabecera() {
  local ancho=$COLS
  (( ancho > 90 )) && ancho=90
  (( ancho < 40 )) && ancho=40
  local interior=$(( ancho - 2 ))
  local relleno=$(( interior - 2 - ${#TITLE} ))
  (( relleno < 0 )) && relleno=0
  local borde
  borde=$(printf '%*s' "$interior" '' | tr ' ' '═')

  printf "\033[1;1H\033[K%b%s" "${C_BOLD}${C_TITLE}╔${borde}╗${C_RESET}"
  printf "\033[2;1H\033[K%b%s" "${C_BOLD}${C_TITLE}║ ${C_WHITE}${TITLE}$(printf '%*s' "$relleno" '') ${C_TITLE}║${C_RESET}"
  printf "\033[3;1H\033[K%b%s" "${C_BOLD}${C_TITLE}╚${borde}╝${C_RESET}"
}

# Imprime UNA línea del cuerpo del dashboard en la fila FILA_ACTUAL y avanza
# el contador. Es el punto donde se garantiza la "responsividad vertical":
#   - Nunca se emite '\n' (evita el scroll interno que descuadra la cabecera).
#   - Si FILA_ACTUAL ya no cabe en la terminal (>= LINES-1, reservando la
#     última fila para el footer), simplemente se omite el contenido en vez
#     de desbordar la pantalla. Así, aunque se reduzca mucho la ventana, lo
#     que siempre se ve es la parte de ARRIBA del dashboard (cabecera +
#     estado + host), no un batiburrillo de líneas cortadas al vuelo.
imprimir_linea() {
  local formato="$1"; shift
  if (( FILA_ACTUAL < LINES - 1 )); then
    printf "\033[%d;1H\033[K${formato}" "$FILA_ACTUAL" "$@"
  fi
  ((FILA_ACTUAL++))
}

# ------------------------------------------------------------------------------
# TABLERO: cajas/tarjetas estilo NOC (bordes de un solo trazo ┌─┐│└┘, para
# diferenciarlas visualmente del marco doble ╔═╗ de la cabecera principal)
# ------------------------------------------------------------------------------
# Calcula el ancho "visible" de una cadena ignorando las secuencias ANSI de
# color, necesario para poder alinear el borde derecho de cada caja aunque
# el contenido lleve códigos de color embebidos.
ancho_visible() {
  local limpio
  limpio="$(printf '%s' "$1" | sed -E 's/\x1b\[[0-9;]*[a-zA-Z]//g')"
  echo "${#limpio}"
}

# Línea superior de una tarjeta: "┌─ TITULO ────────┐"
dibujar_caja_top() {
  local color="$1" titulo="$2"
  local interior=$(( ANCHO_PANEL - 2 ))
  local prefijo="─ ${titulo} "
  local relleno=$(( interior - ${#prefijo} ))
  (( relleno < 0 )) && relleno=0
  local relleno_str
  relleno_str="$(printf '%*s' "$relleno" '' | tr ' ' '─')"
  imprimir_linea "%b%b┌%s%s┐%b" "$color" "$C_BOLD" "$prefijo" "$relleno_str" "$C_RESET"
}

# Línea inferior de una tarjeta: "└──────────────────┘"
dibujar_caja_bottom() {
  local color="$1"
  local interior=$(( ANCHO_PANEL - 2 ))
  local linea
  linea="$(printf '%*s' "$interior" '' | tr ' ' '─')"
  imprimir_linea "%b└%s┘%b" "$color" "$linea" "$C_RESET"
}

# Una fila de contenido dentro de una tarjeta: "│ contenido...    │"
# El contenido ya debe venir formateado (con sus propios colores incluidos).
imprimir_fila_caja() {
  local color="$1" contenido="$2"
  local interior=$(( ANCHO_PANEL - 4 ))
  local visible relleno
  visible="$(ancho_visible "$contenido")"
  relleno=$(( interior - visible ))
  (( relleno < 0 )) && relleno=0
  imprimir_linea "%b│%b %s%*s %b│%b" "$color" "$C_RESET" "$contenido" "$relleno" "" "$color" "$C_RESET"
}

# ------------------------------------------------------------------------------
# RECOLECCIÓN DE DATOS - "CALIENTES" (cada ciclo, cada REFRESH segundos)
# ------------------------------------------------------------------------------
obtener_uso_cpu() {
  local u n s i iw ir sr st
  read -r _ u n s i iw ir sr st _ < /proc/stat
  local idle1=$((i + iw)) total1=$((u + n + s + i + iw + ir + sr + st))
  sleep 0.2
  read -r _ u n s i iw ir sr st _ < /proc/stat
  local idle2=$((i + iw)) total2=$((u + n + s + i + iw + ir + sr + st))
  local dt=$((total2 - total1)) di=$((idle2 - idle1))
  if (( dt > 0 )); then echo $(( (1000 * (dt - di) / dt + 5) / 10 )); else echo 0; fi
}

obtener_valores_memoria() {
  awk '/^MemTotal:/ {mt=int($2/1024)} /^MemFree:/ {mf=int($2/1024)} /^Buffers:/ {buf=int($2/1024)} /^Cached:/ {cac=int($2/1024)} /^MemAvailable:/ {ma=int($2/1024)} /^SwapTotal:/ {st=int($2/1024)} /^SwapFree:/ {sf=int($2/1024)} END { if (ma==0) ma=mf+buf+cac; mu=mt-ma; su=st-sf; printf "%s|%s|%s|%s\n", mt+0, mu+0, st+0, su+0 }' /proc/meminfo
}

obtener_load_average() {
  if [ -r /proc/loadavg ]; then awk '{print $1 "|" $2 "|" $3}' /proc/loadavg
  else uptime | awk -F'load average: ' '{print $2}' | awk -F',' '{gsub(/ /,"",$1); gsub(/ /,"",$2); gsub(/ /,"",$3); print $1 "|" $2 "|" $3}'; fi
}

# ------------------------------------------------------------------------------
# RECOLECCIÓN DE DATOS - "TEMPLADOS" (cada N segundos, no cada ciclo)
# ------------------------------------------------------------------------------
# Storage a nivel Proxmox (local, lvm, nfs, etc.). Cuidado: si hay storages
# NFS/iSCSI caídos, `pvesm status` puede tardar; por eso NO se llama cada
# ciclo, sino cada STORAGE_REFRESH_SECONDS.
obtener_lineas_storage() {
  pvesm status 2>/dev/null | awk 'NR==1{next} NF>=6{t=$4; u=$5; a=$6; p=0; if(t+0>0) p=int((u*100)/t); print $1"|"$2"|"t"|"u"|"a"|"p}' | head -n 8
}

# VMs (QEMU) y contenedores (LXC) del nodo actual, vía API de Proxmox.
obtener_guests() {
  local nodo="$1"
  if ! command -v pvesh >/dev/null || ! command -v python3 >/dev/null; then return; fi
  pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | python3 -c '
import json, sys
try: data = json.load(sys.stdin)
except: sys.exit(0)
nodo = sys.argv[1]
filas = []
for x in data:
    if x.get("node") != nodo: continue
    typ = x.get("type", "")
    if typ not in ("qemu", "lxc"): continue
    vmid = str(x.get("vmid", ""))
    nombre = str(x.get("name", "-"))[:16]
    st = str(x.get("status", "unknown"))
    cpu = x.get("cpu", 0) or 0
    mcpu = x.get("maxcpu", 0) or 0
    cpct = int(cpu * 100) if cpu and mcpu else 0
    mem = x.get("mem", 0) or 0
    mmem = x.get("maxmem", 0) or 0
    mpct = int(mem * 100 / mmem) if mmem else 0
    up = x.get("uptime", 0) or 0
    if up <= 0: ustr = "n/a"
    else:
        d, h, m = up // 86400, (up % 86400) // 3600, (up % 3600) // 60
        if d > 0: ustr = f"{d}d{h}h"
        elif h > 0: ustr = f"{h}h{m}m"
        else: ustr = f"{m}m"
    t = "VM" if typ == "qemu" else "CT"
    filas.append((typ != "qemu", st != "running", -cpct, -mpct, vmid, f"{t}|{vmid}|{nombre}|{st}|{cpct}|{mpct}|{ustr}"))
filas.sort()
for f in filas[:15]: print(f[5])
' "$nodo"
}

# Nodos del clúster (si el servidor pertenece a uno). Si es un nodo único,
# esta función devuelve 0 líneas y la sección se omite en el render.
obtener_nodos_cluster() {
  if ! command -v pvesh >/dev/null || ! command -v python3 >/dev/null; then return; fi
  pvesh get /cluster/resources --type node --output-format json 2>/dev/null | python3 -c '
import json, sys
try: data = json.load(sys.stdin)
except: sys.exit(0)
filas = []
for x in data:
    if x.get("type") != "node": continue
    nombre = str(x.get("node", "-"))
    estado = str(x.get("status", "unknown"))
    cpu = x.get("cpu", 0) or 0
    mcpu = x.get("maxcpu", 0) or 0
    cpct = int(cpu * 100) if cpu and mcpu else 0
    mem = x.get("mem", 0) or 0
    mmem = x.get("maxmem", 0) or 0
    mpct = int(mem * 100 / mmem) if mmem else 0
    up = x.get("uptime", 0) or 0
    if up <= 0: ustr = "n/a"
    else:
        d, h = up // 86400, (up % 86400) // 3600
        ustr = f"{d}d{h}h" if d > 0 else f"{h}h"
    filas.append((estado != "online", nombre, f"{nombre}|{estado}|{cpct}|{mpct}|{ustr}"))
filas.sort()
for f in filas: print(f[2])
'
}

# Interfaces de red (bytes RX/TX acumulados y estado operacional)
obtener_lineas_red() {
  awk 'NR>2 {i=$1; sub(":$","",i); if(i=="lo") next; print i "|" $2 "|" $10}' /proc/net/dev | while IFS='|' read -r iface rx tx; do
    estado="DOWN"
    [ -r "/sys/class/net/$iface/operstate" ] && estado=$(cat "/sys/class/net/$iface/operstate")
    echo "$iface|${estado^^}|$rx|$tx"
  done | head -n 4
}

# ------------------------------------------------------------------------------
# RECOLECCIÓN DE DATOS - "FRÍOS" (una vez al arranque + refresco muy espaciado)
# ------------------------------------------------------------------------------
# Snapshot SMART de los discos físicos. Es lo más costoso de todo el script
# (smartctl abre cada disco), por eso se trata como snapshot: se toma al
# arrancar y solo se repite cada SMART_REFRESH_SECONDS.
obtener_snapshot_smart() {
  if ! command -v smartctl >/dev/null 2>&1; then echo "SMARTCTL_MISSING"; return; fi
  lsblk -dno NAME,TYPE,MODEL,SERIAL 2>/dev/null | awk '$2=="disk"{print "/dev/"$1"|"$3"|"$4}' | while IFS='|' read -r disco modelo serie; do
    [ -z "$disco" ] && continue
    salud="$(smartctl -H "$disco" 2>/dev/null | awk '/SMART overall-health/{sub(/^.*result: /,""); print; ok=1} /SMART Health Status:/{sub(/^.*Status: /,""); print; ok=1} END{if(!ok) print "UNKNOWN"}')"
    printf "%s|%s|%s\n" "$disco" "$salud" "${modelo:-n/a}"
  done
}

# Versión completa de Linux (distro + kernel + arquitectura)
obtener_version_sistema() {
  local pretty="" arch=""
  if [ -r /etc/os-release ]; then
    pretty="$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2}' /etc/os-release)"
  fi
  [ -z "$pretty" ] && pretty="$(uname -s) $(uname -r)"
  arch="$(uname -m 2>/dev/null)"
  printf "%s (%s) · kernel %s" "$pretty" "$arch" "$(uname -r 2>/dev/null)"
}

# Versión de Proxmox VE (pve-manager) instalada
obtener_version_proxmox() {
  if command -v pveversion >/dev/null 2>&1; then
    pveversion 2>/dev/null | head -n1
  else
    echo "Proxmox no detectado (pveversion no disponible)"
  fi
}

# ------------------------------------------------------------------------------
# ARRANQUE
# ------------------------------------------------------------------------------
tput smcup 2>/dev/null   # pantalla alternativa: nada de esto tocará el scrollback
tput civis 2>/dev/null   # oculta el cursor
tput rmam 2>/dev/null    # desactiva autowrap: una línea más larga que la
                          # terminal se recorta en vez de saltar a la de abajo
                          # (evita que el desbordamiento horizontal empuje
                          # contenido hacia abajo / cause scroll)
printf '\033[H\033[J'    # limpieza única al inicio

# Datos "fríos": una sola vez al arrancar
SMART_OUTPUT="$(obtener_snapshot_smart)"
SMART_AVAILABLE=1
if [ "$SMART_OUTPUT" = "SMARTCTL_MISSING" ] || [ -z "$SMART_OUTPUT" ]; then
  SMART_AVAILABLE=0
fi
OS_VERSION="$(obtener_version_sistema)"
PVE_VERSION="$(obtener_version_proxmox)"

# Conversión de segundos -> "cada cuántos ciclos" según REFRESH
CICLOS_STORAGE=$(( STORAGE_REFRESH_SECONDS / REFRESH )); (( CICLOS_STORAGE < 1 )) && CICLOS_STORAGE=1
CICLOS_GUEST=$(( GUEST_REFRESH_SECONDS / REFRESH ));     (( CICLOS_GUEST < 1 )) && CICLOS_GUEST=1
CICLOS_NODOS=$(( NODE_REFRESH_SECONDS / REFRESH ));      (( CICLOS_NODOS < 1 )) && CICLOS_NODOS=1
CICLOS_RED=$(( NET_REFRESH_SECONDS / REFRESH ));         (( CICLOS_RED < 1 )) && CICLOS_RED=1
CICLOS_SMART=$(( SMART_REFRESH_SECONDS / REFRESH ));     (( CICLOS_SMART < 1 )) && CICLOS_SMART=1
CICLOS_VERSION=$(( VERSION_REFRESH_SECONDS / REFRESH )); (( CICLOS_VERSION < 1 )) && CICLOS_VERSION=1

CONTADOR_CICLOS=0
STORAGE_OUTPUT=""
GUEST_OUTPUT=""
NODOS_OUTPUT=""
NET_OUTPUT=""
QEMU_T=0; QEMU_R=0; LXC_T=0; LXC_R=0

# ------------------------------------------------------------------------------
# BUCLE PRINCIPAL
# ------------------------------------------------------------------------------
while true; do
  ((CONTADOR_CICLOS++))
  COLS=$(tput cols 2>/dev/null || echo 120)
  LINES=$(tput lines 2>/dev/null || echo 32)
  [[ -z "$LINES" || "$LINES" -le 0 ]] && LINES=32

  # Mismo clamp que la cabecera (40-90) para que las tarjetas queden
  # alineadas visualmente con el marco doble del título.
  ANCHO_PANEL=$COLS
  (( ANCHO_PANEL > 90 )) && ANCHO_PANEL=90
  (( ANCHO_PANEL < 40 )) && ANCHO_PANEL=40

  HOST="$(hostname 2>/dev/null || uname -n 2>/dev/null)"
  NOW="$(date '+%Y-%m-%d %H:%M:%S')"
  CPU_COUNT="$(nproc 2>/dev/null || echo 1)"

  # --- Datos calientes: cada ciclo ---
  IFS='|' read -r LOAD1 LOAD5 LOAD15 <<< "$(obtener_load_average)"
  CPU_USED="$(a_entero "$(obtener_uso_cpu)")"
  IFS='|' read -r MEM_TOTAL MEM_USED SWAP_TOTAL SWAP_USED <<< "$(obtener_valores_memoria)"

  (( MEM_TOTAL <= 0 )) && MEM_TOTAL=1
  MEM_PCT=$(( MEM_USED * 100 / MEM_TOTAL ))
  if (( SWAP_TOTAL > 0 )); then SWAP_PCT=$(( SWAP_USED * 100 / SWAP_TOTAL )); else SWAP_PCT=0; fi

  # --- Datos templados: solo cada X ciclos, para no saturar ---
  if (( CONTADOR_CICLOS == 1 || CONTADOR_CICLOS % CICLOS_STORAGE == 0 )); then
    STORAGE_OUTPUT="$(obtener_lineas_storage)"
  fi

  if (( CONTADOR_CICLOS == 1 || CONTADOR_CICLOS % CICLOS_GUEST == 0 )); then
    GUEST_OUTPUT="$(obtener_guests "$HOST")"
    QEMU_T=0; QEMU_R=0; LXC_T=0; LXC_R=0
    while IFS='|' read -r typ _ _ st _; do
      [ -z "$typ" ] && continue
      if [ "$typ" = "VM" ]; then ((QEMU_T++)); [ "$st" = "running" ] && ((QEMU_R++)); fi
      if [ "$typ" = "CT" ]; then ((LXC_T++)); [ "$st" = "running" ] && ((LXC_R++)); fi
    done <<< "$GUEST_OUTPUT"
  fi

  if (( CONTADOR_CICLOS == 1 || CONTADOR_CICLOS % CICLOS_NODOS == 0 )); then
    NODOS_OUTPUT="$(obtener_nodos_cluster)"
  fi

  if (( CONTADOR_CICLOS == 1 || CONTADOR_CICLOS % CICLOS_RED == 0 )); then
    NET_OUTPUT="$(obtener_lineas_red)"
  fi

  # --- Datos fríos: refresco opcional, muy espaciado ---
  if (( CONTADOR_CICLOS % CICLOS_SMART == 0 )); then
    NUEVO_SMART="$(obtener_snapshot_smart)"
    if [ "$NUEVO_SMART" != "SMARTCTL_MISSING" ] && [ -n "$NUEVO_SMART" ]; then
      SMART_OUTPUT="$NUEVO_SMART"
      SMART_AVAILABLE=1
    fi
  fi
  if (( CONTADOR_CICLOS % CICLOS_VERSION == 0 )); then
    OS_VERSION="$(obtener_version_sistema)"
    PVE_VERSION="$(obtener_version_proxmox)"
  fi

  TOP_PROC="$(ps -eo pid,%cpu,%mem,comm --sort=-%cpu 2>/dev/null | awk 'NR==2 { printf "PID:%-6s %%CPU:%-5s %%MEM:%-5s %-15s",$1,$2,$3,$4 }')"

  OVERALL="OK"
  OVERALL_COLOR="$C_GREEN"
  if (( MEM_PCT >= 90 || CPU_USED >= 90 )); then OVERALL="CRITICAL"; OVERALL_COLOR="$C_RED"
  elif (( MEM_PCT >= 80 || CPU_USED >= 75 )); then OVERALL="WARNING"; OVERALL_COLOR="$C_YELLOW"; fi

  # ---------------------------- RENDERIZADO ----------------------------------
  # Tablero tipo NOC: cada bloque de información es una tarjeta con marco
  # propio (┌─┐│└┘). El color de cada tarjeta sigue un degradado azul -> cian
  # -> verde a medida que se baja en el dashboard. La cabecera (marco doble
  # ╔═╗) no se toca. Las barras de progreso y etiquetas OK/WARN/CRIT siguen
  # usando exclusivamente verde/amarillo/rojo: esa jerarquía es intocable.
  imprimir_cabecera

  FILA_ACTUAL=4

  # --- Tarjeta: RESUMEN (azul) ---
  dibujar_caja_top "$C_BLUE" "RESUMEN DEL NODO"
  imprimir_fila_caja "$C_BLUE" "$(printf "${C_LABEL}Host:${C_RESET} ${C_WHITE}%-16s${C_RESET} ${C_LABEL}Fecha:${C_RESET} ${C_WHITE}%-19s${C_RESET} ${C_LABEL}Estado:${C_RESET} %b%b%-8s%b" "$HOST" "$NOW" "$OVERALL_COLOR" "$C_BOLD" "$OVERALL" "$C_RESET")"
  imprimir_fila_caja "$C_BLUE" "$(printf "${C_LABEL}SO: ${C_RESET}${C_WHITE}%s${C_RESET}" "$OS_VERSION")"
  imprimir_fila_caja "$C_BLUE" "$(printf "${C_LABEL}PVE:${C_RESET} ${C_WHITE}%s${C_RESET}" "$PVE_VERSION")"
  imprimir_fila_caja "$C_BLUE" "$(printf "${C_LABEL}Top:${C_RESET} ${C_WHITE}%s${C_RESET}" "$TOP_PROC")"
  dibujar_caja_bottom "$C_BLUE"

  # --- Tarjeta: NODO / HOST (azul rey) ---
  dibujar_caja_top "$C_ROYAL" "NODO / HOST"
  imprimir_fila_caja "$C_ROYAL" "$(printf "${C_LABEL}%-13s${C_RESET} %s %s" "CPU ($CPU_COUNT)" "$(barra_progreso "$CPU_USED" 14)" "$(etiqueta_estado "$CPU_USED")")"
  imprimir_fila_caja "$C_ROYAL" "$(printf "${C_LABEL}%-13s${C_RESET} %s %s  ${C_GRAY}%s/%s MiB${C_RESET}" "Memoria" "$(barra_progreso "$MEM_PCT" 14)" "$(etiqueta_estado "$MEM_PCT")" "$MEM_USED" "$MEM_TOTAL")"
  imprimir_fila_caja "$C_ROYAL" "$(printf "${C_LABEL}%-13s${C_RESET} %s %s  ${C_GRAY}%s/%s MiB${C_RESET}" "Swap" "$(barra_progreso "$SWAP_PCT" 14)" "$(etiqueta_estado "$SWAP_PCT" 25 50)" "$SWAP_USED" "$SWAP_TOTAL")"
  imprimir_fila_caja "$C_ROYAL" "$(printf "${C_LABEL}Load Avg:${C_RESET} %s, %s, %s" "$LOAD1" "$LOAD5" "$LOAD15")"
  dibujar_caja_bottom "$C_ROYAL"

  # --- Tarjeta: NODOS DEL CLÚSTER (cian) — solo si hay más de 1 nodo ---
  if [ -n "$NODOS_OUTPUT" ]; then
    NUM_NODOS=$(printf '%s\n' "$NODOS_OUTPUT" | grep -c .)
    if (( NUM_NODOS > 1 )); then
      dibujar_caja_top "$C_SKY" "NODOS DEL CLUSTER"
      while IFS='|' read -r nom estado cpct mpct up; do
        [ -z "$nom" ] && continue
        imprimir_fila_caja "$C_SKY" "$(printf "${C_WHITE}%-12s${C_RESET} %s ${C_LABEL}CPU${C_RESET} %s ${C_LABEL}MEM${C_RESET} %s ${C_GRAY}%7s${C_RESET}" \
          "${nom:0:12}" "$(etiqueta_estado_nodo "$estado")" "$(barra_progreso "$cpct" 8)" "$(barra_progreso "$mpct" 8)" "$up")"
      done <<< "$NODOS_OUTPUT"
      dibujar_caja_bottom "$C_SKY"
    fi
  fi

  # --- Tarjeta: STORAGE & SMART (cian-verdoso) ---
  dibujar_caja_top "$C_TEAL" "STORAGES & DISCOS (SMART)"
  if [ -n "$STORAGE_OUTPUT" ]; then
    while IFS='|' read -r store tipo total usado disp pct; do
      [ -z "$store" ] && continue
      imprimir_fila_caja "$C_TEAL" "$(printf "${C_WHITE}%-12s${C_RESET} ${C_LABEL}%-7s${C_RESET} %s %s" "${store:0:12}" "$tipo" "$(barra_progreso "$pct" 12)" "$(etiqueta_estado "$pct")")"
    done <<< "$STORAGE_OUTPUT"
  else
    imprimir_fila_caja "$C_TEAL" "${C_GRAY}No hay datos de storage${C_RESET}"
  fi
  if [ "$SMART_AVAILABLE" -eq 1 ]; then
    imprimir_fila_caja "$C_TEAL" "${C_DIM}Discos físicos (snapshot, refresco cada $((SMART_REFRESH_SECONDS/60)) min):${C_RESET}"
    while IFS='|' read -r disco salud modelo; do
      [ -z "$disco" ] && continue
      imprimir_fila_caja "$C_TEAL" "$(printf "${C_WHITE}%-9s${C_RESET} ${C_LABEL}SMART:${C_RESET} %s ${C_DIM}%-20.20s${C_RESET}" "$disco" "$(etiqueta_salud_smart "$salud")" "$modelo")"
    done <<< "$SMART_OUTPUT"
  fi
  dibujar_caja_bottom "$C_TEAL"

  # --- Tarjeta: GUESTS (verde claro) ---
  dibujar_caja_top "$C_LGREEN" "GUESTS (QEMU + LXC)"
  imprimir_fila_caja "$C_LGREEN" "$(printf "${C_LABEL}QEMU:${C_RESET} %s ${C_LABEL}ON:${C_RESET} ${C_GREEN}%s${C_RESET}    ${C_LABEL}LXC:${C_RESET} %s ${C_LABEL}ON:${C_RESET} ${C_GREEN}%s${C_RESET}" "$QEMU_T" "$QEMU_R" "$LXC_T" "$LXC_R")"
  if [ -n "$GUEST_OUTPUT" ]; then
    imprimir_fila_caja "$C_LGREEN" "${C_DIM}TYP ID    NAME             ST   CPU   MEM   UPTIME${C_RESET}"
    while IFS='|' read -r typ vmid nombre st cpct mpct up; do
      [ -z "$typ" ] && continue
      imprimir_fila_caja "$C_LGREEN" "$(printf "${C_WHITE}%-3s %-5s %-16.16s %s ${C_WHITE}%4s%% %4s%% %7s${C_RESET}" "$typ" "$vmid" "$nombre" "$(etiqueta_estado_vm "$st")" "$cpct" "$mpct" "$up")"
    done <<< "$GUEST_OUTPUT"
  else
    imprimir_fila_caja "$C_LGREEN" "${C_GRAY}No hay VMs o Contenedores${C_RESET}"
  fi
  dibujar_caja_bottom "$C_LGREEN"

  # --- Tarjeta: INTERFACES DE RED (verde fuerte) ---
  dibujar_caja_top "$C_NEON" "INTERFACES DE RED"
  if [ -n "$NET_OUTPUT" ]; then
    while IFS='|' read -r iface estado rx tx; do
      [ -z "$iface" ] && continue
      rx_str="$(bytes_legibles "$rx")"; tx_str="$(bytes_legibles "$tx")"
      color_estado="$C_GREEN"; [ "$estado" != "UP" ] && color_estado="$C_RED"
      imprimir_fila_caja "$C_NEON" "$(printf "${C_WHITE}%-10s${C_RESET} %b%-6s${C_RESET} ${C_DIM}RX:${C_RESET}%-8s ${C_DIM}TX:${C_RESET}%-8s" "$iface" "$color_estado" "$estado" "$rx_str" "$tx_str")"
    done <<< "$NET_OUTPUT"
  fi
  dibujar_caja_bottom "$C_NEON"

  # Limpieza de líneas residuales inferiores (anti-parpadeo / anti-basura)
  for (( i=FILA_ACTUAL; i<LINES; i++ )); do
    printf "\033[%d;1H\033[K" "$i"
  done
  printf "\033[%d;1H\033[K%b" "$LINES" "${C_GRAY}Dashboard Proxmox NOC · Ctrl+C para salir${C_RESET}"

  sleep "$REFRESH"
done