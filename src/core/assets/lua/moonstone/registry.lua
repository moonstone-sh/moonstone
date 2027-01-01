local h = require("moonstone.operations")._helpers
local invoke = require("moonstone.transport").invoke
local registry = {}

---@class moonstone.RegistryAddOptions : moonstone.DirectoryOptions
---@field default? boolean Give this registry the highest priority.

---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function registry.list(opts)
  local args = { "registry", "list" }
  return h.json(h.flags(args, opts, { {"directory", "string"} }), args)
end

---Registry edits return raw CLI output.
---@param name string
---@param url string
---@param opts? moonstone.RegistryAddOptions
---@return moonstone.Result
function registry.add(name, url, opts)
  local args = { "registry", "add", "--name", h.argument(name, "name"), "--url", h.argument(url, "url") }
  local directory = h.flags(args, opts, { {"directory", "string"}, {"default"} })
  return invoke(directory, args, "raw")
end

---@param name string
---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function registry.remove(name, opts)
  local args = { "registry", "remove", h.argument(name, "name") }
  return invoke(h.flags(args, opts, { {"directory", "string"} }), args, "raw")
end

return registry
