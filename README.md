 🖥️ Proxmox NOC Dashboard

Dashboard en modo texto (TUI) para monitorear un nodo **Proxmox VE** desde la propia terminal del servidor. Una sola pantalla, estilo centro de operaciones (NOC), que se redibuja cada pocos segundos con el estado del host, del clúster, del almacenamiento/discos y de las máquinas virtuales/contenedores.


---

## ⚙️ Configuración: solo necesitás tocar UNA variable

Todo el script funciona out-of-the-box. Lo único que normalmente vas a querer personalizar es el **título** que aparece en la cabecera, al principio del archivo:

```bash
TITLE="TU TITULO DE SERVIDOR O EL NOMNRE DEL TUYO"
```

Cambiá ese valor por el nombre de tu servidor/proyecto y listo — el resto del script se adapta solo (ancho de terminal, umbrales, secciones, clúster detectado o no, etc.). No hace falta tocar nada más para que funcione.

> El resto de las constantes al inicio del archivo (tiempos de refresco, umbrales de alerta, paleta de colores) tienen valores pensados para no saturar el servidor y ya vienen ajustados; son opcionales de tocar, no obligatorios.

---

## 📋 ¿Qué muestra?

| Tarjeta | Contenido |
|---|---|
| **Resumen del nodo** | Hostname, fecha/hora, estado global (OK/WARNING/CRITICAL), versión completa del SO (distro + kernel + arquitectura), versión de Proxmox VE, proceso con mayor consumo de CPU |
| **Nodo / Host** | Uso de CPU, memoria RAM y swap (con barra gráfica y estado), load average (1/5/15 min) |
| **Nodos del clúster** | Si el servidor pertenece a un clúster Proxmox de más de un nodo: estado (online/offline), CPU, memoria y uptime de cada nodo. Se oculta automáticamente en un nodo standalone |
| **Storages & discos (SMART)** | Uso de cada storage registrado en Proxmox (`pvesm status`) y salud SMART de los discos físicos detectados |
| **Guests (QEMU + LXC)** | Totales de VMs y contenedores encendidos/apagados, y tabla con tipo, ID, nombre, estado, %CPU, %MEM y uptime de cada uno |
| **Interfaces de red** | Estado (UP/DOWN) y tráfico RX/TX acumulado de cada interfaz de red |

Todo con barras de progreso y semáforo **verde / amarillo / rojo** (OK / WARN / CRIT) consistente en cada métrica — esa jerarquía de color nunca cambia, sin importar el tema visual del resto del tablero.

---

## ✅ Requisitos

- Bash (probado en Debian/Proxmox VE, no requiere shells adicionales)
- Utilidades estándar de Linux: `awk`, `ps`, `lsblk`, `tput`
- **Opcional mas recomendado** para funcionalidad completa:
  - `pvesm` y `pvesh` (vienen con Proxmox VE) → storages, guests y nodos del clúster
  - `python3` → parseo de la salida JSON de `pvesh`
  - `smartctl` (paquete `smartmontools`) → salud SMART de los discos
  - `pveversion` (viene con Proxmox VE) → versión de Proxmox en la cabecera

Si alguna de estas herramientas no está instalada, esa sección se omite o se muestra como "no disponible" — el script nunca se rompe por dependencias faltantes.

---

## 🚀 Instalación y uso

```bash
# Descargar
wget https://raw.githubusercontent.com/<tu-usuario>/<tu-repo>/main/server_proxmox.sh

# Dar permisos de ejecución
chmod +x server_proxmox.sh

# Ejecutar
./server_proxmox.sh
```

Para salir, `Ctrl+C`. El script restaura la terminal a su estado normal (cursor visible, sin residuos en el scrollback) sin importar cómo se cierre.

### Recomendado: correrlo dentro de `tmux`/`screen`

Como cualquier dashboard TUI, conviene lanzarlo dentro de una sesión de `tmux` o `screen` para poder desconectarte de la SSH sin matar el proceso:

```bash
tmux new -s noc
./server_proxmox.sh
# Ctrl+B, D para desconectar sin cerrar el dashboard
```

---

## 🎨 Diseño visual

- Cada sección es una **tarjeta** independiente con su propio marco (`┌─┐│└┘`), con un degradado de color que va de azules fríos (arriba) a verdes brillantes (abajo), estilo panel de control.
- La cabecera principal usa un marco doble (`╔═╗`) para diferenciarse del resto del tablero.
- El dashboard es **responsivo**: si reducís la ventana de la terminal, el contenido se recorta de abajo hacia arriba, pero la cabecera y el resumen del nodo siempre permanecen visibles.
- Usa pantalla alternativa (`smcup`/`rmcup`): al salir, tu terminal queda exactamente como antes de correr el script, sin dejar basura en el historial de scroll.

---

## 🧠 Filosofía de refresco (para no saturar el servidor)

No todos los datos se consultan al mismo ritmo:

- **Datos calientes** (CPU, RAM, swap, load average): cada `REFRESH` segundos (por defecto 2s). Son baratos, se leen de `/proc`.
- **Datos templados** (storages, guests, nodos del clúster, red): cada 6-15 segundos vía `pvesm`/`pvesh`. Son consultas más costosas y no necesitan actualizarse cada segundo.
- **Datos fríos** (SMART, versión de SO/Proxmox): una sola vez al arrancar, con refresco opcional muy espaciado (15 min para SMART, 1 h para versiones), ya que casi nunca cambian mientras el dashboard está corriendo.

Estos tiempos también son constantes configurables al inicio del script, aunque no es necesario tocarlas para un uso normal.

---

## 📄 Licencia

Este proyecto se distribuye bajo la licencia [MIT](LICENSE).

---

## 🤝 Contribuciones

Issues y pull requests son bienvenidos. Si encontrás un caso donde `pvesh`/`pvesm`/`smartctl` devuelven un formato distinto al esperado, abrí un issue con la salida de esos comandos en tu entorno.