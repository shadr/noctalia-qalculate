local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function encode(s)
    local out = {}
    for i = 1, #s, 3 do
        local b1, b2, b3 = s:byte(i), s:byte(i + 1) or 0, s:byte(i + 2) or 0
        local n = b1 * 65536 + b2 * 256 + b3
        out[#out + 1] = B64:sub(1 + math.floor(n / 262144), 1 + math.floor(n / 262144))
        out[#out + 1] = B64:sub(1 + math.floor(n / 4096) % 64, 1 + math.floor(n / 4096) % 64)
        out[#out + 1] = i + 1 > #s and "=" or B64:sub(1 + math.floor(n / 64) % 64, 1 + math.floor(n / 64) % 64)
        out[#out + 1] = i + 2 > #s and "=" or B64:sub(1 + n % 64, 1 + n % 64)
    end
    return table.concat(out)
end

return { encode = encode }