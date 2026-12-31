-- Store inspection only. Repair, prune and purge require an explicit CLI invocation.
local h = require("moonstone.operations")._helpers
local store = {}

---@class moonstone.StoreListOptions : moonstone.DirectoryOptions
---@field links? boolean
---@field interpreters? boolean
---@field query? string
---@field by_artifact_hash? string
---@field by_source_hash? string
---@field by_package? string
---@field kind? "lib"|"bin"|"runtime"
---@field resolver? "moonstone"|"rocks"
---@field target? string
---@field abi? string

---@class moonstone.StorePathOptions : moonstone.DirectoryOptions
---@field files? boolean
---@field manifest? boolean

---@class moonstone.StoreVerifyOptions : moonstone.DirectoryOptions
---@field ["package"] string|nil

---@param opts? moonstone.StoreListOptions
---@return moonstone.Result
function store.list(opts)
  local args = { "store", "list" }
  local directory = h.flags(args, opts, {
    {"directory", "string"}, {"links"}, {"interpreters"}, {"query", "string"},
    {"by_artifact_hash", "string"}, {"by_source_hash", "string"}, {"by_package", "string"},
    {"kind", {"lib", "bin", "runtime"}}, {"resolver", {"moonstone", "rocks"}},
    {"target", "string"}, {"abi", "string"},
  }, { {"links", "interpreters"} })
  return h.json(directory, args)
end

---@param spec string
---@param opts? moonstone.StorePathOptions
---@return moonstone.Result
function store.path(spec, opts)
  local args = { "store", "path", h.argument(spec, "spec") }
  local directory = h.flags(args, opts, {
    {"directory", "string"}, {"files"}, {"manifest"},
  }, { {"files", "manifest"} })
  return h.json(directory, args)
end

---@param opts? moonstone.StoreVerifyOptions
---@return moonstone.Result
function store.verify(opts)
  local args = { "store", "verify" }
  local directory = h.flags(args, opts, { {"directory", "string"}, {"package", "string"} })
  return h.json(directory, args)
end

return store
