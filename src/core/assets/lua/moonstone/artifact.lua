local h = require("moonstone.operations")._helpers
local invoke = require("moonstone.transport").invoke
local artifact = {}

---@class moonstone.ArtifactEntry
---@field path string Relative archive path.
---@field source string Regular file on disk.
---@field mode "0644"|"0755"

---@param path string
---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function artifact.hash(path, opts)
  local args = { "artifact", "hash", "--json", "--", h.argument(path, "path") }
  return invoke(h.flags(args, opts, { {"directory", "string"} }), args, "json")
end

---@param out string
---@param entries moonstone.ArtifactEntry[]
---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function artifact.create(out, entries, opts)
  local args = { "artifact", "create", "--out", h.argument(out, "out"), "--json", "--" }
  local directory = h.flags(args, opts, { {"directory", "string"} })
  if type(entries) ~= "table" or #entries == 0 then error("expected a nonempty artifact entry array", 2) end
  for key in pairs(entries) do
    if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #entries then
      error("expected a dense artifact entry array", 2)
    end
  end
  for i = 1, #entries do
    local entry = entries[i]
    if type(entry) ~= "table" then error("invalid artifact entry " .. i, 2) end
    for key in pairs(entry) do
      if key ~= "path" and key ~= "source" and key ~= "mode" then
        error("unknown artifact entry field " .. tostring(key), 2)
      end
    end
    if entry.mode ~= "0644" and entry.mode ~= "0755" then error("expected artifact mode 0644 or 0755", 2) end
    args[#args + 1] = h.argument(entry.path, "path")
    args[#args + 1] = h.argument(entry.source, "source")
    args[#args + 1] = entry.mode
  end
  return invoke(directory, args, "json")
end

return artifact
