local MAX_HISTORY = 30

local inputText = ""
local calculating = false
local submittedText = ""
local resultText = ""
local answerText = ""
local warningText = ""
local errorText = ""
local expressionText = ""
local renderPath = "" -- absolute path to the current result's SVG file; "" = show text
local renderW, renderH = 0, 0
-- Fixed result-card height: text and SVG share the slot, so the
-- swap never moves the input/history below.
local RESULT_HEIGHT = 120
local MAX_RENDER_CACHE = 30
local renderCache = {} -- latex .. "\0" .. color -> { path = ..., width = ..., height = ... }
local renderCacheOrder = {} -- cache keys, oldest first (for eviction)
local rendering = false
local history = {}
local historyIndex = nil -- nil = not navigating; otherwise 1-based index into history
local navDraft = ""      -- input text saved when navigation starts
local navEpoch = 0       -- bumped to reseed the input (fresh key re-seeds and re-focuses)

local HOME = noctalia.getenv("HOME") or ""
local HISTORY_DIR = HOME .. "/.config/noctalia-qalculate"
local HISTORY_PATH = HISTORY_DIR .. "/history.json"

local function shellQuote(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function clampHistory()
    if #history > MAX_HISTORY then
        history = { table.unpack(history, 1, MAX_HISTORY) }
    end
end

local function loadHistory()
    local data, _ = noctalia.readFile(HISTORY_PATH)
    if data then
        local decoded = noctalia.json.decode(data)
        if type(decoded) == "table" then
            history = decoded
            clampHistory()
        end
    end
end

local function saveHistory()
    clampHistory()
    noctalia.mkdirAll(HISTORY_DIR)
    noctalia.writeFile(HISTORY_PATH, noctalia.json.encode(history, true))
end

local function addToHistory()
    table.insert(history, 1, { expression = expressionText, result = answerText })
    clampHistory()
    saveHistory()
    render()
end

local function clearResults()
    resultText = ""
    answerText = ""
    warningText = ""
    errorText = ""
    expressionText = ""
    renderPath = ""
    renderW, renderH = 0, 0
end

-- Reset per-open state. onClose clears the retained tree so no
-- stale result/SVG flashes on reopen before onOpen's render.
local function resetState()
    inputText = ""
    calculating = false
    rendering = false
    submittedText = ""
    historyIndex = nil
    navDraft = ""
    navEpoch = navEpoch + 1
    clearResults()
end

local function parseQalcOutput(output)
    clearResults()
    local trimmed = noctalia.string.trim(output)
    if trimmed == "" then
        return
    end

    local resultLine = trimmed
    local newlinePos = trimmed:find("\n")
    if newlinePos then
        local firstLine = noctalia.string.trim(trimmed:sub(1, newlinePos - 1))
        resultLine = noctalia.string.trim(trimmed:sub(newlinePos + 1))
        if firstLine:lower():match("^warning") then
            warningText = noctalia.string.trim(firstLine:sub(9))
        elseif firstLine:lower():match("^error") then
            errorText = noctalia.string.trim(firstLine:sub(7))
        end
    end

    if resultLine == "" then
        return
    end

    local expr, val = resultLine:match("^(.-)%s*≈%s*(.-)$")
    if not (expr and val) then
        expr, val = resultLine:match("^(.-)%s*=%s*(.-)$")
    end
    if expr and val then
        expressionText = noctalia.string.trim(expr)
        local v = noctalia.string.trim(val)
        if v:match("^≈ ") then
            v = v:sub(3)
        elseif v:match("^approx%. ") then
            v = v:sub(9)
        end
        answerText = v
        resultText = resultLine
    else
        resultText = resultLine
    end
end

-- SVG via TeX Live + dvisvgm. Intermediates in a tmpfs dir, cleaned
-- after read; finished SVG kept as a file for ui.image (paths only).
-- Failures keep the text result.

-- siunitx rejects \num{±infinity} and the U+2212 minus qalc emits
-- in \tothe{...} (e.g. "V^-1" -> \V\tothe{−1}); map both to
-- LaTeX-safe forms.
local function sanitizeMath(math)
    local function repl(sign)
        return (sign == "-" and "-" or "+") .. "\\infty"
    end
    math = math:gsub("\\num%[.-%]%s*{([+-])%s*infinity}", repl)
    math = math:gsub("\\num%s*{([+-])%s*infinity}", repl)
    math = math:gsub(string.char(226, 136, 146), "-")
    return math
end

-- Width/height from the <svg> tag, pt -> px at 200 dpi.
local function parseSvgSize(svg)
    local w, h = svg:match("width=['\"]([%d%.]+)pt['\"][^>]*%sheight=['\"]([%d%.]+)pt['\"]")
    if w then
        local function toPx(v)
            return math.floor(tonumber(v) * 200 / 72 + 0.5)
        end
        return toPx(w), toPx(h)
    end
    w, h = svg:match("width=['\"]([%d%.]+)px['\"][^>]*%sheight=['\"]([%d%.]+)px['\"]")
    if w then
        return math.floor(tonumber(w) + 0.5), math.floor(tonumber(h) + 0.5)
    end
    return nil
end

-- One fixed temp dir (/dev/shm, fallback /tmp), overwritten per render.
local function renderDir()
    if noctalia.fileExists("/dev/shm") then
        return "/dev/shm/noctalia-qalculate"
    end
    return "/tmp/noctalia-qalculate"
end

local function cleanupDir(dir)
    for _, f in ipairs({ "expr.tex", "expr.dvi", "expr.svg", "expr.aux", "expr.log" }) do
        noctalia.removeFile(dir .. "/" .. f)
    end
end

-- One file per cache entry, hashed from latex + color so entries
-- don't share a path. cleanupDir removes expr.* only.
local function renderFilePath(dir, key)
    local h = 5381
    for i = 1, #key do
        h = (h * 33 + key:byte(i)) % 4294967296
    end
    local digits = "0123456789abcdef"
    local hex = ""
    for _ = 1, 8 do
        hex = digits:sub(1 + h % 16, 1 + h % 16) .. hex
        h = math.floor(h / 16)
    end
    return dir .. "/render-" .. hex .. ".svg"
end
local function renderCacheGet(key)
    local entry = renderCache[key]
    if entry then
        -- Promote to most-recent so eviction drops least-recently used.
        for i, k in ipairs(renderCacheOrder) do
            if k == key then
                table.remove(renderCacheOrder, i)
                break
            end
        end
        renderCacheOrder[#renderCacheOrder + 1] = key
    end
    return entry
end

local function renderCachePut(key, entry)
    if not renderCache[key] then
        renderCacheOrder[#renderCacheOrder + 1] = key
    end
    renderCache[key] = entry
    while #renderCacheOrder > MAX_RENDER_CACHE do
        local evictedKey = table.remove(renderCacheOrder, 1)
        local evicted = renderCache[evictedKey]
        renderCache[evictedKey] = nil
        if evicted and evicted.path then
            noctalia.removeFile(evicted.path)
        end
    end
end

local function requestRender(value)
    local renderSetting = noctalia.getConfig("render")
    if renderSetting == false then
        renderPath = ""
        render()
        return
    end
    if rendering then
        return
    end

    local function generateLatexCommand(input)
        local command = { "qalc", "-latex" }
        if noctalia.getConfig("unicode") then
            table.insert(command, "-u8")
        else
            table.insert(command, "+u8")
        end
        table.insert(command, "-s 'update exchange rates 1'")
        table.insert(command, "-s 'decimal comma off'")
        table.insert(command, shellQuote(input))
        return table.concat(command, " ")
    end

    local function onLatexResult(res)
        rendering = false
        if inputText ~= value then
            if inputText ~= "" then
                requestRender(inputText)
            end
            return
        end
        if not (res and res.stdout) then
            noctalia.log("qalculate render: qalc -latex failed (no result)")
            render()
            return
        end
        local latex = res.stdout:match("%$(.-)%$")
        if not latex then
            render()
            return
        end
        latex = "$" .. latex .. "$"
        local color = noctalia.getColor("primary") or "#FFFFFF"
        local cacheKey = latex .. "\0" .. color
        local cached = renderCacheGet(cacheKey)
        if cached and noctalia.fileExists(cached.path) then
            renderPath, renderW, renderH = cached.path, cached.width, cached.height
            render()
            return
        end

        local dir = renderDir()
        local texPath, dviPath, svgPath = dir .. "/expr.tex", dir .. "/expr.dvi", dir .. "/expr.svg"

        local function stale()
            if inputText ~= value then
                if inputText ~= "" then
                    requestRender(inputText)
                end
                return true
            end
            return false
        end

        local function onDvisvgm(r)
            rendering = false
            if stale() then
                return
            end
            if not (r and r.exitCode == 0) then
                noctalia.log(`qalculate render: dvisvgm failed exitCode={r and r.exitCode} stderr={r and r.stderr} stdout={r and r.stdout}`)
                cleanupDir(dir)
                render()
                return
            end
            local svg, readErr = noctalia.readFile(svgPath)
            cleanupDir(dir)
            if not svg then
                noctalia.log(`qalculate render: could not read {svgPath}: {readErr}`)
                render()
                return
            end
            -- Stroke fattens thin glyph edges (fill/stroke inherit).
            svg = svg:gsub("<g fill='(#[0-9a-fA-F]+)'>", function(hex)
                return "<g fill='" .. hex .. "' stroke='" .. hex .. "' stroke-width='0.4'>"
            end)
            local w, h = parseSvgSize(svg)
            if not (w and h) then
                noctalia.log("qalculate render: no width/height in dvisvgm SVG")
                render()
                return
            end
            -- Bake display size into the <svg> tag (dvisvgm sizes
            -- it in pt; first raster at that size looks thin until
            -- re-rastered). Cap at 472: room for the copy button.
            local scale = math.min(1, 472 / w, RESULT_HEIGHT / h)
            local dw, dh = math.floor(w * scale), math.floor(h * scale)
            svg = svg:gsub("width='[%d%.]+%a+' height='[%d%.]+%a+'",
                "width='" .. dw .. "' height='" .. dh .. "'")
            -- ui.image takes a path, not a data URI.
            local path = renderFilePath(dir, cacheKey)
            local wrote, writeErr = noctalia.writeFile(path, svg)
            if not wrote then
                noctalia.log(`qalculate render: writeFile {path} failed: {writeErr}`)
                render()
                return
            end
            renderPath, renderW, renderH = path, dw, dh
            renderCachePut(cacheKey, { path = path, width = dw, height = dh })
            render()
        end

        local function onLatexCompile(r)
            rendering = false
            if stale() then
                return
            end
            if not (r and r.exitCode == 0) then
                noctalia.log(`qalculate render: latex failed exitCode={r and r.exitCode} stderr={r and r.stderr} stdout={r and r.stdout}`)
                cleanupDir(dir)
                render()
                return
            end
            rendering = true
            -- --output=: the -o short form loses its argument.
            local ok = noctalia.runAsync(
                { "dvisvgm", "--no-fonts", "--bbox=3", "--output=" .. svgPath, dviPath }, onDvisvgm)
            if not ok then
                noctalia.log("qalculate render: failed to start dvisvgm")
                rendering = false
                render()
            end
        end

        local ok, mkdirErr = noctalia.mkdirAll(dir)
        if not ok then
            noctalia.log(`qalculate render: mkdirAll {dir} failed: {mkdirErr}`)
            render()
            return
        end
        local math = sanitizeMath(latex:sub(2, -2))
        local doc = table.concat({
            "\\documentclass[preview,12pt]{standalone}",
            -- lmodern: its TS1 font renders µ, which tcrm's .gf
            -- dvisvgm fails to generate.
            "\\usepackage{lmodern}",
            "\\usepackage{xcolor}",
            "\\usepackage{amsmath,amssymb,siunitx}",
            -- LaTeX has no \product (only \prod); alias it.
            "\\let\\product\\prod",
            "\\begin{document}",
            "\\Large",
            "\\color[HTML]{" .. color:sub(2) .. "}",
            "$" .. math .. "$",
            "\\end{document}",
        }, "\n")
        local wrote, writeErr = noctalia.writeFile(texPath, doc)
        if not wrote then
            noctalia.log(`qalculate render: writeFile {texPath} failed: {writeErr}`)
            render()
            return
        end
        rendering = true
        local started = noctalia.runAsync(
            { "latex", "-interaction=nonstopmode", "-halt-on-error", "-output-directory=" .. dir, texPath },
            onLatexCompile)
        if not started then
            noctalia.log("qalculate render: failed to start latex")
            rendering = false
            render()
        end
    end

    rendering = true
    local ok = noctalia.runAsync(generateLatexCommand(value), onLatexResult)
    if not ok then
        noctalia.log("qalculate render: failed to start qalc -latex")
        rendering = false
        render()
    end
end

function onOpen(_context)
    resetState()
    loadHistory()
    render()
end

function onClose()
    -- Pre-clear the retained tree (see resetState).
    resetState()
    render()
end

-- History navigation: Up walks older, Down back; past newest restores the draft.
local function navigateHistory(delta)
    if #history == 0 then
        return
    end
    if historyIndex == nil then
        if delta < 0 then
            return
        end
        navDraft = inputText
        historyIndex = 1
    elseif delta > 0 and historyIndex < #history then
        historyIndex = historyIndex + 1
    elseif delta < 0 then
        historyIndex = historyIndex - 1
        if historyIndex < 1 then
            historyIndex = nil
        end
    end

    local text = historyIndex and history[historyIndex].expression or navDraft
    inputText = text
    navEpoch = navEpoch + 1 -- fresh input key: reseeds value and re-focuses
    render()
    onInputChange(text) -- recalculate the navigated-to expression
end

function onInputChange(value)
    inputText = value
    if value == "" then
        clearResults()
        render()
        return
    end

    if calculating then
        return
    end

    local function generateQalcCommand(inputText)
        local command = { "qalc" }

        if noctalia.getConfig("unicode") then
            table.insert(command, "-u8")
        else
            table.insert(command, "+u8")
        end

        table.insert(command, "-s 'update exchange rates 1'")
        table.insert(command, "-s 'decimal comma off'")

        table.insert(command, shellQuote(value))

        return table.concat(command, " ")
    end

    local function onQalcResult(res)
        calculating = false
        if inputText ~= value then
            if inputText ~= "" then
                onInputChange(inputText)
            end
            return
        end
        if res and res.stdout then
            parseQalcOutput(res.stdout)
            requestRender(value) -- renders (text if disabled, SVG when done)
            if inputText == submittedText and inputText ~= "" and answerText ~= "" then
                submittedText = ""
                addToHistory()
                return
            end
            return -- no text-first paint; the render chain paints next
        else
            clearResults()
            errorText = "qalc failed"
            render()
        end
    end

    calculating = true
    -- Start the SVG chain alongside the plain qalc run instead of
    -- waiting for it; the chain's stale checks re-dispatch if the
    -- input moves on, and onQalcResult's requestRender below is a
    -- no-op while it is in flight.
    if noctalia.getConfig("render") ~= false then
        requestRender(value)
    end
    local ok = noctalia.runAsync(generateQalcCommand(), onQalcResult)

    if not ok then
        calculating = false
        clearResults()
        errorText = "failed to start qalc"
        render()
    end
end

function onInputSubmit(value)
    inputText = value
    if inputText ~= "" then
        if answerText ~= "" then
            addToHistory()
        else
            submittedText = value
        end
    end
    historyIndex = nil
    navDraft = ""
end

function onCopyResult()
    if answerText ~= "" then
        noctalia.copyToClipboard(answerText, "text/plain")
    elseif resultText ~= "" then
        noctalia.copyToClipboard(resultText, "text/plain")
    end
end

function onClearHistory()
    history = {}
    historyIndex = nil
    saveHistory()
    render()
end

function onKey(chord, pressed, repeated)
    if chord == "ctrl+c" then
        onCopyResult()
    elseif pressed and chord == "Up" then
        navigateHistory(-1)
    elseif pressed and chord == "Down" then
        navigateHistory(1)
    end
end

function render()
    local historyItems = {}
    for idx, entry in ipairs(history) do
        local i = idx - 1

        local onCopy = function()
            local e = history[idx]
            if e then noctalia.copyToClipboard(e.result, "text/plain") end
        end
        local onCopyExpression = function()
            local e = history[idx]
            if e then noctalia.copyToClipboard(e.expression, "text/plain") end
        end
        local onRemove = function()
            if history[idx] then
                table.remove(history, idx)
                if historyIndex and historyIndex > #history then
                    historyIndex = nil
                end
                saveHistory()
                render()
            end
        end

        local is_entry_expression_too_long = string.len(entry.expression) > 40
        -- Long expressions go multiline (flexGrow 2 outgrows the answer label).
        local expression_max_lines = is_entry_expression_too_long and 3 or 1
        local expression_flex_grow = is_entry_expression_too_long and 2 or 0
        table.insert(historyItems,
            ui.row(
                { gap = 6, align = "center", key = `h{i}`, fill = "surface_variant", radius = 8, paddingH = 12 },
                {
                    ui.label({
                        text = `{entry.expression}`,
                        maxLines = expression_max_lines,
                        flexGrow = expression_flex_grow,
                        color = "secondary",
                    }),
                    ui.label({
                        text = "=",
                        color = "on_surface_variant",
                    }),
                    ui.label({
                        text = `{entry.result}`,
                        flexGrow = 1,
                        color = "tertiary",
                    }),
                    ui.button({ glyph = "copy", variant = "ghost", onClick = onCopy }),
                    ui.button({ glyph = "math-function", variant = "ghost", onClick = onCopyExpression }),
                    ui.button({ glyph = "trash", variant = "ghost", onClick = onRemove }),
                }))
    end

    if #history > 0 then
        table.insert(historyItems, ui.button({
            text = "Clear history",
            variant = "ghost",
            onClick = onClearHistory,
        }))
    end

    local resultNode = ui.label({
        key = "result",
        text = resultText,
        color = "primary",
        flexGrow = 1,
    })
    local isSvg = renderPath ~= "" and renderW > 0 and renderH > 0
    if isSvg then
        -- Fixed size (no flexGrow): growing the rect after the
        -- first paint forces a second raster pass.
        resultNode = ui.image({
            key = "result",
            path = renderPath,
            width = renderW,
            height = renderH,
            fit = "contain",
        })
    end

    -- Result card: always present at fixed height (above/below
    -- per "result_position"), so the swap happens in place.
    -- Two zones: result zone flexes, button zone is fixed 32px,
    -- so the button's x is constant in every state.
    local resultCard = ui.row({
        gap = 8, align = "center", height = RESULT_HEIGHT,
        fill = "surface_variant", radius = 8, paddingH = 12,
    }, {
        ui.row({
            flexGrow = 1, align = "center", justify = "center",
            height = RESULT_HEIGHT,
        }, { resultNode }),
        ui.row({
            width = 32, align = "center", justify = "center",
            height = RESULT_HEIGHT,
        }, {
            ui.button({ glyph = "copy", variant = "ghost", onClick = "onCopyResult", enabled = answerText ~= "" }),
        }),
    })

    local inputNode = ui.input({
        key = `input:{navEpoch}`,
        value = inputText,
        placeholder = noctalia.tr("expression_prompt"),
        focus = true,
        onChange = onInputChange,
        onSubmit = onInputSubmit,
    })

    local resultAbove = noctalia.getConfig("result_position") ~= "below"
    local children = {}
    if resultAbove then
        table.insert(children, resultCard)
    end
    table.insert(children, inputNode)
    if not resultAbove then
        table.insert(children, resultCard)
    end
    table.insert(children, ui.label({
        text = warningText,
        color = "secondary",
        visible = warningText ~= "",
    }))
    table.insert(children, ui.label({
        text = errorText,
        color = "error",
        visible = errorText ~= "",
    }))
    table.insert(children, ui.scroll({ flexGrow = 1, gap = 6 }, {
        ui.column({ gap = 6, align = "stretch" }, historyItems),
    }))

    panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, children))
end
