local h = require("moonstone.operations")._helpers
local lock = {}

---@class moonstone.LockVerifyOptions : moonstone.DirectoryOptions
---@field target? string

local function inspect(args, opts)
  return h.json(h.flags(args, opts, { {"directory", "string"} }), args)
end

---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.export(opts)
  return inspect({ "lock", "export" }, opts)
end

---@param opts? moonstone.LockVerifyOptions
---@return moonstone.Result
function lock.verify(opts)
  local args = { "lock", "verify" }
  return h.json(h.flags(args, opts, { {"directory", "string"}, {"target", "string"} }), args)
end

---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.graph(opts)
  return inspect({ "lock", "graph", "export" }, opts)
end

---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.profiles(opts)
  return inspect({ "lock", "profile", "list" }, opts)
end

---@param id string
---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.profile(id, opts)
  return inspect({ "lock", "profile", "get", h.argument(id, "id") }, opts)
end

---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.packages(opts)
  return inspect({ "lock", "package", "list" }, opts)
end

---@param name string
---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.package(name, opts)
  return inspect({ "lock", "package", "get", h.argument(name, "name") }, opts)
end

---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.realizations(opts)
  return inspect({ "lock", "realization", "list" }, opts)
end

---@param hash string
---@param opts? moonstone.DirectoryOptions
---@return moonstone.Result
function lock.realization(hash, opts)
  return inspect({ "lock", "realization", "get", h.argument(hash, "hash") }, opts)
end

return lock
