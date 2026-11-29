local _, ES = ...

-- Cálculos largos (las rutas de las profesiones) repartidos entre fotogramas para
-- que el juego no dé tirones: cada trabajo es una corrutina que cede el control
-- (ES.Yield) cuando se gasta el presupuesto del fotograma, y sigue en el siguiente.
-- Sin debugprofilestop (fuera del juego) los trabajos se hacen de golpe.

-- LIGHT_BUDGET: los trabajos en segundo plano ("¿hay una ruta mejor?"), que nadie
-- espera: menos tiempo por fotograma, después de los demás y nunca en combate
local Jobs = { BUDGET = 8, LIGHT_BUDGET = 3 } -- ms por fotograma
ES.Jobs = Jobs

local queue = {}
local scheduled = false
local frameStart
local budget = Jobs.BUDGET

local function OverBudget()
  return frameStart and debugprofilestop() - frameStart > budget
end

-- Llamado desde dentro de los cálculos largos: cede si se acabó el tiempo del fotograma.
-- Se llama millones de veces en cada ruta y entre dos llamadas pasan microsegundos: el
-- reloj se mira una de cada YIELD_EVERY (medido: no alarga los fotogramas)
local YIELD_EVERY = 16
local yieldCalls = 0
function ES.Yield()
  if not frameStart then return end
  yieldCalls = yieldCalls + 1
  if yieldCalls < YIELD_EVERY then return end
  yieldCalls = 0
  if debugprofilestop() - frameStart > budget and coroutine.running() then coroutine.yield() end
end

local function Finish(job, ok, result)
  for i, j in ipairs(queue) do
    if j == job then table.remove(queue, i) break end
  end
  if not ok then
    -- Antes solo se informaba del error: quien esperaba no se enteraba y se quedaba
    -- "Calculando la ruta… 99%" para siempre (CurseForge). Ahora se le avisa (con
    -- nil y el error) y job.onError limpia lo que el trabajo dejó a medias
    if job.onError then pcall(job.onError, result) end
    for _, fn in pairs(job.listeners) do pcall(fn, nil, result) end
    if geterrorhandler then geterrorhandler()(result) end
    return
  end
  for _, fn in pairs(job.listeners) do fn(result) end
end

local Step
local function Schedule()
  if scheduled or #queue == 0 then return end
  scheduled = true
  C_Timer.After(0, Step)
end

function Step()
  scheduled = false
  -- Con la ventana cerrada no se calcula nada: lo pedido sigue en la cola y se
  -- retoma al abrirla (Jobs.Resume, UI.lua). Las rutas solo se calculan si se ven
  if CraftersJournalMainFrame and not CraftersJournalMainFrame:IsShown() then return end
  -- Los de segundo plano van detrás de los que alguien espera
  for i, job in ipairs(queue) do
    if not job.light then
      if i > 1 then table.insert(queue, 1, table.remove(queue, i)) end
      break
    end
  end
  if queue[1] and queue[1].light and InCombatLockdown and InCombatLockdown() then
    scheduled = true
    C_Timer.After(1, Step) -- en combate, nada en segundo plano
    return
  end
  budget = queue[1] and queue[1].light and Jobs.LIGHT_BUDGET or Jobs.BUDGET
  frameStart = debugprofilestop()
  while queue[1] and not OverBudget() do
    local job = queue[1]
    job.co = job.co or coroutine.create(job.fn)
    local ok, result = coroutine.resume(job.co)
    if not ok or coroutine.status(job.co) == "dead" then Finish(job, ok, result) end
  end
  frameStart = nil
  Schedule()
end

-- Lanza `fn` en el hueco `key` para obtener `version` (lo que identifica el
-- resultado). Si ya se está calculando esa versión en cualquier hueco, solo se
-- apunta `onDone` entre quienes esperan (uno por `owner`: si el mismo lo pide otra
-- vez, no se repite). Si en el hueco había otro trabajo, se descarta: lo que
-- calculaba ya no le sirve a nadie. onDone(resultado) se llama al acabar; si `fn` da
-- error, onError(error) y después onDone(nil, error) a cada uno que espera.
function Jobs.Run(key, version, fn, onDone, owner, light, onError)
  owner = owner or onDone
  if not debugprofilestop then
    local ok, result = pcall(fn)
    if not ok then
      if onError then pcall(onError, result) end
      pcall(onDone, nil, result)
      if geterrorhandler then geterrorhandler()(result) end
      return
    end
    onDone(result)
    return
  end
  for _, job in ipairs(queue) do
    if job.version == version then
      job.listeners[owner] = onDone
      return
    end
  end
  for i, job in ipairs(queue) do
    if job.key == key then
      job.listeners[owner] = nil
      if not next(job.listeners) then table.remove(queue, i) end -- otro lo espera: sigue
      break
    end
  end
  queue[#queue + 1] = { key = key, version = version, fn = fn, listeners = { [owner] = onDone }, light = light, onError = onError }
  Schedule()
end

function Jobs.Resume() Schedule() end

-- Descarta los trabajos cuyo hueco empieza por `prefix` ("plan:"): sus resultados ya no
-- le sirven a nadie (rutas de antes de cambiar de idioma o de un escaneo nuevo). Si no,
-- se calculaban enteras delante de la que esperas: al cambiar de idioma, la ruta se
-- quedaba en "Calculando la ruta… 0%" mientras acababan las de la ventana anterior
function Jobs.Cancel(prefix)
  for i = #queue, 1, -1 do
    if queue[i].key:sub(1, #prefix) == prefix then table.remove(queue, i) end
  end
end

function Jobs.Busy(key)
  for _, job in ipairs(queue) do
    if job.key == key then return true end
  end
  return false
end

---------------------------------------------------------------------------
-- Ayudar al recolector de basura tras un escaneo (lighter-memory). Leer un escaneo
-- completo deja decenas de MB de basura y WoW la recoge poco a poco (todos los addons
-- comparten un Lua): el gestor de addons enseñaba el addon con 100 MB durante minutos.
-- Aquí se dan pasos pequeños del recolector durante unos segundos, con un tope de
-- tiempo por fotograma, hasta que acaban dos ciclos (el primero puede haber empezado
-- antes de la basura del escaneo). Nunca collectgarbage("collect"): un ciclo entero de
-- golpe congela el juego. En combate espera. Si el juego no deja, no hace nada.
-- Un paso no empieza si no cabe en lo que queda del fotograma: lo que va a tardar se
-- calcula con lo que tardaron los últimos (casi siempre centésimas de ms, pero hay
-- tramos de 0.5 ms por paso, y antes el último se pasaba del tope). Uno por fotograma
-- se da siempre, para avanzar. Lo que no se puede prever es el paso suelto que recorre
-- de golpe una tabla enorme (1-2 ms tras otros de centésimas)
---------------------------------------------------------------------------
Jobs.GC_BUDGET = 2          -- ms por fotograma
Jobs.GC_MAX_SECONDS = 10    -- como mucho, sin contar el combate
Jobs.GC_MAX_FRAMES = 600    -- (y como mucho tantos fotogramas: fuera del juego el reloj no avanza)
local GC_STEP_KB = 16
local GC_STEPS_PER_FRAME = 200 -- (tope de pasos por fotograma, por si no hay reloj)
local GC_CYCLES = 2
local GC_GUESS_DECAY = 0.8 -- (lo previsto para el paso siguiente baja poco a poco tras uno caro)
local gcRun = 0

function Jobs.CollectGarbage()
  if not C_Timer then return end
  gcRun = gcRun + 1
  local run, frames, cycles, guess = gcRun, 0, 0, 0
  local deadline = (GetTime and GetTime() or 0) + Jobs.GC_MAX_SECONDS
  local function Frame()
    if run ~= gcRun then return end -- (otro escaneo empezó otra)
    if InCombatLockdown and InCombatLockdown() then
      deadline = deadline + 1
      C_Timer.After(1, Frame)
      return
    end
    frames = frames + 1
    if frames > Jobs.GC_MAX_FRAMES or (GetTime and GetTime() > deadline) then return end
    local collect = collectgarbage
    if type(collect) ~= "function" then return end
    local clock = debugprofilestop
    local start = clock and clock()
    local now = start
    for i = 1, GC_STEPS_PER_FRAME do
      if start and i > 1 and now - start + guess > Jobs.GC_BUDGET then break end
      local ok, done = pcall(collect, "step", GC_STEP_KB)
      if not ok then return end
      if done == true then
        cycles = cycles + 1
        if cycles >= GC_CYCLES then return end
      end
      if start then
        local t = clock()
        local cost = t - now
        now = t
        guess = guess * GC_GUESS_DECAY
        if cost > guess then guess = cost end
      end
    end
    C_Timer.After(0, Frame)
  end
  C_Timer.After(0, Frame)
end

-- ¿Hay en la cola algún trabajo cuyo hueco empiece por `prefix`? ("plan:Alchemy:")
function Jobs.Queued(prefix)
  for _, job in ipairs(queue) do
    if job.key:sub(1, #prefix) == prefix then return true end
  end
  return false
end
