local MAX_HISTORY = 30

local inputText = ""
local calculating = false
local submittedText = ""
local resultText = ""
local answerText = ""
local warningText = ""
local errorText = ""
local expressionText = ""
local renderUri = "" -- data:image/svg+xml;base64,... for the current result; "" = show text
local renderW, renderH = 0, 0
-- Fixed height of the result card (above the input): plain-text
-- results and SVG renders both live in this slot, so swapping
-- between them never moves the input or history below. SVG renders
-- are capped to this height (see render()).
local RESULT_HEIGHT = 120
local MAX_RENDER_CACHE = 30
local renderCache = {} -- latex .. "\0" .. color -> { uri = ..., width = ..., height = ... }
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
    renderUri = ""
    renderW, renderH = 0, 0
end

-- Reset per-open state (input + result card + in-flight flags).
-- Used by both onOpen and onClose: clearing on close makes the
-- retained tree already empty when the panel reopens, so no stale
-- result/SVG flashes for a few frames before onOpen's render
-- replaces it.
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

-- Render the current expression as an SVG data URI, driving TeX Live
-- + dvisvgm directly from Lua (no python). Intermediates live in one
-- fixed temp dir (/dev/shm, fallback /tmp), overwritten each render
-- and removed once the SVG is read; only the
-- data:image/svg+xml;base64 URI survives, passed straight to
-- ui.image's `path` (verified to work). Any failure (qalc, latex,
-- dvisvgm) leaves the plain-text result shown.
local base64 = require("./base64.luau")

-- qalc's \num{+infinity} / \num{-infinity} (with or without an optional
-- argument) is rejected by siunitx; map it to the infinity symbol.
-- qalc also emits a Unicode minus (U+2212, UTF-8 \226\136\146) inside
-- \tothe{...} for negative unit exponents (e.g. "V^-1" becomes
-- \V\tothe{−1}); LaTeX rejects it ("Unicode character − (U+2212) not
-- set up for use with LaTeX"), so map it to an ASCII hyphen.
local function sanitizeMath(math)
    local function repl(sign)
        return (sign == "-" and "-" or "+") .. "\\infty"
    end
    math = math:gsub("\\num%[.-%]%s*{([+-])%s*infinity}", repl)
    math = math:gsub("\\num%s*{([+-])%s*infinity}", repl)
    math = math:gsub(string.char(226, 136, 146), "-")
    return math
end

-- Width/height from the <svg> tag, pt converted to px at 200 dpi.
-- Lua patterns have no alternation, so try each unit separately.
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

-- One fixed temp dir, overwritten on every render: /dev/shm is tmpfs
-- (RAM, gone on reboot), /tmp as fallback. Nothing accumulates; the
-- intermediates are removed after each render (see cleanupDir).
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
        renderCache[table.remove(renderCacheOrder, 1)] = nil
    end
end

local function requestRender(value)
    local renderSetting = noctalia.getConfig("render")
    if renderSetting == false then
        renderUri = ""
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
        local cached = renderCacheGet(latex .. "\0" .. color)
        if cached then
            renderUri, renderW, renderH = cached.uri, cached.width, cached.height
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
            -- Glyphs arrive as <use> inside <g fill='...'> groups; a
            -- matching stroke on the group fattens thin edges (fill is
            -- inherited, stroke too); 0.4pt per user preference.
            svg = svg:gsub("<g fill='(#[0-9a-fA-F]+)'>", function(hex)
                return "<g fill='" .. hex .. "' stroke='" .. hex .. "' stroke-width='0.4'>"
            end)
            local w, h = parseSvgSize(svg)
            if not (w and h) then
                noctalia.log("qalculate render: no width/height in dvisvgm SVG")
                render()
                return
            end
            renderUri, renderW, renderH = "data:image/svg+xml;base64," .. base64.encode(svg), w, h
            renderCachePut(latex .. "\0" .. color,
                { uri = renderUri, width = renderW, height = renderH })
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
            -- --output= (long form with =): the -o short form loses its
            -- argument through runAsync's argv handling (dvisvgm then
            -- reports "option -o: string argument 'pattern' expected").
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
            -- lmodern: siunitx's micro prefix (\us, \micro, ...) is
            -- drawn from textcomp's tcrm font, whose .gf dvisvgm
            -- fails to generate, leaving the µ glyph undefined in
            -- the SVG (invisible). lmodern provides its own TS1
            -- font that dvisvgm converts, so µ renders.
            "\\usepackage{lmodern}",
            "\\usepackage{xcolor}",
            "\\usepackage{amsmath,amssymb,siunitx}",
            -- qalc -latex emits \product_{...}^{...} for product(),
            -- but LaTeX has no \product (only \prod); alias it so
            -- product() renders instead of failing with
            -- "Undefined control sequence".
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
    -- Pre-clear the retained tree (see resetState): if the host
    -- paints the last tree on reopen before onOpen runs, it is
    -- already empty.
    resetState()
    render()
end

-- Shell-style history navigation: Up walks toward older entries, Down walks
-- back (past the newest entry restores the text typed before navigation began).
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
            requestRender(value)
            if inputText == submittedText and inputText ~= "" and answerText ~= "" then
                submittedText = ""
                addToHistory()
                return
            end
        else
            clearResults()
            errorText = "qalc failed"
        end
        render()
    end

    calculating = true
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
        -- Using ternary if select parameters for expression ui label
        -- if expression is too long we need to make it multiline
        -- maxLines doesn't have an effect without limiting width of the label
        -- flexGrow provides the width value
        -- chosen flexGrow = 2 so that expression label would be longer than the answer label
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
    if renderUri ~= "" and renderW > 0 and renderH > 0 then
        local scale = math.min(1, 520 / renderW, RESULT_HEIGHT / renderH)
        resultNode = ui.image({
            key = "result",
            path = renderUri,
            width = math.floor(renderW * scale),
            height = math.floor(renderH * scale),
            fit = "contain",
            flexGrow = 1,
        })
    end

    -- Result card: its own visual card, above or below the input per
    -- the "result_position" select setting ("above" / "below",
    -- default "above"). Either way the card is always rendered at
    -- fixed height, empty or not, so the input stays at a constant
    -- offset and the text -> SVG swap happens in place inside the
    -- card. The copy button is likewise always rendered (only
    -- enabled/disabled), so its space stays constant too and the
    -- result keeps the same width whether or not there is a
    -- copyable answer yet.
    local resultCard = ui.row({
        gap = 8, align = "center", height = RESULT_HEIGHT,
        fill = "surface_variant", radius = 8, paddingH = 12,
    }, {
        resultNode,
        ui.button({ glyph = "copy", variant = "ghost", onClick = "onCopyResult", enabled = answerText ~= "" }),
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
