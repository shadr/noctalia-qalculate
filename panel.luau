local MAX_HISTORY = 30

local inputText = ""
local calculating = false
local submittedText = ""
local resultText = ""
local answerText = ""
local warningText = ""
local errorText = ""
local expressionText = ""
local history = {}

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

function onOpen(_context)
    inputText = ""
    calculating = false
    clearResults()
    loadHistory()
    render()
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
    saveHistory()
    render()
end

function onKey(chord, pressed, repeated)
    if chord == "ctrl+c" then
        onCopyResult()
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

    panel.render(ui.column({ flexGrow = 1, gap = 12, align = "stretch" }, {
        ui.input({
            key = "input",
            placeholder = noctalia.tr("expression_prompt"),
            focus = true,
            onChange = onInputChange,
            onSubmit = onInputSubmit,
        }),

        ui.row({ gap = 8, align = "center", height = 28 }, {
            ui.label({
                text = resultText,
                color = "primary",
                flexGrow = 1,
            }),
            ui.button({ glyph = "copy", variant = "ghost", onClick = "onCopyResult", visible = answerText ~= "" }),
        }),

        ui.label({
            text = warningText,
            color = "secondary",
            visible = warningText ~= "",
        }),

        ui.label({
            text = errorText,
            color = "error",
            visible = errorText ~= "",
        }),

        ui.scroll({ flexGrow = 1, gap = 6 }, {
            ui.column({ gap = 6, align = "stretch" }, historyItems),
        }),
    }))
end
