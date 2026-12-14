# Ember Editor — sistema de diseño

Una sola paleta grafito, un solo acento, una sola rejilla. Este documento es la
referencia de lo que el chrome del editor puede usar; `editor.rml` implementa
los valores y `src/tools/editor/ui/theme.zig` los expone por nombre para el
código que escribe estilos en caliente.

## Paleta

| Rol | Hex | Uso |
|---|---|---|
| `bg` | `#101216` | ventana, gutters, huecos entre paneles |
| `input` | `#0d0f13` | inputs, code pane, consola |
| `panel` | `#16191e` | cuerpo de panel |
| `header` | `#1c2026` | títulos de panel, tabs, toolbar |
| `raised` | `#23272f` | botones, chips, hover sutil |
| `hover` | `#2a2f38` | hover de fila/control |
| `active` | `#333944` | pressed |
| `sunken` | `#1a1d23` | disabled y cuerpos de sección |
| `line` / `border` | `#262b33` | borde normal |
| `line-strong` | `#333a45` | borde de control, separador |
| `line-hover` | `#4a5260` | borde en hover |
| `text` | `#e4e7eb` | texto principal |
| `dim` | `#a1a8b2` | etiquetas y texto secundario |
| `faint` | `#6d747f` | placeholders, timestamps |
| `accent` | `#3f8cff` | foco, selección, subrayado de tab |
| `accent-soft` | `#1d4b85` | relleno de control activo |
| `accent-lit` | `#7db2ff` | texto/icono sobre superficie oscura |
| `selection` | `#1e4a86` | fila seleccionada |
| `ok` / `warn` / `error` | `#4cb782` / `#d7a545` / `#e2605f` | estado |

Colores que **no** son del tema y no deben usarse en el chrome: los de los ejes
y del gizmo, y los de sintaxis del editor de código. Van en su bloque.

## Tipografía

- Inter. Base 12 px; etiquetas y controles 11 px; metadatos 10 px.
- Títulos de panel 11 px con `letter-spacing: 1px`.
- Código y gutter: JetBrains Mono 12 px (11 px el número de línea), cargada
  desde `libs/fonts/` en el shim como familia propia. El avance es 7 px por
  celda a 12 px, así que columnas, guías y tabulaciones caen exactas.
- RmlUI no soporta `text-transform`: las mayúsculas se escriben en el texto.

## Geometría

- Rejilla de 4 px (`space` en `theme.zig`: 2/4/8/12/16).
- Radio: controles 3 px, paneles 4 px. Nada de píldoras.
- Filas de propiedad 24 px, cabecera de sección 28 px, título de panel 30 px.
- Bordes siempre de 1 px; la profundidad viene del valor de superficie, no de
  sombras (el overlay descarta `box-shadow`).

## Estados

- `hover`: sube un nivel de superficie y aclara el borde.
- `active`: `active` como fondo; en tabs y herramientas, `accent-soft` + borde
  `accent`.
- `focus`: borde `accent` de 1 px; nunca outline grueso.
- `selected`: fondo `selection`, texto blanco.
- `disabled`: texto `faint`, fondo `sunken`, sin hover.
- Encabezados de sección neutros: el color del tipo de componente va en el
  icono, no en el fondo.

## Reglas de composición

- Un panel tiene header (icono + título + herramientas), body y estado vacío.
- El foco y la selección son el único sitio donde aparece el azul.
- Nada de rayas alternas en el Outliner ni fondos saturados por sección.
- Todo control visible hace algo real; no hay placeholders.
- Los ids y la geometría de los paneles los consume también el código (docking,
  input, tests): cambiar un id o un rect requiere actualizar esos consumidores.

## Consola y Content Browser

- Consola: toolbar de 30 px (búsqueda, All/Info/Warn/Error, Clear, contador);
  cada fila mide 20 px y lleva raíl de severidad de 2 px + icono tintado. El
  fondo tintado de warn/err es translúcido: informa sin gritar.
- Un panel vacío explica por qué lo está (sin logs vs. filtro sin coincidencias;
  carpeta vacía vs. filtro sin assets; escena vacía vs. búsqueda sin actores).
  Nunca un hueco negro.
- Content Browser: tiles de 104×86 centrados, icono de 26 px según el tipo de
  asset, nombre a 10 px; árbol de carpetas con cabeceras de sección.
- El explorador lista el **proyecto real**, no un volcado de `scripts/`:
  `scripts/` (con una carpeta anidada), `prefabs/` y las escenas `.zson` de la
  raíz. La raíz es la del `project.config` del directorio de arranque o, si no
  lo hay, `samples/first-game`; las rutas guardadas son relativas a esa raíz, así
  que abrir y guardar escriben el archivo que se abrió, esté donde esté.
- Cada tile sabe qué abre: `.lua` → pestaña del code pane; `.zson` → carga de
  escena o instanciación de prefab si vive en `prefabs/`.
- El árbol de carpetas es navegable y sale del mismo escaneo: se dibuja una
  fila por cada directorio real que abrió el recorrido (raíz «Assets», luego
  `prefabs/`, `scripts/`, `scripts/globals/`…), ordenado padre antes que hijo e
  indentado por profundidad. Pulsar una fila cambia la carpeta del grid; el
  grid enseña solo los hijos directos de esa carpeta y el breadcrumb dice cuál
  es. La carpeta vacía no es un hueco negro: explica que no tiene archivos
  que se puedan abrir o que hay que abrir una subcarpeta.
- Al arrancar se selecciona `scripts/` si existe (es donde vive el script del
  code pane); si el proyecto no tiene esa carpeta, se empieza en la raíz.
- Acciones por tile: clic derecho sobre un tile abre un menú que nombra el
  archivo y ofrece **Rename…**, **Duplicate**, **Delete** e **Import File…**.
  Sobre espacio vacío del panel el mismo menú ofrece las acciones de carpeta
  (**Import File…** y **New Folder…**). Renombrar pide un nombre (sin rutas,
  `.lua`/`.zson`, conservando la extensión) y mantiene la carpeta y la ranura;
  duplicar copia al primer nombre libre (`player copy.lua`, `player copy 2.lua`);
  borrar exige un segundo clic de confirmación; importar copia un archivo
  externo a la carpeta abierta; crear carpeta añade una fila al árbol y navega
  a ella. Ninguna acción pisa un archivo existente. Renombrar, duplicar o
  borrar el archivo abierto está bloqueado si tiene cambios sin guardar.
- Las carpetas que crea el editor se anotan en `.ember/folders` (una ruta
  relativa por línea) y el escaneo de arranque las recorre un nivel, así que la
  fila vuelve y también los assets importados en ella, esté en la raíz o en una
  carpeta anidada. Es el único archivo de estado que el editor añade al
  proyecto; una carpeta borrada por fuera simplemente deja de abrirse y sale
  del árbol, y una línea del manifiesto que apunte fuera del proyecto
  (`/`, `..`, `\`) se ignora en vez de escaparse.
- Clic derecho sobre una fila del árbol ofrece **Rename folder**: pide un solo
  segmento, renombra el directorio y reescribe las rutas que cuelgan de él
  (filas del árbol, tiles, pestañas, carpeta abierta y ruta de guardado), así
  que los archivos siguen abriéndose y guardándose en su sitio. La raíz no se
  puede renombrar: su fila abre las acciones de carpeta. Un nombre ocupado se
  rechaza sin tocar el directorio.
- Las acciones no hacen I/O en el frame: el clic llena buffers fijos y `main`
  ejecuta el `rename`/`delete`/`copy` antes del guardián de memoria, con el
  resultado en la barra de estado y en la consola.

## Debug y Game view

- Debug comparte el cromo de Consola y Details: header de 32 px con icono y
  pastilla de estado (verde running, ámbar halted), toolbar de 30 px con los
  controles de transporte agrupados y las entradas Line/Watch etiquetadas, y
  filas de 18 px a dos tonos (clave apagada, valor claro) en vez de un volcado
  de una sola cadena. La densidad es deliberada: el dock por defecto (312 px)
  debe enseñar las 13 entradas sin recortar los watches.
- La pastilla no lleva color de fondo saturado: fondo oscuro teñido + borde,
  igual que los filtros de severidad de la consola.
- Game view: el mismo patrón de tarjeta flotante que el HUD del viewport
  (radio 4, borde `line`, fondo translúcido). El raíl izquierdo indica el
  estado de reproducción (grafito parado, verde playing, ámbar paused) y el
  pie usa separadores `·` como la barra de estado.

## Workspace Script

- El área de código es un panel real: barra de acciones como cabecera
  (editar, guardar, recargar · ir a línea · buscar · reemplazar), una fila de
  pestañas con los scripts abiertos, el código y el pie de estado. El
  diagnóstico de 22 px solo aparece cuando el parser encuentra un error; el
  «todo bien» vive en el contador del pie, porque una banda verde permanente
  se comía la última fila de código.
- Pestañas: abrir un script desde el Content Browser (o desde Ctrl+P) añade su
  pestaña, la activa y la deja marcada con el raíl de acento; se guardan las 8
  más recientes. Clic en la pestaña cambia de archivo (con el mismo aviso de
  «guarda antes» si hay cambios) y clic en la «×» de su extremo derecho la
  cierra sin borrar el archivo. La tira se reserva siempre en Script, así que
  abrir el primer archivo no desplaza el código 22 px. La etiqueta quita el
  `.lua`, se corta a 14 caracteres con `…` y lleva `*` delante cuando ese
  archivo tiene cambios sin guardar. Atajos: `Ctrl+W` cierra la pestaña activa,
  `Ctrl+Tab` / `Ctrl+Shift+Tab` recorren la tira con vuelta y `Ctrl+Shift+T`
  reabre la última cerrada. La tira recorta en vez de invadir Details.
- Ctrl+P abre Quick Open desde cualquier workspace: filtro por nombre de
  script, ocho filas (nombre + número de líneas), flechas para mover, Enter
  para abrir en el workspace Script y Escape o clic en el fondo para cerrar.
  Solo lista scripts con fuente cacheada, así que nunca ofrece una fila que el
  pane no pueda mostrar.
- Gutter de 40 px alineado a la derecha con separador; línea actual con raíl
  azul de 2 px y lavado tenue; línea con error en rojo, que gana aunque también
  sea la línea actual.
- El código no se derrama fuera del panel (`overflow: hidden`): una línea larga
  se recorta en lugar de invadir el Details.
- Outline: filas de 22 px con punto violeta (el color del componente Script),
  hover con raíl de acento y contador en la cabecera; estado vacío cuando el
  script no define funciones. Cada fila es navegable: al pulsarla el editor
  salta a su línea, la resalta en el código y la fila queda marcada `.active`.
- El listado entiende las cuatro formas de declarar Lua: `function foo()`,
  `function M:foo()`, `local function foo()` y `M.foo = function()`, y salta
  las apariciones dentro de comentarios `--`.
- El visor muestra las filas que caben entre la primera línea y el pie (11 a
  720p, más al agrandar la ventana): la rueda la desplaza (3 filas por click,
  acumulando deltas de touchpad) y el pie dice dónde está (`12-22/140`).
  Un salto desde el outline o Go To mueve la ventana para dejar dos líneas de
  contexto sobre el destino, de modo que nunca resalta una fila invisible.
- Guías de indentación: cada nivel de dos columnas se dibuja con un tallo
  `│` (U+2502) en una celda monospace, así el anidamiento se lee como una
  escalera sin desalinear el código ni añadir cajas de layout.
- Resaltado completo: palabras clave, bibliotecas estándar (`table`, `math`,
  `string`… y `ember`), nombres de llamada, campos tras `.`/`:`, números,
  cadenas, comentarios y comentarios/cadenas de corchete largo (`--[[ ]]`,
  `[[ ]]`) incluso cuando ocupan varias líneas.
- Buscar es un ciclo completo: Enter en el campo (o Ctrl+F) busca desde el
  caret, envuelve al principio al llegar al final y el aviso dice
  `match 3/8 · Ln 42`. La ventana se mueve al resultado, así que un match lejos
  no queda resaltado fuera de pantalla. Reemplazar solo actúa en modo edición y
  sustituye la siguiente coincidencia (Enter dentro del campo de reemplazo
  aplica la siguiente, como en un editor), nunca toca el archivo en frío.
- Enter en el campo de línea salta; Ctrl+S guarda, Ctrl+F busca y Ctrl+G lleva
  el foco a «ir a línea». Ninguno de estos atajos pisa el tecleo.
  La edición es buffer-backed (F5): el texto vive en `code_pane_data.Buffer`
  (caret/selección propios), la vista resaltada se reconstruye desde el
  buffer y el caret/selección son overlays posicionados como el gizmo; el
  `<textarea>` queda oculto como espejo para el camino de guardado/probes.
  Refinos VSCode: multi-caret por Ctrl+click (edición en lockstep en el modelo),
  bracket matching con highlight del par, y minimapa con barras por línea
  y rectángulo de viewport (click para saltar).
- Clic sobre una fila la convierte en línea actual (gutter, outline y pie
  siguen) sin mover la ventana: el scroll solo lo mueven la rueda, Go To y el
  outline.
- Raíl de scroll de 6 px pegado al borde derecho interior, con thumb
  proporcional al archivo; se oculta cuando todo el script cabe en la ventana.
- Abrir otro script mientras se edita pide guardar o recargar primero, en lugar
  de descartar los cambios sin avisar.
- El pie de estado y el diagnóstico usan los mismos separadores `·` que la
  status bar; el diagnóstico lleva un punto teñido (verde correcto / rojo error)
  para leerse de un vistazo.

## Coste por frame

- Las escrituras DOM se deduplican por id: escribir el mismo markup no
  re-parsea. Un panel oculto no se sincroniza. Cualquier `setText` nuevo entra
  por esa ruta; no escribir el DOM directamente desde un controlador.
