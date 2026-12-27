local test = require "core.test"
dofile("tests/helper.inc")
local json = require "core.json"
local jsonutil = require "plugins.assistant.jsonutil"

test.describe("assistant json utilities", function()
  test.it("sorts object keys recursively without reordering arrays", function()
    local value = { z = { zebra = 1, alpha = 2 }, a = { "z", "a", { b = 2, a = 1 } } }
    test.equal(jsonutil.encode(value), '{"a":["z","a",{"a":1,"b":2}],"z":{"alpha":2,"zebra":1}}')
    test.equal(value.a[1], "z")
    test.equal(value.a[2], "a")
  end)

  test.it("encodes identical objects equally after rebuilding or loading JSON", function()
    local first, second = {}, {}
    local keys = { "z", "a", "schema", "tools", "arguments", "model", "content" }
    for index, key in ipairs(keys) do first[key] = { z = index, a = key } end
    for index = #keys, 1, -1 do second[keys[index]] = { a = keys[index], z = index } end
    local encoded = jsonutil.encode(first)
    test.equal(jsonutil.encode(second), encoded)
    test.equal(jsonutil.encode(json.decode(encoded)), encoded)
  end)

  test.it("keeps pretty output ordered and preserves literal strings and empty arrays", function()
    local value = { z = jsonutil.empty_array, a = { z = "end", a = json.null } }
    local compact = jsonutil.encode(value, { literal_strings = true })
    local pretty = jsonutil.encode(value, { prettify = true, literal_strings = true })
    test.equal(pretty, json.prettify(compact))
    test.equal(json.decode(pretty).a.a, json.null)
    test.ok(pretty:find('"z": []', 1, true))
    test.equal(jsonutil.encode({ z = 2, a = 1 }, true), json.prettify('{"a":1,"z":2}'))
  end)

  test.it("rejects invalid keys, sparse arrays and cycles with ordered encoding", function()
    for _, value in ipairs({ { [true] = 1 }, { [1] = "array", name = "mixed" }, { [1] = "first", [3] = "third" } }) do
      test.error(function() jsonutil.encode(value) end)
    end
    local cycle = {}; cycle.self = cycle
    test.error(function() jsonutil.encode(cycle) end, "circular reference")
  end)

  test.it("matches core json encoding for request payloads", function()
    local payload = {
      model = "test",
      stream = false,
      messages = {
        { role = "system", content = "hello" },
        { role = "user", content = "quote \" slash \\" }
      },
      tools = {
        {
          type = "function",
          ["function"] = {
            name = "list",
            parameters = {
              type = "object",
              required = { "directory" },
              properties = {
                directory = { type = "string" }
              }
            }
          }
        }
      }
    }

    test.equal(json.decode(jsonutil.encode(payload)).model, "test")
    test.equal(json.decode(jsonutil.encode(payload)).messages[2].content, "quote \" slash \\")
  end)

  test.it("yields while encoding large tables", function()
    local payload = { messages = {} }
    for i = 1, 300 do
      payload.messages[i] = { role = "user", content = "message " .. i }
    end
    local yields = 0
    local thread = coroutine.create(function()
      return jsonutil.encode(payload, { yield_every = 8 })
    end)
    while coroutine.status(thread) ~= "dead" do
      local ok = coroutine.resume(thread)
      test.equal(ok, true)
      if coroutine.status(thread) ~= "dead" then yields = yields + 1 end
    end
    test.equal(yields > 0, true)
  end)

  test.it("yields within one large tool result without changing the encoded bytes", function()
    local text = string.rep('a\n"\\\1', 40000)
    local expected = '{"messages":[{"content":"' .. string.rep('a\\n\\"\\\\\\u0001', 40000)
      .. '","role":"tool"}],"stream":true}'
    local thread = coroutine.create(function()
      return jsonutil.encode({ messages = { { role = "tool", content = text } }, stream = true })
    end)
    local clock, now = system.get_time, 0
    system.get_time = function() now = now + 0.01; return now end
    local ok, result = coroutine.resume(thread)
    system.get_time = clock
    test.equal(ok, true)
    test.equal(coroutine.status(thread), "suspended")
    while coroutine.status(thread) ~= "dead" do
      ok, result = coroutine.resume(thread)
      test.equal(ok, true)
    end
    test.equal(result == expected, true)
  end)

  test.it("can encode an explicit empty array", function()
    local encoded = jsonutil.encode({
      mcpServers = jsonutil.empty_array
    })
    test.equal(encoded, "{\"mcpServers\":[]}")
  end)

  test.it("core json can encode and decode payloads", function()
    local payload = { messages = {} }
    for i = 1, 120 do
      payload.messages[i] = { role = "user", content = "message " .. i }
    end

    local encoded = json.encode(payload)
    local decoded = json.decode(encoded)
    test.equal(decoded.messages[120].content, "message 120")
  end)

  test.it("encodes untrusted marker strings literally when requested", function()
    local value = { text = json.null, nested = { json.number_flag .. '{"injected":true}' } }
    local result = json.decode(jsonutil.encode(value, { literal_strings = true }))
    test.equal(result.text, json.null)
    test.equal(result.nested[1], value.nested[1])
    local marker_key = json.number_flag .. "invalid-key"
    local keys = json.decode(jsonutil.encode({ [marker_key] = "literal" }, { literal_strings = true }))
    test.equal(keys[marker_key], "literal")
  end)

  test.it("preserves the existing marker behavior by default", function()
    test.equal(jsonutil.encode(json.null), "null")
    test.equal(jsonutil.encode(json.number_flag .. "12345"), "12345")
  end)
end)
