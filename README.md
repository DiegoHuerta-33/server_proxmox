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
