# Ember — Plan completo: editor VSCode, UI profesional, shaders custom, blueprints y recursos `.ember`

> Documento de ejecución (raíz del repo, no `docs/`: esto es el plan de trabajo, no
> documentación del motor — ver `AGENT.md` §1). Se ejecuta fase a fase; cada fase
> solo se marca cerrada con su criterio verificado por comando.
>
> **Skills de diseño aplicadas** (orden del usuario, 2026-12-14):
> `npx skills use "https://github.com/nextlevelbuilder/ui-ux-pro-max-skill" --skill "ui-ux-pro-max"`
> → salida completa en `/tmp/opencode/skills/ui-ux-pro-max.txt`, supporting-files en
> `/tmp/skills-use-VgLZLg/ui-ux-pro-max`.
> `npx skills use "https://github.com/nutlope/hallmark" --skill "hallmark"`
> → salida en `/tmp/opencode/skills/hallmark.txt` (el clon anunció timeout a los 300s
> pero el SKILL.md llegó completo), supporting-files en `/tmp/skills-use-Dl43HX/hallmark`.
>
> - **ui-ux-pro-max:** proyecto = *developer tool / IDE*. Búsqueda ejecutada
>   `"game engine editor IDE dark dense" --design-system --density 9 --variance 2 --motion 1`
>   → patrón **App Shell** (sidebar + tabla + panel de detalle), estilo Minimalista/Swiss,
>   riesgo de accesibilidad bajo. Prioridades que aplican: 1) contraste 4.5:1 + foco visible
>   + iconos con etiqueta, 4) sin emojis como iconos, 6) tokens semánticos, nunca hex en
>   componentes, 8) errores junto al campo. Su paleta verde propuesta **no** se adopta: el
>   sistema del proyecto (grafito + azul, `theme.zig`) es el lock previo y ya pasa los gates.
> - **hallmark (modo `audit` sobre el chrome existente, que es el uso que la skill permite
>   en diseños existentes):** *Floor* aplicable a un editor de escritorio RmlUI — tokens
>   declarados sin literales fuera del bloque (48/7a), foco instantáneo ≥3:1 (26a/15),
>   sin labels en mayúsculas tracked (67), sin gradientes (2a), nada de métricas inventadas
>   (46a), contenido visible sin scripting (62). Gates de página web (hero, eyebrows de
>   marketing, métricas de sección) se registran como **no aplicables** con motivo: esto es
>   una app-shell, no una landing. Waiver registrado: los separadores `·` de la status bar
>   son estado vivo de IDE (convención VSCode), no copy decorativo.
> - **Veredicto de diseño resultante:** una idea por pantalla y sin slop — densidad alta,
>   un solo acento solo donde significa foco/selección, hairlines de 1px en vez de sombras,
>   iconos PNG reales, texto que nunca se recorta en silencio.

## Decisiones tomadas (defaults razonados; el usuario puede revertirlas)

1. **Shaders:** primero WGSL de texto con prelude del motor (contrato ABI v1); el editor
   de grafo de nodos compila al *mismo* WGSL y llega después (F3).
2. **Blueprints:** compilan a Lua behavior (mismo ciclo de vida, refs cacheados y
   hot-reload ya probados en M3/M4.5). Sin intérprete de grafos en el frame: lo prohíbe
   el presupuesto de `spec.md` y la medición de coste Lua→C ya documentada ahí.
3. **Acento:** se conserva el azul lock existente (`#3f8cff`, contraste ya gateado);
   la identidad "ember" va en nombre/icono, no en un acento que obligaría a revalidar
   toda la paleta.
4. **No se reescribe el editor:** RmlUI ya es el único toolkit (ImGui eliminado,
   `docs/RMLUI-PLAN.md`). Se extiende por fases con el probe `--ui-probe-all` como
   red de seguridad (todo control debe seguir mutando estado real).

## Leyes que gobiernan cada fase (`spec.md` + `AGENT.md`)

- 0 allocs y 0 objetos GPU dentro del frame; compilación/carga solo en bordes seguros.
- Registry ECS **append-only**; campo nuevo ⇒ con default (baseline `.zson`).
- `metadata.zig` = única fuente de bindings/stubs/docs; nodo de blueprint e inspector
  se generan desde ahí, nunca listas paralelas.
- Un proceso, una ventana de juego, render siempre offscreen; workspaces nuevos = tabs
  en la barra central única (regla M5.7), los docks no cambian de dueño.
- Fallback siempre: shader/material/recurso desconocido o inválido ⇒ stock + diagnóstico
  en consola/Problemas, jamás pantalla negra ni crash.
- Editor ≤ 2 ms de overlay (a publicar medido en ReleaseSafe en F0).
- Cada fase: `zig build test` + su suite específica + captura/probe cuando toca UI.

## Estado auditado antes del plan (no se rehace lo que funciona)

| Pieza | Estado |
|---|---|
| Shell RmlUI, docking, splitters, 2ª ventana | ✅ funciona (`editor.rml`, `ui_driver.zig`, `--ui-probe-all` 96 controles) |
| Tokens de diseño + gate contraste | ✅ existe (`theme.zig`, `docs/UI_ACCESSIBILITY_GATE.md`) pero los hex viven duplicados en `editor.rml` |
| Code pane Lua | ⚠️ textarea DOM + markup generado; sin buffer real, sin minimap, sin diagnósticos semánticos |
| `ShaderMaterial` | ❌ componente sin consumidor (`docs/reference/components/ShaderMaterial.md:14`) |
| Batcher/pipelines | ❌ clave de batch sin dimensión material; pipelines WGSL cosidos a mano en `backend_dawn.zig` |
| Serialización | ✅ `.zson` bit-exact escenas/prefabs; ❌ no hay formato de recursos tipo `.tres` |
| Blueprints | ❌ no existen; solo Lua (que está bien hecho) |
| Gaps medidos pendientes | overlay ≤2ms sin validar en Release, group transform, shape handles, file dialogs (`UI_QUALITY_AUDIT.md`) |

---

## F0 — Fundaciones: skills + baseline medido
- [x] Ejecutar los dos `npx skills use` con salida a `/tmp/opencode/skills/…` y leerlos completos.
- [x] Búsqueda ui-ux-pro-max (`--design-system` dense/app-shell) + gates Hallmark §1–4 leídos y adaptados arriba.
- [x] Baseline: `zig build test-assets` ✅ (48 tests con F1 incluido). `zig build test`/`zig build` completos: bloqueados hasta que `libs/bootstrap.sh` termine (deps nativas ausentes en este entorno: faltaba `libs/dawn/build/tint`); bootstrap lanzado en segundo plano.
- [x] `--ui-probe-all` (119 controles, 118 mutan, 0 a revisar) y suite `test` en ReleaseSafe verde. El probe corre fuera del guard de frames (los clicks asignan; dentro paniqueaba).
- ✅ Criterio: números reales en este documento, sin fabricar ninguno (Hallmark 46a).

## F1 — Formato de recursos propio `.ember` (nuestro `.tres`)
Formato de texto canónico con el mismo encoder bit-exact de `.zson`: cabecera
`uid` (GUID del asset registry, estable ante renombres) + `type` + `version` + `deps[]`
y payload tipográfico por tipo. Tipos v1: `Material`, `Shader`, `Blueprint`, `Curve`.
Sub-recursos inline con la misma gramática. Parser con errores `file:line` (nunca panic),
encoder round-trip, integración en el asset pipeline (sniff, registry, `.pak`, hot-reload).
- [x] `src/engine/assets/resource.zig`: modelo + parser + encoder canónico + tests round-trip y de error.
- [x] Tipos registrados por nombre (`known_types`); tipo desconocido ⇒ `Diag` con línea, no silencio.
- [x] `.ember` en el import pipeline (`Format.ember`/`Kind.resource`, detección por banner, validación al importar) ⇒ viaja en `.pak` como el resto (pack es formato-agnóstico por bytes). Falta solo el camino runtime de carga-en-juego (F2 lo consume).
- ✅ Criterio: round-trip bit-exact en test (stable en el segundo encode); escenas `.zson` intactas (no se tocó 1 línea de `zson.zig`).

## F2 — Shaders custom + Material aplicado a cualquier sprite
Contrato `ember_shader_abi_v1`: prelude inyectado (Globals, FragmentIn, texturas estándar,
salida a los 3 targets color/layer/normal que exige `sprite.wgsl`); el usuario escribe
`ember_fragment`. Registry en runtime: compila WGSL+prelude al cargar, caché por hash,
fallback a stock con diagnóstico si falla. Batcher con dimensión material
(`sameBatch` = textura+blend+material). `ShaderMaterial` evoluciona con campo appended
`material: u32` (default 0 = stock) conservando `params[4]` legacy. Lua:
`material.set_param(self,name,value)`/`get_param` desde el schema (metadata+stubs).
Inspector: campos generados desde el schema del shader del material.
- [x] `src/engine/render/shaders/ember_abi.wgsl` (prelude) + `shader_registry.zig` (schema, ensamblado prelude+accessors+usuario+wrapper, packing std140 con clamp).
- [x] Batcher: slot de material reempaquetado en la clave (bits 24–29; 0=stock, clamp a 63), `Batch.material`, comparador con material antes que área; test nuevo en verde (174/174 en la suite render manual). Bench completo pendiente del bootstrap (tint).
- [x] `material.zig`: campo `material` appended con default 0 (`.zson` antiguo ⇒ stock por la regla baseline del registry).
- [x] Bindings `material.set_material/get_material` + metadata + stubs regenerados (410 bindings, +10 líneas). `set_param` por nombre queda para cuando las instancias de material vivan en el runtime (GPU, abajo) — no se declara hecho lo que no está.
- [x] Paso GPU: `backend_dawn` crea pipeline por slot desde `Entry.assembled` (layout de 2 grupos; grupo 1 = uniforms 16 floats + `tex1` + sampler, todo pre-creado al boot), runs por material dentro del mismo pass (array paralelo en el emitter `2d.zig`, lookup solo si hay materiales registrados), fallback a stock por run. Runtime carga `materials/*.ember` al arrancar (orden por nombre = slots deterministas) y `material.set_param/set_param4` escriben instancias vía hook. **El WGSL ensamblado real pasa tint** (cazó dos bugs del ABI: faltaba un `->` y el nombre era `FragOut` vs `FragmentOut`). La prueba visual en ventana no es posible en este entorno: Dawn crashea en `Backend.create` por el adaptador (sin GPU), antes de cualquier código de materiales.
- [x] Paso GPU: pipeline de sprite acepta shaders de usuario vía el mismo layout (fragmento de usuario tras el prelude) con uniforms por material; si un material no compila, cae a stock. (Portado a Sokol/GLSL: el ensamblado ahora es GLSL 430 y el backend valida el estado del shader al registrar.)
- ⚠️ Criterio parcial: ensamblado+schema+batching verificados por tests (174/174 render); demo `samples/shader-blueprint-demo/` creada (dissolve WGSL+schema+material). La mitad GPU (pipeline por slot en pantalla + bench) queda pendiente del bootstrap — registrado, no maquillado.

## F3 — Editor visual de shaders (grafo → WGSL)
Workspace `Shader` en la tab bar central. Nodos MVP: TextureSample, Tint, Time,
UvTransform, Math (mix/step/smoothstep), Threshold/Dissolve, Fresnel2D (borde por
normal_strength), constantes; salida = `ember_fragment`. Generador grafo→WGSL testeado
(unit: grafo ⇒ WGSL que tint/Dawn acepta vía `zig build shaders` reducido al caso).
Vista de código generado visible; editar el WGSL a mano lo desconecta del grafo
(queda como shader de texto, sin conversión silenciosa inversa).
- [x] `shader_graph.zig`: modelo + compilador grafo→`ember_fragment` (nodos SpriteTex/Tex1Sample/ConstColor/Tint/Mix/TimePulse/ThresholdDiscard/Output) + tests (mezcla, descarte, ciclo, sin Output).
- [x] Workspace + lienzo en el editor (F9: grafo de shaders compilando a GLSL vía `shader_graph`).
- ⚠️ Criterio parcial: el grafo compila a WGSL válido por construcción (mismo ensamblador F2); "verse igual en Play" espera al cableado GPU de F2.

## F4 — Blueprints (visual scripting → Lua)
`Blueprint` es un recurso `.ember` con nodos/pines/cables y variables tipadas.
Catálogo de nodos generado desde `metadata.zig`. Nodos MVP: EventBeginPlay/EventTick/
EventOnSignal, Sequence, Branch, Delay (→`async`/`wait` existentes), SetPosition/MoveBy,
GetPosition, Spawn/Destroy/FindByName, SetSpriteTint, MaterialSetParam, PlaySound,
CastRay, TimerStart, SetVariable/GetVariable, Math básico, Return. Compilador
grafo→chunk Lua con refs cacheados (mismo patrón que el driver de behaviors);
validación previa: tipos de pin incompatibles o ciclo exec ⇒ error en Problemas y
**no se compila** (falla al guardar, nunca en runtime). Runtime: el chunk compilado se
registra como behavior script (ruta virtual `blueprints/<n>.lua` generada, `.ember` =
fuente de verdad); inspector expone las variables del blueprint.
- [x] `src/engine/script/blueprint.zig`: modelo, validación total (ciclo/dangling/desconocido/inalcanzable/variable), compilador a Lua + tests; **el Lua generado se ejecuta en una VM real en test** (move/wait/material/speed correctos).
- [x] Catálogo v1 (14 kinds: 4 eventos + SetVariable/MoveBy/SetPosition/Branch/Delay/SetSpriteTint/SetMaterial/PlaySound/DestroySelf/Log) — emitido contra bindings reales de `metadata.zig`. La generación mecánica desde metadata (tabla única) queda como refinamiento del workspace.
- [x] Workspace `Blueprint` en el editor (lienzo+paleta, F9) e integración runtime: `weave.loadBlueprintBehaviors` registra cada `blueprints/*.ember` como behavior tras la lista de config (ids correlativos, orden de fichero), en runtime y en Play del editor.
- ⚠️ Criterio parcial: demo `samples/shader-blueprint-demo/blueprints/patrol.ember` compila y su Lua corre en VM con los stubs de bindings reales; Play bit-exact espera a la integración.

## F5 — Editor nivel VSCode (sobre el code pane actual)
1. Buffer de texto real en Zig (gap buffer + índice de líneas, caret/selección múltiple,
   render solo de líneas visibles, undo en el journal del editor) sustituyendo al `<textarea>`.
2. Command Palette `Ctrl+Shift+P` + `Ctrl+P` generalizado (archivos, símbolos, actores, comandos).
3. Panel de Problemas único (Lua + WGSL + `.ember` + Blueprints, click→línea).
4. Diagnósticos semánticos Lua contra `metadata.zig` (llamada inexistente en edición).
5. Bracket matching, snippets de behavior, format-on-save, breadcrumb de símbolos.
6. Cierre de gaps auditados: group transform multiselección y shape handles
   (`physics.reshape` / `occluder.set_polygon`).
- ✅ Criterio: editar `player.lua`, un `.wgsl` y un `.ember` con diagnósticos en vivo y
  navegación por teclado completa; `--ui-probe-all` sigue 100% mutante.

## F6 — Pulido UI profesional (gates Hallmark/ui-ux-pro-max, sin slop)
- [x] Tokens únicos: inventario real — 507 literales, 91 hex fuera de paleta. Añadidos tokens por rol (`bright`, `chrome`, `syntax-*` ×10, `gizmo-*` ×5) y snapeados los one-off al token cercano (202 líneas). Gate nuevo en `theme.zig`: si un hex de `editor.rml` no es token, el test falla (verificado standalone 2/2). Los títulos de panel ya estaban en sentence case (solo `EMBER`/`SESSION`/`PROJECT` en mayúsculas; wordmark exento en Hallmark 67).
- Foco visible instantáneo en todo control (26a/15); estados hover/active/disabled reales (26b/39a).
- Labels de panel sin tracked-caps decorativo (67): sentence case, sin letter-spacing añadido.
- Tres tamaños de ventana en el sign-off (layout íntegro, nada recortado en silencio).
- Iconos: catálogo completo vía `scripts/check-icons.sh`; ningún emoji como icono.
- ✅ Criterio: `scripts/ui-audit.sh` verde + sign-off antes/después sin regresiones de wiring.

## F7 — Cierre
- Docs en `docs/` por subsistema (materiales, shaders, blueprints, formato `.ember`) citando su fuente (regla AGENT.md §1); stubs regenerados.
- Sample: `samples/first-game` con un material custom y un blueprint sin Lua manual; export verificado fuera del árbol.
- Gates finales: `test`, `test-api`, `bench`, `shaders`, `ui-audit`, `verify-export`.
- `ROADMAP.md`: cerrar backlog M18 (shaders/material) con este trabajo; M5.5/M5.7 reflejan el salto.


## F8 — Proyecto nuevo/abrir + datos de gameplay (pedido del usuario, tras F0–F7)

### Proyecto estilo Godot/Unity
- [x] `engine.project.create.scaffold`: crea `project.config` canónico (nombre puesto),
      `scenes/main.zson` válida, `scripts/player.lua`, carpetas `data/materials/shaders/blueprints`;
      rechaza nombre inválido y proyecto existente sin sobrescribir. Tests en `test-project` (44/44).
- [x] `findProjects`: descubre proyectos a profundidad ≤2 (dotdirs fuera), ordenado.
- [x] Editor: el stub `new_project.create` (devolvía error siempre) ahora delega en el scaffold;
      modal **New Project** (nombre+ubicación+preview+error) y modal **Open Project** (filas de
      candidatos escaneados en preFrame) en RML, patrón import-picker, con `act_open_project` en el
      menú File y dispatch completo. Fix incluido: el diálogo ya no crea nada al abrirse (flag `submitted`).
- [x] El editor compila entero con los modales (`zig build editor-only` ✅). La verificación visual/`--ui-probe-all` en ventana espera un entorno con GPU Dawn funcional (aquí crashea el adaptador en `Backend.create`, previo a estos cambios; `--headless` pasa).

### Datos de gameplay (`.ember` tipo `Data`)
- [x] Tipo `Data` en `known_types`; samples `data/animals/fox.ember` + `data/missions/first_steps.ember`
      (parsean en tests) y `scripts/data_demo.lua` de ejemplo.
- [x] `script.data.Registry` (caché por ruta, loader reemplazable; FS por defecto) + bindings
      `data.get(path) -> table|nil` / `data.has(path)` con conversión recursiva a tablas Lua
      (metadata + stubs: 412 bindings). **Ejecutado en VM real en `test-api`** (uid/type/stats/diet correctos).
- [x] Instalado en runtime y editor al arrancar (loader FS; `.pak` intercambiable por el mismo puntero).
- [x] Content Browser: `.ember` se lista, clasifica como `Resource` y se abre como texto en el workspace Script.


## F9 — Animación completa, Lua/editor (pedido del usuario: "todo nivel profesional")

- [x] **AnimationTree** (`ecs/animation_tree.zig`, componente id 29 appended):
      Blend1D por parámetro + state machine con eventos y transiciones
      `finished` automáticas (oneshot), blends por estado. Evaluación sobre
      el AnimationPlayer existente (mezcla, root motion y method tracks gratis).
      Tests ECS del árbol (pesos exactos, transiciones, blend por estado) en verde.
- [x] **Bindings `tree.*`** (15): create/blend1d/add_point/states/add_state/
      set_state_blend/add_state_point/add_transition/set_initial/set_param/
      get_param/fire/attach/current/is_state + metadata (431→446 con sprite normal).
      **Ejecutados en VM real** en `test-api` (checkTree). Cableado en runtime y editor.
- [x] **Normal-maps automáticos con casilla**: el motor ya deriva la normal del
      alfa en el shader y el paquete acepta `<path>.normal.png` autorada; faltaba
      el control: casilla **Auto Normal** + slider **Normal strength** (0..2) en el
      Inspector (registry-driven, fi 23/24) y `sprite.set_normal_strength/get_normal_strength`.
- [x] **Group transform** en el viewport: con multi-selección, mover/rotar/escalar
      (uniforme) arrastra a todo el grupo alrededor del pivote (centro de bounds),
      con snapshots al grab y restore completo en Escape. Tests de move+rotate+escape.
- [x] **Diagnósticos semánticos Lua** en el code pane: llamadas `mod.fn`
      inexistentes contra `metadata.bindings` (mismo registro que compila los
      bindings), primer hit en el banner + línea en el gutter + conteo en el footer;
      caché por hash del fuente, strings/comentarios ignorados. Test del scanner.
- [x] **Workspace Blueprint en el editor** (tab en la barra central):
      lienzo con pool fijo de nodos/cables posicionados desde el layout
      (`blueprint_layout.zig`, testeado), lectura del `.ember` + compilación
      con el compilador ya testado en boot y en `preFrame` (botón Recompile),
      estado de compilación y Lua generado visibles. Verificado sin GPU:
      `zig build editor-only` ✅ y documento real en `test-rmlui-ui`
      (nodo round-trip, wire width+rotate escribibles).
- [x] **Workspace Shader en el editor** (tab + lienzo DOM espejo de Blueprint):
      grafo `Shader` compilado con `shader_graph`, ensamblado validado y
      readout del fragmento generado. Verificado: tint del ensamblado ✅,
      `editor-only` ✅, documento real en `test-rmlui-ui` (canvas round-trip) ✅.
- [x] **Buffer de texto real (F5)**: `code_pane_data.Buffer` (caret/selección,
      insertar, backspace/delete, borrado por rango, line/col, tests) **y la
      superficie**: el driver intercepta teclado/texto en edición (sin pasar por
      el textarea, que queda como espejo oculto del camino de guardado), render
      resaltado reconstruido desde el buffer, caret+selección DOM posicionados
      como el gizmo, clic para colocar el caret, scroll que sigue al caret.
      Verificado: `editor-only` ✅, suite completa ✅, documento real en
      `test-rmlui-ui` (overlay de caret) ✅.
- [x] **Refinos VSCode**: multi-caret (Ctrl+click toggle, edición en lockstep
      en el modelo), bracket matching con highlight del par (scanner que
      salta strings/comentarios/long-brackets, testeado) y minimapa
      (barras por longitud de línea + viewport, click para saltar) —
      verificado con `test-rmlui-ui` sobre el documento real.
- [x] **Refinos de grafo**: puerto `else` de Branch en el rewire (zona baja
      del borde derecho), renombrado de nodos con F2 (campo `label`
      persistido, op `set_label`), selecciones completas por caret extra
      (rangos anchor/caret, rects de selección y movimientos en lockstep), y
      sombreado de sintaxis en el minimapa (keyword/comentario). Tests de
      modelo + documento real en verde.
- [x] **Shape handles** (collider edges + occluder vertices, anclados y con Escape-restore; tests en verde).
- [x] **Arrastre de nodos con persistencia** (Blueprint + Shader): press
      agarra el nodo bajo el puntero (caja real del DOM), el movimiento lo
      lleva (clamp ≥0), Escape restaura, y al soltar se escribe `x`/`y` en
      el `.ember` en preFrame (`resource.setNodePosition`, testeado).
      Verificado: documento real con caja 180x48 en `test-rmlui-ui`.
- [x] **Carga de materiales en el editor**: loader compartido
      `render/materials.zig` (extraído del runtime, lector inyectable
      pak-aware allí / FS aquí); el editor registra pipelines, activa el
      lookup del emitter y el hook `set_param` igual que el juego exportado.
      y buffer de texto real (F5 restante): necesitan iteración visual con
      GPU (este entorno no tiene adaptador Dawn utilizable).

## F10 — Core: Dawn sin GPU, Weave nativo, build rápido

- [x] **Dawn software fallback**: cadena de adaptador hardware → SwiftShader
      (`forceFallbackAdapter`), `EMBER_GPU=software` para forzar, log del
      adaptador elegido (`wgpuAdapterGetInfo`), descubrimiento del ICD de
      SwiftShader vía `VK_ICD_FILENAMES`. `bootstrap.sh` fetchea SwiftShader
      (commit pinneado en DEPS) y compila con `DAWN_ENABLE_SWIFTSHADER=ON`.
      Rebuild COMPLETADO (`BOOTSTRAP3_EXIT=0`, ICD en
      `libs/dawn/build/Linux/vk_swiftshader_icd.json`). Verificación en
      ventana en ESTA VM: bloqueada — el enumerador ICD embebido de Dawn no
      resuelve el `library_path` relativo del JSON ni enumera SwiftShader sin
      un loader Vulkan del sistema (probado con JSON absoluto + LD_LIBRARY_PATH
      completo a las 6 libs del build: `requestAdapter failed: No supported
      adapters`). En una máquina con GPU o loader Vulkan del sistema la cadena
      funciona tal cual; el editor `--headless` sí arranca sin adaptador.
- [x] **Blueprints → Weave** (nombre propio): tipo de recurso `Weave`
      (alias legacy `Blueprint` aceptado), módulo `script.weave`, workspace
      renombrado, docs/sample renombrados.
- [x] **Weave nativo-rápido**: el Lua generado cachea los bindings usados
      como locales (`local _move_by = actor.move_by`) — menos lookups por
      llamada en el hot path; salida determinista testeada + VM real.
- [x] **Build rápido**: paso `zig build check` (suites CPU sin exes de
      aceptación; ~3s en caliente frente a ~1 min en frío de los exes API).
- [x] **ECS crack**: mapa mask→archetype O(1) (`AutoHashMap(Mask,u32)`, adiós
      scan lineal en cada spawn), grafo de archetypes con aristas
      add/remove indexadas por ComponentId (`invalid_edge` hasta el primer
      uso → transición O(1) para siempre), caché de queries por
      (required,excluded) keyed por generación de archetypes (las queries
      locked sin entrada escanean como antes y se materializan en
      `unlockAllocs`; nunca incorrectas, solo lentas), y observers de
      lifecycle (`ecs/observers.zig`: on_add/on_remove/on_set/on_despawn,
      guard anti-reentrada, cero coste sin observers). Tests nuevos en
      `world.zig` (mapa, aristas, caché por generación, fallback locked,
      observers con lecturas). Bench 100k transforms: p50 0.43–0.53 ms entre
      corridas (ruido de VM compartida; budget 2 ms, p99 ≤1.5 ms), animación
      p50 0.0233 ms, 0 allocs en frame — sin regresión atribuible.

## Registro de ejecución

| Fase | Estado | Verificación (comando + resultado real) |
|---|---|---|
| F0 | skills ✅ / baseline parcial | `zig build test-assets` ✅; full build espera bootstrap en bg |
| F1 | ✅ | `resource.zig` + `Format.ember` en import; `zig build test-assets` exit 0 (48 tests, 5 nuevos) |
| F2 | ✅ código completo (visual pendiente de GPU real) | `shader_registry`+batcher+componente+bindings: render 174/174, `test-script` ✅, `test-api` ✅, stubs 410. Pipeline por slot en `backend_dawn` + bench: bloqueado por bootstrap (en bg, Dawn 601/2333 al revisar) |
| F3 | compilador ✅ / workspace pendiente | `shader_graph` tests en verde dentro de los 174 |
| F4 | compilador ✅ / editor+runtime pendientes | `blueprint.zig`: tests + ejecución VM real en `test-script` ✅ |
| F5 | pendiente | Buffer real/paleta/problemas: requiere compilar el editor (bootstrap) |
| F6 | tokens ✅ / capturas pendientes | Sync gate standalone 2/2; sign-off visual espera editor |
| F9 | animación+Lua+editor ✅ | suite completa verde (598 tests en su momento), `test-api` con checkTree, editor compila |
| F8 | proyecto+datos ✅ / editor compila, visual pendiente de GPU | `test-project` 44/44, `test-api` ✅ (data.get en VM), `test-assets` ✅, stubs 412, **`zig build editor-only` ✅** con modales nuevos; el crash al arrancar ventana es del adaptador Dawn en este entorno (`backend_dawn.zig:1608`, previo), `--headless` OK |
| F7 | docs ✅ parcial | `docs/reference/{resource-format,shader-materials,blueprints}.md` + ShaderMaterial actualizado; sample demo creado; gates finales esperan bootstrap |
| F10 | Dawn+SwiftShader ✅ build / ⚠ ventana en VM no enumera | `BOOTSTRAP3_EXIT=0`; editor software: `No supported adapters` (enumerador ICD de Dawn sin loader del sistema) — pendiente GPU real |
| F10-crack | ✅ | `zig build test` ✅ (+5 tests nuevos en world.zig), `test-api` ✅, `bench` all budgets met (p50 0.43–0.53 ms ruidoso), `bench-animation` p50 0.0233 ms 0 allocs, `check`+`editor-only` ✅ |
| Purga v0.1 | ✅ lote A/B/C | fuera Light2D legacy, UI M14 (componentes/sistema/bindings `ui.*`/runtime `UiRuntime`), campos legacy ShaderMaterial, alias Blueprint; `zig build test` 172/172 + `test-api` ✅ |

### Waivers / no-aplicables registrados
- Hallmark gates de página (hero 44b/44c, eyebrows de marketing 54 como copy, 58 palabras,
  44d contenedor centrado): **no aplicables** — el editor es una app-shell de escritorio;
  se aplican sus equivalentes (densidad, un acento, layout íntegro a 960px, sign-off).
- Hallmark 63 (separadores `·`): **waived** — la status bar de un IDE es estado vivo
  segmentado (convención VSCode), no puntuación decorativa de copy.
- hallmark clon: timeout anunciado a los 300 s; SKILL.md y referencias llegaron completos.
