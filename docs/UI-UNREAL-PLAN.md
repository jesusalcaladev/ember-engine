# Ember Editor UI — Plan completo de calidad nivel Unreal

**Fecha:** 2026-11-28  
**Estado base:** funcional y verde — `zig build`, `zig build test`, `zig build stubs`, `zig build test-rmlui-ui`, probe `MUTATED=79 / NO-CHANGE=0`.  
**Objetivo:** llevar el editor de "funciona" a "se ve y se siente como Unreal/Unity", con una UI ordenada, alineada, con iconos legibles y una arquitectura que se actualice sola cuando el motor gane componentes, paneles o comandos.

---

## 0. Diagnóstico con evidencia

### 0.1 Iconos negros (causa raíz encontrada)

Los 55 PNG de `assets/icons/` están **casi todos negros**:

```
icons=55  black=54  non_black=1
dimensiones: 54 archivos 240x240, 1 archivo 24x24
image-color en editor.rml: 0
```

El shader de UI hace `rgb * texel.rgb` (`src/engine/render/shaders/ui.wgsl:52`). Un icono negro sobre fondo `#171d28` da negro sobre negro: por eso "se ven muchos negro". RmlUI **sí soporta tintado** (`image-color`, registrado en `libs/rmlui/Source/Core/StyleSheetSpecification.cpp:350`), pero el tint multiplica y un origen negro sigue negro.

**Solución:** normalizar a blanco en `LoadTexture` (o en build) y aplicar `image-color` por estado. Además, bajar de 240×240 a 32×32 para nitidez y memoria.

### 0.2 Inspector desalineado / recortado

En la captura `insp-strip.png` (1920×1054):

- El panel mide 316 px y la franja de componentes (5 badges) se sale por la derecha ("Script" cortado).
- Las filas usan `height: 17px`, texto de 11 px e inputs de 82 px; los valores tocan el borde derecho.
- `prop-name` al 50% deja la columna de edición sin margen consistente.
- Las cabeceras de sección usan fondos saturados (azul/verde/marrón/morado), más "juguete" que Unreal.
- Los botones de acción tienen doble signo (`++ Body`) y el espaciado icono/texto es irregular.

### 0.3 Chrome y áreas vacías

- Toolbar con iconos negros → botones ilegibles.
- "Layout: default" se corta en la barra superior.
- Viewport casi negro (`#121417`), sin grilla visible, sin stats, sin gizmo de ejes arriba a la derecha.
- Content Browser: árbol de carpetas y tiles desalineados; los tiles caen al fondo y queda un bloque negro enorme.
- Console/Debug sin estados vacíos ni filtros visibles.
- Status bar con texto de 11 px y poca jerarquía.

### 0.4 Lo que ya está bien y no se toca

- RmlUI como toolkit, sin ImGui.
- Docks redimensionables y persistencia.
- Probe de acciones real (79 controles).
- Debugger Lua, HUD in-game, ventana detached.
- Editor de código con diagnósticos Lua reales y goto-line.
- Iconos PNG ya cargados con `stbi_load` (solo falta normalizar/tintar).

---

## 1. Principios de diseño (Unreal + Unity)

1. **Un solo acento.** Azul para foco/selección; el resto es gris neutro. Nada de secciones arcoíris.
2. **Profundidad por valor, no por color.** 4 niveles de gris + borde 1 px + highlight superior 1 px.
3. **Grilla de 4 px.** Todo padding, gap, altura y radio es múltiplo de 4.
4. **Densidad con aire.** Filas de 24 px, headers de 28 px, padding de panel 8 px, gap entre paneles 4 px.
5. **Alineación estricta.** Etiqueta a la izquierda, editor a la derecha, misma línea base, mismo ancho de columna en todas las filas.
6. **Iconos monocromos blancos de 16 px**, tintados por CSS, trazo 1.5 px, set Tabler (MIT).
7. **Cada panel tiene:** header con icono/título/herramientas, body, estado vacío, hover/selección.
8. **Cada control hace algo real:** muta estado o escribe aviso en la status bar. Cero placeholders.
9. **La UI se genera desde registros**, no desde HTML hardcodeado: componentes, comandos, paneles, iconos y tema.
10. **La captura es la prueba.** Cada fase termina con before/after y checks verdes.

---

## 2. Design tokens (valores exactos)

### 2.1 Color

La paleta vigente es **grafito frío** (una sola familia neutra, un solo acento).
Los valores viven en `src/tools/editor/ui/theme.zig` y se repiten en el bloque
"Design tokens" al inicio de `editor.rml`.

| Token | Hex | Uso |
|---|---|---|
| `bg` | `#101216` | fondo de ventana / gutter |
| `input` | `#0d0f13` | inputs, code, consola |
| `panel` | `#16191e` | cuerpo de paneles |
| `header` | `#1c2026` | títulos de panel, tabs, toolbar |
| `raised` | `#23272f` | botones, chips |
| `hover` | `#2a2f38` | hover de fila/control |
| `active` | `#333944` | pressed |
| `line` / `border` | `#262b33` | borde normal |
| `line-strong` | `#333a45` | borde de control / separador |
| `text` | `#e4e7eb` | texto principal |
| `dim` | `#a1a8b2` | etiquetas, secundario |
| `faint` | `#6d747f` | placeholders, disabled |
| `accent` | `#3f8cff` | foco, selección, links |
| `accent-lit` | `#7db2ff` | texto y icono del acento |
| `accent-soft` | `#1d4b85` | relleno de control activo |
| `selection` | `#1e4a86` | fila seleccionada |
| `ok` | `#4cb782` | on, guardado |
| `warn` | `#d7a545` | warnings |
| `error` | `#e2605f` | errores |
| `axis-x` | `#ee6b6b` | eje X |
| `axis-y` | `#72d18c` | eje Y |
| `viewport` | `#202020` | fondo del Scene View |

Regla de uso: los encabezados de sección son neutros y el color de tipo va en
el icono del componente, nunca en el fondo de la cabecera.

### 2.2 Tipografía

| Rol | Fuente | Tamaño | Peso | Notas |
|---|---|---|---|---|
| Texto base | Inter | 12 px | 400 | line-height 16 px |
| Secundario | Inter | 11 px | 400 | labels, status |
| Label de sección | Inter | 10 px | 600 | MAYÚSCULAS, letter-spacing 0.6 px |
| Título de panel | Inter | 13 px | 600 | |
| Código | JetBrains Mono | 12 px | 400 | ya vendoreado en `libs/fonts/` |
| Números | Inter | 11 px | 400 | `font-variant-numeric: tabular-nums` si RmlUI lo soporta; si no, ancho fijo |

### 2.3 Espaciado y geometría

- Base: **4 px**.
- Padding de panel: **8 px**.
- Gap entre paneles: **4 px** (gutter `#0e0e0e`).
- Fila de propiedad: **24 px** alto, padding `0 8px`.
- Header de sección: **28 px**.
- Título de panel: **30 px**.
- Toolbar: **40 px**; menu bar: **30 px**; status bar: **22 px**.
- Input: **20 px** alto, radio 2 px.
- Radio de panel: **4 px**, controles **3 px** (Unreal es casi cuadrado).
- Borde: **1 px**; foco: 1 px accent + box-shadow interior sutil.
- Splitter: **6 px** de hit area, 1 px visual.

### 2.4 Estados

- `hover`: fondo +1 nivel, texto +10% claridad.
- `active`: fondo `bg-active`, borde accent.
- `focus`: borde accent, sin outline grueso.
- `selected`: fondo `selection`, texto blanco.
- `disabled`: texto `text-faint`, icono `#5c6675`, sin hover.
- `modified`: punto accent de 4 px + flecha de reset al hover.
- `error`: borde `error`, texto `error`, icono de alerta.

---

## 3. Layout objetivo

### 3.1 Diagrama (default "Ember", estética Unreal)

```
┌ Menu bar 30 ──────────────────────────────────────────────────────────────┐
│ Ember  File Edit Assets GameObject Component View Help   Synced  Account  │
├ Main toolbar 40 ──────────────────────────────────────────────────────────┤
│ Save  Undo Redo │ Select Move Rotate Scale │ Grid Snap │ Play Pause Step   │
├──────────────────────────┬──────────────────────────────┬─────────────────┤
│ Outliner 280             │ Viewport                     │ Details 360     │
│ [search] [filters]       │ [toolbar overlay]            │ [actor][type]   │
│ ▸ Player                 │                              │ [search]        │
│   ▸ Sprite               │        grid + selection      │ Transform       │
│ ▸ Camera                 │                              │ Sprite Renderer │
│                          │  stats            axis      │ RigidBody2D     │
│                          │                              │ Collider2D      │
├──────────────────────────┴──────────────────────────────┴─────────────────┤
│ Content Browser / Output Log / Debug   (240)                              │
│ [breadcrumb] [search] [filters] [tiles/list]                              │
│ Sources 200 │ asset grid 96x96 tiles                                      │
├ Status bar 22 ────────────────────────────────────────────────────────────┤
│ 4 actors · 1 selected · FPS 60 · 2.1 ms · draw 14 · Default · Synced      │
└───────────────────────────────────────────────────────────────────────────┘
```

### 3.2 Presets de layout

- **Unreal (default):** Outliner arriba-derecha, Details abajo-derecha, Content Drawer abajo.
- **Unity:** Hierarchy izquierda, Inspector derecha, Project abajo.
- **Godot:** Scene/Import izquierda, Inspector derecha, Output abajo.
- **Ember:** Outliner izquierda, Details derecha, Content abajo (layout actual mejorado).

El preset se guarda en `editor.layout` v2. Migración automática desde v1. Botón "Reset layout" real.

### 3.3 Reglas de alineación

- Todos los paneles comparten el mismo `top` (debajo de tabs) y el mismo `bottom` (encima de status).
- Outliner 280 px, Details 360 px, bottom 240 px. Mínimos: 220 / 320 / 180.
- Viewport mínimo 400×300; si no entra, colapsar Outliner a tabs.
- El Inspector **nunca** hace scroll horizontal: `overflow: visible`, inputs con `width: 100%`, `box-sizing: border-box`.
- Content Browser usa posicionamiento absoluto para sources/grid (evita el bug de flex de RmlUI que apila los tiles al fondo).

### 3.4 Anatomía de panel

```
┌ header 30: [icon] Title ............ [float] [lock] [menu] ┐
├ toolbar opcional 28: [search] [filters] [view]             ┤
├ body: filas / grid / árbol                                 ┤
├ empty state: icono 24 + título 12 + hint 11               ┤
└ footer opcional 22: conteo / ruta / estado                 ┘
```

---

## 4. Sistema de iconos (arregla "muchos negro")

### 4.1 Pipeline

1. **Normalizar a blanco** en `ember_rmlui_shim.cpp::LoadTexture`:
   - Decodificar RGBA con `stbi_load`.
   - Detectar monocromo (`max(r,g,b) - min(r,g,b) <= 8`).
   - Si es monocromo, poner RGB = 255 conservando alpha.
   - Downscale box-filter a 32×32 (o 16×16 si el destino es compacto).
   - Premultiplicar alpha.
   - Cachear por path resuelto: un solo texture handle por icono.
2. **Tintar con `image-color`** en RCSS:
   ```css
   .ico, .ico-sm, .title-ico, .tile-ico, .lvl { image-color: #c7d0dc; }
   button:hover .ico, button.active .ico,
   .tree-row.selected .ico-sm, .file-tile.selected .tile-ico { image-color: #ffffff; }
   button:disabled .ico { image-color: #5c6675; }
   .comp-badge.on .ico-sm { image-color: #8ec5ff; }
   ```
3. **Tamaños:** 16 px estándar, 14 px compacto, 20 px tiles, 24 px empty state.
4. **Set:** Tabler Icons (MIT). Los 55 actuales ya son Tabler; completar faltantes.

### 4.2 Faltantes a agregar

`save`, `undo`, `redo`, `settings`, `search`, `x`, `plus`, `minus`, `chevron-*`, `eye`, `eye-off`, `lock`, `unlock`, `grid`, `magnet`, `camera`, `world`, `script`, `file-code`, `box`, `sphere`, `scene`, `prefab`, `console`, `bug`, `player-*`, `layout-*`, `folder-open`, `file`, `trash`, `copy`, `clipboard`, `dots`, `drag`, `focus`, `home`, `link`, `unlink`, `list`, `layers`, `hierarchy`, `panel-console`, `alert-circle`, `info-circle`, `exclamation-circle`, `check`, `circle-dot`, `refresh`, `pointer`, `arrows-move`, `rotate`, `tiles`, `image`, `music`, `cube`, `map`, `terminal`, `wrench`, `palette`.

### 4.3 SVG

- **Runtime:** no soportado (no hay rasterizador). Se mantiene PNG.
- **Build:** si el usuario entrega SVG, `scripts/build-icons.sh` los rasteriza a PNG 32×32 blanco con `rsvg-convert` o `resvg`. El runtime nunca ve SVG.
- **Contrato:** `assets/icons/README.md` actualizado (240×240 actuales, normalización en load, alpha, monocromo).

### 4.4 Verificación

- `scripts/check-icons.sh`: todos los PNG existen, alpha, monocromo, 32×32 (o normalizables), referenciados.
- Smoke run: **0 warnings** `ui icon not found`.
- Montage de control: iconos sobre `#1b1b1b` deben verse claros.

---

## 5. Inspector / Details panel

### 5.1 Estructura

```
┌ [actor icon] Player            [RigidBody2D] [lock] ┐
├ [search properties...]                             ┤
├ [Transform] [Sprite] [Body] [Collider] [Script]    ┤  chips de componente
├ Transform                                      [v] ┤
│ Position      X [ 0.00 ]  Y [-120.00 ]             │
│ Rotation          [ 0.00 ]                         │
│ Scale         X [ 1.00 ]  Y [ 1.00 ]               │
├ Sprite Renderer                                [v] ┤
│ Size          X [ 1.00 ]  Y [ 1.00 ]               │
│ Layer             [ 0 ]    Order [ 0 ]             │
├ Physics                                        [v] ┤
│ ● RigidBody2D                               [on]   │
│ Gravity scale     [ 1.00 ]                         │
│ Linear damping    [ 0.00 ]                         │
│ ...                                                │
│ ● Collider2D                                [on]   │
│ Half size X       [ 0.50 ]                         │
│ ...                                                │
├ Script Outline                                 [v] ┤
│ function update(dt)                         L12    │
└────────────────────────────────────────────────────┘
```

### 5.2 Especificación de fila

- Alto 24 px; hover `#242424`; fila alterna **no** (Unreal no usa zebra; usar separadores sutiles).
- Etiqueta: 44% del ancho, 11 px, `text-dim`, ellipsis si no entra.
- Editor: 56%, alineado a la derecha, input `width: 100%`, alto 20 px.
- Vector: etiqueta + `X` rojo + input + `Y` verde + input; inputs de 72 px, números a la derecha.
- Bool: checkbox 14×14 con check PNG; label a la izquierda.
- Enum: `<select>` o botón que cicla; label del valor actual.
- Asset: botón object-picker con icono + nombre; abre Content Browser modal.
- Color: swatch 18×18 + hex.
- Modificado: punto accent 4 px a la izquierda + flecha de reset al hover.
- Tooltip: nombre + descripción + default.

### 5.3 Secciones

- Header 28 px, fondo `#232323`, borde inferior `#333`, chevron 12 px, icono 14 px, título 10 px MAYÚSCULAS.
- Sin fondos de color; el color va solo en el icono/punto del componente.
- Orden determinista desde el registry: Transform → Sprite Renderer → RigidBody2D → Collider2D → Script → futuros componentes.
- Colapsables; el buscador expande automáticamente las secciones con coincidencias.
- Botón "+ Add Component" al final, con menú searchable desde el registry.

### 5.4 Estados

- **Sin selección:** icono 24 px + "Select an Actor in the Viewport or Outliner" + hint de atajos. Nada de panel vacío negro.
- **Multi-selección:** "3 actors selected"; propiedades comunes; valores mixtos `—`; aplicar a todos.
- **Búsqueda sin resultados:** "No properties match 'x'" + botón clear.
- **Componente ausente:** no se muestra la sección; el chip está apagado.

### 5.5 Correcciones concretas al código actual

- `editor.rml`: `.inspector` width 316 → 360; `.prop-row` height 17 → 24; `.prop-name` 50% → 44%; inputs `width: 100%`; padding derecho 8 px.
- `.component-strip`: `flex-wrap: wrap` o scroll horizontal; badges 9 px; ocultar labels si el panel < 340 px.
- `.section.transform/.sprite/.physics/.script`: quitar fondos de color; dejar borde izquierdo accent solo en la sección activa.
- `ui_driver.zig::syncInspectorRows`: reemplazar el array hardcodeado por el registry (Fase 4); mientras tanto, corregir índices y orden.
- `ui_driver.zig::syncInspector`: separar "leer valores" de "escribir valores" para no re-aplicar cada frame; dirty flag por entidad.
- Botones `+ Body` / `+ Collider`: un solo signo, icono 12 px, gap 4 px.

---

## 6. Arquitectura data-driven ("que la UI se actualice sola")

### 6.1 Registro de componentes

Nuevo `src/engine/ecs/component_meta.zig`:

```zig
pub const PropKind = enum { f32, i32, u32, bool, enum_u8, vec2, color, asset };

pub const PropDesc = struct {
    key: []const u8,
    label: []const u8,
    kind: PropKind,
    group: []const u8 = "",      // "position", "scale", "size"...
    axis: enum { none, x, y, z } = .none,
    default: f32 = 0,
    min: f32 = 0,
    max: f32 = 0,
    step: f32 = 0.1,
    enum_labels: []const []const u8 = &.{},
    tooltip: []const u8 = "",
    get: *const fn (*const Editor, ecs.Entity, *f32) bool,
    set: *const fn (*Editor, ecs.Entity, f32) void,
};

pub const CompDesc = struct {
    name: []const u8,
    icon: []const u8,
    category: []const u8,
    present: *const fn (*const Editor, ecs.Entity) bool,
    props: []const PropDesc,
    add: ?*const fn (*Editor, ecs.Entity) void = null,
    remove: ?*const fn (*Editor, ecs.Entity) void = null,
};

pub const registry = [_]CompDesc{ transform, sprite, rigidbody, collider, script, camera, audio, ... };
```

- El Inspector itera `registry`, filtra por `present`, agrupa por `group` y renderiza.
- Componente nuevo = **una entrada** en el registry; no se toca el RML.
- Test: todo componente ECS tiene meta o está explícitamente marcado `hidden`.

### 6.2 DOM dinámico en el shim

Agregar al ABI (`ember_rmlui_shim.h`):

```c
EmberUiElementId ember_rmlui_create(EmberUiContext*, EmberUiDocId, const char* tag, const char* id);
int ember_rmlui_append(EmberUiContext*, EmberUiDocId, EmberUiElementId parent, EmberUiElementId child);
int ember_rmlui_remove(EmberUiContext*, EmberUiDocId, EmberUiElementId child);
int ember_rmlui_set_attr(EmberUiContext*, EmberUiElementId, const char* name, const char* value);
```

- Implementación con `Document::CreateElement`, `AppendChild`, `RemoveFromParent`, `SetAttribute`.
- Habilita: filas de inspector dinámicas, menú Add Component, context menus, tabs, toasts.
- Mientras llega: pool fijo de 64 filas en RML + `setVisible`, para no bloquear la Fase 3.

### 6.3 Registro de comandos

Nuevo `src/tools/editor/ui/command_registry.zig`:

```zig
pub const Command = struct {
    id: []const u8,
    label: []const u8,
    shortcut: []const u8 = "",
    icon: []const u8 = "",
    menu: []const u8,          // File, Edit, Assets...
    order: u16,
    enabled: *const fn (*Editor) bool,
    run: *const fn (*Editor, *UiDriver) void,
};
```

- Menús, toolbar y atajos se generan desde el registry.
- Test: cada comando tiene handler, icono existente y shortcut único.
- Se elimina cualquier placeholder de menú.

### 6.4 Registro de paneles + layouts

Nuevo `src/tools/editor/ui/panel_registry.zig`:

```zig
pub const Panel = struct {
    id: []const u8,
    title: []const u8,
    icon: []const u8,
    area: enum { left, right, bottom, center, floating },
    min_w: u16,
    min_h: u16,
};
```

- Presets Unreal/Unity/Godot/Ember generados desde el registry.
- `editor.layout` v2 con panel rects; migración v1.
- Test: geometría de paneles dentro de la ventana en 1280×800, 1600×900, 960×720.

### 6.5 Tema

- `src/tools/editor/ui/theme.zig` con los tokens de la sección 2.
- Genera `theme.rcss` en build (`zig build ui-theme`) o se mantiene el bloque de tokens al inicio de `editor.rml`.
- Test: no hay hex crudo fuera del bloque de tokens.

---

## 7. Paneles

### 7.1 Outliner

- Header: search, filtros (All / Static / Dynamic), columnas (Name, Type, Visibility), sort.
- Fila 24 px, indent guides 1 px, chevron 12 px, icono de tipo 14 px, eye toggle 14 px, lock.
- Multi-select, rename F2, delete, context menu (Focus, Rename, Duplicate, Delete, Copy path).
- Empty state: "No actors in this scene" + botón "Create Actor".
- Fix: nombres truncados; eye actual es un punto CSS de 8 px → icono real.

### 7.2 Content Browser

- Toolbar: back/forward, breadcrumb `Content / Scripts`, search, filtros por tipo, view toggle tiles/list, add, import, save.
- Sources 200 px: Favorites, Content, Plugins; selección accent.
- Grid: tiles 96×96, icono 24 px, nombre 11 px (2 líneas max), tipo por color de icono, hover, selección, double-click abre.
- Details strip 22 px: path, tipo, tamaño.
- Empty state: "This folder is empty" + "Import assets".
- Fix: quitar el bloque negro; sources y grid en columnas absolutas; sin `flex-wrap` que apile al fondo.

### 7.3 Console / Output Log

- Toolbar: clear, filtros Info/Warning/Error, search, collapse, timestamps, source.
- Fila: icono de severidad 12 px, timestamp 10 px `text-faint`, mensaje 11 px, source 10 px.
- Click en error → abre script en la línea.
- Contadores por severidad; auto-scroll toggle; empty state.

### 7.4 Debug

- Toolbar: Play/Pause, Step, Stop, Restart, Toggle Breakpoint.
- Columnas: Call Stack, Watches, Breakpoints, Variables.
- Watch input + expresión Lua; valores monoespaciados; filas 22 px.
- Empty state: "No debug session" + "Press Play to start".

### 7.5 Code editor

- Gutter: line numbers + breakpoints (click), current line highlight, error marker.
- Preview coloreado (Lua) + modo edición textarea con JetBrains Mono 12 px.
- Find/replace Ctrl+F, goto Ctrl+G (ya existe), match count, next/prev.
- Ctrl+S guarda, dirty dot en el tab, Esc cancela, Tab inserta 2 espacios, auto-indent.
- Diagnostics strip clickeable: `file:line: message` → goto line.
- Outline de funciones con línea; click para saltar.
- Footer: `Lua | N lines | N errors | path`.

### 7.6 Viewport

- Fondo `#202020`; grilla menor 16 px `#2a2a2a`, mayor 80 px `#3a3a3a`, ejes X/Y.
- Toolbar overlay arriba-izquierda: Select/Move/Rotate/Scale, Grid, Snap, Local/World.
- Arriba-derecha: Perspective, Lit/Shaded/Wireframe, Show, Performance.
- Breadcrumb arriba-izquierda; stats abajo-izquierda (FPS, ms, draw calls, actors, selected).
- Axis gizmo arriba-derecha con X/Y/Z y labels; click para orientar (fase posterior).
- Selección: outline 1 px + corner brackets + bounds; hover highlight.
- Gizmo: líneas + puntas de flecha (no solo puntos), center square, plane handles, rotate ring con ticks, scale boxes; colores consistentes; 1x/2x.
- Cámara: pan/zoom, frame selected (F), focus, snap indicator.
- Sin negro puro; si RmlUI no soporta gradiente, usar capas translúcidas y grilla.

---

## 8. Interacción y calidad

- Hover/active/focus/disabled en **todos** los controles.
- Tooltips: nombre + shortcut + descripción (RmlUI `tooltip` o panel propio).
- Context menus: Outliner, Content Browser, tabs, viewport.
- Atajos: Q/W/E/R tools, F frame, G grid, S snap, Ctrl+S save, Ctrl+Z/Y undo/redo, Ctrl+F find, Ctrl+G goto, F2 rename, Delete, Space play, F5 play/stop.
- Drag & drop: tabs de dock, assets al viewport, reparent en Outliner (fase posterior).
- Splitters: 6 px hit area, cursor `col-resize`/`row-resize`, double-click reset.
- Persistencia: layout, workspace activo, anchos de columna, filtros.
- Toasts/notificaciones en status bar (guardado, error, acción).
- Contraste de texto ≥ 4.5:1; focus ring visible; navegación por teclado.
- Transiciones 80–120 ms en hover/selección; sin animar layout.

---

## 9. Mapa de archivos

| Archivo | Cambio |
|---|---|
| `src/engine/rmlui/ember_rmlui_shim.cpp` | Normalizar iconos a blanco, downscale 32×32, cache por path, DOM dinámico |
| `src/engine/rmlui/ember_rmlui_shim.h` | Nuevas funciones create/append/remove/set_attr |
| `src/tools/editor/rmlui_ui.zig` | Helpers DOM, style/class, box geometry |
| `src/tools/editor/ui/editor.rml` | Tokens, layout, inspector, paneles, iconos, estados |
| `src/tools/editor/ui_driver.zig` | Inspector desde registry, alineación, dirty flags, icon classes |
| `src/tools/editor/main.zig` | Layout presets, flags de captura, shortcuts, clear color |
| `src/engine/ecs/component_meta.zig` | **Nuevo**: registry de componentes/propiedades |
| `src/tools/editor/ui/theme.zig` | **Nuevo**: tokens y generación de RCSS |
| `src/tools/editor/ui/command_registry.zig` | **Nuevo**: comandos, menús, toolbar, atajos |
| `src/tools/editor/ui/panel_registry.zig` | **Nuevo**: paneles y presets de layout |
| `src/engine/script/debug.zig` | Diagnósticos con línea, find/goto |
| `assets/icons/` | PNG normalizados + faltantes |
| `scripts/check-icons.sh` | **Nuevo**: auditoría de iconos |
| `scripts/build-icons.sh` | **Nuevo**: SVG → PNG 32×32 blanco (opcional) |
| `scripts/ui-audit.sh` | **Nuevo**: contraste, geometría, iconos, capturas |
| `scripts/ui-signoff.sh` | Existe; usar con las 7 referencias |
| `docs/UI-DESIGN.md` | **Nuevo**: sistema de diseño y reglas |
| `docs/RMLUI-PLAN.md` | Registro de progreso |

---

## 10. Fases de implementación

| Fase | Alcance | Entregable | Verificación |
|---|---|---|---|
| **F0. Iconos** | Normalizar blanco, downscale, cache, `image-color`, tamaños | Toolbar/árbol/tabs legibles; montage antes/después | 0 warnings, iconos claros, build/test |
| **F1. Tokens + base** | Paleta, tipografía, spacing, bordes, estados, quitar colores saturados | Chrome neutro Unreal | Captura scene + inspector, RCSS sin errores |
| **F2. Layout + alineación** | Outliner 280, Details 360, bottom 240, status 22, splitters, presets | Nada recortado; todo alineado | Geometría 1280/1600/960; capturas |
| **F3. Details panel** | Filas 24 px, vectores, bool, enum, secciones, search, empty/multi | Inspector ordenado y usable | Probe + captura zoom |
| **F4. Registry + DOM** | `component_meta`, DOM dinámico, inspector generado | Componente nuevo aparece solo | Test registry + probe ampliado |
| **F5. Paneles** | Content Browser, Outliner, Console, Debug | Paneles completos con empty states | Capturas por workspace |
| **F6. Code editor** | Gutter, current line, errores, find, dirty, Ctrl+S | Editor de código de calidad | Test editar/guardar/error/goto |
| **F7. Viewport/gizmo** | Grilla, toolbar overlay, stats, axis gizmo, selección, gizmo | Scene View Unreal | Capturas move/rotate/scale |
| **F8. Iconos + polish** | Faltantes, tooltips, context menus, transiciones, DPI | Consistencia total | check-icons + 0 warnings |
| **F9. Verificación** | ui-audit, suite de capturas, docs, cache | Sign-off | build/test/stubs/rmlui/probe/audit |

**Ritmo sugerido:** F0–F2 en la primera sesión; F3–F4 en la segunda; F5–F6 en la tercera; F7–F9 en la cuarta. Cada fase termina con captura before/after y checks verdes. Limpiar caché (`rm -rf .zig-cache && bash scripts/warm-cache.sh`) al cerrar cada fase, no en cada iteración.

---

## 11. Verificación y criterios de aceptación

### 11.1 Comandos

```bash
zig build
zig build test
zig build stubs
zig build test-rmlui-ui
./zig-out/bin/ember-editor --frames 8 --ui-probe-all
```

- Todos en `0`.
- Probe: `MUTATED=N`, `NO-CHANGE=0` (crece con los controles nuevos; mínimo 100 al final).
- 0 warnings `ui icon not found`.
- 0 errores RCSS.

### 11.2 `scripts/ui-audit.sh`

- Iconos: luminancia media > 0.2 tras normalizar; todos referenciados.
- Geometría: ninguna fila del inspector fuera del panel; `view.box()` de cada row dentro de `panel_inspector`.
- Contraste: texto principal ≥ 4.5:1; secundario ≥ 3:1.
- Layout: paneles dentro de la ventana en 1280×800, 1600×900, 960×720.
- Empty states: cada panel tiene uno.
- Acciones: cada control muta estado o muestra aviso.

### 11.3 Suite de capturas

`scene`, `inspector-selected`, `inspector-empty`, `inspector-search`, `inspector-collapse`, `hierarchy`, `project`, `console`, `debug`, `script-view`, `script-edit`, `script-error`, `script-goto`, `game`, `menu-open`, `detached`, `move-gizmo`, `rotate-gizmo`, `scale-gizmo`.

- Montage before/after por fase.
- Comparación lado a lado contra referencias UE5/Unity.
- `scripts/ui-signoff.sh /tmp/opencode/references /tmp/opencode` cuando estén las 7 referencias.

### 11.4 Referencias visuales

- [Unreal Editor Interface](https://dev.epicgames.com/documentation/en-us/unreal-engine/unreal-editor-interface) — layout, menu, toolbar, Outliner, Details, Content Drawer.
- [Unreal Viewport Toolbar](https://dev.epicgames.com/documentation/en-us/unreal-engine/viewport-toolbar) — tools, snapping, view modes.
- [Unreal Details Panel](https://dev.epicgames.com/documentation/en-us/unreal-engine/unreal-editor-interface#detailspanel) — categorías, componentes, selección.
- [Unity Editor interface](https://docs.unity3d.com/en-us/engine/6000.0/manual/unity-editor) — Hierarchy/Inspector/Project/Console.
- [Tabler Icons](https://tabler.io/icons) — set MIT de iconos monocromos.
- RmlUI: `image-color` (`StyleSheetSpecification.cpp:350`), flexbox, `box-shadow`, `transition`.

> Las capturas oficiales de Epic están protegidas por Cloudflare para descarga directa; se pueden abrir en el navegador. Las 7 imágenes del objetivo original siguen sin estar en `/tmp/opencode/references`; el pipeline de sign-off está listo.

---

## 12. Riesgos y límites de RmlUI

| Riesgo | Mitigación |
|---|---|
| `overflow: auto` rompe el scissor | Usar `overflow: visible` + contenido comprimido, o scroll por páginas |
| Sin variables CSS | Tokens en `theme.zig` → RCSS generado, o bloque único con test |
| `border-radius: 50%` no soportado | Usar px (4/6/8) |
| Sin SVG runtime | Pre-rasterizar a PNG en build |
| Flex apila tiles al fondo | Posicionamiento absoluto para Content Browser |
| Textarea sin syntax highlight | Preview coloreado + modo edición; no reemplazar el textarea |
| 240×240 icons | Downscale a 32×32 en load; cache |
| Muchos `setText` por frame | Dirty flags por panel/entidad; no reconstruir markup si no cambió |

---

## 13. Primeras 3 sesiones (concreto)

### Sesión 1 — "que se vea"

1. `LoadTexture`: normalizar blanco, downscale 32×32, cache.
2. `image-color` en `.ico`, `.ico-sm`, `.title-ico`, `.tile-ico`, `.lvl`, estados hover/selected/disabled.
3. Captura `icons-fixed.png` + montage; 0 warnings.
4. Inspector: width 360, filas 24 px, `prop-name` 44%, inputs 100%, padding derecho.
5. Quitar fondos de color de secciones; headers neutros.
6. Captura `inspector-fixed.png` + zoom.

### Sesión 2 — "que esté ordenado"

1. Tokens de la sección 2 en `editor.rml` (o `theme.zig`).
2. Menu bar 30, toolbar 40, tabs 32, status 22.
3. Outliner 280, Details 360, bottom 240; splitters 6 px.
4. Content Browser: sources 200 + grid absoluto + empty state.
5. Viewport: fondo `#202020`, grilla, breadcrumb, stats, axis gizmo arriba-derecha.
6. Capturas de todos los workspaces.

### Sesión 3 — "que se actualice solo"

1. `component_meta.zig` con Transform/Sprite/RigidBody/Collider/Script.
2. `syncInspector` desde registry (pool fijo de 64 filas primero).
3. `command_registry.zig` para menús/toolbar/atajos.
4. `panel_registry.zig` + presets Unreal/Unity/Godot/Ember.
5. Test de registry completo + probe ampliado.
6. DOM dinámico en el shim (create/append/remove) y migrar el inspector.

---

## 14. Definición de "terminado"

- El editor se ve **neutro, denso y alineado** como Unreal, sin negros ilegibles ni colores de juguete.
- Todos los iconos se ven y se tintan por estado.
- El Inspector no recorta nada, usa filas de 24 px y se genera desde el registry.
- Un componente nuevo del ECS aparece en el Inspector **sin tocar RML**.
- Un comando nuevo aparece en menú/toolbar/atajos **sin tocar RML**.
- Todos los paneles tienen header, body, empty state y estados de hover/selección.
- `zig build`, `test`, `stubs`, `test-rmlui-ui` en 0; probe completo; 0 warnings de iconos.
- Capturas before/after de cada workspace y comparación con UE5/Unity.
- `docs/UI-DESIGN.md` y `docs/RMLUI-PLAN.md` actualizados.
- Caché limpia y recalentada al cierre.
