-- Preserve argument boundaries. The transport owns process launch and decoding.
local invoke = require("moonstone.transport").invoke

---@class moonstone.SyncOptions
---@field locked? boolean
---@field update? boolean
---@field check? boolean
---@field offline? boolean
---@field target? string
---@field jobs? integer

---@class moonstone.InitOptions
---@field name? string
---@field version? string
---@field desc? string
---@field kind? "script"|"lib"|"bin"|"runtime"
---@field interpreter? string
---@field template? "script"|"lib"|"nvim"|"love"|"lua-zig"|"c-bin"|"zig-bin"|"rust-bin"|"bin"
---@field license? string
---@field no_git? boolean
---@field no_sync? boolean
---@field empty? boolean
---@field yes? boolean

---@class moonstone.AddOptions
---@field role? "dev"|"tool"|"runtime"|"helper"|"external"|"optional"
---@field optional? boolean
---@field save_exact? boolean
---@field save_caret? boolean
---@field save_tilde? boolean
---@field dry_run? boolean
---@field offline? boolean
---@field prefer_local? boolean
---@field no_sync? boolean
---@field update? boolean
---@field jobs? integer

---@class moonstone.RemoveOptions
---@field tool? boolean
---@field lib? boolean
---@field dev? boolean
---@field no_sync? boolean

---@class moonstone.DirectoryOptions
---@field directory? string Project directory, defaults to ".".

---@param value any
---@param label string
---@param opaque? boolean
---@return string
local function argument(value, label, opaque)
  if type(value) ~= "string" or value:find("\0", 1, true) then
    error(label .. " must be a string without NUL bytes", 3)
  end
  if not opaque and (value == "" or value:sub(1, 1) == "-") then
    error(label .. " must be nonempty and cannot start with '-'", 3)
  end
  return value
end

-- Ordered field descriptors keep argv stable even on Lua versions with randomized pairs().
---@param args string[]
---@param opts table|nil
---@param fields table[]
---@param conflicts? string[][]
---@return string
local function flags(args, opts, fields, conflicts)
  if opts == nil then opts = {} end
  if type(opts) ~= "table" then error("expected an options table", 3) end
  local accepted = {}
  for _, field in ipairs(fields) do
    local key, kind = field[1], field[2]
    accepted[key] = true
    local value = opts[key]
    if value ~= nil then
      local flag = "--" .. key:gsub("_", "-")
      if not kind then
        if type(value) ~= "boolean" then error(key .. " must be boolean", 3) end
        if value then args[#args + 1] = flag end
      else
        if kind == "jobs" then
          if type(value) ~= "number" or value < 1 or value % 1 ~= 0 then
            error("jobs must be a positive integer", 3)
          end
          value = string.format("%.0f", value)
        else
          argument(value, key)
          if type(kind) == "table" then
            local valid = false
            for _, choice in ipairs(kind) do if choice == value then valid = true end end
            if not valid then error("invalid " .. key .. ", expected " .. table.concat(kind, "|"), 3) end
          end
        end
        if key ~= "directory" then
          args[#args + 1] = flag
          args[#args + 1] = value
        end
      end
    end
  end
  for key in pairs(opts) do
    if not accepted[key] then error("unknown option " .. tostring(key), 3) end
  end
  for _, group in ipairs(conflicts or {}) do
    local previous
    for _, key in ipairs(group) do
      if opts[key] then
        if previous then error(previous .. " and " .. key .. " are mutually exclusive", 3) end
        previous = key
      end
    end
  end
  return opts.directory or "."
end

---@param directory string
---@param args string[]
---@return moonstone.Result
local function json(directory, args)
  args[#args + 1] = "--json"
  return invoke(directory, args, "json")
end

---@param directory string
---@param args string[]
---@param ... string
---@return moonstone.Result
local function forward(directory, args, ...)
  for i = 1, select("#", ...) do
    args[#args + 1] = argument(select(i, ...), "argument " .. i, true)
  end
  return invoke(directory, args, "raw")
end

---@class moonstone.ProjectHandle
---@field private directory string
local Project = {}
Project.__index = Project

---@param opts? moonstone.SyncOptions
---@return moonstone.Result
function Project:sync(opts)
  local args = { "sync" }
  flags(args, opts, {
    {"locked"}, {"update"}, {"check"}, {"offline"}, {"target", "string"}, {"jobs", "jobs"},
  }, { {"locked", "update"}, {"check", "update"} })
  return json(self.directory, args)
end

---@param file string
---@param ... string
---@return moonstone.Result
function Project:run(file, ...)
  return forward(self.directory, { "run", argument(file, "file"), "--" }, ...)
end

---@param tool string
---@param ... string
---@return moonstone.Result
function Project:exec(tool, ...)
  return forward(self.directory, { "exec", "--", argument(tool, "tool") }, ...)
end

---@param path string
---@param opts? moonstone.InitOptions
---@return moonstone.Result
function Project:init(path, opts)
  local args = { "init", argument(path, "path") }
  flags(args, opts, {
    {"name", "string"}, {"version", "string"}, {"desc", "string"},
    {"kind", {"script", "lib", "bin", "runtime"}}, {"interpreter", "string"},
    {"template", {"script", "lib", "nvim", "love", "lua-zig", "c-bin", "zig-bin", "rust-bin", "bin"}},
    {"license", "string"}, {"no_git"}, {"no_sync"}, {"empty"}, {"yes"},
  })
  return json(self.directory, args)
end

---@param spec string
---@param opts? moonstone.AddOptions
---@return moonstone.Result
function Project:add(spec, opts)
  local args = { "add", argument(spec, "spec") }
  flags(args, opts, {
    {"role", {"dev", "tool", "runtime", "helper", "external", "optional"}},
    {"optional"}, {"save_exact"}, {"save_caret"}, {"save_tilde"}, {"dry_run"},
    {"offline"}, {"prefer_local"}, {"no_sync"}, {"update"}, {"jobs", "jobs"},
  }, { {"save_exact", "save_caret", "save_tilde"}, {"no_sync", "update"} })
  return json(self.directory, args)
end

---@param spec string
---@param opts? moonstone.RemoveOptions
---@return moonstone.Result
function Project:remove(spec, opts)
  local args = { "remove", argument(spec, "spec") }
  flags(args, opts, { {"tool"}, {"lib"}, {"dev"}, {"no_sync"} }, { {"tool", "lib", "dev"} })
  return json(self.directory, args)
end

---@return moonstone.Result
function Project:env()
  return json(self.directory, { "env" })
end

---@return moonstone.Result
function Project:list()
  return json(self.directory, { "list" })
end

local operations = { _helpers = { argument = argument, flags = flags, json = json } }

---@param path string
---@return moonstone.ProjectHandle
function operations.project_at(path)
  return setmetatable({ directory = argument(path, "directory") }, Project)
end

local current = operations.project_at(".")

---@param opts? moonstone.SyncOptions
---@return moonstone.Result
function operations.sync(opts)
  return current:sync(opts)
end

---@param file string
---@param ... string
---@return moonstone.Result
function operations.run(file, ...)
  return current:run(file, ...)
end

---@param tool string
---@param ... string
---@return moonstone.Result
function operations.exec(tool, ...)
  return current:exec(tool, ...)
end

---@param path string
---@param opts? moonstone.InitOptions
---@return moonstone.Result
function operations.init(path, opts)
  return current:init(path, opts)
end

---@param spec string
---@param opts? moonstone.AddOptions
---@return moonstone.Result
function operations.add(spec, opts)
  return current:add(spec, opts)
end

---@param spec string
---@param opts? moonstone.RemoveOptions
---@return moonstone.Result
function operations.remove(spec, opts)
  return current:remove(spec, opts)
end

---@return moonstone.Result
function operations.env()
  return current:env()
end

---@return moonstone.Result
function operations.list()
  return current:list()
end

return operations
